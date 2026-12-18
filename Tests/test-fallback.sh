#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ime="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents" && pwd -P)"
for file in grammar.yaml zh-hant-t-essay-{bgc,bgw}.gram; do
  [[ ! -e "$ime/SharedSupport/$file" ]] || { echo "Unexpected bundled model or config: $file" >&2; exit 1; }
done
work="$(mktemp -d /private/tmp/momonga-fallback.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{home,tmp,user,log}
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
clang -Wall -Wextra -Werror -I MomongaIME/include Tests/Dictionary/fallback.c \
  "$ime/Frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$ime/Frameworks" -o "$work/fallback"
cp -R "$ime/SharedSupport" "$work/shared"
# Start with an empty user directory so a broken default schema list fails deployment.
cd "$work/shared"
../fallback
