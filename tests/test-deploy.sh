#!/usr/bin/env bash
# Isolated local function tests: never invoke main or mutate a real service.
# Run as root in a disposable container/VM, not on a production host.
set -Eeuo pipefail
SCRIPT=${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/deploy.sh}
[[ $EUID == 0 ]] || { echo 'Use a disposable root container/VM.' >&2; exit 1; }
source "$SCRIPT"
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
STATE="$TMP/state"; CONFIG="$TMP/etc/config.json"; DROPIN="$TMP/dropin/eisa.conf"
UNIT="$TMP/service"; BINARY="$TMP/bin/sing-box"; OUTPUT="$TMP/output"; BBR="$TMP/bbr"
mkdir -m 700 "$STATE" "$STATE/backups" "$TMP/etc"; WORK=$(mktemp -d "$STATE/work.XXXXXX")
BASE_ACTIVE=inactive; BASE_ENABLED=not-found; DO_BBR=0
assert() { "$@" || { echo "Assertion failed: $*" >&2; exit 1; }; }
# All systemd interactions are mocked. No system changes outside TMP.
MOCK_ACTIVE=inactive; MOCK_ENABLED=not-found; MOCK_PID=123; MOCK_SOCKET_PID=123; MOCK_STOP_FAIL=0
systemctl() {
    case "$1" in
        show) case "$3" in ActiveState) echo "$MOCK_ACTIVE";; MainPID) echo "$MOCK_PID";; *) return 1;; esac;;
        is-active) [[ $MOCK_ACTIVE == active ]];;
        is-enabled) echo "$MOCK_ENABLED"; [[ $MOCK_ENABLED == enabled ]];;
        stop) if (( MOCK_STOP_FAIL )); then return 1; fi; MOCK_ACTIVE=inactive;;
        disable) MOCK_ENABLED=disabled;;
        daemon-reload) :;;
        *) echo "Unexpected mock call: $1" >&2; return 1;;
    esac
}
ss() { printf 'LISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("sing-box",pid=%s,fd=7))\n' "$MOCK_SOCKET_PID"; }
sleep() { :; }
# Snapshot/rollback: restore old bytes and mode, remove only new managed files.
printf 'original\n' > "$CONFIG"; chmod 640 "$CONFIG"; printf 'candidate\n' > "$WORK/new"
snapshot; put config "$WORK/new" 600 root; make_dir output 700 root; put link "$WORK/new" 600 root
printf 'unrelated\n' > "$OUTPUT/keep.txt"
rollback
assert grep -qx original "$CONFIG"; assert test "$(stat -c %a "$CONFIG")" = 640; assert test ! -e "$OUTPUT/vless.txt"; assert grep -qx unrelated "$OUTPUT/keep.txt"; assert test ! -e "$STATE/pending"
echo 'PASS restore bytes/mode and preserve unrelated files'
# Simulate hard interruption by discarding in-memory TX, then invoke recovery.
snapshot; put unit "$WORK/new" 644 root; mark starting; MOCK_ACTIVE=active; mark enabling; MOCK_ENABLED=enabled; TX=
recover
assert test "$MOCK_ACTIVE" = inactive; assert test "$MOCK_ENABLED" = disabled; assert test ! -e "$UNIT"; assert test ! -e "$STATE/pending"
echo 'PASS persistent crash recovery and service state rollback'
# Failed rollback keeps the journal; a later attempt can recover it.
MOCK_ENABLED=not-found; snapshot; mark starting; MOCK_ACTIVE=active; MOCK_STOP_FAIL=1
if rollback; then echo 'unexpected rollback success' >&2; exit 1; fi
assert test -d "$STATE/pending"; MOCK_STOP_FAIL=0; TX=; recover
assert test ! -e "$STATE/pending"; echo 'PASS retry failed rollback'
# A durable commit is archived, not rolled back, after a simulated interruption.
snapshot; put config "$WORK/new" 600 root; mark committed; TX=; recover
assert grep -qx candidate "$CONFIG"; assert test ! -e "$STATE/pending"
echo 'PASS commit recovery does not undo completed deployment'
# Existing running service must not be stopped on client-file repair failure.
BASE_ACTIVE=active; BASE_ENABLED=enabled; MOCK_ACTIVE=active; MOCK_ENABLED=enabled
snapshot; put yaml "$WORK/new" 600 root; rollback
assert test "$MOCK_ACTIVE" = active; assert test "$MOCK_ENABLED" = enabled; assert test ! -e "$OUTPUT/clash-verge.yaml"
echo 'PASS existing running service remains active'
# MainPID match, not process-name substring, and repeated checks.
PORT=443; MOCK_SOCKET_PID=123; health; MOCK_SOCKET_PID=1234
if health; then echo 'false positive PID' >&2; exit 1; fi
echo 'PASS stable socket-owner PID check'
# Generate only synthetic fixture credentials; validate REALITY public-key derivation
# and confirm recovery reproduces original profiles, refuses parameter changes.
REQ_IP=8.8.8.8; REQ_PORT=8443; REQ_NAME=fixture; REUSE=0
python3 - "$WORK" <<'PY'
import base64,pathlib,subprocess,sys,uuid
w=pathlib.Path(sys.argv[1]); der=subprocess.check_output(['openssl','genpkey','-algorithm','X25519','-outform','DER']); pub=subprocess.check_output(['openssl','pkey','-inform','DER','-pubout','-outform','DER'],input=der)
enc=lambda b:base64.urlsafe_b64encode(b).decode().rstrip('=')
(w/'uuid').write_text(str(uuid.uuid4())+'\n'); (w/'shortid').write_text('01234567\n'); (w/'keypair').write_text('PrivateKey: '+enc(der[-32:])+'\nPublicKey: '+enc(pub[-32:])+'\n')
PY
render; cp "$WORK/config.json" "$CONFIG"; cp "$WORK/vless.txt" "$OUTPUT/vless.txt"; cp "$WORK/clash-verge.yaml" "$OUTPUT/clash-verge.yaml"
REUSE=1; REQ_IP=; REQ_PORT=; REQ_NAME=; render
assert cmp -s "$WORK/vless.txt" "$OUTPUT/vless.txt"; assert cmp -s "$WORK/clash-verge.yaml" "$OUTPUT/clash-verge.yaml"
rm "$OUTPUT/clash-verge.yaml"; render; assert test -s "$WORK/clash-verge.yaml"
REQ_PORT=443; if render; then echo 'unexpected credential rewrite' >&2; exit 1; fi
REQ_PORT=; printf '# modified\n' >> "$OUTPUT/vless.txt"; if render; then echo 'unexpected profile overwrite' >&2; exit 1; fi
echo 'PASS credential reuse, missing-profile reconstruction, and mismatch refusal'
echo 'All 7 isolated test groups passed.'
