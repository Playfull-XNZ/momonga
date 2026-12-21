set -eu
app=$1 ime=$2 a=$3 i=$4 id=$5 parent=$6 oldime=$7
ime_bin="$ime/Contents/MacOS/MomongaIME"
LSREGISTER=${LSREGISTER:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}
state() { echo "$1" > "$a/state.pending" && mv -f "$a/state.pending" "$a/state"; }
wait_exit() {
  n=0
  while kill -0 "$1" 2>/dev/null; do
    n=$((n+1))
    [ "$n" -le 80 ] || return 1
    sleep 0.25
  done
}
clear_ime_launch_guard() {
  if [ -n "${TMPDIR:-}" ]; then
    rm -f "${TMPDIR%/}/momonga_ime_launch.json"
  fi
}
ime_pids() {
  ps -axo pid=,comm= 2>/dev/null | awk -v target="$ime_bin" -v self="$$" '{
    pid = $1
    sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
    if (pid > 1 && pid != self && $0 == target) print pid
  }'
}
stop_ime() {
  extra=${1:-0}
  case "$extra" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$extra" -gt 1 ] && kill -0 "$extra" 2>/dev/null; then
        kill "$extra" 2>/dev/null || true
        wait_exit "$extra" || return 1
      fi
      ;;
  esac
  tries=0
  while [ "$tries" -lt 4 ]; do
    pids=$(ime_pids)
    if [ -z "$pids" ]; then
      return 0
    fi
    for p in $pids; do
      kill "$p" 2>/dev/null || true
    done
    for p in $pids; do
      wait_exit "$p" || return 1
    done
    tries=$((tries+1))
  done
  [ -z "$(ime_pids)" ]
}
register_ime_bundle() {
  if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -f "$ime" >/dev/null 2>&1 || true
  fi
}
wait_ime_healthy() {
  unhealthy=0
  deploying=0
  while true; do
    rc=0
    "$ime_bin" --health-check >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
      return 0
    elif [ "$rc" -eq 2 ]; then
      deploying=$((deploying+1))
      [ "$deploying" -le 150 ] || return 1
    else
      unhealthy=$((unhealthy+1))
      [ "$unhealthy" -le 8 ] || return 1
    fi
    sleep 0.5
  done
}
restore() {
  target=$1 slot=$2
  if [ -d "$slot/previous.app" ]; then
    if [ -e "$target" ]; then mv "$target" "$slot/failed.app" || return 1; fi
    mv "$slot/previous.app" "$target"
  fi
}
rollback() {
  trap - EXIT INT TERM HUP
  set +e
  state recovering
  if [ -f "$a/ready" ]; then
    newpid=$(cat "$a/ready")
    case "$newpid" in ''|*[!0-9]*) ;; *) if [ "$newpid" -gt 1 ]; then kill "$newpid" && wait_exit "$newpid"; fi ;; esac
  fi
  if [ -d "$i/previous.app" ]; then
    if [ -x "$ime_bin" ]; then
      "$ime_bin" --quit 2>/dev/null || true
    fi
    for p in $(ime_pids); do
      if ! wait_exit "$p"; then
        kill "$p" 2>/dev/null || true
        wait_exit "$p" || { kill -9 "$p" 2>/dev/null || true; wait_exit "$p" || true; }
      fi
    done
    for p in $(ime_pids); do
      kill "$p" 2>/dev/null || true
      wait_exit "$p" || { kill -9 "$p" 2>/dev/null || true; wait_exit "$p" || true; }
    done
  fi
  clear_ime_launch_guard
  ok=1
  restore "$app" "$a" || ok=0
  restore "$ime" "$i" || ok=0
  stop_ime 0
  if [ "$ok" = 1 ]; then
    register_ime_bundle
    state rolled-back
    sleep 0.25
    if [ -z "$(ime_pids)" ]; then
      clear_ime_launch_guard
      open -g "$ime"
    fi
    open -g "$app" --args --background
  else
    state recovery-required
  fi
  exit 1
}
state prepared
trap 'rm -rf "$i" "$a"' EXIT
trap 'exit 1' INT TERM HUP
wait_exit "$parent"
trap rollback EXIT
stop_ime "$oldime"
clear_ime_launch_guard
state switching
mv "$app" "$a/previous.app"
mv "$a/next.app" "$app"
mv "$ime" "$i/previous.app"
mv "$i/next.app" "$ime"
stop_ime 0
clear_ime_launch_guard
state launching
register_ime_bundle
"$ime_bin" --register-input-source
sleep 0.25
if [ -z "$(ime_pids)" ]; then
  clear_ime_launch_guard
  open -g "$ime"
fi
wait_ime_healthy
open -g "$app" --args --background --momonga-update "$id"
n=0
until [ -s "$a/ready" ]; do
  n=$((n+1))
  [ "$n" -le 120 ] || exit 1
  sleep 0.25
done
sleep 1
kill -0 "$(cat "$a/ready")"
wait_ime_healthy
state committed
trap - EXIT INT TERM HUP
rm -rf "$i" "$a"
