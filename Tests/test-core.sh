#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-core.XXXXXXXX)"
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT
ime="${MOMONGA_STAGE:-dist/stage}/Momonga.app"
[[ -x "$ime/Contents/MacOS/MomongaIME" ]] || { echo "Build the input method first." >&2; exit 1; }
mkdir -p "$work/home/Library/Input Methods" "$work/validator-stage" "$work/tmp"
stage_validator="$work/validator-stage/Momonga.app"
validator="$work/home/Library/Input Methods/Momonga.app"
ditto "$ime" "$stage_validator"
# Stage outside `Input Methods/` and give the disposable YAML validator copy a throwaway
# bundle ID + strip all IMK/TIS keys before moving it into place, so LaunchServices /
# HIToolbox can never associate it with the real bundle ID (app.momonga.inputmethod.Momonga)
# or corrupt com.apple.HIToolbox.plist. Never call `lsregister -u` on the real bundle ID.
plist="$stage_validator/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier app.momonga.inputmethod.Momonga.test-validator" "$plist"
for key in TISInputSourceID ComponentInputModeDict InputMethodConnectionName InputMethodServerControllerClass InputMethodServerDelegateClass; do
  /usr/libexec/PlistBuddy -c "Delete :$key" "$plist" >/dev/null 2>&1 || true
done
# Re-sign only the disposable YAML validator copy ad-hoc after Info.plist mutation.
# Keep both staged bundles untouched and hardened.
codesign --force --sign - --timestamp=none --options 0 "$stage_validator" >/dev/null
mv "$stage_validator" "$validator"
cp MomongaIME/resources/{rime-momonga,rime-zhong}.pdf "$work/"
cp Momonga/Resources/MomongaBattle.png "$work/"
cp Momonga/brand-mark.svg "$work/"
sources=()
while IFS= read -r -d '' file; do sources+=("$file"); done < <(find Momonga/Sources -name '*.swift' -print0)
swiftc -parse-as-library -D MOMONGA_TESTS -target "$(uname -m)-apple-macos15.0" \
  -Xlinker -weak_framework -Xlinker FoundationModels -lz -larchive \
  MomongaIME/sources/{IMKTransport,CandidateAppearance,CapsuleStyle,SquirrelCapsuleView}.swift "${sources[@]}" Tests/Lifecycle/{DeploymentProperties,InputMethodStartupProperties,SetupProperties}.swift Tests/Dictionary/{SchemeArchiveCacheProperties,PinyinPackageDownloadsProperties}.swift Tests/{ProfileFilesTests,ProfileMergeTests,ProfilePreferencesTests,ProfileSyncTests,ProviderTests,LearnedTermsTests,AudioLifecycleTests,HotKeyManagerTests,Properties,UIProperties,InputIconInstallerTests,DiagnosticsTests,DeveloperArchiveTests,TypingStatsTests,CorrectedWordsTests,KeptRecordingTests,TestDefaults,CoreTests}.swift -o "$work/test"
# The modifier tests must only install callbacks on their in-process fixture.
if LC_ALL=C grep -aFq 'addGlobalMonitorForEventsMatchingMask:handler:' "$work/test"; then
  echo "Refusing to run shortcut tests with a system-wide event monitor" >&2
  exit 1
fi
# Shortcuts work without Accessibility or Input Monitoring, so neither app asks for them: no
# permission checks or prompts, event taps, HID access or posted events.
forbidden='AXIsProcessTrusted|kAXTrustedCheckOption|CGEventTapCreate|\.tapCreate|IOHIDManager|IOHID(Request|Check)Access|CG(Request|Preflight)(Listen|Post)EventAccess|CGEventPost|\.post\(tap:'
if grep -rnE "$forbidden" Momonga/Sources MomongaIME/sources; then
  echo "Shortcuts must not need Accessibility or Input Monitoring" >&2
  exit 1
fi
# V2-W13-1: dictation has no menu bar icon. The app puts nothing in the menu bar; only the input
# method may, for 中/英.
if grep -rnE 'NSStatusBar|NSStatusItem|statusItem' Momonga/Sources; then
  echo "The app must not put an item in the menu bar" >&2
  exit 1
