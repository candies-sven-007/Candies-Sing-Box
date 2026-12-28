#!/usr/bin/env bash
# Optional network test for the pinned Linux archive. No root or init changes.
set -euo pipefail
[[ "${RUN_RELEASE_TEST:-0}" == 1 ]] || exit 0
cd "$(dirname "$0")/.."
T=$(mktemp -d "$PWD/test.XXXXXXXX")
daemon_pid=""
cleanup() {
    if [[ -n "$daemon_pid" ]]; then kill "$daemon_pid" 2>/dev/null || true; wait "$daemon_pid" || true; fi
    rm -rf -- "$T"
}
trap cleanup EXIT
umask 077
source src/state.sh
source src/input.sh
source src/download.sh
source src/system.sh
err() { echo "$*" >&2; }
info() { echo "$*" >&2; }
warn() { echo "$*" >&2; }

archive=sing-box-1.14.10-linux-amd64
download "https://github.com/SagerNet/sing-box/releases/download/v1.14.10/$archive.tar.gz" "$T/release.tar.gz"
verify_digest "$T/release.tar.gz" sha256:735c69efe07748af75f29ab5cb6c75b233980cc8591cb8439b037e2d1d1d00ef
tar -xzOf "$T/release.tar.gz" "$archive/sing-box" > "$T/sing-box"
chmod 700 "$T/sing-box"
export PATH="$T:$PATH"
[[ "$(binary_version "$T/sing-box")" == 1.14.10 ]]
bash tests/install.sh
bash tests/install.sh install-multilingual.sh en

LIVE=$T
INIT_SYS=sysv
svc_ctl() { kill -0 "$daemon_pid"; }
port=$(shuf -i 25000-55000 -n 1)
jq -n --argjson port "$port" --arg password "$(openssl rand -base64 16)" \
    '{inbounds:[{type:"shadowsocks",listen:"127.0.0.1",listen_port:$port,method:"aes-128-gcm",password:$password}]}' \
    > "$T/config.json"
"$T/sing-box" run -c "$T/config.json" > "$T/daemon.log" 2>&1 &
daemon_pid=$!
wait_healthy || { cat "$T/daemon.log"; ss -H -tulnp | grep -F ":$port " || true; exit 1; }
echo 'PASS: pinned Linux binary, loopback TCP and UDP listeners'
