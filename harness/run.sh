#!/usr/bin/env bash
# =============================================================================
#  🐼 BambuMqttProxy-Proxmox – Mock-Harness
#  Testet install/bambu-mqtt-proxy.sh End-to-End gegen gemockte Proxmox-/
#  Container-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/qm/pveam/pvesm/curl/apt/systemctl/useradd/id/chown/git/go/... Mocks
#   - das In-Container-Setup läuft ECHT (Pfade via pct-exec-Rewrite auf den
#     Mock-Root; apt, git, Go-Build, systemctl, curl gemockt; Dateien, Rechte,
#     YAML, systemd-Unit werden real erzeugt und geprüft)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install/bambu-mqtt-proxy.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/bambu-proxy-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"                       # Mock-Status (CT-Liste, Calls, Schalter)
HOSTBIN="$MK/bin-host"               # Mocks für das HOST-Script
INNERBIN="$MK/bin-inner"             # Mocks für pct exec (im CT)
CASES="$MK/cases"
mkdir -p "$HS/templates" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc/systemd/system" "$MK/etc/ssl/certs" "$MK/etc/dhcp" \
    "$MK/root" "$MK/var/log" "$MK/tmp" "$MK/usr/local/bin" "$MK/opt"
CT_IP="10.120.5.42"

echo "$CT_IP" > "$HS/ct_ip"
echo "x86_64" > "$HS/uname_m"
: > "$HS/ct_list"
: > "$HS/qm_list"
echo "getent_mode=ok" > "$HS/getent_mode"
touch "$MK/etc/ssl/certs/ca-certificates.crt"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }

assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_out_re() {
    if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
    else fail "Ausgabe matcht NICHT: $1"; fi
}
assert_file() {
    if [[ -e "$1" ]]; then pass "Datei: ${1#"$MK"}"
    else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_no_file() {
    if [[ ! -e "$1" ]]; then pass "Datei fehlt (korrekt): ${1#"$MK"}"
    else fail "Datei existiert (sollte nicht): ${1#"$MK"}"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_perm() {
    local path="$1" want="$2" got
    got=$(stat -c '%a' "$path" 2>/dev/null || echo "fehlt")
    if [[ "$got" == "$want" ]]; then pass "$(basename "$path") Rechte $got"
    else fail "$(basename "$path") Rechte $got, erwartet $want"; fi
}
assert_calls() { # COUNT needle in calls.log
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
    local needle="$1" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "Calls 0: $needle"
    else fail "Calls >0 (unerwartet): $needle (ist $got)"; fi
}
assert_apt() {
    if /bin/grep -qx -- "$1" "$HS/apt_packages.log" 2>/dev/null; then pass "apt-Paket: $1"
    else fail "apt-Paket fehlt: $1"; fi
}
assert_no_apt() {
    if /bin/grep -qx -- "$1" "$HS/apt_packages.log" 2>/dev/null; then fail "apt-Paket unerwartet: $1"
    else pass "apt-Paket nicht installiert (korrekt): $1"; fi
}
dump_case() {
    echo "---- out.log ($CUR_NAME) ----"; tail -n 80 "$CUR_DIR/out.log" 2>/dev/null
    echo "---- calls.log ----"; tail -n 40 "$HS/calls.log" 2>/dev/null
}

# ── Mock-Umgebung (env -i: Profil-Funktionen wie grep→ugrep meiden) ────────
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
REAL_SLEEP=$(realbin sleep)
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname hostname wc sleep sha256sum ln base64
ln -sf "$MK/mock-uname" "$HOSTBIN/uname"
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$MK/mock-qm"    "$HOSTBIN/qm"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"

# Inner-Fakebin: nacktes Debian simulieren (KEIN curl/git/ffmpeg am Anfang)
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64 mktemp sha256sum
ln -sf "$MK/mock-uname"      "$INNERBIN/uname"
ln -sf "$MK/mock-sleep"      "$INNERBIN/sleep"
ln -sf "$MK/mock-aptget"     "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl"  "$INNERBIN/systemctl"
ln -sf "$MK/mock-journalctl" "$INNERBIN/journalctl"
ln -sf "$MK/mock-ip"         "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"   "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"     "$INNERBIN/getent"
ln -sf "$MK/mock-useradd"    "$INNERBIN/useradd"
ln -sf "$MK/mock-groupadd"   "$INNERBIN/groupadd"
ln -sf "$MK/mock-id"         "$INNERBIN/id"
ln -sf "$MK/mock-chown"      "$INNERBIN/chown"
ln -sf "$MK/mock-go"         "$INNERBIN/go"

seed_inner_tools() {
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-git"    "$INNERBIN/git"
    ln -sf "$MK/mock-ffmpeg" "$INNERBIN/ffmpeg"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/git" "$INNERBIN/ffmpeg"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-ffmpeg" <<'EOF'
#!/usr/bin/env bash
echo "ffmpeg mock"
exit 0
EOF

cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
if [[ "${1:-}" == "-m" && -f "$HS/uname_m" ]]; then
    cat "$HS/uname_m"
    exit 0
fi
exec /bin/uname "$@"
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    config)
        [[ -f "$HS/ct_${id}.status" ]] || exit 2
        echo "hostname: $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)"
        exit 0 ;;
    create)
        echo "pct create $id $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; printf 'ARGS=%s\n' "$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        if [[ -f "$HS/spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            /bin/sed -i "s|^$id .*|$id stopped $hostname|" "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            exit 0
        fi
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        if [[ -f "$HS/spawn_fail" ]]; then
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            exit 1
        fi
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname" "$HS/service_active"
        exit 0 ;;
    push)
        src="$1"; dst="$2"
        mkdir -p "$MK$(dirname "$dst")"
        cp "$src" "$MK$dst"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ $# -gt 0 && "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            case "$a" in *"$MK"*) printf '%s' "$a"; return ;; esac
            a="${a//\/opt\/bambu-mqtt-proxy/$MK/opt/bambu-mqtt-proxy}"
            a="${a//\/usr\/local\/bin\//$MK/usr/local/bin/}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do
            newargs+=("$(rewrite_path "$a")")
        done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do
            newenvs+=("$(rewrite_path "$a")")
        done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    enter|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
sub="${1:-}"
case "$sub" in
    list)
        printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'
        [[ -s "$HS/qm_list" ]] && cat "$HS/qm_list"
        exit 0 ;;
    status)
        if /bin/grep -q "^${2:-} " "$HS/qm_list" 2>/dev/null; then exit 0; else exit 2; fi ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
