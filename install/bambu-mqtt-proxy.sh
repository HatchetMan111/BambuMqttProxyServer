#!/usr/bin/env bash
# =============================================================================
#  🐼 Bambu MQTT Proxy – One-Click-Installer (Proxmox VE, LXC)
#  https://github.com/HatchetMan111/BambuMqttProxyServer
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13, Fallback 12) und
#  installiert darin bradsjm/bambu-mqtt-proxy
#  (https://github.com/bradsjm/bambu-mqtt-proxy, MIT-Lizenz):
#  einen Multiplexing-Proxy für Bambu-Lab-Drucker. Viele Clients (Bambu Studio,
#  Home Assistant, xTouch, OctoPrint …) sprechen EINEN MQTT-TLS-Endpunkt an;
#  der Proxy hält pro Drucker nur EINE Upstream-Verbindung. Dazu Kamera-
#  Fan-out (Kamera-Wall + Raw-Port 6000), Web-Konfiguration unter /config,
#  Health-Endpunkte (/livez, /readyz, /status) und optionale Module
#  (MCP, Pushover, Plate-Check).
#
#  Architektur im Container:
#    - Quellcode unter /opt/bambu-mqtt-proxy/src; Build mit der von go.mod
#      geforderten Go-Version über scripts/setup-toolchain.sh des Upstreams
#      (offizielles Go-Tarball von dl.google.com + SHA-256-Prüfung)
#    - Statisches Binary /usr/local/bin/bambu-mqtt-proxy (CGO_ENABLED=0)
#    - Systemuser bambu-mqtt-proxy; Konfiguration, Zertifikate und HMS-Cache
#      unter /opt/bambu-mqtt-proxy/config (0700, Besitzer = Serviceuser)
#    - Gehärtete systemd-Unit mit CAP_NET_BIND_SERVICE (Ports 8883/6000 < 1024),
#      Restart=always (Upstream re-execd sich nach jedem /config-Save)
#    - FFmpeg aus apt für RTSPS-Kameras (X1/P2S/H2 …); P1/A1 brauchen es nicht
#    - HTTP 8080 (/config, /camwall, /livez, /status, /mcp),
#      MQTT-TLS 8883 + Raw-Kamera 6000 (starten erst, sobald mindestens ein
#      Drucker konfiguriert ist)
#
#  WICHTIG: KEIN FTP/FTPS-Dateiupload. Status, Steuerung und Kamera laufen
#  über den Proxy; Drucke senden aus Bambu Studio (FTP-Upload) läuft NICHT
#  darüber. Siehe README.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/BambuMqttProxyServer/main/install/bambu-mqtt-proxy.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --ip 192.168.1.50/24 --gateway 192.168.1.1 --version v1.0.0
#
#  Update / Deinstall / Status / Debug:
#    ... " --update | ... " --uninstall | ... " --status | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Bambu MQTT Proxy"
APP_SLUG="bambu-mqtt-proxy"
UPSTREAM_OWNER="bradsjm"
UPSTREAM_REPO="bambu-mqtt-proxy"
UPSTREAM_REPO_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git"
# shellcheck disable=SC2034  # Installer-Repo/Installer-Version erscheinen in Doku/Logs
INSTALLER_REPO_OWNER="HatchetMan111"
# shellcheck disable=SC2034
INSTALLER_REPO_NAME="BambuMqttProxyServer"

# Pfade im Container (der Mock-Harness schreibt sie über pct exec um)
BASE_DIR="/opt/bambu-mqtt-proxy"
SRC_DIR="${BASE_DIR}/src"
CONFIG_DIR="${BASE_DIR}/config"
CONFIG_FILE="${CONFIG_DIR}/bambu-mqtt-proxy.yaml"
BIN_PATH="/usr/local/bin/bambu-mqtt-proxy"
SERVICE_NAME="bambu-mqtt-proxy"
SERVICE_USER="bambu-mqtt-proxy"
UNIT_DIR="/etc/systemd/system"
HEALTH_PATH="/livez"

