#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-local-asr.XXXXXXXX)"
trap 'rm -rf "$root"' EXIT
mkdir "$root/tmp"
export TMPDIR="$root/tmp/"
cp -R SquirrelStudio/Resources/Runtime "$root/Runtime"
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
if scenario == 'no-handshake':
    time.sleep(8)
if scenario == 'no-response':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
print(json.dumps({"ready": scenario != 'invalid-handshake'}), flush=True)
if scenario == 'no-read':
    time.sleep(8)
for line in sys.stdin:
    if scenario == 'no-response':
        time.sleep(8)
    print(json.dumps({"text": "ready"}), flush=True)
PY
swiftc -larchive -lz SquirrelStudio/Sources/{QwenLocalASRProvider,UpdateArchive,ASRProvider,L10n,Models,KeychainStore,ServiceEndpoint}.swift Tests/test-local-asr.swift -o "$root/test"
"$root/test" "$root" "$python"
