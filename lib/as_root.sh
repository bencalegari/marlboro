# shellcheck shell=bash

MARLBORO_ROOT_WORKER='
set -u
run=$1 owner=$2 uid=${PKEXEC_UID:?}
[ "$(stat -c %u "$run")" = "$uid" ] || exit 1
trap '\''rm -rf "$run"'\'' EXIT
exec 3<>"$run/requests"
: >"$run/ready"
descends() {
  local p=$1 stat ppid
  while [ "$p" -gt 1 ]; do
    [ "$p" = "$owner" ] && return 0
    stat=$(cat "/proc/$p/stat" 2>/dev/null) || return 1
    read -r _ ppid _ <<<"${stat##*) }"
    p=$ppid
  done
  return 1
}
while [ -d "/proc/$owner" ]; do
  read -r -t 2 pid <&3 || continue
  case $pid in ""|*[!0-9]*) continue ;; esac
  descends "$pid" || continue
  [ "$(stat -c %u "/proc/$pid")" = "$uid" ] || continue
  mapfile -d "" argv <"$run/call.$pid" || continue
  [ "${#argv[@]}" -gt 0 ] || continue
  input=/proc/$pid/fd/0
  [ -p "$run/in.$pid" ] && input=$run/in.$pid
  (
    cd "$(readlink "/proc/$pid/cwd")" 2>/dev/null || cd /
    exec "${argv[@]}" <"$input" >>"/proc/$pid/fd/1" 2>>"/proc/$pid/fd/2"
  )
  rc=$?
  exec 4<>"$run/rc.$pid" && { echo "$rc" >&4; exec 4>&-; }
done
'

proc_running() {
  local stat
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  stat=${stat##*) }
  [ "${stat%% *}" != Z ]
}

root_worker_alive() {
  [ -n "${MARLBORO_ROOT_RUN:-}" ] && [ -e "$MARLBORO_ROOT_RUN/ready" ] \
    && proc_running "${MARLBORO_ROOT_PID:-0}"
}

root_worker_start() {
  command -v pkexec >/dev/null || return 1
  [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || return 1
  local run pid
  run=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/marlboro-root.XXXXXX")
  mkfifo -m 0600 "$run/requests"
  echo -e "\033[1;32m==>\033[0m Requesting administrator access (fingerprint or password)" >&2
  pkexec /bin/bash -c "$MARLBORO_ROOT_WORKER" marlboro-root "$run" "$$" </dev/null >/dev/null &
  pid=$!
  until [ -e "$run/ready" ]; do
    proc_running "$pid" || { rm -rf "$run"; return 1; }
    sleep 0.2
  done
  export MARLBORO_ROOT_MODE=worker MARLBORO_ROOT_RUN=$run MARLBORO_ROOT_PID=$pid
}

root_init() {
  [ "$(id -u)" -eq 0 ] && { MARLBORO_ROOT_MODE=self; return 0; }
  case "${MARLBORO_ROOT_MODE:-}" in
    worker) root_worker_alive && return 0 ;;
    sudo) sudo -n true 2>/dev/null && return 0 ;;
  esac
  if sudo -n true 2>/dev/null; then
    export MARLBORO_ROOT_MODE=sudo
    return 0
  fi
  root_worker_start && return 0
  export MARLBORO_ROOT_MODE=sudo
  sudo -v
}

root_worker_call() {
  local run=$MARLBORO_ROOT_RUN me=$BASHPID fd rc="" feeder=""
  printf '%s\0' "$@" >"$run/call.$me"
  rm -f "$run/rc.$me" "$run/in.$me"
  mkfifo -m 0600 "$run/rc.$me"
  if [ -p /dev/stdin ]; then
    mkfifo -m 0600 "$run/in.$me"
    cat <&0 >"$run/in.$me" 2>/dev/null &
    feeder=$!
  fi
  exec {fd}<>"$run/rc.$me"
  printf '%s\n' "$me" >"$run/requests"
  until read -r -t 1 rc <&"$fd"; do
    proc_running "$MARLBORO_ROOT_PID" || { rc=1; break; }
  done
  exec {fd}<&-
  if [ -n "$feeder" ]; then
    kill "$feeder" 2>/dev/null || true
    wait "$feeder" 2>/dev/null || true
  fi
  rm -f "$run/call.$me" "$run/rc.$me" "$run/in.$me"
  return "${rc:-1}"
}

as_root() {
  case "${MARLBORO_ROOT_MODE:-}" in
    self) "$@" ;;
    sudo) sudo "$@" ;;
    worker)
      if root_worker_alive; then
        root_worker_call "$@"
      else
        root_init && as_root "$@"
      fi
      ;;
    *) root_init && as_root "$@" ;;
  esac
}