fi
# V2-W9-1: once 小飞鼠 is enabled, the guide and the 输入 page teach this Mac's switching shortcut.
# 2.0.0 said instead that a restart adds it to the input menu on macOS 27, which was never shown.
if grep -rnE '重启 Mac 后会出现|Restart your Mac to see it|LoginSession|getutxent' Momonga/Sources; then
  echo "The guide and the 输入 page must not ask for a restart before switching to Momonga" >&2
  exit 1
fi
# V2-W18-2: messages use the words the settings use, 词库 and 长句增强, not how Rime calls them.
if grep -rnE '"[^"]*(拼音方案|方案列表|该方案|现有方案|原有配置|语法模型|[Pp]inyin [Ss]cheme|[Ss]cheme list|[Ss]cheme verification|manifest mismatch|SHA-256 verification|SHA-256 校验)' Momonga/Sources; then
  echo "Say 词库 / dictionary and 长句增强 / Long Sentence Boost in what users read" >&2
  exit 1
fi
# V2-W18-3: the guide never offers sync. Sync is set up on 通用.
if grep -nE 'VocabularySyncRow|设置同步|Set Up Sync' Momonga/Sources/UI/Pages/Onboarding*.swift; then
  echo "The guide must not offer sync; it stays on 通用" >&2
  exit 1
fi
# V2-203-GUIDE: the guide sets up voice input instead of a typing test, and never tells people to
# restart or log out.
if grep -nE 'TextField|重启|重新启动|注销|重新登录|[Rr]estart|[Ll]og (out|in)' Momonga/Sources/UI/Pages/Onboarding*.swift; then
  echo "The guide has no typing test and never mentions restarting or logging out" >&2
  exit 1
fi
# V2-W18-4: 长句增强 has one name in each language, and only 输入 › 高级 removes it.
if grep -rnE '"[^"]*(语法模型|Better Long Sentences|Grammar Model|Grammar model)' Momonga/Sources \
  || grep -n 'uninstallGrammar' Momonga/Sources/UI/Pages/GeneralPage.swift; then
  echo "Call it 长句增强 / Long Sentence Boost, and remove it only in 输入 › 高级" >&2
  exit 1
fi
# V2.1-ICE-4: 长句增强 is one setting for both 词库, so its row turns it on for the 词库 in use.
if grep -n 'includeGrammar: true' Momonga/Sources/UI/Pages/InputMethodPage.swift | grep -v 'updater\.boostScheme'; then
  echo "长句增强's row turns it on for the 词库 in use (updater.boostScheme), never by choosing one" >&2
  exit 1
fi
# V2-W18-5: 联想建议 ranks with a grammar, which 长句增强 no longer has, so 输入 › 高级 doesn't show it.
if grep -nE '"[^"]*(联想建议|Predictive Suggestions)' Momonga/Sources/UI/Pages/InputMethodPage.swift; then
  echo "联想建议 needs a grammar, and 长句增强 has none" >&2
  exit 1
fi
# V2-W18-6: the setting is 模糊拼音 in Chinese, as in other input methods.
if grep -rn '模糊音' Momonga/Sources MomongaIME/sources; then
  echo "Call it 模糊拼音" >&2
  exit 1
fi
# The preview uses the AppKit event loop in its own non-activating process.
mkdir "$work/preview"
HOME="$work/preview" CFFIXED_USER_HOME="$work/preview" TMPDIR="$work/tmp/" "$work/test" --preview
HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" "$work/test" "$work/home"
# Exercise the real receiver with the Swift encoder's synthetic payload.
(cd SupportServer && python3 -B - "$work/home/synthetic-report.json" <<'PYTHON'
import json, pathlib, sys
from test_inbox import InboxTests
suite = InboxTests()
try:
    suite.setUp()
    for name in ("synthetic-report.json", "synthetic-feedback.json", "synthetic-events.json"):
        sample = pathlib.Path(sys.argv[1]).with_name(name).read_bytes()
        receipt, _ = suite.request("/v1/reports", 201, body=sample)
        path = "/reports/" + json.loads(receipt)["id"]
        suite.request(path, 401)
        suite.request(path, 200, auth=suite.auth)
        downloaded, _ = suite.request(path + ".json", 200, auth=suite.auth)
        suite.assertEqual(json.loads(downloaded), json.loads(sample))
    print("Diagnostics: Swift → private loopback inbox → authenticated download passed")
finally:
    suite.doCleanups()
PYTHON
)
bash Tests/test-dictionary.sh "$work/home"
