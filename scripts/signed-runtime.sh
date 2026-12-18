select_runtime_arch() {
  local binary="$1" arches
  arches="$(lipo -archs "$binary")" || return 1
  if [[ "$arches" != "$MOMONGA_ARCH" ]]; then
    lipo "$binary" -thin "$MOMONGA_ARCH" -output "$WORK/runtime-slice" || return 1
    chmod 755 "$WORK/runtime-slice" && mv -f "$WORK/runtime-slice" "$binary" || return 1
  fi
  [[ "$(lipo -archs "$binary")" == "$MOMONGA_ARCH" ]]
}

# Reuse only identical Rime binaries signed by the selected release identity.
# Work on private copies so neither the reference build nor the input is stripped.
reuse_signed_component() {
  local component="$1" source candidate arch arches info
  [[ "${MOMONGA_RELEASE:-0}" == 1 && -n "${MOMONGA_SIGNED_RUNTIME:-}" && "$SIGN_ID" =~ ^[0-9A-Fa-f]{40}$ ]] || return 1
  source="$MOMONGA_SIGNED_RUNTIME/${component#"$APP/"}"
  [[ -f "$source" && ! -L "$source" ]] || return 1
  candidate="$WORK/runtime-candidate"
  cp -X "$source" "$candidate" || return 1
  codesign --verify --all-architectures --strict \
    -R="anchor apple generic and certificate leaf = H\"$SIGN_ID\"" "$candidate" || return 1
  select_runtime_arch "$candidate" || return 1
  codesign --verify --strict -R="anchor apple generic and certificate leaf = H\"$SIGN_ID\"" "$candidate" || return 1
  arches=$(lipo -archs "$component") || return 1
  [[ -n "$arches" ]] || return 1
  for arch in $arches; do
    info=$(codesign -dvv --arch "$arch" "$candidate" 2>&1) || return 1
    [[ "$info" == *"(runtime)"* && "$info" == *"Timestamp="* ]] || return 1
    codesign -d --arch "$arch" --entitlements - --xml "$candidate" > "$WORK/entitlements" 2>/dev/null || return 1
    [[ ! -s "$WORK/entitlements" ]] || return 1
  done
  cp -X "$component" "$WORK/runtime-original" || return 1
  cp -X "$candidate" "$WORK/runtime-previous" || return 1
  codesign --remove-signature "$WORK/runtime-original" || return 1
  codesign --remove-signature "$WORK/runtime-previous" || return 1
  cmp -s "$WORK/runtime-original" "$WORK/runtime-previous" || return 1
  chmod 755 "$candidate" && mv -f "$candidate" "$component"
}
