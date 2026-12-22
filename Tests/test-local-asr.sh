#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-local-asr.XXXXXXXX)"
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/home" "$root/tmp"
export HOME="$root/home" CFFIXED_USER_HOME="$root/home" TMPDIR="$root/tmp/"
cp -R Momonga/Resources/Runtime "$root/Runtime"
python="$(xcrun --find python3)"
"$python" -I - "$root/Runtime" <<'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
compile((root/"worker.py").read_text(), 'worker.py', 'exec')
for lock in ['qwen3ASR.txt', 'mlxWhisper.txt']:
    items = (root/lock).read_text().replace('\\\n','').strip().splitlines()
    assert items and all(re.fullmatch(r'[a-z0-9-]+==[a-z0-9.]+(?: +--hash=sha256:[0-9a-f]{64})+', line) for line in items)
PY
cat > "$root/fixture.py" <<'PY'
import json, signal, sys, time
scenario = sys.argv[1]
def block():
    if sys.argv[1].startswith('/'):
        open(os.path.join(sys.argv[1], 'blocked'), 'w').close()
    time.sleep(8)
if scenario.startswith('/'):
    import fcntl, os
    # A second live model would fail to obtain this exclusive lock.
    token = open(os.path.join(os.path.dirname(scenario), 'worker.lock'), 'w')
    fcntl.flock(token, fcntl.LOCK_EX | fcntl.LOCK_NB)
    scenario = os.path.basename(scenario)
if scenario == 'no-handshake':
    block()
if scenario == 'no-response':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
print(json.dumps({"ready": scenario != 'invalid-handshake'}), flush=True)
if scenario == 'no-read':
    time.sleep(8)
for line in sys.stdin:
    if scenario == 'no-response':
        block()
    if scenario == 'keys':
        print(json.dumps({"text": " ".join(sorted(json.loads(line)))}), flush=True)
        continue
    print(json.dumps({"text": scenario if scenario.startswith("replacement-") else "ready"}), flush=True)
PY
"$python" -I -S Tests/WorkerProperties.py "$root"
cat Momonga/Sources/QwenLocalASRProvider.swift Tests/LocalModelProperties.swift > "$root/Local.swift"
# Corrected and learned words come from the input method, which this build leaves out.
echo 'enum CorrectedWords { static let hints: [String] = [] }; enum LearnedTerms { static let hints: [String] = [] }' >> "$root/Local.swift"
swiftc -D MOMONGA_TESTS -larchive -lz "$root/Local.swift" Tests/AppleSpeechFixture.swift Momonga/Sources/AppleLocalASRProvider.swift Momonga/Sources/{Download,Mirror,UpdateArchive,ASRProvider,L10n,Models,HotKeySpec,KeychainStore,ServiceEndpoint,DeveloperArchive,ReleaseVerifier}.swift Tests/test-local-asr.swift -o "$root/test"
"$root/test" "$root" "$python"
# Keep production manifest validation above. A fresh process reads the small
# fixture manifest from this disposable bundle, with the real IDs and revisions.
"$python" -I - "$root/Runtime/models.json" <<'PY'
import hashlib, json, pathlib, sys
manifest = pathlib.Path(sys.argv[1])
models = json.loads(manifest.read_bytes())
for model in models.values():
    model["files"] = [dict(path="model.safetensors", size=3, sha256=hashlib.sha256(b"new").hexdigest())]
manifest.write_text(json.dumps(models))
PY
"$root/test" "$root" "$python" --upgrade
