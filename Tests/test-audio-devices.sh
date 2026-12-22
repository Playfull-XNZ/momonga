#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-audio.XXXXXXXX)"
trap 'rm -rf "$root"' EXIT
# The fixture replaces the hardware APIs, never the recorder logic.
cat Momonga/Sources/{AudioRecorder,AudioLevel}.swift Tests/AudioDevices.swift > "$root/Devices.swift"
# The developer edition's log is not part of this probe.
echo 'func devLog(_ area: String, _ message: @autoclosure () -> String) {}' >> "$root/Devices.swift"
swiftc -parse-as-library "$root/Devices.swift" -o "$root/probe"
nm -u "$root/probe" > "$root/imports"
if grep -E '_AudioObject(Get|Set|Has|Is)|_AudioUnit(Get|Set)Property|_IORegistryEntryCreateCFProperty|OBJC_CLASS_\$_AVAudio(Engine|InputNode)' "$root/imports"; then
  echo "Refusing to run audio fixture linked to hardware APIs" >&2
  exit 1
fi
HOME="$root" CFFIXED_USER_HOME="$root" TMPDIR="$root/" "$root/probe"