sub="${1:-}"
case "$sub" in
    update) exit 0 ;;
    list)
        for f in "$HS/templates"/*; do
            [[ -e "$f" ]] || continue
            printf 'local:vztmpl/%s  100.00MB\n' "$(basename "$f")"
        done
        exit 0 ;;
    available)
        if [[ -f "$HS/pveam_available" ]]; then
            cat "$HS/pveam_available"
        else
            printf 'system debian-12-standard_12.12-1_amd64.tar.zst\n'
            printf 'system debian-12-standard_12.12-1_arm64.tar.zst\n'
            printf 'system debian-13-standard_13.6-1_amd64.tar.zst\n'
            printf 'system debian-13-standard_13.6-1_arm64.tar.zst\n'
        fi
        exit 0 ;;
    download)
        [[ -f "$HS/pveam_download_fail" ]] && exit 1
        tpl="${@: -1}"
        touch "$HS/templates/$tpl"
        exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
if [[ -f "$HS/pvesm_rows" ]]; then
    cat "$HS/pvesm_rows"
    exit 0
fi
cat <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        37176932        30290484    52.27%
local-lvm     lvmthin     active       165195776       149981245        15214530    90.79%
ROWS
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: Health-/Config-Checks (host + im CT)
set -u
HS="${HARNESS_STATE:?HS fehlt}"
url=""; outfile=""; writefmt=""
prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    if [[ "$prev" == "-w" ]]; then writefmt="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true
[[ -n "$url" ]] && echo "$url" >> "$HS/curl_urls.log" 2>/dev/null || true

case "$url" in
    http://127.0.0.1:*|http://10.*|http://192.168.*)
        code="200"
        if [[ -n "${MKROOT:-}" ]]; then
            [[ -f "$HS/fail_health" ]] && code="000"
        else
            [[ -f "$HS/host_curl_fail" ]] && code="000"
        fi
        if [[ "$writefmt" == *http_code* ]]; then echo "$code"; fi
        [[ "$code" == "000" ]] && exit 7 || exit 0 ;;
esac

echo "curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"
shift || true
svc=""
for a in "$@"; do
    [[ "$a" == -* ]] && continue
    svc="$a"
    break
done
norm_unit() {
    case "$1" in
        *.service) printf '%s' "$1" ;;
        "")        printf '' ;;
        *)         printf '%s.service' "$1" ;;
    esac
}
need_unit() {
    local u
    u=$(norm_unit "$svc")
    if [[ -n "$u" && ! -f "$unitdir/$u" ]]; then
        echo "mock-systemctl: $unitdir/$u fehlt" >&2
        return 1
    fi
    return 0
}
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"
        echo "${svc:-bambu-mqtt-proxy}.service" >> "$HS/enabled_units"
        exit 0 ;;
    restart)
        need_unit || exit 1
        touch "$HS/service_active"
        echo "restart $svc" >> "$HS/restarts.log"
        exit 0 ;;
    start)
        need_unit || exit 1
        touch "$HS/service_active"
        exit 0 ;;
    stop)
        rm -f "$HS/service_active"
        exit 0 ;;
    is-active)
        u=$(norm_unit "$svc")
        if [[ "$u" == "bambu-mqtt-proxy.service" && -f "$HS/service_active" ]]; then exit 0; fi
        exit 3 ;;
    is-enabled) exit 0 ;;
    status)
        echo "mock: ${svc:-bambu-mqtt-proxy}.service active (mock)"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "journalctl $*" >> "$HS/calls.log"
echo "-- mock journalctl output --"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-I" ]]; then
    cat "$HS/ct_ip" 2>/dev/null || echo ""
    exit 0
fi
echo "bambu-mqtt-proxy"
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
mode=$(cat "$HS/getent_mode" 2>/dev/null || echo ok)
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: "installiert" curl/git/ffmpeg in die Inner-Fakebin (Bootstrap!)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        case "$a" in
            curl)           ln -sf "$MK/mock-curl"   "$INNERBIN_DIR/curl" ;;
            git)            ln -sf "$MK/mock-git"    "$INNERBIN_DIR/git" ;;
            ffmpeg)         ln -sf "$MK/mock-ffmpeg" "$INNERBIN_DIR/ffmpeg" ;;
            ca-certificates) mkdir -p "$MK/etc/ssl/certs"; touch "$MK/etc/ssl/certs/ca-certificates.crt" ;;
        esac
        case "$a" in
            curl|git|ffmpeg|ca-certificates) echo "$a" >> "$HS/apt_packages.log" ;;
        esac
    done
fi
exit 0
EOF

cat > "$MK/mock-useradd" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "useradd $*" >> "$HS/calls.log"
for a in "$@"; do
    case "$a" in
        bambu-mqtt-proxy) touch "$HS/user_bambu-mqtt-proxy" ;;
        --user-group)     touch "$HS/group_bambu-mqtt-proxy" ;;
    esac
done
exit 0
EOF

cat > "$MK/mock-groupadd" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "groupadd $*" >> "$HS/calls.log"
touch "$HS/group_bambu-mqtt-proxy"
exit 0
EOF

cat > "$MK/mock-id" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-u" ]]; then
    if [[ "${2:-}" == "bambu-mqtt-proxy" ]]; then
        [[ -f "$HS/user_bambu-mqtt-proxy" ]] && { echo 999; exit 0; }
        exit 1
    fi
    echo 0; exit 0
fi
exit 0
EOF

cat > "$MK/mock-chown" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "chown $*" >> "$HS/calls.log"
exit 0
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
# git-Mock: klont einen Fake-Upstream (go.mod, setup-toolchain.sh, cmd/…)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "git $*" >> "$HS/calls.log"

dir=""
if [[ "${1:-}" == "-C" ]]; then
    dir="$2"
    shift 2
fi
sub="${1:-}"
shift || true

if [[ -f "$HS/git_fail" ]]; then
    echo "mock-git: erzwungener Fehler" >&2
    exit 128
fi

make_repo() {
    local dest="$1" ref="$2"
    mkdir -p "$dest/scripts" "$dest/cmd/bambu-mqtt-proxy"
    printf 'module bambu-mqtt-proxy\n\ngo 1.26.5\n' > "$dest/go.mod"
    printf '// mock main\npackage main\n\nfunc main() {}\n' > "$dest/cmd/bambu-mqtt-proxy/main.go"
    cat > "$dest/scripts/setup-toolchain.sh" <<'STUB'
#!/usr/bin/env bash
echo "setup-toolchain: go1.26.5 already installed (mock)"
exit 0
STUB
    chmod +x "$dest/scripts/setup-toolchain.sh"
    printf '%s\n' "$ref" > "$dest/.mock_ref"
    printf 'abc1234\n' > "$dest/.mock_commit"
}

case "$sub" in
    clone)
        ref="main"; url=""; dest=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --depth)  shift 2 ;;
                --branch) ref="$2"; shift 2 ;;
                http://*|https://*|git@*) url="$1"; shift ;;
                *) dest="$1"; shift ;;
            esac
        done
        if [[ -f "$HS/git_clone_fail" ]]; then
            echo "mock-git: clone fehlgeschlagen" >&2; exit 128
        fi
        [[ -n "$dest" ]] || { echo "mock-git: kein Ziel" >&2; exit 1; }
        make_repo "$dest" "$ref"
        exit 0 ;;
    fetch)
        ref=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --depth) shift 2 ;;
                origin)   shift ;;
                *) ref="$1"; shift ;;
            esac
        done
        if [[ -f "$HS/git_fetch_fail" ]]; then
            echo "mock-git: fetch fehlgeschlagen" >&2; exit 128
        fi
        [[ -n "$dir" && -d "$dir" ]] || { echo "mock-git: Repo fehlt" >&2; exit 1; }
        printf '%s\n' "${ref:-main}" > "$dir/.mock_ref"
        printf 'feed123\n' > "$dir/.mock_commit"
        exit 0 ;;
    checkout) exit 0 ;;
    rev-parse)
        if [[ -f "$dir/.mock_commit" ]]; then cat "$dir/.mock_commit"; else echo "abc1234"; fi
        exit 0 ;;
    describe)
        if [[ -f "$dir/.mock_ref" ]]; then cat "$dir/.mock_ref"; else echo "main"; fi
        exit 0 ;;
    log) echo "abc1234 (mock, 2026-12-12)"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-go" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "go $*" >> "$HS/calls.log"
if [[ "${1:-}" == "version" ]]; then
    echo "go version go1.26.5 linux/amd64 (mock)"
    exit 0
fi
if [[ "${1:-}" == "build" ]]; then
    out=""
    prev=""
    for a in "$@"; do
        if [[ "$prev" == "-o" ]]; then out="$a"; fi
        prev="$a"
    done
    if [[ -f "$HS/gobuild_fail" ]]; then
        echo "mock-go: Build fehlgeschlagen" >&2
        exit 1
    fi
    [[ -n "$out" ]] || { echo "mock-go: kein -o" >&2; exit 1; }
    mkdir -p "$(dirname "$out")"
    cat > "$out" <<'STUB'
#!/usr/bin/env bash
echo "bambu-mqtt-proxy mock binary"
exit 0
STUB
    chmod +x "$out"
    echo "build-ok" >> "$HS/builds.log"
    exit 0
fi
exit 0
EOF

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "$MK/opt/bambu-mqtt-proxy" "$MK/usr/local/bin" "$MK/etc/systemd/system" \
           "$MK/var/log" "$MK/root" "$MK/tmp" "$MK/etc/ssl/certs"
    mkdir -p "$HS/templates" "$MK/opt" "$MK/usr/local/bin" "$MK/etc/systemd/system" \
             "$MK/var/log" "$MK/root" "$MK/tmp" "$MK/etc/ssl/certs"
    echo "$CT_IP" > "$HS/ct_ip"
    echo "x86_64" > "$HS/uname_m"
    : > "$HS/ct_list"
    : > "$HS/qm_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    touch "$MK/etc/ssl/certs/ca-certificates.crt"
    touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
    touch "$HS/templates/debian-13-standard_13.6-1_arm64.tar.zst"
    unseed_inner_tools
    rm -f "$HS/calls.log" "$HS/curl_urls.log" "$HS/apt_packages.log" "$HS/restarts.log" \
          "$HS/enabled_units" "$HS/builds.log"
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        BAMBU_PROXY_LOG_FILE="$CUR_DIR/installer.log" \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    local ec=$?
    "$REAL_SLEEP" 0.1
    echo $ec
}
run_installer_env() { # "K=V K2=V2" [args...]
    local envs="$1"; shift
    local -a ev=()
    read -r -a ev <<< "$envs"
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        BAMBU_PROXY_LOG_FILE="$CUR_DIR/installer.log" "${ev[@]}" \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    local ec=$?
    "$REAL_SLEEP" 0.1
    echo $ec
}
run_installer_bash_c() { # ECHTES bash -c-Muster: Option wird als $0 geliefert
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        BAMBU_PROXY_LOG_FILE="$CUR_DIR/installer.log" \
        bash -c "$(cat "$SCRIPT")" "$1" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    local ec=$?
    "$REAL_SLEEP" 0.1
    echo $ec
}

BASE_MOCK="$MK/opt/bambu-mqtt-proxy"
SRC_MOCK="$BASE_MOCK/src"
CFG_MOCK="$BASE_MOCK/config"
CFG_FILE_MOCK="$CFG_MOCK/bambu-mqtt-proxy.yaml"
VERSION_MOCK="$BASE_MOCK/VERSION"
BIN_MOCK="$MK/usr/local/bin/bambu-mqtt-proxy"
UNIT_PATH="$MK/etc/systemd/system/bambu-mqtt-proxy.service"

seed_ct() { # laufender CT mit alter Installation (Konfig bleibt bei Update erhalten)
    reset_state
    echo "200 running bambu-mqtt-proxy" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "bambu-mqtt-proxy" > "$HS/ct_200.hostname"
    seed_inner_tools
    touch "$HS/service_active"
    mkdir -p "$CFG_MOCK" "$MK/usr/local/bin" "$MK/etc/systemd/system" \
             "$SRC_MOCK/.git" "$SRC_MOCK/scripts" "$SRC_MOCK/cmd/bambu-mqtt-proxy"
    printf 'module bambu-mqtt-proxy\n\ngo 1.26.5\n' > "$SRC_MOCK/go.mod"
    printf '// mock main\npackage main\n\nfunc main() {}\n' > "$SRC_MOCK/cmd/bambu-mqtt-proxy/main.go"
    cat > "$SRC_MOCK/scripts/setup-toolchain.sh" <<'STUB'
#!/usr/bin/env bash
echo "setup-toolchain: go1.26.5 already installed (mock)"
exit 0
STUB
    chmod +x "$SRC_MOCK/scripts/setup-toolchain.sh"
    printf 'main\n' > "$SRC_MOCK/.mock_ref"
    printf 'abc1234\n' > "$SRC_MOCK/.mock_commit"
    cat > "$CFG_FILE_MOCK" <<YAML
# user marker: DO NOT LOSE
http:
  port: 8080
workspace: keep-me
YAML
    printf 'main @ old0001\n' > "$VERSION_MOCK"
    cat > "$BIN_MOCK" <<'STUB'
#!/usr/bin/env bash
echo old-binary
STUB
    chmod +x "$BIN_MOCK"
    cat > "$UNIT_PATH" <<'UNIT'
[Unit]
Description=old unit
UNIT
}

echo "════════════════════════════════════════════════════════════"
echo " 🧪 BambuMqttProxy-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Validierung ════════════════
t "--help"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "--update"; assert_out "Bambu MQTT Proxy"

t "unbekannte Option"
reset_state
ec=$(run_installer --bogus); assert_exit 1 "$ec"
assert_out "Unbekannte Option"

t "--port ungültig (Text)"
reset_state
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port"

t "--port ungültig (>65535)"
reset_state
ec=$(run_installer --port 70000); assert_exit 1 "$ec"
assert_out "Ungültiger Port"

t "--port reserviert (8883/6000)"
reset_state
ec=$(run_installer --port 8883); assert_exit 1 "$ec"
assert_out "reserviert"
reset_state
ec=$(run_installer --port 6000); assert_exit 1 "$ec"

t "--rootfs zu klein"
reset_state
ec=$(run_installer --rootfs 2); assert_exit 1 "$ec"
assert_out "Ungültige Disk-Größe"

t "--cores 0 / --memory zu klein"
reset_state
ec=$(run_installer --cores 0); assert_exit 1 "$ec"
reset_state
ec=$(run_installer --memory 256); assert_exit 1 "$ec"
assert_out "Ungültige RAM-Größe"

t "--id nicht numerisch"
reset_state
ec=$(run_installer --id abc); assert_exit 1 "$ec"
assert_out "Ungültige Container-ID"

t "--version ungültig"
reset_state
ec=$(run_installer --version "bad ref"); assert_exit 1 "$ec"
assert_out "Ungültige Upstream-Version"

t "--id ohne Wert"
reset_state
ec=$(run_installer --id); assert_exit 1 "$ec"
assert_out "braucht einen Wert"

t "statische IP ohne Gateway"
reset_state
ec=$(run_installer --ip 192.168.1.50/24); assert_exit 1 "$ec"
assert_out "verlangt --gateway"

t "--ip ungültig"
reset_state
ec=$(run_installer --ip "kaputt"); assert_exit 1 "$ec"
assert_out "Ungültige --ip-Angabe"

t "--tz / --hostname ungültig"
reset_state
ec=$(run_installer --tz "Böse Zone"); assert_exit 1 "$ec"
reset_state
ec=$(run_installer --hostname "BAD_HOST"); assert_exit 1 "$ec"
assert_out "Ungültiger Hostname"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
reset_state
ec=$(run_installer_bash_c "--status"); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname"

t "freie CT-ID (200/201/202 belegt → 203)"
reset_state
printf '200 running a\n201 running b\n' > "$HS/ct_list"
echo running > "$HS/ct_200.status"; echo a > "$HS/ct_200.hostname"
echo running > "$HS/ct_201.status"; echo b > "$HS/ct_201.hostname"
printf '202 vm\n' > "$HS/qm_list"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_file "$HS/ct_203.create"
assert_out "Nächste freie CT-ID: 203"

t "explizite --id belegt (CT)"
reset_state
printf '200 running a\n' > "$HS/ct_list"
echo running > "$HS/ct_200.status"
echo a > "$HS/ct_200.hostname"
ec=$(run_installer --id 200 --non-interactive); assert_exit 1 "$ec"
assert_out "ist bereits belegt"

t "explizite --id belegt (VM)"
reset_state
printf '205 vm\n' > "$HS/qm_list"
ec=$(run_installer --id 205 --non-interactive); assert_exit 1 "$ec"
assert_out "ist bereits belegt"

t "--storage unbekannt"
reset_state
ec=$(run_installer --storage gibtsnicht --non-interactive); assert_exit 1 "$ec"
assert_out "existiert nicht"

t "--sshkey Datei fehlt"
reset_state
ec=$(run_installer --sshkey /nonexistent/id.pub --non-interactive); assert_exit 1 "$ec"
assert_out "SSH-Key-Datei nicht gefunden"

t "nicht unterstützte Host-Architektur (riscv64)"
reset_state
echo "riscv64" > "$HS/uname_m"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "wird nicht unterstützt"

# ════════════════ B. Install End-to-End ════════════════
t "Install End-to-End (nacktes Debian: curl+git+ffmpeg bootstrappen)"
reset_state
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
if [[ "$ec" != "0" ]]; then dump_case; fi
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert (3x bestätigt)"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool, 14.5 GB frei)"
assert_out "Template: debian-13-standard_13.6-1_amd64.tar.zst (arch amd64)"
assert_fcontains "$HS/ct_200.create" "TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$HS/ct_200.create" "--unprivileged 1"
assert_fcontains "$HS/ct_200.create" "nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "onboot 1"
assert_fcontains "$HS/ct_200.create" "memory 1024"
assert_fcontains "$HS/ct_200.create" "swap 512"
assert_fcontains "$HS/ct_200.create" "cores 2"
assert_fcontains "$HS/ct_200.create" "rootfs local-lvm:8"
assert_fcontains "$HS/ct_200.create" "hostname bambu-mqtt-proxy"
assert_fcontains "$HS/ct_200.create" "ip=dhcp"
assert_fcontains "$HS/ct_200.create" "firewall=0"
assert_fcontains "$HS/ct_200.create" "description Bambu MQTT Proxy"
assert_apt curl; assert_apt git; assert_apt ffmpeg
assert_calls 1 "git clone --depth 1 --branch main https://github.com/bradsjm/bambu-mqtt-proxy.git"
assert_out "Quellcode: main @ abc1234"
assert_out "Go: go version go1.26.5"
assert_out "Build erfolgreich"
assert_out "Binary installiert (Version main @ abc1234)"
assert_file "$MK/root/setup-inner.sh"
assert_file "$SRC_MOCK/go.mod"
assert_file "$SRC_MOCK/scripts/setup-toolchain.sh"
assert_file "$HS/user_bambu-mqtt-proxy"
assert_file "$HS/group_bambu-mqtt-proxy"
assert_file "$BIN_MOCK"
[[ -x "$BIN_MOCK" ]] && pass "Binary ist ausführbar" || fail "Binary nicht ausführbar"
assert_perm "$BIN_MOCK" "755"
assert_fcontains "$VERSION_MOCK" "main @ abc1234"
assert_file "$CFG_FILE_MOCK"
assert_perm "$CFG_FILE_MOCK" "600"
assert_perm "$CFG_MOCK" "700"
assert_fcontains "$CFG_FILE_MOCK" "port: 8080"
assert_fcontains "$CFG_FILE_MOCK" "cert_file: ./certs/proxy.crt"
assert_fcontains "$CFG_FILE_MOCK" "key_file: ./certs/proxy.key"
assert_fcontains "$CFG_FILE_MOCK" "printers: []"
assert_fcontains "$CFG_FILE_MOCK" "mode: printer"
assert_fcontains "$CFG_FILE_MOCK" "enabled: true"
assert_out "Initiale Konfiguration erzeugt"
assert_fcontains "$UNIT_PATH" "User=bambu-mqtt-proxy"
assert_fcontains "$UNIT_PATH" "Group=bambu-mqtt-proxy"
assert_fcontains "$UNIT_PATH" "WorkingDirectory=$CFG_MOCK"
assert_fcontains "$UNIT_PATH" "ExecStart=$BIN_MOCK -config $CFG_FILE_MOCK"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "AmbientCapabilities=CAP_NET_BIND_SERVICE"
assert_fcontains "$UNIT_PATH" "CapabilityBoundingSet=CAP_NET_BIND_SERVICE"
assert_fcontains "$UNIT_PATH" "ReadWritePaths=$CFG_MOCK"
assert_fcontains "$UNIT_PATH" "ProtectSystem=strict"
assert_fcontains "$UNIT_PATH" "NoNewPrivileges=yes"
assert_fcontains "$UNIT_PATH" "Environment=TZ=Europe/Berlin"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"
assert_no_fcontains "$UNIT_PATH" "127.0.0.1:8080"
assert_fcontains "$HS/enabled_units" "bambu-mqtt-proxy.service"
assert_file "$HS/service_active"
assert_out "Service bambu-mqtt-proxy läuft (systemctl is-active)"
assert_out "Health-Check im Container: HTTP 200 (/livez auf Port 8080)"
assert_out "Konfigurationsseite im Container: HTTP 200 (/config)"
assert_out "Vom Host erreichbar: http://$CT_IP:8080 (HTTP 200 auf /livez)"
assert_out "Version: main @ abc1234"
assert_out "Bambu MQTT Proxy ist bereit!"
assert_out "Konfiguration: http://$CT_IP:8080/config"
assert_out "Kamera-Wall:   http://$CT_IP:8080/camwall"
assert_out "Client-Endpunkte: MQTT $CT_IP:8883 (TLS, User bblp + Zugangscode)"
assert_out "Kamera $CT_IP:6000"
assert_out "root /"
assert_out "NICHT passwortgeschützt"

t "Install mit statischer IP + allen Optionen + Versions-Pin"
reset_state
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKey test@mock\n' > "$CUR_DIR/id.pub"
ec=$(run_installer --non-interactive --ip 192.168.1.50/24 --gateway 192.168.1.1 \
     --rootfs 12 --cores 4 --memory 2048 --swap 1024 --port 9090 --version 1.0.0 \
     --hostname mybambu --id 250 --tz Europe/Vienna --sshkey "$CUR_DIR/id.pub")
assert_exit 0 "$ec"
assert_fcontains "$HS/ct_250.create" "ip=192.168.1.50/24,gw=192.168.1.1"
assert_no_fcontains "$HS/ct_250.create" "gateway=192.168.1.1"
assert_fcontains "$HS/ct_250.create" "memory 2048"
assert_fcontains "$HS/ct_250.create" "cores 4"
assert_fcontains "$HS/ct_250.create" "swap 1024"
assert_fcontains "$HS/ct_250.create" "rootfs local-lvm:12"
assert_fcontains "$HS/ct_250.create" "hostname mybambu"
assert_fcontains "$HS/ct_250.create" "--ssh-public-keys"
assert_fcontains "$UNIT_PATH" "Environment=TZ=Europe/Vienna"
assert_fcontains "$CFG_FILE_MOCK" "  port: 9090"
assert_calls 1 "git clone --depth 1 --branch v1.0.0"
assert_fcontains "$VERSION_MOCK" "v1.0.0 @ abc1234"
assert_out "Version: v1.0.0 @ abc1234"
assert_out "Konfiguration: http://192.168.1.50:9090/config"
assert_out "Health-Check im Container: HTTP 200 (/livez auf Port 9090)"

t "--no-ffmpeg: kein ffmpeg installiert"
reset_state
ec=$(run_installer --non-interactive --no-ffmpeg); assert_exit 0 "$ec"
assert_apt curl; assert_apt git; assert_no_apt ffmpeg
assert_no_fcontains "$CFG_FILE_MOCK" "ffmpeg"
assert_out "Bambu MQTT Proxy ist bereit!"

t "Umgebungsvariablen (CT_ID/CT_CORES/CT_ROOTFS/CT_MEMORY)"
reset_state
ec=$(run_installer_env "CT_ID=210 CT_CORES=3 CT_ROOTFS=12 CT_MEMORY=3072" --non-interactive)
assert_exit 0 "$ec"
assert_fcontains "$HS/ct_210.create" "memory 3072"
assert_fcontains "$HS/ct_210.create" "cores 3"
assert_fcontains "$HS/ct_210.create" "rootfs local-lvm:12"

t "arm64-Host → arm64-Template"
reset_state
echo "aarch64" > "$HS/uname_m"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Template: debian-13-standard_13.6-1_arm64.tar.zst (arch arm64)"
assert_fcontains "$HS/ct_200.create" "TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst"

t "Template fehlt lokal → pveam download"
reset_state
rm -f "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_calls 1 "pveam download local debian-13-standard_13.6-1_amd64.tar.zst"
assert_out "Template: debian-13-standard_13.6-1_amd64.tar.zst (arch amd64)"

t "Thin-Pool zu voll (5 GB < 8 GB) → automatisch 'local' + Warnung"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        37176932        31457280    44.20%
local-lvm     lvmthin     active       165195776       160000000         5242880    96.82%
ROWS
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Thin-Pool 'local-lvm' hat nur 5.0 GB frei (< 8 GB) – nutze 'local' (30.0 GB frei)"
assert_fcontains "$HS/ct_200.create" "rootfs local:8"

t "kein Storage groß genug → größter mit Warnung"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        67000000         4194304    94.00%
local-lvm     lvmthin     active       165195768       162000000         3145728    98.10%
ROWS
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Kein Storage hat 8 GB frei – nutze 'local' mit 4.0 GB frei"
assert_fcontains "$HS/ct_200.create" "rootfs local:8"

t "Health-Check schlägt fehl → Diagnose + die()"
reset_state
touch "$HS/fail_health"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Health-Check antwortet nicht"

t "pct create --start scheitert still (spawn_fail) → Diagnose + die()"
reset_state
touch "$HS/spawn_fail"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Failed to spawn"
assert_out "startet nicht"

t "DNS permanent kaputt → die()"
reset_state
echo "fail" > "$HS/getent_mode"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion"

t "bestehender CT (gleicher Hostname) ohne --update → die()"
reset_state
echo "200 running bambu-mqtt-proxy" > "$HS/ct_list"
echo running > "$HS/ct_200.status"
echo bambu-mqtt-proxy > "$HS/ct_200.hostname"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "existiert bereits"

t "--force: bestehenden Container löschen und neu anlegen"
reset_state
echo "200 running bambu-mqtt-proxy" > "$HS/ct_list"
echo running > "$HS/ct_200.status"
echo bambu-mqtt-proxy > "$HS/ct_200.hostname"
ec=$(run_installer --non-interactive --force); assert_exit 0 "$ec"
assert_out "--force: lösche und lege neu an"
assert_calls 1 "pct destroy 200 --purge"
assert_out "Bambu MQTT Proxy ist bereit!"

# ════════════════ C. Update ════════════════
t "--update: Quellcode neu bauen, Konfiguration bleibt, Version wechselt"
seed_ct
old_cfg_sum=$(sha256sum "$CFG_FILE_MOCK" | awk '{print $1}')
old_bin_sum=$(sha256sum "$BIN_MOCK" | awk '{print $1}')
ec=$(run_installer --update --yes); assert_exit 0 "$ec"
if [[ "$ec" != "0" ]]; then dump_case; fi
assert_out "Quellcode: main @ feed123"
assert_out "Version: main @ feed123"
assert_out "Update abgeschlossen: main @ old0001 → main @ feed123"
assert_out "Bestehende Konfiguration bleibt erhalten"
assert_calls 1 "git -C"
assert_fcontains "$VERSION_MOCK" "main @ feed123"
new_cfg_sum=$(sha256sum "$CFG_FILE_MOCK" | awk '{print $1}')
if [[ "$old_cfg_sum" == "$new_cfg_sum" ]]; then pass "Konfigurationsdatei unverändert"; else fail "Konfigurationsdatei wurde verändert"; fi
new_bin_sum=$(sha256sum "$BIN_MOCK" | awk '{print $1}')
if [[ "$old_bin_sum" != "$new_bin_sum" ]]; then pass "Binary ersetzt"; else fail "Binary nicht ersetzt"; fi
assert_fcontains "$CFG_FILE_MOCK" "# user marker: DO NOT LOSE"
assert_fcontains "$HS/restarts.log" "restart bambu-mqtt-proxy.service"

t "--update übernimmt abweichenden HTTP-Port aus der Konfiguration (9090)"
seed_ct
cat > "$CFG_FILE_MOCK" <<'YAML'
http:
  port: 9090
printers: []
YAML
ec=$(run_installer --update --yes); assert_exit 0 "$ec"
assert_out "auf Port 9090"
if /bin/grep -qF "http://127.0.0.1:9090/livez" "$HS/calls.log"; then pass "Health-Check gegen Port 9090"; else fail "kein Health-Check gegen Port 9090"; fi

t "--update: --port wird ignoriert (Hinweis), bestehender Port bleibt"
seed_ct
ec=$(run_installer --update --yes --port 7070); assert_exit 0 "$ec"
assert_out "--port wird beim Update ignoriert"
assert_out "auf Port 8080"

t "--update auf gestopptem CT → startet ihn vorher"
seed_ct
echo stopped > "$HS/ct_200.status"
/bin/sed -i 's/^200 .*/200 stopped bambu-mqtt-proxy/' "$HS/ct_list"
ec=$(run_installer --update --yes); assert_exit 0 "$ec"
assert_out "Container läuft (IP:"
assert_calls 1 "pct start 200"

