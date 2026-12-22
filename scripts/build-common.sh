# Shared by both staging scripts. Keep release metadata in one place.
umask 022
MOMONGA_VERSION=2.0.3
MOMONGA_BUILD=21
MOMONGA_ARCH="${MOMONGA_ARCH:-$(uname -m)}"
# Ad-hoc test builds (MOMONGA_SIGN_ID=-) and explicitly single-icon builds have no switchable payload.
INCLUDE_ICON_VARIANT=1
if [[ "${MOMONGA_SIGN_ID:-}" == - || "${MOMONGA_ICON:-momonga}" != momonga ]]; then
  [[ "${MOMONGA_RELEASE:-0}" != 1 ]] || { echo "Release builds require both signed input method icons." >&2; exit 2; }
  INCLUDE_ICON_VARIANT=0
fi
# A release has a public and a developer build. Only this key in the signed Info.plist of every
# bundle tells them apart, and the public build doesn't have it. The input method needs it too:
# it can record typing for people who help find problems, and the public one must never be able to.
EDITION="${MOMONGA_EDITION:-standard}"
[[ "$EDITION" == standard || "$EDITION" == developer ]] || {
  echo "Expected MOMONGA_EDITION=standard or developer" >&2; exit 2
}
mark_edition() {
  [[ "$EDITION" == standard ]] || plutil -insert MomongaEdition -string "$EDITION" "$1/Contents/Info.plist"
}
case "$MOMONGA_ARCH" in
  arm64|x86_64) ;;
  *) echo "Expected MOMONGA_ARCH=arm64 or x86_64" >&2; exit 2 ;;
esac
STAGE="${MOMONGA_STAGE:-$ROOT/dist/stage}"
mkdir -p "$STAGE"
STAGE="$(cd "$STAGE" && pwd -P)"
SIGN_ID="${MOMONGA_SIGN_ID:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/{if (!n++) print $2}')}"
if [[ -z "$SIGN_ID" ]]; then
  echo "Set MOMONGA_SIGN_ID to a signing identity or '-' for an ad-hoc test build." >&2
  exit 1
fi
timestamp=--timestamp=none
if [[ "${MOMONGA_RELEASE:-0}" == 1 ]]; then
  : "${MOMONGA_SIGN_ID:?Set MOMONGA_SIGN_ID to a Developer ID Application identity}"
  : "${MOMONGA_UPDATE_PUBLIC_KEY:?Missing Ed25519 update verification key}"
  [[ "$(printf '%s' "$MOMONGA_UPDATE_PUBLIC_KEY" | base64 -D | wc -c)" -eq 32 ]] || { echo "Invalid public key" >&2; exit 1; }
  security find-identity -v -p codesigning | grep -F -- "$SIGN_ID" | grep '"Developer ID Application:' >/dev/null || {
    echo "A Developer ID Application identity is required for release builds." >&2; exit 1
  }
  timestamp=--timestamp
elif [[ "$INCLUDE_ICON_VARIANT" == 1 ]]; then
  security find-identity -v -p codesigning | grep -F -- "$SIGN_ID" | grep '"Apple Development:' >/dev/null || {
    echo "Use an Apple Development identity or set MOMONGA_RELEASE=1 for Developer ID." >&2
    exit 1
  }
fi
WORK="$(mktemp -d "$STAGE/.build.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
normalize_bundle_permissions() {
  chmod -RP u=rwX,go=rX "$1"
}
sign_code() {
  local target="${!#}"
  if [[ -d "$target" ]]; then
    normalize_bundle_permissions "$target"
  elif [[ -f "$target" && ! -L "$target" ]]; then
    chmod u=rwX,go=rX "$target"
  fi
  # An ad-hoc signature has no Team ID, so the hardened runtime's library validation would
  # refuse every bundled library, librime included. Only signed builds use the runtime.
  if [[ "$SIGN_ID" == - ]]; then
    codesign --force "$timestamp" --sign - "$@"
  else
    codesign --force --options runtime "$timestamp" --sign "$SIGN_ID" "$@"
  fi
}
stage_app() {
  codesign --verify --deep --strict "$APP"
  cp "$ROOT/LICENSE" "$STAGE/LICENSE"
  chmod 644 "$STAGE/LICENSE"
  mv "$APP" "$STAGE/"
  printf 'Built %s/%s\n' "$STAGE" "${APP##*/}"
}
# A pinned file into $WORK, from MOMONGA_ASSETS if that folder has it.
pinned() {
  local file="$WORK/$1"
  if [[ -f "${MOMONGA_ASSETS:-}/$1" ]]; then
    cp "$MOMONGA_ASSETS/$1" "$file"
  else
    curl --fail --silent --show-error --location --proto '=https' --retry 3 "$3" -o "$file"
  fi
  [[ "$(shasum -a 256 "$file" | cut -d ' ' -f1)" == "$2" ]] || { echo "$1 checksum mismatch" >&2; exit 1; }
}
install_notices() {
  local resources="$APP/Contents/Resources"
  cp "$ROOT/LICENSE" "$resources/LICENSE.txt"
  cp "$ROOT/THIRD_PARTY_NOTICES.md" "$ROOT/MomongaIME/MODIFICATIONS.md" "$resources/"
  ditto "$ROOT/licenses" "$resources/licenses"
}