# Host-/CT-Einstellungen (Defaults per Umgebungsvariable überschreibbar)
CT_ID="${CT_ID:-${CTID:-}}"                    # leer = nächste freie ID ab 200
ID_SCAN_START=200
CT_HOSTNAME="${CT_HOSTNAME:-bambu-mqtt-proxy}"
CT_STORAGE="${CT_STORAGE:-${STORAGE:-}}"       # leer = automatisch (Thin-Pool bevorzugt)
CT_ROOTFS="${CT_ROOTFS:-${DISK:-8}}"           # GB – Debian + Go-Toolchain + FFmpeg + Build-Cache
CT_CORES="${CT_CORES:-${CPU:-2}}"              # vCPU – Build + FFmpeg-Umwandlung
CT_MEMORY="${CT_MEMORY:-${RAM:-1024}}"         # MB – Proxy idle klein, Build braucht Luft
CT_SWAP="${CT_SWAP:-512}"                      # MB Puffer für Build-Spitzen
CT_BRIDGE="${CT_BRIDGE:-${BRIDGE:-vmbr0}}"
CT_IP="${CT_IP:-${STATIC_IP:-dhcp}}"           # dhcp oder CIDR, z. B. 192.168.1.50/24
CT_GATEWAY="${CT_GATEWAY:-${GATEWAY:-}}"       # nur bei statischer IP nötig
CT_PASSWORD="${CT_PASSWORD:-}"                 # leer = automatisch generieren
CT_SSHKEY="${CT_SSHKEY:-}"                     # Pfad ODER URL zu einer Public-Key-Datei
SSH_KEY_FILE=""                                # aufgelöste Key-Datei für pct create
UNPRIV="${UNPRIV:-1}"                          # 0 nur mit --privileged (nicht empfohlen)
APP_PORT="${APP_PORT:-${PORT:-8080}}"          # HTTP: /config, /camwall, Health, MCP
PORT_SET=false
TZ_NAME="${TZ_NAME:-}"                         # leer = Zeitzone des Proxmox-Hosts übernehmen
UPSTREAM_REF="${BAMBU_REF:-${UPSTREAM_REF:-main}}"  # main | Tag (v1.0.0) | Branch
INSTALL_FFMPEG="${INSTALL_FFMPEG:-1}"          # 0 = --no-ffmpeg (P1/A1-Kameras gehen ohne)
INSTALLED_VERSION=""                           # aus /opt/.../VERSION gelesen
OLD_VERSION=""
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
NON_INTERACTIVE=false
INTERACTIVE=false
TMP_DIR=""
LOG_FILE="${BAMBU_PROXY_LOG_FILE:-/tmp/${APP_SLUG}-installer-$(date +%Y%m%d-%H%M%S).log}"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/BambuMqttProxyServer/main/install/bambu-mqtt-proxy.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden ─────────────────────────────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    # `exec > >(tee …)` ist ein Hintergrundjob: dem Puffer Zeit zum Flush geben.
    sleep 0.3 2>/dev/null || true
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Proxy):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/bambu-mqtt-proxy-setup.log 2>/dev/null
            echo "--- systemctl status bambu-mqtt-proxy ---"
            systemctl status bambu-mqtt-proxy --no-pager -l 2>/dev/null | tail -n 20 || true
            echo "--- journalctl -u bambu-mqtt-proxy ---"
            journalctl -u bambu-mqtt-proxy -n 40 --no-pager 2>/dev/null || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
id_in_use() {
    local id="$1"
    pct status "$id" &>/dev/null && return 0
    if command -v qm >/dev/null 2>&1 && qm status "$id" &>/dev/null; then
        return 0
    fi
    return 1
}

find_free_id() {
    # Kanonisch: pvesh nextid; Fallback (und Harness ohne pvesh): Scan ab 200.
    local id=""
    if command -v pvesh >/dev/null 2>&1; then
        id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]"' || true)
    fi
    if [[ "$id" =~ ^[0-9]+$ ]] && ((id >= 100)); then
        while id_in_use "$id"; do
            id=$((id + 1))
        done
        echo "$id"
        return 0
    fi
    id="$ID_SCAN_START"
    while id_in_use "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

get_ct_ip() {
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_IP" ]]; then
        # Statische IP kann nach --update/--status leer sein, wenn nicht
        # übergeben – dann im CT nachfragen.
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    local ct_id="$1" state i ip=""
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.
  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
    case "$(uname -m 2>/dev/null || echo "unbekannt")" in
        x86_64)        echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)             echo "" ;;
    esac
}

verify_ct_started() {
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    info "Start-Versuch mit vollständiger Fehlerausgabe:"
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do
        echo "    $line"
    done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht (pct create --start lief trotzdem Exit 0).
  pct start sagte: ${out:-<keine Ausgabe>}
  Häufigste Ursache: Template-Architektur passt nicht zum Host ($(uname -m) → $(host_arch || echo unbekannt)).
  Aufräumen: pct destroy $id --purge
  Neu aufsetzen: ${ONE_LINER} --force
  Manuell prüfen: pct start $id && pct status $id && journalctl -u pveproxy -n 50"
}