t "--update ohne vorhandenen CT → die()"
reset_state
ec=$(run_installer --update --yes); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname"

t "--update mit Build-Fehler → altes Binary + Konfig bleiben intakt"
seed_ct
old_bin_sum=$(sha256sum "$BIN_MOCK" | awk '{print $1}')
touch "$HS/gobuild_fail"
ec=$(run_installer --update --yes); assert_exit 1 "$ec"
assert_out "Setup-Fehler"
new_bin_sum=$(sha256sum "$BIN_MOCK" | awk '{print $1}')
if [[ "$old_bin_sum" == "$new_bin_sum" ]]; then pass "altes Binary unverändert"; else fail "Binary beschädigt"; fi
assert_no_calls "restart bambu-mqtt-proxy.service" || true

t "--update mit git-fetch-Fehler → altes Binary bleibt"
seed_ct
old_bin_sum=$(sha256sum "$BIN_MOCK" | awk '{print $1}')
touch "$HS/git_fetch_fail"
ec=$(run_installer --update --yes); assert_exit 1 "$ec"
new_bin_sum=$(sha256sum "$BIN_MOCK" | awk '{print $1}')
if [[ "$old_bin_sum" == "$new_bin_sum" ]]; then pass "altes Binary unverändert"; else fail "Binary beschädigt"; fi

