#!/usr/bin/env bash
# Ubuntu 22.04 / 24.04; sing-box VLESS REALITY deployment.
# sudo bash deploy.sh [--adopt-legacy|--recover-only] [public-ipv4] [port] [node-name]
# ENABLE_BBR=1 explicitly opts in to a host-wide sysctl change.
set -Eeuo pipefail
set +x
umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
export PATH
STATE=/var/lib/eisa-vless-deploy
USER_NAME=eisa-singbox
SERVICE=sing-box.service
CONFIG=/etc/sing-box/config.json
DROPIN=/etc/systemd/system/sing-box.service.d/eisa.conf
UNIT=/etc/systemd/system/sing-box.service
BINARY=/usr/local/lib/eisa-singbox/sing-box
OUTPUT=/root/eisa-node
BBR=/etc/sysctl.d/99-eisa-bbr.conf
WORK= DOWNLOAD= TX=
log() { printf '[%s] %s\n' "$1" "$2" >&2; }
die() { log ERROR "$*"; exit 1; }
exists() { [[ -e $1 || -L $1 ]]; }
flush() { sync -f "$STATE"; }
regular() { [[ -f $1 && ! -L $1 && $(stat -c '%u' -- "$1") == 0 && $((8#$(stat -c '%a' -- "$1") & 0022)) == 0 ]]; }
secure_dir() { [[ -d $1 && ! -L $1 && $(stat -c '%u' -- "$1") == 0 && $((8#$(stat -c '%a' -- "$1") & 0022)) == 0 ]]; }
private_dir() { secure_dir "$1" && [[ $(stat -c '%a' -- "$1") == 700 ]]; }
active_state() { systemctl show -p ActiveState --value "$SERVICE"; }
enabled_state() { local s; s=$(systemctl is-enabled "$SERVICE" 2>/dev/null) || :; printf '%s\n' "${s:-not-found}"; }
file_path() {
    case $1 in
        config) echo "$CONFIG";; dropin) echo "$DROPIN";; unit) echo "$UNIT";;
        binary) echo "$BINARY";; link) echo "$OUTPUT/vless.txt";; yaml) echo "$OUTPUT/clash-verge.yaml";;
        managed) echo "$STATE/managed";; bbr) echo "$BBR";; *) return 1;;
    esac
}
dir_path() {
    case $1 in
        config) dirname "$CONFIG";; dropin) dirname "$DROPIN";; binary) dirname "$BINARY";; output) echo "$OUTPUT";; *) return 1;;
    esac
}
FILES=(config dropin unit binary link yaml managed bbr)
DIRS=(config dropin binary output)
mark() { : > "$TX/$1"; flush; }
phase() { printf '%s\n' "$1" > "$TX/phase"; flush; log INFO "$1"; }
archive_tx() {
    local dest
    dest=$(mktemp -d "$STATE/backups/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || return 1
    mv -T -- "$TX" "$dest/transaction" || return 1
    flush || return 1
    TX=
    log INFO "Transaction record: $dest/transaction"
}
snapshot() {
    local p k stage
    stage="$WORK/snapshot"
    mkdir -m 700 "$stage" "$stage/files" "$stage/dirty" "$stage/dirs" "$stage/expected" || return 1
    for k in "${FILES[@]}"; do
        p=$(file_path "$k")
        # The existing standalone binary is never replaced by this version.
        [[ $k != binary ]] || continue
        if exists "$p"; then
            regular "$p" || die "Unsafe file: $p"
            cp -a -- "$p" "$stage/files/$k" || return 1
        fi
    done
    printf '%s\n' "$BASE_ACTIVE" > "$stage/active"
    printf '%s\n' "$BASE_ENABLED" > "$stage/enabled"
    if [[ $DO_BBR == 1 ]]; then
        sysctl -n net.core.default_qdisc > "$stage/qdisc" || return 1
        sysctl -n net.ipv4.tcp_congestion_control > "$stage/congestion" || return 1
    fi
    printf 'prepared\n' > "$stage/phase"
    # Journal must be durable before any managed resource is changed.
    flush || return 1
    mv -T -- "$stage" "$STATE/pending" || return 1
    TX="$STATE/pending"
    flush
}
make_dir() {
    local k=$1 mode=$2 group=$3 p
    p=$(dir_path "$k")
    if exists "$p"; then secure_dir "$p" || die "Unsafe directory: $p"; return; fi
    mark "dirs/$k"
    mkdir -m "$mode" -- "$p"
    chown "root:$group" -- "$p"
    sync -f "$(dirname "$p")"
    flush
}
put() {
    local k=$1 source=$2 mode=$3 group=$4 p tmp
    p=$(file_path "$k"); tmp="$p.eisa-txn-tmp"
    if [[ -f $TX/files/$k ]]; then
        regular "$p" && cmp -s "$p" "$TX/files/$k" && [[ $(stat -c '%u:%g:%a' "$p") == "$(stat -c '%u:%g:%a' "$TX/files/$k")" ]] || die "Destination changed after backup: $p"
    else
        ! exists "$p" || die "Unexpected destination appeared: $p"
    fi
    ! exists "$tmp" || die "Unexpected temporary file: $tmp"
    sha256sum -- "$source" | awk '{print $1}' > "$TX/expected/$k"
    mark "dirty/$k"
    install -m "$mode" -o root -g "$group" -- "$source" "$tmp"
    mv -fT -- "$tmp" "$p"
    sync -f "$(dirname "$p")"
}
restore_file() {
    local k=$1 p tmp
    p=$(file_path "$k") || return 1; tmp="$p.eisa-txn-tmp"
    if [[ ! -d $(dirname "$p") ]]; then
        [[ ! -e $TX/files/$k ]] && ! exists "$p" && ! exists "$tmp"
        return
    fi
    if exists "$p"; then
        regular "$p" || return 1
        local actual expected
        actual=$(sha256sum -- "$p" | awk '{print $1}') || return 1
        expected=$(cat "$TX/expected/$k") || return 1
        if [[ $actual != "$expected" ]]; then
            [[ -f $TX/files/$k ]] && cmp -s "$p" "$TX/files/$k" || return 1
        fi
    fi
    if exists "$tmp"; then regular "$tmp" && rm -f -- "$tmp" || return 1; fi
    if [[ -f $TX/files/$k ]]; then
        cp -a -- "$TX/files/$k" "$tmp" && mv -fT -- "$tmp" "$p" || return 1
    else
        rm -f -- "$p" || return 1
    fi
    sync -f "$(dirname "$p")"
}
rollback() {
    local k p now bad=0
    log WARN 'Rolling back incomplete transaction (credentials are not printed).'
    # Only stop/disable a service if this transaction attempted that action.
    if [[ -f $TX/starting && $(cat "$TX/active") != active ]]; then
        now=$(active_state) || return 1
        if [[ $now != inactive ]]; then systemctl stop "$SERVICE" || return 1; fi
    fi
    if [[ -f $TX/enabling && $(cat "$TX/enabled") != enabled ]]; then
        now=$(enabled_state)
        case $now in enabled|enabled-runtime) systemctl disable "$SERVICE" || return 1;; disabled|not-found) :;; *) return 1;; esac
    fi
    if [[ -f $TX/bbr-runtime ]]; then
        sysctl -w "net.core.default_qdisc=$(cat "$TX/qdisc")" >/dev/null || bad=1
        sysctl -w "net.ipv4.tcp_congestion_control=$(cat "$TX/congestion")" >/dev/null || bad=1
    fi
    for k in "${FILES[@]}"; do
        if [[ -f $TX/dirty/$k ]]; then restore_file "$k" || { log ERROR "Restore failed: $k"; bad=1; }; fi
    done
    if [[ -f $TX/dirty/unit || -f $TX/dirty/dropin || -f $TX/starting ]]; then
        systemctl daemon-reload || bad=1
    fi
    for k in "${DIRS[@]}"; do
        if [[ -f $TX/dirs/$k ]]; then
            p=$(dir_path "$k") || return 1
            if exists "$p"; then
                secure_dir "$p" || return 1
                # Never recursively delete data or files created by another process.
                rmdir -- "$p" 2>/dev/null || log WARN "Retained non-empty directory: $p"
            fi
        fi
    done
    (( bad == 0 )) || return 1
    mark rolled-back || return 1
    archive_tx
}
recover() {
    if ! exists "$STATE/pending"; then return 0; fi
    TX="$STATE/pending"
    private_dir "$TX" || die 'Unsafe pending transaction.'
    [[ -f $TX/active && -f $TX/enabled && -d $TX/files && -d $TX/dirty && -d $TX/dirs && -d $TX/expected ]] || die 'Incomplete journal; preserve it and inspect manually.'
    if [[ -f $TX/committed || -f $TX/rolled-back ]]; then archive_tx || die 'Could not archive completed transaction.'
    else rollback || die 'Rollback incomplete; journal retained. Fix the reported error and retry --recover-only.'; fi
}
finish() {
    local rc=$?
    trap - EXIT ERR INT TERM HUP
    set +e
    if [[ -n $TX && -d $TX ]]; then
        if [[ -f $TX/committed || -f $TX/rolled-back ]]; then archive_tx || rc=1
        else rollback || { log ERROR "Rollback incomplete; retain $STATE/pending"; rc=1; }; fi
    fi
    if [[ -n $WORK && -d $WORK ]]; then rm -rf --one-file-system -- "$WORK"; fi
    if [[ -n $DOWNLOAD && -d $DOWNLOAD ]]; then rm -rf --one-file-system -- "$DOWNLOAD"; fi
    exit "$rc"
}
account_ok() {
    local g u name pw gid members uid ugid home shell gecos
    g=$(getent group "$USER_NAME") || return 1
    IFS=: read -r name pw gid members <<< "$g"
    [[ $name == "$USER_NAME" && $gid =~ ^[0-9]+$ && $gid -gt 0 && $gid -lt 1000 && -z $members ]] || return 1
    # No other account may share this dedicated primary group.
    getent passwd | awk -F: -v g="$gid" -v u="$USER_NAME" '$4==g && $1!=u {bad=1} END {exit bad}' || return 1
    if u=$(getent passwd "$USER_NAME"); then
        IFS=: read -r name pw uid ugid gecos home shell <<< "$u"
        [[ $name == "$USER_NAME" && $uid =~ ^[0-9]+$ && $uid -gt 0 && $uid -lt 1000 && $ugid == "$gid" && $home == /var/lib/sing-box && $shell == /usr/sbin/nologin ]] || return 1
        [[ $(id -G "$USER_NAME") == "$gid" ]] || return 1
        [[ $(passwd -S "$USER_NAME" | awk '{print $2}') == L ]] || return 1
    fi
}
ensure_account() {
    # Intentionally retain verified, locked system accounts across failed runs;
    # deleting a UID could orphan service-owned files. Record intent first.
    if ! exists "$STATE/account-intent"; then
        if exists "$STATE/account-intent.tmp"; then regular "$STATE/account-intent.tmp" || die 'Unsafe account intent temporary file.'; fi
        printf 'eisa-service-account-v1\n' > "$STATE/account-intent.tmp"
        mv -T -- "$STATE/account-intent.tmp" "$STATE/account-intent"
        flush
    fi
    getent group "$USER_NAME" >/dev/null || groupadd --system "$USER_NAME"
    account_ok || die 'Existing service group/account does not match the dedicated account.'
    getent passwd "$USER_NAME" >/dev/null || useradd --system --gid "$USER_NAME" --home-dir /var/lib/sing-box --no-create-home --shell /usr/sbin/nologin "$USER_NAME"
    account_ok || die 'Service account validation failed.'
}
unit_body() {
    cat <<EOF
[Service]
User=$USER_NAME
Group=$USER_NAME
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
StateDirectory=sing-box
ExecStart=
ExecStart=$BIN -D /var/lib/sing-box -c $CONFIG run
EOF
}
standalone_unit() {
    printf '[Unit]\nDescription=sing-box (EISA managed)\nAfter=network-online.target\nWants=network-online.target\n\n'
    unit_body
    printf 'Restart=on-failure\nRestartSec=3s\n\n[Install]\nWantedBy=multi-user.target\n'
}
package_default() {
    local md5
    [[ -f $CONFIG ]] || return 1
    md5=$(dpkg-query -W -f='${Conffiles}\n' sing-box | awk -v p="$CONFIG" '$1==p {print $2}') || return 1
    [[ $md5 =~ ^[0-9a-f]{32}$ && $(md5sum "$CONFIG" | awk '{print $1}') == "$md5" ]]
}
unit_matches() {
    local fragment drops
    fragment=$(systemctl show -p FragmentPath --value "$SERVICE") || return 1
    drops=$(systemctl show -p DropInPaths --value "$SERVICE") || return 1
    if [[ $MODE == standalone ]]; then [[ $fragment == "$UNIT" && -z $drops ]] || return 1
    else [[ $fragment == /lib/systemd/system/sing-box.service || $fragment == /usr/lib/systemd/system/sing-box.service ]] && [[ $drops == "$DROPIN" ]] || return 1; fi
    [[ $(systemctl show -p User --value "$SERVICE") == "$USER_NAME" && $(systemctl show -p Group --value "$SERVICE") == "$USER_NAME" ]]
}
health() {
    local pid last= stable=0 i sockets
    for ((i=0;i<20;i++)); do
        pid=$(systemctl show -p MainPID --value "$SERVICE") || return 1
        sockets=$(ss -H -ltnp "sport = :$PORT") || return 1
        if systemctl is-active --quiet "$SERVICE" && [[ $pid =~ ^[1-9][0-9]*$ ]] && grep -Eq "pid=$pid([,)])" <<< "$sockets"; then
            if [[ $last == "$pid" ]]; then stable=$((stable+1)); else stable=1; fi
            (( stable < 3 )) || return 0
        else stable=0; fi
        last=$pid
        sleep 1
    done
    return 1
}
stage_binary() {
    # Fetch the signed official APT package without running package maintainer
    # scripts, modifying host APT sources, or auto-starting a default service.
    DOWNLOAD=$(mktemp -d /var/tmp/eisa-singbox.XXXXXX)
    chmod 755 "$DOWNLOAD"
    printf '%s\n' "$DOWNLOAD" > "$WORK/download-dir"
    mkdir -m 755 "$DOWNLOAD/lists"
    curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 https://sing-box.app/gpg.key -o "$DOWNLOAD/key.asc"
    chmod 644 "$DOWNLOAD/key.asc"
    cat > "$DOWNLOAD/sagernet.sources" <<EOF
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: $DOWNLOAD/key.asc
EOF
    chmod 644 "$DOWNLOAD/sagernet.sources"
    local -a opts=(-o "Dir::Etc::sourcelist=$DOWNLOAD/sagernet.sources" -o Dir::Etc::sourceparts=- -o "Dir::State::lists=$DOWNLOAD/lists" -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= -o APT::Get::AllowUnauthenticated=false)
    apt-get "${opts[@]}" -o APT::Update::Error-Mode=any update
    (cd "$DOWNLOAD" && apt-get "${opts[@]}" download sing-box)
    local -a debs=("$DOWNLOAD"/sing-box_*.deb)
    [[ ${#debs[@]} == 1 && -f ${debs[0]} ]] || die 'Expected exactly one signed sing-box package.'
    [[ $(dpkg-deb -f "${debs[0]}" Package) == sing-box ]] || die 'Unexpected package name.'
    dpkg-deb -x "${debs[0]}" "$WORK/unpack"
    STAGED_BIN="$WORK/unpack/usr/bin/sing-box"
    regular "$STAGED_BIN" && [[ -x $STAGED_BIN ]] || die 'Package binary missing or unsafe.'
    "$STAGED_BIN" version >/dev/null
}
render() {
    # Read credentials exclusively from protected files, never command arguments.
    python3 - "$WORK" "$CONFIG" "$OUTPUT" "$REUSE" "$REQ_IP" "$REQ_PORT" "$REQ_NAME" <<'PY'
import base64, ipaddress, json, pathlib, re, subprocess, sys, uuid
w, c, o = map(pathlib.Path, sys.argv[1:4]); reuse = sys.argv[4] == '1'
ip, port, name = sys.argv[5:8]
sni = 'www.cloudflare.com'
def fail(): raise ValueError('configuration or credential mismatch')
def read(p): return p.read_text(encoding='utf-8')
try:
    if reuse:
        old = json.loads(read(c)); i = old['inbounds'][0]; u = i['users'][0]; r = i['tls']['reality']
        old_ip = old['route']['rules'][2]['ip_cidr'][2].removesuffix('/32')
        if (ip and ip != old_ip) or (port and int(port) != i['listen_port']): fail()
        ip, port = old_ip, i['listen_port']; uid, private, short = u['uuid'], r['private_key'], r['short_id'][0]
        if (o/'vless.txt').exists():
            old_name = read(o/'vless.txt').strip().rsplit('#', 1)[-1]
        elif (o/'clash-verge.yaml').exists():
            old_name = re.search(r'^  - name: "([A-Za-z0-9._-]+)"$', read(o/'clash-verge.yaml'), re.M).group(1)
        else: old_name = name or ip
        if name and name != old_name: fail()
        name = old_name
    else:
        uid = read(w/'uuid').strip(); short = read(w/'shortid').strip(); port = int(port or '443'); name = name or ip
        keys = dict(line.split(':', 1) for line in read(w/'keypair').splitlines() if ':' in line)
        private = keys['PrivateKey'].strip()
    addr = ipaddress.IPv4Address(ip)
    if not addr.is_global or addr.is_multicast or addr.is_reserved or not isinstance(port, int) or not 1 <= port <= 65535: fail()
    if not re.fullmatch(r'[A-Za-z0-9._-]+', name) or str(uuid.UUID(uid)).lower() != uid.lower() or not re.fullmatch(r'[0-9a-fA-F]{8}', short) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', private): fail()
    raw = base64.urlsafe_b64decode(private+'=')
    if len(raw) != 32: fail()
    der = subprocess.check_output(['openssl','pkey','-inform','DER','-pubout','-outform','DER'], input=bytes.fromhex('302e020100300506032b656e04220420')+raw, stderr=subprocess.DEVNULL)
    prefix = bytes.fromhex('302a300506032b656e032100')
    if not der.startswith(prefix) or len(der) != len(prefix)+32: fail()
    public = base64.urlsafe_b64encode(der[len(prefix):]).decode().rstrip('=')
    if not reuse and public != keys['PublicKey'].strip(): fail()
    config = {'log':{'level':'warn','timestamp':True},'dns':{'servers':[{'type':'local','tag':'local'}],'final':'local'},'inbounds':[{'type':'vless','tag':'vless-in','listen':'0.0.0.0','listen_port':port,'users':[{'name':'admin','uuid':uid,'flow':'xtls-rprx-vision'}],'tls':{'enabled':True,'server_name':sni,'reality':{'enabled':True,'handshake':{'server':sni,'server_port':443},'private_key':private,'short_id':[short]}}}],'outbounds':[{'type':'direct','tag':'direct'}],'route':{'default_domain_resolver':'local','rules':[{'action':'resolve','server':'local'},{'ip_is_private':True,'action':'reject'},{'ip_cidr':['169.254.0.0/16','100.64.0.0/10',ip+'/32'],'action':'reject'}],'final':'direct'}}
    if reuse and old != config: fail()
    link = f'vless://{uid}@{ip}:{port}?type=tcp&security=reality&encryption=none&flow=xtls-rprx-vision&pbk={public}&fp=chrome&sni={sni}&sid={short}#{name}\n'
    yaml = f'''# Generated profile for Clash Verge Rev / Mihomo
ipv6: false
allow-lan: false
mode: rule
proxies:
  - name: "{name}"
    type: vless
    server: "{ip}"
    port: {port}
    uuid: "{uid}"
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: "{sni}"
    client-fingerprint: chrome
    skip-cert-verify: false
    reality-opts:
      public-key: "{public}"
      short-id: "{short}"
proxy-groups:
  - name: "Proxy"
    type: select
    proxies:
      - "{name}"
      - DIRECT
rules:
  - DOMAIN-SUFFIX,lan,DIRECT
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - MATCH,Proxy
'''
    for filename, content in [('vless.txt',link),('clash-verge.yaml',yaml)]:
        target = o/filename
        if target.exists() and (not reuse or target.read_bytes() != content.encode()): fail()
        (w/filename).write_text(content, encoding='utf-8')
    (w/'config.json').write_text(json.dumps(config, indent=2)+'\n', encoding='utf-8')
    (w/'meta').write_text(f'{ip}\n{port}\n{name}\n', encoding='utf-8')
except Exception:
    sys.exit('Configuration, arguments or credential validation failed; existing files were not overwritten.')
PY
}
main() {
    local adopt=0 recovery=0 package=0 known=0 k p frag drops status bbr_setting config_hash= repair_perms=0
    local -a meta
    while [[ ${1:-} == --* ]]; do
        case $1 in --adopt-legacy) adopt=1;; --recover-only) recovery=1;; --help) echo 'Usage: sudo bash deploy.sh [--adopt-legacy|--recover-only] [public-ipv4] [port] [node-name]'; return;; *) die "Unknown option: $1";; esac; shift
    done
    (( $# <= 3 )) || die 'Too many arguments.'
    REQ_IP=${1:-}; REQ_PORT=${2:-}; REQ_NAME=${3:-}
    [[ -z $REQ_PORT || $REQ_PORT =~ ^[0-9]{1,5}$ ]] || die 'Invalid port.'
    if [[ -n $REQ_PORT ]]; then REQ_PORT=$((10#$REQ_PORT)); ((REQ_PORT>=1 && REQ_PORT<=65535)) || die 'Invalid port.'; fi
    [[ -z $REQ_NAME || $REQ_NAME =~ ^[A-Za-z0-9._-]+$ ]] || die 'Invalid node name.'
    [[ $EUID == 0 ]] || die 'Run with sudo.'
    source /etc/os-release
    [[ ${ID:-} == ubuntu && ( ${VERSION_ID:-} == 22.04 || ${VERSION_ID:-} == 24.04 ) ]] || die 'Ubuntu 22.04 or 24.04 required.'
    command -v systemctl >/dev/null && command -v ss >/dev/null && command -v flock >/dev/null || die 'systemd, iproute2 and flock required.'
    systemctl show-environment >/dev/null || die 'Running systemd required.'
    if ! exists "$STATE"; then mkdir -m 700 -- "$STATE"; fi
    private_dir "$STATE" || die 'Unsafe state directory.'
    if exists "$STATE/lock"; then regular "$STATE/lock" || die 'Unsafe lock.'; fi
    exec 9>"$STATE/lock"; flock -n 9 || die 'Another deployment is running.'
    if ! exists "$STATE/backups"; then mkdir -m 700 "$STATE/backups"; fi
    private_dir "$STATE/backups" || die 'Unsafe backup directory.'
    # Recovery runs before normal collision detection.
    recover
    trap finish EXIT
    trap 'log ERROR "Failure at line $LINENO (credentials suppressed)"' ERR
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    (( recovery == 0 )) || { log INFO 'Recovery complete.'; return; }
    # Clean abandoned private staging directories only while holding the lock.
    for p in "$STATE"/work.*; do
        [[ -d $p ]] || continue
        private_dir "$p" || die "Unsafe abandoned staging directory: $p"
        if [[ -f $p/download-dir ]]; then
            local old_download
            old_download=$(cat "$p/download-dir")
            if [[ $old_download =~ ^/var/tmp/eisa-singbox\.[A-Za-z0-9]{6}$ ]] && secure_dir "$old_download"; then rm -rf --one-file-system -- "$old_download"; fi
        fi
        rm -rf --one-file-system -- "$p"
    done
    WORK=$(mktemp -d "$STATE/work.XXXXXX")
    for k in "${DIRS[@]}"; do p=$(dir_path "$k"); if exists "$p"; then secure_dir "$p" || die "Unsafe directory: $p"; fi; done
    if exists "$OUTPUT"; then private_dir "$OUTPUT" || die 'Output directory must be root-owned mode 700.'; fi
    for k in "${FILES[@]}"; do
        p=$(file_path "$k"); if exists "$p"; then regular "$p" || die "Unsafe file: $p"; fi
        ! exists "$p.eisa-txn-tmp" || die "Unowned temporary file: $p.eisa-txn-tmp"
    done
    for p in "$OUTPUT/vless.txt" "$OUTPUT/clash-verge.yaml"; do if exists "$p"; then [[ $(stat -c '%a' "$p") == 600 ]] || die 'Existing client profile is not mode 600.'; fi; done
    BASE_ACTIVE=$(active_state); BASE_ENABLED=$(enabled_state)
    case $BASE_ACTIVE in active|inactive|failed) :;; *) die "Service is in transitional state: $BASE_ACTIVE";; esac
    case $BASE_ENABLED in enabled|disabled|not-found) :;; *) die "Unsupported service enable state: $BASE_ENABLED";; esac
    frag=$(systemctl show -p FragmentPath --value "$SERVICE"); drops=$(systemctl show -p DropInPaths --value "$SERVICE")
    status=$(dpkg-query -W -f='${Status}' sing-box 2>/dev/null) || :
    if [[ $status == 'install ok installed' ]]; then package=1; elif [[ -n $status && $status != 'deinstall ok config-files' ]]; then die 'Interrupted dpkg transaction; repair package manager first.'; fi
    MODE=standalone; REUSE=0; BIN=$BINARY; STAGED_BIN=
    if exists "$STATE/managed"; then
        MODE=$(cat "$STATE/managed"); known=1
        [[ $MODE == standalone || $MODE == package ]] || die 'Unknown managed installation type.'
    elif exists "$DROPIN"; then
        MODE=package; known=1
    elif (( package )); then
        (( adopt )) || die 'Unmanaged sing-box package found; use --adopt-legacy only for an interrupted old deployment.'
        [[ $BASE_ACTIVE != active ]] || die 'Refusing to adopt a running unmanaged service.'
        MODE=package
    fi
    if [[ $MODE == package ]]; then
        (( package )) || die 'Expected installed sing-box package.'
        BIN=$(command -v sing-box) || die 'Missing package binary.'
        regular "$BIN" && [[ -x $BIN ]] && dpkg-query -S "$BIN" 2>/dev/null | grep -q '^sing-box: ' || die 'Unexpected package binary.'
        [[ ! -e $UNIT && ! -L $UNIT && ! -e $BINARY && ! -L $BINARY ]] || die 'Unexpected standalone unit/binary.'
        [[ $frag == /lib/systemd/system/sing-box.service || $frag == /usr/lib/systemd/system/sing-box.service ]] || die 'Unexpected package unit.'
        [[ -z $drops || $drops == "$DROPIN" ]] || die 'Unmanaged systemd overrides detected.'
        unit_body > "$WORK/dropin"
        if exists "$DROPIN"; then cmp -s "$DROPIN" "$WORK/dropin" || die 'Existing override differs from the original managed override.'; else (( adopt )) || die 'Missing override; explicit legacy adoption required.'; fi
        if exists "$CONFIG"; then
            if (( !known )) && package_default; then REUSE=0; else REUSE=1; fi
        else
            (( !known && adopt )) || die 'Managed configuration is missing; restore it from backup first.'
            [[ $BASE_ACTIVE != active ]] || die 'Running service with missing configuration; refusing changes.'
        fi
    elif (( known )); then
        (( !package )) && ! command -v sing-box >/dev/null || die 'Conflicting package/binary detected.'
        regular "$BINARY" && [[ -x $BINARY ]] && regular "$CONFIG" && regular "$UNIT" && ! exists "$DROPIN" || die 'Managed files missing or conflicting; restore backup manually.'
        standalone_unit > "$WORK/unit"
        cmp -s "$UNIT" "$WORK/unit" && [[ -z $drops && $frag == "$UNIT" ]] || die 'Standalone unit or overrides differ.'
        REUSE=1
    else
        (( !package )) && ! command -v sing-box >/dev/null || die 'Unmanaged sing-box binary found.'
        [[ $BASE_ACTIVE == inactive && $BASE_ENABLED == not-found && -z $frag && -z $drops ]] || die 'Unmanaged service detected.'
        for p in "$UNIT" "$DROPIN" "$BINARY" "$CONFIG"; do ! exists "$p" || die "Unowned resource: $p"; done
        standalone_unit > "$WORK/unit"
    fi
    if (( REUSE )); then
        if [[ $(stat -c '%a' "$CONFIG") != 640 ]] || ! getent group "$USER_NAME" >/dev/null || [[ $(stat -c '%g' "$CONFIG") != "$(getent group "$USER_NAME" | cut -d: -f3)" ]]; then
            [[ $MODE == package && $adopt == 1 && $BASE_ACTIVE != active ]] || die 'Existing configuration permissions differ; explicit inactive legacy adoption required.'
            repair_perms=1
        fi
        config_hash=$(sha256sum -- "$CONFIG" | awk '{print $1}')
    fi
    if (( !REUSE )); then
        ! exists "$OUTPUT/vless.txt" && ! exists "$OUTPUT/clash-verge.yaml" || die 'Existing client credentials but no matching server configuration; restore server backup.'
    fi
    if getent passwd "$USER_NAME" >/dev/null || getent group "$USER_NAME" >/dev/null; then
        (( known || adopt )) || [[ -f $STATE/account-intent && $(cat "$STATE/account-intent") == eisa-service-account-v1 ]] || die 'Unowned service account; explicit legacy adoption required.'
        account_ok || die 'Service account/group is not a dedicated locked system account.'
    fi
    if exists /var/lib/sing-box; then
        [[ -d /var/lib/sing-box && ! -L /var/lib/sing-box ]] || die 'Unsafe service state directory.'
        getent passwd "$USER_NAME" >/dev/null && [[ $(stat -c '%u' /var/lib/sing-box) == "$(id -u "$USER_NAME")" ]] || die 'Existing service state has unknown ownership.'
    fi
    if [[ $BASE_ACTIVE == active ]]; then
        (( REUSE && known )) && unit_matches || die 'Running service ownership cannot be verified.'
        getent passwd "$USER_NAME" >/dev/null || die 'Running service account missing.'
    fi
    export DEBIAN_FRONTEND=noninteractive
    if ! command -v curl >/dev/null || ! command -v python3 >/dev/null || ! command -v openssl >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
        log INFO 'Installing missing host dependencies (not removed on rollback).'
        apt-get update; apt-get install -y --no-install-recommends curl ca-certificates openssl python3
    fi
    if [[ $MODE == standalone && $known == 0 ]]; then stage_binary; else STAGED_BIN=$BIN; fi
    if (( !REUSE )); then
        if [[ -z $REQ_IP ]]; then REQ_IP=$(curl -4fsS --retry 2 --connect-timeout 5 --max-time 10 https://api.ipify.org) || die 'Supply the public IPv4 manually.'; fi
        "$STAGED_BIN" generate uuid > "$WORK/uuid" 2>/dev/null
        "$STAGED_BIN" generate reality-keypair > "$WORK/keypair" 2>/dev/null
        openssl rand -hex 4 > "$WORK/shortid"
    fi
    render
    mapfile -t meta < "$WORK/meta"; PORT=${meta[1]}; PUBLIC_IP=${meta[0]}; NODE_NAME=${meta[2]}
    if [[ $BASE_ACTIVE == active ]]; then
        runuser -u "$USER_NAME" -- "$BIN" check -c "$CONFIG" >/dev/null 2>&1 || die 'Existing configuration check failed; running service left untouched.'
        health || die 'Running service is unhealthy; no changes made.'
    else
        [[ -z $(ss -H -ltn "sport = :$PORT") ]] || die "TCP port $PORT is occupied; no process was stopped."
    fi
    # Validate candidate before publishing. For existing nodes the live config is never rewritten.
    "$STAGED_BIN" check -c "$WORK/config.json" >/dev/null 2>&1 || die 'Candidate sing-box config validation failed.'
    DO_BBR=0; bbr_setting=${ENABLE_BBR:-0}
    [[ $bbr_setting == 0 || $bbr_setting == 1 ]] || die 'ENABLE_BBR must be 0 or 1.'
    if [[ $bbr_setting == 1 ]]; then
        if exists "$BBR"; then log WARN 'Existing BBR file left untouched.'
        else
            modprobe tcp_bbr 2>/dev/null || :
            if sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then DO_BBR=1; else log WARN 'BBR unavailable; skipped.'; fi
        fi
    fi
    [[ $(active_state) == "$BASE_ACTIVE" && $(enabled_state) == "$BASE_ENABLED" ]] || die 'Service state changed during preparation; retry after investigation.'
    if (( REUSE )); then [[ $(sha256sum -- "$CONFIG" | awk '{print $1}') == "$config_hash" ]] || die 'Server configuration changed during preparation.'; render; fi
    if [[ $MODE == package && $REUSE == 0 ]] && exists "$CONFIG"; then package_default || die 'Package config changed during preparation.'; fi
    if [[ $BASE_ACTIVE == active && $BASE_ENABLED == enabled && $DO_BBR == 0 ]] && exists "$STATE/managed" && exists "$OUTPUT/vless.txt" && exists "$OUTPUT/clash-verge.yaml"; then
        printf 'Existing deployment healthy: %s (%s:%s); no configuration or credentials changed.\n' "$NODE_NAME" "$PUBLIC_IP" "$PORT"
        return
    fi
    snapshot
    phase 'Preparing managed resources'
    ensure_account
    if [[ $MODE == standalone && $known == 0 ]]; then
        make_dir binary 755 root; put binary "$STAGED_BIN" 755 root
        put unit "$WORK/unit" 644 root
    elif [[ $MODE == package ]] && ! exists "$DROPIN"; then
        make_dir dropin 755 root; put dropin "$WORK/dropin" 644 root
    fi
    if (( !REUSE )); then make_dir config 750 "$USER_NAME"; put config "$WORK/config.json" 640 "$USER_NAME"; elif (( repair_perms )); then put config "$CONFIG" 640 "$USER_NAME"; fi
    runuser -u "$USER_NAME" -- "$BIN" check -c "$CONFIG" >/dev/null 2>&1 || die 'Service-account config validation failed.'
    phase 'Validating service'
    if [[ $BASE_ACTIVE != active ]]; then
        systemctl daemon-reload
        unit_matches || die 'Loaded unit does not match managed service.'
        [[ -z $(ss -H -ltn "sport = :$PORT") ]] || die "TCP port $PORT became occupied."
        mark starting; systemctl start "$SERVICE"
    fi
    health || die 'Service failed stable MainPID/listener health check; inspect journalctl -u sing-box.'
    if [[ $BASE_ENABLED != enabled ]]; then mark enabling; systemctl enable "$SERVICE"; fi
    [[ $(enabled_state) == enabled ]] || die 'Service was not persistently enabled.'
    if (( DO_BBR )); then
        printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > "$WORK/bbr"
        put bbr "$WORK/bbr" 644 root; mark bbr-runtime; sysctl -p "$BBR" >/dev/null
    fi
    phase 'Publishing client files'
    make_dir output 700 root
    if ! exists "$OUTPUT/vless.txt"; then put link "$WORK/vless.txt" 600 root; fi
    if ! exists "$OUTPUT/clash-verge.yaml"; then put yaml "$WORK/clash-verge.yaml" 600 root; fi
    if ! exists "$STATE/managed"; then printf '%s\n' "$MODE" > "$WORK/managed"; put managed "$WORK/managed" 600 root; fi
    health || die 'Final service health check failed.'
    mark committed
    archive_tx || die 'Deployment committed but archive failed; run --recover-only.'
    printf 'Local deployment healthy: %s (%s:%s)\nProfiles: %s/vless.txt and %s/clash-verge.yaml\n' "$NODE_NAME" "$PUBLIC_IP" "$PORT" "$OUTPUT" "$OUTPUT"
    printf 'Credentials are not printed. Verify cloud firewall and test from an external client.\n'
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