select_storage() {
    if [[ -n "$CT_STORAGE" ]]; then
        if command -v pvesm >/dev/null 2>&1; then
            if ! pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE"; then
                die "Storage '$CT_STORAGE' existiert nicht oder unterstützt kein rootdir.
  Verfügbar: pvesm status --content rootdir"
            fi
        fi
        return 0
    fi
    # pvesm status: Name Type Status Total Used Available [%]. PVE 9 druckt KiB
    # (Header enthält "KiB"), ältere Versionen Bytes — der Header verrät es.
    local -a rows=()
    if command -v pvesm >/dev/null 2>&1; then
        mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
            NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
            $3 != "active" { next }
            {
                nf = NF
                if ($nf ~ /%$/) nf--
                if (nf < 4) next
                v = $nf + 0
                gb = kib ? v / 1048576 : v / 1073741824
                printf "%s %s %.1f\n", $1, $2, gb
            }')
    fi
    local thin_q="" thin_q_gb="" other_q="" other_q_gb=""
    local thin_any="" thin_any_gb="" best="" best_gb=""
    local row name type avail
    for row in "${rows[@]}"; do
        read -r name type avail <<< "$row"
        case "$type" in
            lvmthin|zfspool|btrfs)
                [[ -z "$thin_any" ]] && { thin_any="$name"; thin_any_gb="$avail"; } ;;
        esac
        if [[ -z "$best" ]]; then
            best="$name"; best_gb="$avail"
        elif awk -v a="$avail" -v b="$best_gb" 'BEGIN { exit !(a > b) }'; then
            best="$name"; best_gb="$avail"
        fi
        if ! awk -v a="$avail" -v need="$CT_ROOTFS" 'BEGIN { exit !(a >= need) }'; then
            continue
        fi
        case "$type" in
            lvmthin|zfspool|btrfs)
                [[ -z "$thin_q" ]] && { thin_q="$name"; thin_q_gb="$avail"; } ;;
            dir|lvm)
                [[ -z "$other_q" ]] && { other_q="$name"; other_q_gb="$avail"; } ;;
        esac
    done
    if [[ -n "$thin_q" ]]; then
        CT_STORAGE="$thin_q"
        info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_q_gb} GB frei)"
    elif [[ -n "$other_q" ]]; then
        CT_STORAGE="$other_q"
        if [[ -n "$thin_any" ]]; then
            warn "Thin-Pool '${thin_any}' hat nur ${thin_any_gb} GB frei (< ${CT_ROOTFS} GB) – nutze '${CT_STORAGE}' (${other_q_gb} GB frei)"
        else
            info "Storage automatisch gewählt: ${CT_STORAGE} (${other_q_gb} GB frei)"
        fi
    elif [[ -n "$best" ]]; then
        CT_STORAGE="$best"
        warn "Kein Storage hat ${CT_ROOTFS} GB frei – nutze '${CT_STORAGE}' mit ${best_gb} GB frei (ggf. sparse, Platz beobachten!). Thin-Pool aufräumen oder --rootfs kleiner wählen."
    else
        CT_STORAGE="local-lvm"
        warn "Storage nicht ermittelbar (pvesm) – Fallback 'local-lvm'."
    fi
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget …)" --id 5` belegt das erste Argument
    # mit $0, nicht $1 – Option würde still geschluckt. Fallback via $0.
    local args=("$@")
    if [[ "$0" == -* && "$0" != "--" ]]; then
        args=("$0" "${args[@]}")
    fi
    local j=0
    while [[ $j -lt ${#args[@]} ]]; do
        case "${args[$j]}" in
            --id|--hostname|--storage|--rootfs|--cores|--memory|--swap|--bridge|--ip|--gateway|--port|--tz|--version|--ref|--sshkey|--password)
                if [[ $((j + 1)) -ge ${#args[@]} || "${args[$((j + 1))]}" == --* ]]; then
                    die "Option ${args[$j]} braucht einen Wert (${args[$j]} <Wert>)"
                fi
                ;;
        esac
        j=$((j + 1))
    done
    local i=0 arg
    while [[ $i -lt ${#args[@]} ]]; do
        arg="${args[$i]}"
        case "$arg" in
            --)                i=$((i+1)) ;;
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)          CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)          CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)          CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)            APP_PORT="${args[$((i+1))]:-}"; PORT_SET=true; i=$((i+2)) ;;
            --tz)              TZ_NAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version|--ref)   UPSTREAM_REF="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-ffmpeg)       INSTALL_FFMPEG=0; i=$((i+1)) ;;
            --ffmpeg)          INSTALL_FFMPEG=1; i=$((i+1)) ;;
            --privileged)      UNPRIV=0; i=$((i+1)) ;;
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --non-interactive) NON_INTERACTIVE=true; ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${arg}  (--help zeigt alle Optionen)" ;;
        esac
    done

    # Versionsangaben ohne führendes v (1.0.0) als Tag v1.0.0 interpretieren.
    if [[ "$UPSTREAM_REF" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        UPSTREAM_REF="v${UPSTREAM_REF}"
    fi
    validate_settings
}

validate_settings() {
    if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || ((APP_PORT < 1 || APP_PORT > 65535)); then
        die "Ungültiger Port: '$APP_PORT' (1–65535 erwartet, z. B. --port 8080)"
    fi
    if [[ "$APP_PORT" == "8883" || "$APP_PORT" == "6000" ]]; then
        die "Port ${APP_PORT} ist für den MQTT-(8883) bzw. Kamera-Listener (6000) reserviert – bitte einen anderen HTTP-Port wählen."
    fi
    if ! [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || ((CT_ROOTFS < 4)); then
        die "Ungültige Disk-Größe: '$CT_ROOTFS' GB (>= 4 erwartet)"
    fi
    if ! [[ "$CT_CORES" =~ ^[0-9]+$ ]] || ((CT_CORES < 1)); then
        die "Ungültige CPU-Anzahl: '$CT_CORES' (>= 1 erwartet)"
    fi
    if ! [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || ((CT_MEMORY < 512)); then
        die "Ungültige RAM-Größe: '$CT_MEMORY' MB (>= 512 erwartet)"
    fi
    if ! [[ "$CT_SWAP" =~ ^[0-9]+$ ]]; then
        die "Ungültige Swap-Größe: '$CT_SWAP' MB"
    fi
    if [[ -n "$CT_ID" ]]; then
        if ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || ((CT_ID < 100 || CT_ID > 999999999)); then
            die "Ungültige Container-ID: '$CT_ID' (Zahl 100–999999999 erwartet)"
        fi
    fi
    if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
        die "Ungültiger Hostname: '$CT_HOSTNAME' (nur Kleinbuchstaben/Ziffern/Bindestrich, max. 63 Zeichen)"
    fi
    if [[ -z "$UPSTREAM_REF" || ! "$UPSTREAM_REF" =~ ^[A-Za-z0-9._/-]+$ || "$UPSTREAM_REF" == *..* || "$UPSTREAM_REF" == -* ]]; then
        die "Ungültige Upstream-Version/Ref: '$UPSTREAM_REF' (z. B. main oder v1.0.0)"
    fi
    if [[ -n "$TZ_NAME" ]] && ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]]; then
        die "Ungültige Zeitzone: '$TZ_NAME' (z. B. Europe/Berlin)"
    fi
    if [[ "$CT_IP" != "dhcp" && ! "$CT_IP" =~ ^[0-9a-fA-F:.]+/[0-9]+$ ]]; then
        die "Ungültige --ip-Angabe: '$CT_IP' (CIDR wie 192.168.1.50/24 oder 'dhcp' erwartet)"
    fi
    if [[ "$CT_IP" != "dhcp" && -z "$CT_GATEWAY" ]]; then
        die "Statische IP '$CT_IP' verlangt --gateway (z. B. --gateway 192.168.1.1)"
    fi
    return 0
}

print_help() {
    cat <<EOF
${APP_NAME} – Proxmox-Installer (LXC, baut aus ${UPSTREAM_OWNER}/${UPSTREAM_REPO})

Installation:   ${ONE_LINER}

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            Container-ID (Default: nächste freie ab 200)
  --hostname NAME    Container-Hostname (Default: ${APP_SLUG})
  --storage NAME     Storage für rootfs (Default: automatisch – Thin-Pool zuerst, mit Platzprüfung)
  --rootfs GB        Disk-Größe (Default: ${CT_ROOTFS})
  --cores N          vCPUs (Default: ${CT_CORES})
  --memory MB        RAM in MB (Default: ${CT_MEMORY})
  --swap MB          Swap in MB (Default: ${CT_SWAP})
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert und angezeigt)
  --sshkey PFAD|URL  Public-Key-Datei/-URL für SSH-Login als root im CT
  --port PORT        HTTP-Port für /config, /camwall, Health (Default: 8080)
  --tz ZONE          Zeitzone (Default: Host-Zeitzone, sonst Europe/Berlin)
  --version REF      Upstream-Ref zum Bauen: main (Default), Branch oder Tag (z. B. v1.0.0)
  --no-ffmpeg        FFmpeg nicht installieren (nur nötig für X1/P2S/H2-Kameras; P1/A1 gehen ohne)
  --ffmpeg           FFmpeg installieren (Default)
  --privileged       Privileged Container (NICHT empfohlen – mehr Host-Angriffsfläche)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen (Default-Werte verwenden)
  --non-interactive  Wie --yes (Automation ohne TTY)
  --update           Quellcode aktualisieren, neu bauen, Dienst neu starten
                     (Konfiguration/Drucker in ${CONFIG_DIR} bleiben erhalten)
  --uninstall        Container stoppen und löschen (Konfiguration/Daten gehen verloren!)
  --status           Service, Version, Health-Check und URLs anzeigen
  --debug            Vollständiges bash -x-Trace
  --help / -h        Diese Hilfe

Ports im Container:  8080/tcp HTTP (Web-UI/Config/Camwall/MCP)
                     8883/tcp MQTT-TLS (Proxy-Eingang für Bambu Studio/HA …)
                     6000/tcp Raw-Kamera (TLS, Zugangscode wählt den Drucker)
                     8883/6000 starten erst, sobald ein Drucker unter /config angelegt ist.
EOF
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask_value() { # <prompt> <default> <zielvariable>
    local prompt="$1" default="$2" __var="$3" answer=""
    if [[ "$INTERACTIVE" != "true" ]]; then
        printf -v "$__var" '%s' "$default"
        return 0
    fi
    if [[ -n "$default" ]]; then
        read -erp "${prompt} [${default}]: " answer
    else
        read -erp "${prompt}: " answer
    fi
    printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default y|n>
    local prompt="$1" default="${2:-n}" answer=""
    if [[ "$INTERACTIVE" != "true" ]]; then
        [[ "$default" == "y" ]]
        return
    fi
    read -r -p "${prompt} [j/N]: " answer
    answer="${answer:-$default}"
    [[ "$answer" =~ ^[jJyY]$ ]]
}

detect_interactive() {
    if $NON_INTERACTIVE || $ASSUME_YES; then
        INTERACTIVE=false
    elif [[ -t 0 && -t 1 ]]; then
        INTERACTIVE=true
    else
        INTERACTIVE=false
    fi
}

prompt_ct_settings() {
    if [[ "$INTERACTIVE" != "true" ]]; then
        return 0
    fi
    local input=""

    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
    fi
    ask_value "Container-ID" "$CT_ID" input
    if ! [[ "$input" =~ ^[0-9]+$ ]] || ((input < 100)); then
        die "Ungültige Container-ID: '$input'"
    fi
    CT_ID="$input"

    ask_value "CPU-Kerne" "$CT_CORES" CT_CORES
    ask_value "RAM in MB" "$CT_MEMORY" CT_MEMORY
    ask_value "Disk in GB" "$CT_ROOTFS" CT_ROOTFS
    ask_value "HTTP-Port (Web-Config/Camwall/Health)" "$APP_PORT" APP_PORT

    if ask_yes_no "Unprivileged Container (empfohlen)?" j; then
        UNPRIV=1
    else
        UNPRIV=0
        warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi

    local ip_in=""
    [[ "$CT_IP" != "dhcp" ]] && ip_in="$CT_IP"
    while true; do
        ask_value "Statische IP (CIDR, leer = DHCP)" "$ip_in" input
        if [[ -z "$input" ]]; then
            CT_IP="dhcp"
            break
        fi
        if [[ "$input" =~ ^[0-9a-fA-F:.]+/[0-9]+$ ]]; then
            CT_IP="$input"
            break
        fi
        warn "Ungültige IP-Angabe – CIDR wie 192.168.1.50/24 oder leer für DHCP."
        ip_in="$input"
    done
    if [[ "$CT_IP" != "dhcp" ]]; then
        while [[ -z "$CT_GATEWAY" ]]; do
            ask_value "Gateway (z. B. 192.168.1.1)" "${CT_GATEWAY:-}" CT_GATEWAY
            [[ -n "$CT_GATEWAY" ]] || warn "Gateway ist für eine statische IP erforderlich."
        done
    fi

    if [[ -z "$CT_PASSWORD" ]]; then
        local pw=""
        read -rsp "Root-Passwort für den Container (leer = automatisch generieren): " pw || pw=""
        echo
        CT_PASSWORD="$pw"
    fi
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# QUOTETER Heredoc: nichts wird vom Host expandiert. Werte kommen via env.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Bambu MQTT Proxy – In-Container-Setup (idempotent; Install, Update, Re-Run)
# Variablen via env: BASE_DIR, SRC_DIR, CONFIG_DIR, CONFIG_FILE, BIN_PATH,
#                    SERVICE_NAME, SERVICE_USER, UNIT_DIR, APP_PORT,
#                    UPSTREAM_URL, UPSTREAM_REF, INSTALL_FFMPEG, TZ_IN
# =============================================================================
set -Eeuo pipefail
BUILD_TMP=""
trap 'if [ -n "${BUILD_TMP:-}" ]; then rm -rf "$BUILD_TMP"; fi' EXIT
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${BASE_DIR:?BASE_DIR fehlt (env)}"
: "${SRC_DIR:?SRC_DIR fehlt (env)}"
: "${CONFIG_DIR:?CONFIG_DIR fehlt (env)}"
: "${CONFIG_FILE:?CONFIG_FILE fehlt (env)}"
: "${BIN_PATH:?BIN_PATH fehlt (env)}"
: "${SERVICE_NAME:?SERVICE_NAME fehlt (env)}"
: "${SERVICE_USER:?SERVICE_USER fehlt (env)}"
: "${UNIT_DIR:?UNIT_DIR fehlt (env)}"
: "${APP_PORT:?APP_PORT fehlt (env)}"
: "${UPSTREAM_URL:?UPSTREAM_URL fehlt (env)}"
: "${UPSTREAM_REF:?UPSTREAM_REF fehlt (env)}"
TZ_IN="${TZ_IN:-Europe/Berlin}"
INSTALL_FFMPEG="${INSTALL_FFMPEG:-1}"
SERVICE_UNIT="${SERVICE_NAME}.service"

echo ">>> Basis-Abhängigkeiten prüfen (curl, git, ca-certificates) ..."
NEED_PKGS=()
if ! command -v curl >/dev/null 2>&1; then NEED_PKGS+=(curl); fi
if [ ! -f /etc/ssl/certs/ca-certificates.crt ]; then NEED_PKGS+=(ca-certificates); fi
if ! command -v git >/dev/null 2>&1; then NEED_PKGS+=(git); fi
if [ "$INSTALL_FFMPEG" = "1" ] && ! command -v ffmpeg >/dev/null 2>&1; then
    NEED_PKGS+=(ffmpeg)
fi
if [ "${#NEED_PKGS[@]}" -gt 0 ]; then
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends "${NEED_PKGS[@]}"
fi
command -v curl >/dev/null 2>&1 || die "curl fehlt auch nach apt-get install"
command -v git >/dev/null 2>&1 || die "git fehlt auch nach apt-get install"
ok "Basis-Abhängigkeiten bereit"
if [ "$INSTALL_FFMPEG" = "1" ]; then
    if command -v ffmpeg >/dev/null 2>&1; then
        ok "FFmpeg vorhanden (RTSPS-Kameras: X1/P2S/H2 …)"
    else
        warn "FFmpeg nicht installiert – P1/A1-Kameras gehen, X1/P2S/H2-RTSPS zeigen 'FFmpeg is not installed'"
    fi
fi

echo ">>> Zeitzone setzen: ${TZ_IN}"
if [ -f "/usr/share/zoneinfo/${TZ_IN}" ]; then
    ln -sf "/usr/share/zoneinfo/${TZ_IN}" /etc/localtime 2>/dev/null || true
    echo "${TZ_IN}" > /etc/timezone 2>/dev/null || true
fi

echo ">>> Systemuser ${SERVICE_USER} anlegen/prüfen ..."
if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --system --user-group --home-dir "$BASE_DIR" --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi
mkdir -p "$BASE_DIR" "$CONFIG_DIR"
chmod 0755 "$BASE_DIR"
chown root:root "$BASE_DIR" 2>/dev/null || true
chown -R "${SERVICE_USER}:${SERVICE_USER}" "$CONFIG_DIR"
chmod 0700 "$CONFIG_DIR"
ok "Verzeichnisse: ${BASE_DIR} (root), ${CONFIG_DIR} (${SERVICE_USER}, 0700)"

echo ">>> Quellcode holen: ${UPSTREAM_URL} @ ${UPSTREAM_REF} ..."
if [ -d "$SRC_DIR/.git" ]; then
    git -C "$SRC_DIR" fetch --depth 1 origin "$UPSTREAM_REF"
    git -C "$SRC_DIR" checkout -q -f FETCH_HEAD
else
    mkdir -p "$(dirname "$SRC_DIR")"
    rm -rf "$SRC_DIR"
    git clone --depth 1 --branch "$UPSTREAM_REF" "$UPSTREAM_URL" "$SRC_DIR"
fi
chown -R root:root "$SRC_DIR" 2>/dev/null || true
COMMIT=$(git -C "$SRC_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
APP_VERSION="${UPSTREAM_REF} @ ${COMMIT}"
ok "Quellcode: ${APP_VERSION}"

echo ">>> Go-Toolchain passend zu go.mod installieren (offizielles Tarball + SHA-256) ..."
[ -f "$SRC_DIR/scripts/setup-toolchain.sh" ] || die "scripts/setup-toolchain.sh fehlt im Upstream-Checkout."
bash "$SRC_DIR/scripts/setup-toolchain.sh"
GO_BIN="$(command -v go 2>/dev/null || true)"
if [ -z "$GO_BIN" ] && [ -x /usr/local/go/bin/go ]; then
    GO_BIN="/usr/local/go/bin/go"
fi
[ -n "$GO_BIN" ] || die "Go-Binary nicht gefunden (weder PATH noch /usr/local/go/bin/go)."
ok "Go: $("$GO_BIN" version)"

echo ">>> Baue bambu-mqtt-proxy (CGO_ENABLED=0, statisch) ..."
BUILD_TMP="$(mktemp -d)"
(
    cd "$SRC_DIR"
    CGO_ENABLED=0 "$GO_BIN" build -trimpath -ldflags="-s -w" \
        -o "$BUILD_TMP/bambu-mqtt-proxy" ./cmd/bambu-mqtt-proxy
)
[ -x "$BUILD_TMP/bambu-mqtt-proxy" ] || die "Build lieferte kein ausführbares Binary."
ok "Build erfolgreich"

echo ">>> Installiere Binary nach ${BIN_PATH} ..."
mkdir -p "$(dirname "$BIN_PATH")"
cp "$BUILD_TMP/bambu-mqtt-proxy" "${BIN_PATH}.new"
chmod 0755 "${BIN_PATH}.new"
mv -f "${BIN_PATH}.new" "$BIN_PATH"
printf '%s\n' "$APP_VERSION" > "$BASE_DIR/VERSION"
chmod 0644 "$BASE_DIR/VERSION"
ok "Binary installiert (Version ${APP_VERSION})"

echo ">>> Konfiguration prüfen/erzeugen: ${CONFIG_FILE} ..."
if [ ! -f "$CONFIG_FILE" ]; then
    cat > "$CONFIG_FILE" <<YAML
# bambu-mqtt-proxy – Konfiguration (vom Proxmox-Installer erzeugt).
# Empfohlen: bearbeiten unter http://<CT-IP>:${APP_PORT}/config
# (Speichern überschreibt diese Datei und startet den Proxy neu.)
listen:
  - port: 8883
    tls: true
    cert_file: ./certs/proxy.crt
    key_file: ./certs/proxy.key
auth:
  mode: printer
printers: []
http:
  port: ${APP_PORT}
camera:
  enabled: true
mcp:
  enabled: true
log:
  level: info
YAML
    ok "Initiale Konfiguration erzeugt (noch keine Drucker; MQTT/Kamera starten erst nach dem Speichern unter /config)"
else
    ok "Bestehende Konfiguration bleibt erhalten"
fi
chown -R "${SERVICE_USER}:${SERVICE_USER}" "$CONFIG_DIR"
chmod 0700 "$CONFIG_DIR"
chmod 0600 "$CONFIG_FILE"

echo ">>> systemd-Unit schreiben (${UNIT_DIR}/${SERVICE_UNIT}) ..."
mkdir -p "$UNIT_DIR"
cat > "${UNIT_DIR}/${SERVICE_UNIT}" <<UNIT
[Unit]
Description=Bambu MQTT Proxy – multi-client MQTT/camera multiplexer for Bambu Lab printers
Documentation=https://github.com/bradsjm/bambu-mqtt-proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${CONFIG_DIR}
ExecStart=${BIN_PATH} -config ${CONFIG_FILE}
Restart=always
RestartSec=3
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=${CONFIG_DIR}
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native
Environment=TZ=${TZ_IN}

[Install]
WantedBy=multi-user.target
UNIT

echo ">>> Service aktivieren + neu starten ..."
systemctl daemon-reload
systemctl enable "${SERVICE_UNIT}" >/dev/null 2>&1 || true
systemctl restart "${SERVICE_UNIT}"
echo ">>> Setup abgeschlossen. Log: /var/log/bambu-mqtt-proxy-setup.log"
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere/Baue Bambu MQTT Proxy im Container $ct_id"

    local tz_in="$TZ_NAME"
    if [[ -z "$tz_in" ]]; then
        if [[ -r /etc/timezone ]]; then
            tz_in=$(tr -d '[:space:]' < /etc/timezone)
        elif [[ -L /etc/localtime ]]; then
            tz_in=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##')
        fi
    fi
    [[ -n "$tz_in" ]] || tz_in="Europe/Berlin"
    if ! [[ "$tz_in" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]]; then
        warn "Host-Zeitzone '${tz_in}' ungültig – nutze Europe/Berlin"
        tz_in="Europe/Berlin"
    fi

    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    if ! pct exec "$ct_id" -- env \
        BASE_DIR="$BASE_DIR" \
        SRC_DIR="$SRC_DIR" \
        CONFIG_DIR="$CONFIG_DIR" \
        CONFIG_FILE="$CONFIG_FILE" \
        BIN_PATH="$BIN_PATH" \
        SERVICE_NAME="$SERVICE_NAME" \
        SERVICE_USER="$SERVICE_USER" \
        UNIT_DIR="$UNIT_DIR" \
        APP_PORT="$APP_PORT" \
        UPSTREAM_URL="$UPSTREAM_REPO_URL" \
        UPSTREAM_REF="$UPSTREAM_REF" \
        INSTALL_FFMPEG="$INSTALL_FFMPEG" \
        TZ_IN="$tz_in" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/bambu-mqtt-proxy-setup.log'; then
        err "In-Container-Setup fehlgeschlagen – Details im Log oben (Setup-Log: /var/log/bambu-mqtt-proxy-setup.log)."
        return 1
    fi
}

# ── Bestehende Konfiguration lesen ─────────────────────────────────────────
read_existing_port() {
    local ct_id="$1" p=""
    p=$(pct exec "$ct_id" -- awk '
        /^http:[[:space:]]*$/ { in_http=1; next }
        /^[^[:space:]]/ { in_http=0 }
        in_http && /^[[:space:]]+port:/ { gsub(/[^0-9]/, "", $2); print $2; exit }
    ' "$CONFIG_FILE" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$p" =~ ^[0-9]+$ ]] && ((p >= 1 && p <= 65535)); then
        APP_PORT="$p"
    fi
}

read_existing_version() {
    local ct_id="$1"
    pct exec "$ct_id" -- cat "$BASE_DIR/VERSION" 2>/dev/null | head -1 || true
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" cfg_code=""

    header "✅ Verifikation"

    local active=false
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
            active=true
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            break
        fi
        sleep 1
    done
    if $active; then
        ok "Service ${SERVICE_NAME} läuft (systemctl is-active)"
    else
        pct exec "$ct_id" -- systemctl status "$SERVICE_NAME" --no-pager -l || true
        pct exec "$ct_id" -- journalctl -u "$SERVICE_NAME" -n 50 --no-pager || true
        die "Service ${SERVICE_NAME} läuft nicht.
  Debug: pct exec $ct_id -- journalctl -u ${SERVICE_NAME} -e && pct exec $ct_id -- systemctl status ${SERVICE_NAME}"
    fi

    INSTALLED_VERSION=$(read_existing_version "$ct_id")
    if [[ -n "$INSTALLED_VERSION" ]]; then
        ok "Version: ${INSTALLED_VERSION}"
    else
        warn "Versionsdatei ${BASE_DIR}/VERSION nicht lesbar."
    fi

    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" || true)
        if [[ "$code" == "200" ]]; then
            ok "Health-Check im Container: HTTP 200 (${HEALTH_PATH} auf Port ${APP_PORT})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            pct exec "$ct_id" -- systemctl status "$SERVICE_NAME" --no-pager -l || true
            pct exec "$ct_id" -- journalctl -u "$SERVICE_NAME" -n 50 --no-pager || true
            die "Bambu-MQTT-Proxy-Health-Check antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).
  Debug: pct exec $ct_id -- journalctl -u ${SERVICE_NAME} -e --no-pager | tail -50"
        fi
        sleep 2
    done

    cfg_code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               "http://127.0.0.1:${APP_PORT}/config" || true)
    if [[ "$cfg_code" == "200" ]]; then
        ok "Konfigurationsseite im Container: HTTP 200 (/config)"
    else
        warn "Konfigurationsseite /config antwortet mit HTTP ${cfg_code:-unbekannt}."
    fi

    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${APP_PORT}${HEALTH_PATH}" || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${APP_PORT} (HTTP 200 auf ${HEALTH_PATH})"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${APP_PORT}${HEALTH_PATH})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
    else
        warn "Container-IP konnte nicht ermittelt werden."
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🐼 Bambu MQTT Proxy ist bereit!"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  ⚙️  Konfiguration: http://${ct_ip}:${APP_PORT}/config${NC}"
    echo -e "  ${GREEN}  📷 Kamera-Wall:   http://${ct_ip}:${APP_PORT}/camwall${NC}"
    echo -e "  ${GREEN}  🩺 Health:        http://${ct_ip}:${APP_PORT}${HEALTH_PATH}${NC}"
    echo -e "  ${GREEN}  🖥️  Container:     ${CT_ID} (${CT_HOSTNAME})${NC}"
    if [[ -n "$INSTALLED_VERSION" ]]; then
        echo -e "  ${GREEN}  📦 Version:       ${INSTALLED_VERSION}${NC}"
    fi
    echo -e "  ${GREEN}  📁 Konfig/Config: ${CONFIG_DIR} (0700, User ${SERVICE_USER})${NC}"
    echo -e "  ${GREEN}  📡 Client-Endpunkte: MQTT ${ct_ip}:8883 (TLS, User bblp + Zugangscode)"
    echo -e "  ${GREEN}                     Kamera ${ct_ip}:6000 (TLS, Zugangscode wählt Drucker)${NC}"
    echo -e "  ${GREEN}  🚀 Ressourcen:    ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk (${CT_STORAGE:-auto})${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:      pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Container:     root / ${CT_PASSWORD}  (nur für die Container-Konsole)${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer:     v${INSTALLER_VERSION} (Upstream: ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. http://${ct_ip}:${APP_PORT}/config öffnen und mindestens einen Drucker anlegen:"
    echo "     Seriennummer, LAN-IP und 8-stelligen Zugangscode (Drucker → Einstellungen → Netzwerk)."
    echo "     Nach 'Save' startet der Proxy neu und öffnet MQTT 8883 + Kamera 6000."
    echo "  2. Clients umstellen (alle auf die Proxy-IP, Benutzer bblp, Zugangscode = Drucker-Code):"
    echo "     - Home Assistant (ha-bambulab, LAN-Modus): IP ${ct_ip}, Zugangscode des Druckers;"
    echo "       ggf. 'Disable SSL verification' aktivieren (Proxy nutzt selbstsigniertes Zertifikat)."
    echo "     - Bambu Studio / OrcaSlicer, xTouch, OctoPrint: MQTT ${ct_ip}:8883."
    echo "     - Kamera-Apps (Port 6000) und Kamera-Wall im Browser."
    echo "  3. WICHTIG: Kein FTP/FTPS-Upload! Drucke senden aus Bambu Studio läuft NICHT über"
    echo "     diesen Proxy (nur Status/Steuerung/Kamera). Details im README."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- journalctl -u ${SERVICE_NAME} -f"
    echo "  Konsole:   pct enter ${CT_ID}"
    echo ""
    warn "HTTP ${APP_PORT} (/config, /camwall, /mcp) ist NICHT passwortgeschützt – nur im vertrauenswürdigen LAN/VPN betreiben, nie ins Internet öffnen!"
    warn "Ports ${APP_PORT}, 8883 und 6000 müssen von den Clients (gleiches LAN/VLAN) erreichbar sein; keine Cloud nötig."
    warn "Upstream-Build ohne FTP-Upload: Drucke aus Bambu Studio senden scheitert über den Proxy (siehe README)."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – empfohlen: DHCP-Reservierung im Router, damit die Client-Endpunkte stabil bleiben."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🐼 Installiere Bambu MQTT Proxy (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    detect_interactive

    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            warn "ALLE Daten in diesem Container (${CONFIG_DIR}) gehen verloren!"
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        elif $INTERACTIVE && ask_yes_no "Container $existing ($CT_HOSTNAME) existiert bereits – Update durchführen?" j; then
            UPDATE=true
            do_update
            exit 0
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.
  Update:  ${ONE_LINER} --update
  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    prompt_ct_settings
    validate_settings

    # Debian-Template sicherstellen (13 bevorzugt, Fallback 12), arch-bewusst.
    header "🧱 Container-Template"
    local arch template="" t_arch
    arch=$(host_arch)
    if [[ -z "$arch" ]]; then
        die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    fi
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"

    template=$(pveam list local 2>/dev/null | awk '{print $1}' \
        | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein passendes Debian-12/13-Template (${arch}) vorhanden – lade es herunter ..."
        pveam update >/dev/null 2>&1 || true
        template=$(pveam available --section system 2>/dev/null \
            | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available leer?)."
        fi
        pveam download local "$template" >/dev/null 2>&1 || true
    fi
    ok "Template: ${template} (arch ${arch})"

    t_arch="${template%.tar*}"
    t_arch="${t_arch##*_}"
    if [[ "$t_arch" != "$arch" ]]; then
        die "Template '${template}' passt nicht zur Host-Architektur ($(uname -m) → ${arch}).
  Bitte ein ${arch}-Template bereitstellen: pveam available --section system | grep ${arch}"
    fi

    select_storage

    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || ((CT_ID < 100 || CT_ID > 999999999)); then
        die "Ungültige Container-ID: '$CT_ID' (100–999999999 erwartet)"
    fi
    if id_in_use "$CT_ID"; then
        die "ID ${CT_ID} ist bereits belegt (CT oder VM)."
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="${APP_SLUG}-$(date +%s)"
        fi
    fi

    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    # Proxmox net0-Syntax: ip=<CIDR|dhcp>[,gw=<Gateway>] – nicht "gateway=".
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gw=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            curl -fsSL --retry 3 -o "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged "$UNPRIV" \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --description "${APP_NAME} – https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}" \
        --password "$CT_PASSWORD" \
        ${ssh_keys_args[@]+"${ssh_keys_args[@]}"}
    verify_ct_started "$CT_ID"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Bambu MQTT Proxy (Konfiguration in ${CONFIG_DIR} bleibt erhalten)"

    local ct_id=""
    if [[ -n "$CT_ID" ]] && pct status "$CT_ID" &>/dev/null; then
        ct_id="$CT_ID"
    else
        ct_id=$(find_ct_id_by_hostname || true)
    fi
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.
  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    read_existing_port "$ct_id"
    OLD_VERSION=$(read_existing_version "$ct_id")

    # Port nur beim Install setzen; bei --update gilt die bestehende Konfiguration.
    if $PORT_SET; then
        warn "--port wird beim Update ignoriert – HTTP-Port ändern über /config oder in ${CONFIG_FILE}."
    fi

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"
    print_summary

    if [[ -n "$OLD_VERSION" && -n "$INSTALLED_VERSION" && "$OLD_VERSION" != "$INSTALLED_VERSION" ]]; then
        ok "Update abgeschlossen: ${OLD_VERSION} → ${INSTALLED_VERSION}"
    else
        ok "Update abgeschlossen: ${INSTALLED_VERSION:-aktuell}"
    fi
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Bambu MQTT Proxy"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: Konfiguration, Zugangscodes, Zertifikate unter ${CONFIG_DIR}!"
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.
  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Bambu MQTT Proxy"
    info "Installer-Version: v${INSTALLER_VERSION} | Upstream: ${UPSTREAM_OWNER}/${UPSTREAM_REPO}"

    local ct_id=""
    if [[ -n "$CT_ID" ]] && pct status "$CT_ID" &>/dev/null; then
        ct_id="$CT_ID"
    else
        ct_id=$(find_ct_id_by_hostname || true)
    fi
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    read_existing_port "$ct_id"
    INSTALLED_VERSION=$(read_existing_version "$ct_id")

    if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        ok "Service:   ${SERVICE_NAME} läuft (systemctl is-active)"
    else
        err "Service:   ${SERVICE_NAME} läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u ${SERVICE_NAME} -e"
    fi

    if [[ -n "$INSTALLED_VERSION" ]]; then
        info "Version:   ${INSTALLED_VERSION}"
    else
        warn "Version:   nicht lesbar (${BASE_DIR}/VERSION)"
    fi

    local code=""
    code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
           "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
        ok "Health:    im Container HTTP 200 (${HEALTH_PATH} auf Port ${APP_PORT})"
    else
        warn "Health:    im Container HTTP ${code:-unbekannt} (${HEALTH_PATH} auf Port ${APP_PORT})"
    fi

    local ip host_code=""
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ip}:${APP_PORT}${HEALTH_PATH}" || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Web-UI:    http://${ip}:${APP_PORT}  (HTTP 200)"
        else
            warn "Web-UI:    HTTP-Code ${host_code:-unbekannt} von http://${ip}:${APP_PORT}"
        fi
        info "Endpunkte: MQTT ${ip}:8883 (TLS) | Kamera ${ip}:6000 | Konfig http://${ip}:${APP_PORT}/config"
        info "Daten:     ${CONFIG_DIR} | HTTP-Port: ${APP_PORT}"
    else
        warn "Container hat keine IP (läuft er?)."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