# ════════════════ D. Status ════════════════
t "--status ohne CT"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname"

t "--status (laufend, alles gesund)"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Service:   bambu-mqtt-proxy läuft"
assert_out "Version:   main @ old0001"
assert_out "Health:    im Container HTTP 200"
assert_out "Web-UI:    http://$CT_IP:8080"
assert_out "Endpunkte: MQTT $CT_IP:8883"
assert_out "Kamera $CT_IP:6000"

t "--status (gestoppter CT)"
seed_ct
echo stopped > "$HS/ct_200.status"
/bin/sed -i 's/^200 .*/200 stopped bambu-mqtt-proxy/' "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "nicht gestartet"
assert_out "pct start 200"

t "--status: Host-curl schlägt fehl → Warnung, kein Abbruch"
seed_ct
touch "$HS/host_curl_fail"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "HTTP-Code 000"
assert_out "Health:    im Container HTTP 200"

t "--status: Service inaktiv → Fehlermeldung"
seed_ct
rm -f "$HS/service_active"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "läuft NICHT"

# ════════════════ E. Uninstall ════════════════
t "--uninstall --yes entfernt den Container"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "Container 200 entfernt"
if [[ -s "$HS/ct_list" ]]; then fail "CT noch in Liste"; else pass "CT aus Liste entfernt"; fi
assert_calls 1 "pct destroy 200 --purge"

t "--uninstall ohne CT"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

t "--uninstall ohne Bestätigung (kein TTY) → Abbruch"
seed_ct
ec=$(run_installer --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_file "$HS/ct_200.status"
assert_no_calls "pct destroy 200 --purge" || true

echo ""
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: ${PASSED} bestanden, ${FAILED} fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]]
