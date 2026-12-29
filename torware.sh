#!/bin/bash
#
# ╔═════════════════════════════════════════════════════════ ╗
# ║      🧅 TORWARE v1.2                                     ║
# ║                                                          ║
# ║  One-click setup for Tor Bridge/Relay nodes              ║
# ║                                                          ║
# ║  • Installs Docker (if needed)                           ║
# ║  • Runs Tor Bridge/Relay in Docker with live stats       ║
# ║  • Snowflake WebRTC proxy support                        ║
# ║  • Auto-start on boot via systemd/OpenRC/SysVinit        ║
# ║  • Easy management via CLI or interactive menu           ║
# ║                                                          ║
# ║  Tor Project: https://www.torproject.org/                ║
# ╚═════════════════════════════════════════════════════════ ╝
#
# Usage:
# curl -sL https://raw.githubusercontent.com/SamNet-dev/torware/main/torware.sh | sudo bash
#
# Tor relay types:
#   Bridge (obfs4) - Hidden entry point, helps censored users (DEFAULT)
#   Middle Relay   - Routes traffic within Tor network
#   Exit Relay     - Final hop, higher risk (advanced users only)
#

# "set -e" is deliberately not used: this is an interactive program, and one
# failed docker or curl call must not close the menu or dashboard. Steps that
# matter check their own result.

# Ensure consistent numeric formatting across locales
# (LC_ALL would win over LC_NUMERIC, and "0,50" is not a number for Docker)
if [ -n "$LC_ALL" ]; then
    export LANG="$LC_ALL"
    unset LC_ALL
fi
export LC_NUMERIC=C

# Require bash 4.2+ (for associative arrays and declare -g)
if [ -z "$BASH_VERSION" ]; then
    echo "Error: This script requires bash. Please run with: bash $0"
    exit 1
fi
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] || { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
    echo "Error: This script requires bash 4.2+ (found $BASH_VERSION). Please upgrade bash."
    exit 1
fi

# Global temp file tracking for cleanup
_TMP_FILES=()
_ALT_SCREEN=false
_cleanup_tmp() {
    local f
    for f in "${_TMP_FILES[@]}"; do
        rm -rf "$f" 2>/dev/null || true
    done
    # Only remove what THIS process made: other torware processes share /tmp
    rm -f "${TMPDIR:-/tmp}/torware_cpu_state_$$" 2>/dev/null || true
    rm -rf "${TMPDIR:-/tmp}"/.tor_dash.$$.* "${TMPDIR:-/tmp}"/.tor_adv.$$.* "${TMPDIR:-/tmp}"/.tor_peers.$$.* 2>/dev/null || true
    if [ "$_ALT_SCREEN" = "true" ]; then
        printf '\033[?25h\033[?7h'
        tput rmcup 2>/dev/null || true
    fi
}
trap '_cleanup_tmp' EXIT

VERSION="1.2"
# Docker image tags. Tor and MTProxy are pinned for reproducibility; Snowflake follows
# :latest because its broker protocol changes. "torware update" pulls and applies new images.
BRIDGE_IMAGE="thetorproject/obfs4-bridge:0.26"
RELAY_IMAGE="osminogin/tor-simple:0.4.9.18"
SNOWFLAKE_IMAGE="thetorproject/snowflake-proxy:latest"
INSTALL_DIR="${INSTALL_DIR:-/opt/torware}"

# Validate INSTALL_DIR is absolute
case "$INSTALL_DIR" in
    /*) ;; # OK
    *) echo "Error: INSTALL_DIR must be an absolute path"; exit 1 ;;
esac

BACKUP_DIR="$INSTALL_DIR/backups"
STATS_DIR="$INSTALL_DIR/relay_stats"
CONTAINERS_DIR="$INSTALL_DIR/containers"
FORCE_REINSTALL=false

# Defaults
RELAY_TYPE="bridge"
NICKNAME=""
CONTACT_INFO=""
BANDWIDTH=5           # Mbps
CONTAINER_COUNT=1
ORPORT_BASE=9001
CONTROLPORT_BASE=9051
PT_PORT_BASE=9100
DATA_CAP_GB=0
EXIT_POLICY="reduced"
DOCKER_CPUS=""
DOCKER_MEMORY=""

# Snowflake proxy settings
SNOWFLAKE_ENABLED="false"
SNOWFLAKE_COUNT=1
SNOWFLAKE_CONTAINER="snowflake-proxy"
SNOWFLAKE_VOLUME="snowflake-data"
SNOWFLAKE_METRICS_PORT=9999
SNOWFLAKE_CPUS="1.5"
SNOWFLAKE_MEMORY="512m"
SNOWFLAKE_CPUS_1=""
SNOWFLAKE_MEMORY_1=""
SNOWFLAKE_CPUS_2=""
SNOWFLAKE_MEMORY_2=""

# Unbounded (Lantern) proxy settings
UNBOUNDED_ENABLED="false"
UNBOUNDED_CONTAINER="unbounded-proxy"
UNBOUNDED_VOLUME="unbounded-data"
UNBOUNDED_IMAGE="torware/unbounded-widget:latest"
UNBOUNDED_CPUS="0.5"
UNBOUNDED_MEMORY="256m"
UNBOUNDED_FREDDIE="https://freddie.iantem.io"
UNBOUNDED_EGRESS="wss://unbounded.iantem.io"
UNBOUNDED_TAG=""

# WebTunnel bridge settings. The bridge is relay "webtunnel" for the functions that take a relay number.
WEBTUNNEL_ENABLED="false"
WEBTUNNEL_CONTAINER="torware-webtunnel"
WEBTUNNEL_IMAGE="thetorproject/webtunnel-bridge:latest"
WEBTUNNEL_WEB_CONTAINER="torware-web"
WEBTUNNEL_WEB_IMAGE="caddy:2.11.9-alpine"
WEBTUNNEL_DOMAIN=""
WEBTUNNEL_PATH=""
WEBTUNNEL_WEB="caddy"
WEBTUNNEL_PORT=15000
WEBTUNNEL_PUBLISH="true"
WEBTUNNEL_CPUS="1"
WEBTUNNEL_MEMORY="512m"

# MTProxy (Telegram) settings
MTPROXY_ENABLED="false"
MTPROXY_CONTAINER="mtproxy"
MTPROXY_IMAGE="nineseconds/mtg:2.3.0"
MTPROXY_PORT=8443
MTPROXY_METRICS_PORT=3129
MTPROXY_DOMAIN="cloudflare.com"
MTPROXY_SECRET=""
MTPROXY_CPUS="0.5"
MTPROXY_MEMORY="128m"
MTPROXY_CONCURRENCY=8192
MTPROXY_BLOCKLIST_COUNTRIES=""

# Telegram settings
TELEGRAM_ENABLED="false"
TELEGRAM_BOT_TOKEN=""
TELEGRAM_CHAT_ID=""
TELEGRAM_INTERVAL=6
TELEGRAM_START_HOUR=0
TELEGRAM_ALERTS_ENABLED="true"
TELEGRAM_DAILY_SUMMARY="true"
TELEGRAM_WEEKLY_SUMMARY="true"
TELEGRAM_SERVER_LABEL=""

#═══════════════════════════════════════════════════════════════════════
# Centralized Configuration
#═══════════════════════════════════════════════════════════════════════
declare -gA CONFIG=(
    # Relay Configuration
    [relay_type]="bridge"
    [relay_nickname]=""
    [relay_contact]=""
    [relay_bandwidth]=5
    [relay_container_count]=1
    [relay_orport_base]=9001
    [relay_controlport_base]=9051
    [relay_ptport_base]=9100
    [relay_data_cap_gb]=0
    [relay_exit_policy]="reduced"

    # Snowflake Proxy
    [snowflake_enabled]="false"
    [snowflake_count]=1
    [snowflake_cpus]="1.5"
    [snowflake_memory]="512m"

    # Unbounded Proxy
    [unbounded_enabled]="false"
    [unbounded_cpus]="0.5"
    [unbounded_memory]="256m"

    # WebTunnel bridge
    [webtunnel_enabled]="false"
    [webtunnel_domain]=""

    # MTProxy (Telegram)
    [mtproxy_enabled]="false"
    [mtproxy_port]=8443
    [mtproxy_domain]="cloudflare.com"
    [mtproxy_secret]=""
    [mtproxy_concurrency]=8192

    # Telegram Integration
    [telegram_enabled]="false"
    [telegram_bot_token]=""
    [telegram_chat_id]=""
    [telegram_interval]=6
)

config_get() {
    local key="$1"
    echo "${CONFIG[$key]:-}"
}

config_set() {
    local key="$1"
    local val="$2"
    CONFIG[$key]="$val"
}

config_sync_from_globals() {
    CONFIG[relay_type]="${RELAY_TYPE:-bridge}"
    CONFIG[relay_nickname]="${NICKNAME:-}"
    CONFIG[relay_contact]="${CONTACT_INFO:-}"
    CONFIG[relay_bandwidth]="${BANDWIDTH:-5}"
    CONFIG[relay_container_count]="${CONTAINER_COUNT:-1}"
    CONFIG[relay_orport_base]="${ORPORT_BASE:-9001}"
    CONFIG[relay_controlport_base]="${CONTROLPORT_BASE:-9051}"
    CONFIG[relay_ptport_base]="${PT_PORT_BASE:-9100}"
    CONFIG[relay_data_cap_gb]="${DATA_CAP_GB:-0}"
    CONFIG[snowflake_enabled]="${SNOWFLAKE_ENABLED:-false}"
    CONFIG[snowflake_count]="${SNOWFLAKE_COUNT:-1}"
    CONFIG[unbounded_enabled]="${UNBOUNDED_ENABLED:-false}"
    CONFIG[webtunnel_enabled]="${WEBTUNNEL_ENABLED:-false}"
    CONFIG[webtunnel_domain]="${WEBTUNNEL_DOMAIN:-}"
    CONFIG[mtproxy_enabled]="${MTPROXY_ENABLED:-false}"
    CONFIG[mtproxy_port]="${MTPROXY_PORT:-8443}"
    CONFIG[mtproxy_domain]="${MTPROXY_DOMAIN:-cloudflare.com}"
    CONFIG[telegram_enabled]="${TELEGRAM_ENABLED:-false}"
    CONFIG[telegram_bot_token]="${TELEGRAM_BOT_TOKEN:-}"
    CONFIG[telegram_chat_id]="${TELEGRAM_CHAT_ID:-}"
}

config_sync_to_globals() {
    RELAY_TYPE="${CONFIG[relay_type]}"
    NICKNAME="${CONFIG[relay_nickname]}"
    CONTACT_INFO="${CONFIG[relay_contact]}"
    BANDWIDTH="${CONFIG[relay_bandwidth]}"
    CONTAINER_COUNT="${CONFIG[relay_container_count]}"
    ORPORT_BASE="${CONFIG[relay_orport_base]}"
    CONTROLPORT_BASE="${CONFIG[relay_controlport_base]}"
    PT_PORT_BASE="${CONFIG[relay_ptport_base]}"
    DATA_CAP_GB="${CONFIG[relay_data_cap_gb]}"
    SNOWFLAKE_ENABLED="${CONFIG[snowflake_enabled]}"
    SNOWFLAKE_COUNT="${CONFIG[snowflake_count]}"
    UNBOUNDED_ENABLED="${CONFIG[unbounded_enabled]}"
    WEBTUNNEL_ENABLED="${CONFIG[webtunnel_enabled]}"
    WEBTUNNEL_DOMAIN="${CONFIG[webtunnel_domain]}"
    MTPROXY_ENABLED="${CONFIG[mtproxy_enabled]}"
    MTPROXY_PORT="${CONFIG[mtproxy_port]}"
    MTPROXY_DOMAIN="${CONFIG[mtproxy_domain]}"
    TELEGRAM_ENABLED="${CONFIG[telegram_enabled]}"
    TELEGRAM_BOT_TOKEN="${CONFIG[telegram_bot_token]}"
    TELEGRAM_CHAT_ID="${CONFIG[telegram_chat_id]}"
}

# Colors — disable when stdout is not a terminal
if [ -t 1 ]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    MAGENTA='\033[0;35m'
    BOLD='\033[1m'
    DIM='\033[2m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' MAGENTA='' BOLD='' DIM='' NC=''
fi

#═══════════════════════════════════════════════════════════════════════
# Utility Functions
#═══════════════════════════════════════════════════════════════════════

# Structured logging support
LOG_FORMAT="${LOG_FORMAT:-text}"  # text or json
LOG_FILE="${LOG_FILE:-}"          # Optional file output

log_json() {
    local level="$1" msg="$2"
    local ts
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    # Escape special JSON characters in message
    msg="${msg//\\/\\\\}"
    msg="${msg//\"/\\\"}"
    msg="${msg//$'\n'/\\n}"
    msg="${msg//$'\r'/\\r}"
    msg="${msg//$'\t'/\\t}"
    msg="${msg//[[:cntrl:]]/}"
    local json="{\"timestamp\":\"$ts\",\"level\":\"$level\",\"message\":\"$msg\"}"

    if [ -n "$LOG_FILE" ]; then
        echo "$json" >> "$LOG_FILE"
    fi

    if [ "$LOG_FORMAT" = "json" ]; then
        echo "$json"
        return 0
    fi
    return 1
}

print_header() {
    local W=57
    local bar="═════════════════════════════════════════════════════════"
    echo -e "${CYAN}"
    echo "╔${bar}╗"
    # 🧅 emoji = 2 display cols but 1 char; "  🧅 " = 5 display cols, printf sees 4 → use W-5+1=53
    printf "║  🧅 %-52s║\n" "TORWARE v${VERSION}"
    echo "╠${bar}╣"
    # — is 1 display col, 1 char; normal printf works. Content: 2+53+2=57
    printf "║  %-57s║\n" "Tor Bridge/Relay nodes — easy setup & management"
    echo "╚${bar}╝"
    echo -e "${NC}"
}

log_info() {
    log_json "INFO" "$1" || echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    log_json "SUCCESS" "$1" || echo -e "${GREEN}[✓]${NC} $1"
}

log_warn() {
    log_json "WARN" "$1" >&2 || echo -e "${YELLOW}[!]${NC} $1" >&2
}

log_error() {
    log_json "ERROR" "$1" >&2 || echo -e "${RED}[✗]${NC} $1" >&2
}

check_root() {
    if [ "$EUID" -ne 0 ]; then
        log_error "This script must be run as root (use sudo)"
        exit 1
    fi
}

validate_port() {
    local port="$1"
    # No leading zeros: bash arithmetic would read them as octal
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$port" -le 65535 ]
}

# CPU limit: a number above 0 (Docker treats 0 as "unlimited")
valid_cpus() {
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3})?$ ]] && [[ "$1" =~ [1-9] ]]
}

# RAM limit: a number with m or g, at least 32m (Docker refuses tiny limits)
valid_memory() {
    [[ "$1" =~ ^([1-9][0-9]{0,5})([mMgG])$ ]] || return 1
    [[ "${BASH_REMATCH[2]}" == [gG] ]] || [ "${BASH_REMATCH[1]}" -ge 32 ]
}

valid_domain() {
    [ ${#1} -le 253 ] && [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$1" == *.* ]]
}

# Docker refuses more CPUs than the machine has
clamp_cpus() {
    awk -v req="$1" -v cores="$(get_cpu_cores)" 'BEGIN{c=req+0; if(c>cores+0) c=cores+0; if(c<=0) c=0.5; if(c<0.01) c=0.01; printf "%.2f",c}'
}

port_in_use() {
    ss -tln 2>/dev/null | grep -q ":$1 " || netstat -tln 2>/dev/null | grep -q ":$1 "
}

# Prints what Torware itself uses a port for; fails if it is free for other use
torware_port_user() {
    local port="$1" i
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        [ "$port" = "$(get_container_orport "$i")" ] && { echo "relay $i ORPort"; return 0; }
        [ "$port" = "$(get_container_controlport "$i")" ] && { echo "relay $i ControlPort"; return 0; }
        if [ "$(get_container_relay_type "$i")" = "bridge" ] && [ "$port" = "$(get_container_ptport "$i")" ]; then
            echo "relay $i obfs4 port"; return 0
        fi
    done
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        case "$WEBTUNNEL_WEB:$port" in
            caddy:80|caddy:443|own:"$WEBTUNNEL_PORT") echo "the WebTunnel bridge"; return 0 ;;
        esac
    fi
    case "$port" in
        9998|9999) echo "Snowflake metrics"; return 0 ;;
        "${MTPROXY_METRICS_PORT:-3129}") echo "MTProxy metrics"; return 0 ;;
    esac
    return 1
}

has_systemd() {
    command -v systemctl &>/dev/null && [ -d /run/systemd/system ]
}

container_running() {
    [ "$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null)" = "running" ]
}

container_exists() {
    docker container inspect "$1" &>/dev/null
}

# Some terminals have no terminfo entry on the server; never fail on that
clear() {
    command clear 2>/dev/null || printf '\033[H\033[2J'
}

pause() {
    printf '  %s' "${1:-Press any key to continue...}"
    { read -n 1 -s -r < /dev/tty; } 2>/dev/null || true
    echo ""
}

format_bytes() {
    local bytes=$1
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    if [ -z "$bytes" ] || [ "$bytes" = "0" ]; then
        echo "0 B"
        return
    fi
    if [ "$bytes" -lt 1024 ] 2>/dev/null; then
        echo "${bytes} B"
    elif [ "$bytes" -lt 1048576 ] 2>/dev/null; then
        echo "$(awk -v b="$bytes" 'BEGIN {printf "%.1f", b/1024}') KB"
    elif [ "$bytes" -lt 1073741824 ] 2>/dev/null; then
        echo "$(awk -v b="$bytes" 'BEGIN {printf "%.2f", b/1048576}') MB"
    else
        echo "$(awk -v b="$bytes" 'BEGIN {printf "%.2f", b/1073741824}') GB"
    fi
}

format_number() {
    local num=$1
    if [ -z "$num" ] || [ "$num" = "0" ]; then
        echo "0"
        return
    fi
    if [ "$num" -ge 1000000 ] 2>/dev/null; then
        echo "$(awk -v n="$num" 'BEGIN {printf "%.1f", n/1000000}')M"
    elif [ "$num" -ge 1000 ] 2>/dev/null; then
        echo "$(awk -v n="$num" 'BEGIN {printf "%.1f", n/1000}')K"
    else
        echo "$num"
    fi
}

format_duration() {
    local secs=$1
    [[ "$secs" =~ ^-?[0-9]+$ ]] || secs=0
    if [ "$secs" -lt 1 ]; then
        echo "0s"
        return
    fi
    local days=$((secs / 86400))
    local hours=$(( (secs % 86400) / 3600 ))
    local mins=$(( (secs % 3600) / 60 ))
    local remaining=$((secs % 60))
    if [ "$days" -gt 0 ]; then
        echo "${days}d ${hours}h ${mins}m"
    elif [ "$hours" -gt 0 ]; then
        echo "${hours}h ${mins}m"
    elif [ "$mins" -gt 0 ]; then
        echo "${mins}m"
    else
        echo "${remaining}s"
    fi
}

# Escape text for Telegram's legacy Markdown, which knows only these four
escape_md() {
    local text="$1"
    text="${text//\*/\\*}"
    text="${text//_/\\_}"
    text="${text//\`/\\\`}"
    text="${text//\[/\\[}"
    echo "$text"
}

# Convert 2-letter country code to human-readable name
country_code_to_name() {
    local cc="${1,,}"
    case "$cc" in
        # Americas (18)
        us) echo "United States" ;; ca) echo "Canada" ;; mx) echo "Mexico" ;;
        br) echo "Brazil" ;; ar) echo "Argentina" ;; co) echo "Colombia" ;;
        cl) echo "Chile" ;; pe) echo "Peru" ;; ve) echo "Venezuela" ;;
        ec) echo "Ecuador" ;; bo) echo "Bolivia" ;; py) echo "Paraguay" ;;
        uy) echo "Uruguay" ;; cu) echo "Cuba" ;; cr) echo "Costa Rica" ;;
        pa) echo "Panama" ;; do) echo "Dominican Rep." ;; gt) echo "Guatemala" ;;
        # Europe West (16)
        gb|uk) echo "United Kingdom" ;; de) echo "Germany" ;; fr) echo "France" ;;
        nl) echo "Netherlands" ;; be) echo "Belgium" ;; at) echo "Austria" ;;
        ch) echo "Switzerland" ;; ie) echo "Ireland" ;; lu) echo "Luxembourg" ;;
        es) echo "Spain" ;; pt) echo "Portugal" ;; it) echo "Italy" ;;
        gr) echo "Greece" ;; mt) echo "Malta" ;; cy) echo "Cyprus" ;;
        is) echo "Iceland" ;;
        # Europe North (7)
        se) echo "Sweden" ;; no) echo "Norway" ;; fi) echo "Finland" ;;
        dk) echo "Denmark" ;; ee) echo "Estonia" ;; lv) echo "Latvia" ;;
        lt) echo "Lithuania" ;;
        # Europe East (16)
        pl) echo "Poland" ;; cz) echo "Czech Rep." ;; sk) echo "Slovakia" ;;
        hu) echo "Hungary" ;; ro) echo "Romania" ;; bg) echo "Bulgaria" ;;
        hr) echo "Croatia" ;; rs) echo "Serbia" ;; si) echo "Slovenia" ;;
        ba) echo "Bosnia" ;; mk) echo "N. Macedonia" ;; al) echo "Albania" ;;
        me) echo "Montenegro" ;; ua) echo "Ukraine" ;; md) echo "Moldova" ;;
        by) echo "Belarus" ;;
        # Russia & Central Asia (6)
        ru) echo "Russia" ;; kz) echo "Kazakhstan" ;; uz) echo "Uzbekistan" ;;
        tm) echo "Turkmenistan" ;; kg) echo "Kyrgyzstan" ;; tj) echo "Tajikistan" ;;
        # Middle East (10)
        tr) echo "Turkey" ;; il) echo "Israel" ;; sa) echo "Saudi Arabia" ;;
        ae) echo "UAE" ;; ir) echo "Iran" ;; iq) echo "Iraq" ;;
        sy) echo "Syria" ;; jo) echo "Jordan" ;; lb) echo "Lebanon" ;;
        qa) echo "Qatar" ;;
        # Africa (12)
        za) echo "South Africa" ;; ng) echo "Nigeria" ;; ke) echo "Kenya" ;;
        eg) echo "Egypt" ;; ma) echo "Morocco" ;; tn) echo "Tunisia" ;;
        gh) echo "Ghana" ;; et) echo "Ethiopia" ;; tz) echo "Tanzania" ;;
        ug) echo "Uganda" ;; dz) echo "Algeria" ;; ly) echo "Libya" ;;
        # Asia East (8)
        cn) echo "China" ;; jp) echo "Japan" ;; kr) echo "South Korea" ;;
        tw) echo "Taiwan" ;; hk) echo "Hong Kong" ;; mn) echo "Mongolia" ;;
        kp) echo "North Korea" ;; mo) echo "Macau" ;;
        # Asia South & Southeast (14)
        in) echo "India" ;; pk) echo "Pakistan" ;; bd) echo "Bangladesh" ;;
        np) echo "Nepal" ;; lk) echo "Sri Lanka" ;; mm) echo "Myanmar" ;;
        th) echo "Thailand" ;; vn) echo "Vietnam" ;; ph) echo "Philippines" ;;
        id) echo "Indonesia" ;; my) echo "Malaysia" ;; sg) echo "Singapore" ;;
        kh) echo "Cambodia" ;; la) echo "Laos" ;;
        # Oceania & Caucasus (6)
        au) echo "Australia" ;; nz) echo "New Zealand" ;; ge) echo "Georgia" ;;
        am) echo "Armenia" ;; az) echo "Azerbaijan" ;; bh) echo "Bahrain" ;;
        mu) echo "Mauritius" ;; zm) echo "Zambia" ;; sd) echo "Sudan" ;;
        zw) echo "Zimbabwe" ;; mz) echo "Mozambique" ;; cm) echo "Cameroon" ;;
        ci) echo "Ivory Coast" ;; sn) echo "Senegal" ;; cd) echo "DR Congo" ;;
        ao) echo "Angola" ;; om) echo "Oman" ;; kw) echo "Kuwait" ;;
        '??') echo "Unknown" ;;
        *) echo "$cc" | tr '[:lower:]' '[:upper:]' ;;
    esac
}

#═══════════════════════════════════════════════════════════════════════
# OS Detection & Package Management
#═══════════════════════════════════════════════════════════════════════

detect_os() {
    OS="unknown"
    OS_VERSION="unknown"
    OS_FAMILY="unknown"
    HAS_SYSTEMD=false
    PKG_MANAGER="unknown"

    if [ -f /etc/os-release ] && [ -r /etc/os-release ]; then
        # Read only the specific vars we need (avoid executing arbitrary content)
        OS=$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"' | head -1)
        OS_VERSION=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"' | head -1)
        OS="${OS:-unknown}"
        OS_VERSION="${OS_VERSION:-unknown}"
    elif [ -f /etc/redhat-release ]; then
        OS="rhel"
    elif [ -f /etc/debian_version ]; then
        OS="debian"
    elif [ -f /etc/alpine-release ]; then
        OS="alpine"
    elif [ -f /etc/arch-release ]; then
        OS="arch"
    elif [ -f /etc/SuSE-release ] || [ -f /etc/SUSE-brand ]; then
        OS="opensuse"
    else
        OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    fi

    # Derivatives (Nobara, CachyOS, Devuan...) name their parent in ID_LIKE
    local os_id="$OS"
    case "$OS" in
        ubuntu|debian|linuxmint|pop|elementary|zorin|kali|raspbian|rhel|centos|fedora|rocky|almalinux|ol|oracle|amazon|amzn|arch|manjaro|endeavouros|garuda|opensuse*|sles|alpine) ;;
        postmarketos) os_id="alpine" ;;
        *)
            local _like
            for _like in $(sed -n 's/^ID_LIKE=//p' /etc/os-release 2>/dev/null | tr -d '"' | head -1); do
                case "$_like" in
                    debian|ubuntu|rhel|centos|fedora|arch|opensuse|alpine) os_id="$_like"; break ;;
                    suse) os_id="opensuse"; break ;;
                esac
            done
            ;;
    esac

    case "$os_id" in
        ubuntu|debian|linuxmint|pop|elementary|zorin|kali|raspbian)
            OS_FAMILY="debian"
            PKG_MANAGER="apt"
            ;;
        rhel|centos|fedora|rocky|almalinux|ol|oracle|amazon|amzn)
            OS_FAMILY="rhel"
            if command -v dnf &>/dev/null; then
                PKG_MANAGER="dnf"
            else
                PKG_MANAGER="yum"
            fi
            ;;
        arch|manjaro|endeavouros|garuda)
            OS_FAMILY="arch"
            PKG_MANAGER="pacman"
            ;;
        opensuse*|sles)
            OS_FAMILY="suse"
            PKG_MANAGER="zypper"
            ;;
        alpine)
            OS_FAMILY="alpine"
            PKG_MANAGER="apk"
            ;;
        *)
            OS_FAMILY="unknown"
            PKG_MANAGER="unknown"
            ;;
    esac

    has_systemd && HAS_SYSTEMD=true

    log_info "Detected: $OS ($OS_FAMILY family), Package manager: $PKG_MANAGER"

    if command -v podman &>/dev/null && ! command -v docker &>/dev/null; then
        log_warn "Podman detected. This script is optimized for Docker."
        log_warn "If installation fails, consider installing 'docker-ce' manually."
    fi
}

install_package() {
    local package="$1"
    log_info "Installing $package..."

    case "$PKG_MANAGER" in
        apt)
            if [ "$_APT_UPDATED" != "true" ]; then
                apt-get update -q || log_warn "apt-get update failed, attempting install anyway..."
                _APT_UPDATED=true
            fi
            if DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$package"; then
                log_success "$package installed successfully"
            else
                log_error "Failed to install $package"
                return 1
            fi
            ;;
        dnf)
            if dnf install -y -q "$package"; then
                log_success "$package installed successfully"
            else
                log_error "Failed to install $package"
                return 1
            fi
            ;;
        yum)
            if yum install -y -q "$package"; then
                log_success "$package installed successfully"
            else
                log_error "Failed to install $package"
                return 1
            fi
            ;;
        pacman)
            if pacman -S --noconfirm --needed "$package"; then
                log_success "$package installed successfully"
            else
                log_error "Failed to install $package"
                return 1
            fi
            ;;
        zypper)
            if zypper install -y -n "$package"; then
                log_success "$package installed successfully"
            else
                log_error "Failed to install $package"
                return 1
            fi
            ;;
        apk)
            if apk add --no-cache "$package"; then
                log_success "$package installed successfully"
            else
                log_error "Failed to install $package"
                return 1
            fi
            ;;
        *)
            log_warn "Unknown package manager. Please install $package manually."
            return 1
            ;;
    esac
}

check_dependencies() {
    if [ "$OS_FAMILY" = "alpine" ]; then
        if ! command -v bash &>/dev/null; then
            log_info "Installing bash..."
            apk add --no-cache bash 2>/dev/null
        fi
    fi

    if ! command -v curl &>/dev/null; then
        install_package curl || log_warn "Could not install curl automatically"
    fi

    if ! command -v awk &>/dev/null; then
        install_package gawk || log_warn "Could not install gawk"
    fi

    if ! command -v free &>/dev/null; then
        case "$PKG_MANAGER" in
            apt|dnf|yum) install_package procps || log_warn "Could not install procps" ;;
            pacman) install_package procps-ng || log_warn "Could not install procps" ;;
            zypper) install_package procps || log_warn "Could not install procps" ;;
            apk) install_package procps || log_warn "Could not install procps" ;;
        esac
    fi

    if ! command -v tput &>/dev/null; then
        case "$PKG_MANAGER" in
            apt) install_package ncurses-bin || log_warn "Could not install ncurses-bin" ;;
            apk) install_package ncurses || log_warn "Could not install ncurses" ;;
            *) install_package ncurses || log_warn "Could not install ncurses" ;;
        esac
    fi

    # netcat for ControlPort communication
    if ! command -v nc &>/dev/null && ! command -v ncat &>/dev/null; then
        case "$PKG_MANAGER" in
            apt) install_package netcat-openbsd || log_warn "Could not install netcat" ;;
            dnf|yum) install_package nmap-ncat || log_warn "Could not install ncat" ;;
            pacman) install_package openbsd-netcat || log_warn "Could not install netcat" ;;
            zypper) install_package netcat-openbsd || log_warn "Could not install netcat" ;;
            apk) install_package netcat-openbsd || log_warn "Could not install netcat" ;;
        esac
    fi

    # qrencode is optional — only useful for bridge line QR codes
    if ! command -v qrencode &>/dev/null; then
        local _qr_pkg="qrencode"
        [ "$PKG_MANAGER" = "apk" ] && _qr_pkg="libqrencode-tools"
        install_package "$_qr_pkg" 2>/dev/null || log_info "qrencode not installed (optional — for QR codes)"
    fi
}

#═══════════════════════════════════════════════════════════════════════
# System Resource Detection
#═══════════════════════════════════════════════════════════════════════

get_ram_mb() {
    local ram=""
    if command -v free &>/dev/null; then
        ram=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}')
    fi
    if [ -z "$ram" ] || [ "$ram" = "0" ]; then
        if [ -f /proc/meminfo ]; then
            local kb=$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)
            if [ -n "$kb" ]; then
                ram=$((kb / 1024))
            fi
        fi
    fi
    if [ -z "$ram" ] || [ "$ram" -lt 1 ] 2>/dev/null; then
        echo 1  # Fallback: 1MB (prevents division-by-zero in callers)
    else
        echo "$ram"
    fi
}

get_cpu_cores() {
    local cores=1
    if command -v nproc &>/dev/null; then
        cores=$(nproc)
    elif [ -f /proc/cpuinfo ]; then
        cores=$(grep -c ^processor /proc/cpuinfo)
    fi
    if [ -z "$cores" ] || [ "$cores" -lt 1 ] 2>/dev/null; then
        echo 1
    else
        echo "$cores"
    fi
}

is_ipv4() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do [ "$((10#$o))" -le 255 ] || return 1; done
}

# Public IPv4 address, or nothing. IPv4 only: the relays and proxies listen on IPv4.
get_public_ip() {
    local url ip
    for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
        ip=$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]')
        if is_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

# Sets _PUBLIC_IP, looked up at most once every 5 minutes. Call it directly, not in $( ).
_PUBLIC_IP=""
_PUBLIC_IP_TS=0
load_public_ip() {
    local now
    now=$(date +%s)
    if [ -z "$_PUBLIC_IP" ] || [ $((now - _PUBLIC_IP_TS)) -ge 300 ]; then
        _PUBLIC_IP=$(get_public_ip)
        _PUBLIC_IP_TS=$now
    fi
    [ -n "$_PUBLIC_IP" ]
}

get_net_speed() {
    local iface
    iface=$(ip route 2>/dev/null | awk '/^default/{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
    if [ -z "$iface" ]; then
        echo "0.00 0.00"
        return
    fi

    local rx1 tx1 rx2 tx2
    rx1=$(cat /sys/class/net/"$iface"/statistics/rx_bytes 2>/dev/null || echo 0)
    tx1=$(cat /sys/class/net/"$iface"/statistics/tx_bytes 2>/dev/null || echo 0)
    sleep 0.5
    rx2=$(cat /sys/class/net/"$iface"/statistics/rx_bytes 2>/dev/null || echo 0)
    tx2=$(cat /sys/class/net/"$iface"/statistics/tx_bytes 2>/dev/null || echo 0)

    local rx_speed tx_speed
    rx_speed=$(awk -v r1="$rx1" -v r2="$rx2" 'BEGIN {printf "%.2f", (r2 - r1) * 2 * 8 / 1000000}')
    tx_speed=$(awk -v t1="$tx1" -v t2="$tx2" 'BEGIN {printf "%.2f", (t2 - t1) * 2 * 8 / 1000000}')

    echo "$rx_speed $tx_speed"
}

#═══════════════════════════════════════════════════════════════════════
# Docker Installation
#═══════════════════════════════════════════════════════════════════════

start_docker_daemon() {
    if has_systemd; then
        systemctl enable docker &>/dev/null || true
        systemctl start docker 2>/dev/null || true
    else
        if command -v rc-update &>/dev/null; then
            rc-update add docker default 2>/dev/null || true
        elif command -v update-rc.d &>/dev/null; then
            update-rc.d docker defaults 2>/dev/null || true
        elif command -v chkconfig &>/dev/null; then
            chkconfig docker on 2>/dev/null || true
        fi
        rc-service docker start 2>/dev/null || service docker start 2>/dev/null || /etc/init.d/docker start 2>/dev/null || true
    fi
}

wait_for_docker() {
    local retries=30
    while ! docker info &>/dev/null; do
        retries=$((retries - 1))
        [ "$retries" -le 0 ] && return 1
        sleep 1
    done
}

install_docker() {
    if command -v docker &>/dev/null; then
        if ! docker info &>/dev/null; then
            log_info "Docker is installed but not running. Starting it..."
            start_docker_daemon
        fi
        if ! wait_for_docker; then
            log_error "Docker is installed but does not respond. Start it, then run this installer again."
            return 1
        fi
        log_success "Docker is ready"
        return 0
    fi

    log_info "Installing Docker..."

    # get.docker.com does not support these, but their own repos have Docker
    case "$OS_FAMILY:$OS" in
        arch:*) install_package docker || true ;;
        suse:*) install_package docker || true ;;
        *:amzn|*:amazon) install_package docker || true ;;
        *:kali) install_package docker.io || true ;;
        *:nobara) install_package moby-engine || true ;;
        alpine:*)
            if ! apk add --no-cache docker docker-cli-compose 2>/dev/null; then
                log_error "Failed to install Docker on Alpine"
                return 1
            fi
            ;;
    esac

    if ! command -v docker &>/dev/null; then
        # Download Docker install script first, then execute (safer than piping curl|sh)
        local docker_script
        docker_script=$(mktemp) || { log_error "Failed to create temp file"; return 1; }
        if ! curl -fsSL https://get.docker.com -o "$docker_script"; then
            rm -f "$docker_script"
            log_error "Failed to download Docker installation script."
            log_info "Try installing docker manually: https://docs.docker.com/engine/install/"
            return 1
        fi
        if ! sh "$docker_script"; then
            rm -f "$docker_script"
            log_error "Official Docker installation script failed."
            log_info "Try installing docker manually: https://docs.docker.com/engine/install/"
            return 1
        fi
        rm -f "$docker_script"
    fi

    start_docker_daemon
    wait_for_docker

    if docker info &>/dev/null; then
        log_success "Docker installed successfully"
    else
        log_error "Docker installation may have failed. Please check manually."
        return 1
    fi
}

#═══════════════════════════════════════════════════════════════════════
# Container Naming & Configuration Helpers
#═══════════════════════════════════════════════════════════════════════

# Numbers of the Tor relays, and "webtunnel" for the WebTunnel bridge
relay_ids() {
    seq 1 "${CONTAINER_COUNT:-1}"
    [ "$WEBTUNNEL_ENABLED" != "true" ] || echo webtunnel
}

relay_label() {
    [ "$1" = "webtunnel" ] && echo "WebTunnel bridge" || echo "Relay $1"
}

get_container_name() {
    local idx=$1
    if [ "$idx" -le 1 ] 2>/dev/null; then
        echo "torware"
    else
        echo "torware-${idx}"
    fi
}

get_volume_name() {
    local idx=$1
    echo "relay-data-${idx}"
}

get_snowflake_name() {
    local idx=$1
    if [ "$idx" -le 1 ] 2>/dev/null; then
        echo "snowflake-proxy"
    else
        echo "snowflake-proxy-${idx}"
    fi
}

get_snowflake_volume() {
    local idx=$1
    if [ "$idx" -le 1 ] 2>/dev/null; then
        echo "snowflake-data"
    else
        echo "snowflake-data-${idx}"
    fi
}

get_snowflake_metrics_port() {
    local idx=$1
    echo $((10000 - idx))
}

get_snowflake_cpus() {
    local idx=$1
    local var="SNOWFLAKE_CPUS_${idx}"
    local val="${!var}"
    if [ -n "$val" ]; then
        echo "$val"
    else
        echo "${SNOWFLAKE_CPUS:-1.5}"
    fi
}

get_snowflake_memory() {
    local idx=$1
    local var="SNOWFLAKE_MEMORY_${idx}"
    local val="${!var}"
    if [ -n "$val" ]; then
        echo "$val"
    else
        echo "${SNOWFLAKE_MEMORY:-512m}"
    fi
}

get_snowflake_default_cpus() {
    local cores=$(nproc 2>/dev/null || echo 1)
    if [ "$cores" -ge 2 ]; then
        echo "1.5"
    else
        echo "1.0"
    fi
}

get_snowflake_default_memory() {
    local total_mb=$(awk '/MemTotal/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    if [ "$total_mb" -ge 3500 ]; then
        echo "1g"
    else
        echo "512m"
    fi
}

get_unbounded_default_cpus() {
    local cores=$(nproc 2>/dev/null || echo 1)
    if [ "$cores" -ge 2 ]; then
        echo "0.5"
    else
        echo "0.25"
    fi
}

get_unbounded_default_memory() {
    local total_mb=$(awk '/MemTotal/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    if [ "$total_mb" -ge 1024 ]; then
        echo "256m"
    else
        echo "128m"
    fi
}

is_unbounded_running() {
    container_running "$UNBOUNDED_CONTAINER"
}

get_container_orport() {
    local idx=$1
    local var="ORPORT_${idx}"
    local val="${!var}"
    if [ -n "$val" ]; then
        echo "$val"
    else
        echo $((ORPORT_BASE + idx - 1))
    fi
}

get_container_controlport() {
    local idx=$1
    # Inside its container, see controlport_query
    [ "$idx" != "webtunnel" ] || { echo webtunnel; return; }
    echo $((CONTROLPORT_BASE + idx - 1))
}

get_container_ptport() {
    local idx=$1
    local var="PT_PORT_${idx}"
    local val="${!var}"
    if [ -n "$val" ]; then
        echo "$val"
    else
        echo $((PT_PORT_BASE + idx - 1))
    fi
}

get_container_bandwidth() {
    local idx=$1
    local var="BANDWIDTH_${idx}"
    local val="${!var}"
    if [ -n "$val" ]; then
        echo "$val"
    else
        echo "$BANDWIDTH"
    fi
}

get_container_cpus() {
    local idx=$1
    local var="CPUS_${idx}"
    echo "${!var}"
}

get_container_memory() {
    local idx=$1
    local var="MEMORY_${idx}"
    echo "${!var}"
}

get_container_relay_type() {
    local idx=$1
    [ "$idx" != "webtunnel" ] || { echo bridge; return; }
    local var="RELAY_TYPE_${idx}"
    local val="${!var}"
    if [ -n "$val" ]; then
        echo "$val"
    else
        echo "$RELAY_TYPE"
    fi
}

get_container_exit_policy() {
    local var="EXIT_POLICY_${1}"
    echo "${!var:-${EXIT_POLICY:-reduced}}"
}

# BandwidthRate in bytes/s, or nothing for unlimited. Tor refuses less than 75 KB/s.
get_container_bw_bytes() {
    local bw
    bw=$(get_container_bandwidth "$1")
    [ -z "$bw" ] || [ "$bw" = "-1" ] || awk -v b="$bw" 'BEGIN {v=b*125000; if(v<76800) v=76800; printf "%.0f", v}'
}

get_container_nickname() {
    local idx=$1
    if [ "$idx" = "webtunnel" ]; then
        local nick="${NICKNAME:-Torware}"
        echo "${nick:0:17}WT"
    elif [ "$idx" -le 1 ] 2>/dev/null; then
        echo "$NICKNAME"
    else
        # Tor allows 19 characters in total
        echo "${NICKNAME:0:$((19 - ${#idx}))}${idx}"
    fi
}

#═══════════════════════════════════════════════════════════════════════
# Torrc Generation
#═══════════════════════════════════════════════════════════════════════

generate_torrc() {
    local idx=$1
    local orport=$(get_container_orport $idx)
    local controlport=$(get_container_controlport $idx)
    local ptport=$(get_container_ptport $idx)
    local nick=$(get_container_nickname $idx)
    local torrc_dir="$CONTAINERS_DIR/relay-${idx}"

    mkdir -p "$torrc_dir"

    # Sanitize contact info for torrc (strip quotes that could break the directive)
    local safe_contact
    safe_contact=$(printf '%s' "$CONTACT_INFO" | tr -d '\042\134')

    # Bandwidth in bytes/sec for torrc; burst is 2x the rate
    local bw_bytes bw_burst=""
    bw_bytes=$(get_container_bw_bytes $idx)
    [ -n "$bw_bytes" ] && bw_burst=$((bw_bytes * 2))

    # Public IP for the Address directive (critical for NAT/cloud providers)
    load_public_ip
    local public_ip="$_PUBLIC_IP"
    local torrc_file="$torrc_dir/torrc"

    cat > "$torrc_file" << EOF
# Torware Configuration - Generated by torware.sh v${VERSION}
# Container: $(get_container_name $idx)
# Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')

# Identity
Nickname ${nick}
ContactInfo "${safe_contact}"
EOF

    # Set Address directive so Tor knows its public IP (required on NAT/cloud)
    if [ -n "$public_ip" ]; then
        echo "Address ${public_ip}" >> "$torrc_file"
    fi

    cat >> "$torrc_file" << EOF

# Network Ports (no SOCKS port: a second relay on this host could not bind it)
SocksPort 0
ORPort ${orport}
ControlPort 127.0.0.1:${controlport}

# Authentication
CookieAuthentication 1

# Data directory
DataDirectory /var/lib/tor
EOF

    # Relay-type specific configuration
    local rtype=$(get_container_relay_type $idx)
    case "$rtype" in
        bridge)
            cat >> "$torrc_file" << EOF

# Bridge Configuration (obfs4)
BridgeRelay 1
ServerTransportPlugin obfs4 exec /usr/bin/lyrebird
ServerTransportListenAddr obfs4 0.0.0.0:${ptport}
ExtORPort auto
PublishServerDescriptor bridge
EOF
            ;;
        middle)
            cat >> "$torrc_file" << EOF

# Middle Relay Configuration
ExitRelay 0
ExitPolicy reject *:*
ExitPolicy reject6 *:*
PublishServerDescriptor v3
EOF
            ;;
        exit)
            cat >> "$torrc_file" << EOF

# Exit Relay Configuration
ExitRelay 1
$(generate_exit_policy "$(get_container_exit_policy $idx)")
PublishServerDescriptor v3
EOF
            ;;
    esac

    # Bandwidth limits
    if [ -n "$bw_bytes" ]; then
        cat >> "$torrc_file" << EOF

# Bandwidth Limits
BandwidthRate ${bw_bytes}
BandwidthBurst ${bw_burst}
RelayBandwidthRate ${bw_bytes}
RelayBandwidthBurst ${bw_burst}
EOF
    fi

    # Data cap / accounting
    if [ "${DATA_CAP_GB}" -gt 0 ] 2>/dev/null; then
        cat >> "$torrc_file" << EOF

# Traffic Accounting
AccountingMax ${DATA_CAP_GB} GB
AccountingRule sum
AccountingStart month 1 00:00
EOF
    fi

    # Tor asks operators to declare public relays they run together. Bridges are never listed.
    local family
    family=$(get_relay_family)
    if [ -n "$family" ]; then
        printf '\n# Relays run by the same operator\nMyFamily %s\n' "$family" >> "$torrc_file"
    fi

    # Logging
    cat >> "$torrc_file" << EOF

# Logging
Log notice stdout
EOF

    chmod 644 "$torrc_file"
}

# "$FP1,$FP2" for the middle/exit relays here, or nothing if fewer than two are known
get_relay_family() {
    local i fp n=0 list=""
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        [ "$(get_container_relay_type "$i")" = "bridge" ] && continue
        fp=$(get_tor_fingerprint "$i")
        [ -n "$fp" ] || continue
        list+="${list:+,}\$${fp}"
        n=$((n + 1))
    done
    [ "$n" -ge 2 ] && echo "$list"
}

# New relays have no fingerprint until they have started once, so declare the
# family afterwards and let the running relays reload it.
apply_relay_family() {
    local i cname family line public=0
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        [ "$(get_container_relay_type "$i")" = "bridge" ] || public=$((public + 1))
    done
    family=$(get_relay_family)
    # Two relays or more but no list: a fingerprint is not there yet. Keep what is set.
    [ -n "$family" ] || [ "$public" -lt 2 ] || return 0
    line="${family:+MyFamily $family}"
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        [ "$(get_container_relay_type "$i")" = "bridge" ] && continue
        cname=$(get_container_name "$i")
        container_running "$cname" || continue
        [ "$(grep '^MyFamily ' "$CONTAINERS_DIR/relay-${i}/torrc" 2>/dev/null)" = "$line" ] && continue
        generate_torrc "$i"
        docker kill -s HUP "$cname" >/dev/null 2>&1 || true
    done
}

generate_exit_policy() {
    case "${1:-${EXIT_POLICY:-reduced}}" in
        reduced)
            cat << 'EOF'
# Reduced Exit Policy (web traffic only)
ExitPolicy accept *:80
ExitPolicy accept *:443
ExitPolicy reject *:*
ExitPolicy reject6 *:*
EOF
            ;;
        default)
            cat << 'EOF'
# Default Exit Policy (common ports)
ExitPolicy accept *:20-23
ExitPolicy accept *:43
ExitPolicy accept *:53
ExitPolicy accept *:79-81
ExitPolicy accept *:88
ExitPolicy accept *:110
ExitPolicy accept *:143
ExitPolicy accept *:194
ExitPolicy accept *:220
ExitPolicy accept *:389
ExitPolicy accept *:443
ExitPolicy accept *:465
ExitPolicy accept *:531
ExitPolicy accept *:543-544
ExitPolicy accept *:554
ExitPolicy accept *:563
ExitPolicy accept *:587
ExitPolicy accept *:636
ExitPolicy accept *:706
ExitPolicy accept *:749
ExitPolicy accept *:873
ExitPolicy accept *:902-904
ExitPolicy accept *:981
ExitPolicy accept *:989-995
ExitPolicy accept *:1194
ExitPolicy accept *:1220
ExitPolicy accept *:1293
ExitPolicy accept *:1500
ExitPolicy accept *:1533
ExitPolicy accept *:1677
ExitPolicy accept *:1723
ExitPolicy accept *:1755
ExitPolicy accept *:1863
ExitPolicy accept *:2082-2083
ExitPolicy accept *:2086-2087
ExitPolicy accept *:2095-2096
ExitPolicy accept *:2102-2104
ExitPolicy accept *:3128
ExitPolicy accept *:3389
ExitPolicy accept *:3690
ExitPolicy accept *:4321
ExitPolicy accept *:4643
ExitPolicy accept *:5050
ExitPolicy accept *:5190
ExitPolicy accept *:5222-5223
ExitPolicy accept *:5228
ExitPolicy accept *:5900
ExitPolicy accept *:6660-6669
ExitPolicy accept *:6679
ExitPolicy accept *:6697
ExitPolicy accept *:8000
ExitPolicy accept *:8008
ExitPolicy accept *:8074
ExitPolicy accept *:8080
ExitPolicy accept *:8082
ExitPolicy accept *:8087-8088
ExitPolicy accept *:8232-8233
ExitPolicy accept *:8332-8333
ExitPolicy accept *:8443
ExitPolicy accept *:8888
ExitPolicy accept *:9418
ExitPolicy accept *:11371
ExitPolicy accept *:19294
ExitPolicy accept *:19638
ExitPolicy accept *:50002
ExitPolicy accept *:64738
ExitPolicy reject *:*
ExitPolicy reject6 *:*
EOF
            ;;
        full)
            cat << 'EOF'
# Full Exit Policy (all ports - HIGHEST RISK)
ExitPolicy accept *:*
ExitPolicy accept6 *:*
EOF
            ;;
    esac
}

#═══════════════════════════════════════════════════════════════════════
# ControlPort Communication
#═══════════════════════════════════════════════════════════════════════

# Get the netcat command available on this system
get_nc_cmd() {
    if command -v ncat &>/dev/null; then
        echo "ncat"
    elif command -v nc &>/dev/null; then
        echo "nc"
    else
        echo ""
    fi
}

# Forget what is cached about a relay (after a restart or a key change)
clear_relay_cache() {
    rm -f "${TMPDIR:-/tmp}/.tor_cookie_cache_$1" "${TMPDIR:-/tmp}/.tor_fp_cache_$1" 2>/dev/null || true
}

# Print a cache file if it is fresh. It must be our own regular file: /tmp is
# shared, and another user could plant one.
read_cache() {
    local cache_file="$1" max_age="$2" mtime age
    [ -f "$cache_file" ] && [ ! -L "$cache_file" ] && [ -O "$cache_file" ] || return 1
    mtime=$(stat -c %Y "$cache_file" 2>/dev/null || stat -f %m "$cache_file" 2>/dev/null || echo 0)
    age=$(( $(date +%s) - mtime ))
    [ "$age" -lt "$max_age" ] && [ "$age" -ge 0 ] && [ -s "$cache_file" ] && cat "$cache_file"
}

write_cache() {
    local cache_file="$1" value="$2" tmp_cache
    # Write to a temp file, then move it into place in one step
    tmp_cache=$(mktemp "${cache_file}.XXXXXX" 2>/dev/null) || return 0
    echo "$value" > "$tmp_cache" && mv -f "$tmp_cache" "$cache_file" 2>/dev/null || rm -f "$tmp_cache"
}

# ControlPort cookie as hex (cached for 60s)
get_control_cookie() {
    local idx=$1
    local cache_file="${TMPDIR:-/tmp}/.tor_cookie_cache_${idx}"
    read_cache "$cache_file" 60 && return

    local cookie
    cookie=$(timeout 10 docker exec "$(get_container_name "$idx")" \
        od -A n -t x1 /var/lib/tor/control_auth_cookie 2>/dev/null | tr -d ' \r\n')
    [[ "$cookie" =~ ^[0-9a-f]{64}$ ]] || return 1
    write_cache "$cache_file" "$cookie"
    echo "$cookie"
}

# Query ControlPort with authentication
controlport_query() {
    local port=$1
    shift
    if [ "$port" = "webtunnel" ]; then
        # This bridge has its own network, so ask from inside its container
        timeout 10 docker exec "torware-webtunnel" bash -c '
            exec 3<>/dev/tcp/127.0.0.1/9051 || exit 1
            {
                printf "AUTHENTICATE %s\r\n" "$(od -An -tx1 /var/lib/tor/control_auth_cookie | tr -d " \n")"
                printf "%s\r\n" "$@" QUIT
            } >&3
            timeout 5 cat <&3 | tr -d "\r"' _ "$@" 2>/dev/null
        return
    fi
    local nc_cmd=$(get_nc_cmd)

    if [ -z "$nc_cmd" ]; then
        return 1
    fi

    local idx=$((port - CONTROLPORT_BASE + 1))
    local cookie out cmd try
    for try in 1 2; do
        cookie=$(get_control_cookie $idx)
        [ -z "$cookie" ] && return 1

        # Authenticate, run commands, quit
        out=$({
            printf 'AUTHENTICATE %s\r\n' "$cookie"
            for cmd in "$@"; do
                printf "%s\r\n" "$cmd"
            done
            printf "QUIT\r\n"
        } | timeout 5 "$nc_cmd" 127.0.0.1 "$port" 2>/dev/null | tr -d '\r')

        # Tor makes a new cookie at every start; drop a stale one and try again
        [[ "$out" == 515* ]] || break
        rm -f "${TMPDIR:-/tmp}/.tor_cookie_cache_${idx}" 2>/dev/null
    done
    [ -n "$out" ] && [[ "$out" != 515* ]] && printf '%s\n' "$out"
}

# These read a controlport_query reply on stdin
parse_traffic_read() { sed -n 's/.*traffic\/read=\([0-9]*\).*/\1/p' | head -1; }
parse_traffic_written() { sed -n 's/.*traffic\/written=\([0-9]*\).*/\1/p' | head -1; }
# With a single entry Tor answers on one line: "250-circuit-status=1 BUILT ..."
count_circuits() { grep -cE '^(250-circuit-status=)?[0-9]+ (BUILT|EXTENDED|LAUNCHED)' || true; }
# Bridge clients have no fingerprint, only an address, so count by state
count_connections() { grep -cE '^(250-orconn-status=)?[^ ]+ CONNECTED$' || true; }

# Get traffic bytes (read, written) from a container
get_tor_traffic() {
    local port=$(get_container_controlport $1)
    local result read_bytes write_bytes
    result=$(controlport_query "$port" "GETINFO traffic/read" "GETINFO traffic/written" 2>/dev/null)
    read_bytes=$(echo "$result" | parse_traffic_read)
    write_bytes=$(echo "$result" | parse_traffic_written)
    echo "${read_bytes:-0} ${write_bytes:-0}"
}

# Get circuit count from a container
get_tor_circuits() {
    controlport_query "$(get_container_controlport $1)" "GETINFO circuit-status" 2>/dev/null | count_circuits
}

# Get OR connection count
get_tor_connections() {
    controlport_query "$(get_container_controlport $1)" "GETINFO orconn-status" 2>/dev/null | count_connections
}

# Get relay fingerprint (cached for 300s to avoid spawning Docker container every call)
get_tor_fingerprint() {
    local idx=$1
    local cache_file="${TMPDIR:-/tmp}/.tor_fp_cache_${idx}"
    read_cache "$cache_file" 300 && return

    local cname=$(get_container_name $idx) fp
    if container_running "$cname"; then
        fp=$(timeout 10 docker exec "$cname" cat /var/lib/tor/fingerprint 2>/dev/null | awk '{print $2}')
    elif docker volume inspect "$(get_volume_name $idx)" &>/dev/null; then
        # The check matters: "docker run -v" would create a missing volume
        fp=$(docker run --rm -v "$(get_volume_name $idx):/data:ro" alpine cat /data/fingerprint 2>/dev/null | awk '{print $2}')
    fi
    [[ "$fp" =~ ^[0-9A-F]{40}$ ]] || return 1
    write_cache "$cache_file" "$fp"
    echo "$fp"
}

# Get bridge line (for obfs4 bridges). Prints nothing and returns 1 if any part is
# unknown: a line with a missing address or fingerprint cannot work.
get_bridge_line() {
    local idx=$1
    [ "$idx" != "webtunnel" ] || { get_webtunnel_line; return; }
    local cname=$(get_container_name $idx)
    local raw
    raw=$(docker exec "$cname" cat /var/lib/tor/pt_state/obfs4_bridgeline.txt 2>/dev/null | grep -vE '^#|^$' | head -1)
    [ -n "$raw" ] || return 1

    load_public_ip || return 1
    local ptport=$(get_container_ptport "$idx")
    local fp=$(get_tor_fingerprint "$idx")
    [ -n "$fp" ] || return 1
    raw="${raw#Bridge }"
    raw="${raw/<IP ADDRESS>/$_PUBLIC_IP}"
    raw="${raw/<PORT>/$ptport}"
    raw="${raw/<FINGERPRINT>/$fp}"
    [[ "$raw" != *"<"* ]] && echo "$raw"
}

# Get bridge client country stats (bridges only — uses Tor's built-in CLIENTS_SEEN)
# Returns lines like: ir=50 cn=120 us=30
get_tor_clients_seen() {
    # Extract the CountrySummary field: cc=num,cc=num,...
    controlport_query "$(get_container_controlport $1)" "GETINFO status/clients-seen" 2>/dev/null \
        | sed -n 's/.*CountrySummary=\([^ ]*\).*/\1/p' | head -1
}

# Country of every peer connected to a relay, one "country name" per line.
# Known relays appear in orconn-status only as $FINGERPRINT~nick, so their address
# comes from the consensus (ns/id). Peers without a fingerprint are mostly Tor
# users: only their country is printed, their address is never stored.
get_relay_peer_countries() {
    local port=$(get_container_controlport $1)
    local peers fps ips ip cc
    peers=$(controlport_query "$port" "GETINFO orconn-status" 2>/dev/null \
        | sed 's/^250-orconn-status=//' | grep ' CONNECTED$')
    [ -n "$peers" ] || return 0

    local -a queries=()
    while read -r fps; do
        [ -n "$fps" ] && queries+=("GETINFO ns/id/$fps")
    done < <(echo "$peers" | grep -oE '^\$[0-9A-F]{40}' | tr -d '$' | head -3000)
    ips=$(echo "$peers" | grep -oE '^([0-9]{1,3}\.){3}[0-9]{1,3}')
    if [ ${#queries[@]} -gt 0 ]; then
        ips+=$'\n'$(controlport_query "$port" "${queries[@]}" 2>/dev/null \
            | awk '/^r /{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/){print $i; break}}')
    fi

    queries=()
    while read -r ip; do
        is_ipv4 "$ip" && queries+=("GETINFO ip-to-country/$ip")
    done <<< "$ips"
    [ ${#queries[@]} -gt 0 ] || return 0
    controlport_query "$port" "${queries[@]}" 2>/dev/null \
        | sed -n 's/^250-ip-to-country\/[^=]*=\(.*\)$/\1/p' \
        | while read -r cc; do country_code_to_name "$cc"; done
}

#═══════════════════════════════════════════════════════════════════════
# Interactive Setup Wizard
#═══════════════════════════════════════════════════════════════════════

prompt_relay_settings() {
  local _v
  while true; do
    # Start clean: after "n" at the end, or on a reinstall, nothing from the
    # previous round may leak into this one
    for _v in 1 2 3 4 5; do
        unset "RELAY_TYPE_$_v" "BANDWIDTH_$_v" "EXIT_POLICY_$_v" "CPUS_$_v" "MEMORY_$_v" "ORPORT_$_v" "PT_PORT_$_v"
    done
    EXIT_POLICY="reduced"
    SNOWFLAKE_ENABLED="false"
    UNBOUNDED_ENABLED="false"
    WEBTUNNEL_ENABLED="false"
    MTPROXY_ENABLED="false"
    local input_mode="" confirm="" same_type=""

    local ram_mb=$(get_ram_mb)
    local cpu_cores=$(get_cpu_cores)

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}                   TORWARE CONFIGURATION                     ${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${BOLD}Server Info:${NC}"
    echo -e "    CPU Cores: ${GREEN}${cpu_cores}${NC}"
    if [ "$ram_mb" -ge 1000 ]; then
        local ram_gb=$(awk -v m="$ram_mb" 'BEGIN {printf "%.1f", m/1024}')
        echo -e "    RAM: ${GREEN}${ram_gb} GB${NC}"
    else
        echo -e "    RAM: ${GREEN}${ram_mb} MB${NC}"
    fi
    echo ""

    # ── Suggested Setup Modes ──
    echo -e "  ${BOLD}Choose a Setup Mode:${NC}"
    echo ""
    echo -e "  ${DIM}Options 1-4: You can add the others (5-8) later from the menu.${NC}"
    echo ""
    echo -e "  ${GREEN}${BOLD}  1. Single Bridge${NC} (${BOLD}RECOMMENDED${NC})"
    echo -e "       1 obfs4 bridge container — ideal for most users"
    echo -e "       Helps censored users connect to Tor"
    echo -e "       Your IP stays PRIVATE (not publicly listed)"
    echo -e "       Zero legal risk, zero abuse complaints"
    echo ""
    echo -e "  ${GREEN}  2. Multi-Bridge${NC}"
    echo -e "       2-5 bridge containers on the same IP"
    echo -e "       Each bridge gets its own identity and ORPort"
    echo -e "       All bridges stay private — safe to run together"
    echo -e "       Best for servers with spare CPU/RAM"
    echo ""
    echo -e "  ${YELLOW}  3. Middle Relay${NC}"
    echo -e "       1 middle relay container — routes Tor traffic"
    echo -e "       Your IP WILL be publicly listed in the Tor consensus"
    echo -e "       No exit traffic, so lower risk than an exit relay"
    echo -e "       Helps increase Tor network capacity"
    echo ""
    echo -e "  ${DIM}  4. Custom${NC}"
    echo -e "       Choose relay type and container count manually"
    echo -e "       Includes exit relay option (advanced, legal risks)"
    echo ""
    echo -e "  ${CYAN}  5. Snowflake Only${NC}"
    echo -e "       No Tor relay — just run Snowflake WebRTC proxy"
    echo -e "       Helps censored users connect to Tor"
    echo -e "       Lightweight, no IP exposure, zero config"
    echo ""
    echo -e "  ${CYAN}  6. Unbounded Only (Lantern)${NC}"
    echo -e "       No Tor relay — just run Lantern Unbounded WebRTC proxy"
    echo -e "       Helps censored users connect via Lantern network"
    echo -e "       Lightweight, no IP exposure, zero config"
    echo ""
    echo -e "  ${CYAN}  7. Telegram Proxy Only (MTProxy)${NC}"
    echo -e "       No Tor relay — just run MTProxy for Telegram"
    echo -e "       Helps censored users access Telegram"
    echo -e "       FakeTLS disguises traffic as HTTPS, share link/QR"
    echo ""
    echo -e "  ${CYAN}  8. WebTunnel Bridge Only${NC}"
    echo -e "       Tor bridge that looks like a normal HTTPS website"
    echo -e "       Often works where obfs4 bridges are blocked"
    echo -e "       Needs a domain name that points to this server"
    echo ""
    echo -e "  ${DIM}  0. Exit${NC}"
    echo ""

    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  Choose setup mode [0-8] (default: 1)"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    read -p "  mode: " input_mode < /dev/tty || true

    case "${input_mode:-1}" in
        1|"")
            RELAY_TYPE="bridge"
            CONTAINER_COUNT=1
            echo -e "  Selected: ${GREEN}Single Bridge (obfs4)${NC}"
            ;;
        2)
            RELAY_TYPE="bridge"
            # Recommend container count based on resources
            local rec_multi=2
            if [ "$cpu_cores" -ge 4 ] && [ "$ram_mb" -ge 4096 ]; then
                rec_multi=3
            fi
            echo ""
            echo -e "  How many bridge containers? (2-5, default: ${rec_multi})"
            echo -e "  ${DIM}System: ${cpu_cores} CPU core(s), ${ram_mb}MB RAM${NC}"
            read -p "  bridges: " input_multi < /dev/tty || true
            if [ -z "$input_multi" ]; then
                CONTAINER_COUNT=$rec_multi
            elif [[ "$input_multi" =~ ^[2-5]$ ]]; then
                CONTAINER_COUNT=$input_multi
            else
                log_warn "Invalid input. Using default: ${rec_multi}"
                CONTAINER_COUNT=$rec_multi
            fi
            echo -e "  Selected: ${GREEN}${CONTAINER_COUNT}x Bridge (obfs4)${NC}"
            ;;
        3)
            RELAY_TYPE="middle"
            CONTAINER_COUNT=1
            echo -e "  Selected: ${YELLOW}Middle Relay${NC}"
            echo ""
            echo -e "  ${DIM}Note: Your IP will be publicly listed in the Tor consensus.${NC}"
            echo -e "  ${DIM}This is normal for middle relays and poses low risk.${NC}"
            ;;
        4)
            local _custom_needs_count=true
            # ── Custom: Relay Type ──
            echo ""
            echo -e "  ${BOLD}Relay Type:${NC}"
            echo -e "    ${GREEN}1. Bridge (obfs4)${NC} — IP stays private, helps censored users"
            echo -e "    ${YELLOW}2. Middle Relay${NC}   — IP is public, routes Tor traffic"
            echo -e "    ${RED}3. Exit Relay${NC}     — ADVANCED: IP is public, receives abuse complaints"
            echo ""
            read -p "  relay type [1-3] (default: 1): " input_type < /dev/tty || true

            case "${input_type:-1}" in
                1|"")
                    RELAY_TYPE="bridge"
                    echo -e "  Selected: ${GREEN}Bridge (obfs4)${NC}"
                    ;;
                2)
                    RELAY_TYPE="middle"
                    echo -e "  Selected: ${YELLOW}Middle Relay${NC}"
                    ;;
                3)
                    echo ""
                    echo -e "${RED}╔═══════════════════════════════════════════════════════════════════╗${NC}"
                    echo -e "${RED}║  EXIT RELAY — LEGAL WARNING                                       ║${NC}"
                    echo -e "${RED}╠═══════════════════════════════════════════════════════════════════╣${NC}"
                    echo -e "${RED}║                                                                   ║${NC}"
                    echo -e "${RED}║  Running an exit relay means:                                     ║${NC}"
                    echo -e "${RED}║                                                                   ║${NC}"
                    echo -e "${RED}║  • Your IP will be publicly listed as a Tor exit                  ║${NC}"
                    echo -e "${RED}║  • Abuse complaints may be sent to your ISP                       ║${NC}"
                    echo -e "${RED}║  • Some services may block your IP                                ║${NC}"
                    echo -e "${RED}║  • You may receive DMCA notices or legal requests                 ║${NC}"
                    echo -e "${RED}║                                                                   ║${NC}"
                    echo -e "${RED}║  Learn more:                                                      ║${NC}"
                    echo -e "${RED}║  https://community.torproject.org/relay/community-resources/      ║${NC}"
                    echo -e "${RED}║                                                                   ║${NC}"
                    echo -e "${RED}╚═══════════════════════════════════════════════════════════════════╝${NC}"
                    echo ""
                    read -p "  Type 'I UNDERSTAND' to continue, or press Enter for Bridge: " confirm_exit < /dev/tty || true
                    if [ "$confirm_exit" = "I UNDERSTAND" ]; then
                        RELAY_TYPE="exit"
                        echo -e "  Selected: ${RED}Exit Relay${NC}"
                        echo ""
                        echo -e "  ${BOLD}Exit Policy:${NC}"
                        echo -e "    ${GREEN}a. Reduced${NC} (ports 80, 443 only) - ${BOLD}RECOMMENDED${NC}"
                        echo -e "    ${YELLOW}b. Default${NC} (common ports)"
                        echo -e "    ${RED}c. Full${NC} (all ports) - HIGHEST RISK"
                        echo ""
                        read -p "  Exit policy [a/b/c] (default: a): " ep_choice < /dev/tty || true
                        case "${ep_choice:-a}" in
                            b) EXIT_POLICY="default" ;;
                            c) EXIT_POLICY="full" ;;
                            *) EXIT_POLICY="reduced" ;;
                        esac
                    else
                        RELAY_TYPE="bridge"
                        echo -e "  Defaulting to: ${GREEN}Bridge (obfs4)${NC}"
                    fi
                    ;;
                *)
                    RELAY_TYPE="bridge"
                    echo -e "  Invalid input. Defaulting to: ${GREEN}Bridge (obfs4)${NC}"
                    ;;
            esac
            # Custom mode: skip to container count below (handled after this case)
            ;;
        5)
            # Snowflake-only mode: no Tor relay
            RELAY_TYPE="none"
            CONTAINER_COUNT=0
            SNOWFLAKE_ENABLED="true"
            echo -e "  Selected: ${CYAN}Snowflake Only${NC} (no Tor relay)"
            echo ""
            echo -e "  ${DIM}You can run up to 2 Snowflake instances. Each registers${NC}"
            echo -e "  ${DIM}independently with the broker for more client assignments.${NC}"
            read -p "  Number of Snowflake instances (1-2) [1]: " _sf_count < /dev/tty || true
            if [ "$_sf_count" = "2" ]; then
                SNOWFLAKE_COUNT=2
            else
                SNOWFLAKE_COUNT=1
            fi
            local _def_cpu=$(get_snowflake_default_cpus)
            local _def_mem=$(get_snowflake_default_memory)
            for _si in $(seq 1 $SNOWFLAKE_COUNT); do
                echo ""
                if [ "$SNOWFLAKE_COUNT" -gt 1 ]; then
                    echo -e "  ${BOLD}Instance #${_si}:${NC}"
                fi
                read -p "  CPU cores [${_def_cpu}]: " _sf_cpu < /dev/tty || true
                read -p "  RAM limit [${_def_mem}]: " _sf_mem < /dev/tty || true
                [ -z "$_sf_cpu" ] && _sf_cpu="$_def_cpu"
                [ -z "$_sf_mem" ] && _sf_mem="$_def_mem"
                valid_cpus "$_sf_cpu" || _sf_cpu="$_def_cpu"
                valid_memory "$_sf_mem" || _sf_mem="$_def_mem"
                _sf_mem=$(echo "$_sf_mem" | tr '[:upper:]' '[:lower:]')
                eval "SNOWFLAKE_CPUS_${_si}=\"$_sf_cpu\""
                eval "SNOWFLAKE_MEMORY_${_si}=\"$_sf_mem\""
            done
            echo -e "  Snowflake: ${GREEN}${SNOWFLAKE_COUNT} instance(s)${NC}"
            ;;
        6)
            # Unbounded-only mode: no Tor relay
            RELAY_TYPE="none"
            CONTAINER_COUNT=0
            UNBOUNDED_ENABLED="true"
            echo -e "  Selected: ${CYAN}Unbounded Only${NC} (Lantern network, no Tor relay)"
            echo ""
            local _def_ub_cpu=$(get_unbounded_default_cpus)
            local _def_ub_mem=$(get_unbounded_default_memory)
            read -p "  CPU cores [${_def_ub_cpu}]: " _ub_cpu < /dev/tty || true
            read -p "  RAM limit [${_def_ub_mem}]: " _ub_mem < /dev/tty || true
            [ -z "$_ub_cpu" ] && _ub_cpu="$_def_ub_cpu"
            [ -z "$_ub_mem" ] && _ub_mem="$_def_ub_mem"
            valid_cpus "$_ub_cpu" || _ub_cpu="$_def_ub_cpu"
            valid_memory "$_ub_mem" || _ub_mem="$_def_ub_mem"
            _ub_mem=$(echo "$_ub_mem" | tr '[:upper:]' '[:lower:]')
            UNBOUNDED_CPUS="$_ub_cpu"
            UNBOUNDED_MEMORY="$_ub_mem"
            echo -e "  Unbounded: ${GREEN}Enabled${NC} (CPU: ${_ub_cpu}, RAM: ${_ub_mem})"
            ;;
        7)
            # MTProxy-only mode: no Tor relay
            RELAY_TYPE="none"
            CONTAINER_COUNT=0
            MTPROXY_ENABLED="true"
            echo -e "  Selected: ${CYAN}Telegram Proxy Only${NC} (MTProxy, no Tor relay)"
            echo ""
            echo -e "  ${DIM}FakeTLS domain (any popular HTTPS site — you don't need to own it):${NC}"
            echo -e "  ${DIM}  Traffic will appear as normal HTTPS to this domain.${NC}"
            echo -e "  ${DIM}  1. cloudflare.com (recommended)${NC}"
            echo -e "  ${DIM}  2. google.com${NC}"
            echo -e "  ${DIM}  3. Custom (any HTTPS site, e.g. microsoft.com, amazon.com)${NC}"
            read -p "  Domain choice [1]: " _mtp_dom_choice < /dev/tty || true
            case "${_mtp_dom_choice:-1}" in
                2) MTPROXY_DOMAIN="google.com" ;;
                3)
                    read -p "  Enter domain (e.g. microsoft.com): " _mtp_custom_dom < /dev/tty || true
                    set_mtproxy_domain "$_mtp_custom_dom" || MTPROXY_DOMAIN="cloudflare.com"
                    ;;
                *) MTPROXY_DOMAIN="cloudflare.com" ;;
            esac
            echo ""
            read -p "  Port [8443]: " _mtp_port < /dev/tty || true
            set_mtproxy_port "${_mtp_port:-8443}" || MTPROXY_PORT=8443
            echo ""
            local _def_mtp_cpu="0.5"
            local _def_mtp_mem="128m"
            read -p "  CPU cores [${_def_mtp_cpu}]: " _mtp_cpu < /dev/tty || true
            read -p "  RAM limit [${_def_mtp_mem}]: " _mtp_mem < /dev/tty || true
            [ -z "$_mtp_cpu" ] && _mtp_cpu="$_def_mtp_cpu"
            [ -z "$_mtp_mem" ] && _mtp_mem="$_def_mtp_mem"
            valid_cpus "$_mtp_cpu" || _mtp_cpu="$_def_mtp_cpu"
            valid_memory "$_mtp_mem" || _mtp_mem="$_def_mtp_mem"
            _mtp_mem=$(echo "$_mtp_mem" | tr '[:upper:]' '[:lower:]')
            MTPROXY_CPUS="$_mtp_cpu"
            MTPROXY_MEMORY="$_mtp_mem"
            echo -e "  MTProxy: ${GREEN}Enabled${NC} (Port: ${MTPROXY_PORT}, Domain: ${MTPROXY_DOMAIN})"
            echo ""
            echo -e "  ${DIM}Tip: You can configure connection limits and geo-blocking in the main menu.${NC}"
            ;;
        8)
            # WebTunnel-only mode: no relay with ports of its own
            RELAY_TYPE="none"
            CONTAINER_COUNT=0
            echo -e "  Selected: ${CYAN}WebTunnel Bridge Only${NC}"
            if ! setup_webtunnel; then
                echo ""
                read -n 1 -s -r -p "  Press any key to choose another mode..." < /dev/tty || exit 1
                continue
            fi
            echo ""
            echo -e "  Contact email (lets the Tor Project reach you if there is a problem)"
            read -p "  email [${CONTACT_INFO:-nobody@example.com}]: " input_email < /dev/tty || true
            CONTACT_INFO="${input_email:-${CONTACT_INFO:-nobody@example.com}}"
            ;;
        0)
            echo -e "  ${YELLOW}Exiting setup.${NC}"
            exit 0
            ;;
        *)
            RELAY_TYPE="bridge"
            CONTAINER_COUNT=1
            echo -e "  Invalid input. Defaulting to: ${GREEN}Single Bridge (obfs4)${NC}"
            ;;
    esac

    # Skip relay config for proxy-only modes (Snowflake-only or Unbounded-only)
    if [ "$RELAY_TYPE" = "none" ]; then
        # Jump to summary confirmation
        :
    else

    # ── Container Count (custom mode only — modes 1-3 already set CONTAINER_COUNT) ──
    if [ "${input_mode:-1}" = "4" ] && [ "${_custom_needs_count:-false}" = "true" ]; then
        CONTAINER_COUNT=""  # will be set below
        local rec_containers=1
        if [ "$cpu_cores" -ge 4 ] && [ "$ram_mb" -ge 4096 ]; then
            rec_containers=2
        fi

        echo ""
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        echo -e "  How many containers to run? (1-5)"
        echo -e "  Each gets a unique ORPort and identity"
        echo -e "  ${DIM}System: ${cpu_cores} CPU core(s), ${ram_mb}MB RAM${NC}"
        echo -e "  Press Enter for default: ${GREEN}${rec_containers}${NC}"
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        read -p "  containers: " input_containers < /dev/tty || true

        if [ -z "$input_containers" ]; then
            CONTAINER_COUNT=$rec_containers
        elif [[ "$input_containers" =~ ^[1-5]$ ]]; then
            CONTAINER_COUNT=$input_containers
        else
            log_warn "Invalid input. Using default: ${rec_containers}"
            CONTAINER_COUNT=$rec_containers
        fi
    fi

    # ── Per-Container Relay Type (custom mode, multiple containers) ──
    if [ "${input_mode:-1}" = "4" ] && [ "$CONTAINER_COUNT" -gt 1 ]; then
        echo ""
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        echo -e "  Use the same relay type (${GREEN}${RELAY_TYPE}${NC}) for all containers?"
        echo -e "  Selecting 'n' lets you assign different types per container"
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        read -p "  Same type for all? [Y/n] " same_type < /dev/tty || true

        if [[ "$same_type" =~ ^[Nn]$ ]]; then
            echo ""
            for ci in $(seq 1 $CONTAINER_COUNT); do
                echo -e "  ${BOLD}Container $ci:${NC} [1=Bridge, 2=Middle, 3=Exit] (default: 1)"
                read -p "    type: " ct_choice < /dev/tty || true
                case "${ct_choice:-1}" in
                    2)
                        printf -v "RELAY_TYPE_${ci}" '%s' "middle"
                        echo -e "    -> ${YELLOW}Middle Relay${NC}"
                        ;;
                    3)
                        local _exit_ok=""
                        [ "$RELAY_TYPE" = "exit" ] && _exit_ok="I UNDERSTAND"
                        if [ -z "$_exit_ok" ]; then
                            echo -e "    ${RED}Exit relay: your IP becomes the visible source of other people's traffic.${NC}"
                            echo -e "    ${RED}Expect abuse complaints. Your ISP or host must allow it.${NC}"
                            read -p "    Type 'I UNDERSTAND' to continue, or press Enter for Bridge: " _exit_ok < /dev/tty || true
                        fi
                        if [ "$_exit_ok" = "I UNDERSTAND" ]; then
                            printf -v "RELAY_TYPE_${ci}" '%s' "exit"
                            echo -e "    -> ${RED}Exit Relay${NC} (${EXIT_POLICY} exit policy)"
                        else
                            printf -v "RELAY_TYPE_${ci}" '%s' "bridge"
                            echo -e "    -> ${GREEN}Bridge${NC}"
                        fi
                        ;;
                    *)
                        printf -v "RELAY_TYPE_${ci}" '%s' "bridge"
                        echo -e "    -> ${GREEN}Bridge${NC}"
                        ;;
                esac
            done

            # Check for mixed bridge + relay on same host (unsafe per Tor Project guidance)
            local _has_bridge=false _has_relay=false
            for ci in $(seq 1 $CONTAINER_COUNT); do
                local _crt=$(get_container_relay_type $ci)
                [ "$_crt" = "bridge" ] && _has_bridge=true || _has_relay=true
            done
            if [ "$_has_bridge" = "true" ] && [ "$_has_relay" = "true" ]; then
                echo ""
                echo -e "  ${RED}╔══════════════════════════════════════════════════════════╗${NC}"
                echo -e "  ${RED}║  WARNING: Bridge + Relay on same IP is NOT recommended   ║${NC}"
                echo -e "  ${RED}╠══════════════════════════════════════════════════════════╣${NC}"
                echo -e "  ${RED}║${NC}  Bridges are UNLISTED — their IPs are kept private.      ${RED}║${NC}"
                echo -e "  ${RED}║${NC}  Middle relays are PUBLICLY LISTED in the Tor consensus. ${RED}║${NC}"
                echo -e "  ${RED}║${NC}                                                          ${RED}║${NC}"
                echo -e "  ${RED}║${NC}  Running both on the same IP exposes your bridge's IP    ${RED}║${NC}"
                echo -e "  ${RED}║${NC}  through the public relay listing, defeating the purpose ${RED}║${NC}"
                echo -e "  ${RED}║${NC}  of running a bridge.                                    ${RED}║${NC}"
                echo -e "  ${RED}║${NC}                                                          ${RED}║${NC}"
                echo -e "  ${RED}║${NC}  Safe combos: all bridges OR all middle relays.          ${RED}║${NC}"
                echo -e "  ${RED}╚══════════════════════════════════════════════════════════╝${NC}"
                echo ""
                read -p "  Continue anyway? [y/N] " _mix_confirm < /dev/tty || true
                if [[ ! "$_mix_confirm" =~ ^[Yy]$ ]]; then
                    echo -e "  Resetting all containers to ${GREEN}${RELAY_TYPE}${NC}"
                    for ci in $(seq 1 $CONTAINER_COUNT); do
                        printf -v "RELAY_TYPE_${ci}" '%s' "$RELAY_TYPE"
                    done
                fi
            fi
        fi
    fi

    echo ""

    # ── Nickname ──
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  Enter a nickname for your relay (1-19 chars, alphanumeric)"
    echo -e "  Press Enter for default: ${GREEN}Torware${NC}"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    read -p "  nickname: " input_nick < /dev/tty || true

    if [ -z "$input_nick" ]; then
        NICKNAME="Torware"
    elif [[ "$input_nick" =~ ^[A-Za-z0-9]{1,19}$ ]]; then
        NICKNAME="$input_nick"
    else
        log_warn "Invalid nickname (must be 1-19 alphanumeric chars). Using default."
        NICKNAME="Torware"
    fi

    echo ""

    # ── Contact Info ──
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  Enter contact email (${BOLD}published${NC} with your relay: use one you can share)"
    echo -e "  Press Enter to skip"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    read -p "  email: " input_email < /dev/tty || true
    CONTACT_INFO="${input_email:-nobody@example.com}"

    echo ""

    # ── Bandwidth ──
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  Do you want to set ${BOLD}UNLIMITED${NC} bandwidth?"
    echo -e "  ${YELLOW}Note: For relays, Tor recommends at least 2 Mbps.${NC}"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    read -p "  Set unlimited bandwidth? [y/N] " unlimited_bw < /dev/tty || true

    if [[ "$unlimited_bw" =~ ^[Yy]$ ]]; then
        BANDWIDTH="-1"
        echo -e "  Selected: ${GREEN}Unlimited${NC}"
    else
        echo ""
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        echo -e "  Enter bandwidth in Mbps (1-100)"
        echo -e "  Press Enter for default: ${GREEN}5${NC} Mbps"
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        read -p "  bandwidth: " input_bandwidth < /dev/tty || true

        if [ -z "$input_bandwidth" ]; then
            BANDWIDTH=5
        elif [[ "$input_bandwidth" =~ ^[0-9]+$ ]] && [ "$input_bandwidth" -ge 1 ] && [ "$input_bandwidth" -le 100 ]; then
            BANDWIDTH=$input_bandwidth
        elif [[ "$input_bandwidth" =~ ^[0-9]*\.[0-9]+$ ]]; then
            local float_ok=$(awk -v val="$input_bandwidth" 'BEGIN { print (val >= 1 && val <= 100) ? "yes" : "no" }')
            if [ "$float_ok" = "yes" ]; then
                BANDWIDTH=$input_bandwidth
            else
                log_warn "Invalid input. Using default: 5 Mbps"
                BANDWIDTH=5
            fi
        else
            log_warn "Invalid input. Using default: 5 Mbps"
            BANDWIDTH=5
        fi
    fi

    echo ""

    # ── Data Cap ──
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  Set a monthly data cap per relay? (in GB, 0 = unlimited)"
    echo -e "  Counts download + upload together."
    echo -e "  Tor will automatically hibernate when cap is reached."
    echo -e "  Press Enter for default: ${GREEN}0${NC} (unlimited)"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    DATA_CAP_GB=0
    while true; do
        local input_cap=""
        read -p "  data cap (GB): " input_cap < /dev/tty || break
        input_cap="${input_cap//[[:space:]]/}"
        input_cap="${input_cap%[gG][bB]}"
        [ -z "$input_cap" ] && break
        if [[ "$input_cap" =~ ^[0-9]{1,7}$ ]]; then
            DATA_CAP_GB=$((10#$input_cap))
            break
        fi
        # Never guess "unlimited" here: on a metered server that costs money
        log_warn "Enter a whole number of GB, such as 500 (0 = unlimited)."
    done

    echo ""

    # ── Snowflake Proxy ──
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  ${BOLD}Snowflake Proxy${NC} (${GREEN}RECOMMENDED${NC})"
    echo -e "  Runs a lightweight WebRTC proxy alongside your relay."
    echo -e "  Helps censored users connect to Tor (looks like a video call)."
    echo -e "  Uses ~10-30MB RAM, negligible CPU. No extra config needed."
    echo -e "  ${DIM}Learn more: https://snowflake.torproject.org/${NC}"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    read -p "  Enable Snowflake proxy? [Y/n] " input_sf < /dev/tty || true
    if [[ "$input_sf" =~ ^[Nn]$ ]]; then
        SNOWFLAKE_ENABLED="false"
        echo -e "  Snowflake: ${DIM}Disabled${NC}"
    else
        SNOWFLAKE_ENABLED="true"
        echo -e "  Snowflake: ${GREEN}Enabled${NC}"
        echo ""
        echo -e "  ${DIM}You can run up to 2 Snowflake instances. Each registers${NC}"
        echo -e "  ${DIM}independently with the broker for more client assignments.${NC}"
        read -p "  Number of Snowflake instances (1-2) [1]: " _sf_count < /dev/tty || true
        if [ "$_sf_count" = "2" ]; then
            SNOWFLAKE_COUNT=2
        else
            SNOWFLAKE_COUNT=1
        fi
        local _def_cpu=$(get_snowflake_default_cpus)
        local _def_mem=$(get_snowflake_default_memory)
        for _si in $(seq 1 $SNOWFLAKE_COUNT); do
            echo ""
            if [ "$SNOWFLAKE_COUNT" -gt 1 ]; then
                echo -e "  ${BOLD}Instance #${_si}:${NC}"
            fi
            read -p "  CPU cores [${_def_cpu}]: " _sf_cpu < /dev/tty || true
            read -p "  RAM limit [${_def_mem}]: " _sf_mem < /dev/tty || true
            [ -z "$_sf_cpu" ] && _sf_cpu="$_def_cpu"
            [ -z "$_sf_mem" ] && _sf_mem="$_def_mem"
            valid_cpus "$_sf_cpu" || _sf_cpu="$_def_cpu"
            valid_memory "$_sf_mem" || _sf_mem="$_def_mem"
            _sf_mem=$(echo "$_sf_mem" | tr '[:upper:]' '[:lower:]')
            eval "SNOWFLAKE_CPUS_${_si}=\"$_sf_cpu\""
            eval "SNOWFLAKE_MEMORY_${_si}=\"$_sf_mem\""
        done
        echo -e "  Snowflake: ${GREEN}${SNOWFLAKE_COUNT} instance(s)${NC}"
    fi

    # ── Unbounded (Lantern) Proxy ──
    echo ""
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  ${BOLD}Unbounded Proxy (Lantern)${NC}"
    echo -e "  Runs a lightweight WebRTC proxy alongside your relay."
    echo -e "  Helps censored users connect via the Lantern network."
    echo -e "  Very lightweight (~10MB RAM). No port forwarding needed."
    echo -e "  ${DIM}Learn more: https://unbounded.lantern.io/${NC}"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    read -p "  Enable Unbounded proxy? [y/N] " input_ub < /dev/tty || true
    if [[ "$input_ub" =~ ^[Yy]$ ]]; then
        UNBOUNDED_ENABLED="true"
        local _def_ub_cpu=$(get_unbounded_default_cpus)
        local _def_ub_mem=$(get_unbounded_default_memory)
        read -p "  CPU cores [${_def_ub_cpu}]: " _ub_cpu < /dev/tty || true
        read -p "  RAM limit [${_def_ub_mem}]: " _ub_mem < /dev/tty || true
        [ -z "$_ub_cpu" ] && _ub_cpu="$_def_ub_cpu"
        [ -z "$_ub_mem" ] && _ub_mem="$_def_ub_mem"
        valid_cpus "$_ub_cpu" || _ub_cpu="$_def_ub_cpu"
        valid_memory "$_ub_mem" || _ub_mem="$_def_ub_mem"
        _ub_mem=$(echo "$_ub_mem" | tr '[:upper:]' '[:lower:]')
        UNBOUNDED_CPUS="$_ub_cpu"
        UNBOUNDED_MEMORY="$_ub_mem"
        echo -e "  Unbounded: ${GREEN}Enabled${NC} (CPU: ${_ub_cpu}, RAM: ${_ub_mem})"
    else
        UNBOUNDED_ENABLED="false"
        echo -e "  Unbounded: ${DIM}Disabled${NC}"
    fi

    # ── WebTunnel bridge ──
    if webtunnel_supported; then
        echo ""
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        echo -e "  ${BOLD}WebTunnel Bridge${NC}"
        echo -e "  A second Tor bridge that looks like a normal HTTPS website."
        echo -e "  Often works where obfs4 bridges are blocked."
        echo -e "  ${YELLOW}Needs a domain name that points to this server.${NC}"
        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
        read -p "  Enable WebTunnel bridge? [y/N] " input_wt < /dev/tty || true
        if ! [[ "$input_wt" =~ ^[Yy]$ ]] || ! setup_webtunnel; then
            echo -e "  WebTunnel: ${DIM}Disabled${NC}"
        fi
        input_wt=""
    fi

    # ── MTProxy (Telegram) Prompt ──
    echo ""
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  ${BOLD}📱 MTProxy (Telegram Proxy)${NC}"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  Run a proxy that helps censored users access Telegram."
    echo -e "  Uses FakeTLS to disguise traffic as normal HTTPS."
    echo -e "  Very lightweight (~50MB RAM). Share link/QR with users."
    echo -e "  ${DIM}Learn more: https://core.telegram.org/proxy${NC}"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    read -p "  Enable MTProxy? [y/N] " input_mtp < /dev/tty || true
    if [[ "$input_mtp" =~ ^[Yy]$ ]]; then
        MTPROXY_ENABLED="true"
        echo ""
        echo -e "  ${DIM}FakeTLS domain (any popular HTTPS site — you don't need to own it):${NC}"
        echo -e "  ${DIM}  Traffic will appear as normal HTTPS to this domain.${NC}"
        echo -e "  ${DIM}  1. cloudflare.com (recommended)${NC}"
        echo -e "  ${DIM}  2. google.com${NC}"
        echo -e "  ${DIM}  3. Custom (any HTTPS site, e.g. microsoft.com, amazon.com)${NC}"
        read -p "  Domain choice [1]: " _mtp_dom_choice < /dev/tty || true
        case "${_mtp_dom_choice:-1}" in
            2) MTPROXY_DOMAIN="google.com" ;;
            3)
                read -p "  Enter domain (e.g. microsoft.com): " _mtp_custom_dom < /dev/tty || true
                set_mtproxy_domain "$_mtp_custom_dom" || MTPROXY_DOMAIN="cloudflare.com"
                ;;
            *) MTPROXY_DOMAIN="cloudflare.com" ;;
        esac
        echo ""
        echo -e "  ${DIM}MTProxy uses host networking. Choose an available port.${NC}"
        echo -e "  ${DIM}Common choices: 443, 8443, 8080, 9443${NC}"
        read -p "  Port [8443]: " _mtp_port < /dev/tty || true
        set_mtproxy_port "${_mtp_port:-8443}" || MTPROXY_PORT=8443
        echo ""
        local _def_mtp_cpu="0.5"
        local _def_mtp_mem="128m"
        read -p "  CPU cores [${_def_mtp_cpu}]: " _mtp_cpu < /dev/tty || true
        read -p "  RAM limit [${_def_mtp_mem}]: " _mtp_mem < /dev/tty || true
        [ -z "$_mtp_cpu" ] && _mtp_cpu="$_def_mtp_cpu"
        [ -z "$_mtp_mem" ] && _mtp_mem="$_def_mtp_mem"
        valid_cpus "$_mtp_cpu" || _mtp_cpu="$_def_mtp_cpu"
        valid_memory "$_mtp_mem" || _mtp_mem="$_def_mtp_mem"
        _mtp_mem=$(echo "$_mtp_mem" | tr '[:upper:]' '[:lower:]')
        MTPROXY_CPUS="$_mtp_cpu"
        MTPROXY_MEMORY="$_mtp_mem"
        echo -e "  MTProxy: ${GREEN}Enabled${NC} (Port: ${MTPROXY_PORT}, Domain: ${MTPROXY_DOMAIN})"
    else
        MTPROXY_ENABLED="false"
        echo -e "  MTProxy: ${DIM}Disabled${NC}"
    fi

    fi # end of relay-type != none block

    echo ""

    # ── Summary ──
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  ${BOLD}Your Settings:${NC}"
    # Show per-container types if mixed
    local has_mixed=false
    if [ "${CONTAINER_COUNT:-0}" -gt 1 ]; then
        for _ci in $(seq 1 $CONTAINER_COUNT); do
            local _rt=$(get_container_relay_type $_ci)
            [ "$_rt" != "$RELAY_TYPE" ] && has_mixed=true
        done
    fi
    if [ "$RELAY_TYPE" = "none" ]; then
        [ "$WEBTUNNEL_ENABLED" = "true" ] || echo -e "    Mode:        ${CYAN}Proxy Only${NC}"
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            echo -e "    Snowflake:   ${GREEN}${SNOWFLAKE_COUNT} instance(s)${NC}"
            for _si in $(seq 1 ${SNOWFLAKE_COUNT}); do
                echo -e "      Instance #${_si}: CPU $(get_snowflake_cpus $_si), RAM $(get_snowflake_memory $_si)"
            done
        fi
        if [ "$UNBOUNDED_ENABLED" = "true" ]; then
            echo -e "    Unbounded:   ${GREEN}Enabled${NC} (CPU: ${UNBOUNDED_CPUS:-0.5}, RAM: ${UNBOUNDED_MEMORY:-256m})"
        fi
        if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
            echo -e "    WebTunnel:   ${GREEN}Enabled${NC} (Domain: ${WEBTUNNEL_DOMAIN}, $(webtunnel_limits))"
        fi
        if [ "$MTPROXY_ENABLED" = "true" ]; then
            echo -e "    MTProxy:     ${GREEN}Enabled${NC} (Port: ${MTPROXY_PORT}, Domain: ${MTPROXY_DOMAIN})"
        fi
    else
        if [ "$has_mixed" = "true" ]; then
            echo -e "    Relay Types:"
            for _ci in $(seq 1 $CONTAINER_COUNT); do
                echo -e "      Container $_ci: ${GREEN}$(get_container_relay_type $_ci)${NC}"
            done
        else
            echo -e "    Relay Type:  ${GREEN}${RELAY_TYPE}${NC}"
        fi
        echo -e "    Nickname:    ${GREEN}${NICKNAME}${NC}"
        echo -e "    Contact:     ${GREEN}${CONTACT_INFO}${NC}"
        if [ "$BANDWIDTH" = "-1" ]; then
            echo -e "    Bandwidth:   ${GREEN}Unlimited${NC}"
        else
            echo -e "    Bandwidth:   ${GREEN}${BANDWIDTH}${NC} Mbps"
        fi
        echo -e "    Containers:  ${GREEN}${CONTAINER_COUNT}${NC}"
        if [ "$DATA_CAP_GB" -gt 0 ] 2>/dev/null; then
            echo -e "    Data Cap:    ${GREEN}${DATA_CAP_GB} GB/month${NC} per relay"
        else
            echo -e "    Data Cap:    ${GREEN}Unlimited${NC}"
        fi
        echo -e "    ORPorts:     ${GREEN}${ORPORT_BASE}-$((ORPORT_BASE + CONTAINER_COUNT - 1))${NC}"
        # Show obfs4 ports only for bridge containers
        local _has_bridge=false
        for _ci in $(seq 1 $CONTAINER_COUNT); do
            [ "$(get_container_relay_type $_ci)" = "bridge" ] && _has_bridge=true
        done
        if [ "$_has_bridge" = "true" ]; then
            local _bridge_ports=""
            for _ci in $(seq 1 $CONTAINER_COUNT); do
                if [ "$(get_container_relay_type $_ci)" = "bridge" ]; then
                    local _pp=$(get_container_ptport $_ci)
                    if [ -z "$_bridge_ports" ]; then _bridge_ports="$_pp"; else _bridge_ports="${_bridge_ports}, ${_pp}"; fi
                fi
            done
            echo -e "    obfs4 Ports: ${GREEN}${_bridge_ports}${NC}"
        fi
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            echo -e "    Snowflake:   ${GREEN}${SNOWFLAKE_COUNT} instance(s)${NC}"
        fi
        if [ "$UNBOUNDED_ENABLED" = "true" ]; then
            echo -e "    Unbounded:   ${GREEN}Enabled${NC} (CPU: ${UNBOUNDED_CPUS:-0.5}, RAM: ${UNBOUNDED_MEMORY:-256m})"
        fi
        if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
            echo -e "    WebTunnel:   ${GREEN}Enabled${NC} (Domain: ${WEBTUNNEL_DOMAIN}, $(webtunnel_limits))"
        fi
        if [ "$MTPROXY_ENABLED" = "true" ]; then
            echo -e "    MTProxy:     ${GREEN}Enabled${NC} (Port: ${MTPROXY_PORT}, Domain: ${MTPROXY_DOMAIN})"
        fi
    fi
    # Show auto-calculated resource limits (only for relay modes)
    if [ "${CONTAINER_COUNT:-0}" -gt 0 ]; then
        local _sys_cores=$(get_cpu_cores)
        local _sys_ram=$(get_ram_mb)
        local _per_cpu=$(awk -v c="$_sys_cores" -v n="$CONTAINER_COUNT" 'BEGIN {v=(c>1)?(c-1)/n:0.5; if(v<0.5)v=0.5; printf "%.1f",v}')
        local _per_ram=$(awk -v r="$_sys_ram" -v n="$CONTAINER_COUNT" 'BEGIN {v=(r-512)/n; if(v<256)v=256; if(v>2048)v=2048; printf "%.0f",v}')
        # Validate values (some awk implementations return "inf" on edge cases)
        valid_cpus "$_per_cpu" || _per_cpu="0.5"
        [[ "$_per_ram" =~ ^[0-9]+$ ]] || _per_ram="256"
        echo -e "    Resources:   ${GREEN}${_per_cpu} CPU / ${_per_ram}MB RAM${NC} per relay container"
    fi
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo ""

    if ! read -p "  Proceed with these settings? [Y/n] " confirm < /dev/tty; then
        echo ""
        # Ctrl+D cancels. Without any terminal, go on with the defaults (unattended install).
        if ( : < /dev/tty ) 2>/dev/null; then
            log_info "Cancelled. Nothing was installed."
            exit 1
        fi
    fi
    if [[ "$confirm" =~ ^[Nn]$ ]]; then
        continue
    fi
    break
  done
}

#═══════════════════════════════════════════════════════════════════════
# Settings Management
#═══════════════════════════════════════════════════════════════════════

# Read KEY=value lines into globals without executing them. Nothing is set if any
# line is malformed; the bad line numbers go to stderr. Accepts single quotes (what
# we write) and what people type by hand: double quotes, no quotes, CRLF, comments.
read_settings_file() {
    local LC_ALL=C
    local file="$1" line key val i n=0 bad=""
    local -a keys=() vals=()
    local re_sq="^([A-Z][A-Z0-9_]*)='([^']*)'[[:space:]]*(#.*)?\$"
    local re_dq='^([A-Z][A-Z0-9_]*)="([^"$`\]*)"[[:space:]]*(#.*)?$'
    local re_plain='^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._:/@,+-]*)([[:space:]]+#.*)?$'
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" =~ $re_sq ]] || [[ "$line" =~ $re_dq ]] || [[ "$line" =~ $re_plain ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2]}"
        else
            bad+=" $n"
            continue
        fi
        # Only our own settings: a file must not be able to change PATH, IFS...
        case "$key" in
            CONTACT_EMAIL) key="CONTACT_INFO" ;;
            DATA_CAP) key="DATA_CAP_GB" ;;
            RELAY_TYPE|RELAY_TYPE_[1-5]|BANDWIDTH|BANDWIDTH_[1-5]|EXIT_POLICY|EXIT_POLICY_[1-5]) ;;
            CPUS_[1-5]|MEMORY_[1-5]|ORPORT_[1-5]|ORPORT_BASE|PT_PORT_[1-5]|PT_PORT_BASE|CONTROLPORT_BASE) ;;
            NICKNAME|CONTACT_INFO|CONTAINER_COUNT|DATA_CAP_GB|DOCKER_CPUS|DOCKER_MEMORY|LOG_FORMAT|LOG_FILE) ;;
            SNOWFLAKE_*|UNBOUNDED_*|WEBTUNNEL_*|MTPROXY_*|TELEGRAM_*) ;;
            *) continue ;;
        esac
        keys+=("$key")
        vals+=("$val")
    done < "$file"
    if [ -n "$bad" ]; then
        echo "cannot read line(s):$bad" >&2
        return 1
    fi
    # Per-container values that are no longer in the file must not linger
    for i in 1 2 3 4 5; do
        for key in RELAY_TYPE BANDWIDTH EXIT_POLICY CPUS MEMORY ORPORT PT_PORT; do unset "${key}_${i}"; done
    done
    for i in "${!keys[@]}"; do
        printf -v "${keys[$i]}" '%s' "${vals[$i]}"
    done
    normalize_settings
}

# Replace values the rest of the program cannot work with
normalize_settings() {
    local i var
    case "$RELAY_TYPE" in bridge|middle|exit|none) ;; *) RELAY_TYPE="bridge" ;; esac
    [[ "$CONTAINER_COUNT" =~ ^[0-5]$ ]] || CONTAINER_COUNT=1
    [ "$RELAY_TYPE" = "none" ] && CONTAINER_COUNT=0
    [[ "$BANDWIDTH" == "-1" ]] || { [[ "$BANDWIDTH" =~ ^[0-9]*\.?[0-9]+$ ]] && [[ "$BANDWIDTH" =~ [1-9] ]]; } || BANDWIDTH=5
    [[ "$DATA_CAP_GB" =~ ^[0-9]{1,7}$ ]] && DATA_CAP_GB=$((10#$DATA_CAP_GB)) || DATA_CAP_GB=0
    validate_port "$ORPORT_BASE" || ORPORT_BASE=9001
    validate_port "$CONTROLPORT_BASE" || CONTROLPORT_BASE=9051
    validate_port "$PT_PORT_BASE" || PT_PORT_BASE=9100
    case "$EXIT_POLICY" in reduced|default|full) ;; *) EXIT_POLICY="reduced" ;; esac
    NICKNAME="${NICKNAME//[^A-Za-z0-9]/}"
    NICKNAME="${NICKNAME:0:19}"
    # Tor cannot read a contact with these characters
    CONTACT_INFO="${CONTACT_INFO//[\"\\]/}"
    for i in 1 2 3 4 5; do
        var="RELAY_TYPE_$i"; case "${!var}" in ""|bridge|middle|exit) ;; *) printf -v "$var" '%s' "bridge" ;; esac
        var="EXIT_POLICY_$i"; case "${!var}" in ""|reduced|default|full) ;; *) printf -v "$var" '%s' "reduced" ;; esac
        var="ORPORT_$i"; [ -z "${!var}" ] || validate_port "${!var}" || printf -v "$var" '%s' ""
        var="PT_PORT_$i"; [ -z "${!var}" ] || validate_port "${!var}" || printf -v "$var" '%s' ""
        var="CPUS_$i"; [ -z "${!var}" ] || valid_cpus "${!var}" || printf -v "$var" '%s' ""
        var="MEMORY_$i"; [ -z "${!var}" ] || valid_memory "${!var}" || printf -v "$var" '%s' ""
    done
    [[ "$SNOWFLAKE_COUNT" =~ ^[12]$ ]] || SNOWFLAKE_COUNT=1
    valid_cpus "$SNOWFLAKE_CPUS" || SNOWFLAKE_CPUS="1.5"
    valid_memory "$SNOWFLAKE_MEMORY" || SNOWFLAKE_MEMORY="512m"
    for i in 1 2; do
        var="SNOWFLAKE_CPUS_$i"; [ -z "${!var}" ] || valid_cpus "${!var}" || printf -v "$var" '%s' ""
        var="SNOWFLAKE_MEMORY_$i"; [ -z "${!var}" ] || valid_memory "${!var}" || printf -v "$var" '%s' ""
    done
    valid_cpus "$UNBOUNDED_CPUS" || UNBOUNDED_CPUS="0.5"
    valid_memory "$UNBOUNDED_MEMORY" || UNBOUNDED_MEMORY="256m"
    valid_domain "$WEBTUNNEL_DOMAIN" || WEBTUNNEL_DOMAIN=""
    [[ "$WEBTUNNEL_PATH" =~ ^[A-Za-z0-9_-]{8,64}$ ]] || WEBTUNNEL_PATH=""
    [ "$WEBTUNNEL_WEB" = "own" ] || WEBTUNNEL_WEB="caddy"
    [ "$WEBTUNNEL_PUBLISH" = "false" ] || WEBTUNNEL_PUBLISH="true"
    validate_port "$WEBTUNNEL_PORT" || WEBTUNNEL_PORT=15000
    valid_cpus "$WEBTUNNEL_CPUS" || WEBTUNNEL_CPUS="1"
    valid_memory "$WEBTUNNEL_MEMORY" || WEBTUNNEL_MEMORY="512m"
    validate_port "$MTPROXY_PORT" || MTPROXY_PORT=8443
    validate_port "$MTPROXY_METRICS_PORT" || MTPROXY_METRICS_PORT=3129
    valid_domain "$MTPROXY_DOMAIN" || MTPROXY_DOMAIN="cloudflare.com"
    valid_cpus "$MTPROXY_CPUS" || MTPROXY_CPUS="0.5"
    valid_memory "$MTPROXY_MEMORY" || MTPROXY_MEMORY="128m"
    [[ "$MTPROXY_CONCURRENCY" =~ ^[1-9][0-9]{0,6}$ ]] || MTPROXY_CONCURRENCY=8192
    [[ "$TELEGRAM_INTERVAL" =~ ^[0-9]{1,3}$ ]] && TELEGRAM_INTERVAL=$((10#$TELEGRAM_INTERVAL)) || TELEGRAM_INTERVAL=6
    [ "$TELEGRAM_INTERVAL" -ge 1 ] || TELEGRAM_INTERVAL=6
    # "08" and "09" are not octal numbers
    [[ "$TELEGRAM_START_HOUR" =~ ^[0-9]{1,2}$ ]] && TELEGRAM_START_HOUR=$((10#$TELEGRAM_START_HOUR)) || TELEGRAM_START_HOUR=0
    [ "$TELEGRAM_START_HOUR" -le 23 ] || TELEGRAM_START_HOUR=0
}

write_setting() {
    local val="${!1}"
    val="${val//[\'$'\n\r']/}"
    printf "%s='%s'\n" "$1" "$val"
}

save_settings() {
    local _tmp i key
    mkdir -p "$INSTALL_DIR"
    _tmp=$(mktemp "$INSTALL_DIR/settings.conf.XXXXXX") || { log_error "Failed to create temp file"; return 1; }
    _TMP_FILES+=("$_tmp")

    normalize_settings
    TELEGRAM_BOT_TOKEN=$(printf '%s' "$TELEGRAM_BOT_TOKEN" | tr -cd 'A-Za-z0-9:_-')
    TELEGRAM_CHAT_ID=$(printf '%s' "$TELEGRAM_CHAT_ID" | tr -cd 'A-Za-z0-9_-')

    {
        echo "# Torware Settings - v${VERSION}"
        echo "# Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo ""
        echo "# Relay Configuration"
        for key in RELAY_TYPE NICKNAME CONTACT_INFO BANDWIDTH CONTAINER_COUNT ORPORT_BASE CONTROLPORT_BASE \
                   PT_PORT_BASE EXIT_POLICY DATA_CAP_GB; do write_setting "$key"; done
        echo ""
        echo "# Snowflake Proxy"
        for key in SNOWFLAKE_ENABLED SNOWFLAKE_COUNT SNOWFLAKE_CPUS SNOWFLAKE_MEMORY SNOWFLAKE_CPUS_1 \
                   SNOWFLAKE_MEMORY_1 SNOWFLAKE_CPUS_2 SNOWFLAKE_MEMORY_2; do write_setting "$key"; done
        echo ""
        echo "# Unbounded (Lantern) Proxy"
        for key in UNBOUNDED_ENABLED UNBOUNDED_CPUS UNBOUNDED_MEMORY UNBOUNDED_FREDDIE UNBOUNDED_EGRESS \
                   UNBOUNDED_TAG; do write_setting "$key"; done
        echo ""
        echo "# WebTunnel Bridge"
        for key in WEBTUNNEL_ENABLED WEBTUNNEL_DOMAIN WEBTUNNEL_PATH WEBTUNNEL_WEB WEBTUNNEL_PORT WEBTUNNEL_PUBLISH \
                   WEBTUNNEL_CPUS WEBTUNNEL_MEMORY; do write_setting "$key"; done
        echo ""
        echo "# MTProxy (Telegram Proxy)"
        for key in MTPROXY_ENABLED MTPROXY_PORT MTPROXY_METRICS_PORT MTPROXY_DOMAIN MTPROXY_SECRET MTPROXY_CPUS \
                   MTPROXY_MEMORY MTPROXY_CONCURRENCY MTPROXY_BLOCKLIST_COUNTRIES; do write_setting "$key"; done
        echo ""
        echo "# Telegram Integration"
        for key in TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID TELEGRAM_INTERVAL TELEGRAM_ENABLED TELEGRAM_ALERTS_ENABLED \
                   TELEGRAM_DAILY_SUMMARY TELEGRAM_WEEKLY_SUMMARY TELEGRAM_SERVER_LABEL TELEGRAM_START_HOUR; do write_setting "$key"; done
        echo ""
        echo "# Docker Resource Limits (all relays; per-container overrides below)"
        write_setting DOCKER_CPUS
        write_setting DOCKER_MEMORY
        [ -z "$LOG_FORMAT" ] || write_setting LOG_FORMAT
        [ -z "$LOG_FILE" ] || write_setting LOG_FILE
        for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
            for key in RELAY_TYPE BANDWIDTH CPUS MEMORY ORPORT PT_PORT EXIT_POLICY; do
                key="${key}_${i}"
                [ -n "${!key}" ] && write_setting "$key"
            done
        done
        echo "# End of settings"
    } > "$_tmp" 2>/dev/null

    # Keep the old file unless the new one is complete and readable
    if [ "$(tail -n 1 "$_tmp" 2>/dev/null)" != "# End of settings" ] || ! ( read_settings_file "$_tmp" ); then
        log_error "Could not write settings (disk full?). The previous settings were kept."
        rm -f "$_tmp"
        return 1
    fi
    if ! chmod 600 "$_tmp" 2>/dev/null; then
        log_warn "Could not set permissions on settings file — check filesystem"
    fi
    if ! mv "$_tmp" "$INSTALL_DIR/settings.conf"; then
        log_error "Failed to save settings (mv failed). Check disk space and permissions."
        rm -f "$_tmp" 2>/dev/null
        return 1
    fi

    log_success "Settings saved"
}

load_settings() {
    [ -f "$INSTALL_DIR/settings.conf" ] || return 0
    if [ ! -r "$INSTALL_DIR/settings.conf" ]; then
        log_error "Cannot read $INSTALL_DIR/settings.conf (run with sudo)"
        return 1
    fi
    # Migration: Update old Freddie URL to new one (Lantern moved from Heroku)
    if grep -q 'bf-freddie\.herokuapp\.com' "$INSTALL_DIR/settings.conf" 2>/dev/null; then
        sed -i 's|bf-freddie\.herokuapp\.com|freddie.iantem.io|g' "$INSTALL_DIR/settings.conf" 2>/dev/null
    fi
    local _why
    if ! _why=$(read_settings_file "$INSTALL_DIR/settings.conf" 2>&1); then
        log_error "Refusing to load $INSTALL_DIR/settings.conf: ${_why}"
        log_error "Each line must look like KEY='value'. Fix the file, then try again."
        return 1
    fi
    read_settings_file "$INSTALL_DIR/settings.conf"
    # Sync loaded values to CONFIG array
    config_sync_from_globals
}

#═══════════════════════════════════════════════════════════════════════
# Docker Container Lifecycle
#═══════════════════════════════════════════════════════════════════════

get_docker_image() {
    local idx=${1:-1}
    local rtype=$(get_container_relay_type $idx)
    case "$rtype" in
        bridge) echo "$BRIDGE_IMAGE" ;;
        *)      echo "$RELAY_IMAGE" ;;
    esac
}

# Checksum of everything a container is created from. It is stored as a label, so
# "start" can tell whether an existing container still matches the settings.
container_config_id() {
    local kind="$1" i="${2:-1}" image
    case "$kind" in
        relay) image=$(get_docker_image "$i") ;;
        snowflake) image="$SNOWFLAKE_IMAGE" ;;
        unbounded) image="$UNBOUNDED_IMAGE" ;;
        webtunnel) image="$WEBTUNNEL_IMAGE" ;;
        web) image="$WEBTUNNEL_WEB_IMAGE" ;;
        mtproxy) image="$MTPROXY_IMAGE" ;;
    esac
    # The ID changes when a newer image was downloaded under the same name
    image+="@$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null)"
    case "$kind" in
        relay)
            echo "$image|$(get_container_relay_type "$i")|$(get_container_nickname "$i")|$CONTACT_INFO|$(get_container_orport "$i")|$(get_container_controlport "$i")|$(get_container_ptport "$i")|$(get_container_bandwidth "$i")|$(get_relay_cpus "$i")|$(get_relay_memory "$i")|$DATA_CAP_GB|$(get_container_exit_policy "$i")"
            ;;
        snowflake) echo "$image|$(get_snowflake_metrics_port "$i")|$(get_snowflake_cpus "$i")|$(get_snowflake_memory "$i")" ;;
        unbounded) echo "$image|$UNBOUNDED_CPUS|$UNBOUNDED_MEMORY|$UNBOUNDED_FREDDIE|$UNBOUNDED_EGRESS|$UNBOUNDED_TAG" ;;
        webtunnel) echo "$image|$WEBTUNNEL_DOMAIN|$WEBTUNNEL_PATH|$WEBTUNNEL_WEB|$WEBTUNNEL_PORT|$WEBTUNNEL_PUBLISH|$(get_container_nickname webtunnel)|$CONTACT_INFO|$(get_container_bandwidth webtunnel)|$DATA_CAP_GB|$WEBTUNNEL_CPUS|$WEBTUNNEL_MEMORY" ;;
        web) echo "$image|$(webtunnel_caddyfile)" ;;
        mtproxy) echo "$image|$MTPROXY_PORT|$MTPROXY_METRICS_PORT|$MTPROXY_DOMAIN|$MTPROXY_SECRET|$MTPROXY_CPUS|$MTPROXY_MEMORY|$MTPROXY_CONCURRENCY|$MTPROXY_BLOCKLIST_COUNTRIES" ;;
    esac | cksum | awk '{print $1}'
}

container_is_current() {
    local cname="$1"
    [ "$(docker inspect -f '{{index .Config.Labels "torware.config"}}' "$cname" 2>/dev/null)" = "$(container_config_id "$2" "${3:-1}")" ]
}

# Start a container that already exists. Fails if it must be (re)created.
start_existing_container() {
    local cname="$1"
    container_is_current "$cname" "$2" "${3:-1}" || return 1
    if container_running "$cname"; then
        log_info "$cname is already running"
        return 0
    fi
    docker start "$cname" >/dev/null 2>&1 || return 1
    log_success "$cname started"
}

stop_container() {
    local cname="$1" seconds="${2:-10}"
    container_exists "$cname" || return 0
    [ "$(docker inspect -f '{{.State.Status}}' "$cname" 2>/dev/null)" = "exited" ] && return 0
    if docker stop -t "$seconds" "$cname" >/dev/null 2>&1; then
        log_success "$cname stopped"
    else
        log_error "Could not stop $cname"
        return 1
    fi
}

# Have the image before the old container is removed, so that a failed download
# never takes a working relay down
ensure_image() {
    docker image inspect "$1" &>/dev/null && return 0
    log_info "Downloading $1..."
    docker pull "$1" || { log_error "Failed to pull $1. Check your internet connection."; return 1; }
}

# Newer image if there is one, the local one if the registry cannot be reached
refresh_image() {
    log_info "Checking for a newer $1..."
    docker pull "$1" >/dev/null 2>&1 && return 0
    if docker image inspect "$1" &>/dev/null; then
        log_warn "Could not check for a newer $1; using the local copy"
        return 0
    fi
    ensure_image "$1"
}

get_relay_cpus() {
    local cpus
    cpus=$(get_container_cpus "$1")
    cpus="${cpus:-$DOCKER_CPUS}"
    if [ -z "$cpus" ]; then
        # Reserve 1 core for the host, split the rest among containers (min 0.5 per container)
        cpus=$(awk -v c="$(get_cpu_cores)" -v n="${CONTAINER_COUNT:-1}" 'BEGIN {if(n<1)n=1; v=(c>1)?(c-1)/n:0.5; if(v<0.5)v=0.5; printf "%.1f",v}')
    fi
    valid_cpus "$cpus" || cpus="0.5"
    clamp_cpus "$cpus"
}

get_relay_memory() {
    local mem
    mem=$(get_container_memory "$1")
    mem="${mem:-$DOCKER_MEMORY}"
    if [ -z "$mem" ]; then
        # Reserve 512MB for host, split rest among containers (min 256MB, max 2GB per container)
        mem=$(awk -v r="$(get_ram_mb)" -v n="${CONTAINER_COUNT:-1}" 'BEGIN {if(n<1)n=1; v=(r-512)/n; if(v<256)v=256; if(v>2048)v=2048; printf "%dm",int(v/64)*64}')
    fi
    valid_memory "$mem" || mem="256m"
    echo "$mem"
}

# "bridge", "relay" (middle/exit), or nothing if the volume holds no identity
get_volume_kind() {
    docker volume inspect "$1" &>/dev/null || return 0
    docker run --rm -v "$1:/data:ro" alpine sh -c '
        [ -f /data/keys/secret_id_key ] || exit 0
        [ -d /data/pt_state ] && echo bridge || echo relay' 2>/dev/null || echo unknown
}

backup_prefix() {
    [ "$1" = "webtunnel" ] && echo "tor_keys_webtunnel" || echo "tor_keys_relay$1"
}

# Save the identity in a relay's volume to a file, and print the file name
backup_relay_volume() {
    local idx="$1"
    local vname backup_file
    vname=$(get_volume_name "$idx")
    backup_file="$BACKUP_DIR/$(backup_prefix "$idx")_$(date '+%Y%m%d_%H%M%S').tar.gz"
    mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR" 2>/dev/null
    ( umask 077; docker run --rm -v "${vname}:/data:ro" alpine \
        sh -c 'cd /data && [ -f keys/secret_id_key ] && tar -czf - $(ls -d keys fingerprint fingerprint-ed25519 pt_state state webtunnel-url 2>/dev/null)' \
        > "$backup_file" 2>/dev/null )
    # Only a file that has the key in it is a backup
    local list
    if list=$(tar -tzf "$backup_file" 2>/dev/null) && grep -qx 'keys/secret_id_key' <<< "$list"; then
        echo "$backup_file"
    else
        rm -f "$backup_file"
        return 1
    fi
}

# Make the volume usable by the image that is about to run
prepare_relay_volume() {
    local idx="$1" image="$2"
    local vname want have owner
    vname=$(get_volume_name "$idx")
    want="relay"
    [ "$(get_container_relay_type "$idx")" = "bridge" ] && want="bridge"
    ensure_image alpine:latest || return 1

    have=$(get_volume_kind "$vname")
    if [ "$have" = "unknown" ]; then
        log_error "Could not look into volume $vname. Nothing was changed."
        return 1
    fi
    if [ -n "$have" ] && [ "$have" != "$want" ]; then
        # A bridge that comes back with the keys of a public relay (or the other way
        # round) links the secret bridge address to a public identity
        local saved
        log_warn "Relay $idx changes from ${have} to ${want}: it needs a new identity."
        if ! saved=$(backup_relay_volume "$idx"); then
            log_error "Could not back up the old identity of relay $idx. Nothing was changed."
            return 1
        fi
        log_info "Old identity saved: $saved"
        docker rm -f "$(get_container_name "$idx")" >/dev/null 2>&1 || true
        # The container that made the backup may need a moment to go away
        local try
        for try in 1 2 3 4 5; do
            docker volume rm "$vname" >/dev/null 2>&1 && break
            sleep 1
        done
        if docker volume inspect "$vname" &>/dev/null; then
            log_error "Could not reset volume $vname. Is another container using it?"
            return 1
        fi
        clear_relay_cache "$idx"
    fi

    docker volume create "$vname" >/dev/null 2>&1 || { log_error "Could not create volume $vname"; return 1; }
    # The two images run Tor under different user IDs. Tor refuses a data directory it does not own.
    owner=$(docker run --rm --entrypoint sh "$image" -c 'echo "$(id -u):$(id -g)"' 2>/dev/null)
    [[ "$owner" =~ ^[0-9]+:[0-9]+$ ]] || return 0
    docker run --rm -v "${vname}:/data" alpine sh -c '
        [ "$(stat -c %u:%g /data)" = "$1" ] && [ -z "$(find /data ! -user "${1%:*}" | head -n 1)" ] && exit 0
        chown -R "$1" /data && chmod 700 /data' -- "$owner" >/dev/null 2>&1 || log_warn "Could not set the owner of $vname"
}

run_relay_container() {
    local idx=$1
    [ "$idx" != "webtunnel" ] || { run_webtunnel_container; return; }
    local cname=$(get_container_name $idx)
    local vname=$(get_volume_name $idx)
    local orport=$(get_container_orport $idx)
    local controlport=$(get_container_controlport $idx)
    local ptport=$(get_container_ptport $idx)
    local image=$(get_docker_image $idx)
    local rtype=$(get_container_relay_type $idx)

    # Validate ports
    if ! validate_port "$orport" || ! validate_port "$controlport" || ! validate_port "$ptport"; then
        log_error "Invalid port configuration for container $idx (OR:$orport CP:$controlport PT:$ptport)"
        return 1
    fi

    ensure_image "$image" || return 1

    # Needed for the data volume. Get it while the old container is still running.
    ensure_image alpine:latest || return 1

    # Stop the old container first: it holds the ports and the data
    local was_running=false
    container_running "$cname" && was_running=true
    stop_container "$cname" 35 >/dev/null
    if ! prepare_relay_volume "$idx" "$image"; then
        [ "$was_running" = "true" ] && docker start "$cname" >/dev/null 2>&1 && log_info "$cname runs again as before."
        return 1
    fi
    docker rm -f "$cname" >/dev/null 2>&1 || true
    clear_relay_cache "$idx"

    local p
    for p in "$orport" "$controlport" $([ "$rtype" = "bridge" ] && echo "$ptport"); do
        if port_in_use "$p"; then
            log_error "Port $p for $cname is already in use by another program. Free it, or change the port in $INSTALL_DIR/settings.conf."
            return 1
        fi
    done

    local common_args=(
        --name "$cname"
        --restart unless-stopped
        --log-opt max-size=15m
        --log-opt max-file=3
        --label "torware.config=$(container_config_id relay "$idx")"
        --cpus "$(get_relay_cpus "$idx")"
        --memory "$(get_relay_memory "$idx")"
        --stop-timeout 35
        -v "${vname}:/var/lib/tor"
        # NOTE: --network host is required for Tor relays: ORPort must bind directly on the
        # host interface, and ControlPort must be reachable on localhost.
        --network host
        --health-interval=60s
        --health-timeout=10s
        --health-retries=3
        --health-start-period=120s
    )

    if [ "$rtype" = "bridge" ]; then
        # The official bridge image is configured with environment variables (OBFS4V_*), not a torrc
        rm -f "$CONTAINERS_DIR/relay-${idx}/torrc"
        local bw_bytes env_args=()
        bw_bytes=$(get_container_bw_bytes "$idx")
        if [ -n "$bw_bytes" ]; then
            env_args+=(-e "OBFS4V_BandwidthRate=${bw_bytes}" -e "OBFS4V_BandwidthBurst=$((bw_bytes * 2))")
        fi
        if [ "${DATA_CAP_GB:-0}" -gt 0 ] 2>/dev/null; then
            env_args+=(-e "OBFS4V_AccountingMax=${DATA_CAP_GB} GB" -e "OBFS4V_AccountingRule=sum" -e "OBFS4V_AccountingStart=month 1 00:00")
        fi
        # Public IP for the Address directive (critical for NAT/cloud providers)
        if load_public_ip; then
            env_args+=(-e "OBFS4V_Address=${_PUBLIC_IP}")
        fi
        # --init with the process group setting passes the stop signal on to Tor.
        # Without it the start script swallows the signal and Tor is killed.
        if ! docker run -d "${common_args[@]}" \
            --init \
            -e "TINI_KILL_PROCESS_GROUP=1" \
            -e "OR_PORT=${orport}" \
            -e "PT_PORT=${ptport}" \
            -e "EMAIL=${CONTACT_INFO}" \
            -e "NICKNAME=$(get_container_nickname $idx)" \
            -e "OBFS4_ENABLE_ADDITIONAL_VARIABLES=1" \
            -e "OBFS4V_ControlPort=127.0.0.1:${controlport}" \
            -e "OBFS4V_CookieAuthentication=1" \
            --health-cmd "bash -c '</dev/tcp/127.0.0.1/${controlport}'" \
            "${env_args[@]}" \
            "$image" >/dev/null; then
            log_error "Failed to start $cname (bridge)"
            return 1
        fi
    else
        # For middle/exit relays, mount our custom torrc. Docker makes a folder if the file was missing.
        [ ! -d "$CONTAINERS_DIR/relay-${idx}/torrc" ] || rmdir "$CONTAINERS_DIR/relay-${idx}/torrc" 2>/dev/null
        generate_torrc $idx
        if ! docker run -d "${common_args[@]}" \
            -v "$CONTAINERS_DIR/relay-${idx}/torrc:/etc/tor/torrc:ro" \
            --health-cmd "nc -z 127.0.0.1 ${controlport} || exit 1" \
            "$image" >/dev/null; then
            log_error "Failed to start $cname (relay)"
            return 1
        fi
    fi

    log_success "$cname started (ORPort: $orport, ControlPort: $controlport)"
}

# Remove what an earlier, different setup left running
remove_unused_containers() {
    local i cname
    for i in 1 2 3 4 5; do
        cname=$(get_container_name "$i")
        if [ "$i" -gt "${CONTAINER_COUNT:-1}" ] && container_exists "$cname"; then
            log_info "Removing $cname (no longer configured; its keys stay in volume $(get_volume_name "$i"))"
            stop_container "$cname" 35 >/dev/null
            docker rm -f "$cname" >/dev/null 2>&1 || true
            clear_relay_cache "$i"
        fi
    done
    for i in 1 2; do
        [ "$SNOWFLAKE_ENABLED" = "true" ] && [ "$i" -le "${SNOWFLAKE_COUNT:-1}" ] && continue
        remove_own_container "$(get_snowflake_name "$i")"
    done
    [ "$UNBOUNDED_ENABLED" = "true" ] || remove_own_container "$UNBOUNDED_CONTAINER"
    [ "$MTPROXY_ENABLED" = "true" ] || remove_own_container "$MTPROXY_CONTAINER"
    if [ "$WEBTUNNEL_ENABLED" != "true" ] && container_exists "$WEBTUNNEL_CONTAINER"; then
        log_info "Removing $WEBTUNNEL_CONTAINER (disabled; its keys stay in volume $(get_volume_name webtunnel))"
        remove_webtunnel_containers
    elif [ "$WEBTUNNEL_WEB" = "own" ]; then
        docker rm -f "$WEBTUNNEL_WEB_CONTAINER" >/dev/null 2>&1 || true
    fi
}

# Proxy names are generic ("snowflake-proxy"): only remove what Torware created
# Proxy containers have common names. Ours have our label, or (made by v1.1) our volumes or files.
is_own_container() {
    local info
    info=$(docker inspect -f '{{index .Config.Labels "torware.config"}}|{{range .Mounts}}{{.Name}}|{{.Source}}|{{end}}{{.Config.Image}}|' "$1" 2>/dev/null) || return 1
    [[ "$info" == \|* ]] || return 0
    [[ "$info" == *"|snowflake-data"* || "$info" == *"|$UNBOUNDED_VOLUME|"* || "$info" == *"|$INSTALL_DIR/mtproxy/"* ]]
}

remove_own_container() {
    is_own_container "$1" || return 0
    log_info "Removing $1 (disabled)"
    docker rm -f "$1" >/dev/null 2>&1 || true
}

run_all_containers() {
    local count=${CONTAINER_COUNT:-1} i rc=0
    [ "$RELAY_TYPE" = "none" ] && count=0

    remove_unused_containers

    # Proxy-only mode: skip relay containers entirely
    if [ "$count" -le 0 ]; then
        log_info "Starting Torware (no relay with ports of its own)..."
        run_all_proxies || rc=1
        if is_snowflake_running || is_unbounded_running || is_mtproxy_running || is_webtunnel_running; then
            [ "$WEBTUNNEL_ENABLED" != "true" ] || wait_for_relays || rc=1
            [ "$rc" -eq 0 ] && log_success "Containers started" || log_error "Not everything started. See the messages above."
            return $rc
        fi
        log_error "Nothing started"
        return 1
    fi

    log_info "Starting Torware ($count container(s))..."

    # Pull required images (may need both bridge and relay images for mixed types)
    local images=""
    for i in $(seq 1 $count); do
        images+="$(get_docker_image $i)"$'\n'
    done
    while read -r i; do
        [ -z "$i" ] || refresh_image "$i" || return 1
    done < <(printf '%s' "$images" | sort -u)
    ensure_image alpine:latest || return 1

    for i in $(seq 1 $count); do
        run_relay_container $i || rc=1
    done

    if ! run_all_proxies; then
        log_warn "A proxy did not start. The relays are not affected."
        # This one is a Tor bridge, not an extra
        [ "$WEBTUNNEL_ENABLED" != "true" ] || is_webtunnel_running || rc=1
    fi

    wait_for_relays || rc=1
    apply_relay_family

    if [ "$rc" -eq 0 ]; then
        local bw_display="$BANDWIDTH Mbps"
        [ "$BANDWIDTH" = "-1" ] && bw_display="Unlimited"
        log_success "Settings: default_type=$RELAY_TYPE, bandwidth=$bw_display, containers=$count"
    fi
    return $rc
}

run_all_proxies() {
    local rc=0
    run_all_snowflake_containers || rc=1
    run_unbounded_container || rc=1
    # MTProxy first: if it moves away from port 443, WebTunnel can have it
    run_mtproxy_container || rc=1
    run_webtunnel_container || rc=1
    return $rc
}

# Wait up to a minute for the relays to connect to the Tor network. Slow is fine
# (the relay keeps trying); a container that crashes is an error.
wait_for_relays() {
    local i cname state pct last="" line rc=0 try pending
    for try in $(seq 1 20); do
        pending=0
        line=""
        for i in $(relay_ids); do
            cname=$(get_container_name "$i")
            state=$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$cname" 2>/dev/null) || continue
            if [ "${state#* }" -ge 2 ] || [[ "$state" == exited* ]]; then
                log_error "$cname keeps stopping. Its last messages:"
                docker logs --tail 10 "$cname" 2>&1
                return 1
            fi
            pct=$(docker logs "$cname" 2>&1 | sed -n 's/.*Bootstrapped \([0-9]*\)%.*/\1/p' | tail -1)
            [ "$pct" = "100" ] || pending=1
            line+=" ${cname}: ${pct:-0}%"
        done
        if [ -n "$line" ] && [ "$line" != "$last" ]; then
            log_info "Connecting to Tor...${line}"
            last="$line"
        fi
        [ "$pending" -eq 0 ] && return 0
        sleep 3
    done
    log_warn "Still connecting to the Tor network. This can take some minutes; check with: torware health"
    return $rc
}

start_relay() {
    local i rc=0
    [ "$RELAY_TYPE" = "none" ] && return 0
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        start_existing_container "$(get_container_name $i)" relay $i || run_relay_container $i || rc=1
    done
    apply_relay_family
    return $rc
}

stop_relay() {
    local i rc=0
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        stop_container "$(get_container_name $i)" 35 || rc=1
    done
    return $rc
}

restart_relay() {
    local i rc=0
    [ "$RELAY_TYPE" = "none" ] && return 0
    log_info "Restarting Tor relay containers..."
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        run_relay_container $i || rc=1
    done
    apply_relay_family
    return $rc
}

# Relays and proxies together. One failure does not keep the others from starting.
start_all() {
    local rc=0
    remove_unused_containers
    start_relay || rc=1
    start_snowflake_container || rc=1
    start_unbounded_container || rc=1
    start_mtproxy_container || rc=1
    start_webtunnel_container || rc=1
    return $rc
}

stop_all() {
    local rc=0
    log_info "Stopping all Torware containers..."
    stop_relay || rc=1
    stop_snowflake_container || rc=1
    stop_unbounded_container || rc=1
    stop_webtunnel_container || rc=1
    stop_mtproxy_container || rc=1
    return $rc
}

restart_all() {
    local rc=0
    remove_unused_containers
    restart_relay || rc=1
    run_all_proxies || rc=1
    return $rc
}

#═══════════════════════════════════════════════════════════════════════
# Snowflake Proxy Container Lifecycle
#═══════════════════════════════════════════════════════════════════════

run_snowflake_container() {
    local idx=${1:-1}
    if [ "$SNOWFLAKE_ENABLED" != "true" ]; then
        return 0
    fi

    local cname=$(get_snowflake_name $idx)
    local vname=$(get_snowflake_volume $idx)
    local mport=$(get_snowflake_metrics_port $idx)
    local sf_cpus=$(get_snowflake_cpus $idx)
    local sf_memory=$(get_snowflake_memory $idx)

    log_info "Starting Snowflake proxy ($cname)..."

    ensure_image "$SNOWFLAKE_IMAGE" || return 1

    # Remove existing
    docker rm -f "$cname" >/dev/null 2>&1 || true

    # Ensure volume exists for data persistence
    docker volume create "$vname" >/dev/null 2>&1 || true
    if port_in_use "$mport"; then
        log_error "Port $mport (metrics of $cname) is already in use by another program."
        return 1
    fi

    if ! docker run -d \
        --name "$cname" \
        --restart unless-stopped \
        --log-opt max-size=10m \
        --log-opt max-file=3 \
        --label "torware.config=$(container_config_id snowflake "$idx")" \
        --cpus "$(clamp_cpus "$sf_cpus")" \
        --memory "${sf_memory}" \
        --memory-swap "${sf_memory}" \
        --network host \
        -v "${vname}:/var/lib/snowflake" \
        "$SNOWFLAKE_IMAGE" \
        -metrics -metrics-address "127.0.0.1" -metrics-port "${mport}" >/dev/null; then
        log_error "Failed to start Snowflake proxy ($cname)"
        return 1
    fi
    log_success "Snowflake proxy started: $cname (metrics on port $mport)"
}

run_all_snowflake_containers() {
    local i rc=0
    [ "$SNOWFLAKE_ENABLED" = "true" ] || return 0
    # Pull image once
    refresh_image "$SNOWFLAKE_IMAGE" || return 1
    for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
        run_snowflake_container $i || rc=1
    done
    return $rc
}

stop_snowflake_container() {
    local i rc=0
    [ "$SNOWFLAKE_ENABLED" = "true" ] || return 0
    for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
        stop_container "$(get_snowflake_name $i)" || rc=1
    done
    return $rc
}

start_snowflake_container() {
    local i rc=0
    [ "$SNOWFLAKE_ENABLED" = "true" ] || return 0
    for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
        start_existing_container "$(get_snowflake_name $i)" snowflake $i || run_snowflake_container $i || rc=1
    done
    return $rc
}

restart_snowflake_container() {
    run_all_snowflake_containers
}

# Number of snowflake instances that are running
count_snowflake_running() {
    local i n=0
    for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
        container_running "$(get_snowflake_name $i)" && n=$((n + 1))
    done
    echo "$n"
}

is_snowflake_running() {
    # Returns true if at least one snowflake instance is running
    [ "$(count_snowflake_running)" -gt 0 ]
}

get_snowflake_stats() {
    # Aggregate stats across all snowflake instances
    local i
    for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
        get_snowflake_instance_stats $i
    done | awk '{c+=$1; r+=$2; w+=$3} END {printf "%.0f %.0f %.0f\n", c, r, w}'
}

get_snowflake_instance_stats() {
    # "connections bytes_in bytes_out" of one instance since it started. The proxy
    # counts traffic in KB and updates it once an hour. Returns 1 if it does not answer.
    local mport=$(get_snowflake_metrics_port ${1:-1})
    curl -s --max-time 3 "http://127.0.0.1:${mport}/internal/metrics" 2>/dev/null | awk '
        /^tor_snowflake_proxy_connections_total[{ ]/ { c += $NF }
        /^tor_snowflake_proxy_traffic_inbound_bytes_total[{ ]/ { r += $NF }
        /^tor_snowflake_proxy_traffic_outbound_bytes_total[{ ]/ { w += $NF }
        END { printf "%.0f %.0f %.0f\n", c, r * 1000, w * 1000; exit (NR == 0) }'
}

get_snowflake_country_stats() {
    # Aggregate country stats across all snowflake instances
    local all_metrics=""
    for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
        local mport=$(get_snowflake_metrics_port $i)
        local metrics=""
        metrics=$(curl -s --max-time 3 "http://127.0.0.1:${mport}/internal/metrics" 2>/dev/null) || continue
        all_metrics+="$metrics"$'\n'
    done

    [ -z "$all_metrics" ] && return 1

    echo "$all_metrics" | awk '
        /^tor_snowflake_proxy_connections_total\{/ {
            val = $NF + 0
            country = ""
            s = $0
            idx = index(s, "country=\"")
            if (idx > 0) {
                s = substr(s, idx + 9)
                end = index(s, "\"")
                if (end > 0) country = substr(s, 1, end - 1)
            }
            if (country != "" && val > 0) counts[country] += val
        }
        END {
            for (c in counts) print counts[c] "|" c
        }
    ' 2>/dev/null | sort -t'|' -k1 -nr
}

#═══════════════════════════════════════════════════════════════════════
# Unbounded (Lantern) Proxy Container Lifecycle
#═══════════════════════════════════════════════════════════════════════

build_unbounded_image() {
    if docker image inspect "$UNBOUNDED_IMAGE" &>/dev/null; then
        return 0
    fi
    log_info "Building Unbounded widget image (this may take a few minutes on first run)..."

    # Pin to commit b53a6690f363 (May 2025) — matches production freddie server (v0.0.2 protocol)
    # The main branch has v2.x which is rejected by production servers still running v0.x
    log_info "Building unbounded widget (pinned to production-compatible commit)..."

    local build_dir
    build_dir=$(mktemp -d) || return 1
    cat > "${build_dir}/Dockerfile" <<'DOCKERFILE'
FROM golang:1.24-alpine AS builder
RUN apk add --no-cache git
WORKDIR /src
RUN git clone https://github.com/getlantern/unbounded.git . && git checkout b53a6690f363
WORKDIR /src/cmd
RUN go build -o /go/bin/widget --ldflags="-X 'main.clientType=widget'"

FROM alpine:3.19
RUN apk add --no-cache ca-certificates procps
COPY --from=builder /go/bin/widget /usr/local/bin/widget
ENTRYPOINT ["widget"]
DOCKERFILE
    if ! docker build -t "$UNBOUNDED_IMAGE" "$build_dir"; then
        log_error "Failed to build Unbounded image."
        rm -rf "$build_dir"
        return 1
    fi
    rm -rf "$build_dir"
    log_success "Unbounded image built: $UNBOUNDED_IMAGE"
}

run_unbounded_container() {
    if [ "$UNBOUNDED_ENABLED" != "true" ]; then
        return 0
    fi

    local cname="$UNBOUNDED_CONTAINER"
    local vname="$UNBOUNDED_VOLUME"
    local ub_cpus="${UNBOUNDED_CPUS:-0.5}"
    local ub_memory="${UNBOUNDED_MEMORY:-256m}"
    local ub_tag="${UNBOUNDED_TAG:-torware-$(hostname 2>/dev/null || echo node)}"

    log_info "Starting Unbounded proxy ($cname)..."

    build_unbounded_image || return 1

    # Remove existing
    docker rm -f "$cname" >/dev/null 2>&1 || true

    # Ensure volume exists
    docker volume create "$vname" >/dev/null 2>&1 || true

    if ! docker run -d \
        --name "$cname" \
        --restart unless-stopped \
        --log-opt max-size=10m \
        --log-opt max-file=3 \
        --label "torware.config=$(container_config_id unbounded)" \
        --cpus "$(clamp_cpus "$ub_cpus")" \
        --memory "${ub_memory}" \
        --memory-swap "${ub_memory}" \
        --health-cmd "pgrep widget || exit 1" \
        --health-interval=300s \
        --health-timeout=10s \
        --health-retries=5 \
        --health-start-period=60s \
        -e "FREDDIE=${UNBOUNDED_FREDDIE:-https://freddie.iantem.io}" \
        -e "EGRESS=${UNBOUNDED_EGRESS:-wss://unbounded.iantem.io}" \
        -e "TAG=${ub_tag}" \
        -v "${vname}:/var/lib/unbounded" \
        "$UNBOUNDED_IMAGE" >/dev/null; then
        log_error "Failed to start Unbounded proxy ($cname)"
        return 1
    fi
    log_success "Unbounded proxy started: $cname"
}

stop_unbounded_container() {
    [ "$UNBOUNDED_ENABLED" = "true" ] || return 0
    stop_container "$UNBOUNDED_CONTAINER"
}

start_unbounded_container() {
    [ "$UNBOUNDED_ENABLED" = "true" ] || return 0
    start_existing_container "$UNBOUNDED_CONTAINER" unbounded || run_unbounded_container
}

restart_unbounded_container() {
    run_unbounded_container
}

get_unbounded_stats() {
    # Returns: "live_connections all_time_connections"
    local cname="$UNBOUNDED_CONTAINER"

    if ! is_unbounded_running; then
        echo "0 0"
        return
    fi

    local live=0 total=0

    # Parse widget log messages for connection events
    local log_data
    log_data=$(docker logs "$cname" 2>&1)
    if [ -n "$log_data" ]; then
        local opened=$(echo "$log_data" | grep -c "datachannel has opened" || true)
        local closed=$(echo "$log_data" | grep -c "datachannel has closed" || true)
        total=${opened:-0}
        live=$(( ${opened:-0} - ${closed:-0} ))
        [ "$live" -lt 0 ] && live=0
    fi

    echo "${live:-0} ${total:-0}"
}

#═══════════════════════════════════════════════════════════════════════
# WebTunnel Bridge: a Tor bridge behind an HTTPS website
#═══════════════════════════════════════════════════════════════════════

# The Tor Project builds its image for these CPUs only
webtunnel_supported() {
    case "$(uname -m)" in x86_64|amd64) return 0 ;; *) return 1 ;; esac
}

# The bridge, and the web server in front of it if that is ours
is_webtunnel_running() {
    container_running "$WEBTUNNEL_CONTAINER" && { [ "$WEBTUNNEL_WEB" = "own" ] || container_running "$WEBTUNNEL_WEB_CONTAINER"; }
}

# Bridge line for users, or nothing if there is no identity yet. The IP address is
# only a placeholder: the client connects to the URL.
get_webtunnel_line() {
    local fp hex
    fp=$(get_tor_fingerprint webtunnel) && [ -n "$WEBTUNNEL_DOMAIN" ] && [ -n "$WEBTUNNEL_PATH" ] || return 1
    hex=$(echo "$fp" | tr 'A-F' 'a-f')
    echo "webtunnel [2001:db8:${hex:0:4}:${hex:4:4}:${hex:8:4}:${hex:12:4}:${hex:16:4}:${hex:20:4}]:443 $fp url=https://${WEBTUNNEL_DOMAIN}/${WEBTUNNEL_PATH}"
}

# Settings of the web server. Everything but the secret path is an ordinary
# website: the files in webtunnel/site, or "404" while there are none.
# Visitors are not logged.
webtunnel_caddyfile() {
    cat << EOF
# Generated by Torware. Changes are overwritten.
{
	admin off
	log default {
		exclude http.log http.handlers
	}
	servers {
		protocols h1 h2
	}
}
${WEBTUNNEL_DOMAIN} {
	header -Server
	handle /${WEBTUNNEL_PATH} {
		reverse_proxy ${WEBTUNNEL_CONTAINER}:15000
	}
	handle {
		root * /srv
		file_server
	}
}
EOF
}

# For people who already have a web server on port 443
show_webtunnel_nginx() {
    echo ""
    echo -e "  ${BOLD}Add this to the HTTPS server block of ${WEBTUNNEL_DOMAIN} in nginx, then reload nginx:${NC}"
    echo ""
    cat << EOF
    location = /${WEBTUNNEL_PATH} {
        proxy_pass http://127.0.0.1:${WEBTUNNEL_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 1h;
        access_log off;
        error_log /dev/null crit;
    }
EOF
    echo ""
    echo -e "  ${DIM}Another web server works too: pass WebSocket requests for this path to 127.0.0.1:${WEBTUNNEL_PORT}.${NC}"
}

# Go through the web server to the bridge, like a client does. Prints what is wrong.
check_webtunnel_web() {
    # The URL over stdin: it has the secret path in it, and every user can see a command line
    local code="" args=(-s -o /dev/null --http1.1 --max-time 4 -H "Connection: Upgrade" -H "Upgrade: websocket" -w '%{http_code}' -K -)
    local url="url = \"https://${WEBTUNNEL_DOMAIN}/${WEBTUNNEL_PATH}\""
    code=$(curl "${args[@]}" --resolve "${WEBTUNNEL_DOMAIN}:443:127.0.0.1" 2>/dev/null <<< "$url")
    [ "$WEBTUNNEL_WEB" = "own" ] && [ "$code" != "101" ] && code=$(curl "${args[@]}" 2>/dev/null <<< "$url")
    case "$code" in
        101) return 0 ;;
        000|"")
            if ! is_webtunnel_running; then
                echo "a container of WebTunnel is stopped. Start it with: torware start"
            elif [ "$WEBTUNNEL_WEB" = "own" ]; then
                echo "no HTTPS answer from ${WEBTUNNEL_DOMAIN}"
            else
                echo "no certificate yet: ${WEBTUNNEL_DOMAIN} must point to this server, with ports 80 and 443 open"
            fi
            ;;
        502|503|504) echo "the web server cannot reach the bridge (it may still be starting)" ;;
        *) echo "the web server does not pass the secret path on to the bridge (HTTP ${code})" ;;
    esac
    return 1
}

# Ask for the domain and the rest, and enable WebTunnel. Changes nothing when it returns 1.
setup_webtunnel() {
    local domain="" answer="" p user busy="" ip="" web="caddy" publish="true" try port="$WEBTUNNEL_PORT" bw="" cap=""
    if ! webtunnel_supported; then
        log_error "The Tor Project has no WebTunnel image for this CPU ($(uname -m)), only for x86_64."
        return 1
    fi
    if [ "$CONTAINER_COUNT" -gt 0 ] && ! confirm_mixed_types bridge ""; then
        return 1
    fi

    echo ""
    echo -e "  ${BOLD}Domain${NC}"
    echo -e "  ${DIM}You need a domain (or subdomain) whose DNS A record is the IP of this server.${NC}"
    echo -e "  ${DIM}A normal-looking name is best: avoid words like tor, proxy or vpn.${NC}"
    for try in 1 2 3; do
        read -p "  Domain${WEBTUNNEL_DOMAIN:+ [$WEBTUNNEL_DOMAIN]}: " domain < /dev/tty || return 1
        domain="${domain:-$WEBTUNNEL_DOMAIN}"
        [ -n "$domain" ] || { log_info "No domain: WebTunnel is not enabled."; return 1; }
        # Accept a pasted URL
        domain="${domain#http://}"; domain="${domain#https://}"; domain="${domain%%/*}"; domain="${domain,,}"
        valid_domain "$domain" && ! is_ipv4 "$domain" && break
        log_warn "This is not a domain name: $domain"
        domain=""
    done
    [ -n "$domain" ] || return 1

    ip=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1; exit}')
    [ -n "$ip" ] || ip=$(getent hosts "$domain" 2>/dev/null | awk '{print $1; exit}')
    if [ -z "$ip" ]; then
        log_warn "$domain has no IP address in the DNS yet."
    elif load_public_ip && [ "$ip" != "$_PUBLIC_IP" ]; then
        log_warn "$domain points to $ip, but this server has the public IP $_PUBLIC_IP."
        echo -e "  ${DIM}That is fine only if a CDN stands in front of this server.${NC}"
    fi
    if [ -z "$ip" ] || { [ -n "$_PUBLIC_IP" ] && [ "$ip" != "$_PUBLIC_IP" ]; }; then
        read -p "  Go on? The bridge does not work until this is right. [y/N] " answer < /dev/tty || return 1
        [[ "$answer" =~ ^[Yy]$ ]] || return 1
    fi

    # Our web server needs the ports 80 and 443
    for p in 80 443; do
        if user=$(WEBTUNNEL_ENABLED=false torware_port_user "$p"); then
            log_error "Port $p is used by $user of Torware. Give that another port first."
            return 1
        elif [ "$MTPROXY_ENABLED" = "true" ] && [ "$MTPROXY_PORT" = "$p" ]; then
            log_error "Port $p is used by MTProxy. Give that another port first."
            return 1
        elif port_in_use "$p" && ! container_running "$WEBTUNNEL_WEB_CONTAINER"; then
            # During a reinstall the old MTProxy still runs. It goes away before WebTunnel starts.
            container_running "$MTPROXY_CONTAINER" && grep -q "^bind-to = \".*:$p\"" "$INSTALL_DIR/mtproxy/config.toml" 2>/dev/null && continue
            busy="$p"
        fi
    done
    if [ -n "$busy" ]; then
        echo ""
        log_warn "Port $busy is used by another program, so Torware cannot start its own web server."
        echo -e "  If that is your web server, the bridge can run behind it: you add a"
        echo -e "  few lines to its settings, which Torware shows you."
        read -p "  Use your own web server? [y/N] " answer < /dev/tty || return 1
        [[ "$answer" =~ ^[Yy]$ ]] || return 1
        web="own"
        if [ "$WEBTUNNEL_WEB" != "own" ] || ! container_running "$WEBTUNNEL_CONTAINER"; then
            while port_in_use "$port" && [ "$port" -lt 15100 ]; do port=$((port + 1)); done
        fi
    fi

    echo ""
    echo -e "  ${BOLD}Who gets the bridge?${NC}"
    echo -e "  ${DIM}Tor can give it to people who ask for a bridge. Or keep it for yourself,${NC}"
    echo -e "  ${DIM}and send the bridge line only to people you know.${NC}"
    read -p "  Let Tor give it to people who ask? [Y/n] " answer < /dev/tty || true
    [[ "$answer" =~ ^[Nn]$ ]] && publish="false"

    # With relays, their limits count for this bridge too
    if [ "$CONTAINER_COUNT" -eq 0 ]; then
        echo ""
        echo -e "  ${BOLD}Limits${NC}"
        # The defaults: what is set, or no limits for a new bridge
        [ "$WEBTUNNEL_ENABLED" = "true" ] || { BANDWIDTH="-1"; DATA_CAP_GB=0; }
        read -p "  Bandwidth in Mbps, or -1 for no limit [${BANDWIDTH}]: " bw < /dev/tty || true
        bw="${bw:-$BANDWIDTH}"
        [[ "$bw" =~ ^[0-9]{1,5}$ ]] && [[ "$bw" =~ [1-9] ]] && BANDWIDTH="$((10#$bw))" || BANDWIDTH="-1"
        read -p "  Data per month in GB, or 0 for no limit [${DATA_CAP_GB}]: " cap < /dev/tty || true
        cap="${cap:-$DATA_CAP_GB}"
        [[ "$cap" =~ ^[0-9]{1,7}$ ]] && DATA_CAP_GB="$((10#$cap))" || DATA_CAP_GB=0
    fi

    WEBTUNNEL_PORT="$port"
    WEBTUNNEL_DOMAIN="$domain"
    WEBTUNNEL_WEB="$web"
    WEBTUNNEL_PUBLISH="$publish"
    [ -n "$WEBTUNNEL_PATH" ] || WEBTUNNEL_PATH=$(random_path)
    WEBTUNNEL_ENABLED="true"
    echo -e "  WebTunnel: ${GREEN}Enabled${NC} (Domain: ${WEBTUNNEL_DOMAIN}, $(webtunnel_limits))"
}

webtunnel_limits() {
    local text="no bandwidth limit"
    [ "$BANDWIDTH" = "-1" ] || text="${BANDWIDTH} Mbps"
    [ "${DATA_CAP_GB:-0}" -eq 0 ] || text+=", ${DATA_CAP_GB} GB per month"
    echo "$text"
}

random_path() {
    LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 24
}

run_webtunnel_container() {
    [ "$WEBTUNNEL_ENABLED" = "true" ] || return 0
    local cname="$WEBTUNNEL_CONTAINER" web="$WEBTUNNEL_WEB_CONTAINER" vname dir="$INSTALL_DIR/webtunnel" p bw_bytes
    local port_args=() env_args=()
    vname=$(get_volume_name webtunnel)

    if ! webtunnel_supported; then
        log_error "The Tor Project has no WebTunnel image for this CPU ($(uname -m)), only for x86_64."
        return 1
    fi
    if [ -z "$WEBTUNNEL_DOMAIN" ]; then
        log_error "WebTunnel has no domain. Set it up again: torware webtunnel"
        return 1
    fi
    if [ -z "$WEBTUNNEL_PATH" ]; then
        WEBTUNNEL_PATH=$(random_path)
        save_settings || return 1
    fi

    log_info "Starting WebTunnel bridge ($cname)..."
    ensure_image "$WEBTUNNEL_IMAGE" || return 1
    if [ "$WEBTUNNEL_WEB" = "caddy" ]; then
        ensure_image "$WEBTUNNEL_WEB_IMAGE" || return 1
    fi

    stop_container "$cname" 35 >/dev/null
    docker rm -f "$cname" "$web" >/dev/null 2>&1 || true
    clear_relay_cache webtunnel
    if [ "$WEBTUNNEL_WEB" = "own" ]; then
        port_args=(-p "127.0.0.1:${WEBTUNNEL_PORT}:15000")
    fi
    for p in $([ "$WEBTUNNEL_WEB" = "own" ] && echo "$WEBTUNNEL_PORT" || echo 80 443); do
        if port_in_use "$p"; then
            log_error "WebTunnel needs port $p, but another program uses it.$([ "$WEBTUNNEL_WEB" = "own" ] && echo " Change WEBTUNNEL_PORT in $INSTALL_DIR/settings.conf.")"
            return 1
        fi
    done

    docker network inspect torware-web >/dev/null 2>&1 || docker network create torware-web >/dev/null || return 1
    # Tor refuses a data directory it does not own. The URL is kept for the backup.
    # "-e NAME" without a value takes it from here, so the secret path is on no command line.
    local -x WEBTUNNEL_URL="https://${WEBTUNNEL_DOMAIN}/${WEBTUNNEL_PATH}"
    if ! docker run --rm -v "${vname}:/var/lib/tor" -e WEBTUNNEL_URL --entrypoint bash "$WEBTUNNEL_IMAGE" -c '
        echo "$WEBTUNNEL_URL" > /var/lib/tor/webtunnel-url && chown -R debian-tor:debian-tor /var/lib/tor' >/dev/null; then
        log_error "Could not prepare volume $vname"
        return 1
    fi

    bw_bytes=$(get_container_bw_bytes webtunnel)
    if [ -n "$bw_bytes" ]; then
        env_args+=(-e "WEBTUNNELV_BandwidthRate=${bw_bytes}" -e "WEBTUNNELV_BandwidthBurst=$((bw_bytes * 2))")
    fi
    if [ "${DATA_CAP_GB:-0}" -gt 0 ] 2>/dev/null; then
        env_args+=(-e "WEBTUNNELV_AccountingMax=${DATA_CAP_GB} GB" -e "WEBTUNNELV_AccountingRule=sum" -e "WEBTUNNELV_AccountingStart=month 1 00:00")
    fi
    load_public_ip && env_args+=(-e "WEBTUNNELV_Address=${_PUBLIC_IP}")
    [ "$WEBTUNNEL_PUBLISH" = "true" ] || env_args+=(-e "WEBTUNNELV_PublishServerDescriptor=0")

    if ! docker run -d \
        --name "$cname" \
        --restart unless-stopped \
        --log-opt max-size=15m \
        --log-opt max-file=3 \
        --label "torware.config=$(container_config_id webtunnel)" \
        --cpus "$(clamp_cpus "$WEBTUNNEL_CPUS")" \
        --memory "$WEBTUNNEL_MEMORY" \
        --stop-timeout 35 \
        --network torware-web \
        "${port_args[@]}" \
        -v "${vname}:/var/lib/tor" \
        --health-cmd "bash -c '</dev/tcp/127.0.0.1/9051'" \
        --health-interval=60s \
        --health-timeout=10s \
        --health-retries=3 \
        --health-start-period=120s \
        -e "OR_PORT=127.0.0.1:auto" \
        -e "PT_PORT=15000" \
        -e "EMAIL=${CONTACT_INFO:-nobody@example.com}" \
        -e "NICKNAME=$(get_container_nickname webtunnel)" \
        -e WEBTUNNEL_URL \
        -e "WEBTUNNEL_ENABLE_ADDITIONAL_VARIABLES=1" \
        -e "WEBTUNNELV_User=debian-tor" \
        -e "WEBTUNNELV_ControlPort=127.0.0.1:9051" \
        -e "WEBTUNNELV_CookieAuthentication=1" \
        "${env_args[@]}" \
        "$WEBTUNNEL_IMAGE" >/dev/null; then
        log_error "Failed to start the WebTunnel bridge ($cname)"
        return 1
    fi

    if [ "$WEBTUNNEL_WEB" = "caddy" ]; then
        # The Caddyfile has the secret path in it
        mkdir -p "$dir/site"
        [ ! -d "$dir/Caddyfile" ] || rmdir "$dir/Caddyfile" 2>/dev/null
        ( umask 077; webtunnel_caddyfile > "$dir/Caddyfile" ) || { log_error "Cannot write $dir/Caddyfile"; return 1; }
        if ! docker run -d \
            --name "$web" \
            --restart unless-stopped \
            --log-opt max-size=10m \
            --log-opt max-file=3 \
            --label "torware.config=$(container_config_id web)" \
            --cpus "$(clamp_cpus "$WEBTUNNEL_CPUS")" \
            --memory 256m \
            --network torware-web \
            -p 80:80 -p 443:443 \
            -v torware-web:/data \
            -v "$dir/Caddyfile:/etc/caddy/Caddyfile:ro" \
            -v "$dir/site:/srv:ro" \
            "$WEBTUNNEL_WEB_IMAGE" >/dev/null; then
            log_error "Failed to start the web server of the WebTunnel bridge ($web)"
            return 1
        fi
    fi
    log_success "WebTunnel bridge started: https://${WEBTUNNEL_DOMAIN}"
}

stop_webtunnel_container() {
    [ "$WEBTUNNEL_ENABLED" = "true" ] || return 0
    local rc=0
    stop_container "$WEBTUNNEL_WEB_CONTAINER" || rc=1
    stop_container "$WEBTUNNEL_CONTAINER" 35 || rc=1
    return $rc
}

start_webtunnel_container() {
    [ "$WEBTUNNEL_ENABLED" = "true" ] || return 0
    start_existing_container "$WEBTUNNEL_CONTAINER" webtunnel \
        && { [ "$WEBTUNNEL_WEB" = "own" ] || start_existing_container "$WEBTUNNEL_WEB_CONTAINER" web; } \
        || run_webtunnel_container
}

# The keys and the certificate stay in their volumes
remove_webtunnel_containers() {
    docker stop -t 35 "$WEBTUNNEL_CONTAINER" >/dev/null 2>&1 || true
    docker rm -f "$WEBTUNNEL_CONTAINER" "$WEBTUNNEL_WEB_CONTAINER" >/dev/null 2>&1 || true
    docker network rm torware-web >/dev/null 2>&1 || true
    clear_relay_cache webtunnel
}

show_webtunnel_menu() {
    local choice="" problem state old
    if [ "$WEBTUNNEL_ENABLED" != "true" ]; then
        echo ""
        echo -e "${CYAN}═══ WebTunnel Bridge ═══${NC}"
        echo ""
        echo -e "  A Tor bridge that looks like a normal HTTPS website. It often works"
        echo -e "  in countries that block obfs4 bridges."
        echo -e "  You need a domain name that points to this server, and the TCP"
        echo -e "  ports 80 and 443. The certificate comes from Let's Encrypt by itself."
        echo ""
        read -p "  Enable the WebTunnel bridge? [y/N] " choice < /dev/tty || true
        [[ "$choice" =~ ^[Yy]$ ]] || return 0
        setup_webtunnel || return 1
        save_settings && run_webtunnel_container || return 1
        [ "$WEBTUNNEL_WEB" != "own" ] || show_webtunnel_nginx
        echo ""
        log_info "The first connection to Tor takes a minute. Then get the bridge line here or with: torware bridge-line"
        return 0
    fi

    echo ""
    echo -e "${CYAN}═══ WebTunnel Bridge ═══${NC}"
    echo ""
    show_webtunnel_status
    echo ""
    echo -e "    1. Show bridge line & QR code"
    echo -e "    2. Restart WebTunnel"
    echo -e "    3. Stop WebTunnel"
    echo -e "    4. Disable WebTunnel"
    echo -e "    5. Change the domain, limits, or who gets the bridge"
    echo -e "    6. New secret path (the old bridge line stops working)"
    [ "$WEBTUNNEL_WEB" != "own" ] || echo -e "    7. Show the settings for your web server"
    echo -e "    0. Back"
    read -p "  choice: " choice < /dev/tty || true
    case "${choice:-0}" in
        1) show_bridge_line webtunnel ;;
        2) run_webtunnel_container ;;
        3)
            stop_webtunnel_container
            log_warn "WebTunnel stopped but still enabled. It will restart on next 'torware start'. Use option 4 to disable permanently."
            ;;
        4)
            remove_webtunnel_containers
            WEBTUNNEL_ENABLED="false"
            save_settings && log_success "WebTunnel disabled. Its identity is kept, so you can enable it again."
            ;;
        5)
            old="$WEBTUNNEL_DOMAIN"
            setup_webtunnel || { log_info "Nothing was changed."; return 1; }
            save_settings && run_webtunnel_container || return 1
            [ "$WEBTUNNEL_WEB" != "own" ] || show_webtunnel_nginx
            [ "$old" = "$WEBTUNNEL_DOMAIN" ] || log_warn "The domain changed: share the new bridge line with your users."
            ;;
        6)
            read -p "  Everybody who has the old bridge line needs the new one. Go on? [y/N] " choice < /dev/tty || true
            [[ "$choice" =~ ^[Yy]$ ]] || return 0
            WEBTUNNEL_PATH=$(random_path)
            save_settings && run_webtunnel_container || return 1
            [ "$WEBTUNNEL_WEB" != "own" ] || show_webtunnel_nginx
            ;;
        7) [ "$WEBTUNNEL_WEB" != "own" ] || show_webtunnel_nginx ;;
    esac
}

# Used by the status command and the WebTunnel menu
show_webtunnel_status() {
    local run rb wb circ conn up problem fp
    read -r run rb wb circ conn up <<< "$(get_relay_sample webtunnel)"
    if [ "$run" != "1" ]; then
        echo -e "    Status: ${RED}STOPPED${NC}"
        echo -e "    Domain: ${WEBTUNNEL_DOMAIN}"
        return
    fi
    echo -e "    Status: ${GREEN}RUNNING${NC} (up $(format_duration "$up"))"
    if problem=$(check_webtunnel_web); then
        echo -e "    Website: https://${WEBTUNNEL_DOMAIN} ${GREEN}works${NC}"
    else
        echo -e "    Website: https://${WEBTUNNEL_DOMAIN} ${RED}does not work${NC}"
        echo -e "      ${YELLOW}${problem}${NC}"
    fi
    [ "$WEBTUNNEL_PUBLISH" = "true" ] && echo -e "    Who gets it: people who ask Tor for a bridge" || echo -e "    Who gets it: only people you send the bridge line to"
    echo -e "    Limits: $(webtunnel_limits)"
    echo -e "    Traffic: ↓ $(format_bytes $rb)  ↑ $(format_bytes $wb)"
    echo -e "    Circuits: ${circ} | Connections: ${conn}"
    fp=$(get_tor_fingerprint webtunnel) && echo -e "    Fingerprint: ${DIM}${fp}${NC}"
}

#═══════════════════════════════════════════════════════════════════════
# Reachability Test: can people connect from outside?
#═══════════════════════════════════════════════════════════════════════

# Reads "host port" lines and tries each of them three times through the temporary
# Tor client, so from three places in the world. Prints one SOCKS reply code per
# line: 0 is a connection, 5 is refused, "x" is no answer.
probe_through_tor() {
    docker exec -i torware-reach bash -c '
        probe() {
            local code p
            exec 3<>/dev/tcp/127.0.0.1/9050 || return
            # Every user name gets a circuit of its own
            printf "\005\001\002" >&3; dd bs=1 count=2 <&3 >/dev/null 2>&1
            p=$(printf "%05d" "$3"); printf "\001\005%s\001x" "$p" >&3; dd bs=1 count=2 <&3 >/dev/null 2>&1
            p=$(printf "\\\\x%02x\\\\x%02x" $(($2 / 256)) $(($2 % 256)))
            printf "\005\001\000\003\\x$(printf %02x ${#1})%s$p" "$1" >&3
            code=$(timeout 55 dd bs=1 count=2 <&3 2>/dev/null | od -An -tu1 | { read -r _ c; echo "$c"; })
            echo "${code:-x}" > "/tmp/probe.$4.$3"
        }
        n=0 try=0
        while read -r host port; do
            n=$((n + 1))
            for _ in 1 2 3; do
                try=$((try + 1))
                probe "$host" "$port" "$RANDOM" "$n.$try" &
            done
        done
        wait
        for i in $(seq 1 $n); do
            codes=" $(cat /tmp/probe.$i.* 2>/dev/null | tr "\n" " ")"
            case "$codes" in *" 0 "*) echo 0 ;; *" 5 "*) echo 5 ;; *) set -- $codes; echo "${1:-x}" ;; esac
        done
        rm -f /tmp/probe.*' 2>/dev/null
}

# Is this relay in the public list as running? Then Tor has tested its port.
relay_is_listed() {
    controlport_query "$(get_container_controlport "$1")" "GETINFO ns/id/$(get_tor_fingerprint "$1")" 2>/dev/null | grep -q '^s .*Running'
}

# Exit code: 0 all reachable, 1 something is not, 2 could not test
check_reachable() {
    load_settings || return 1
    local i rtype n=0 rc=0 codes=() code reason try
    local labels=() targets=() notes=()
    # Look a target up only if its container runs. "listed" needs no test from here.
    _add_target() {
        labels+=("$1"); targets+=("$2 $3"); notes+=("$4")
    }
    if ! load_public_ip; then
        log_error "Could not find out the public IP of this server."
        return 2
    fi
    for i in $(seq 1 "${CONTAINER_COUNT:-1}"); do
        rtype=$(get_container_relay_type $i)
        if ! container_running "$(get_container_name $i)"; then
            _add_target "Relay $i ($rtype)" - 0 stopped
        elif [ "$rtype" != "bridge" ] && relay_is_listed $i; then
            _add_target "Relay $i ORPort $(get_container_orport $i)" - 0 listed
        else
            _add_target "Relay $i ORPort $(get_container_orport $i)" "$_PUBLIC_IP" "$(get_container_orport $i)"
            [ "$rtype" != "bridge" ] || _add_target "Relay $i obfs4 port $(get_container_ptport $i)" "$_PUBLIC_IP" "$(get_container_ptport $i)"
        fi
    done
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        if is_webtunnel_running; then
            _add_target "WebTunnel ${WEBTUNNEL_DOMAIN}:443" "$WEBTUNNEL_DOMAIN" 443
        else
            _add_target "WebTunnel" - 0 stopped
        fi
    fi
    if [ "$MTPROXY_ENABLED" = "true" ]; then
        if is_mtproxy_running; then
            _add_target "MTProxy port ${MTPROXY_PORT}" "$_PUBLIC_IP" "$MTPROXY_PORT"
        else
            _add_target "MTProxy" - 0 stopped
        fi
    fi
    if [ ${#labels[@]} -eq 0 ]; then
        log_info "Nothing to test: Snowflake and Unbounded do not need open ports."
        return 0
    fi

    if printf '%s\n' "${targets[@]}" | grep -qv '^- '; then
        ensure_image "$BRIDGE_IMAGE" || return 2
        log_info "This connects to your server through the Tor network, from other places in the world."
        log_info "A few Tor exit relays see its address and ports, like those of any visitor."
        local answer=""
        if { : < /dev/tty; } 2>/dev/null; then
            read -p "  Start the test? It takes up to two minutes. [Y/n] " answer < /dev/tty || true
        fi
        [[ ! "$answer" =~ ^[Nn]$ ]] || { log_info "Cancelled."; return 2; }
        docker rm -f torware-reach >/dev/null 2>&1 || true
        # It ends by itself, even if this script is interrupted
        if ! docker run -d --rm --name torware-reach --memory 256m --entrypoint timeout "$BRIDGE_IMAGE" 300 \
            tor -f /nonexistent --ignore-missing-torrc --defaults-torrc /nonexistent --SocksPort 127.0.0.1:9050 \
            --SocksTimeout 45 --DataDirectory /tmp/tor --Log "notice stdout" >/dev/null; then
            log_error "Could not start the test."
            return 2
        fi
        for try in $(seq 1 60); do
            docker logs torware-reach 2>&1 | grep -q 'Bootstrapped 100%' && break
            sleep 1
        done
        # The last target is one that always works: it shows whether the test itself does
        while read -r code; do codes+=("$code"); done < <(printf '%s\n' "${targets[@]}" "www.torproject.org 443" | grep -v '^- ' | probe_through_tor)
        docker rm -f torware-reach >/dev/null 2>&1 || true
        if [ ${#codes[@]} -eq 0 ] || { [ "${codes[${#codes[@]}-1]}" != "0" ] && [[ " ${codes[*]} " != *" 0 "* ]]; }; then
            log_error "The test did not work: this server could not use the Tor network just now. Try again later."
            return 2
        fi
    fi

    echo ""
    echo -e "  ${BOLD}Can people reach this server?${NC}"
    for i in "${!labels[@]}"; do
        reason=""
        case "${notes[$i]}" in
            listed) code=0; reason=" (Tor lists this relay as running)" ;;
            stopped) code=stopped ;;
            *) code="${codes[$n]:-x}"; n=$((n + 1)) ;;
        esac
        case "$code" in
            0) echo -e "    ${GREEN}✓ YES${NC}  ${labels[$i]}${reason}"; continue ;;
            stopped) echo -e "    ${RED}✗ NO${NC}   ${labels[$i]}: the container is stopped (torware start)" ;;
            5) echo -e "    ${RED}✗ NO${NC}   ${labels[$i]}: connection refused" ;;
            *) echo -e "    ${RED}✗ NO${NC}   ${labels[$i]}: no answer" ;;
        esac
        rc=1
    done
    if [ "$WEBTUNNEL_ENABLED" = "true" ] && is_webtunnel_running && ! reason=$(check_webtunnel_web); then
        echo -e "    ${YELLOW}⚠ WebTunnel: ${reason}${NC}"
        rc=1
    fi
    echo ""
    if [ "$rc" -eq 0 ]; then
        log_success "Everything can be reached from the internet."
    else
        echo -e "  ${BOLD}What to do:${NC} open the TCP ports marked NO"
        echo -e "    • in the firewall of this server (ufw, firewalld),"
        echo -e "    • in the control panel of your hosting provider, if it has a firewall,"
        echo -e "    • in your router (port forwarding), if this server is at home."
        echo -e "  ${DIM}If your internet provider shares one IP between customers (CGNAT), no port can${NC}"
        echo -e "  ${DIM}be opened. Snowflake and Unbounded work without open ports.${NC}"
    fi
    echo ""
    return $rc
}

#═══════════════════════════════════════════════════════════════════════
# MTProxy (Telegram) Management
#═══════════════════════════════════════════════════════════════════════

set_mtproxy_port() {
    local port="$1" user
    if ! validate_port "$port"; then
        log_warn "Invalid port: ${port} (use 1-65535)"
        return 1
    fi
    if user=$(torware_port_user "$port"); then
        log_warn "Port ${port} is already used by ${user}"
        return 1
    fi
    [ "$port" = "$MTPROXY_PORT" ] || ! port_in_use "$port" || log_warn "Port ${port} is in use by another program. Stop it, or choose another port later."
    MTPROXY_PORT="$port"
}

set_mtproxy_domain() {
    # Accept a pasted URL
    local d="${1#http://}"
    d="${d#https://}"
    d="${d%%/*}"
    if ! valid_domain "$d"; then
        log_warn "Invalid domain: ${1:-(empty)}"
        return 1
    fi
    MTPROXY_DOMAIN="${d,,}"
}

generate_mtproxy_secret() {
    local domain="${1:-$MTPROXY_DOMAIN}"
    domain="${domain:-cloudflare.com}"
    # Generate secret using mtg container
    docker run --rm "$MTPROXY_IMAGE" generate-secret --hex "$domain" 2>/dev/null | tr -d '[:space:]'
}

# A FakeTLS secret is "ee" + 16 random bytes + the domain in hex
mtproxy_secret_domain() {
    [[ "$MTPROXY_SECRET" =~ ^ee[0-9a-fA-F]{32}(([0-9a-fA-F]{2})+)$ ]] || return 1
    printf "$(printf '%s' "${BASH_REMATCH[1]}" | sed 's/../\\x&/g')"
}

get_mtproxy_link() {
    local server_ip="${1:-$(get_public_ip)}"
    [ -n "$server_ip" ] || return 1
    local port="${MTPROXY_PORT:-8443}"
    local secret="$MTPROXY_SECRET"

    if [ -z "$secret" ]; then
        return 1
    fi

    echo "tg://proxy?server=${server_ip}&port=${port}&secret=${secret}"
}

get_mtproxy_link_https() {
    local server_ip="${1:-$(get_public_ip)}"
    [ -n "$server_ip" ] || return 1
    local port="${MTPROXY_PORT:-8443}"
    local secret="$MTPROXY_SECRET"

    if [ -z "$secret" ]; then
        return 1
    fi

    echo "https://t.me/proxy?server=${server_ip}&port=${port}&secret=${secret}"
}

show_mtproxy_qr() {
    local link
    link=$(get_mtproxy_link_https "$1")
    if [ -z "$link" ]; then
        log_error "No link: MTProxy has no secret yet, or the public IP of this server is unknown"
        return 1
    fi

    # Generate QR code using Unicode block characters
    # Check if qrencode is available
    if command -v qrencode &>/dev/null; then
        echo ""
        echo -e "${BOLD}Scan this QR code in Telegram:${NC}"
        echo ""
        printf '%s' "$link" | qrencode -t ANSIUTF8
    else
        # Fallback: try using Docker with qrencode image (pass link via env var for safety)
        if docker run --rm -e "QR_LINK=$link" alpine:latest sh -c 'apk add --no-cache libqrencode-tools >/dev/null 2>&1 && qrencode -t ANSIUTF8 "$QR_LINK"' 2>/dev/null; then
            :
        else
            # Final fallback: just show the link
            echo ""
            echo -e "${YELLOW}QR code generation not available (install qrencode for QR support)${NC}"
            echo -e "${DIM}Install with: apt install qrencode${NC}"
        fi
    fi
    echo ""
    echo -e "${BOLD}Or share this link:${NC}"
    echo -e "${CYAN}$link${NC}"
    echo ""
}

is_mtproxy_running() {
    container_running "$MTPROXY_CONTAINER"
}

run_mtproxy_container() {
    if [ "$MTPROXY_ENABLED" != "true" ]; then
        return 0
    fi

    local cname="$MTPROXY_CONTAINER"
    local port="${MTPROXY_PORT:-8443}"
    local metrics_port="${MTPROXY_METRICS_PORT:-3129}"
    local cpus="${MTPROXY_CPUS:-0.5}"
    local memory="${MTPROXY_MEMORY:-128m}"
    local secret="$MTPROXY_SECRET"
    local concurrency="${MTPROXY_CONCURRENCY:-8192}"
    local blocklist_countries="${MTPROXY_BLOCKLIST_COUNTRIES:-}"

    # Pull image if not present (needed for secret generation)
    ensure_image "$MTPROXY_IMAGE" || return 1

    # Check new ports before the working container is touched. Its own ports are in use, of course.
    local p own_ports=""
    container_running "$cname" && own_ports=$(sed -n 's/^bind-to = ".*:\([0-9]*\)"$/ \1 /p' "$INSTALL_DIR/mtproxy/config.toml" 2>/dev/null | tr -d '\n')
    for p in "$port" "$metrics_port"; do
        if [[ "$own_ports" != *" $p "* ]] && port_in_use "$p"; then
            log_error "Port ${p} is already in use. Change MTProxy port in settings."
            return 1
        fi
    done

    # The domain is part of the secret, so a new domain needs a new secret
    local secret_domain
    if secret_domain=$(mtproxy_secret_domain) && [ "$secret_domain" != "$MTPROXY_DOMAIN" ]; then
        log_warn "FakeTLS domain changed from ${secret_domain} to ${MTPROXY_DOMAIN}. Old proxy links stop working; share the new one."
        secret=""
    fi

    # Generate secret if not set (requires image to be present)
    if [ -z "$secret" ]; then
        log_info "Generating MTProxy secret..."
        secret=$(generate_mtproxy_secret)
        if [ -z "$secret" ]; then
            log_error "Failed to generate MTProxy secret (domain: ${MTPROXY_DOMAIN})"
            return 1
        fi
        MTPROXY_SECRET="$secret"
        save_settings || return 1
    fi

    # Create config directory
    local config_dir="$INSTALL_DIR/mtproxy"
    mkdir -p "$config_dir"

    # Build blocklist URLs from country codes
    # Uses ipdeny.com country CIDR lists (reliable, updated daily)
    local blocklist_urls=""
    if [ -n "$blocklist_countries" ]; then
        for cc in $(echo "$blocklist_countries" | tr ',' ' ' | tr '[:upper:]' '[:lower:]'); do
            # Validate country code: must be exactly 2 lowercase letters
            if [[ "$cc" =~ ^[a-z]{2}$ ]]; then
                blocklist_urls+="  \"https://www.ipdeny.com/ipblocks/data/aggregated/${cc}-aggregated.zone\","$'\n'
            fi
        done
    fi

    # Generate TOML config (uses actual ports since we use host networking)
    # The secret is in it, so only root may read it
    # (Docker makes a folder with this name if the file was missing)
    [ ! -d "$config_dir/config.toml" ] || rmdir "$config_dir/config.toml" 2>/dev/null
    rm -f "$config_dir/config.toml"
    ( umask 077; : > "$config_dir/config.toml" )
    cat > "$config_dir/config.toml" << EOF
# MTProxy configuration - generated by Torware
secret = "$secret"
bind-to = "0.0.0.0:${port}"
concurrency = $concurrency

[stats.prometheus]
enabled = true
bind-to = "127.0.0.1:${metrics_port}"

[defense.anti-replay]
enabled = true
max-size = "1mib"
error-rate = 0.001
EOF

    # Add blocklist if countries specified
    if [ -n "$blocklist_urls" ]; then
        cat >> "$config_dir/config.toml" << EOF

[defense.blocklist]
enabled = true
download-concurrency = 2
update-each = "24h"
urls = [
$blocklist_urls]
EOF
        log_info "Geo-blocking enabled for: $blocklist_countries"
    fi

    # Remove existing container
    docker rm -f "$cname" >/dev/null 2>&1 || true

    # Check if ports are available
    for p in "$port" "$metrics_port"; do
        if port_in_use "$p"; then
            log_error "Port ${p} is already in use. Change MTProxy port in settings."
            return 1
        fi
    done

    log_info "Starting MTProxy container..."
    if ! docker run -d \
        --name "$cname" \
        --restart unless-stopped \
        --network host \
        --label "torware.config=$(container_config_id mtproxy)" \
        --log-opt max-size=10m \
        --log-opt max-file=3 \
        --cpus "$(clamp_cpus "$cpus")" \
        --memory "$memory" \
        --memory-swap "$memory" \
        -v "${config_dir}/config.toml:/config.toml:ro" \
        "$MTPROXY_IMAGE" run /config.toml >/dev/null; then
        log_error "Failed to start MTProxy"
        return 1
    fi
    # A bad config makes it exit at once, and Docker would restart it for ever
    sleep 2
    if [ "$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$cname" 2>/dev/null)" != "running 0" ]; then
        log_error "MTProxy does not stay up. Its last messages:"
        docker logs --tail 5 "$cname" 2>&1
        docker stop -t 5 "$cname" >/dev/null 2>&1
        return 1
    fi
    log_success "MTProxy started on port $port (FakeTLS: ${MTPROXY_DOMAIN}, max connections: $concurrency)"
    # Send Telegram notification with link and QR code (async, don't block startup)
    telegram_notify_mtproxy_started &>/dev/null &
}

stop_mtproxy_container() {
    [ "$MTPROXY_ENABLED" = "true" ] || return 0
    stop_container "$MTPROXY_CONTAINER"
}

start_mtproxy_container() {
    [ "$MTPROXY_ENABLED" = "true" ] || return 0
    start_existing_container "$MTPROXY_CONTAINER" mtproxy || run_mtproxy_container
}

restart_mtproxy_container() {
    run_mtproxy_container
}

get_mtproxy_stats() {
    # Returns: "traffic_in traffic_out"
    # Uses prometheus metrics (works with host networking)
    if ! is_mtproxy_running; then
        echo "0 0"
        return
    fi

    local metrics_port="${MTPROXY_METRICS_PORT:-3129}"

    # mtg serves prometheus metrics at "/" by default (not "/metrics")
    local metrics
    metrics=$(curl -s --max-time 2 "http://127.0.0.1:${metrics_port}/" 2>/dev/null)

    if [ -n "$metrics" ]; then
        # Parse Prometheus metrics - mtg uses prefix "mtg_" by default:
        # - mtg_telegram_traffic{direction="to_client"} = bytes downloaded (to user)
        # - mtg_telegram_traffic{direction="from_client"} = bytes uploaded (from user)
        local traffic_in traffic_out
        traffic_in=$(echo "$metrics" | awk '/^mtg_telegram_traffic\{.*direction="to_client"/ {sum+=$NF} END {printf "%.0f", sum}' 2>/dev/null)
        traffic_out=$(echo "$metrics" | awk '/^mtg_telegram_traffic\{.*direction="from_client"/ {sum+=$NF} END {printf "%.0f", sum}' 2>/dev/null)
        echo "${traffic_in:-0} ${traffic_out:-0}"
        return
    fi

    # Fallback: return zeros (docker stats doesn't work with host networking)
    echo "0 0"
    return 1
}

#═══════════════════════════════════════════════════════════════════════
# Status Display
#═══════════════════════════════════════════════════════════════════════

# Seconds a container has been running (0 if unknown)
get_container_uptime_secs() {
    local started_at start_epoch
    started_at=$(docker inspect --format '{{.State.StartedAt}}' "$1" 2>/dev/null)
    [ -n "$started_at" ] || { echo 0; return; }
    # The time is UTC: keep the Z, or it is read as local time. BusyBox and BSD
    # need the short form.
    start_epoch=$(date -u -d "$started_at" +%s 2>/dev/null \
        || date -u -d "$(echo "${started_at%%.*}" | tr T ' ')" +%s 2>/dev/null \
        || date -juf "%Y-%m-%dT%H:%M:%S" "${started_at%%.*}" +%s 2>/dev/null || echo 0)
    [[ "$start_epoch" =~ ^[0-9]+$ ]] && [ "$start_epoch" -gt 0 ] || { echo 0; return; }
    start_epoch=$(( $(date +%s) - start_epoch ))
    [ "$start_epoch" -ge 0 ] && echo "$start_epoch" || echo 0
}

no_relay_text() {
    [ "$WEBTUNNEL_ENABLED" = "true" ] && echo "WebTunnel bridge" || echo "Proxies only (no Tor relay)"
}

show_status() {
    load_settings || return 1
    local count=${CONTAINER_COUNT:-1}

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              🧅 TORWARE STATUS                              ${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""

    if [ "$count" -eq 0 ]; then
        echo -e "  ${BOLD}Mode:${NC}        ${GREEN}$(no_relay_text)${NC}"
    else
        echo -e "  ${BOLD}Default Type:${NC} ${GREEN}${RELAY_TYPE}${NC}"
        echo -e "  ${BOLD}Nickname:${NC}    ${GREEN}${NICKNAME}${NC}"
    fi

    if [ "$count" -eq 0 ]; then
        :
    elif [ "$BANDWIDTH" = "-1" ]; then
        echo -e "  ${BOLD}Bandwidth:${NC}   ${GREEN}Unlimited${NC}"
    else
        echo -e "  ${BOLD}Bandwidth:${NC}   ${GREEN}${BANDWIDTH} Mbps${NC}"
    fi
    echo ""

    local total_read=0
    local total_written=0
    local total_circuits=0
    local total_conns=0
    local running=0

    for i in $(seq 1 $count); do
        local cname=$(get_container_name $i)
        local orport=$(get_container_orport $i)
        local controlport=$(get_container_controlport $i)

        local status="STOPPED"
        local status_color="${RED}"
        if container_running "$cname"; then
            status="RUNNING"
            status_color="${GREEN}"
            running=$((running + 1))

            local uptime_str
            uptime_str=$(format_duration "$(get_container_uptime_secs "$cname")")

            # Get traffic
            local traffic
            traffic=$(get_tor_traffic $i)
            local rb=$(echo "$traffic" | awk '{print $1}')
            local wb=$(echo "$traffic" | awk '{print $2}')
            rb=${rb:-0}; wb=${wb:-0}
            total_read=$((total_read + rb))
            total_written=$((total_written + wb))

            # Get circuits
            local circuits=$(get_tor_circuits $i)
            circuits=${circuits//[^0-9]/}; circuits=${circuits:-0}
            total_circuits=$((total_circuits + circuits))

            # Get connections
            local conns=$(get_tor_connections $i)
            conns=${conns//[^0-9]/}; conns=${conns:-0}
            total_conns=$((total_conns + conns))

            local c_rtype=$(get_container_relay_type $i)
            echo -e "  ${BOLD}Container ${i} [${c_rtype}]:${NC} ${status_color}${status}${NC} (up ${uptime_str:-unknown})"
            echo -e "    ORPort: ${orport} | ControlPort: ${controlport}"
            echo -e "    Traffic: ↓ $(format_bytes $rb)  ↑ $(format_bytes $wb)"
            echo -e "    Circuits: ${circuits} | Connections: ${conns}"

            # Show fingerprint
            local fp=$(get_tor_fingerprint $i)
            if [ -n "$fp" ]; then
                echo -e "    Fingerprint: ${DIM}${fp}${NC}"
            fi

            # Show bridge line for bridges
            if [ "$c_rtype" = "bridge" ]; then
                local bl=$(get_bridge_line $i)
                if [ -n "$bl" ]; then
                    # Whole, or it is useless when copied
                    echo -e "    Bridge Line: ${DIM}${bl}${NC}"
                fi
            fi
        else
            echo -e "  ${BOLD}Container ${i}:${NC} ${status_color}${status}${NC}"
        fi
        echo ""
    done

    # Snowflake status
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        echo -e "  ${BOLD}Snowflake Proxy:${NC}"
        if is_snowflake_running; then
            local sf_stats=$(get_snowflake_stats 2>/dev/null)
            local sf_conns=$(echo "$sf_stats" | awk '{print $1}')
            local sf_in=$(echo "$sf_stats" | awk '{print $2}')
            local sf_out=$(echo "$sf_stats" | awk '{print $3}')
            echo -e "    Status: ${GREEN}RUNNING${NC} ($(count_snowflake_running) of ${SNOWFLAKE_COUNT:-1} instance(s))"
            echo -e "    Connections: ${sf_conns:-0}  Traffic: ↓ $(format_bytes ${sf_in:-0})  ↑ $(format_bytes ${sf_out:-0})"
        else
            echo -e "    Status: ${RED}STOPPED${NC}"
        fi
        echo ""
    fi

    # Unbounded status
    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
        echo -e "  ${BOLD}Unbounded Proxy (Lantern):${NC}"
        if is_unbounded_running; then
            local ub_stats=$(get_unbounded_stats 2>/dev/null)
            local ub_live=$(echo "$ub_stats" | awk '{print $1}')
            local ub_total=$(echo "$ub_stats" | awk '{print $2}')
            echo -e "    Status: ${GREEN}RUNNING${NC}"
            echo -e "    Live connections: ${ub_live:-0}  |  All-time: ${ub_total:-0}"
        else
            echo -e "    Status: ${RED}STOPPED${NC}"
        fi
        echo ""
    fi

    # WebTunnel status
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        echo -e "  ${BOLD}WebTunnel Bridge:${NC}"
        show_webtunnel_status
        local wt_line=$(get_webtunnel_line)
        [ -z "$wt_line" ] || echo -e "    Bridge Line: ${DIM}${wt_line}${NC}"
        echo ""
    fi

    # MTProxy status
    if [ "$MTPROXY_ENABLED" = "true" ]; then
        echo -e "  ${BOLD}MTProxy (Telegram):${NC}"
        if is_mtproxy_running; then
            local mtp_stats=$(get_mtproxy_stats 2>/dev/null)
            local mtp_in=$(echo "$mtp_stats" | awk '{print $1}')
            local mtp_out=$(echo "$mtp_stats" | awk '{print $2}')
            echo -e "    Status: ${GREEN}RUNNING${NC}"
            echo -e "    Traffic: ↓ $(format_bytes ${mtp_in:-0})  ↑ $(format_bytes ${mtp_out:-0})"
            echo -e "    Port: ${MTPROXY_PORT}  |  Domain: ${MTPROXY_DOMAIN}"
        else
            echo -e "    Status: ${RED}STOPPED${NC}"
        fi
        echo ""
    fi

    # Include snowflake in totals
    local total_containers=$count
    local total_running=$running
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        total_containers=$((total_containers + ${SNOWFLAKE_COUNT:-1}))
        if is_snowflake_running; then
            total_running=$((total_running + $(count_snowflake_running)))
            local sf_stats=$(get_snowflake_stats 2>/dev/null)
            local sf_in=$(echo "$sf_stats" | awk '{print $2}')
            local sf_out=$(echo "$sf_stats" | awk '{print $3}')
            total_read=$((total_read + ${sf_in:-0}))
            total_written=$((total_written + ${sf_out:-0}))
        fi
    fi
    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
        total_containers=$((total_containers + 1))
        if is_unbounded_running; then
            total_running=$((total_running + 1))
        fi
    fi
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        total_containers=$((total_containers + 1))
        local wt_run wt_in wt_out wt_circ wt_conn
        read -r wt_run wt_in wt_out wt_circ wt_conn _ <<< "$(get_relay_sample webtunnel)"
        total_running=$((total_running + wt_run))
        total_read=$((total_read + wt_in))
        total_written=$((total_written + wt_out))
        total_circuits=$((total_circuits + wt_circ))
        total_conns=$((total_conns + wt_conn))
    fi
    if [ "$MTPROXY_ENABLED" = "true" ]; then
        total_containers=$((total_containers + 1))
        if is_mtproxy_running; then
            total_running=$((total_running + 1))
            local mtp_stats=$(get_mtproxy_stats 2>/dev/null)
            local mtp_in=$(echo "$mtp_stats" | awk '{print $1}')
            local mtp_out=$(echo "$mtp_stats" | awk '{print $2}')
            total_read=$((total_read + ${mtp_in:-0}))
            total_written=$((total_written + ${mtp_out:-0}))
        fi
    fi

    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo -e "  ${BOLD}Totals:${NC}"
    echo -e "    Containers: ${GREEN}${total_running}${NC}/${total_containers} running"
    echo -e "    Traffic:    ↓ $(format_bytes $total_read)  ↑ $(format_bytes $total_written)"
    echo -e "    Circuits:   ${total_circuits}"
    echo -e "    Connections: ${total_conns}"
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo ""
}

#═══════════════════════════════════════════════════════════════════════
# Backup & Restore
#═══════════════════════════════════════════════════════════════════════

backup_keys() {
    load_settings || return 1
    local i fp backup_file rc=0

    if [ -z "$(relay_ids)" ]; then
        log_info "Proxy-only mode: there are no relay keys to back up."
        return 0
    fi

    ensure_image alpine:latest || return 1
    for i in $(relay_ids); do
        if ! docker volume inspect "$(get_volume_name $i)" &>/dev/null; then
            log_warn "$(relay_label $i): Volume $(get_volume_name $i) does not exist"
            rc=1
        elif backup_file=$(backup_relay_volume $i); then
            log_success "$(relay_label $i) backed up: $backup_file"
            fp=$(get_tor_fingerprint $i)
            [ -n "$fp" ] && echo -e "    Fingerprint: ${DIM}${fp}${NC}"
        else
            log_warn "$(relay_label $i): No key data found to backup"
            rc=1
        fi
    done

    # Keep the 10 newest backups of the current identity of each relay. A backup of
    # another identity may be the only copy of it: never delete these.
    local old_backups f n
    for i in $(relay_ids); do
        fp=$(get_tor_fingerprint $i)
        [ -n "$fp" ] || continue
        old_backups=() n=0
        while IFS= read -r f; do
            [ "$(tar -xzOf "$f" fingerprint 2>/dev/null | awk '{print $2; exit}')" = "$fp" ] || continue
            n=$((n + 1))
            [ "$n" -le 10 ] || old_backups+=("$f")
        done < <(find "$BACKUP_DIR" -maxdepth 1 -name "$(backup_prefix $i)_*.tar.gz" 2>/dev/null | sort -r)
        if [ ${#old_backups[@]} -gt 0 ]; then
            rm -f "${old_backups[@]}"
            log_info "Rotated old backups of $(relay_label $i) (keeping 10 most recent)"
        fi
    done
    return $rc
}

# Check that a file is a backup this relay can use
check_backup_file() {
    local file="$1" idx="$2" list kind="relay" want="relay"
    # Validate the name (it ends up in a command inside a container)
    if [[ ! "$(basename "$file")" =~ ^tor_keys_(relay[0-9]+|webtunnel)_[0-9]+_[0-9]+\.tar\.gz$ ]]; then
        log_error "Invalid backup filename: $(basename "$file")"
        return 1
    fi
    if ! list=$(tar -tzf "$file" 2>/dev/null) || ! grep -qx 'keys/secret_id_key' <<< "$list"; then
        log_error "Backup is damaged or has no relay key in it: $(basename "$file")"
        return 1
    fi
    if [ "$idx" = "webtunnel" ]; then
        [ "$WEBTUNNEL_ENABLED" = "true" ] && return 0
        log_error "This backup is for a WebTunnel bridge. Enable WebTunnel in the menu first."
        return 1
    fi
    if [ "$idx" -gt "${CONTAINER_COUNT:-1}" ]; then
        log_error "This backup is for relay $idx, but only ${CONTAINER_COUNT:-1} relay(s) are configured. Add the relay first."
        return 1
    fi
    grep -q '^pt_state' <<< "$list" && kind="bridge"
    [ "$(get_container_relay_type "$idx")" = "bridge" ] && want="bridge"
    if [ "$kind" != "$want" ]; then
        log_error "This backup is of a ${kind}, but relay $idx is set up as a $(get_container_relay_type "$idx")."
        log_error "Using it would link a secret bridge to a public relay. Change the type of relay $idx first."
        return 1
    fi
}

# Put the identity from a backup into a relay's volume. The current one is only
# replaced after the backup has been unpacked completely.
restore_relay_volume() {
    local file="$1" idx="$2"
    local vname
    vname=$(get_volume_name "$idx")
    docker volume create "$vname" >/dev/null 2>&1 || true
    docker run --rm -i -v "${vname}:/data" alpine sh -c '
        rm -rf /data/.restore && mkdir /data/.restore && cd /data/.restore \
            && tar -xzf - && [ -f keys/secret_id_key ] || { rm -rf /data/.restore; exit 1; }
        cd /data
        rm -rf keys fingerprint fingerprint-ed25519 pt_state state webtunnel-url
        for f in keys fingerprint fingerprint-ed25519 pt_state state webtunnel-url; do
            [ ! -e ".restore/$f" ] || mv ".restore/$f" "$f" || exit 1
        done
        rm -rf .restore' < "$file" >/dev/null 2>&1 || return 1
    clear_relay_cache "$idx"
    if [ "$idx" = "webtunnel" ]; then
        # The secret path is part of the bridge line. With another domain the old line is lost anyway.
        local url
        url=$(tar -xzOf "$file" webtunnel-url 2>/dev/null)
        if [[ "$url" =~ ^https://([^/]+)/([A-Za-z0-9_-]{8,64})$ ]] && [ "${BASH_REMATCH[1]}" = "$WEBTUNNEL_DOMAIN" ]; then
            WEBTUNNEL_PATH="${BASH_REMATCH[2]}"
        else
            log_warn "The backup was made with another domain. Share the new bridge line with your users."
        fi
    fi
}

restore_keys() {
    load_settings || return 1

    local backups=() f
    while IFS= read -r -d '' f; do
        backups+=("$f")
    done < <(find "$BACKUP_DIR" -maxdepth 1 -name 'tor_keys_*.tar.gz' -print0 2>/dev/null | sort -z -r)

    if [ ${#backups[@]} -eq 0 ]; then
        log_warn "No backup files found in $BACKUP_DIR."
        return 1
    fi

    echo ""
    echo -e "${CYAN}  Available Backups:${NC}"
    echo ""
    local idx=1 backup choice="" confirm=""
    for backup in "${backups[@]}"; do
        echo -e "    ${GREEN}${idx}.${NC} $(basename "$backup")"
        idx=$((idx + 1))
    done
    echo ""

    read -p "  Select backup number (or 'q' to cancel): " choice < /dev/tty || true

    if [ "$choice" = "q" ] || [ -z "$choice" ]; then
        return 0
    fi

    if ! [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$choice" -gt ${#backups[@]} ]; then
        log_error "Invalid selection."
        return 1
    fi

    # The file name says which relay this backup is for
    local selected="${backups[$((choice - 1))]}"
    local target_relay=1
    [[ "$(basename "$selected")" =~ relay([0-9]+) ]] && target_relay="${BASH_REMATCH[1]}"
    [[ "$(basename "$selected")" != tor_keys_webtunnel_* ]] || target_relay="webtunnel"
    check_backup_file "$selected" "$target_relay" || return 1

    echo ""
    echo -e "  This replaces the current identity of: $(relay_label $target_relay). The current one is backed up first."
    read -p "  Restore to $(get_container_name $target_relay)? [y/N] " confirm < /dev/tty || true
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0

    local vname=$(get_volume_name $target_relay)
    stop_container "$(get_container_name $target_relay)" 35 || return 1

    if [ -n "$(get_volume_kind "$vname")" ]; then
        local saved
        if ! saved=$(backup_relay_volume "$target_relay"); then
            log_error "Could not back up the current identity. Nothing was changed."
            run_relay_container $target_relay
            return 1
        fi
        log_info "Current identity saved: $saved"
    fi

    if restore_relay_volume "$selected" "$target_relay"; then
        log_success "Keys restored: $(relay_label $target_relay)"
        # The path of a WebTunnel bridge comes back with its keys
        [ "$target_relay" != "webtunnel" ] || save_settings || return 1
        run_relay_container $target_relay || return 1
        apply_relay_family
        return 0
    fi
    log_error "Failed to restore keys"
    run_relay_container $target_relay
    return 1
}

check_and_offer_backup_restore() {
    # On a reinstall the volumes still hold the identity: nothing to restore
    local i latest candidate restore_choice files=() relays=()
    [ -d "$BACKUP_DIR" ] || return 0
    for i in $(relay_ids); do
        # The newest one that fits this relay
        latest=""
        while IFS= read -r candidate; do
            check_backup_file "$candidate" "$i" >/dev/null 2>&1 && latest="$candidate" && break
        done < <(find "$BACKUP_DIR" -maxdepth 1 -name "$(backup_prefix $i)_*.tar.gz" 2>/dev/null | sort -r)
        [ -n "$latest" ] || continue
        ensure_image alpine:latest || return 1
        [ -z "$(get_volume_kind "$(get_volume_name $i)")" ] || continue
        files+=("$latest")
        relays+=("$i")
    done
    [ ${#files[@]} -gt 0 ] || return 0

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}  📁 PREVIOUS RELAY IDENTITY BACKUP FOUND${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  A backup of your relay identity keys was found:"
    for i in "${!files[@]}"; do
        echo -e "    ${YELLOW}$(relay_label ${relays[$i]}):${NC} $(basename "${files[$i]}")"
    done
    echo ""
    echo -e "  Restoring will:"
    echo -e "    • Preserve your relay's identity on the Tor network"
    echo -e "    • Maintain your relay's reputation and consensus weight"
    echo -e "    • Keep the same fingerprint and bridge line"
    echo ""
    echo -e "  ${YELLOW}Note:${NC} If you don't restore, a new identity will be generated."
    echo ""

    while true; do
        restore_choice=""
        read -p "  Restore your previous relay identity? (y/n): " restore_choice < /dev/tty || {
            echo ""
            log_info "No answer: not restoring. You can do it later with: torware restore"
            return 0
        }
        if [[ "$restore_choice" =~ ^[Yy]$ ]]; then
            echo ""
            for i in "${!files[@]}"; do
                if restore_relay_volume "${files[$i]}" "${relays[$i]}"; then
                    log_success "$(relay_label ${relays[$i]}): identity restored"
                else
                    log_error "$(relay_label ${relays[$i]}): could not restore. It starts with a new identity."
                fi
            done
            return 0
        elif [[ "$restore_choice" =~ ^[Nn]$ ]]; then
            echo ""
            log_info "Skipping restore. A new relay identity will be generated."
            return 0
        fi
        echo "  Please enter y or n."
    done
}

#═══════════════════════════════════════════════════════════════════════
# Auto-Start Services
#═══════════════════════════════════════════════════════════════════════

setup_autostart() {
    log_info "Setting up auto-start on boot..."

    if has_systemd; then
        # Wants, not Requires: a Docker restart or upgrade must not leave Torware stopped
        cat > /etc/systemd/system/torware.service << EOF
[Unit]
Description=Torware Service
Wants=docker.service network-online.target
After=docker.service network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=900
TimeoutStopSec=300
ExecStart=/usr/local/bin/torware start
ExecStop=/usr/local/bin/torware stop

[Install]
WantedBy=multi-user.target
EOF

        systemctl daemon-reload 2>/dev/null || true
        systemctl enable torware.service 2>/dev/null || true
        if systemctl start --no-block torware.service 2>/dev/null; then
            log_success "Systemd service created, enabled, and started"
        else
            log_warn "Systemd service created, but it did not start. See: systemctl status torware"
        fi

    elif command -v rc-update &>/dev/null; then
        cat > /etc/init.d/torware << 'EOF'
#!/sbin/openrc-run

name="torware"
description="Torware Service"
depend() {
    need docker
    after network
}
start() {
    ebegin "Starting Torware"
    /usr/local/bin/torware start
    eend $?
}
stop() {
    ebegin "Stopping Torware"
    /usr/local/bin/torware stop
    eend $?
}
status() {
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qE '^(torware|snowflake-proxy|unbounded-proxy|mtproxy)'; then
        einfo "Torware is running"
        return 0
    else
        einfo "Torware is stopped"
        return 3
    fi
}
EOF
        chmod +x /etc/init.d/torware
        rc-update add torware default 2>/dev/null || true
        log_success "OpenRC service created and enabled"

    elif [ -d /etc/init.d ]; then
        cat > /etc/init.d/torware << 'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          torware
# Required-Start:    docker
# Required-Stop:     docker
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Torware Service
### END INIT INFO

case "$1" in
    start)
        /usr/local/bin/torware start
        ;;
    stop)
        /usr/local/bin/torware stop
        ;;
    restart)
        /usr/local/bin/torware restart
        ;;
    status)
        docker ps --format '{{.Names}}' | grep -qE '^(torware|snowflake-proxy|unbounded-proxy|mtproxy)' && echo "Running" || echo "Stopped"
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}"
        exit 1
        ;;
esac
EOF
        chmod +x /etc/init.d/torware
        if command -v update-rc.d &>/dev/null; then
            update-rc.d torware defaults 2>/dev/null || true
        elif command -v chkconfig &>/dev/null; then
            chkconfig torware on 2>/dev/null || true
        fi
        log_success "SysVinit service created and enabled"

    else
        log_warn "Could not set up auto-start. Docker's restart policy will handle restarts."
    fi
}

#═══════════════════════════════════════════════════════════════════════
# Doctor - Comprehensive Diagnostics
#═══════════════════════════════════════════════════════════════════════

run_doctor() {
    load_settings || true
    local issues=0
    local warnings=0

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              🩺 TORWARE DOCTOR                               ${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${BOLD}Running comprehensive diagnostics...${NC}"
    echo ""

    # 1. System Requirements
    echo -e "  ${BOLD}[System Requirements]${NC}"

    # Check disk space
    echo -n "    Disk space:           "
    local free_space=$(df -Pk "$INSTALL_DIR" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}')
    [ -n "$free_space" ] || free_space=$(df -Pk / 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}')
    if [ "${free_space:-0}" -ge 5 ] 2>/dev/null; then
        echo -e "${GREEN}OK${NC} (${free_space}GB free)"
    elif [ "${free_space:-0}" -ge 2 ] 2>/dev/null; then
        echo -e "${YELLOW}LOW${NC} (${free_space}GB free - recommend 5GB+)"
        warnings=$((warnings + 1))
    else
        echo -e "${RED}CRITICAL${NC} (${free_space:-?}GB free)"
        issues=$((issues + 1))
    fi

    # Check RAM
    echo -n "    Available RAM:        "
    local free_ram=$(awk '/^MemAvailable:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
    if [ "${free_ram:-0}" -ge 512 ] 2>/dev/null; then
        echo -e "${GREEN}OK${NC} (${free_ram}MB available)"
    elif [ "${free_ram:-0}" -ge 256 ] 2>/dev/null; then
        echo -e "${YELLOW}LOW${NC} (${free_ram}MB available)"
        warnings=$((warnings + 1))
    else
        echo -e "${RED}CRITICAL${NC} (${free_ram:-?}MB available)"
        issues=$((issues + 1))
    fi

    # Check CPU load
    echo -n "    CPU load:             "
    local load=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
    local cores=$(get_cpu_cores)
    local load_pct=$(awk "BEGIN {printf \"%.0f\", ($load / $cores) * 100}" 2>/dev/null || echo "?")
    if [ "${load_pct:-100}" -le 80 ] 2>/dev/null; then
        echo -e "${GREEN}OK${NC} (${load_pct}%)"
    else
        echo -e "${YELLOW}HIGH${NC} (${load_pct}%)"
        warnings=$((warnings + 1))
    fi

    echo ""
    echo -e "  ${BOLD}[Docker Environment]${NC}"

    # Check Docker daemon
    echo -n "    Docker daemon:        "
    if docker info &>/dev/null; then
        local docker_ver=$(docker --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
        echo -e "${GREEN}OK${NC} (v${docker_ver})"
    else
        echo -e "${RED}FAILED${NC} - Docker is not running"
        issues=$((issues + 1))
    fi

    # Check the Docker images this setup uses
    local _img _imgs="" _di
    for _di in $(seq 1 ${CONTAINER_COUNT:-1}); do _imgs+="$(get_docker_image $_di)"$'\n'; done
    [ "$SNOWFLAKE_ENABLED" = "true" ] && _imgs+="$SNOWFLAKE_IMAGE"$'\n'
    [ "$UNBOUNDED_ENABLED" = "true" ] && _imgs+="$UNBOUNDED_IMAGE"$'\n'
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        _imgs+="$WEBTUNNEL_IMAGE"$'\n'
        [ "$WEBTUNNEL_WEB" = "own" ] || _imgs+="$WEBTUNNEL_WEB_IMAGE"$'\n'
    fi
    [ "$MTPROXY_ENABLED" = "true" ] && _imgs+="$MTPROXY_IMAGE"$'\n'
    while read -r _img; do
        [ -n "$_img" ] || continue
        echo -n "    Image ${_img}: "
        if docker image inspect "$_img" &>/dev/null; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${YELLOW}NOT PULLED${NC} (will download on next start)"
            warnings=$((warnings + 1))
        fi
    done < <(printf '%s' "$_imgs" | sort -u)

    echo ""
    echo -e "  ${BOLD}[Network Connectivity]${NC}"

    # Check outbound connectivity
    echo -n "    Internet access:      "
    if curl -s --max-time 5 https://check.torproject.org &>/dev/null; then
        echo -e "${GREEN}OK${NC}"
    elif curl -s --max-time 5 https://www.google.com &>/dev/null; then
        echo -e "${GREEN}OK${NC} (via Google)"
    else
        echo -e "${RED}FAILED${NC} - No internet connectivity"
        issues=$((issues + 1))
    fi

    # Check DNS resolution
    echo -n "    DNS resolution:       "
    if getent hosts torproject.org &>/dev/null || nslookup torproject.org &>/dev/null; then
        echo -e "${GREEN}OK${NC}"
    else
        echo -e "${RED}FAILED${NC} - DNS not working"
        issues=$((issues + 1))
    fi

    # Check external IP
    echo -n "    External IP:          "
    local ext_ip=$(get_public_ip 2>/dev/null)
    if [ -n "$ext_ip" ]; then
        echo -e "${GREEN}OK${NC} (${ext_ip})"
    else
        echo -e "${YELLOW}UNKNOWN${NC} - Could not detect"
        warnings=$((warnings + 1))
    fi

    # Check the relay ports. This only shows that Tor listens here; whether the firewall
    # lets the world in is something Tor tests itself (see the log), or "torware reachable".
    local _pi _pp _ports
    for _pi in $(seq 1 ${CONTAINER_COUNT:-1}); do
        container_running "$(get_container_name $_pi)" || continue
        _ports=$(get_container_orport $_pi)
        [ "$(get_container_relay_type $_pi)" = "bridge" ] && _ports+=" $(get_container_ptport $_pi)"
        for _pp in $_ports; do
            echo -n "    Relay $_pi port $_pp:   "
            if port_in_use "$_pp"; then
                echo -e "${GREEN}LISTENING${NC} (must also be open in your firewall)"
            else
                echo -e "${YELLOW}NOT LISTENING YET${NC}"
                warnings=$((warnings + 1))
            fi
        done
        echo -n "    Relay $_pi from outside: "
        if docker logs "$(get_container_name $_pi)" 2>&1 | grep -qi "self-testing indicates your ORPort.*reachable"; then
            echo -e "${GREEN}REACHABLE${NC} (tested by Tor)"
        else
            echo -e "${YELLOW}NOT CONFIRMED${NC} (Tor has not reported it yet. Test it now: torware reachable)"
        fi
    done

    echo ""
    echo -e "  ${BOLD}[Configuration]${NC}"

    # Check settings file
    echo -n "    Settings file:        "
    if [ -f "$INSTALL_DIR/settings.conf" ]; then
        if ! ( read_settings_file "$INSTALL_DIR/settings.conf" ) &>/dev/null; then
            echo -e "${RED}INVALID${NC} - a line is not KEY='value'"
            issues=$((issues + 1))
        else
            echo -e "${GREEN}OK${NC}"
        fi
    else
        echo -e "${YELLOW}MISSING${NC}"
        warnings=$((warnings + 1))
    fi

    # Check data volumes
    echo -n "    Data volumes:         "
    local vol_count=$(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -c "^relay-data" || true)
    if [ "$vol_count" -gt 0 ]; then
        echo -e "${GREEN}OK${NC} (${vol_count} volume(s))"
    else
        echo -e "${YELLOW}NONE${NC} (will be created on first run)"
    fi

    # Check relay keys backup
    echo -n "    Relay key backups:    "
    local backup_count=$(find "$BACKUP_DIR" -maxdepth 1 -name '*.tar.gz' 2>/dev/null | wc -l)
    if [ -z "$(relay_ids)" ]; then
        echo -e "${GREEN}N/A${NC} (no relays)"
    elif [ "$backup_count" -gt 0 ]; then
        echo -e "${GREEN}OK${NC} (${backup_count} backup(s))"
    else
        echo -e "${YELLOW}NONE${NC} - Consider running 'torware backup'"
        warnings=$((warnings + 1))
    fi

    echo ""
    echo -e "  ${BOLD}[Container Health]${NC}"

    # Check running containers
    local count=${CONTAINER_COUNT:-1}
    if [ "$count" -gt 0 ] && [ "$RELAY_TYPE" != "none" ]; then
        for i in $(seq 1 $count); do
            local cname=$(get_container_name $i)
            echo -n "    ${cname}:  "
            if container_running "$cname"; then
                local health=$(docker inspect --format='{{.State.Health.Status}}' "$cname" 2>/dev/null || echo "none")
                case "$health" in
                    healthy) echo -e "${GREEN}HEALTHY${NC}" ;;
                    unhealthy) echo -e "${RED}UNHEALTHY${NC}"; issues=$((issues + 1)) ;;
                    starting) echo -e "${YELLOW}STARTING${NC}" ;;
                    *) echo -e "${GREEN}RUNNING${NC} (no health check)" ;;
                esac
            elif container_exists "$cname"; then
                echo -e "${RED}STOPPED${NC}"
                issues=$((issues + 1))
            else
                echo -e "${RED}NOT CREATED${NC} (run: torware start)"
                issues=$((issues + 1))
            fi
        done
    fi

    # Check proxy containers
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        echo -n "    snowflake-proxy:      "
        if [ "$(count_snowflake_running)" -ge "${SNOWFLAKE_COUNT:-1}" ]; then
            echo -e "${GREEN}RUNNING${NC} (${SNOWFLAKE_COUNT:-1} instance(s))"
        else
            echo -e "${RED}STOPPED${NC} ($(count_snowflake_running) of ${SNOWFLAKE_COUNT:-1} running)"
            issues=$((issues + 1))
        fi
    fi

    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
        echo -n "    unbounded-proxy:      "
        if is_unbounded_running; then
            echo -e "${GREEN}RUNNING${NC}"
        else
            echo -e "${RED}STOPPED${NC}"
            issues=$((issues + 1))
        fi
    fi

    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        local _problem
        echo -n "    torware-webtunnel:    "
        if ! is_webtunnel_running; then
            echo -e "${RED}STOPPED${NC}"
            issues=$((issues + 1))
        elif _problem=$(check_webtunnel_web); then
            echo -e "${GREEN}RUNNING${NC} (https://${WEBTUNNEL_DOMAIN} works)"
        else
            echo -e "${RED}WEBSITE DOES NOT WORK${NC}"
            echo -e "      ${_problem}"
            issues=$((issues + 1))
        fi
    fi

    if [ "$MTPROXY_ENABLED" = "true" ]; then
        echo -n "    mtproxy:              "
        if is_mtproxy_running; then
            echo -e "${GREEN}RUNNING${NC}"
        else
            echo -e "${RED}STOPPED${NC}"
            issues=$((issues + 1))
        fi
    fi

    # Summary
    echo ""
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    if [ "$issues" -eq 0 ] && [ "$warnings" -eq 0 ]; then
        echo -e "  ${GREEN}${BOLD}✓ All checks passed!${NC}"
    elif [ "$issues" -eq 0 ]; then
        echo -e "  ${YELLOW}${BOLD}⚠ ${warnings} warning(s), no critical issues${NC}"
    else
        echo -e "  ${RED}${BOLD}✗ ${issues} issue(s), ${warnings} warning(s)${NC}"
    fi
    echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
    echo ""

    [ "$issues" -eq 0 ]
}

#═══════════════════════════════════════════════════════════════════════
# Health Check
#═══════════════════════════════════════════════════════════════════════

health_check() {
    load_settings || return 1
    local count=${CONTAINER_COUNT:-1}
    local all_ok=true

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              🧅 TORWARE HEALTH CHECK                        ${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""

    # 1. Docker daemon
    echo -n "  Docker daemon:        "
    if docker info &>/dev/null; then
        echo -e "${GREEN}OK${NC}"
    else
        echo -e "${RED}FAILED${NC} - Docker is not running"
        all_ok=false
    fi

    for i in $(seq 1 $count); do
        local cname=$(get_container_name $i)
        local controlport=$(get_container_controlport $i)
        echo ""
        echo -e "  ${BOLD}--- Container $i ($cname) ---${NC}"

        # 2. Container exists
        echo -n "  Container exists:     "
        if container_exists "$cname"; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}NOT FOUND${NC}"
            all_ok=false
            continue
        fi

        # 3. Container running
        echo -n "  Container running:    "
        if container_running "$cname"; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}STOPPED${NC}"
            all_ok=false
            continue
        fi

        # 4. Restart count
        local restarts
        restarts=$(docker inspect --format '{{.RestartCount}}' "$cname" 2>/dev/null || echo "0")
        echo -n "  Restart count:        "
        if [ "$restarts" -eq 0 ] 2>/dev/null; then
            echo -e "${GREEN}0 (healthy)${NC}"
        elif [ "$restarts" -lt 5 ] 2>/dev/null; then
            echo -e "${YELLOW}${restarts} (some restarts)${NC}"
        else
            echo -e "${RED}${restarts} (excessive)${NC}"
            all_ok=false
        fi

        # 5. ControlPort accessible
        echo -n "  ControlPort:          "
        local nc_cmd=$(get_nc_cmd)
        if [ -n "$nc_cmd" ] && timeout 3 $nc_cmd -z 127.0.0.1 "$controlport" 2>/dev/null; then
            echo -e "${GREEN}OK (port $controlport)${NC}"
        else
            echo -e "${YELLOW}NOT ACCESSIBLE (port $controlport)${NC}"
            all_ok=false
        fi

        # 6. Cookie auth
        echo -n "  Cookie auth:          "
        local cookie=$(get_control_cookie $i)
        if [ -n "$cookie" ] && [ "$cookie" != "" ]; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${YELLOW}NO COOKIE (relay may still be bootstrapping)${NC}"
        fi

        # 7. Data volume
        local vname=$(get_volume_name $i)
        echo -n "  Data volume:          "
        if docker volume inspect "$vname" &>/dev/null; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}MISSING${NC}"
            all_ok=false
        fi

        # 8. Network mode
        echo -n "  Network (host mode):  "
        local netmode
        netmode=$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$cname" 2>/dev/null)
        if [ "$netmode" = "host" ]; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}${netmode} (should be host)${NC}"
            all_ok=false
        fi

        # 9. Fingerprint
        echo -n "  Relay fingerprint:    "
        local fp=$(get_tor_fingerprint $i)
        if [ -n "$fp" ]; then
            echo -e "${GREEN}OK${NC} (${fp:0:20}...)"
        else
            echo -e "${YELLOW}NOT YET GENERATED${NC}"
        fi

        # 10. Connection to the Tor network
        echo -n "  Tor network:          "
        local pct
        pct=$(controlport_query "$controlport" "GETINFO status/bootstrap-phase" 2>/dev/null | sed -n 's/.*PROGRESS=\([0-9]*\).*/\1/p' | head -1)
        if [ "$pct" = "100" ]; then
            echo -e "${GREEN}OK (fully bootstrapped)${NC}"
        elif [ -n "$pct" ]; then
            echo -e "${YELLOW}Bootstrapping (${pct}%)${NC}"
            all_ok=false
        else
            echo -e "${YELLOW}No answer from Tor${NC}"
            all_ok=false
        fi
    done

    echo ""

    # 11. netcat
    echo -n "  netcat available:     "
    if command -v nc &>/dev/null || command -v ncat &>/dev/null; then
        echo -e "${GREEN}OK${NC}"
    else
        echo -e "${RED}NOT INSTALLED (ControlPort queries will fail)${NC}"
        all_ok=false
    fi

    # Snowflake proxy health
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        for _sfi in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
            local _sfn=$(get_snowflake_name $_sfi)
            local _sfm=$(get_snowflake_metrics_port $_sfi)
            echo ""
            echo -e "  ${BOLD}--- ${_sfn} ---${NC}"

            echo -n "  Container running:    "
            if container_running "$_sfn"; then
                echo -e "${GREEN}OK${NC}"
            else
                echo -e "${RED}STOPPED${NC}"
                all_ok=false
            fi

            echo -n "  Metrics endpoint:     "
            if curl -s --max-time 3 "http://127.0.0.1:${_sfm}/internal/metrics" &>/dev/null; then
                echo -e "${GREEN}OK (port $_sfm)${NC}"
            else
                echo -e "${YELLOW}NOT ACCESSIBLE${NC}"
            fi
        done
    fi

    # Unbounded proxy health
    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
        local _ubn="$UNBOUNDED_CONTAINER"
        echo ""
        echo -e "  ${BOLD}--- ${_ubn} ---${NC}"

        echo -n "  Container running:    "
        if is_unbounded_running; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}STOPPED${NC}"
            all_ok=false
        fi

        echo -n "  Process alive:        "
        if docker exec "$_ubn" pgrep widget &>/dev/null; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}NOT RUNNING${NC}"
            all_ok=false
        fi
    fi

    # WebTunnel health
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        local _wt_pct _wt_problem
        echo ""
        echo -e "  ${BOLD}--- ${WEBTUNNEL_CONTAINER} ---${NC}"
        echo -n "  Container running:    "
        if is_webtunnel_running; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}STOPPED${NC}"
            all_ok=false
        fi
        echo -n "  Tor network:          "
        _wt_pct=$(controlport_query webtunnel "GETINFO status/bootstrap-phase" | sed -n 's/.*PROGRESS=\([0-9]*\).*/\1/p' | head -1)
        if [ "$_wt_pct" = "100" ]; then
            echo -e "${GREEN}OK (fully bootstrapped)${NC}"
        else
            [ -n "$_wt_pct" ] && _wt_pct="Bootstrapping (${_wt_pct}%)"
            echo -e "${YELLOW}${_wt_pct:-No answer from Tor}${NC}"
            all_ok=false
        fi
        echo -n "  Website and tunnel:   "
        if _wt_problem=$(check_webtunnel_web); then
            echo -e "${GREEN}OK${NC} (https://${WEBTUNNEL_DOMAIN})"
        else
            echo -e "${RED}FAILED${NC} - ${_wt_problem}"
            all_ok=false
        fi
    fi

    # MTProxy health
    if [ "$MTPROXY_ENABLED" = "true" ]; then
        local _mtpn="$MTPROXY_CONTAINER"
        local _mtpm="${MTPROXY_METRICS_PORT:-3129}"
        echo ""
        echo -e "  ${BOLD}--- ${_mtpn} ---${NC}"

        echo -n "  Container running:    "
        if is_mtproxy_running; then
            echo -e "${GREEN}OK${NC}"
        else
            echo -e "${RED}STOPPED${NC}"
            all_ok=false
        fi

        echo -n "  Metrics endpoint:     "
        if curl -s --max-time 3 "http://127.0.0.1:${_mtpm}/" &>/dev/null; then
            echo -e "${GREEN}OK (port $_mtpm)${NC}"
        else
            echo -e "${YELLOW}NOT ACCESSIBLE${NC}"
        fi
    fi

    echo ""
    if [ "$all_ok" = "true" ]; then
        echo -e "  ${GREEN}✓ All health checks passed${NC}"
    else
        echo -e "  ${YELLOW}⚠ Some checks failed. Review issues above.${NC}"
    fi
    echo ""
    [ "$all_ok" = "true" ]
}

#═══════════════════════════════════════════════════════════════════════
# Container Stats Aggregation
#═══════════════════════════════════════════════════════════════════════

get_container_stats() {
    # Get CPU and RAM usage across all torware containers: "12.34% 100.0MiB / 1.00GiB"
    local names=() i cname
    for i in $(relay_ids); do
        names+=("$(get_container_name $i)")
    done
    [ "$WEBTUNNEL_ENABLED" = "true" ] && [ "$WEBTUNNEL_WEB" != "own" ] && names+=("$WEBTUNNEL_WEB_CONTAINER")
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
            names+=("$(get_snowflake_name $i)")
        done
    fi
    [ "$UNBOUNDED_ENABLED" = "true" ] && names+=("$UNBOUNDED_CONTAINER")
    [ "$MTPROXY_ENABLED" = "true" ] && names+=("$MTPROXY_CONTAINER")

    # One name that is not running makes "docker stats" fail for all of them
    local running=()
    for cname in "${names[@]}"; do
        container_running "$cname" && running+=("$cname")
    done
    # With no names it would report every container on the machine
    if [ ${#running[@]} -eq 0 ]; then
        echo "0% 0MiB"
        return
    fi
    timeout 10 docker stats --no-stream --format "{{.CPUPerc}} {{.MemUsage}}" "${running[@]}" 2>/dev/null | awk '
        function mib(s,   v) {
            v = s + 0
            if (s ~ /GiB/) return v * 1024
            if (s ~ /KiB/) return v / 1024
            if (s ~ /MiB/) return v
            return v / 1048576
        }
        function show(m) { return m >= 1024 ? sprintf("%.2fGiB", m/1024) : sprintf("%.1fMiB", m) }
        { cpu += $1; used += mib($2); limit += mib($4) }
        END { if (NR == 0) print "0% 0MiB"; else printf "%.2f%% %s / %s\n", cpu, show(used), show(limit) }'
}

#═══════════════════════════════════════════════════════════════════════
# Live TUI Dashboard (Phase 2)
#═══════════════════════════════════════════════════════════════════════

# Full-screen views. Ctrl+C only sets a flag, so that the screen is always restored.
_SCREEN_STOP=0
screen_open() {
    _SCREEN_STOP=0
    _ALT_SCREEN=true
    trap '_SCREEN_STOP=1' INT TERM
    tput smcup 2>/dev/null || true
    echo -ne "\033[?25l\033[?7l" # Hide the cursor, do not wrap long lines
    clear
}

screen_close() {
    echo -ne "\033[?25h\033[?7h"
    tput rmcup 2>/dev/null || true
    _ALT_SCREEN=false
    trap - INT TERM
}

# Cursor home without clearing (no flicker)
screen_home() { tput cup 0 0 2>/dev/null || printf "\033[H"; }
screen_clear_rest() { tput ed 2>/dev/null || printf "\033[J"; }

# Print the frame from stdin. When it is taller than the terminal, first leave out
# the empty lines, then the title box, and then cut it above the last line.
screen_fit() {
    local rows _cols line bare frame=() kept=()
    read -r rows _cols < <(stty size < /dev/tty 2>/dev/null)
    [ "${rows:-0}" -gt 0 ] || rows=24
    mapfile -t frame
    if [ ${#frame[@]} -gt "$rows" ]; then
        for line in "${frame[@]}"; do
            bare="${line//$'\033[K'/}"
            [ -n "$bare" ] && kept+=("$line")
        done
        frame=("${kept[@]}")
    fi
    if [ ${#frame[@]} -gt "$rows" ]; then
        kept=()
        for line in "${frame[@]}"; do
            case "$line" in *╔═*|*║*|*╠═*|*╚═*) ;; *) kept+=("$line") ;; esac
        done
        frame=("${kept[@]}")
    fi
    if [ ${#frame[@]} -gt "$rows" ]; then
        frame=("${frame[@]:0:rows-1}" "${frame[-1]}")
    fi
    [ ${#frame[@]} -gt 0 ] || return 0
    [ ${#frame[@]} -gt 1 ] && printf '%s\n' "${frame[@]:0:${#frame[@]}-1}"
    printf '%s' "${frame[-1]}"
}

# Wait for a key. Returns 0 if the view should close, 1 if it should refresh.
screen_wait() {
    local left="$1" rc
    while [ "$left" -gt 0 ]; do
        [ "$_SCREEN_STOP" -eq 0 ] || return 0
        read -t 1 -n 1 -s < /dev/tty 2>/dev/null
        rc=$?
        if [ "$rc" -eq 0 ]; then
            # Swallow the rest of an arrow or function key
            while read -t 0.05 -n 1 -s < /dev/tty 2>/dev/null; do :; done
            return 0
        fi
        # Above 128 is a timeout; anything else means there is no terminal any more
        [ "$rc" -gt 128 ] || return 0
        left=$((left - 1))
    done
    [ "$_SCREEN_STOP" -ne 0 ]
}

# "running bytes_in bytes_out circuits connections uptime_seconds" of one relay
get_relay_sample() {
    local cname=$(get_container_name $1) result rb wb
    container_running "$cname" || { echo "0 0 0 0 0 0"; return; }
    result=$(controlport_query "$(get_container_controlport $1)" \
        "GETINFO traffic/read" \
        "GETINFO traffic/written" \
        "GETINFO circuit-status" \
        "GETINFO orconn-status" 2>/dev/null)
    rb=$(echo "$result" | parse_traffic_read)
    wb=$(echo "$result" | parse_traffic_written)
    echo "1 ${rb:-0} ${wb:-0} $(echo "$result" | count_circuits) $(echo "$result" | count_connections) $(get_container_uptime_secs "$cname")"
}

# Clients (bridges) or connections (relays) by country now: "count|country", most first
get_live_countries() {
    local snap_file="$STATS_DIR/tracker_snapshot" i entry cc cn age
    if [ -s "$snap_file" ]; then
        age=$(( $(date +%s) - $(stat -c %Y "$snap_file" 2>/dev/null || stat -f %m "$snap_file" 2>/dev/null || echo 0) ))
    fi
    {
        if [ -s "$snap_file" ] && [ "$age" -lt 120 ]; then
            awk -F'|' '$2 != "" {print int($3) "|" $2}' "$snap_file" 2>/dev/null
        else
            # The tracker is not running: ask Tor directly
            for i in $(relay_ids); do
                if [ "$(get_container_relay_type $i)" = "bridge" ]; then
                    for entry in $(get_tor_clients_seen $i | tr ',' ' '); do
                        cc="${entry%%=*}"; cn="${entry#*=}"
                        [[ "$cn" =~ ^[0-9]+$ ]] && echo "${cn}|$(country_code_to_name "$cc")"
                    done
                else
                    get_relay_peer_countries $i | sed 's/^/1|/'
                fi
            done
        fi
    } | awk -F'|' '{c[$2]+=$1} END{for(co in c) print c[co] "|" co}' | sort -t'|' -k1 -nr
}

# A bar of $1 blocks, padded to $2 columns (printf %-Ns counts bytes, not columns)
bar() {
    local i out=""
    for ((i=0; i<$2; i++)); do [ "$i" -lt "$1" ] && out+="█" || out+=" "; done
    echo "$out"
}

print_dashboard_header() {
    local EL="\033[K"
    local bar="═══════════════════════════════════════════════════════════════════"
    echo -e "${CYAN}╔${bar}╗${NC}${EL}"
    # 🧅 emoji = 2 display cols but 1 char, so printf sees 4 cols for "  🧅 " but display is 5; use %-62s
    printf "${CYAN}║${NC}  🧅 ${BOLD}%-62s${NC}${CYAN}║${NC}${EL}\n" "TORWARE v${VERSION}  |  LIVE STATISTICS"
    echo -e "${CYAN}╠${bar}╣${NC}${EL}"
    if [ "${CONTAINER_COUNT:-1}" -eq 0 ]; then
        echo -e "${CYAN}║${NC}  Mode: ${GREEN}$(printf '%-59s' "$(no_relay_text)")${NC}${CYAN}║${NC}${EL}"
        echo -e "${CYAN}╚${bar}╝${NC}${EL}"
        return
    fi
    # Detect mixed relay types for dashboard header
    local _dh_type="${RELAY_TYPE}"
    for _dhi in $(seq 1 ${CONTAINER_COUNT:-1}); do
        [ "$(get_container_relay_type $_dhi)" != "$RELAY_TYPE" ] && _dh_type="mixed" && break
    done
    # Inner width=67: "  Relay Type: "(14) + type(10) + "  Nickname: "(12) + nick(31) = 67
    local _type_pad=$(printf '%-10s' "$_dh_type")
    local _nick_pad=$(printf '%-31s' "$NICKNAME")
    echo -e "${CYAN}║${NC}  Relay Type: ${GREEN}${_type_pad}${NC}  Nickname: ${GREEN}${_nick_pad}${NC}${CYAN}║${NC}${EL}"
    local _bw_text
    if [ "$BANDWIDTH" = "-1" ]; then
        _bw_text="Unlimited"
    else
        _bw_text="${BANDWIDTH} Mbps"
    fi
    # "  Bandwidth:  "(14) + bw(53) = 67
    local _bw_pad=$(printf '%-53s' "$_bw_text")
    echo -e "${CYAN}║${NC}  Bandwidth:  ${GREEN}${_bw_pad}${NC}${CYAN}║${NC}${EL}"
    echo -e "${CYAN}╚${bar}╝${NC}${EL}"
}

show_dashboard() {
    load_settings || return 1
    local EL="\033[K"
    local count=${CONTAINER_COUNT:-1}
    local num_cores=$(get_cpu_cores)
    [ "${num_cores:-0}" -ge 1 ] 2>/dev/null || num_cores=1
    local i _cpu user nice system idle iowait irq softirq steal _rest
    local cpu_total_prev=0 cpu_work_prev=0
    if [ -r /proc/stat ]; then
        read -r _cpu user nice system idle iowait irq softirq steal _rest < /proc/stat
        cpu_total_prev=$((user + nice + system + idle + iowait + irq + softirq + steal))
        cpu_work_prev=$((user + nice + system + irq + softirq + steal))
    fi

    screen_open
    while [ "$_SCREEN_STOP" -eq 0 ]; do
        # Collect everything in parallel first, so that the screen is drawn in one go
        local _tmpdir
        _tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/.tor_dash.$$.XXXXXX") || break
        for i in $(seq 1 $count); do
            ( get_relay_sample $i > "$_tmpdir/c_${i}" ) 2>/dev/null &
            if [ "${DATA_CAP_GB:-0}" -gt 0 ]; then
                ( controlport_query "$(get_container_controlport $i)" \
                    "GETINFO accounting/bytes" \
                    "GETINFO accounting/interval-end" > "$_tmpdir/acct_${i}" ) 2>/dev/null &
            fi
        done
        ( get_live_countries > "$_tmpdir/countries" ) 2>/dev/null &
        ( get_container_stats > "$_tmpdir/cstats" ) 2>/dev/null &
        ( get_net_speed > "$_tmpdir/net" ) 2>/dev/null &
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            ( n=$(count_snowflake_running); [ "$n" -gt 0 ] && echo "$n $(get_snowflake_stats)" > "$_tmpdir/sf_stats" ) 2>/dev/null &
            ( get_snowflake_country_stats > "$_tmpdir/sf_countries" ) 2>/dev/null &
        fi
        if [ "$UNBOUNDED_ENABLED" = "true" ]; then
            ( is_unbounded_running && get_unbounded_stats > "$_tmpdir/ub_stats" ) 2>/dev/null &
        fi
        if [ "$MTPROXY_ENABLED" = "true" ]; then
            ( is_mtproxy_running && get_mtproxy_stats > "$_tmpdir/mtp_stats" ) 2>/dev/null &
        fi
        if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
            ( get_relay_sample webtunnel > "$_tmpdir/wt" ) 2>/dev/null &
        fi
        wait
        [ "$_SCREEN_STOP" -eq 0 ] || { rm -rf "$_tmpdir"; break; }

        # Aggregate
        local total_read=0 total_written=0 total_circuits=0 total_conns=0 running=0 uptime=0
        local c_run c_rb c_wb c_circ c_conn c_up
        for i in $(seq 1 $count); do
            read -r c_run c_rb c_wb c_circ c_conn c_up < "$_tmpdir/c_${i}" || continue
            [ "$c_run" = "1" ] || continue
            running=$((running + 1))
            total_read=$((total_read + c_rb))
            total_written=$((total_written + c_wb))
            total_circuits=$((total_circuits + c_circ))
            total_conns=$((total_conns + c_conn))
            [ "$c_up" -gt "$uptime" ] && uptime=$c_up
        done
        local sf_run=0 sf_conns=0 sf_in=0 sf_out=0 mtp_in=0 mtp_out=0 ub_live=0 ub_total=0 proxies=0
        if [ -s "$_tmpdir/sf_stats" ]; then
            read -r sf_run sf_conns sf_in sf_out < "$_tmpdir/sf_stats"
            proxies=$((proxies + 1))
        fi
        [ -s "$_tmpdir/ub_stats" ] && read -r ub_live ub_total < "$_tmpdir/ub_stats" && proxies=$((proxies + 1))
        [ -s "$_tmpdir/mtp_stats" ] && read -r mtp_in mtp_out < "$_tmpdir/mtp_stats" && proxies=$((proxies + 1))
        local wt_run=0 wt_in=0 wt_out=0 wt_circ=0 wt_conn=0 wt_up=0
        [ -s "$_tmpdir/wt" ] && read -r wt_run wt_in wt_out wt_circ wt_conn wt_up < "$_tmpdir/wt" && proxies=$((proxies + wt_run))
        # Unbounded does not report traffic
        total_read=$((total_read + sf_in + mtp_in + wt_in))
        total_written=$((total_written + sf_out + mtp_out + wt_out))

        # Our CPU is reported per core (400% on 4 cores); show the share of the machine
        local app_cpu="" app_ram="" app_cpu_display="0%"
        read -r app_cpu app_ram < "$_tmpdir/cstats"
        app_cpu="${app_cpu%\%}"
        if [[ "$app_cpu" =~ ^[0-9.]+$ ]]; then
            app_cpu_display=$(awk -v cpu="$app_cpu" -v cores="$num_cores" 'BEGIN {printf "%.2f%%", cpu / cores}')
            [ "$num_cores" -gt 1 ] && app_cpu_display+=" (${app_cpu}% vCPU)"
        fi

        # System CPU/RAM (quick /proc read)
        local sys_cpu="N/A" sys_ram="N/A" cpu_total cpu_work
        if [ -r /proc/stat ]; then
            read -r _cpu user nice system idle iowait irq softirq steal _rest < /proc/stat
            cpu_total=$((user + nice + system + idle + iowait + irq + softirq + steal))
            cpu_work=$((user + nice + system + irq + softirq + steal))
            [ "$cpu_total" -gt "$cpu_total_prev" ] && sys_cpu=$(awk -v w="$((cpu_work - cpu_work_prev))" -v t="$((cpu_total - cpu_total_prev))" 'BEGIN { printf "%.1f%%", w * 100 / t }')
            cpu_total_prev=$cpu_total
            cpu_work_prev=$cpu_work
        fi
        [ -r /proc/meminfo ] && sys_ram=$(awk '
            function show(k) { return k >= 1048576 ? sprintf("%.1fGiB", k/1048576) : sprintf("%.0fMiB", k/1024) }
            /^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {print show(t-a) " / " show(t)}' /proc/meminfo)
        local rx_mbps="" tx_mbps=""
        read -r rx_mbps tx_mbps < "$_tmpdir/net"

        # ── Display ──
        screen_home
        {
        print_dashboard_header
        echo -e "${EL}"

        if [ "$running" -gt 0 ]; then
            echo -e "${BOLD}Status:${NC} ${GREEN}Running${NC} ($(format_duration $uptime))${EL}"
            echo -e "  Containers: ${GREEN}${running}${NC}/${count}    Circuits: ${GREEN}${total_circuits}${NC}    Connections: ${GREEN}${total_conns}${NC}${EL}"
        elif [ "$count" -eq 0 ] && [ "$proxies" -gt 0 ]; then
            echo -e "${BOLD}Status:${NC} ${GREEN}Running${NC}$([ "$wt_run" = "1" ] || echo " (proxies only)")${EL}"
        elif [ "$proxies" -gt 0 ]; then
            echo -e "${BOLD}Status:${NC} ${RED}Relays stopped${NC}, proxies running${EL}"
        else
            echo -e "${BOLD}Status:${NC} ${RED}Stopped${NC}${EL}"
            echo -e "  All container(s) are stopped. Start them with: torware start${EL}"
        fi
        echo -e "${EL}"

        if [ "$running" -gt 0 ] || [ "$proxies" -gt 0 ]; then
            echo -e "${CYAN}═══ Traffic (since start) ═══${NC}${EL}"
            echo -e "  Downloaded:   ${CYAN}$(format_bytes $total_read)${NC}${EL}"
            echo -e "  Uploaded:     ${CYAN}$(format_bytes $total_written)${NC}${EL}"
            echo -e "${EL}"
            echo -e "${CYAN}═══ Resource Usage ═══${NC}${EL}"
            echo -e "  App:     CPU: ${YELLOW}$(printf '%-24s' "$app_cpu_display")${NC}| RAM: ${YELLOW}${app_ram:-N/A}${NC}${EL}"
            echo -e "  System:  CPU: ${YELLOW}$(printf '%-24s' "$sys_cpu")${NC}| RAM: ${YELLOW}${sys_ram}${NC}${EL}"
            echo -e "  Total:   Net: ${YELLOW}↓ $(printf '%-10s' "${rx_mbps:-0.00}")Mbps  ↑ ${tx_mbps:-0.00} Mbps${NC}${EL}"
            echo -e "${EL}"
        fi

        # Data cap from Tor accounting. The cap applies to each relay separately.
        if [ "${DATA_CAP_GB:-0}" -gt 0 ] && [ "$running" -gt 0 ]; then
            local acct_used acct_end cap_text="${DATA_CAP_GB} GB"
            [ "$count" -gt 1 ] && cap_text="$((DATA_CAP_GB * count)) GB (${DATA_CAP_GB} GB per relay)"
            acct_used=$(cat "$_tmpdir"/acct_* 2>/dev/null | sed -n 's/.*accounting\/bytes=\([0-9]* [0-9]*\).*/\1/p' | awk '{s+=$1+$2} END {printf "%.0f", s}')
            acct_end=$(cat "$_tmpdir"/acct_* 2>/dev/null | sed -n 's/.*accounting\/interval-end=\([-0-9: ]*\).*/\1/p' | head -1)
            echo -e "${CYAN}═══ Data Cap ═══${NC}${EL}"
            echo -e "  Used: ${YELLOW}$(format_bytes ${acct_used:-0})${NC} / ${GREEN}${cap_text}${NC}${acct_end:+   Resets: ${DIM}${acct_end} UTC${NC}}${EL}"
            echo -e "${EL}"
        fi

        # Country breakdown
        local left_lines=() right_lines=() cnt country bytes sum pct ri
        if [ "$((running + wt_run))" -gt 0 ]; then
            sum=$(awk -F'|' '{s+=$1} END {printf "%.0f", s}' "$_tmpdir/countries" 2>/dev/null)
            if [ "${sum:-0}" -gt 0 ]; then
                while IFS='|' read -r cnt country; do
                    pct=$((cnt * 100 / sum))
                    left_lines+=("$(printf "%-11.11s %3d%% ${GREEN}%s${NC} %5s" "$country" "$pct" "$(bar $((pct / 20 > 0 ? pct / 20 : 1)) 5)" "$(format_number $cnt)")")
                done < <(head -5 "$_tmpdir/countries")
            fi
        fi
        # Cumulative upload, from the tracker
        if [ -s "$STATS_DIR/cumulative_data" ]; then
            sum=$(awk -F'|' '{s+=$3} END {printf "%.0f", s}' "$STATS_DIR/cumulative_data" 2>/dev/null)
            if [ "${sum:-0}" -gt 0 ]; then
                while IFS='|' read -r bytes country; do
                    pct=$((bytes * 100 / sum))
                    right_lines+=("$(printf "%-11.11s %3d%% ${MAGENTA}%s${NC} %9s" "$country" "$pct" "$(bar $((pct / 20 > 0 ? pct / 20 : 1)) 5)" "$(format_bytes $bytes)")")
                done < <(awk -F'|' '$1 != "" && $3 > 0 {printf "%.0f|%s\n", $3, $1}' "$STATS_DIR/cumulative_data" 2>/dev/null | sort -t'|' -k1 -nr | head -5)
            fi
        fi
        if [ ${#left_lines[@]} -gt 0 ] || [ ${#right_lines[@]} -gt 0 ]; then
            local _country_label="CONNECTIONS BY COUNTRY"
            for i in $(relay_ids); do [ "$(get_container_relay_type $i)" = "bridge" ] && _country_label="CLIENTS BY COUNTRY (24h)"; done
            printf "  ${GREEN}${BOLD}%-30s${NC} ${YELLOW}${BOLD}%s${NC}${EL}\n" "$_country_label" "TOP 5 UPLOAD (all time)"
            for ((ri=0; ri<${#left_lines[@]} || ri<${#right_lines[@]}; ri++)); do
                if [ -n "${left_lines[$ri]:-}" ]; then
                    echo -e "  ${left_lines[$ri]}   ${right_lines[$ri]:-}${EL}"
                else
                    echo -e "  $(printf '%-31s' "")${right_lines[$ri]}${EL}"
                fi
            done
            echo -e "${EL}"
        fi

        # Snowflake
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            echo -e "${CYAN}═══ Snowflake Proxy (WebRTC) ═══${NC}${EL}"
            if [ "$sf_run" -gt 0 ]; then
                echo -e "  Status: ${GREEN}Running${NC} (${sf_run}/${SNOWFLAKE_COUNT:-1})  Connections: ${GREEN}${sf_conns}${NC}  Traffic: ↓ $(format_bytes $sf_in)  ↑ $(format_bytes $sf_out)${EL}"
                # Country breakdown (top 5)
                sum=$(awk -F'|' '{s+=$1} END {printf "%.0f", s}' "$_tmpdir/sf_countries" 2>/dev/null)
                if [ "${sum:-0}" -gt 0 ]; then
                    while IFS='|' read -r cnt country; do
                        printf "  %-14.14s %3d%%  %5s connections${EL}\n" "$(country_code_to_name "$country")" "$((cnt * 100 / sum))" "$cnt"
                    done < <(head -5 "$_tmpdir/sf_countries")
                fi
            else
                echo -e "  Status: ${RED}Stopped${NC}${EL}"
            fi
            echo -e "${EL}"
        fi

        # Unbounded (Lantern)
        if [ "$UNBOUNDED_ENABLED" = "true" ]; then
            echo -e "${CYAN}═══ Unbounded Proxy (Lantern) ═══${NC}${EL}"
            if [ -s "$_tmpdir/ub_stats" ]; then
                echo -e "  Status: ${GREEN}Running${NC}  Live: ${GREEN}${ub_live}${NC}  All-time: ${ub_total}${EL}"
            else
                echo -e "  Status: ${RED}Stopped${NC}${EL}"
            fi
            echo -e "${EL}"
        fi

        # WebTunnel
        if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
            echo -e "${CYAN}═══ WebTunnel Bridge ═══${NC}${EL}"
            if [ "$wt_run" = "1" ]; then
                echo -e "  Status: ${GREEN}Running${NC}  Connections: ${GREEN}${wt_conn}${NC}  Traffic: ↓ $(format_bytes $wt_in)  ↑ $(format_bytes $wt_out)${EL}"
                echo -e "  Website: https://${WEBTUNNEL_DOMAIN}${EL}"
            else
                echo -e "  Status: ${RED}Stopped${NC}${EL}"
            fi
            echo -e "${EL}"
        fi

        # MTProxy
        if [ "$MTPROXY_ENABLED" = "true" ]; then
            echo -e "${CYAN}═══ MTProxy (Telegram) ═══${NC}${EL}"
            if [ -s "$_tmpdir/mtp_stats" ]; then
                echo -e "  Status: ${GREEN}Running${NC}  Traffic: ↓ $(format_bytes $mtp_in)  ↑ $(format_bytes $mtp_out)${EL}"
                echo -e "  Port: ${MTPROXY_PORT}  |  FakeTLS Domain: ${MTPROXY_DOMAIN}${EL}"
            else
                echo -e "  Status: ${RED}Stopped${NC}${EL}"
            fi
            echo -e "${EL}"
        fi

        # Per-container status (compact)
        if [ "$count" -gt 1 ]; then
            echo -e "${CYAN}═══ Per-Container ═══${NC}${EL}"
            for i in $(seq 1 $count); do
                read -r c_run c_rb c_wb c_circ c_conn c_up < "$_tmpdir/c_${i}" || c_run=0
                if [ "$c_run" = "1" ]; then
                    echo -e "  $(printf '%-14s' "$(get_container_name $i)") [${GREEN} UP ${NC}] ↓$(format_bytes $c_rb) ↑$(format_bytes $c_wb) C:${c_circ}${EL}"
                else
                    echo -e "  $(printf '%-14s' "$(get_container_name $i)") [${RED}STOP${NC}]${EL}"
                fi
            done
            echo -e "${EL}"
        fi

        rm -rf "$_tmpdir"
        echo -ne "${BOLD}Refreshes every 5 seconds. Press any key to return...${NC}${EL}"
        } | screen_fit
        screen_clear_rest
        screen_wait 4 && break
    done
    screen_close
}

#═══════════════════════════════════════════════════════════════════════
# Advanced Stats (Phase 3)
#═══════════════════════════════════════════════════════════════════════

# One line of the container table. "-" stands for "no value".
print_stats_row() {
    local status="$2"
    if [ "$status" = "RUNNING" ]; then status="${GREEN}RUNNING ${NC}"; else status="${RED}STOPPED ${NC}"; fi
    echo -e "  $(printf '%-18.18s' "$1") ${status} $(printf '%-10s %-10s %-8s %-8s %-8s' "${3:--}" "${4:--}" "${5:--}" "${6:--}" "${7:--}")\033[K"
}

show_advanced_stats() {
    load_settings || return 1
    local EL="\033[K"
    local count=${CONTAINER_COUNT:-1} i

    screen_open
    while [ "$_SCREEN_STOP" -eq 0 ]; do
        # Collect in parallel
        local _dir
        _dir=$(mktemp -d "${TMPDIR:-/tmp}/.tor_adv.$$.XXXXXX") || break
        ( timeout 10 docker stats --no-stream --format "{{.Name}} {{.CPUPerc}}" > "$_dir/cpu" ) 2>/dev/null &
        for i in $(relay_ids); do
            ( get_relay_sample $i > "$_dir/c_${i}" ) 2>/dev/null &
        done
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
                ( container_running "$(get_snowflake_name $i)" && get_snowflake_instance_stats $i > "$_dir/sf_${i}" ) 2>/dev/null &
            done
            ( get_snowflake_country_stats > "$_dir/sf_countries" ) 2>/dev/null &
        fi
        if [ "$UNBOUNDED_ENABLED" = "true" ]; then
            ( is_unbounded_running && get_unbounded_stats > "$_dir/ub" ) 2>/dev/null &
        fi
        if [ "$MTPROXY_ENABLED" = "true" ]; then
            ( is_mtproxy_running && get_mtproxy_stats > "$_dir/mtp" ) 2>/dev/null &
        fi
        wait
        [ "$_SCREEN_STOP" -eq 0 ] || { rm -rf "$_dir"; break; }
        _cpu_of() { awk -v n="$1" '$1 == n {print $2}' "$_dir/cpu" 2>/dev/null; }

        screen_home
        {
        local _bar="═══════════════════════════════════════════════════════════════════"
        echo -e "${CYAN}╔${_bar}╗${NC}${EL}"
        printf "${CYAN}║${NC}  🧅 %-62s${CYAN}║${NC}${EL}\n" "TORWARE ADVANCED STATISTICS"
        echo -e "${CYAN}╚${_bar}╝${NC}${EL}"
        echo -e "${EL}"

        # Per-container detailed stats
        echo -e "${CYAN}═══ Container Details ═══${NC}${EL}"
        printf "  ${BOLD}%-18s %-8s %-10s %-10s %-8s %-8s %-8s${NC}${EL}\n" "Name" "Status" "Download" "Upload" "Circuits" "Conns" "CPU"
        local cname a b c d e _up
        for i in $(relay_ids); do
            cname=$(get_container_name $i)
            read -r a b c d e _up < "$_dir/c_${i}" || a=0
            if [ "$a" = "1" ]; then
                print_stats_row "$cname" RUNNING "$(format_bytes $b)" "$(format_bytes $c)" "$d" "$e" "$(_cpu_of "$cname")"
            else
                print_stats_row "$cname" STOPPED
            fi
        done
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            for i in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
                cname=$(get_snowflake_name $i)
                if [ -s "$_dir/sf_${i}" ]; then
                    read -r a b c < "$_dir/sf_${i}"
                    print_stats_row "$cname" RUNNING "$(format_bytes $b)" "$(format_bytes $c)" "" "$a" "$(_cpu_of "$cname")"
                else
                    print_stats_row "$cname" STOPPED
                fi
            done
        fi
        if [ "$UNBOUNDED_ENABLED" = "true" ]; then
            if [ -s "$_dir/ub" ]; then
                read -r a b < "$_dir/ub"
                print_stats_row "$UNBOUNDED_CONTAINER" RUNNING "" "" "" "$a" "$(_cpu_of "$UNBOUNDED_CONTAINER")"
            else
                print_stats_row "$UNBOUNDED_CONTAINER" STOPPED
            fi
        fi
        if [ "$MTPROXY_ENABLED" = "true" ]; then
            if [ -s "$_dir/mtp" ]; then
                read -r a b < "$_dir/mtp"
                print_stats_row "$MTPROXY_CONTAINER" RUNNING "$(format_bytes $a)" "$(format_bytes $b)" "" "" "$(_cpu_of "$MTPROXY_CONTAINER")"
            else
                print_stats_row "$MTPROXY_CONTAINER" STOPPED
            fi
        fi
        echo -e "${EL}"

        # Snowflake countries
        local sum pct cnt country
        sum=$(awk -F'|' '{s+=$1} END {printf "%.0f", s}' "$_dir/sf_countries" 2>/dev/null)
        if [ "${sum:-0}" -gt 0 ]; then
            echo -e "${CYAN}═══ Snowflake: Top 5 Countries by Connections ═══${NC}${EL}"
            printf "  ${BOLD}%-20s %8s %6s   %-20s${NC}${EL}\n" "Country" "Conns" "Pct" "Activity"
            while IFS='|' read -r cnt country; do
                pct=$((cnt * 100 / sum))
                printf "  %-20.20s %8s %5d%%   ${MAGENTA}%s${NC}${EL}\n" "$(country_code_to_name "$country")" "$cnt" "$pct" "$(bar $((pct / 5 > 0 ? pct / 5 : 1)) 20)"
            done < <(head -5 "$_dir/sf_countries")
            echo -e "${EL}"
        fi

        # Country charts from tracker data
        local data_file="$STATS_DIR/cumulative_data" up_bytes
        sum=$(awk -F'|' '{s+=$2+$3} END {printf "%.0f", s}' "$data_file" 2>/dev/null)
        if [ "${sum:-0}" -gt 0 ]; then
            echo -e "${CYAN}═══ Top 5 Countries by Traffic (All-Time) ═══${NC}${EL}"
            printf "  ${BOLD}%-14s %4s %-12s %10s %10s${NC}${EL}\n" "Country" "Pct" "" "Upload" "Download"
            while IFS='|' read -r cnt up_bytes country; do
                pct=$((cnt * 100 / sum))
                printf "  %-14.14s %3d%% ${MAGENTA}%s${NC} %10s %10s${EL}\n" "$country" "$pct" "$(bar $((pct / 8 > 0 ? pct / 8 : 1)) 12)" "$(format_bytes $up_bytes)" "$(format_bytes $((cnt - up_bytes)))"
            done < <(awk -F'|' '$1 != "" { d[$1]+=$2; u[$1]+=$3 } END { for (c in u) printf "%.0f|%.0f|%s\n", d[c]+u[c], u[c], c }' "$data_file" 2>/dev/null | sort -t'|' -k1 -nr | head -5)
            echo -e "  ${DIM}Estimate: Tor does not report traffic per country. Totals are divided by client count.${NC}${EL}"
            echo -e "${EL}"
        fi

        if [ "$MTPROXY_ENABLED" = "true" ]; then
            echo -e "  MTProxy port: ${CYAN}${MTPROXY_PORT}${NC}  |  FakeTLS Domain: ${CYAN}${MTPROXY_DOMAIN}${NC}${EL}"
            echo -e "${EL}"
        fi

        rm -rf "$_dir"
        echo -ne "${BOLD}Refreshes every 15 seconds. Press any key to return...${NC}${EL}"
        } | screen_fit
        screen_clear_rest
        screen_wait 14 && break
    done
    unset -f _cpu_of
    screen_close
}

#═══════════════════════════════════════════════════════════════════════
# Live Peers by Country (Phase 3)
#═══════════════════════════════════════════════════════════════════════

# Table of "count|country" lines from stdin
print_country_table() {
    local label="$1" color="$2" max="$3" data sum pct cnt country n
    data=$(cat)
    sum=$(echo "$data" | awk -F'|' '{s+=$1} END {printf "%.0f", s}')
    [ "${sum:-0}" -gt 0 ] || return 1
    printf "  ${BOLD}%-20s %8s %7s   %-20s${NC}\033[K\n" "Country" "$label" "Pct" "Activity"
    while IFS='|' read -r cnt country; do
        pct=$((cnt * 100 / sum))
        printf "  %-20.20s %8s %6d%%   ${color}%s${NC}\033[K\n" "$country" "$cnt" "$pct" "$(bar $((pct / 5 > 0 ? pct / 5 : 1)) 20)"
    done < <(echo "$data" | head -n "$max")
    n=$(echo "$data" | wc -l)
    [ "$n" -le "$max" ] || echo -e "  ${DIM}... and $((n - max)) more countries${NC}\033[K"
}

show_peers() {
    load_settings || return 1
    local EL="\033[K"
    local count=${CONTAINER_COUNT:-1} i

    screen_open
    while [ "$_SCREEN_STOP" -eq 0 ]; do
        local _dir
        _dir=$(mktemp -d "${TMPDIR:-/tmp}/.tor_peers.$$.XXXXXX") || break
        ( get_live_countries > "$_dir/countries" ) 2>/dev/null &
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            ( is_snowflake_running && get_snowflake_stats > "$_dir/sf_stats" ) 2>/dev/null &
            ( get_snowflake_country_stats > "$_dir/sf_countries" ) 2>/dev/null &
        fi
        wait
        [ "$_SCREEN_STOP" -eq 0 ] || { rm -rf "$_dir"; break; }

        screen_home
        {
        local _bar="═══════════════════════════════════════════════════════════════════"
        echo -e "${CYAN}╔${_bar}╗${NC}${EL}"
        printf "${CYAN}║${NC}  🧅 %-62s${CYAN}║${NC}${EL}\n" "LIVE CONNECTIONS BY COUNTRY"
        echo -e "${CYAN}╚${_bar}╝${NC}${EL}"
        echo -e "${EL}"

        # Limit to 5-10 countries based on terminal size
        local max=$(( $(tput lines 2>/dev/null || echo 24) - 20 ))
        [ "$max" -lt 5 ] && max=5
        [ "$max" -gt 10 ] && max=10

        if [ -n "$(relay_ids)" ]; then
            local has_bridge=false has_relay=false label="Conns"
            for i in $(relay_ids); do
                [ "$(get_container_relay_type $i)" = "bridge" ] && has_bridge=true || has_relay=true
            done
            [ "$has_relay" = "false" ] && label="Clients"
            if ! print_country_table "$label" "$GREEN" "$max" < "$_dir/countries"; then
                echo -e "  ${DIM}No connections yet. The relay may still be starting.${NC}${EL}"
                [ "$has_bridge" = "true" ] && echo -e "  ${DIM}New bridges can take hours to receive clients from Tor's distributor.${NC}${EL}"
            elif [ "$has_bridge" = "true" ]; then
                echo -e "  ${DIM}Bridge clients are counted by Tor over 24 hours and rounded up to a multiple of 8.${NC}${EL}"
            fi
        fi

        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            echo -e "${EL}"
            echo -e "${CYAN}═══ Snowflake Proxy (WebRTC) ═══${NC}${EL}"
            if [ -s "$_dir/sf_stats" ]; then
                local _sf_conns _sf_in _sf_out
                read -r _sf_conns _sf_in _sf_out < "$_dir/sf_stats"
                echo -e "  Total connections: ${GREEN}${_sf_conns}${NC}  Traffic: ↓ $(format_bytes $_sf_in)  ↑ $(format_bytes $_sf_out)${EL}"
                echo -e "${EL}"
                local cnt cc
                while IFS='|' read -r cnt cc; do echo "$cnt|$(country_code_to_name "$cc")"; done < "$_dir/sf_countries" \
                    | print_country_table "Conns" "$MAGENTA" 5 \
                    || echo -e "  ${DIM}No Snowflake clients yet. Waiting for broker to assign connections...${NC}${EL}"
            else
                echo -e "  Status: ${RED}Stopped${NC}${EL}"
            fi
        fi
        if [ -z "$(relay_ids)" ] && [ "$SNOWFLAKE_ENABLED" != "true" ]; then
            echo -e "  ${DIM}The enabled proxies do not report countries.${NC}${EL}"
        fi
        rm -rf "$_dir" 2>/dev/null

        echo -e "${EL}"
        echo -ne "${BOLD}Refreshes every 15 seconds. Press any key to return...${NC}${EL}"
        } | screen_fit
        screen_clear_rest
        screen_wait 14 && break
    done
    screen_close
}

#═══════════════════════════════════════════════════════════════════════
# Background Tracker Service (Phase 3)
#═══════════════════════════════════════════════════════════════════════

# Functions the background services share with this script. They are copied into the
# generated scripts, so there is only one version of each.
_SHARED_FUNCTIONS=(
    config_sync_from_globals log_json log_info log_success log_warn log_error
    validate_port valid_cpus valid_memory valid_domain
    container_running container_exists format_bytes format_duration escape_md country_code_to_name
    get_cpu_cores is_ipv4 get_public_ip load_public_ip read_settings_file normalize_settings load_settings
    relay_ids get_container_name get_container_controlport get_container_relay_type is_webtunnel_running
    get_snowflake_name get_snowflake_metrics_port count_snowflake_running is_snowflake_running
    get_snowflake_stats get_snowflake_instance_stats get_snowflake_country_stats
    is_unbounded_running get_unbounded_stats is_mtproxy_running get_mtproxy_stats
    get_mtproxy_link_https
    get_nc_cmd clear_relay_cache read_cache write_cache get_control_cookie controlport_query
    parse_traffic_read parse_traffic_written count_circuits count_connections
    get_tor_traffic get_tor_circuits get_tor_connections get_tor_fingerprint get_volume_name
    get_tor_clients_seen get_relay_peer_countries get_container_uptime_secs get_container_stats
    calc_uptime_pct
    telegram_api telegram_send_message telegram_send_photo_file telegram_notify_mtproxy_started
    telegram_build_report_text
)

# Start of a generated background script: constants, defaults and shared functions
print_shared_code() {
    local v
    echo '#!/bin/bash'
    echo "# Generated by torware.sh v${VERSION}. Changes are overwritten: edit torware.sh instead."
    cat << 'EOF'
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] || { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
    echo "Error: bash 4.2+ is required" >&2
    exit 1
fi
umask 077
declare -A CONFIG
RED='' GREEN='' YELLOW='' BLUE='' CYAN='' MAGENTA='' BOLD='' DIM='' NC=''
_PUBLIC_IP="" _PUBLIC_IP_TS=0
EOF
    for v in VERSION INSTALL_DIR STATS_DIR SNOWFLAKE_IMAGE MTPROXY_IMAGE UNBOUNDED_CONTAINER MTPROXY_CONTAINER WEBTUNNEL_CONTAINER WEBTUNNEL_WEB_CONTAINER; do
        printf '%s=%q\n' "$v" "${!v}"
    done
    # Values for settings that an older settings.conf does not have
    cat << 'EOF'
RELAY_TYPE=bridge CONTAINER_COUNT=1 CONTROLPORT_BASE=9051 DATA_CAP_GB=0
SNOWFLAKE_ENABLED=false SNOWFLAKE_COUNT=1 UNBOUNDED_ENABLED=false MTPROXY_ENABLED=false
WEBTUNNEL_ENABLED=false WEBTUNNEL_WEB=caddy WEBTUNNEL_DOMAIN=
TELEGRAM_ENABLED=false TELEGRAM_INTERVAL=6 TELEGRAM_START_HOUR=0
TELEGRAM_ALERTS_ENABLED=true TELEGRAM_DAILY_SUMMARY=true TELEGRAM_WEEKLY_SUMMARY=true

EOF
    declare -f "${_SHARED_FUNCTIONS[@]}"
}

# Write a generated script (stdin) in one step, so that a full disk cannot leave half of it
install_generated_script() {
    local dest="$1" tmp
    tmp=$(mktemp "${dest}.XXXXXX") || return 1
    if cat > "$tmp" && bash -n "$tmp" 2>/dev/null && [ "$(tail -n 1 "$tmp")" = "# End of script" ]; then
        chmod 700 "$tmp" && mv "$tmp" "$dest" && return 0
    fi
    rm -f "$tmp"
    log_error "Could not write $dest (disk full?)"
    return 1
}

regenerate_tracker_script() {
    mkdir -p "$STATS_DIR"
    chmod 700 "$STATS_DIR" 2>/dev/null || true
    # Older versions kept the addresses of connected peers here
    rm -f "$STATS_DIR/cumulative_ips" "$STATS_DIR/geoip_cache" 2>/dev/null

    { print_shared_code; cat << 'TRACKER_EOF'

#───────────────────────────────────────────────────────────────────────
# Tracker: records traffic, countries and uptime every 30 seconds
#───────────────────────────────────────────────────────────────────────

# Last counter value per source ("relay1 123 456"), kept on disk: the counters
# only go back to zero when a container restarts, not when the tracker does.
declare -A prev_in prev_out
load_counters() {
    local name in out
    while read -r name in out; do
        [[ "$in" =~ ^[0-9]+$ ]] && [[ "$out" =~ ^[0-9]+$ ]] || continue
        prev_in[$name]=$in
        prev_out[$name]=$out
    done < "$STATS_DIR/tracker_counters"
}

# Replace a file with stdin, but only if all of it could be written
replace_file() {
    local tmp="$1.tmp"
    if { cat && echo "#"; } > "$tmp" 2>/dev/null && [ "$(tail -n 1 "$tmp")" = "#" ]; then
        # "#" proves the write was complete; it is not part of the data
        sed -i '$d' "$tmp" && mv "$tmp" "$1" && return 0
    fi
    rm -f "$tmp"
    return 1
}

# Sets d_in and d_out to the traffic since the last look
take_delta() {
    local name="$1" in="$2" out="$3"
    d_in=$((in - ${prev_in[$name]:-0}))
    d_out=$((out - ${prev_out[$name]:-0}))
    # Smaller than before: the container was restarted
    [ "$d_in" -ge 0 ] || d_in=$in
    [ "$d_out" -ge 0 ] || d_out=$out
    prev_in[$name]=$in
    prev_out[$name]=$out
    sum_in=$((sum_in + d_in))
    sum_out=$((sum_out + d_out))
}

# "count|country" of the clients or peers of one relay
relay_countries() {
    local entry
    if [ "$(get_container_relay_type "$1")" = "bridge" ]; then
        for entry in $(get_tor_clients_seen "$1" | tr ',' ' '); do
            [[ "${entry#*=}" =~ ^[0-9]+$ ]] && echo "${entry#*=}|$(country_code_to_name "${entry%%=*}")"
        done
    else
        get_relay_peer_countries "$1" | sort | uniq -c | sed 's/^ *\([0-9]*\) /\1|/'
    fi
}

# A changed home IP makes the relay unreachable until Tor announces the new one
update_address() {
    local i port cur
    load_public_ip || return 0
    for i in $(relay_ids); do
        container_running "$(get_container_name "$i")" || continue
        port=$(get_container_controlport "$i")
        cur=$(controlport_query "$port" "GETCONF Address" | sed -n 's/^250 Address=\(.*\)$/\1/p')
        if is_ipv4 "$cur" && [ "$cur" != "$_PUBLIC_IP" ]; then
            controlport_query "$port" "SETCONF Address=$_PUBLIC_IP" >/dev/null && log_info "$(get_container_name "$i"): public IP changed, Tor was told the new address"
        fi
    done
}

track_once() {
    local i traffic in out countries snapshot="" by_country="" d_in d_out sum_in=0 sum_out=0
    for i in $(relay_ids); do
        container_running "$(get_container_name "$i")" || continue
        countries=$(relay_countries "$i")
        [ -n "$countries" ] && snapshot+=$(echo "$countries" | awk -F'|' -v t="$(get_container_relay_type "$i")" '{print "UP|" $2 "|" $1 "|" t}')$'\n'

        # No answer is not the same as no traffic
        traffic=$(controlport_query "$(get_container_controlport "$i")" "GETINFO traffic/read" "GETINFO traffic/written")
        in=$(echo "$traffic" | parse_traffic_read)
        out=$(echo "$traffic" | parse_traffic_written)
        [ -n "$in" ] && [ -n "$out" ] || continue
        take_delta "relay$i" "$in" "$out"
        # Tor does not say how much each country used: divide by number of clients
        [ -n "$countries" ] && by_country+=$(echo "$countries" | awk -F'|' -v i="$d_in" -v o="$d_out" '
            {n[$2]+=$1; t+=$1} END {if (t>0) for (c in n) printf "%s|%.0f|%.0f\n", c, i*n[c]/t, o*n[c]/t}')$'\n'
    done
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        for i in $(seq 1 "${SNOWFLAKE_COUNT:-1}"); do
            container_running "$(get_snowflake_name "$i")" || continue
            # A zero counts too: it shows that the container was restarted
            traffic=$(get_snowflake_instance_stats "$i") || continue
            read -r _ in out <<< "$traffic"
            take_delta "snowflake$i" "$in" "$out"
        done
    fi
    if [ "$MTPROXY_ENABLED" = "true" ] && is_mtproxy_running && traffic=$(get_mtproxy_stats); then
        read -r in out <<< "$traffic"
        take_delta "mtproxy" "$in" "$out"
    fi

    printf '%s' "$snapshot" | replace_file "$STATS_DIR/tracker_snapshot"
    [ $((sum_in + sum_out)) -gt 0 ] || return 0

    # country|bytes in|bytes out, all time
    { cat "$STATS_DIR/cumulative_data" 2>/dev/null; printf '%s' "$by_country"; } | awk -F'|' '
        $1 != "" {i[$1]+=$2; o[$1]+=$3} END {for (c in i) printf "%s|%.0f|%.0f\n", c, i[c], o[c]}' | replace_file "$STATS_DIR/cumulative_data"
    # bytes in|bytes out, all time
    { cat "$STATS_DIR/traffic_totals" 2>/dev/null; echo "$sum_in|$sum_out"; } | awk -F'|' '
        {i+=$1; o+=$2} END {printf "%.0f|%.0f\n", i, o}' | replace_file "$STATS_DIR/traffic_totals"
    # hours since 1970|bytes in|bytes out, last 8 days
    { cat "$STATS_DIR/bandwidth_history" 2>/dev/null; echo "$(( $(date +%s) / 3600 ))|$sum_in|$sum_out"; } | awk -F'|' '
        $1 ~ /^[0-9]+$/ {i[$1]+=$2; o[$1]+=$3} END {for (h in i) printf "%d|%.0f|%.0f\n", h, i[h], o[h]}' | sort -n | tail -n 192 | replace_file "$STATS_DIR/bandwidth_history"
    for i in "${!prev_in[@]}"; do echo "$i ${prev_in[$i]} ${prev_out[$i]}"; done | replace_file "$STATS_DIR/tracker_counters"
}

# time|running containers, once a minute for 8 days
track_uptime() {
    local i running=0 lines log_file="$STATS_DIR/uptime_log"
    for i in $(relay_ids); do
        container_running "$(get_container_name "$i")" && running=$((running + 1))
    done
    [ "$SNOWFLAKE_ENABLED" = "true" ] && running=$((running + $(count_snowflake_running)))
    [ "$UNBOUNDED_ENABLED" = "true" ] && is_unbounded_running && running=$((running + 1))
    [ "$MTPROXY_ENABLED" = "true" ] && is_mtproxy_running && running=$((running + 1))
    echo "$(date +%s)|${running}" >> "$log_file"
    lines=$(wc -l < "$log_file")
    [ "$lines" -le 12000 ] || tail -n 11520 "$log_file" | replace_file "$log_file"
}

mkdir -p "$STATS_DIR"
[ -f "$STATS_DIR/tracker_counters" ] && load_counters
cycle=0
while true; do
    # On an unreadable file the last good settings stay in use
    load_settings
    track_once
    [ $((cycle % 2)) -eq 0 ] && track_uptime
    [ $((cycle % 30)) -eq 29 ] && update_address
    cycle=$((cycle + 1))
    sleep 30
done
# End of script
TRACKER_EOF
    } | install_generated_script "$INSTALL_DIR/torware-tracker.sh"
}

# Install and (re)start a background service for a generated script
start_service_script() {
    local name="$1" description="$2"
    local script="$INSTALL_DIR/${name}.sh"
    if has_systemd; then
        # Wants, not Requires: it must come back by itself after a Docker upgrade
        cat > "/etc/systemd/system/${name}.service" << EOF
[Unit]
Description=${description}
Wants=docker.service network-online.target
After=docker.service network-online.target

[Service]
Type=simple
ExecStart=/bin/bash "${script}"
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload 2>/dev/null || true
        systemctl enable "${name}.service" &>/dev/null || true
        systemctl restart "${name}.service" 2>/dev/null || true
        sleep 1
        systemctl is-active "${name}.service" &>/dev/null
    else
        stop_service_script "$name"
        setsid nohup bash "$script" >/dev/null 2>&1 < /dev/null &
        sleep 1
        pgrep -f "bash ${script}" &>/dev/null
    fi
}

stop_service_script() {
    if has_systemd; then
        systemctl stop "$1.service" 2>/dev/null || true
    fi
    pkill -f "bash ${INSTALL_DIR}/$1.sh" 2>/dev/null || true
}

setup_tracker_service() {
    regenerate_tracker_script || return 1
    if start_service_script torware-tracker "Torware Traffic Tracker"; then
        log_success "Tracker service started"
    else
        log_warn "Tracker service did not start. Statistics by country and over time will be missing."
        return 1
    fi
}

stop_tracker_service() {
    stop_service_script torware-tracker
}

# Without systemd nothing starts the background scripts at boot, so "torware start" does
start_background_scripts() {
    has_systemd && return 0
    [ -f "$INSTALL_DIR/torware-tracker.sh" ] && start_service_script torware-tracker
    [ "$TELEGRAM_ENABLED" = "true" ] && [ -f "$INSTALL_DIR/torware-telegram.sh" ] && start_service_script torware-telegram
    return 0
}

#═══════════════════════════════════════════════════════════════════════
# Bandwidth History & Graphs
#═══════════════════════════════════════════════════════════════════════

# Share of the last $1 seconds in which something was running
calc_uptime_pct() {
    # There is a line about every minute. Longer gaps mean that this machine was off.
    awk -F'|' -v now="$(date +%s)" -v len="${1:-86400}" '
        function add(until) { if (up) { d = until - last; s += (d > 180) ? 60 : d } }
        BEGIN { from = now - len }
        $1 !~ /^[0-9]+$/ { next }
        $1 < from { seen = 1; next }
        { if (!n++) start = seen ? from : $1; else add($1); last = $1; up = ($2 > 0) }
        END { if (n) add(now); if (now > start && n) { p = s * 100 / (now - start); printf "%.1f", (p > 100 ? 100 : p) } else print (up ? 100 : 0) }
    ' "$STATS_DIR/uptime_log" 2>/dev/null || echo 0
}

# Bar graph of "label|value" lines from stdin
draw_ascii_graph() {
    local title="$1" width="$2" data max label value
    data=$(cat)
    max=$(echo "$data" | awk -F'|' '$2+0 > m {m=$2+0} END {printf "%.0f", m}')
    echo -e "  ${BOLD}${title}${NC}"
    while IFS='|' read -r label value; do
        echo -e "  ${label} │${GREEN}$(bar $(( max > 0 ? value * width / max : 0 )) "$width")${NC}│ $(format_bytes "$value")"
    done <<< "$data"
    echo ""
}

show_bandwidth_graphs() {
    load_settings || return 1
    local history_file="$STATS_DIR/bandwidth_history"

    if [ ! -s "$history_file" ]; then
        echo -e "  ${YELLOW}No bandwidth history available yet.${NC}"
        echo -e "  ${DIM}The tracker records it from the first traffic on. Check back later.${NC}"
        return 0
    fi

    echo ""
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              📊 BANDWIDTH GRAPHS (Last 24h)                   ${NC}"
    echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
    echo ""

    # Every hour of the last day, also those without traffic
    local now=$(( $(date +%s) / 3600 )) h down="" up="" label values
    for h in $(seq $((now - 23)) "$now"); do
        label=$(date -d "@$((h * 3600))" '+%H:%M' 2>/dev/null || date -r $((h * 3600)) '+%H:%M' 2>/dev/null)
        values=$(awk -F'|' -v h="$h" '$1 == h {i=$2; o=$3} END {printf "%.0f|%.0f", i, o}' "$history_file")
        down+="${label}|${values%|*}"$'\n'
        up+="${label}|${values#*|}"$'\n'
    done
    printf '%s' "$down" | draw_ascii_graph "Download Traffic (hourly)" 35
    printf '%s' "$up" | draw_ascii_graph "Upload Traffic (hourly)" 35

    local total_down total_up
    total_down=$(printf '%s' "$down" | awk -F'|' '{s+=$2} END {printf "%.0f", s}')
    total_up=$(printf '%s' "$up" | awk -F'|' '{s+=$2} END {printf "%.0f", s}')
    echo -e "  ${BOLD}24h Summary:${NC}"
    echo -e "    Download: ${GREEN}$(format_bytes $total_down)${NC}"
    echo -e "    Upload:   ${GREEN}$(format_bytes $total_up)${NC}"
    echo -e "    Total:    ${GREEN}$(format_bytes $((total_down + total_up)))${NC}"
    if [ -s "$STATS_DIR/traffic_totals" ]; then
        local all_in all_out
        IFS='|' read -r all_in all_out < "$STATS_DIR/traffic_totals"
        echo -e "    All time: ${GREEN}$(format_bytes $((all_in + all_out)))${NC}"
    fi
    echo ""
}

#═══════════════════════════════════════════════════════════════════════
# Telegram Integration (Phase 4)
#═══════════════════════════════════════════════════════════════════════

# Call a Bot API method and print the reply. The token goes through a private file,
# not the command line, where every user of the machine could read it.
telegram_api() {
    local method="$1"
    shift
    [ -n "$TELEGRAM_BOT_TOKEN" ] || return 1
    # The address has the token in it: not on the command line, where every user can
    # see it, and not in a file, which would stay behind if this process is stopped
    curl -s --connect-timeout 10 --max-time 20 --max-filesize 10485760 \
        -K <(printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TELEGRAM_BOT_TOKEN" "$method") "$@" 2>/dev/null
}

telegram_send_message() {
    { [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; } && return 1
    local label response text
    label=$(escape_md "${TELEGRAM_SERVER_LABEL:-$(hostname 2>/dev/null || echo Torware)}")
    load_public_ip
    # The backslash keeps Telegram from reading "[...]" as the start of a link
    text="\\[${label}${_PUBLIC_IP:+ | ${_PUBLIC_IP}}] $1"
    # Telegram refuses more than 4096 characters
    [ ${#text} -le 4096 ] || text="${text:0:4090}..."

    # Text over stdin: it can have the MTProxy secret in it
    response=$(printf '%s' "$text" | telegram_api sendMessage \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text@-" \
        --data-urlencode "parse_mode=Markdown") || return 1
    [[ "$response" == *'"ok":true'* ]] && return 0
    # Broken formatting must not swallow an alert: send it as plain text
    [[ "$response" == *"can't parse entities"* ]] || return 1
    response=$(printf '%s' "${text//\\/}" | telegram_api sendMessage \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text@-") || return 1
    [[ "$response" == *'"ok":true'* ]]
}

telegram_send_photo_file() {
    local response
    response=$(telegram_api sendPhoto \
        --form-string "chat_id=${TELEGRAM_CHAT_ID}" \
        --form-string "caption=$2" \
        -F "photo=@$1;type=image/png") || return 1
    [[ "$response" == *'"ok":true'* ]]
}

telegram_notify_mtproxy_started() {
    { [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; } && return 0
    [ "$TELEGRAM_ENABLED" != "true" ] && return 0
    [ "$MTPROXY_ENABLED" != "true" ] && return 0
    [ -n "$MTPROXY_SECRET" ] || return 1
    load_public_ip || return 1

    # No tg://proxy or t.me/proxy link in the text: Telegram bans bots that send them.
    # The QR code is made here. An online QR service would learn the proxy and its secret.
    local qr_file="" hint="Install qrencode on the server to get a QR code too." rc=0
    if command -v qrencode &>/dev/null && qr_file=$(mktemp "${TMPDIR:-/tmp}/.tg_qr.XXXXXX"); then
        if printf '%s' "$(get_mtproxy_link_https "$_PUBLIC_IP")" | qrencode -t PNG -s 8 -o "$qr_file" 2>/dev/null; then
            hint="Or scan the QR code in the next message."
        else
            rm -f "$qr_file"
            qr_file=""
        fi
    fi

    telegram_send_message "📱 *MTProxy is running*

Server: \`${_PUBLIC_IP}\`
Port: \`${MTPROXY_PORT}\`
Secret: \`${MTPROXY_SECRET}\`

In Telegram: Settings → Data and Storage → Proxy → Add Proxy → MTProto. ${hint}" || rc=1

    if [ -n "$qr_file" ]; then
        [ "$rc" -ne 0 ] || telegram_send_photo_file "$qr_file" "📱 MTProxy QR code: scan it with the camera of the phone" || rc=1
        rm -f "$qr_file"
    fi
    return $rc
}

# Find who wrote to the bot last. Sets TELEGRAM_CHAT_ID and _TG_CHAT_NAME.
telegram_get_chat_id() {
    local response found=""
    response=$(telegram_api getUpdates) || return 1
    [[ "$response" == *'"ok":true'* ]] || return 1

    if command -v python3 &>/dev/null; then
        found=$(python3 -c '
import json, sys
try:
    for u in reversed(json.load(sys.stdin).get("result", [])):
        chat = (u.get("message") or u.get("my_chat_member") or {}).get("chat")
        if chat:
            name = chat.get("title") or " ".join(filter(None, [chat.get("first_name"), chat.get("last_name")]))
            if chat.get("username"): name += " @" + chat["username"]
            print(chat["id"], "".join(c for c in name if c.isprintable())[:60])
            break
except Exception: pass
' <<< "$response" 2>/dev/null)
    fi
    # Fallback: grep extraction
    if [ -z "$found" ]; then
        found=$(echo "$response" | grep -oE '"chat"[[:space:]]*:[[:space:]]*\{[[:space:]]*"id"[[:space:]]*:[[:space:]]*-?[0-9]+' | grep -oE -- '-?[0-9]+$' | tail -1)
    fi
    [[ "$found" =~ ^(-?[0-9]+)\ ?(.*)$ ]] || return 1
    TELEGRAM_CHAT_ID="${BASH_REMATCH[1]}"
    _TG_CHAT_NAME="${BASH_REMATCH[2]}"
}

telegram_test_message() {
    telegram_send_message "✅ *Torware Monitor Connected!*

🧅 This server helps people in censored regions reach the open internet.

📬 *What this bot sends every ${TELEGRAM_INTERVAL:-6}h:*
Container status, uptime, circuits, CPU/RAM, traffic and fingerprints.

⚠️ *Alerts:*
High CPU, high RAM, all containers down, or no connections for 2+ hours.

🎮 Send /tor\_help to see all commands.

$(telegram_build_report_text)"
}

telegram_build_report_text() {
    local report="📊 *Torware Status Report*"$'\n'
    report+="🕐 $(date '+%Y-%m-%d %H:%M %Z')"$'\n'

    local i cname rb wb n running=0 uptime=0 up fps="" total_containers=0 name
    local total_read=0 total_written=0 total_circuits=0 total_conns=0
    for i in $(relay_ids); do
        total_containers=$((total_containers + 1))
        cname=$(get_container_name $i)
        container_running "$cname" || continue
        running=$((running + 1))
        up=$(get_container_uptime_secs "$cname")
        [ "$up" -gt "$uptime" ] && uptime=$up
        read -r rb wb <<< "$(get_tor_traffic $i)"
        total_read=$((total_read + rb))
        total_written=$((total_written + wb))
        total_circuits=$((total_circuits + $(get_tor_circuits $i)))
        total_conns=$((total_conns + $(get_tor_connections $i)))
        n=$(get_tor_fingerprint $i 2>/dev/null)
        name="C${i} \\[$(get_container_relay_type $i)]"
        [ "$i" = "webtunnel" ] && name="WebTunnel"
        [ -n "$n" ] && fps+="🆔 ${name}: \`${n}\`"$'\n'
    done

    local proxies="" sf_conns sf_in sf_out ub_live ub_total mtp_in mtp_out
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        total_containers=$((total_containers + ${SNOWFLAKE_COUNT:-1}))
        n=$(count_snowflake_running)
        running=$((running + n))
        if [ "$n" -gt 0 ]; then
            read -r sf_conns sf_in sf_out <<< "$(get_snowflake_stats)"
            total_read=$((total_read + sf_in))
            total_written=$((total_written + sf_out))
            proxies+="❄ Snowflake: ${sf_conns} connections, $(format_bytes $((sf_in + sf_out)))"$'\n'
        else
            proxies+="❄ Snowflake: 🔴 stopped"$'\n'
        fi
    fi
    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
        total_containers=$((total_containers + 1))
        if is_unbounded_running; then
            running=$((running + 1))
            # Unbounded does not report traffic
            read -r ub_live ub_total <<< "$(get_unbounded_stats)"
            proxies+="🌐 Unbounded: ${ub_live} live, ${ub_total} served"$'\n'
        else
            proxies+="🌐 Unbounded: 🔴 stopped"$'\n'
        fi
    fi
    if [ "$MTPROXY_ENABLED" = "true" ]; then
        total_containers=$((total_containers + 1))
        if is_mtproxy_running; then
            running=$((running + 1))
            read -r mtp_in mtp_out <<< "$(get_mtproxy_stats)"
            total_read=$((total_read + mtp_in))
            total_written=$((total_written + mtp_out))
            proxies+="📱 MTProxy: $(format_bytes $((mtp_in + mtp_out)))"$'\n'
        else
            proxies+="📱 MTProxy: 🔴 stopped"$'\n'
        fi
    fi

    [ "$uptime" -gt 0 ] && report+="⏱ Uptime: $(format_duration $uptime)"$'\n'
    report+="📦 Containers: ${running}/${total_containers} running"$'\n'
    [ -n "$(relay_ids)" ] && report+="🔗 Circuits: ${total_circuits} | Connections: ${total_conns}"$'\n'
    report+="📊 Traffic: ↓ $(format_bytes $total_read) ↑ $(format_bytes $total_written)"$'\n'
    report+="$proxies"
    [ -s "$STATS_DIR/uptime_log" ] && report+="📈 Availability: $(calc_uptime_pct 86400)% (24h)"$'\n'

    # Our CPU share of the whole machine, and RAM of the machine
    local cpu ram
    cpu=$(get_container_stats 2>/dev/null | awk -v c="$(get_cpu_cores)" '{printf "%.1f%%", $1 / c}')
    ram=$(awk 'function show(k) { return k >= 1048576 ? sprintf("%.1fGiB", k/1048576) : sprintf("%.0fMiB", k/1024) }
        /^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {if (t) print show(t-a) " / " show(t)}' /proc/meminfo 2>/dev/null)
    report+="🖥 CPU: ${cpu:-?} | RAM: ${ram:-?}"$'\n'
    printf '%s' "${report}${fps}"
}

set_telegram_start_hour() {
    [[ "$1" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$1))" -le 23 ] || return 1
    TELEGRAM_START_HOUR=$((10#$1))
}

telegram_setup_wizard() {
    # Nothing is saved before the bot works, so every way out goes back to the file.
    # The service must not run meanwhile: it would fetch the /start message first.
    _tg_cancel() {
        trap - INT
        load_settings
        telegram_start_notify
        [ -z "$1" ] || { echo -e "  ${RED}$1${NC}"; pause "Press any key..."; }
    }
    trap '_tg_cancel; echo ""; return 1' INT
    telegram_stop_notify
    if ! command -v python3 &>/dev/null; then
        detect_os >/dev/null
        log_info "Installing python3 (the bot reads its messages with it)..."
        install_package python3 >/dev/null 2>&1 || log_warn "Could not install python3. Reports work, but bot commands will not."
    fi
    clear
    echo -e "${CYAN}══════════════════════════════════════════════════════════════════${NC}"
    echo -e "              ${BOLD}TELEGRAM NOTIFICATIONS SETUP${NC}"
    echo -e "${CYAN}══════════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${BOLD}Step 1: Create a Telegram Bot${NC}"
    echo -e "  ${CYAN}─────────────────────────────${NC}"
    echo -e "  1. Open Telegram and search for ${BOLD}@BotFather${NC}"
    echo -e "  2. Send ${YELLOW}/newbot${NC}"
    echo -e "  3. Choose a name (e.g. \"My Tor Monitor\")"
    echo -e "  4. Choose a username (e.g. \"my_tor_relay_bot\")"
    echo -e "  5. BotFather will give you a token like:"
    echo -e "     ${YELLOW}123456789:ABCdefGHIjklMNOpqrsTUVwxyz${NC}"
    echo ""
    echo -e "  ${BOLD}Recommended:${NC} Send these commands to @BotFather:"
    echo -e "     ${YELLOW}/setjoingroups${NC} → Disable (prevents adding to groups)"
    echo -e "     ${YELLOW}/setprivacy${NC}   → Enable (limits message access)"
    echo ""
    echo -e "  ${YELLOW}⚠ OPSEC Note:${NC} Enabling Telegram notifications creates"
    echo -e "  outbound connections to api.telegram.org from this server."
    echo -e "  This traffic may be visible to your network provider."
    echo ""
    read -p "  Enter your bot token: " TELEGRAM_BOT_TOKEN < /dev/tty || { _tg_cancel; return 1; }
    echo ""
    TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN//[[:space:]]/}"
    if [ -z "$TELEGRAM_BOT_TOKEN" ]; then
        _tg_cancel "No token entered. Setup cancelled."; return 1
    fi

    # Validate token format
    if ! [[ "$TELEGRAM_BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        _tg_cancel "Invalid token format. Should be like: 123456789:ABCdefGHI..."; return 1
    fi

    # Validate token is a real bot by calling getMe
    echo -ne "  Verifying bot token... "
    local _me_resp
    _me_resp=$(telegram_api getMe)
    if [[ "$_me_resp" == *'"ok":true'* ]]; then
        echo -e "${GREEN}✓ Valid${NC}"
    elif [[ "$_me_resp" == *'"error_code":401'* ]] || [[ "$_me_resp" == *'"error_code":404'* ]]; then
        echo -e "${RED}✗ Invalid token${NC}"
        _tg_cancel "Telegram does not know this token. Please check it and try again."; return 1
    else
        echo -e "${RED}✗ No answer${NC}"
        _tg_cancel "Could not reach api.telegram.org from this server (is it blocked here?). Try again later."; return 1
    fi

    echo ""
    echo -e "  ${BOLD}Step 2: Get Your Chat ID${NC}"
    echo -e "  ${CYAN}────────────────────────${NC}"
    echo -e "  1. Open your new bot in Telegram"
    echo -e "  2. Send it the message: ${YELLOW}/start${NC}"
    echo -e ""
    echo -e "  ${YELLOW}Important:${NC} You MUST send ${BOLD}/start${NC} to the bot first!"
    echo -e "  The bot cannot respond to you until you do this."
    echo -e ""
    echo -e "  3. Press Enter here when done..."
    echo ""
    read -p "  Press Enter after sending /start to your bot... " < /dev/tty || { _tg_cancel; return 1; }

    echo -ne "  Detecting chat ID... "
    local attempts=0
    TELEGRAM_CHAT_ID=""
    _TG_CHAT_NAME=""
    while [ $attempts -lt 3 ] && [ -z "$TELEGRAM_CHAT_ID" ]; do
        if telegram_get_chat_id; then
            break
        fi
        attempts=$((attempts + 1))
        sleep 2
    done

    if [ -z "$TELEGRAM_CHAT_ID" ]; then
        echo -e "${RED}✗ Could not auto-detect chat ID${NC}"
        echo ""
        echo -e "  ${BOLD}You can enter it manually:${NC}"
        echo -e "  ${CYAN}────────────────────────────${NC}"
        echo -e "  Option 1: Send /start to your bot, then press Enter to retry"
        echo -e "  Option 2: Find your chat ID via @userinfobot on Telegram"
        echo -e "            and enter it below"
        echo ""
        read -p "  Enter chat ID (or press Enter to retry): " _manual_chatid < /dev/tty || true
        if [ -z "$_manual_chatid" ]; then
            # Retry detection
            echo -ne "  Retrying detection... "
            attempts=0
            while [ $attempts -lt 5 ] && [ -z "$TELEGRAM_CHAT_ID" ]; do
                if telegram_get_chat_id; then
                    break
                fi
                attempts=$((attempts + 1))
                sleep 2
            done
        elif [[ "$_manual_chatid" =~ ^-?[0-9]+$ ]]; then
            TELEGRAM_CHAT_ID="$_manual_chatid"
        else
            echo -e "  ${RED}Invalid chat ID. Must be a number.${NC}"
        fi

        if [ -z "$TELEGRAM_CHAT_ID" ]; then
            _tg_cancel "✗ Could not get chat ID. Setup cancelled."; return 1
        fi
    fi
    echo -e "${GREEN}✓ Chat ID: ${TELEGRAM_CHAT_ID}${NC} ${_TG_CHAT_NAME}"
    # Anyone can write to a bot, and this chat gets control over the containers
    echo ""
    if [[ "$TELEGRAM_CHAT_ID" == -* ]]; then
        echo -e "  ${YELLOW}⚠ This is a group: every member can stop and start your containers.${NC}"
    fi
    local _chat_ok=""
    read -p "  Is this your chat? Only it will receive reports and can send commands. [Y/n] " _chat_ok < /dev/tty || _chat_ok="n"
    if [[ "$_chat_ok" =~ ^[Nn] ]]; then
        _tg_cancel "Setup cancelled. Send /start from the right account and try again."; return 1
    fi

    echo ""
    echo -e "  ${BOLD}Step 3: Notification Mode${NC}"
    echo -e "  ${CYAN}─────────────────────────────${NC}"
    echo -e "  1. 📬 Enable notifications (reports, alerts, summaries) ${DIM}(recommended)${NC}"
    echo -e "  2. 🔇 Bot only (no auto-notifications, manual use only)"
    echo ""
    read -p "  Choice [1-2] (default 1): " _notif_choice < /dev/tty || true

    if [ "${_notif_choice:-1}" = "2" ]; then
        # Bot only — skip interval/start hour, disable auto-notifications
        TELEGRAM_ALERTS_ENABLED=false
        TELEGRAM_DAILY_SUMMARY=false
        TELEGRAM_WEEKLY_SUMMARY=false
        TELEGRAM_INTERVAL=6
        TELEGRAM_START_HOUR=0
    else
        # Full notifications — ask interval and start hour
        TELEGRAM_ALERTS_ENABLED=true
        TELEGRAM_DAILY_SUMMARY=true
        TELEGRAM_WEEKLY_SUMMARY=true

        echo ""
        echo -e "  ${BOLD}Step 4: Notification Interval${NC}"
        echo -e "  ${CYAN}─────────────────────────────${NC}"
        echo -e "  1. Every 1 hour"
        echo -e "  2. Every 3 hours"
        echo -e "  3. Every 6 hours (recommended)"
        echo -e "  4. Every 12 hours"
        echo -e "  5. Every 24 hours"
        echo ""
        read -p "  Choice [1-5] (default 3): " ichoice < /dev/tty || true
        case "$ichoice" in
            1) TELEGRAM_INTERVAL=1 ;;
            2) TELEGRAM_INTERVAL=3 ;;
            4) TELEGRAM_INTERVAL=12 ;;
            5) TELEGRAM_INTERVAL=24 ;;
            *) TELEGRAM_INTERVAL=6 ;;
        esac

        echo ""
        echo -e "  ${BOLD}Step 5: Start Hour${NC}"
        echo -e "  ${CYAN}─────────────────────────────${NC}"
        echo -e "  What hour should reports start? (0-23, e.g. 8 = 8:00 AM)"
        echo -e "  Reports will repeat every ${TELEGRAM_INTERVAL}h from this hour."
        echo ""
        read -p "  Start hour [0-23] (default 0): " shchoice < /dev/tty || true
        set_telegram_start_hour "$shchoice" || TELEGRAM_START_HOUR=0
    fi

    echo ""
    echo -ne "  Sending test message... "
    if ! telegram_test_message; then
        echo ""
        _tg_cancel "✗ Failed to send. Check your token and chat ID."; return 1
    fi
    echo -e "${GREEN}✓ Success!${NC}"
    TELEGRAM_ENABLED=true
    # Every bot counts its messages by itself
    grep -qF "'${TELEGRAM_BOT_TOKEN}'" "$INSTALL_DIR/settings.conf" 2>/dev/null || rm -f "$STATS_DIR/tg_offset"
    if ! save_settings; then
        _tg_cancel "✗ Settings could not be saved."; return 1
    fi
    telegram_start_notify

    trap - INT
    echo ""
    if [ "$TELEGRAM_ALERTS_ENABLED" = "true" ]; then
        echo -e "  ${GREEN}${BOLD}✓ Telegram notifications enabled!${NC}"
        echo -e "  You'll receive reports every ${TELEGRAM_INTERVAL}h starting at ${TELEGRAM_START_HOUR}:00."
    else
        echo -e "  ${GREEN}${BOLD}✓ Telegram bot connected!${NC}"
        echo -e "  Auto-notifications are off. Send /tor_status to the bot to get a report."
    fi
    echo ""
    read -n 1 -s -r -p "  Press any key to return..." < /dev/tty || true
}

telegram_generate_notify_script() {
    mkdir -p "$STATS_DIR"
    { print_shared_code; cat << 'TGEOF'

#───────────────────────────────────────────────────────────────────────
# Telegram bot: answers commands, sends reports, alerts and summaries
#───────────────────────────────────────────────────────────────────────

tg_log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
}

# Number stored in a file, or the default
read_number() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && echo "$((10#$n))" || echo "$2"
}

rotate_cumulative_data() {
    local data_file="$STATS_DIR/cumulative_data"
    local marker="$STATS_DIR/.last_rotation_month"
    local current_month last_month
    current_month=$(date '+%Y-%m')
    last_month=$(cat "$marker" 2>/dev/null)
    if [[ "$last_month" =~ ^[0-9]{4}-[0-9]{2}$ ]] && [ "$current_month" != "$last_month" ] && [ -s "$data_file" ]; then
        cp "$data_file" "${data_file}.${last_month}"
        # Keep three months
        find "$STATS_DIR" -maxdepth 1 -name 'cumulative_data.[0-9][0-9][0-9][0-9]-[0-9][0-9]' -mtime +90 -exec rm -f {} + 2>/dev/null
    fi
    [ "$current_month" = "$last_month" ] || echo "$current_month" > "$marker"
}

# Names of all containers that should be running
configured_containers() {
    local i
    for i in $(relay_ids); do get_container_name "$i"; done
    [ "$WEBTUNNEL_ENABLED" = "true" ] && [ "$WEBTUNNEL_WEB" != "own" ] && echo "$WEBTUNNEL_WEB_CONTAINER"
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        for i in $(seq 1 "${SNOWFLAKE_COUNT:-1}"); do get_snowflake_name "$i"; done
    fi
    [ "$UNBOUNDED_ENABLED" = "true" ] && echo "$UNBOUNDED_CONTAINER"
    [ "$MTPROXY_ENABLED" = "true" ] && echo "$MTPROXY_CONTAINER"
}

count_running() {
    local name n=0
    for name in $(configured_containers); do container_running "$name" && n=$((n + 1)); done
    echo "$n"
}

total_connections() {
    local i n=0
    for i in $(relay_ids); do n=$((n + $(get_tor_connections "$i"))); done
    echo "$n"
}

check_alerts() {
    [ "$TELEGRAM_ALERTS_ENABLED" != "true" ] && return
    local now cooldown=3600 stats cpu_val ram_val
    now=$(date +%s)

    # CPU as a share of the machine, RAM as a share of what the containers may use
    stats=$(get_container_stats 2>/dev/null)
    read -r cpu_val ram_val <<< "$(echo "$stats" | awk -v c="$(get_cpu_cores)" '
        function mib(s) { return s ~ /GiB/ ? s * 1024 : s + 0 }
        { printf "%.0f %.0f", $1 / c, (mib($4) > 0 ? mib($2) * 100 / mib($4) : 0) }')"

    [ "${cpu_val:-0}" -gt 90 ] && cpu_breach=$((cpu_breach + 1)) || cpu_breach=0
    if [ "$cpu_breach" -ge 3 ] && [ $((now - last_alert_cpu)) -ge $cooldown ]; then
        telegram_send_message "⚠️ *Alert: High CPU*
CPU usage at ${cpu_val}% for 3+ minutes" && last_alert_cpu=$now
    fi
    [ "${ram_val:-0}" -gt 90 ] && ram_breach=$((ram_breach + 1)) || ram_breach=0
    if [ "$ram_breach" -ge 3 ] && [ $((now - last_alert_ram)) -ge $cooldown ]; then
        telegram_send_message "⚠️ *Alert: High RAM*
Containers use ${ram_val}% of their memory limit for 3+ minutes" && last_alert_ram=$now
    fi

    # All containers down. Twice in a row: a restart or update takes a moment.
    if [ "$(count_running)" -eq 0 ]; then
        down_breach=$((down_breach + 1))
        if [ "$down_breach" -ge 2 ] && [ $((now - last_alert_down)) -ge $cooldown ]; then
            telegram_send_message "🔴 *Alert: All containers down*
No Torware containers are running!" && last_alert_down=$now
        fi
        return
    fi
    down_breach=0

    # Relays without any connection for 2+ hours
    if [ -z "$(relay_ids)" ] || [ "$(total_connections)" -gt 0 ]; then
        zero_peers_since=0
    elif [ "$zero_peers_since" -eq 0 ]; then
        zero_peers_since=$now
    elif [ $((now - zero_peers_since)) -ge 7200 ] && [ $((now - last_alert_peers)) -ge $cooldown ]; then
        telegram_send_message "⚠️ *Alert: Zero connections*
The relay has had no connections for 2+ hours" && last_alert_peers=$now
    fi
}

# time|circuits|bytes since installation|running containers, once an hour for 30 days
record_snapshot() {
    local i circuits=0 bytes snap_file="$STATS_DIR/report_snapshots"
    for i in $(relay_ids); do circuits=$((circuits + $(get_tor_circuits "$i"))); done
    bytes=$(awk -F'|' '{printf "%.0f", $1 + $2}' "$STATS_DIR/traffic_totals" 2>/dev/null)
    echo "$(date +%s)|${circuits}|${bytes:-0}|$(count_running)" >> "$snap_file"
    if [ "$(wc -l < "$snap_file")" -gt 744 ]; then
        tail -n 720 "$snap_file" > "${snap_file}.tmp" && mv "${snap_file}.tmp" "$snap_file"
    fi
}

# Returns 1 if there is nothing to tell yet, 2 if it could not be sent
build_summary() {
    local period_label="$1" period_secs="$2"
    local snap_file="$STATS_DIR/report_snapshots" peak avg points bw
    [ -s "$snap_file" ] || return 1
    # Traffic is counted from the last snapshot before the period, unless the bot was off then
    read -r points peak avg bw <<< "$(awk -F'|' -v from="$(( $(date +%s) - period_secs ))" '
        $1 < from {if ($1 >= from - 7200) {first=$3; have=1} next}
        {if (!have) {first=$3; have=1} n++; s+=$2; if ($2>p) p=$2; last=$3}
        END {if (n) printf "%d %d %d %.0f", n, p, s/n, (last>first) ? last-first : 0; else print 0}' "$snap_file")"
    [ "${points:-0}" -gt 0 ] || return 1

    local msg="📋 *${period_label} Summary*"
    msg+=$'\n'"🕐 $(date '+%Y-%m-%d %H:%M %Z')"
    msg+=$'\n\n'"📊 Traffic: $(format_bytes "$bw")"
    [ -n "$(relay_ids)" ] && msg+=$'\n'"🔗 Peak circuits: ${peak} | Avg: ${avg}"
    msg+=$'\n'"⏱ Availability: $(calc_uptime_pct "$period_secs")%"

    # New countries since the last summary of the same kind
    local countries_file="$STATS_DIR/known_countries.${period_label}" current new=""
    current=$(awk -F'|' '$1 != "" {print $1}' "$STATS_DIR/cumulative_data" 2>/dev/null | sort -u)
    if [ -n "$current" ]; then
        [ -f "$countries_file" ] && new=$(comm -23 <(echo "$current") <(sort -u "$countries_file") | head -n 5 | paste -sd, | sed 's/,/, /g')
    fi
    [ -n "$new" ] && msg+=$'\n'"🆕 New countries: $(escape_md "$new")"
    telegram_send_message "$msg" || return 2
    [ -z "$current" ] || echo "$current" > "$countries_file"
}

# "🟢 2d 3h 4m" or "🔴 stopped"
container_state_text() {
    if container_running "$1"; then
        echo "🟢 up $(format_duration "$(get_container_uptime_secs "$1")")"
    else
        echo "🔴 stopped"
    fi
}

run_command() {
    local cmd="$1" i name msg action num a b c n cc
    # "/tor_status@my_bot" is how commands arrive in a group
    cmd="${cmd%%@*}"
    case "$cmd" in
        /status|/stats) cmd="/tor_status" ;;
        /start|/help) cmd="/tor_help" ;;
        /peers|/uptime|/containers|/snowflake|/unbounded|/webtunnel|/mtproxy) cmd="/tor_${cmd#/}" ;;
    esac
    if [[ "$cmd" =~ ^/tor_(start|stop|restart)_([0-9]{1,2})$ ]]; then
        action="${BASH_REMATCH[1]}"
        num=$((10#${BASH_REMATCH[2]}))
        if [ "$num" -lt 1 ] || [ "$num" -gt "${CONTAINER_COUNT:-1}" ]; then
            telegram_send_message "❌ There is no container ${num}. Configured: ${CONTAINER_COUNT:-1}."
            return
        fi
        name=$(get_container_name "$num")
        clear_relay_cache "$num"
        if [ "$action" = "start" ]; then
            docker start "$name" >/dev/null 2>&1
        else
            docker "$action" -t 35 "$name" >/dev/null 2>&1
        fi && msg="✅ Container ${num}: ${action} done" || msg="❌ Could not ${action} container ${num}. Run 'torware start' on the server."
        telegram_send_message "$msg"
        return
    fi
    case "$cmd" in
        /tor_status)
            telegram_send_message "$(telegram_build_report_text)"
            ;;
        /tor_peers)
            msg="🔗 *Current connections*"
            for i in $(relay_ids); do
                name="C${i} \\[$(get_container_relay_type "$i")]"
                [ "$i" = "webtunnel" ] && name="WebTunnel"
                msg+=$'\n'"${name}: $(get_tor_connections "$i") connections, $(get_tor_circuits "$i") circuits"
            done
            [ -z "$(relay_ids)" ] && msg="🔗 No Tor relay on this server (proxies only)."
            n=$(awk -F'|' '{c[$2]+=$3} END {for (x in c) print c[x] "|" x}' "$STATS_DIR/tracker_snapshot" 2>/dev/null | sort -t'|' -k1 -nr | head -n 5)
            if [ -n "$n" ]; then
                msg+=$'\n\n'"🗺 *Top countries:*"
                while IFS='|' read -r a b; do msg+=$'\n'"$(escape_md "$b"): ${a}"; done <<< "$n"
            fi
            telegram_send_message "$msg"
            ;;
        /tor_uptime|/tor_containers)
            msg="📦 *Containers*"
            for name in $(configured_containers); do
                msg+=$'\n'"$(escape_md "$name"): $(container_state_text "$name")"
            done
            msg+=$'\n\n'"📈 Availability: $(calc_uptime_pct 86400)% (24h)"
            [ "${CONTAINER_COUNT:-1}" -gt 0 ] && msg+=$'\n'"Manage relays: /tor\\_restart\\_1  /tor\\_stop\\_1  /tor\\_start\\_1"
            telegram_send_message "$msg"
            ;;
        /tor_snowflake)
            if [ "$SNOWFLAKE_ENABLED" != "true" ]; then
                telegram_send_message "❄ Snowflake proxy is not enabled."
                return
            fi
            read -r a b c <<< "$(get_snowflake_stats)"
            msg="❄ *Snowflake Proxy*"
            for i in $(seq 1 "${SNOWFLAKE_COUNT:-1}"); do msg+=$'\n'"$(get_snowflake_name "$i"): $(container_state_text "$(get_snowflake_name "$i")")"; done
            msg+=$'\n'"👥 Connections: ${a}"$'\n'"📊 Traffic: ↓ $(format_bytes "$b") ↑ $(format_bytes "$c")"
            n=$(get_snowflake_country_stats 2>/dev/null | head -n 5)
            if [ -n "$n" ]; then
                msg+=$'\n'"🗺 Top countries:"
                while IFS='|' read -r a cc; do msg+=$'\n'"  $(escape_md "$(country_code_to_name "$cc")"): ${a}"; done <<< "$n"
            fi
            telegram_send_message "$msg"
            ;;
        /tor_unbounded)
            if [ "$UNBOUNDED_ENABLED" != "true" ]; then
                telegram_send_message "🌐 Unbounded proxy is not enabled."
                return
            fi
            read -r a b <<< "$(get_unbounded_stats)"
            telegram_send_message "🌐 *Unbounded Proxy (Lantern)*
Status: $(container_state_text "$UNBOUNDED_CONTAINER")
👥 Live connections: ${a}
📊 All-time connections: ${b}"
            ;;
        /tor_webtunnel)
            if [ "$WEBTUNNEL_ENABLED" != "true" ]; then
                telegram_send_message "🕸 The WebTunnel bridge is not enabled."
                return
            fi
            read -r a b <<< "$(get_tor_traffic webtunnel)"
            msg="🕸 *WebTunnel Bridge*
Bridge: $(container_state_text "$WEBTUNNEL_CONTAINER")"
            [ "$WEBTUNNEL_WEB" = "own" ] || msg+=$'\n'"Web server: $(container_state_text "$WEBTUNNEL_WEB_CONTAINER")"
            telegram_send_message "${msg}
🔗 Connections: $(get_tor_connections webtunnel)
📊 Traffic: ↓ $(format_bytes "$a") ↑ $(format_bytes "$b")

The bridge line is not sent here. Get it on the server: torware bridge-line"
            ;;
        /tor_mtproxy)
            if [ "$MTPROXY_ENABLED" != "true" ]; then
                telegram_send_message "📱 MTProxy is not enabled."
                return
            fi
            read -r a b <<< "$(get_mtproxy_stats)"
            telegram_send_message "📱 *MTProxy (Telegram)*
Status: $(container_state_text "$MTPROXY_CONTAINER")
📊 Traffic: ↓ $(format_bytes "$a") ↑ $(format_bytes "$b")
🔗 Port: ${MTPROXY_PORT} | Domain: $(escape_md "$MTPROXY_DOMAIN")

Send /tor\\_mtproxy\\_qr to get the proxy details and QR code."
            ;;
        /tor_mtproxy_qr)
            if [ "$MTPROXY_ENABLED" != "true" ]; then
                telegram_send_message "📱 MTProxy is not enabled."
            elif ! is_mtproxy_running; then
                telegram_send_message "📱 MTProxy is not running. Start it first."
            else
                telegram_notify_mtproxy_started || telegram_send_message "❌ Could not send the proxy details or QR code. Run 'torware mtproxy' on the server."
            fi
            ;;
        /tor_help)
            telegram_send_message "📖 *Available Commands*
/tor\\_status — Full status report
/tor\\_peers — Connections and top countries
/tor\\_containers — State and uptime of every container
/tor\\_snowflake — Snowflake proxy details
/tor\\_unbounded — Unbounded (Lantern) proxy details
/tor\\_webtunnel — WebTunnel bridge details
/tor\\_mtproxy — MTProxy (Telegram) proxy details
/tor\\_mtproxy\\_qr — Get MTProxy details and QR code
/tor\\_restart\\_1 — Restart relay 1 (also: stop, start)
/tor\\_help — Show this help

Shortcuts: /status /peers /uptime /containers /help"
            ;;
        *)
            telegram_send_message "❓ Unknown command. Send /tor\\_help for available commands."
            ;;
    esac
}

# Wait up to 50 seconds for messages and answer them. Fails if Telegram cannot be reached.
process_commands() {
    local offset_file="$STATS_DIR/tg_offset" offset response parsed uid cmd
    offset=$(read_number "$offset_file" 0)
    response=$(telegram_api "getUpdates?offset=$((offset + 1))&limit=20&timeout=50&allowed_updates=%5B%22message%22%5D" --max-time 60) || return 1
    [[ "$response" == *'"ok":true'* ]] || return 1
    # The wait can take 50 seconds: use the settings of now. A file with a mistake changes nothing.
    load_settings
    [ "$TELEGRAM_ENABLED" = "true" ] || return 0

    # One line per update: "id" or "id command". Only the configured chat may give commands.
    parsed=$(TG_CHAT="$TELEGRAM_CHAT_ID" python3 -c '
import json, os, re, sys
for u in json.load(sys.stdin).get("result", []):
    m = u.get("message") or {}
    text = m.get("text") or ""
    cmd = re.match(r"/[A-Za-z0-9_@]{1,64}", text)
    ok = str((m.get("chat") or {}).get("id")) == os.environ["TG_CHAT"]
    print(u["update_id"], cmd.group(0) if ok and cmd else "")
' <<< "$response" 2>/dev/null) || return 1

    while read -r uid cmd; do
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        # First remember it, then run it: a command that fails must not come back for ever
        echo "$uid" > "$offset_file"
        [ -z "$cmd" ] || { tg_log "Command: $cmd"; run_command "$cmd"; }
    done <<< "$parsed"
}

# ── Start ──
mkdir -p "$STATS_DIR"
# Exit 1 so that systemd tries again
load_settings || exit 1
if [ "$TELEGRAM_ENABLED" != "true" ] || [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    tg_log "Telegram is not set up or disabled"
    exit 0
fi

cpu_breach=0 ram_breach=0 down_breach=0 zero_peers_since=0
last_alert_cpu=0 last_alert_ram=0 last_alert_down=0 last_alert_peers=0
last_minute_ts=0 last_snapshot_ts=0
daily_due=false weekly_due=false report_due=false
now_ts=$(date +%s)
# The first summaries come after a full day and week, not at once
last_daily_ts=$(read_number "$STATS_DIR/.last_daily_ts" "$now_ts"); echo "$last_daily_ts" > "$STATS_DIR/.last_daily_ts"
last_weekly_ts=$(read_number "$STATS_DIR/.last_weekly_ts" "$now_ts"); echo "$last_weekly_ts" > "$STATS_DIR/.last_weekly_ts"
last_report_ts=$(read_number "$STATS_DIR/.last_report_ts" 0)

tg_log "Telegram service started (interval=${TELEGRAM_INTERVAL}h, start_hour=${TELEGRAM_START_HOUR})"
# Not after every change of a setting, which also restarts the service
if [ $((now_ts - $(read_number "$STATS_DIR/.last_hello_ts" 0))) -ge 600 ]; then
    telegram_send_message "✅ *Telegram monitoring started*
🤖 Send /tor\\_help for commands" && echo "$now_ts" > "$STATS_DIR/.last_hello_ts"
fi
command -v python3 >/dev/null || tg_log "python3 is not installed: bot commands do not work, reports do"

while true; do
    if ! command -v python3 >/dev/null; then
        sleep 60
    elif ! process_commands; then
        sleep 30
    fi

    # On an unreadable file the last good settings stay in use
    load_settings
    [ "$TELEGRAM_ENABLED" = "true" ] && [ -n "$TELEGRAM_BOT_TOKEN" ] || exit 0

    now_ts=$(date +%s)
    [ $((now_ts - last_minute_ts)) -ge 60 ] || continue
    last_minute_ts=$now_ts
    check_alerts

    if [ $((now_ts - last_snapshot_ts)) -ge 3600 ]; then
        last_snapshot_ts=$now_ts
        record_snapshot
        rotate_cumulative_data
    fi
    # What is due stays due until Telegram has accepted it
    if [ $((now_ts - last_daily_ts)) -ge 86400 ]; then
        last_daily_ts=$now_ts
        daily_due=$TELEGRAM_DAILY_SUMMARY
        [ "$daily_due" = "true" ] || echo "$now_ts" > "$STATS_DIR/.last_daily_ts"
    fi
    if [ "$daily_due" = "true" ]; then
        build_summary "Daily" 86400
        [ $? -eq 2 ] || { daily_due=false; echo "$last_daily_ts" > "$STATS_DIR/.last_daily_ts"; }
    fi
    if [ $((now_ts - last_weekly_ts)) -ge 604800 ]; then
        last_weekly_ts=$now_ts
        weekly_due=$TELEGRAM_WEEKLY_SUMMARY
        [ "$weekly_due" = "true" ] || echo "$now_ts" > "$STATS_DIR/.last_weekly_ts"
    fi
    if [ "$weekly_due" = "true" ]; then
        build_summary "Weekly" 604800
        [ $? -eq 2 ] || { weekly_due=false; echo "$last_weekly_ts" > "$STATS_DIR/.last_weekly_ts"; }
    fi

    # Periodic report, aligned to the start hour. Not in bot-only mode.
    if [ "$TELEGRAM_ALERTS_ENABLED" = "true" ] || [ "$TELEGRAM_DAILY_SUMMARY" = "true" ] || [ "$TELEGRAM_WEEKLY_SUMMARY" = "true" ]; then
        current_hour=$((10#$(date +%H)))
        hour_diff=$(( (current_hour - TELEGRAM_START_HOUR + 24) % 24 ))
        # Less than the interval, or a report at 6:59 would skip the one at 12:00
        if [ $((hour_diff % TELEGRAM_INTERVAL)) -eq 0 ] && [ $((now_ts - last_report_ts)) -ge $((TELEGRAM_INTERVAL * 3600 - 3540)) ] && [ $((now_ts / 3600)) -ne $((last_report_ts / 3600)) ]; then
            last_report_ts=$now_ts
            report_due=true
        fi
        if [ "$report_due" = "true" ]; then
            tg_log "Sending periodic report"
            if telegram_send_message "$(telegram_build_report_text)"; then
                report_due=false
                echo "$last_report_ts" > "$STATS_DIR/.last_report_ts"
            else
                tg_log "Could not send the report. Trying again in a minute."
            fi
        fi
    fi
done
# End of script
TGEOF
    } | install_generated_script "$INSTALL_DIR/torware-telegram.sh"
}

setup_telegram_service() {
    telegram_generate_notify_script || return 1
    start_service_script torware-telegram "Torware Telegram Notifications" && return 0
    log_warn "The Telegram service did not start. See: journalctl -u torware-telegram"
    return 1
}

telegram_stop_notify() {
    stop_service_script torware-telegram
    # Clean up legacy PID-based loop if present
    if [ -f "$INSTALL_DIR/telegram_notify.pid" ]; then
        local pid=$(cat "$INSTALL_DIR/telegram_notify.pid" 2>/dev/null)
        if echo "$pid" | grep -qE '^[0-9]+$' && kill -0 "$pid" 2>/dev/null; then
            kill -- -"$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
        fi
        rm -f "$INSTALL_DIR/telegram_notify.pid"
    fi
}

telegram_start_notify() {
    if [ "$TELEGRAM_ENABLED" = "true" ] && [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
        setup_telegram_service
    fi
}

telegram_disable_service() {
    telegram_stop_notify
    if has_systemd; then
        systemctl disable torware-telegram.service &>/dev/null || true
    fi
}

show_telegram_menu() {
    while true; do
        # Reload settings from disk to reflect any changes
        load_settings || return 1
        clear
        print_header
        if [ "$TELEGRAM_ENABLED" = "true" ] && [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
            # Already configured — show management menu
            echo -e "${CYAN}─────────────────────────────────────────────────────────────────${NC}"
            echo -e "${CYAN}  TELEGRAM NOTIFICATIONS${NC}"
            echo -e "${CYAN}─────────────────────────────────────────────────────────────────${NC}"
            echo ""
            local _sh="${TELEGRAM_START_HOUR:-0}"
            local alerts_st="${GREEN}ON${NC}"
            [ "${TELEGRAM_ALERTS_ENABLED:-true}" != "true" ] && alerts_st="${RED}OFF${NC}"
            local daily_st="${GREEN}ON${NC}"
            [ "${TELEGRAM_DAILY_SUMMARY:-true}" != "true" ] && daily_st="${RED}OFF${NC}"
            local weekly_st="${GREEN}ON${NC}"
            [ "${TELEGRAM_WEEKLY_SUMMARY:-true}" != "true" ] && weekly_st="${RED}OFF${NC}"
            # Check if any notification type is active
            local _any_notif=false
            if [ "${TELEGRAM_ALERTS_ENABLED:-true}" = "true" ] || [ "${TELEGRAM_DAILY_SUMMARY:-true}" = "true" ] || [ "${TELEGRAM_WEEKLY_SUMMARY:-true}" = "true" ]; then
                _any_notif=true
            fi
            if [ "$_any_notif" = "true" ]; then
                echo -e "  Status: ${GREEN}✓ Enabled${NC} (every ${TELEGRAM_INTERVAL}h starting at ${_sh}:00)"
            else
                echo -e "  Status: ${GREEN}✓ Connected${NC} ${DIM}(bot only — no auto-notifications)${NC}"
            fi
            echo ""
            echo -e "  1. 📩 Send test message"
            if [ "$_any_notif" = "true" ]; then
                echo -e "  2. ⏱  Change interval"
            else
                echo -e "  2. 📬 Enable notifications"
            fi
            echo -e "  3. ❌ Disconnect bot"
            echo -e "  4. 🔄 Reconfigure (new bot/chat)"
            echo -e "  5. 🚨 Alerts (CPU/RAM/down):    ${alerts_st}"
            echo -e "  6. 📋 Daily summary:            ${daily_st}"
            echo -e "  7. 📊 Weekly summary:           ${weekly_st}"
            local cur_label="${TELEGRAM_SERVER_LABEL:-$(hostname 2>/dev/null || echo 'unknown')}"
            echo -e "  8. 🏷  Server label:            ${CYAN}${cur_label}${NC}"
            if [ "$MTPROXY_ENABLED" = "true" ]; then
                echo -e "  9. 📱 Send MTProxy link & QR"
            fi
            echo -e "  0. ← Back"
            echo -e "${CYAN}─────────────────────────────────────────────────────────────────${NC}"
            echo ""
            read -p "  Enter choice: " tchoice < /dev/tty || return
            case "$tchoice" in
                1)
                    echo ""
                    echo -ne "  Sending test message... "
                    if telegram_test_message; then
                        echo -e "${GREEN}✓ Sent!${NC}"
                    else
                        echo -e "${RED}✗ Failed. Check your token/chat ID.${NC}"
                    fi
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                2)
                    echo ""
                    echo -e "  Select notification interval:"
                    echo -e "  1. Every 1 hour"
                    echo -e "  2. Every 3 hours"
                    echo -e "  3. Every 6 hours (recommended)"
                    echo -e "  4. Every 12 hours"
                    echo -e "  5. Every 24 hours"
                    echo ""
                    read -p "  Choice [1-5]: " ichoice < /dev/tty || true
                    case "$ichoice" in
                        1) TELEGRAM_INTERVAL=1 ;;
                        2) TELEGRAM_INTERVAL=3 ;;
                        3) TELEGRAM_INTERVAL=6 ;;
                        4) TELEGRAM_INTERVAL=12 ;;
                        5) TELEGRAM_INTERVAL=24 ;;
                        *) echo -e "  ${RED}Invalid choice${NC}"; read -n 1 -s -r -p "  Press any key..." < /dev/tty || true; continue ;;
                    esac
                    if [ "$_any_notif" != "true" ]; then
                        # Bot-only mode — enable notifications
                        TELEGRAM_ALERTS_ENABLED=true
                        TELEGRAM_DAILY_SUMMARY=true
                        TELEGRAM_WEEKLY_SUMMARY=true
                    fi
                    echo ""
                    echo -e "  What hour should reports start? (0-23, e.g. 8 = 8:00 AM)"
                    echo -e "  Reports will repeat every ${TELEGRAM_INTERVAL}h from this hour."
                    read -p "  Start hour [0-23] (default ${TELEGRAM_START_HOUR:-0}): " shchoice < /dev/tty || true
                    [ -z "$shchoice" ] || set_telegram_start_hour "$shchoice" || log_warn "Invalid hour, keeping ${TELEGRAM_START_HOUR}"
                    save_settings && telegram_start_notify
                    echo -e "  ${GREEN}✓ Reports every ${TELEGRAM_INTERVAL}h starting at ${TELEGRAM_START_HOUR:-0}:00${NC}"
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                3)
                    TELEGRAM_ENABLED=false
                    save_settings
                    telegram_disable_service
                    echo -e "  ${GREEN}✓ Telegram notifications disabled${NC}"
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                4)
                    telegram_setup_wizard
                    ;;
                5)
                    if [ "${TELEGRAM_ALERTS_ENABLED:-true}" = "true" ]; then
                        TELEGRAM_ALERTS_ENABLED=false
                        echo -e "  ${RED}✗ Alerts disabled${NC}"
                    else
                        TELEGRAM_ALERTS_ENABLED=true
                        echo -e "  ${GREEN}✓ Alerts enabled${NC}"
                    fi
                    # The bot keeps answering commands even with all notifications off
                    save_settings
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                6)
                    if [ "${TELEGRAM_DAILY_SUMMARY:-true}" = "true" ]; then
                        TELEGRAM_DAILY_SUMMARY=false
                        echo -e "  ${RED}✗ Daily summary disabled${NC}"
                    else
                        TELEGRAM_DAILY_SUMMARY=true
                        echo -e "  ${GREEN}✓ Daily summary enabled${NC}"
                    fi
                    save_settings
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                7)
                    if [ "${TELEGRAM_WEEKLY_SUMMARY:-true}" = "true" ]; then
                        TELEGRAM_WEEKLY_SUMMARY=false
                        echo -e "  ${RED}✗ Weekly summary disabled${NC}"
                    else
                        TELEGRAM_WEEKLY_SUMMARY=true
                        echo -e "  ${GREEN}✓ Weekly summary enabled${NC}"
                    fi
                    save_settings
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                8)
                    echo ""
                    local cur_label="${TELEGRAM_SERVER_LABEL:-$(hostname 2>/dev/null || echo 'unknown')}"
                    echo -e "  Current label: ${CYAN}${cur_label}${NC}"
                    echo -e "  This label appears in all Telegram messages to identify the server."
                    echo -e "  Leave blank to use hostname ($(hostname 2>/dev/null || echo 'unknown'))"
                    echo ""
                    read -p "  New label: " new_label < /dev/tty || true
                    TELEGRAM_SERVER_LABEL="${new_label}"
                    save_settings
                    local display_label="${TELEGRAM_SERVER_LABEL:-$(hostname 2>/dev/null || echo 'unknown')}"
                    echo -e "  ${GREEN}✓ Server label set to: ${display_label}${NC}"
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                9)
                    echo ""
                    if [ "$MTPROXY_ENABLED" != "true" ]; then
                        log_warn "MTProxy is not enabled. Enable it first from the main menu."
                        read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    elif ! is_mtproxy_running; then
                        log_warn "MTProxy is not running. Start it first with 'torware start'."
                        read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    else
                        echo -ne "  Sending MTProxy link & QR code... "
                        if telegram_notify_mtproxy_started; then
                            echo -e "${GREEN}✓ Sent!${NC}"
                        else
                            echo -e "${RED}✗ Failed${NC}"
                        fi
                        read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    fi
                    ;;
                0) return ;;
            esac
        elif [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
            # Disabled but credentials exist — offer re-enable
            echo -e "${CYAN}─────────────────────────────────────────────────────────────────${NC}"
            echo -e "${CYAN}  TELEGRAM NOTIFICATIONS${NC}"
            echo -e "${CYAN}─────────────────────────────────────────────────────────────────${NC}"
            echo ""
            echo -e "  Status: ${RED}✗ Disabled${NC} (credentials saved)"
            echo ""
            echo -e "  1. ✅ Re-enable notifications (every ${TELEGRAM_INTERVAL:-6}h)"
            echo -e "  2. 🔄 Reconfigure (new bot/chat)"
            echo -e "  0. ← Back"
            echo -e "${CYAN}─────────────────────────────────────────────────────────────────${NC}"
            echo ""
            read -p "  Enter choice: " tchoice < /dev/tty || return
            case "$tchoice" in
                1)
                    TELEGRAM_ENABLED=true
                    save_settings
                    telegram_start_notify
                    echo -e "  ${GREEN}✓ Telegram notifications re-enabled${NC}"
                    read -n 1 -s -r -p "  Press any key..." < /dev/tty || true
                    ;;
                2)
                    telegram_setup_wizard
                    ;;
                0) return ;;
            esac
        else
            # Not configured — run wizard. Its settings are only there after success.
            telegram_setup_wizard
            return 0
        fi
    done
}

#═══════════════════════════════════════════════════════════════════════
# Fingerprint & Bridge Line Display
#═══════════════════════════════════════════════════════════════════════

show_fingerprint() {
    load_settings || return 1
    if [ -z "$(relay_ids)" ]; then
        log_info "Proxy-only mode: there is no relay, so there is no fingerprint."
        return 0
    fi

    echo ""
    echo -e "${CYAN}  Relay Fingerprints:${NC}"
    echo ""
    for i in $(relay_ids); do
        local fp=$(get_tor_fingerprint $i)
        local cname=$(get_container_name $i)
        local c_rtype=$(get_container_relay_type $i)
        if [ -n "$fp" ]; then
            echo -e "    ${BOLD}$cname${NC} [${c_rtype}]: $fp"
        else
            echo -e "    ${BOLD}$cname${NC} [${c_rtype}]: ${DIM}(not yet generated)${NC}"
        fi
    done
    echo ""
}

show_bridge_line() {
    load_settings || return 1

    # Check if any container is a bridge ($1: only this one)
    local ids="${1:-$(relay_ids)}"
    local any_bridge=false
    for i in $ids; do
        [ "$(get_container_relay_type $i)" = "bridge" ] && any_bridge=true
    done
    if [ "$any_bridge" = "false" ]; then
        log_warn "Bridge lines are only available for bridge relays. No bridge containers configured."
        return 1
    fi

    echo ""
    echo -e "${CYAN}  Bridge Lines (share these with users who need to bypass censorship):${NC}"
    echo ""
    for i in $ids; do
        # Skip non-bridge containers
        [ "$(get_container_relay_type $i)" != "bridge" ] && continue
        local cname=$(get_container_name $i)
        if ! container_running "$cname"; then
            echo -e "    ${BOLD}$cname:${NC} ${RED}stopped${NC} (start it with: torware start)"
            continue
        fi
        local bl=$(get_bridge_line $i)
        if [ -n "$bl" ]; then
            echo -e "    ${BOLD}$cname:${NC}"
            echo -e "    ${GREEN}$bl${NC}"
            echo ""
            # QR code if available
            if command -v qrencode &>/dev/null; then
                echo -e "    ${DIM}QR Code:${NC}"
                echo "$bl" | qrencode -t ANSIUTF8 2>/dev/null | sed 's/^/      /'
                echo ""
            fi
        else
            echo -e "    ${BOLD}$cname:${NC} ${DIM}(not yet available - relay may still be bootstrapping)${NC}"
        fi
    done
    echo -e "  ${DIM}It only works if the ports are open in your firewall and router. Test that with: torware reachable${NC}"
    echo ""
}

#═══════════════════════════════════════════════════════════════════════
# Uninstall
#═══════════════════════════════════════════════════════════════════════

uninstall() {
    echo ""
    echo -e "${RED}╔═════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${RED}║                     UNINSTALL TORWARE                       ║${NC}"
    echo -e "${RED}╠═════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${RED}║                                                             ║${NC}"
    echo -e "${RED}║  This will remove:                                          ║${NC}"
    echo -e "${RED}║  • All containers (Tor, Snowflake, Unbounded, MTProxy)      ║${NC}"
    echo -e "${RED}║  • All Docker volumes (relay data & keys)                   ║${NC}"
    echo -e "${RED}║  • Systemd/OpenRC services                                  ║${NC}"
    echo -e "${RED}║  • $(printf '%-57s' "Configuration, statistics and backups ($INSTALL_DIR)")║${NC}"
    echo -e "${RED}║  • Management CLI (/usr/local/bin/torware)                  ║${NC}"
    echo -e "${RED}║                                                             ║${NC}"
    echo -e "${RED}║  Docker itself will NOT be removed.                         ║${NC}"
    echo -e "${RED}║                                                             ║${NC}"
    echo -e "${RED}╚═════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    read -p "  Type 'yes' to confirm uninstall: " confirm < /dev/tty || true
    if [ "$confirm" != "yes" ]; then
        log_info "Uninstall cancelled."
        return 1
    fi

    # Without Docker the containers would stay, and come back with it
    if command -v docker &>/dev/null && ! docker info &>/dev/null; then
        start_docker_daemon
        if ! wait_for_docker; then
            log_error "Docker does not respond, so the containers cannot be removed. Start Docker and try again."
            return 1
        fi
    fi

    # Offer to keep backups
    local keep_backups=false
    if [ -d "$BACKUP_DIR" ] && ls "$BACKUP_DIR"/tor_keys_*.tar.gz &>/dev/null; then
        echo ""
        read -p "  Keep backup files? [Y/n] " keep_choice < /dev/tty || true
        if [[ ! "$keep_choice" =~ ^[Nn]$ ]]; then
            keep_backups=true
        fi
    fi

    echo ""
    log_info "Uninstalling Torware..."

    # Stop services
    stop_tracker_service
    telegram_stop_notify
    if has_systemd; then
        systemctl stop torware 2>/dev/null || true
        systemctl disable torware 2>/dev/null || true
        rm -f /etc/systemd/system/torware.service
        systemctl stop torware-tracker 2>/dev/null || true
        systemctl disable torware-tracker 2>/dev/null || true
        rm -f /etc/systemd/system/torware-tracker.service
        systemctl stop torware-telegram 2>/dev/null || true
        systemctl disable torware-telegram 2>/dev/null || true
        rm -f /etc/systemd/system/torware-telegram.service
        systemctl daemon-reload 2>/dev/null || true
    elif command -v rc-update &>/dev/null; then
        rc-service torware stop 2>/dev/null || true
        rc-update del torware 2>/dev/null || true
        rm -f /etc/init.d/torware
    elif [ -f /etc/init.d/torware ]; then
        service torware stop 2>/dev/null || true
        if command -v update-rc.d &>/dev/null; then
            update-rc.d torware remove 2>/dev/null || true
        elif command -v chkconfig &>/dev/null; then
            chkconfig --del torware 2>/dev/null || true
        fi
        rm -f /etc/init.d/torware
    fi

    # Stop and remove containers (always check 1-5 to catch orphaned containers)
    for i in $(seq 1 5); do
        local cname=$(get_container_name $i)
        docker stop -t 35 "$cname" &>/dev/null || true
        docker rm -f "$cname" &>/dev/null || true
    done

    # Remove volumes
    for i in $(seq 1 5); do
        local vname=$(get_volume_name $i)
        docker volume rm "$vname" &>/dev/null || true
    done

    # WebTunnel bridge and its web server
    remove_webtunnel_containers
    docker rm -f torware-reach &>/dev/null || true
    docker volume rm "$(get_volume_name webtunnel)" torware-web &>/dev/null || true

    # Stop and remove Snowflake (check up to 2 for orphaned instances)
    for _sfi in 1 2; do
        local _sfn=$(get_snowflake_name $_sfi)
        local _sfv=$(get_snowflake_volume $_sfi)
        is_own_container "$_sfn" || continue
        docker stop -t 10 "$_sfn" &>/dev/null || true
        docker rm -f "$_sfn" &>/dev/null || true
        docker volume rm "$_sfv" &>/dev/null || true
    done

    # Stop and remove Unbounded and MTProxy
    for _sfn in "$UNBOUNDED_CONTAINER" "$MTPROXY_CONTAINER"; do
        is_own_container "$_sfn" || continue
        docker stop -t 10 "$_sfn" &>/dev/null || true
        docker rm -f "$_sfn" &>/dev/null || true
    done
    docker volume rm "$UNBOUNDED_VOLUME" &>/dev/null || true

    # Remove images
    docker rmi "$BRIDGE_IMAGE" &>/dev/null || true
    docker rmi "$RELAY_IMAGE" &>/dev/null || true
    docker rmi "$SNOWFLAKE_IMAGE" &>/dev/null || true
    docker rmi "$UNBOUNDED_IMAGE" &>/dev/null || true
    docker rmi "$MTPROXY_IMAGE" &>/dev/null || true
    docker rmi "$WEBTUNNEL_IMAGE" "$WEBTUNNEL_WEB_IMAGE" &>/dev/null || true

    # Remove our own files only: INSTALL_DIR can be a folder with other things in it
    rm -f "${INSTALL_DIR:?}"/{settings.conf,torware,torware-tracker.sh,torware-telegram.sh,telegram_notify.pid}
    rm -f "${CONTAINERS_DIR:?}"/relay-[1-5]/torrc "${INSTALL_DIR:?}/mtproxy/config.toml" "${INSTALL_DIR:?}/webtunnel/Caddyfile"
    rmdir "$CONTAINERS_DIR"/relay-[1-5] "$CONTAINERS_DIR" "$INSTALL_DIR/mtproxy" "$INSTALL_DIR/webtunnel/site" "$INSTALL_DIR/webtunnel" 2>/dev/null
    rm -rf "${STATS_DIR:?}"
    if [ "$keep_backups" = "true" ]; then
        log_info "Backups preserved in $BACKUP_DIR"
    else
        rm -f "${BACKUP_DIR:?}"/tor_keys_*.tar.gz
        rmdir "$BACKUP_DIR" 2>/dev/null
    fi
    rmdir "$INSTALL_DIR" 2>/dev/null || [ "$keep_backups" = "true" ] || log_info "$INSTALL_DIR has other files in it and was kept."

    rm -f /usr/local/bin/torware

    # Clean up cookie cache and generated scripts
    rm -f /tmp/.tor_cookie_cache_* "${TMPDIR:-/tmp}"/.tor_cookie_cache_* 2>/dev/null || true
    rm -f /usr/local/bin/torware-tracker.sh /usr/local/bin/torware-telegram.sh 2>/dev/null || true

    echo ""
    log_success "Torware has been uninstalled."
    echo ""
}

#═══════════════════════════════════════════════════════════════════════
# CLI Logs
#═══════════════════════════════════════════════════════════════════════

show_logs() {
    load_settings || return 1
    local count=${CONTAINER_COUNT:-1}

    echo ""
    echo -e "  ${BOLD}View Logs:${NC}"
    echo ""
    local _opt=1
    for i in $(seq 1 $count); do
        local _cn=$(get_container_name $i)
        local _rt=$(get_container_relay_type $i)
        echo -e "    ${GREEN}${_opt}.${NC} ${_cn} (${_rt})"
        _opt=$((_opt + 1))
    done
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        for _sfi in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
            echo -e "    ${GREEN}${_opt}.${NC} $(get_snowflake_name $_sfi) (WebRTC proxy)"
            _opt=$((_opt + 1))
        done
    fi
    local _ub_opt=""
    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
        _ub_opt=$_opt
        echo -e "    ${GREEN}${_opt}.${NC} ${UNBOUNDED_CONTAINER} (Lantern proxy)"
        _opt=$((_opt + 1))
    fi
    local _mtp_opt=""
    if [ "$MTPROXY_ENABLED" = "true" ]; then
        _mtp_opt=$_opt
        echo -e "    ${GREEN}${_opt}.${NC} ${MTPROXY_CONTAINER} (Telegram proxy)"
        _opt=$((_opt + 1))
    fi
    local _wt_opt=""
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        _wt_opt=$_opt
        echo -e "    ${GREEN}${_opt}.${NC} ${WEBTUNNEL_CONTAINER} (WebTunnel bridge)"
        [ "$WEBTUNNEL_WEB" = "own" ] || echo -e "    ${GREEN}$((_opt + 1)).${NC} ${WEBTUNNEL_WEB_CONTAINER} (web server of WebTunnel)"
    fi
    echo -e "    ${GREEN}0.${NC} ← Back"
    echo ""
    read -p "  choice: " choice < /dev/tty || return

    [ "$choice" = "0" ] && return 0

    local cname=""
    local _sf_start=$((count + 1))
    local _sf_end=$((count + ${SNOWFLAKE_COUNT:-1}))
    if [ -n "$_wt_opt" ] && [ "$choice" = "$_wt_opt" ]; then
        cname="$WEBTUNNEL_CONTAINER"
    elif [ -n "$_wt_opt" ] && [ "$choice" = "$((_wt_opt + 1))" ] && [ "$WEBTUNNEL_WEB" != "own" ]; then
        cname="$WEBTUNNEL_WEB_CONTAINER"
    elif [ -n "$_mtp_opt" ] && [ "$choice" = "$_mtp_opt" ] 2>/dev/null; then
        cname="$MTPROXY_CONTAINER"
    elif [ -n "$_ub_opt" ] && [ "$choice" = "$_ub_opt" ] 2>/dev/null; then
        cname="$UNBOUNDED_CONTAINER"
    elif [ "$SNOWFLAKE_ENABLED" = "true" ] && [ "$choice" -ge "$_sf_start" ] 2>/dev/null && [ "$choice" -le "$_sf_end" ] 2>/dev/null; then
        local _sf_idx=$((choice - count))
        cname=$(get_snowflake_name $_sf_idx)
    elif [[ "$choice" =~ ^[1-9]$ ]] && [ "$choice" -le "$count" ]; then
        cname=$(get_container_name $choice)
    else
        log_warn "Invalid choice"
        return 1
    fi
    if ! container_exists "$cname"; then
        log_warn "$cname does not exist. Create it with: torware start"
        return 1
    fi

    log_info "Streaming logs for $cname (Ctrl+C to stop)..."
    # Trap SIGINT so it doesn't propagate to the parent menu
    trap 'true' INT
    docker logs -f --tail 50 "$cname" 2>&1 || true
    trap - INT
    echo ""
    log_info "Log stream ended."
    return 0
}

#═══════════════════════════════════════════════════════════════════════
# Version & Help
#═══════════════════════════════════════════════════════════════════════

show_version() {
    echo -e "  Torware v${VERSION}"
    [ "$EUID" -eq 0 ] && [ -f "$INSTALL_DIR/settings.conf" ] || return 0
    load_settings || return 1
    local i image images=""
    for i in $(seq 1 ${CONTAINER_COUNT:-1}); do
        images+="Relay $i ($(get_container_relay_type $i))|$(get_docker_image $i)"$'\n'
    done
    [ "$SNOWFLAKE_ENABLED" = "true" ] && images+="Snowflake|$SNOWFLAKE_IMAGE"$'\n'
    [ "$UNBOUNDED_ENABLED" = "true" ] && images+="Unbounded|$UNBOUNDED_IMAGE"$'\n'
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        images+="WebTunnel|$WEBTUNNEL_IMAGE"$'\n'
        [ "$WEBTUNNEL_WEB" = "own" ] || images+="WebTunnel web server|$WEBTUNNEL_WEB_IMAGE"$'\n'
    fi
    [ "$MTPROXY_ENABLED" = "true" ] && images+="MTProxy|$MTPROXY_IMAGE"$'\n'
    while IFS='|' read -r i image; do
        [ -n "$image" ] || continue
        echo -e "  $i: $image"
        # Images that were built here have no registry digest
        echo -e "    ${DIM}$(docker image inspect --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}{{.Id}}{{end}}' "$image" 2>/dev/null || echo "not downloaded")${NC}"
    done <<< "$images"
}

show_help() {
    echo ""
    echo -e "${CYAN}  Torware v${VERSION}${NC}"
    echo ""
    echo -e "  ${BOLD}Install:${NC} sudo bash torware.sh [--force]    ${DIM}(--force: reinstall without asking)${NC}"
    echo -e "  ${BOLD}Usage:${NC}   sudo torware <command>"
    echo ""
    echo -e "  ${BOLD}Commands:${NC}"
    echo -e "    ${GREEN}menu${NC}          Open interactive management menu"
    echo -e "    ${GREEN}status${NC}        Show relay and proxy status"
    echo -e "    ${GREEN}dashboard${NC}     Live TUI dashboard (auto-refresh)"
    echo -e "    ${GREEN}stats${NC}         Advanced stats with country charts"
    echo -e "    ${GREEN}peers${NC}         Live connections by country"
    echo -e "    ${GREEN}graphs${NC}        Traffic per hour, last 24 hours"
    echo -e "    ${GREEN}start${NC}         Start everything (applies changed settings)"
    echo -e "    ${GREEN}stop${NC}          Stop everything (relays and proxies)"
    echo -e "    ${GREEN}restart${NC}       Recreate and start everything"
    echo -e "    ${GREEN}update${NC}        Update Torware and its Docker images"
    echo -e "    ${GREEN}logs${NC}          Stream container logs"
    echo -e "    ${GREEN}health${NC}        Check the relays and proxies"
    echo -e "    ${GREEN}doctor${NC}        Check the whole system (disk, Docker, network, ports)"
    echo -e "    ${GREEN}reachable${NC}     Test from outside whether people can reach this server"
    echo -e "    ${GREEN}fingerprint${NC}   Show relay fingerprint(s)"
    echo -e "    ${GREEN}bridge-line${NC}   Show bridge line(s) for sharing"
    echo -e "    ${GREEN}backup${NC}        Backup relay identity keys"
    echo -e "    ${GREEN}restore${NC}       Restore relay keys from backup"
    echo -e "    ${GREEN}snowflake${NC}     Show Snowflake proxy status"
    echo -e "    ${GREEN}unbounded${NC}     Show Unbounded (Lantern) proxy status"
    echo -e "    ${GREEN}webtunnel${NC}     Manage the WebTunnel bridge (looks like a website)"
    echo -e "    ${GREEN}mtproxy${NC}       Manage MTProxy (Telegram) proxy"
    echo -e "    ${GREEN}version${NC}       Show version info"
    echo -e "    ${GREEN}uninstall${NC}     Remove Torware"
    echo ""
}

#═══════════════════════════════════════════════════════════════════════
# Interactive Menu
#═══════════════════════════════════════════════════════════════════════

show_about() {
    local _back=false
    while [ "$_back" = "false" ]; do
        clear
        echo -e "${CYAN}"
        echo "═══════════════════════════════════════════════════════════════"
        echo "                    ABOUT & LEARN"
        echo "═══════════════════════════════════════════════════════════════"
        echo -e "${NC}"
        echo -e "    ${GREEN}1.${NC} 🧅 What is Tor?"
        echo -e "    ${GREEN}2.${NC} 🌉 Bridge Relays (obfs4, WebTunnel)"
        echo -e "    ${GREEN}3.${NC} 🔁 Middle Relays"
        echo -e "    ${GREEN}4.${NC} 🚪 Exit Relays"
        echo -e "    ${GREEN}5.${NC} ❄  Snowflake Proxy"
        echo -e "    ${GREEN}6.${NC} 🌐 Lantern Unbounded Proxy"
        echo -e "    ${GREEN}7.${NC} 📱 MTProxy (Telegram Proxy)"
        echo -e "    ${GREEN}8.${NC} 🔒 How Tor Circuits Work"
        echo -e "    ${GREEN}9.${NC} 📊 Understanding Your Dashboard"
        echo -e "   ${GREEN}10.${NC} ⚖  Legal & Safety Considerations"
        echo -e "   ${GREEN}11.${NC} 📖 About Torware"
        echo -e "    ${GREEN}0.${NC} ← Back"
        echo ""
        read -p "  Choose a topic [0-11]: " _topic < /dev/tty || { _back=true; continue; }

        echo ""
        case "$_topic" in
            1)
                echo -e "${CYAN}═══ What is Tor? ═══${NC}"
                echo ""
                echo -e "  Tor (The Onion Router) is free, open-source software that enables"
                echo -e "  anonymous communication over the internet. It works by encrypting"
                echo -e "  your traffic in multiple layers (like an onion) and routing it"
                echo -e "  through a series of volunteer-operated servers called relays."
                echo ""
                echo -e "  ${BOLD}How it protects users:${NC}"
                echo -e "  • Each relay only knows the previous and next hop, never the full path"
                echo -e "  • The entry relay knows your IP but not your destination"
                echo -e "  • The exit relay knows the destination but not your IP"
                echo -e "  • No single relay can link you to your activity"
                echo ""
                echo -e "  ${BOLD}Who uses Tor:${NC}"
                echo -e "  • Journalists protecting sources in authoritarian countries"
                echo -e "  • Activists and dissidents communicating safely"
                echo -e "  • Whistleblowers submitting sensitive information"
                echo -e "  • Ordinary people who value their privacy"
                echo -e "  • Researchers studying censorship and surveillance"
                echo ""
                echo -e "  ${BOLD}The Tor network consists of many thousands of relays run by volunteers"
                echo -e "  worldwide. By running Torware, you are one of them.${NC}"
                ;;
            2)
                echo -e "${CYAN}═══ Bridge Relays (obfs4) ═══${NC}"
                echo ""
                echo -e "  Bridges are special Tor relays that are ${BOLD}not listed${NC} in the"
                echo -e "  public Tor directory. They serve as secret entry points for"
                echo -e "  users in countries that block access to known Tor relays."
                echo ""
                echo -e "  ${BOLD}How bridges work:${NC}"
                echo -e "  • Bridge addresses are distributed privately by the Tor Project"
                echo -e "  • Users request bridges via bridges.torproject.org or email"
                echo -e "  • The obfs4 pluggable transport disguises Tor traffic to look"
                echo -e "    like random data, making it hard to detect and block"
                echo ""
                echo -e "  ${BOLD}What happens when you run a bridge:${NC}"
                echo -e "  • Your IP is NOT published in the public Tor consensus"
                echo -e "  • The Tor Project hands your bridge line to users who need it"
                echo -e "  • It can take ${YELLOW}hours to days${NC} for clients to find your bridge"
                echo -e "  • You help users in censored regions bypass internet blocks"
                echo ""
                echo -e "  ${BOLD}Bridge is the safest relay type to run.${NC} Your IP stays"
                echo -e "  unlisted and you only serve as an entry point, never an exit."
                echo ""
                echo -e "  ${BOLD}WebTunnel bridges:${NC}"
                echo -e "  Some censors block everything that looks like random data, and with"
                echo -e "  it obfs4. A WebTunnel bridge hides inside a real HTTPS website, so"
                echo -e "  blocking it means blocking normal web traffic. It needs a domain"
                echo -e "  name and the TCP ports 80 and 443. Enable it in the main menu ('w')."
                echo -e "  To make the website look real, put your own pages in:"
                echo -e "    ${CYAN}${INSTALL_DIR}/webtunnel/site${NC}"
                echo ""
                echo -e "  ${BOLD}🏠 Running from home? Port forwarding required:${NC}"
                echo -e "  Your router blocks incoming connections by default. You must"
                echo -e "  forward these ports in your router settings:"
                echo ""
                echo -e "    ${GREEN}ORPort (9001 TCP)${NC}  → your server's local IP"
                echo -e "    ${GREEN}obfs4  (9100 TCP)${NC}  → your server's local IP"
                echo ""
                echo -e "  How: Log into your router (usually 192.168.1.1 or 10.0.0.1),"
                echo -e "  find 'Port Forwarding' and add both TCP port forwards."
                echo -e "  Without this, Tor cannot confirm reachability and your bridge"
                echo -e "  will NOT be published or receive clients."
                echo ""
                echo -e "  ${DIM}Snowflake does NOT need port forwarding — WebRTC handles"
                echo -e "  NAT traversal automatically.${NC}"
                echo ""
                echo -e "  ${BOLD}🕐 Bridge line availability:${NC}"
                echo -e "  Your bridge line (option 'b' in the menu) appears within a"
                echo -e "  minute of the first start. It works as soon as both ports are"
                echo -e "  reachable from the internet, and you can share it yourself."
                echo -e "  The Tor Project starts to hand it out after:"
                echo -e "  1. Tor's self-test finds the ORPort reachable"
                echo -e "  2. The bridge has reported to the bridge authority"
                echo -e "  This takes ${YELLOW}a few hours to 1-2 days${NC}. To test the ports now, run"
                echo -e "  'torware reachable'."
                echo ""
                echo -e "  ${DIM}Docker images: thetorproject/obfs4-bridge, thetorproject/webtunnel-bridge${NC}"
                ;;
            3)
                echo -e "${CYAN}═══ Middle Relays ═══${NC}"
                echo ""
                echo -e "  Middle relays are the backbone of the Tor network. They sit"
                echo -e "  between the entry (guard) and exit relays in a Tor circuit."
                echo ""
                echo -e "  ${BOLD}What middle relays do:${NC}"
                echo -e "  • Receive encrypted traffic from one relay and pass it to the next"
                echo -e "  • Cannot see the original source or final destination"
                echo -e "  • Cannot decrypt the traffic content"
                echo -e "  • Add hops to increase anonymity for users"
                echo ""
                echo -e "  ${BOLD}Running a middle relay:${NC}"
                echo -e "  • Your IP IS listed in the public Tor consensus"
                echo -e "  • This is generally safe — you only relay encrypted traffic"
                echo -e "  • No abuse complaints since you're not an exit"
                echo -e "  • The ExitPolicy is set to 'reject *:*' (no exit traffic)"
                echo ""
                echo -e "  ${BOLD}Guard status:${NC} After running reliably for ~2 months, your"
                echo -e "  relay may earn the 'Guard' flag, meaning Tor clients trust it"
                echo -e "  enough to use as their entry relay. This is a sign of good"
                echo -e "  reputation in the network."
                ;;
            4)
                echo -e "${CYAN}═══ Exit Relays ═══${NC}"
                echo ""
                echo -e "  Exit relays are the ${BOLD}final hop${NC} in a Tor circuit. They"
                echo -e "  decrypt the outermost layer of encryption and forward the"
                echo -e "  traffic to its final destination on the regular internet."
                echo ""
                echo -e "  ${BOLD}What exit relays do:${NC}"
                echo -e "  • Connect to the destination website/service on behalf of the user"
                echo -e "  • Can see the destination (but NOT who is connecting)"
                echo -e "  • Handle the 'last mile' of the anonymized connection"
                echo ""
                echo -e "  ${RED}${BOLD}⚠ Important considerations:${NC}"
                echo -e "  ${RED}• Your IP appears as the source of all traffic exiting through you${NC}"
                echo -e "  ${RED}• You may receive abuse complaints (DMCA, hacking reports, etc.)${NC}"
                echo -e "  ${RED}• Some ISPs and hosting providers prohibit exit relays${NC}"
                echo -e "  ${RED}• Legal implications vary by jurisdiction${NC}"
                echo ""
                echo -e "  ${BOLD}Exit policies:${NC}"
                echo -e "  • ${GREEN}Reduced${NC} — Only allows common ports (80, 443, etc.)"
                echo -e "  • ${YELLOW}Default${NC} — Tor's standard exit policy"
                echo -e "  • ${RED}Full${NC} — Allows all traffic (most complaints)"
                echo ""
                echo -e "  ${BOLD}Only run an exit relay if you understand the legal risks${NC}"
                echo -e "  ${BOLD}and your hosting provider explicitly permits it.${NC}"
                ;;
            5)
                local _sf_menu_label="Snowflake Proxy (WebRTC)"
                [ "${SNOWFLAKE_COUNT:-1}" -gt 1 ] && _sf_menu_label="Snowflake Proxy (WebRTC) x${SNOWFLAKE_COUNT}"
                echo -e "${CYAN}═══ ${_sf_menu_label} ═══${NC}"
                echo ""
                echo -e "  Snowflake is a pluggable transport that uses ${BOLD}WebRTC${NC} to help"
                echo -e "  censored users connect to the Tor network. It's different from"
                echo -e "  running a Tor relay."
                echo ""
                echo -e "  ${BOLD}How Snowflake works:${NC}"
                echo -e "  1. A censored user's Tor client contacts a ${CYAN}broker${NC}"
                echo -e "  2. The broker matches them with an available proxy (${GREEN}you${NC})"
                echo -e "  3. A WebRTC peer-to-peer connection is established"
                echo -e "  4. Your proxy forwards their traffic to a Tor bridge"
                echo -e "  5. The bridge connects them to the Tor network"
                echo ""
                echo -e "  ${BOLD}You are NOT an exit point.${NC} You're a temporary relay between"
                echo -e "  the censored user and a Tor bridge. The traffic is encrypted"
                echo -e "  end-to-end — you cannot see what the user is doing."
                echo ""
                echo -e "  ${BOLD}NAT types (from your logs):${NC}"
                echo -e "  • ${GREEN}unrestricted${NC} — Best. Direct peer connections. Most clients."
                echo -e "  • ${YELLOW}restricted${NC}   — OK. Uses TURN relay for some connections."
                echo -e "  • ${RED}unknown${NC}      — May have connectivity issues."
                echo ""
                echo -e "  ${BOLD}Resource usage:${NC} Light. Limited to 1.5 CPU and 512MB-1GB RAM by default."
                echo -e "  Can run safely alongside any relay type."
                ;;
            6)
                echo -e "${CYAN}═══ Lantern Unbounded Proxy ═══${NC}"
                echo ""
                echo -e "  Lantern is a free, open-source censorship circumvention tool"
                echo -e "  that helps users in restricted countries access the open internet."
                echo -e "  ${BOLD}Unbounded${NC} is Lantern's volunteer proxy network — similar in spirit"
                echo -e "  to Snowflake, but for the Lantern network instead of Tor."
                echo ""
                echo -e "  ${BOLD}How Unbounded works:${NC}"
                echo -e "  1. You run a lightweight ${CYAN}widget${NC} process (Go binary)"
                echo -e "  2. The widget registers with Lantern's ${CYAN}FREDDIE${NC} signaling server"
                echo -e "  3. Censored users connect to you via ${CYAN}WebRTC${NC} (peer-to-peer)"
                echo -e "  4. Your proxy forwards their traffic to Lantern's ${CYAN}EGRESS${NC} server"
                echo -e "  5. The egress server delivers the traffic to its destination"
                echo ""
                echo -e "  ${BOLD}You are NOT an exit point.${NC} All traffic exits through Lantern's"
                echo -e "  egress servers — your IP is never exposed as the source. The"
                echo -e "  traffic between you and the egress server is encrypted."
                echo ""
                echo -e "  ${BOLD}Key differences from Snowflake:${NC}"
                echo -e "  • Snowflake serves the ${CYAN}Tor${NC} network; Unbounded serves ${CYAN}Lantern${NC}"
                echo -e "  • Unbounded multiplexes many users on a single instance"
                echo -e "  • WebRTC handles NAT traversal (no port forwarding)"
                echo -e "  • Built from source (Go) — Docker image is compiled on first run"
                echo ""
                echo -e "  ${BOLD}Resource usage:${NC} Very lightweight (0.5 CPU, 256MB RAM)."
                echo -e "  Can run safely alongside any relay type and Snowflake."
                echo ""
                echo -e "  ${BOLD}Learn more:${NC} ${CYAN}https://unbounded.lantern.io${NC}"
                ;;
            7)
                echo -e "${CYAN}═══ MTProxy (Telegram Proxy) ═══${NC}"
                echo ""
                echo -e "  MTProxy is an official proxy protocol for Telegram, designed to"
                echo -e "  help users in censored countries access the messaging app."
                echo -e "  Torware uses ${BOLD}mtg${NC}, a modern Go implementation with ${BOLD}FakeTLS${NC}."
                echo ""
                echo -e "  ${BOLD}How MTProxy works:${NC}"
                echo -e "  1. You run an MTProxy server with a unique ${CYAN}secret key${NC}"
                echo -e "  2. Users connect using a ${CYAN}tg://proxy${NC} link or QR code"
                echo -e "  3. Traffic is encrypted and proxied through your server"
                echo -e "  4. Telegram servers receive the connection from your IP"
                echo ""
                echo -e "  ${BOLD}FakeTLS (Traffic Obfuscation):${NC}"
                echo -e "  FakeTLS makes your proxy traffic look like normal HTTPS traffic"
                echo -e "  to a legitimate website (like cloudflare.com). When censors"
                echo -e "  inspect the connection, they see what appears to be standard"
                echo -e "  TLS handshakes to a popular CDN. This makes it much harder to"
                echo -e "  detect and block."
                echo ""
                echo -e "  ${BOLD}The 'ee' secret prefix:${NC}"
                echo -e "  MTProxy secrets starting with ${CYAN}ee${NC} indicate FakeTLS mode."
                echo -e "  The domain (e.g., cloudflare.com) is encoded in the secret."
                echo -e "  Older 'dd' secrets are deprecated and easier to detect."
                echo ""
                echo -e "  ${BOLD}Sharing your proxy:${NC}"
                echo -e "  • ${CYAN}tg://proxy?...${NC} — Deep link opens directly in Telegram app"
                echo -e "  • ${CYAN}https://t.me/proxy?...${NC} — Web link works in any browser"
                echo -e "  • ${CYAN}QR code${NC} — Users can scan with Telegram's camera feature"
                echo ""
                echo -e "  ${BOLD}Security features:${NC}"
                echo -e "  • ${GREEN}Concurrency limit${NC} — Caps max simultaneous connections"
                echo -e "  • ${GREEN}Geo-blocking${NC} — Block connections from specific countries"
                echo -e "  • ${GREEN}Anti-replay${NC} — Prevents replay attacks (built-in)"
                echo ""
                echo -e "  ${BOLD}You are NOT an exit point.${NC} Your proxy forwards traffic to"
                echo -e "  Telegram's servers. The connection between the app and Telegram"
                echo -e "  is encrypted — you cannot read the messages."
                echo ""
                echo -e "  ${BOLD}Resource usage:${NC} Very lightweight (0.5 CPU, 128MB RAM)."
                echo -e "  Can run safely alongside any relay type and other proxies."
                echo ""
                echo -e "  ${BOLD}Docker image:${NC} ${DIM}${MTPROXY_IMAGE}${NC}"
                ;;
            8)
                echo -e "${CYAN}═══ How Tor Circuits Work ═══${NC}"
                echo ""
                echo -e "  A Tor circuit is a path through 3 relays:"
                echo ""
                echo -e "  ${GREEN}You${NC} → [${CYAN}Guard/Bridge${NC}] → [${YELLOW}Middle${NC}] → [${RED}Exit${NC}] → ${BOLD}Destination${NC}"
                echo ""
                echo -e "  ${BOLD}Each layer of encryption:${NC}"
                echo -e "  ┌──────────────────────────────────────────────┐"
                echo -e "  │ Layer 3 (Guard key):                         │"
                echo -e "  │  ┌──────────────────────────────────────┐    │"
                echo -e "  │  │ Layer 2 (Middle key):                │    │"
                echo -e "  │  │  ┌──────────────────────────────┐    │    │"
                echo -e "  │  │  │ Layer 1 (Exit key):          │    │    │"
                echo -e "  │  │  │  ┌──────────────────────┐    │    │    │"
                echo -e "  │  │  │  │ Your actual data     │    │    │    │"
                echo -e "  │  │  │  └──────────────────────┘    │    │    │"
                echo -e "  │  │  └──────────────────────────────┘    │    │"
                echo -e "  │  └──────────────────────────────────────┘    │"
                echo -e "  └──────────────────────────────────────────────┘"
                echo ""
                echo -e "  • The Guard peels Layer 3, sees the Middle address"
                echo -e "  • The Middle peels Layer 2, sees the Exit address"
                echo -e "  • The Exit peels Layer 1, sees the destination"
                echo -e "  • ${BOLD}No single relay knows both source and destination${NC}"
                echo ""
                echo -e "  Circuits are rebuilt every ~10 minutes for extra security."
                ;;
            9)
                echo -e "${CYAN}═══ Understanding Your Dashboard ═══${NC}"
                echo ""
                echo -e "  ${BOLD}Circuits:${NC}"
                echo -e "  Active Tor circuits passing through your relay right now."
                echo -e "  Each circuit is a 3-hop encrypted path. One user can have"
                echo -e "  multiple circuits open (Tor rotates every ~10 minutes),"
                echo -e "  so circuits ≠ users. 9 circuits might be 3-5 users."
                echo ""
                echo -e "  ${BOLD}Connections:${NC}"
                echo -e "  Open connections with other relays and with Tor users."
                echo -e "  A new bridge with 15 connections is normal — most are"
                echo -e "  Tor network overhead, not individual users."
                echo ""
                echo -e "  ${BOLD}Traffic (Downloaded/Uploaded):${NC}"
                echo -e "  Total bytes relayed since the container started."
                echo -e "  Includes both user traffic and Tor protocol overhead"
                echo -e "  (consensus downloads, descriptor fetches, etc.)."
                echo -e "  Low traffic (KB range) in the first hours is normal."
                echo ""
                echo -e "  ${BOLD}App CPU / RAM:${NC}"
                echo -e "  Resource usage of your Tor container(s). CPU is the"
                echo -e "  share of the whole machine, with the usage of a single core"
                echo -e "  in parentheses (4 busy cores = 400% vCPU)."
                echo ""
                echo -e "  ${BOLD}Snowflake section:${NC}"
                echo -e "  Connections: total clients matched to your proxy by the"
                echo -e "  Snowflake broker (cumulative, not concurrent)."
                echo -e "  Traffic: WebRTC data relayed to Tor bridges."
                echo ""
                echo -e "  ${BOLD}Country breakdown (CLIENTS BY COUNTRY):${NC}"
                echo -e "  ${YELLOW}Important: This is NOT real-time connected users.${NC}"
                echo -e "  For bridges, this shows unique clients seen in the ${BOLD}last 24"
                echo -e "  hours${NC} (from Tor's CLIENTS_SEEN). So '8 from Estonia' means"
                echo -e "  8 unique clients from Estonia used your bridge in the past"
                echo -e "  day, not 8 people connected right now."
                echo -e "  For relays: countries of peer relays you're connected to."
                echo -e "  For Snowflake: countries of users you've proxied for."
                echo ""
                echo -e "  ${BOLD}Data Cap:${NC}"
                echo -e "  If configured, shows Tor's AccountingMax usage. The cap is per"
                echo -e "  relay and counts download + upload. Tor will"
                echo -e "  hibernate automatically when the cap is reached and resume"
                echo -e "  at the start of the next accounting period."
                echo ""
                echo -e "  ${BOLD}What's normal for a new bridge?${NC}"
                echo -e "  • First few minutes: 0 circuits, low KB traffic (just Tor overhead)"
                echo -e "  • After 1-3 hours: a few circuits, some client countries appear"
                echo -e "  • After 24 hours: steady circuits, growing country list"
                echo -e "  • After days/weeks: stable traffic as your bridge gets distributed"
                ;;
            10)
                echo -e "${CYAN}═══ Legal & Safety Considerations ═══${NC}"
                echo ""
                echo -e "  ${BOLD}Bridges (safest):${NC}"
                echo -e "  • IP not publicly listed. Minimal legal risk."
                echo -e "  • No abuse complaints. You're an unlisted entry point."
                echo -e "  • Recommended for home connections and most hosting."
                echo ""
                echo -e "  ${BOLD}Middle relays (safe):${NC}"
                echo -e "  • IP is publicly listed as a Tor relay."
                echo -e "  • Very rarely generates complaints — you're not an exit."
                echo -e "  • Some organizations may flag Tor relay IPs."
                echo ""
                echo -e "  ${BOLD}Exit relays (requires caution):${NC}"
                echo -e "  • Your IP is the apparent source of users' traffic."
                echo -e "  • You WILL receive abuse complaints."
                echo -e "  • Check with your ISP/hosting provider first."
                echo -e "  • Consider running a reduced exit policy."
                echo -e "  • The Tor Project provides a legal FAQ:"
                echo -e "    ${CYAN}https://community.torproject.org/relay/community-resources/eff-tor-legal-faq/${NC}"
                echo ""
                echo -e "  ${BOLD}Snowflake (very safe):${NC}"
                echo -e "  • You're a temporary WebRTC proxy, not an exit."
                echo -e "  • Traffic is encrypted end-to-end."
                echo -e "  • Very low legal risk."
                echo ""
                echo -e "  ${BOLD}Unbounded / Lantern (very safe):${NC}"
                echo -e "  • You relay encrypted traffic to Lantern's egress servers."
                echo -e "  • Your IP is never the exit point — Lantern handles that."
                echo -e "  • Very low legal risk, similar to Snowflake."
                echo ""
                echo -e "  ${BOLD}General tips:${NC}"
                echo -e "  • Run on a VPS/dedicated server rather than home if possible"
                echo -e "  • Use a separate IP from your personal services"
                echo -e "  • Set a contact email so Tor directory authorities can reach you"
                echo -e "  • Keep your relay updated (Torware handles Docker image updates)"
                ;;
            11)
                echo -e "${CYAN}═══ About Torware ═══${NC}"
                echo ""
                echo -e "  ${BOLD}Torware v${VERSION}${NC}"
                echo -e "  An all-in-one tool for running Tor relays with Docker."
                echo ""
                echo -e "  ${BOLD}Features:${NC}"
                echo -e "  • Setup wizard — Bridge, Middle, or Exit relay in minutes"
                echo -e "  • Multi-container — Run up to 5 relays on one host"
                echo -e "  • Mixed types — Different relay types per container"
                echo -e "  • Snowflake — Run a WebRTC proxy alongside your relay"
                echo -e "  • Unbounded — Help Lantern network with WebRTC proxy"
                echo -e "  • WebTunnel — Tor bridge that looks like a normal website"
                echo -e "  • MTProxy — Telegram proxy with FakeTLS obfuscation"
                echo -e "  • Live dashboard — Real-time stats from Tor's ControlPort"
                echo -e "  • Country tracking — See where your traffic goes"
                echo -e "  • Telegram alerts — Get notified about your relay"
                echo -e "  • Backup/restore — Preserve your relay identity keys"
                echo -e "  • Health checks — of the relays, proxies and the system"
                echo -e "  • Reachability test — can people connect from outside?"
                echo -e "  • Auto-start — Starts again after a reboot"
                echo ""
                echo -e "  ${BOLD}How it works:${NC}"
                echo -e "  Torware manages Docker containers. Bridges and Snowflake use the"
                echo -e "  Tor Project's images, middle and exit relays the community image"
                echo -e "  osminogin/tor-simple. Each container gets its own ports"
                echo -e "  and resource limits. Stats are collected via Tor's ControlPort"
                echo -e "  protocol (port 9051+) using cookie authentication."
                echo ""
                echo -e "  ${BOLD}Open source:${NC}"
                echo -e "  ${CYAN}https://github.com/SamNet-dev/torware${NC}"
                ;;
            0)
                _back=true
                continue
                ;;
            *)
                echo -e "  ${RED}Invalid choice${NC}"
                ;;
        esac

        if [ "$_back" = "false" ]; then
            echo ""
            read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
        fi
    done
}

show_menu() {
    load_settings || return 1
    local redraw=true

    while true; do
        if [ "$redraw" = "true" ]; then
            clear
            print_header
        fi
        redraw=true

        echo -e "  ${BOLD}Main Menu:${NC}"
        echo ""
        echo -e "    ${GREEN}1.${NC} 📊 Live Dashboard"
        echo -e "    ${GREEN}2.${NC} 📈 Advanced Stats"
        echo -e "    ${GREEN}3.${NC} 🌍 Live Peers by Country"
        echo -e "    ${GREEN}4.${NC} 📜 View Logs"
        echo -e "    ${GREEN}5.${NC} ▶  Start All"
        echo -e "    ${GREEN}6.${NC} ⏹  Stop All"
        echo -e "    ${GREEN}7.${NC} 🔄 Restart All"
        echo -e "    ${GREEN}8.${NC} 🔍 Health Check"
        echo -e "    ${GREEN}9.${NC} ⚙  Settings & Tools"
        echo -e "    ${GREEN}f.${NC} 🔑 Show Fingerprint(s)"
        # Show bridge option if any container is a bridge
        local _any_bridge=false
        for _mi in $(relay_ids); do
            [ "$(get_container_relay_type $_mi)" = "bridge" ] && _any_bridge=true
        done
        if [ "$_any_bridge" = "true" ]; then
            echo -e "    ${GREEN}b.${NC} 🌉 Show Bridge Line(s)"
        fi
        # Show Snowflake status
        if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
            local _sf_label="${GREEN}Running${NC}"
            is_snowflake_running || _sf_label="${RED}Stopped${NC}"
            local _sf_cnt_label=""
            [ "${SNOWFLAKE_COUNT:-1}" -gt 1 ] && _sf_cnt_label=" (${SNOWFLAKE_COUNT} instances)"
            echo -e "    ${GREEN}s.${NC} ❄  Snowflake Proxy [${_sf_label}]${_sf_cnt_label}"
        else
            echo -e "    ${GREEN}s.${NC} ❄  Enable Snowflake Proxy"
        fi
        # Show Unbounded status
        if [ "$UNBOUNDED_ENABLED" = "true" ]; then
            local _ub_label="${GREEN}Running${NC}"
            is_unbounded_running || _ub_label="${RED}Stopped${NC}"
            echo -e "    ${GREEN}u.${NC} 🌐 Unbounded Proxy (Lantern) [${_ub_label}]"
        else
            echo -e "    ${GREEN}u.${NC} 🌐 Enable Unbounded Proxy (Lantern)"
        fi
        # Show WebTunnel status
        if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
            local _wt_label="${GREEN}Running${NC}"
            is_webtunnel_running || _wt_label="${RED}Stopped${NC}"
            echo -e "    ${GREEN}w.${NC} 🔗 WebTunnel Bridge [${_wt_label}]"
        else
            echo -e "    ${GREEN}w.${NC} 🔗 Enable WebTunnel Bridge (looks like a website)"
        fi
        # Show MTProxy status
        if [ "$MTPROXY_ENABLED" = "true" ]; then
            local _mtp_label="${GREEN}Running${NC}"
            is_mtproxy_running || _mtp_label="${RED}Stopped${NC}"
            echo -e "    ${GREEN}m.${NC} 📱 MTProxy (Telegram) [${_mtp_label}]"
        else
            echo -e "    ${GREEN}m.${NC} 📱 Enable MTProxy (Telegram)"
        fi
        echo -e "    ${GREEN}t.${NC} 💬 Telegram Notifications"
        echo -e "    ${GREEN}a.${NC} 📖 About & Learn"
        echo -e "    ${GREEN}0.${NC} 🚪 Exit"
        echo ""

        read -p "  Enter choice: " choice < /dev/tty || { echo ""; break; }

        case "$choice" in
            1)
                show_dashboard
                ;;
            2)
                show_advanced_stats
                ;;
            3)
                show_peers
                ;;
            4)
                show_logs
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            5)
                start_all
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            6)
                stop_all
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            7)
                restart_all
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            8)
                health_check
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            9)
                show_settings_menu
                ;;
            f|F)
                show_fingerprint
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            b|B)
                if [ "$_any_bridge" = "true" ]; then
                    show_bridge_line
                    read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                else
                    echo -e "  ${RED}Invalid choice${NC}"
                    redraw=false
                fi
                ;;
            w|W)
                show_webtunnel_menu
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            s|S)
                if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
                    echo ""
                    echo -e "  Snowflake is currently ${GREEN}enabled${NC} (${SNOWFLAKE_COUNT:-1} instance(s))."
                    for _si in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
                        local _sn=$(get_snowflake_name $_si)
                        local _sc=$(get_snowflake_cpus $_si)
                        local _sm=$(get_snowflake_memory $_si)
                        local _ss="${RED}Stopped${NC}"
                        container_running "$_sn" && _ss="${GREEN}Running${NC}"
                        echo -e "    ${_sn}: [${_ss}]  CPU: ${CYAN}${_sc}${NC}  RAM: ${CYAN}${_sm}${NC}"
                    done
                    echo ""
                    echo -e "    1. Restart all Snowflake proxies"
                    echo -e "    2. Stop all Snowflake proxies"
                    echo -e "    3. Disable Snowflake"
                    echo -e "    4. Change resource limits"
                    if [ "${SNOWFLAKE_COUNT:-1}" -lt 2 ]; then
                        echo -e "    5. Add another Snowflake instance"
                    fi
                    if [ "${SNOWFLAKE_COUNT:-1}" -gt 1 ]; then
                        echo -e "    6. Remove Snowflake instance #${SNOWFLAKE_COUNT} (keep #1 running)"
                    fi
                    echo -e "    0. Back"
                    read -p "  choice: " sf_choice < /dev/tty || true
                    case "${sf_choice:-0}" in
                        1) restart_snowflake_container ;;
                        2)
                            stop_snowflake_container
                            log_warn "Snowflake stopped but still enabled. It will restart on next 'torware start'. Use option 3 to disable permanently."
                            ;;
                        3)
                            stop_snowflake_container
                            for _si in 1 2; do docker rm -f "$(get_snowflake_name $_si)" &>/dev/null || true; done
                            SNOWFLAKE_ENABLED="false"
                            save_settings && log_success "Snowflake disabled"
                            ;;
                        4)
                            echo ""
                            echo -e "  ${DIM}CPU: number of cores (e.g. 0.5, 1.0, 2.0)${NC}"
                            echo -e "  ${DIM}RAM: amount with unit (e.g. 128m, 256m, 512m, 1g)${NC}"
                            echo ""
                            for _si in $(seq 1 ${SNOWFLAKE_COUNT:-1}); do
                                local _sn=$(get_snowflake_name $_si)
                                local _cur_cpu=$(get_snowflake_cpus $_si)
                                local _cur_mem=$(get_snowflake_memory $_si)
                                echo -e "  ${BOLD}${_sn}:${NC}"
                                read -p "    CPU cores [${_cur_cpu}]: " _sf_cpu < /dev/tty || true
                                read -p "    RAM limit [${_cur_mem}]: " _sf_mem < /dev/tty || true
                                if [ -n "$_sf_cpu" ]; then
                                    if valid_cpus "$_sf_cpu"; then
                                        eval "SNOWFLAKE_CPUS_${_si}=\"$_sf_cpu\""
                                    else
                                        log_warn "Invalid CPU value, keeping ${_cur_cpu}"
                                    fi
                                fi
                                if [ -n "$_sf_mem" ]; then
                                    if valid_memory "$_sf_mem"; then
                                        eval "SNOWFLAKE_MEMORY_${_si}=\"$(echo "$_sf_mem" | tr '[:upper:]' '[:lower:]')\""
                                    else
                                        log_warn "Invalid RAM value, keeping ${_cur_mem}"
                                    fi
                                fi
                            done
                            save_settings && log_success "Snowflake limits updated"
                            echo ""
                            read -p "  Restart Snowflake to apply? [Y/n] " _sf_rs < /dev/tty || true
                            if [[ ! "$_sf_rs" =~ ^[Nn]$ ]]; then
                                restart_snowflake_container
                            fi
                            ;;
                        5)
                            if [ "${SNOWFLAKE_COUNT:-1}" -ge 2 ]; then
                                log_warn "Maximum of 2 Snowflake instances supported."
                            else
                                local _new_idx=2
                                local _def_cpu=$(get_snowflake_default_cpus)
                                local _def_mem=$(get_snowflake_default_memory)
                                echo ""
                                echo -e "  ${BOLD}Adding Snowflake instance #${_new_idx}${NC}"
                                echo -e "  ${DIM}Each instance registers independently with the broker${NC}"
                                echo -e "  ${DIM}and receives its own client assignments.${NC}"
                                echo ""
                                read -p "  CPU cores [${_def_cpu}]: " _sf_cpu < /dev/tty || true
                                read -p "  RAM limit [${_def_mem}]: " _sf_mem < /dev/tty || true
                                [ -z "$_sf_cpu" ] && _sf_cpu="$_def_cpu"
                                [ -z "$_sf_mem" ] && _sf_mem="$_def_mem"
                                if valid_cpus "$_sf_cpu"; then
                                    eval "SNOWFLAKE_CPUS_${_new_idx}=\"$_sf_cpu\""
                                else
                                    log_warn "Invalid CPU, using default ${_def_cpu}"
                                    eval "SNOWFLAKE_CPUS_${_new_idx}=\"$_def_cpu\""
                                fi
                                if valid_memory "$_sf_mem"; then
                                    eval "SNOWFLAKE_MEMORY_${_new_idx}=\"$(echo "$_sf_mem" | tr '[:upper:]' '[:lower:]')\""
                                else
                                    log_warn "Invalid RAM, using default ${_def_mem}"
                                    eval "SNOWFLAKE_MEMORY_${_new_idx}=\"$_def_mem\""
                                fi
                                SNOWFLAKE_COUNT=$_new_idx
                                save_settings && run_snowflake_container $_new_idx
                            fi
                            ;;
                        6)
                            if [ "${SNOWFLAKE_COUNT:-1}" -le 1 ]; then
                                log_warn "Cannot remove the last instance. Use option 3 to disable Snowflake."
                            else
                                local _rm_idx=${SNOWFLAKE_COUNT}
                                local _rm_name=$(get_snowflake_name $_rm_idx)
                                docker stop -t 10 "$_rm_name" &>/dev/null || true
                                docker rm -f "$_rm_name" &>/dev/null || true
                                docker volume rm "$(get_snowflake_volume $_rm_idx)" &>/dev/null || true
                                eval "SNOWFLAKE_CPUS_${_rm_idx}=''"
                                eval "SNOWFLAKE_MEMORY_${_rm_idx}=''"
                                SNOWFLAKE_COUNT=$((_rm_idx - 1))
                                save_settings
                                log_success "Removed $_rm_name (now running $SNOWFLAKE_COUNT instance(s))"
                            fi
                            ;;
                    esac
                else
                    echo ""
                    echo -e "  Snowflake is a WebRTC proxy that helps censored users"
                    echo -e "  connect to Tor. Runs as a lightweight separate container."
                    read -p "  Enable Snowflake proxy? [y/N] " sf_en < /dev/tty || true
                    if [[ "$sf_en" =~ ^[Yy]$ ]]; then
                        SNOWFLAKE_ENABLED="true"
                        SNOWFLAKE_COUNT=1
                        local _def_cpu=$(get_snowflake_default_cpus)
                        local _def_mem=$(get_snowflake_default_memory)
                        echo ""
                        read -p "  CPU cores [${_def_cpu}]: " _sf_cpu < /dev/tty || true
                        read -p "  RAM limit [${_def_mem}]: " _sf_mem < /dev/tty || true
                        [ -z "$_sf_cpu" ] && _sf_cpu="$_def_cpu"
                        [ -z "$_sf_mem" ] && _sf_mem="$_def_mem"
                        valid_cpus "$_sf_cpu" && SNOWFLAKE_CPUS_1="$_sf_cpu" || SNOWFLAKE_CPUS_1="$_def_cpu"
                        valid_memory "$_sf_mem" && SNOWFLAKE_MEMORY_1="$(echo "$_sf_mem" | tr '[:upper:]' '[:lower:]')" || SNOWFLAKE_MEMORY_1="$_def_mem"
                        save_settings && run_snowflake_container 1
                    fi
                fi
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            u|U)
                if [ "$UNBOUNDED_ENABLED" = "true" ]; then
                    echo ""
                    echo -e "  Unbounded (Lantern) is currently ${GREEN}enabled${NC}."
                    local _ubn="$UNBOUNDED_CONTAINER"
                    local _ubs="${RED}Stopped${NC}"
                    is_unbounded_running && _ubs="${GREEN}Running${NC}"
                    echo -e "    ${_ubn}: [${_ubs}]  CPU: ${CYAN}${UNBOUNDED_CPUS:-0.5}${NC}  RAM: ${CYAN}${UNBOUNDED_MEMORY:-256m}${NC}"
                    echo ""
                    echo -e "    1. Restart Unbounded proxy"
                    echo -e "    2. Stop Unbounded proxy"
                    echo -e "    3. Disable Unbounded"
                    echo -e "    4. Change resource limits"
                    echo -e "    ${RED}5. Remove Unbounded (stop, remove container & image)${NC}"
                    echo -e "    0. Back"
                    read -p "  choice: " ub_choice < /dev/tty || true
                    case "${ub_choice:-0}" in
                        1) restart_unbounded_container ;;
                        2)
                            stop_unbounded_container
                            log_warn "Unbounded stopped but still enabled. It will restart on next 'torware start'. Use option 3 to disable permanently."
                            ;;
                        3)
                            stop_unbounded_container
                            docker rm -f "$UNBOUNDED_CONTAINER" &>/dev/null || true
                            UNBOUNDED_ENABLED="false"
                            save_settings && log_success "Unbounded disabled"
                            ;;
                        5)
                            echo ""
                            read -p "  Are you sure? This will remove the container, volume, and image. [y/N] " _ub_rm < /dev/tty || true
                            if [[ "$_ub_rm" =~ ^[Yy]$ ]]; then
                                stop_unbounded_container
                                docker rm -f "$UNBOUNDED_CONTAINER" &>/dev/null || true
                                docker volume rm "$UNBOUNDED_VOLUME" &>/dev/null || true
                                docker rmi "$UNBOUNDED_IMAGE" &>/dev/null || true
                                UNBOUNDED_ENABLED="false"
                                save_settings && log_success "Unbounded proxy fully removed"
                            else
                                log_info "Cancelled"
                            fi
                            ;;
                        4)
                            echo ""
                            echo -e "  ${DIM}CPU: number of cores (e.g. 0.25, 0.5, 1.0)${NC}"
                            echo -e "  ${DIM}RAM: amount with unit (e.g. 128m, 256m, 512m)${NC}"
                            echo ""
                            read -p "    CPU cores [${UNBOUNDED_CPUS:-0.5}]: " _ub_cpu < /dev/tty || true
                            read -p "    RAM limit [${UNBOUNDED_MEMORY:-256m}]: " _ub_mem < /dev/tty || true
                            if [ -n "$_ub_cpu" ]; then
                                if valid_cpus "$_ub_cpu"; then
                                    UNBOUNDED_CPUS="$_ub_cpu"
                                else
                                    log_warn "Invalid CPU value, keeping ${UNBOUNDED_CPUS:-0.5}"
                                fi
                            fi
                            if [ -n "$_ub_mem" ]; then
                                if valid_memory "$_ub_mem"; then
                                    UNBOUNDED_MEMORY="$(echo "$_ub_mem" | tr '[:upper:]' '[:lower:]')"
                                else
                                    log_warn "Invalid RAM value, keeping ${UNBOUNDED_MEMORY:-256m}"
                                fi
                            fi
                            save_settings && log_success "Unbounded limits updated"
                            echo ""
                            read -p "  Restart Unbounded to apply? [Y/n] " _ub_rs < /dev/tty || true
                            if [[ ! "$_ub_rs" =~ ^[Nn]$ ]]; then
                                restart_unbounded_container
                            fi
                            ;;
                    esac
                else
                    echo ""
                    echo -e "  Unbounded is a WebRTC proxy that helps censored users"
                    echo -e "  connect via the Lantern network. Runs as a lightweight container."
                    read -p "  Enable Unbounded proxy? [y/N] " ub_en < /dev/tty || true
                    if [[ "$ub_en" =~ ^[Yy]$ ]]; then
                        UNBOUNDED_ENABLED="true"
                        local _def_cpu=$(get_unbounded_default_cpus)
                        local _def_mem=$(get_unbounded_default_memory)
                        echo ""
                        read -p "  CPU cores [${_def_cpu}]: " _ub_cpu < /dev/tty || true
                        read -p "  RAM limit [${_def_mem}]: " _ub_mem < /dev/tty || true
                        [ -z "$_ub_cpu" ] && _ub_cpu="$_def_cpu"
                        [ -z "$_ub_mem" ] && _ub_mem="$_def_mem"
                        valid_cpus "$_ub_cpu" && UNBOUNDED_CPUS="$_ub_cpu" || UNBOUNDED_CPUS="$_def_cpu"
                        valid_memory "$_ub_mem" && UNBOUNDED_MEMORY="$(echo "$_ub_mem" | tr '[:upper:]' '[:lower:]')" || UNBOUNDED_MEMORY="$_def_mem"
                        save_settings && run_unbounded_container
                    fi
                fi
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            m|M)
                show_mtproxy_menu
                ;;
            t|T)
                show_telegram_menu
                ;;
            a|A)
                show_about
                ;;
            0|q|Q)
                echo "  Goodbye!"
                exit 0
                ;;
            "")
                redraw=false
                ;;
            *)
                echo -e "  ${RED}Invalid choice: ${NC}${YELLOW}$choice${NC}"
                redraw=false
                ;;
        esac
    done
}

# Bridges and public relays on one IP defeat the bridge. Returns 1 if the user declines.
confirm_mixed_types() {
    local new_type="$1" skip="$2" i t mixed=false answer=""
    for i in $(seq 1 "${CONTAINER_COUNT:-0}"); do
        [ "$i" = "$skip" ] && continue
        t=$(get_container_relay_type "$i")
        if [ "$t" = "bridge" ] && [ "$new_type" != "bridge" ]; then mixed=true; fi
        if [ "$t" != "bridge" ] && [ "$new_type" = "bridge" ]; then mixed=true; fi
    done
    [ "$WEBTUNNEL_ENABLED" = "true" ] && [ "$new_type" != "bridge" ] && mixed=true
    [ "$mixed" = "true" ] || return 0
    echo ""
    echo -e "  ${YELLOW}${BOLD}⚠  Bridge and public relay on the same IP${NC}"
    echo -e "  ${YELLOW}The IP of a middle or exit relay is ${BOLD}publicly listed${NC}${YELLOW} by Tor, and censors${NC}"
    echo -e "  ${YELLOW}block the whole list. A bridge on the same IP is then useless to the${NC}"
    echo -e "  ${YELLOW}people it is meant for. Better: only bridges here, or a second server.${NC}"
    echo ""
    read -p "  Continue anyway? [y/N] " answer < /dev/tty || return 1
    [[ "$answer" =~ ^[Yy]$ ]] && return 0
    log_info "Cancelled."
    return 1
}

# Restart the tracker and rewrite the generated scripts after a change of containers
refresh_services() {
    setup_tracker_service
    telegram_start_notify
}

manage_containers() {
    load_settings || return 1
    local redraw=true

    while true; do
        if [ "$redraw" = "true" ]; then
            clear
            echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
            echo -e "${CYAN}                   MANAGE CONTAINERS                            ${NC}"
            echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        fi
        redraw=true

        echo ""
        echo -e "  ${BOLD}Current containers: ${GREEN}${CONTAINER_COUNT:-0}${NC}"
        echo ""
        for i in $(seq 1 ${CONTAINER_COUNT:-0}); do
            local _rt=$(get_container_relay_type $i)
            local _cn=$(get_container_name $i)
            local _or=$(get_container_orport $i)
            local _pt=$(get_container_ptport $i)
            local _st="${RED}stopped${NC}"
            container_running "$_cn" && _st="${GREEN}running${NC}"
            local _pt_text=""
            [ "$_rt" = "bridge" ] && _pt_text=", obfs4: ${_pt}"
            echo -e "    ${GREEN}${i}.${NC} ${_cn} — type: ${BOLD}${_rt}${NC}, ORPort: ${_or}${_pt_text} [${_st}]"
        done

        echo ""
        echo -e "    ${GREEN}a.${NC} ➕ Add container"
        if [ "${CONTAINER_COUNT:-1}" -gt 1 ]; then
            echo -e "    ${GREEN}r.${NC} ➖ Remove last container"
        fi
        if [ "${CONTAINER_COUNT:-1}" -gt 0 ]; then
            echo -e "    ${GREEN}c.${NC} 🔄 Change container type"
        fi
        echo -e "    ${GREEN}0.${NC} ← Back"
        echo ""
        read -p "  choice: " _mc < /dev/tty || { echo ""; break; }

        case "$_mc" in
            a|A)
                local _cur=${CONTAINER_COUNT:-0}
                if [ "$_cur" -ge 5 ]; then
                    log_warn "Maximum 5 containers supported"
                else
                    # If coming from proxy-only mode and no relay settings yet, prompt for them
                    if [ "$_cur" -eq 0 ] && { [ -z "$NICKNAME" ] || [ -z "$CONTACT_INFO" ]; }; then
                        echo ""
                        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
                        echo -e "${CYAN}                   TOR RELAY SETUP                              ${NC}"
                        echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
                        echo ""
                        echo -e "  ${BOLD}This is your first Tor relay. Please provide some details:${NC}"
                        echo ""

                        # Nickname
                        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
                        echo -e "  Enter a nickname for your relay (1-19 chars, alphanumeric)"
                        echo -e "  Press Enter for default: ${GREEN}Torware${NC}"
                        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
                        read -p "  nickname: " _input_nick < /dev/tty || true
                        if [ -z "$_input_nick" ]; then
                            NICKNAME="Torware"
                        elif [[ "$_input_nick" =~ ^[A-Za-z0-9]{1,19}$ ]]; then
                            NICKNAME="$_input_nick"
                        else
                            log_warn "Invalid nickname. Using default: Torware"
                            NICKNAME="Torware"
                        fi
                        echo ""

                        # Contact email
                        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
                        echo -e "  Enter contact email (${BOLD}published${NC} with your relay: use one you can share)"
                        echo -e "  Press Enter to skip"
                        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
                        read -p "  email: " _input_email < /dev/tty || true
                        CONTACT_INFO="${_input_email:-nobody@example.com}"
                        echo ""

                        # Bandwidth
                        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
                        echo -e "  Enter bandwidth limit in Mbps (1-100, or -1 for unlimited)"
                        echo -e "  Press Enter for default: ${GREEN}5${NC} Mbps"
                        echo -e "${CYAN}───────────────────────────────────────────────────────────────${NC}"
                        read -p "  bandwidth: " _input_bw < /dev/tty || true
                        if [ -z "$_input_bw" ]; then
                            BANDWIDTH=5
                        elif [ "$_input_bw" = "-1" ]; then
                            BANDWIDTH="-1"
                        elif [[ "$_input_bw" =~ ^[0-9]+$ ]] && [ "$_input_bw" -ge 1 ] && [ "$_input_bw" -le 100 ]; then
                            BANDWIDTH="$_input_bw"
                        elif [[ "$_input_bw" =~ ^[0-9]*\.[0-9]+$ ]]; then
                            local _float_ok=$(awk -v val="$_input_bw" 'BEGIN { print (val >= 1 && val <= 100) ? "yes" : "no" }')
                            if [ "$_float_ok" = "yes" ]; then
                                BANDWIDTH="$_input_bw"
                            else
                                log_warn "Invalid bandwidth. Using default: 5 Mbps"
                                BANDWIDTH=5
                            fi
                        else
                            log_warn "Invalid bandwidth. Using default: 5 Mbps"
                            BANDWIDTH=5
                        fi
                        echo ""
                    fi

                    local _new=$((_cur + 1))
                    echo ""
                    echo -e "  ${BOLD}Select type for container ${_new}:${NC}"
                    echo ""
                    echo -e "    ${GREEN}1.${NC} 🌉 Bridge (obfs4)"
                    echo -e "       Secret entry point for censored users (Iran, China, etc.)"
                    echo -e "       IP stays ${GREEN}unlisted${NC}. Typical bandwidth: ${CYAN}1-10 Mbps${NC}"
                    echo ""
                    echo -e "    ${GREEN}2.${NC} 🔁 Middle Relay"
                    echo -e "       Backbone of the Tor network. Relays encrypted traffic."
                    echo -e "       IP is ${YELLOW}publicly listed${NC}. Typical bandwidth: ${CYAN}10-50+ Mbps${NC}"
                    echo ""
                    echo -e "    ${GREEN}3.${NC} 🚪 Exit Relay"
                    echo -e "       Final hop — traffic exits to the internet through you."
                    echo -e "       IP appears as ${RED}traffic source${NC}. Typical bandwidth: ${CYAN}20-100+ Mbps${NC}"
                    echo ""
                    read -p "  type [1-3]: " _type_choice < /dev/tty || { redraw=false; continue; }
                    local _new_type=""

                    case "$_type_choice" in
                        1)
                            _new_type="bridge"
                            confirm_mixed_types bridge || { redraw=false; continue; }
                            ;;
                        2)
                            _new_type="middle"
                            confirm_mixed_types middle || { redraw=false; continue; }
                            ;;
                        3)
                            confirm_mixed_types exit || { redraw=false; continue; }
                            echo ""
                            echo -e "  ${RED}${BOLD}╔═══════════════════════════════════════════════════════════╗${NC}"
                            echo -e "  ${RED}${BOLD}║              ⚠  EXIT RELAY WARNING  ⚠                     ║${NC}"
                            echo -e "  ${RED}${BOLD}╠═══════════════════════════════════════════════════════════╣${NC}"
                            echo -e "  ${RED}║ Your IP will appear as the source of ALL traffic          ║${NC}"
                            echo -e "  ${RED}║ exiting through this relay. This means:                   ║${NC}"
                            echo -e "  ${RED}║                                                           ║${NC}"
                            echo -e "  ${RED}║ • You WILL receive abuse complaints (DMCA, hacking, etc)  ║${NC}"
                            echo -e "  ${RED}║ • Law enforcement may contact you about user traffic      ║${NC}"
                            echo -e "  ${RED}║ • Some ISPs/hosts explicitly prohibit exit relays         ║${NC}"
                            echo -e "  ${RED}║ • Your IP may be blacklisted by some services             ║${NC}"
                            echo -e "  ${RED}║                                                           ║${NC}"
                            echo -e "  ${RED}║ Only run an exit relay if:                                ║${NC}"
                            echo -e "  ${RED}║ • Your ISP/hosting provider explicitly allows it          ║${NC}"
                            echo -e "  ${RED}║ • You understand the legal implications                   ║${NC}"
                            echo -e "  ${RED}║ • You use a dedicated IP (not your personal one)          ║${NC}"
                            echo -e "  ${RED}${BOLD}╚═══════════════════════════════════════════════════════════╝${NC}"
                            echo ""
                            read -p "  Type 'I UNDERSTAND' to proceed (or anything else to cancel): " _confirm < /dev/tty || { redraw=false; continue; }
                            if [ "$_confirm" = "I UNDERSTAND" ]; then
                                _new_type="exit"
                                echo ""
                                echo -e "  ${BOLD}Exit policy:${NC}"
                                echo -e "    ${GREEN}1.${NC} Reduced — web only (ports 80, 443) ${DIM}(recommended)${NC}"
                                echo -e "    ${GREEN}2.${NC} Default — Tor's standard exit policy"
                                echo -e "    ${GREEN}3.${NC} Full    — all traffic ${RED}(most abuse complaints)${NC}"
                                read -p "  policy [1-3, default=1]: " _pol < /dev/tty || true
                                case "${_pol:-1}" in
                                    2) printf -v "EXIT_POLICY_${_new}" '%s' "default" ;;
                                    3) printf -v "EXIT_POLICY_${_new}" '%s' "full" ;;
                                    *) printf -v "EXIT_POLICY_${_new}" '%s' "reduced" ;;
                                esac
                            else
                                log_info "Exit relay cancelled."
                                redraw=false
                                continue
                            fi
                            ;;
                        *) log_warn "Invalid choice"; redraw=false; continue ;;
                    esac

                    CONTAINER_COUNT=$_new
                    eval "RELAY_TYPE_${_new}='${_new_type}'"
                    # Update main RELAY_TYPE if coming from proxy-only mode
                    if [ "$RELAY_TYPE" = "none" ] || [ -z "$RELAY_TYPE" ]; then
                        RELAY_TYPE="$_new_type"
                    fi
                    save_settings || { load_settings; redraw=false; continue; }

                    local _new_or=$(get_container_orport $_new)
                    local _new_pt=$(get_container_ptport $_new)
                    echo ""
                    log_success "Container ${_new} added (type: ${_new_type})"
                    echo ""
                    echo -e "  ${YELLOW}⚠ Ports to forward (if running from home):${NC}"
                    echo -e "    ${GREEN}${_new_or} TCP${NC} (ORPort)"
                    [ "$_new_type" = "bridge" ] && echo -e "    ${GREEN}${_new_pt} TCP${NC} (obfs4)"
                    echo ""
                    read -p "  Start container now? [Y/n] " _start < /dev/tty || true
                    if [[ ! "$_start" =~ ^[Nn]$ ]]; then
                        run_relay_container $_new && apply_relay_family
                        refresh_services
                    fi
                fi
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            r|R)
                if [ "${CONTAINER_COUNT:-1}" -le 1 ]; then
                    log_warn "Cannot remove the last container"
                else
                    local _last=${CONTAINER_COUNT}
                    local _lname=$(get_container_name $_last)
                    local _ltype=$(get_container_relay_type $_last)
                    echo ""
                    echo -e "  Remove container ${_last} (${_lname}, type: ${_ltype})?"
                    echo -e "  ${DIM}Its keys are saved to ${BACKUP_DIR} first.${NC}"
                    read -p "  Confirm [y/N]: " _rc < /dev/tty || true
                    if [[ "$_rc" =~ ^[Yy]$ ]]; then
                        # Stop and remove the container
                        stop_container "$_lname" 35
                        local _vol=$(get_volume_name $_last) _saved=""
                        if [ -z "$(get_volume_kind "$_vol")" ] || _saved=$(backup_relay_volume $_last); then
                            [ -z "$_saved" ] || log_info "Keys saved: $_saved"
                            docker rm -f "$_lname" &>/dev/null || true
                            docker volume rm "$_vol" &>/dev/null || true
                        else
                            log_warn "Could not back up its keys, so volume $_vol was kept."
                            docker rm -f "$_lname" &>/dev/null || true
                        fi
                        clear_relay_cache $_last
                        # Clear per-container vars
                        local _pv
                        for _pv in RELAY_TYPE BANDWIDTH ORPORT PT_PORT CPUS MEMORY EXIT_POLICY; do unset "${_pv}_${_last}"; done
                        CONTAINER_COUNT=$((_last - 1))
                        save_settings
                        apply_relay_family
                        refresh_services
                        log_success "Container ${_last} removed"
                    fi
                fi
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            c|C)
                if [ "${CONTAINER_COUNT:-1}" -eq 0 ]; then
                    log_warn "There is no relay container. Add one first."
                    redraw=false
                    continue
                fi
                echo ""
                read -p "  Which container to change? [1-${CONTAINER_COUNT:-1}]: " _ci < /dev/tty || { redraw=false; continue; }
                if ! [[ "$_ci" =~ ^[1-5]$ ]] || [ "$_ci" -gt "${CONTAINER_COUNT:-1}" ]; then
                    log_warn "Invalid container number"
                    redraw=false
                    continue
                fi
                local _old_rt=$(get_container_relay_type $_ci) _old_policy=""
                echo ""
                echo -e "  Container ${_ci} is currently: ${BOLD}${_old_rt}${NC}"
                echo ""
                echo -e "    ${GREEN}1.${NC} 🌉 Bridge  — IP unlisted, ${CYAN}1-10 Mbps${NC}"
                echo -e "    ${GREEN}2.${NC} 🔁 Middle  — IP public, ${CYAN}10-50+ Mbps${NC}"
                echo -e "    ${GREEN}3.${NC} 🚪 Exit    — IP is traffic source, ${CYAN}20-100+ Mbps${NC}"
                echo ""
                read -p "  new type [1-3]: " _nt < /dev/tty || { redraw=false; continue; }
                local _change_type=""

                case "$_nt" in
                    1)
                        _change_type="bridge"
                        confirm_mixed_types bridge $_ci || { redraw=false; continue; }
                        ;;
                    2)
                        _change_type="middle"
                        confirm_mixed_types middle $_ci || { redraw=false; continue; }
                        if [ "$_old_rt" = "bridge" ]; then
                            echo ""
                            echo -e "  ${YELLOW}Your IP becomes publicly listed as a Tor relay. That cannot be undone.${NC}"
                            read -p "  Continue? [y/N] " _mwarn < /dev/tty || { redraw=false; continue; }
                            [[ "$_mwarn" =~ ^[Yy]$ ]] || { log_info "Cancelled."; redraw=false; continue; }
                        fi
                        ;;
                    3)
                        confirm_mixed_types exit $_ci || { redraw=false; continue; }
                        echo ""
                        echo -e "  ${RED}${BOLD}⚠  EXIT RELAY WARNING${NC}"
                        echo -e "  ${RED}Your IP will be the apparent source of all exiting traffic.${NC}"
                        echo -e "  ${RED}You WILL receive abuse complaints. Your IP may be blacklisted.${NC}"
                        echo -e "  ${RED}Only proceed if your ISP/host allows it and you understand the risks.${NC}"
                        echo ""
                        read -p "  Type 'I UNDERSTAND' to proceed: " _ec < /dev/tty || { redraw=false; continue; }
                        if [ "$_ec" = "I UNDERSTAND" ]; then
                            _change_type="exit"
                            echo ""
                            echo -e "  ${BOLD}Exit policy:${NC}"
                            echo -e "    ${GREEN}1.${NC} Reduced — web only (80, 443) ${DIM}(recommended)${NC}"
                            echo -e "    ${GREEN}2.${NC} Default — Tor standard"
                            echo -e "    ${GREEN}3.${NC} Full    — all traffic ${RED}(most complaints)${NC}"
                            read -p "  policy [1-3, default=1]: " _ep < /dev/tty || true
                            _old_policy=$(get_container_exit_policy $_ci)
                            case "${_ep:-1}" in
                                2) printf -v "EXIT_POLICY_${_ci}" '%s' "default" ;;
                                3) printf -v "EXIT_POLICY_${_ci}" '%s' "full" ;;
                                *) printf -v "EXIT_POLICY_${_ci}" '%s' "reduced" ;;
                            esac
                        else
                            log_info "Cancelled."
                            redraw=false
                            continue
                        fi
                        ;;
                    *) log_warn "Invalid choice"; redraw=false; continue ;;
                esac

                if [ "$_change_type" = "$_old_rt" ] && { [ "$_change_type" != "exit" ] || [ "$_old_policy" = "$(get_container_exit_policy $_ci)" ]; }; then
                    log_info "Type unchanged"
                else
                    # Containers without a type of their own follow RELAY_TYPE: pin them first
                    local _pi
                    for _pi in $(seq 1 ${CONTAINER_COUNT:-1}); do
                        printf -v "RELAY_TYPE_${_pi}" '%s' "$(get_container_relay_type $_pi)"
                    done
                    printf -v "RELAY_TYPE_${_ci}" '%s' "$_change_type"
                    # Also update global RELAY_TYPE if container 1
                    [ "$_ci" = "1" ] && RELAY_TYPE="$_change_type"
                    save_settings || { load_settings; redraw=false; continue; }
                    log_success "Container ${_ci} changed to: ${_change_type}"
                    if [ "$_old_rt" = "bridge" ] || [ "$_change_type" = "bridge" ]; then
                        echo -e "  ${DIM}It gets a new identity. The old keys are saved to ${BACKUP_DIR}.${NC}"
                    fi
                    echo ""
                    local _cn=$(get_container_name $_ci)
                    if container_running "$_cn"; then
                        read -p "  Restart container to apply? [Y/n] " _rs < /dev/tty || true
                        if [[ ! "$_rs" =~ ^[Nn]$ ]]; then
                            run_relay_container $_ci && apply_relay_family
                            refresh_services
                        fi
                    fi
                fi
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            0|q|Q)
                return
                ;;
            "")
                redraw=false
                ;;
            *)
                echo -e "  ${RED}Invalid choice${NC}"
                redraw=false
                ;;
        esac
    done
}

show_settings_menu() {
    local redraw=true

    while true; do
        if [ "$redraw" = "true" ]; then
            clear
            echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
            echo -e "${CYAN}                    SETTINGS & TOOLS                           ${NC}"
            echo -e "${CYAN}═══════════════════════════════════════════════════════════════${NC}"
        fi
        redraw=true

        echo ""
        echo -e "    ${GREEN}1.${NC} 📋 View Status"
        echo -e "    ${GREEN}2.${NC} 💾 Backup Relay Keys"
        echo -e "    ${GREEN}3.${NC} 📥 Restore Relay Keys"
        echo -e "    ${GREEN}4.${NC} 🔄 Restart Tracker Service"
        echo -e "    ${GREEN}5.${NC} ℹ  Version Info"
        echo -e "    ${GREEN}6.${NC} 🐳 Manage Containers"
        echo -e "    ${GREEN}7.${NC} 🩺 Doctor (check the whole system)"
        echo -e "    ${GREEN}8.${NC} 📊 Traffic Graphs (24h)"
        echo -e "    ${GREEN}9.${NC} ⬆  Update Torware"
        echo -e "    ${GREEN}r.${NC} 🌍 Test from outside (can people reach this server?)"
        echo -e "    ${GREEN}u.${NC} 🗑  Uninstall"
        echo -e "    ${GREEN}0.${NC} ← Back"
        echo ""

        read -p "  Enter choice: " choice < /dev/tty || { echo ""; break; }

        case "$choice" in
            1)
                show_status
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            2)
                backup_keys
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            3)
                restore_keys
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            4)
                setup_tracker_service
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            5)
                show_version
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            6)
                manage_containers
                ;;
            7)
                run_doctor
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            8)
                show_bandwidth_graphs
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            9)
                update_torware
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            r|R)
                check_reachable
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            u|U)
                uninstall && exit 0
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
                ;;
            0|q|Q)
                return
                ;;
            "")
                redraw=false
                ;;
            *)
                echo -e "  ${RED}Invalid choice${NC}"
                redraw=false
                ;;
        esac
    done
}

#═══════════════════════════════════════════════════════════════════════
# Management Script Generation
#═══════════════════════════════════════════════════════════════════════

# Is this file a complete Torware script? (Not an error page or half a download.)
is_torware_script() {
    [ -s "$1" ] && grep -q '^VERSION="' "$1" && grep -q '^main "\$@"' <(tail -n 3 "$1") && bash -n "$1" 2>/dev/null
}

create_management_script() {
    log_info "Creating management script..."

    local script_url="https://raw.githubusercontent.com/SamNet-dev/torware/main/torware.sh"
    local source_file="$0" dest_file="$INSTALL_DIR/torware" tmp new_version
    mkdir -p "$INSTALL_DIR"
    tmp=$(mktemp "$INSTALL_DIR/torware.XXXXXX") || { log_error "Cannot write to $INSTALL_DIR"; return 1; }

    # Installed from a downloaded file: use that. Otherwise (the installed command
    # itself, or "curl | bash") get the latest from GitHub.
    if [ -f "$source_file" ] && [ "$(readlink -f "$source_file" 2>/dev/null)" != "$(readlink -f "$dest_file" 2>/dev/null)" ] && is_torware_script "$source_file"; then
        cp "$source_file" "$tmp"
    else
        log_info "Downloading latest version from GitHub..."
        if ! curl -fsSL --connect-timeout 15 --max-time 120 "$script_url" -o "$tmp"; then
            rm -f "$tmp"
            log_error "Could not download Torware. The installed version was not changed."
            return 1
        fi
    fi
    if ! is_torware_script "$tmp"; then
        rm -f "$tmp"
        log_error "The new script is incomplete. The installed version was not changed."
        return 1
    fi
    new_version=$(sed -n 's/^VERSION="\([0-9.]*\)".*/\1/p' "$tmp" | head -1)
    if [ -f "$dest_file" ] && [ "$new_version" != "$VERSION" ] && [ "$(printf '%s\n%s\n' "$new_version" "$VERSION" | sort -V | tail -1)" = "$VERSION" ]; then
        rm -f "$tmp"
        log_info "The installed version (v${VERSION}) is newer than the published one (v${new_version}). Keeping it."
        return 0
    fi

    # The command must find a custom install directory again
    if [ "$INSTALL_DIR" != "/opt/torware" ]; then
        local dir_line
        printf -v dir_line 'INSTALL_DIR="${INSTALL_DIR:-%s}"' "$INSTALL_DIR"
        NEW_LINE="$dir_line" awk '/^INSTALL_DIR="\$\{INSTALL_DIR:-/ {print ENVIRON["NEW_LINE"]; next} {print}' "$tmp" > "$tmp.new" && mv "$tmp.new" "$tmp"
    fi

    chmod 755 "$tmp"
    if ! mv "$tmp" "$dest_file"; then
        rm -f "$tmp"
        log_error "Failed to install the management script"
        return 1
    fi
    mkdir -p /usr/local/bin
    ln -sf "$dest_file" /usr/local/bin/torware

    # Verify symlink
    if [ ! -x /usr/local/bin/torware ]; then
        log_warn "Symlink creation may have failed — try running 'torware' from $dest_file directly"
    fi

    log_success "Management CLI installed: /usr/local/bin/torware (v${new_version})"
}

# New script first, then let that one update everything else
update_torware() {
    [ -f "$INSTALL_DIR/settings.conf" ] || { log_error "Torware is not installed."; return 1; }
    create_management_script || return 1
    if grep -q '_post_update)' "$INSTALL_DIR/torware"; then
        "$INSTALL_DIR/torware" _post_update
    else
        apply_update
    fi
}

# Bring the containers, services and settings file up to the version of this script
apply_update() {
    load_settings || return 1
    local i images="" rc=0
    # Write the file again in the current format
    save_settings || return 1
    for i in $(seq 1 ${CONTAINER_COUNT:-1}); do images+="$(get_docker_image $i)"$'\n'; done
    [ "$SNOWFLAKE_ENABLED" = "true" ] && images+="$SNOWFLAKE_IMAGE"$'\n'
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        images+="$WEBTUNNEL_IMAGE"$'\n'
        [ "$WEBTUNNEL_WEB" = "own" ] || images+="$WEBTUNNEL_WEB_IMAGE"$'\n'
    fi
    [ "$MTPROXY_ENABLED" = "true" ] && images+="$MTPROXY_IMAGE"$'\n'
    while read -r i; do
        [ -z "$i" ] || refresh_image "$i" || rc=1
    done < <(printf '%s' "$images" | sort -u)
    # Recreates only the containers whose image or settings changed
    start_all || rc=1
    setup_autostart
    refresh_services || rc=1
    if [ "$rc" -eq 0 ]; then
        log_success "Torware v${VERSION} is up to date."
    else
        log_warn "The update finished with errors. See the messages above."
    fi
    return $rc
}

#═══════════════════════════════════════════════════════════════════════
# Installation Summary
#═══════════════════════════════════════════════════════════════════════

print_summary() {
    echo ""
    echo -e "${GREEN}╔═══════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║                                                                   ║${NC}"
    echo -e "${GREEN}║              🧅 TORWARE INSTALLED SUCCESSFULLY!                   ║${NC}"
    echo -e "${GREEN}║                                                                   ║${NC}"
    echo -e "${GREEN}╠═══════════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${GREEN}║                                                                   ║${NC}"
    if [ "${CONTAINER_COUNT:-1}" -gt 0 ]; then
    echo -e "${GREEN}║  Your Tor relay is now running!                                   ║${NC}"
    elif [ "$WEBTUNNEL_ENABLED" = "true" ]; then
    echo -e "${GREEN}║  Your WebTunnel bridge is now running!                            ║${NC}"
    else
    echo -e "${GREEN}║  Your proxy is now running!                                       ║${NC}"
    fi
    echo -e "${GREEN}║                                                                   ║${NC}"
    echo -e "${GREEN}║  Commands:                                                        ║${NC}"
    echo -e "${GREEN}║    torware menu        - Interactive management menu              ║${NC}"
    echo -e "${GREEN}║    torware status       - Show what is running                    ║${NC}"
    echo -e "${GREEN}║    torware health       - Run health diagnostics                  ║${NC}"
    if [ -n "$(relay_ids)" ] || [ "$MTPROXY_ENABLED" = "true" ]; then
    echo -e "${GREEN}║    torware reachable    - Test: can people reach this server?     ║${NC}"
    fi
    if [ -n "$(relay_ids)" ]; then
    echo -e "${GREEN}║    torware fingerprint  - Show relay fingerprint                  ║${NC}"
    fi
    local _s_any_bridge=false
    for _si in $(relay_ids); do
        [ "$(get_container_relay_type $_si)" = "bridge" ] && _s_any_bridge=true
    done
    if [ "$_s_any_bridge" = "true" ]; then
    echo -e "${GREEN}║    torware bridge-line  - Show bridge line for sharing            ║${NC}"
    fi
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
    echo -e "${GREEN}║    torware snowflake    - Snowflake proxy status                  ║${NC}"
    fi
    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
    echo -e "${GREEN}║    torware unbounded    - Unbounded (Lantern) proxy status        ║${NC}"
    fi
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
    echo -e "${GREEN}║    torware webtunnel    - WebTunnel bridge status and settings    ║${NC}"
    fi
    if [ "$MTPROXY_ENABLED" = "true" ]; then
    echo -e "${GREEN}║    torware mtproxy      - MTProxy (Telegram) proxy status         ║${NC}"
    fi
    echo -e "${GREEN}║    torware logs         - Stream container logs                   ║${NC}"
    echo -e "${GREEN}║    torware --help       - Full command reference                  ║${NC}"
    echo -e "${GREEN}║                                                                   ║${NC}"
    if [ "${CONTAINER_COUNT:-1}" -gt 0 ]; then
    echo -e "${GREEN}║  A new relay needs time: hours until Tor lists it, and days or    ║${NC}"
    echo -e "${GREEN}║  weeks until it gets much traffic.                                ║${NC}"
    echo -e "${GREEN}║                                                                   ║${NC}"
    fi
    echo -e "${GREEN}╚═══════════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    # Show firewall reminder
    local count=${CONTAINER_COUNT:-1}
    [ -z "$(relay_ids)" ] && [ "$MTPROXY_ENABLED" != "true" ] || echo -e "${YELLOW}  ⚠ If you have a firewall enabled, make sure these ports are open:${NC}"
    for i in $(seq 1 $count); do
        local orport=$(get_container_orport $i)
        local _rt=$(get_container_relay_type $i)
        if [ "$_rt" = "bridge" ]; then
            local ptport=$(get_container_ptport $i)
            echo -e "    Relay $i (bridge): ORPort ${GREEN}${orport}/tcp${NC}, obfs4 ${GREEN}${ptport}/tcp${NC}"
        else
            echo -e "    Relay $i ($_rt): ORPort ${GREEN}${orport}/tcp${NC}"
        fi
    done
    if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
        echo -e "    Snowflake: No port forwarding needed (WebRTC auto-traversal)"
    fi
    if [ "$UNBOUNDED_ENABLED" = "true" ]; then
        echo -e "    Unbounded: No port forwarding needed (WebRTC auto-traversal)"
    fi
    if [ "$MTPROXY_ENABLED" = "true" ]; then
        echo -e "    MTProxy: Port ${GREEN}${MTPROXY_PORT}/tcp${NC}"
    fi
    if [ "$WEBTUNNEL_ENABLED" = "true" ]; then
        echo -e "    WebTunnel: Ports ${GREEN}80/tcp${NC} and ${GREEN}443/tcp${NC}, and ${WEBTUNNEL_DOMAIN} must point to this server"
        [ "$WEBTUNNEL_WEB" != "own" ] || show_webtunnel_nginx
    fi
    echo ""
}

#═══════════════════════════════════════════════════════════════════════
# MTProxy Menu (Telegram Proxy Settings)
#═══════════════════════════════════════════════════════════════════════

show_mtproxy_menu() {
                if [ "$MTPROXY_ENABLED" = "true" ]; then
                    echo ""
                    echo -e "${CYAN}═══ MTProxy (Telegram) ═══${NC}"
                    echo ""
                    local _mtpn="$MTPROXY_CONTAINER"
                    local _mtps="${RED}Stopped${NC}"
                    is_mtproxy_running && _mtps="${GREEN}Running${NC}"
                    local _mtp_stats=$(get_mtproxy_stats 2>/dev/null)
                    local _mtp_in=$(echo "$_mtp_stats" | awk '{print $1}')
                    local _mtp_out=$(echo "$_mtp_stats" | awk '{print $2}')
                    echo -e "  Status:      [${_mtps}]"
                    echo -e "  Traffic:     ↓ ${CYAN}$(format_bytes ${_mtp_in:-0})${NC}  ↑ ${CYAN}$(format_bytes ${_mtp_out:-0})${NC}"
                    echo -e "  Port:        ${CYAN}${MTPROXY_PORT}${NC}"
                    echo -e "  FakeTLS:     ${CYAN}${MTPROXY_DOMAIN}${NC}"
                    echo -e "  Max Conns:   ${CYAN}${MTPROXY_CONCURRENCY:-8192}${NC}"
                    if [ -n "$MTPROXY_BLOCKLIST_COUNTRIES" ]; then
                        echo -e "  Geo-Block:   ${YELLOW}${MTPROXY_BLOCKLIST_COUNTRIES}${NC}"
                    else
                        echo -e "  Geo-Block:   ${DIM}None${NC}"
                    fi
                    echo -e "  CPU/RAM:     ${CYAN}${MTPROXY_CPUS:-0.5}${NC} / ${CYAN}${MTPROXY_MEMORY:-128m}${NC}"
                    echo ""
                    echo -e "    1. Show proxy link & QR code"
                    echo -e "    2. Restart MTProxy"
                    echo -e "    3. Stop MTProxy"
                    echo -e "    4. Disable MTProxy"
                    echo -e "    5. Change settings (port/domain/resources)"
                    echo -e "    6. Regenerate secret"
                    echo -e "    7. Security settings (connection limit, geo-block)"
                    echo -e "    ${RED}8. Remove MTProxy (stop, remove container & image)${NC}"
                    if [ "$TELEGRAM_ENABLED" = "true" ]; then
                        echo -e "    9. 📱 Send details & QR code via Telegram"
                    fi
                    echo -e "    0. Back"
                    read -p "  choice: " mtp_choice < /dev/tty || true
                    case "${mtp_choice:-0}" in
                        1)
                            echo ""
                            show_mtproxy_qr
                            echo ""
                            echo -e "  ${BOLD}tg:// link (for sharing):${NC}"
                            echo -e "  ${CYAN}$(get_mtproxy_link)${NC}"
                            ;;
                        2) restart_mtproxy_container ;;
                        3)
                            stop_mtproxy_container
                            log_warn "MTProxy stopped but still enabled. It will restart on next 'torware start'. Use option 4 to disable permanently."
                            ;;
                        4)
                            stop_mtproxy_container
                            docker rm -f "$MTPROXY_CONTAINER" &>/dev/null || true
                            MTPROXY_ENABLED="false"
                            save_settings && log_success "MTProxy disabled"
                            ;;
                        5)
                            echo ""
                            echo -e "  ${BOLD}MTProxy Settings${NC}"
                            echo ""
                            local _mtp_old_port="$MTPROXY_PORT" _mtp_old_domain="$MTPROXY_DOMAIN"
                            echo -e "  ${DIM}Note: MTProxy uses host networking. Choose an available port.${NC}"
                            echo -e "  ${DIM}Common choices: 443, 8443, 8080, 9443${NC}"
                            read -p "    Port [${MTPROXY_PORT}]: " _mtp_port < /dev/tty || true
                            if [ -n "$_mtp_port" ] && [ "$_mtp_port" != "$MTPROXY_PORT" ]; then
                                if port_in_use "$_mtp_port"; then
                                    log_warn "Port ${_mtp_port} is already in use. Keeping ${MTPROXY_PORT}."
                                else
                                    set_mtproxy_port "$_mtp_port" || log_warn "Keeping port ${MTPROXY_PORT}"
                                fi
                            fi
                            echo ""
                            echo -e "  ${DIM}FakeTLS domain (traffic disguised as HTTPS to this domain):${NC}"
                            echo -e "  ${DIM}  1. cloudflare.com${NC}"
                            echo -e "  ${DIM}  2. google.com${NC}"
                            echo -e "  ${DIM}  3. Keep current (${MTPROXY_DOMAIN})${NC}"
                            echo -e "  ${DIM}  4. Custom domain${NC}"
                            read -p "    Domain choice [3]: " _mtp_dom < /dev/tty || true
                            case "${_mtp_dom:-3}" in
                                1) MTPROXY_DOMAIN="cloudflare.com" ;;
                                2) MTPROXY_DOMAIN="google.com" ;;
                                4)
                                    read -p "    Enter domain: " _mtp_cdom < /dev/tty || true
                                    set_mtproxy_domain "$_mtp_cdom" || log_warn "Keeping ${MTPROXY_DOMAIN}"
                                    ;;
                            esac
                            if [ "$MTPROXY_DOMAIN" != "$_mtp_old_domain" ]; then
                                # The domain is part of the secret. The restart makes a new one.
                                log_warn "New domain, new secret: old proxy links stop working after the restart."
                            fi
                            echo ""
                            read -p "    CPU cores [${MTPROXY_CPUS:-0.5}]: " _mtp_cpu < /dev/tty || true
                            read -p "    RAM limit [${MTPROXY_MEMORY:-128m}]: " _mtp_mem < /dev/tty || true
                            if [ -n "$_mtp_cpu" ]; then
                                valid_cpus "$_mtp_cpu" && MTPROXY_CPUS="$_mtp_cpu" || log_warn "Invalid CPU"
                            fi
                            if [ -n "$_mtp_mem" ]; then
                                valid_memory "$_mtp_mem" && MTPROXY_MEMORY="$(echo "$_mtp_mem" | tr '[:upper:]' '[:lower:]')" || log_warn "Invalid RAM"
                            fi
                            # Warn if port changed - URL will be different
                            if [ "$MTPROXY_PORT" != "$_mtp_old_port" ]; then
                                echo ""
                                log_warn "Port changed from ${_mtp_old_port} to ${MTPROXY_PORT}"
                                log_warn "The proxy URL has changed! Old links will no longer work."
                                echo -e "  ${DIM}Users will need the new link to connect.${NC}"
                            fi
                            echo ""
                            # Saved together with the restart: otherwise the links would not match the running proxy
                            read -p "  Save and restart MTProxy? [Y/n] " _mtp_rs < /dev/tty || _mtp_rs="n"
                            if [[ "$_mtp_rs" =~ ^[Nn]$ ]]; then
                                load_settings
                                log_info "Nothing was changed."
                            elif save_settings && restart_mtproxy_container; then
                                log_success "MTProxy settings updated"
                                [ "$TELEGRAM_ENABLED" = "true" ] && log_info "The bot sends you the current link."
                            fi
                            ;;
                        6)
                            echo ""
                            read -p "  Regenerate secret? Old links will stop working. [y/N] " _mtp_regen < /dev/tty || true
                            if [[ "$_mtp_regen" =~ ^[Yy]$ ]]; then
                                MTPROXY_SECRET=""
                                if restart_mtproxy_container; then
                                    log_success "New secret generated. Show the new link with option 1."
                                    [ "$TELEGRAM_ENABLED" = "true" ] && log_info "The bot sends you the new link."
                                else
                                    # Do not lose the working secret because of a failed start
                                    load_settings
                                fi
                            fi
                            ;;
                        7)
                            echo ""
                            echo -e "  ${BOLD}Security Settings${NC}"
                            echo ""
                            echo -e "  ${DIM}Max concurrent connections (default: 8192):${NC}"
                            read -p "    Max connections [${MTPROXY_CONCURRENCY:-8192}]: " _mtp_conc < /dev/tty || true
                            if [ -n "$_mtp_conc" ]; then
                                [[ "$_mtp_conc" =~ ^[1-9][0-9]{0,6}$ ]] && MTPROXY_CONCURRENCY="$_mtp_conc" || log_warn "Invalid number, keeping ${MTPROXY_CONCURRENCY}"
                            fi
                            echo ""
                            echo -e "  ${BOLD}Geo-blocking (block connections from specific countries)${NC}"
                            echo -e "  ${DIM}Block countries that don't need censorship circumvention${NC}"
                            echo -e "  ${DIM}(reduces abuse from data centers in open-internet regions)${NC}"
                            echo ""
                            if [ -n "$MTPROXY_BLOCKLIST_COUNTRIES" ]; then
                                echo -e "  Current blocklist: ${YELLOW}$MTPROXY_BLOCKLIST_COUNTRIES${NC}"
                            else
                                echo -e "  Current blocklist: ${GREEN}None (all allowed)${NC}"
                            fi
                            echo ""
                            echo -e "  ${DIM}Available countries to block:${NC}"
                            echo -e "    ${GREEN}1.${NC} US - United States"
                            echo -e "    ${GREEN}2.${NC} DE - Germany"
                            echo -e "    ${GREEN}3.${NC} NL - Netherlands"
                            echo -e "    ${GREEN}4.${NC} FR - France"
                            echo -e "    ${GREEN}5.${NC} GB - United Kingdom"
                            echo -e "    ${GREEN}6.${NC} SG - Singapore"
                            echo -e "    ${GREEN}7.${NC} JP - Japan"
                            echo -e "    ${GREEN}8.${NC} CA - Canada"
                            echo -e "    ${GREEN}9.${NC} AU - Australia"
                            echo -e "   ${GREEN}10.${NC} KR - South Korea"
                            echo -e "   ${GREEN}11.${NC} CN - China"
                            echo -e "   ${GREEN}12.${NC} RU - Russia"
                            echo ""
                            echo -e "  ${DIM}Enter numbers separated by commas (e.g., 1,2,3) or 'clear' to disable${NC}"
                            read -p "    Select countries to block: " _mtp_block_sel < /dev/tty || true
                            if [ -n "$_mtp_block_sel" ]; then
                                if [ "$_mtp_block_sel" = "clear" ] || [ "$_mtp_block_sel" = "none" ] || [ "$_mtp_block_sel" = "0" ]; then
                                    MTPROXY_BLOCKLIST_COUNTRIES=""
                                    log_info "Geo-blocking disabled"
                                else
                                    # Map numbers to country codes
                                    local _geo_codes=""
                                    local _geo_map=("" "US" "DE" "NL" "FR" "GB" "SG" "JP" "CA" "AU" "KR" "CN" "RU")
                                    for _num in $(echo "$_mtp_block_sel" | tr ',' ' '); do
                                        if [[ "$_num" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$_num))" -ge 1 ] && [ "$((10#$_num))" -le 12 ]; then
                                            _num="${_geo_map[$((10#$_num))]}"
                                            [[ ",$_geo_codes," == *",$_num,"* ]] || _geo_codes+="${_geo_codes:+,}${_num}"
                                        else
                                            log_warn "Ignored: ${_num}"
                                        fi
                                    done
                                    if [ -n "$_geo_codes" ]; then
                                        MTPROXY_BLOCKLIST_COUNTRIES="$_geo_codes"
                                        log_info "Will block: $_geo_codes"
                                    fi
                                fi
                            fi
                            echo ""
                            read -p "  Save and restart MTProxy? [Y/n] " _mtp_sec_rs < /dev/tty || _mtp_sec_rs="n"
                            if [[ "$_mtp_sec_rs" =~ ^[Nn]$ ]]; then
                                load_settings
                                log_info "Nothing was changed."
                            elif save_settings && restart_mtproxy_container; then
                                log_success "Security settings updated"
                            fi
                            ;;
                        8)
                            echo ""
                            read -p "  Are you sure? This will remove the container and image. [y/N] " _mtp_rm < /dev/tty || true
                            if [[ "$_mtp_rm" =~ ^[Yy]$ ]]; then
                                stop_mtproxy_container
                                docker rm -f "$MTPROXY_CONTAINER" &>/dev/null || true
                                docker rmi "$MTPROXY_IMAGE" &>/dev/null || true
                                MTPROXY_ENABLED="false"
                                rm -rf "$INSTALL_DIR/mtproxy" 2>/dev/null || true
                                MTPROXY_SECRET=""
                                save_settings
                                log_success "MTProxy fully removed"
                            else
                                log_info "Cancelled"
                            fi
                            ;;
                        9)
                            echo ""
                            if [ "$TELEGRAM_ENABLED" != "true" ]; then
                                log_warn "Telegram bot is not enabled."
                                echo -e "  ${DIM}Enable Telegram notifications first from the main menu.${NC}"
                            elif ! is_mtproxy_running; then
                                log_warn "MTProxy is not running. Start it first."
                            else
                                echo -ne "  Sending link & QR to Telegram... "
                                if telegram_notify_mtproxy_started; then
                                    echo -e "${GREEN}✓ Sent!${NC}"
                                else
                                    echo -e "${RED}✗ Failed${NC}"
                                fi
                            fi
                            ;;
                    esac
                else
                    echo ""
                    echo -e "  ${BOLD}📱 MTProxy (Telegram Proxy)${NC}"
                    echo ""
                    echo -e "  Run a proxy that helps censored users access Telegram."
                    echo -e "  Uses FakeTLS to disguise traffic as normal HTTPS."
                    echo -e "  Very lightweight (~50MB RAM). Share link/QR with users."
                    echo ""
                    read -p "  Enable MTProxy? [y/N] " mtp_en < /dev/tty || true
                    if [[ "$mtp_en" =~ ^[Yy]$ ]]; then
                        MTPROXY_ENABLED="true"
                        echo ""
                        echo -e "  ${DIM}FakeTLS domain (traffic disguised as HTTPS to this domain):${NC}"
                        echo -e "  ${DIM}  1. cloudflare.com (recommended)${NC}"
                        echo -e "  ${DIM}  2. google.com${NC}"
                        echo -e "  ${DIM}  3. Custom domain${NC}"
                        read -p "  Domain choice [1]: " _mtp_dom < /dev/tty || true
                        case "${_mtp_dom:-1}" in
                            2) MTPROXY_DOMAIN="google.com" ;;
                            3)
                                read -p "  Enter domain: " _mtp_cdom < /dev/tty || true
                                set_mtproxy_domain "$_mtp_cdom" || { MTPROXY_DOMAIN="cloudflare.com"; log_warn "Using cloudflare.com"; }
                                ;;
                            *) MTPROXY_DOMAIN="cloudflare.com" ;;
                        esac
                        echo ""
                        echo -e "  ${DIM}MTProxy uses host networking. Choose an available port.${NC}"
                        echo -e "  ${DIM}Common choices: 443, 8443, 8080, 9443${NC}"
                        read -p "  Port [8443]: " _mtp_port < /dev/tty || true
                        set_mtproxy_port "${_mtp_port:-8443}" || { MTPROXY_PORT=8443; log_warn "Using port 8443"; }
                        save_settings && run_mtproxy_container && show_mtproxy_qr
                    fi
                fi
                read -n 1 -s -r -p "  Press any key to continue..." < /dev/tty
}

#═══════════════════════════════════════════════════════════════════════
# CLI Entry Point
#═══════════════════════════════════════════════════════════════════════

cli_main() {
    case "${1:-}" in
        version|--version|-v) show_version; return ;;
        help) show_help; return ;;
    esac
    check_root
    case "${1:-}" in
        # These must also work when the settings are missing or broken
        uninstall|doctor) load_settings || true ;;
        *)
            if [ ! -f "$INSTALL_DIR/settings.conf" ]; then
                log_error "Torware is not installed. Install it with: sudo bash torware.sh"
                return 1
            fi
            # Never go on with default settings: that would replace the real setup
            load_settings || return 1
            ;;
    esac
    # Tools for the features below; a box may have lost them since the installation
    if [ "$1" != "uninstall" ] && ! command -v docker &>/dev/null; then
        log_error "Docker is not installed. Reinstall it, or run: sudo bash torware.sh --force"
        [ "$1" = "doctor" ] || return 1
    fi

    case "$1" in
        start)
            wait_for_docker || { log_error "Docker does not respond"; return 1; }
            start_all; local rc=$?
            start_background_scripts
            return $rc
            ;;
        stop)
            stop_all
            ;;
        restart)
            restart_all
            ;;
        update)
            update_torware
            ;;
        _post_update)
            apply_update
            ;;
        status)
            show_status
            ;;
        dashboard|dash)
            show_dashboard
            ;;
        stats)
            show_advanced_stats
            ;;
        peers)
            show_peers
            ;;
        menu)
            show_menu
            ;;
        logs)
            show_logs
            ;;
        health)
            health_check
            ;;
        doctor)
            run_doctor
            ;;
        graphs|graph|bandwidth)
            show_bandwidth_graphs
            ;;
        fingerprint)
            show_fingerprint
            ;;
        bridge-line|bridgeline)
            show_bridge_line
            ;;
        backup)
            backup_keys
            ;;
        restore)
            restore_keys
            ;;
        snowflake)
            if [ "$SNOWFLAKE_ENABLED" = "true" ]; then
                echo -e "  Snowflake proxy: ${GREEN}enabled${NC}"
                if is_snowflake_running; then
                    echo -e "  Status: ${GREEN}running${NC}"
                    local sf_s=$(get_snowflake_stats 2>/dev/null)
                    echo -e "  Connections: $(echo "$sf_s" | awk '{print $1}')"
                    echo -e "  Traffic: ↓ $(format_bytes $(echo "$sf_s" | awk '{print $2}'))  ↑ $(format_bytes $(echo "$sf_s" | awk '{print $3}'))"
                else
                    echo -e "  Status: ${RED}stopped${NC}"
                    echo -e "  Run 'torware start' to start all containers"
                fi
            else
                echo -e "  Snowflake proxy: ${DIM}disabled${NC}"
                echo -e "  Enable via 'torware menu' > Snowflake option"
            fi
            ;;
        unbounded)
            if [ "$UNBOUNDED_ENABLED" = "true" ]; then
                echo -e "  Unbounded proxy (Lantern): ${GREEN}enabled${NC}"
                if is_unbounded_running; then
                    echo -e "  Status: ${GREEN}running${NC}"
                    local ub_s=$(get_unbounded_stats 2>/dev/null)
                    echo -e "  Live connections: $(echo "$ub_s" | awk '{print $1}')  |  All-time: $(echo "$ub_s" | awk '{print $2}')"
                else
                    echo -e "  Status: ${RED}stopped${NC}"
                    echo -e "  Run 'torware start' to start all containers"
                fi
            else
                echo -e "  Unbounded proxy (Lantern): ${DIM}disabled${NC}"
                echo -e "  Enable via 'torware menu' > Unbounded option"
            fi
            ;;
        webtunnel)
            show_webtunnel_menu
            ;;
        reachable)
            check_reachable
            ;;
        mtproxy)
            show_mtproxy_menu
            ;;
        uninstall)
            uninstall
            ;;
    esac
}

#═══════════════════════════════════════════════════════════════════════
# Main Installer
#═══════════════════════════════════════════════════════════════════════

main() {
    # Parse arguments — extract flags first, then dispatch commands
    local _args=()
    for _arg in "$@"; do
        case "$_arg" in
            --force) FORCE_REINSTALL=true ;;
            --help|-h) show_help; exit 0 ;;
            *) _args+=("$_arg") ;;
        esac
    done

    # Dispatch CLI commands if any non-flag args remain
    if [ ${#_args[@]} -gt 0 ]; then
        case "${_args[0]}" in
            start|stop|restart|status|dashboard|dash|stats|peers|menu|logs|health|fingerprint|bridge-line|bridgeline|backup|restore|snowflake|unbounded|webtunnel|reachable|mtproxy|version|--version|-v|uninstall|help|doctor|graphs|graph|bandwidth|update|_post_update)
                cli_main "${_args[@]}"
                exit $?
                ;;
            *)
                log_error "Unknown command: ${_args[0]}"
                show_help
                exit 1
                ;;
        esac
    fi

    # "torware" without a command opens the menu
    if [ "$FORCE_REINSTALL" != "true" ] && [ -f "$INSTALL_DIR/settings.conf" ] && \
        [ "$(readlink -f "$0" 2>/dev/null)" = "$(readlink -f "$INSTALL_DIR/torware" 2>/dev/null)" ]; then
        cli_main menu
        exit $?
    fi

    # If we get here, we're in installer mode
    check_root
    print_header
    detect_os

    echo ""

    # Check if already installed
    if [ -f "$INSTALL_DIR/settings.conf" ] && [ "$FORCE_REINSTALL" != "true" ]; then
        echo -e "${CYAN}  Torware is already installed.${NC}"
        echo ""
        echo "  What would you like to do?"
        echo ""
        echo "  1. 📊 Open management menu"
        echo "  2. ⬆  Update Torware (keeps containers & settings)"
        echo "  3. 🔄 Reinstall (fresh install)"
        echo "  4. 🗑  Uninstall"
        echo "  0. 🚪 Exit"
        echo ""
        read -p "  Enter choice: " choice < /dev/tty || { echo -e "\n  ${RED}Input error.${NC}"; exit 1; }

        case "$choice" in
            1)
                echo -e "${CYAN}Opening management menu...${NC}"
                [ -x "$INSTALL_DIR/torware" ] || create_management_script || exit 1
                exec "$INSTALL_DIR/torware" menu
                ;;
            2)
                echo ""
                update_torware || exit 1
                echo ""
                read -n 1 -s -r -p "  Press any key to open the menu..." < /dev/tty
                exec "$INSTALL_DIR/torware" menu
                ;;
            3)
                echo ""
                log_info "Starting fresh reinstall..."
                log_info "Relay identities, backups, Telegram settings and statistics are kept."
                ;;
            4)
                load_settings || true
                uninstall
                exit 0
                ;;
            0)
                echo "Exiting."
                exit 0
                ;;
            *)
                echo -e "${RED}Invalid choice.${NC}"
                exit 1
                ;;
        esac
    fi

    # A reinstall keeps the Telegram bot and the MTProxy secret (its links stay valid)
    local _old_settings=false
    if [ -f "$INSTALL_DIR/settings.conf" ]; then
        if load_settings; then
            _old_settings=true
        elif { : < /dev/tty; } 2>/dev/null; then
            local _bad_copy="$INSTALL_DIR/settings.conf.bad-$(date '+%Y%m%d_%H%M%S')"
            cp -p "$INSTALL_DIR/settings.conf" "$_bad_copy" || exit 1
            log_warn "The old settings cannot be read. The Telegram bot and MTProxy must be set up again."
            log_info "The old file was copied to $_bad_copy"
        else
            log_error "Nothing was changed. Fix the settings file, then run this again."
            exit 1
        fi
    fi

    # Check dependencies
    log_info "Checking dependencies..."
    check_dependencies

    echo ""

    # Interactive settings. Without a terminal nobody can answer: keep what is set, or use the defaults.
    if { : < /dev/tty; } 2>/dev/null; then
        prompt_relay_settings
    elif [ "$_old_settings" = "true" ]; then
        log_info "No terminal: the current settings are kept."
    else
        log_info "No terminal: installing with the default settings."
        prompt_relay_settings 2> >(grep -v '/dev/tty' >&2)
    fi

    echo ""
    echo -e "${CYAN}Starting installation...${NC}"
    echo ""

    #───────────────────────────────────────────────────────────────
    # Installation Steps
    #───────────────────────────────────────────────────────────────

    # Step 1: Install Docker
    log_info "Step 1/5: Installing Docker..."
    if ! install_docker; then
        log_error "Docker installation failed. Cannot continue."
        exit 1
    fi

    echo ""

    # Step 2: Check for backup restore
    log_info "Step 2/5: Checking for previous relay identity..."
    check_and_offer_backup_restore || true

    echo ""

    # Step 3: Save settings and create the management CLI. Before the start, so that
    # a failed start leaves an installation that can be repaired.
    log_info "Step 3/5: Saving settings..."
    if ! save_settings; then
        log_error "Failed to save settings."
        exit 1
    fi
    mkdir -p "$STATS_DIR"
    create_management_script || log_warn "The 'torware' command is missing. Run this installer again to add it."

    echo ""

    # Step 4: Start relay containers
    log_info "Step 4/5: Starting Torware..."
    local _started=true
    run_all_containers || _started=false

    echo ""

    # Step 5: Auto-start, tracker and Telegram bot
    log_info "Step 5/5: Setting up auto-start & tracker..."
    setup_autostart
    refresh_services || true

    if [ "$_started" != "true" ]; then
        echo ""
        log_error "Torware is installed, but not everything started. See the messages above."
        log_info "Fix the problem, then run: sudo torware start"
        log_info "To find out more: sudo torware doctor"
        exit 1
    fi
    print_summary

    local open_menu=""
    printf 'Open management menu now? [Y/n] '
    { read -r open_menu < /dev/tty; } 2>/dev/null || open_menu="n"
    if [[ ! "$open_menu" =~ ^[Nn]$ ]] && [ -x "$INSTALL_DIR/torware" ]; then
        "$INSTALL_DIR/torware" menu
    fi
}

# One line, so that bash has read all of it before an update replaces this file
main "$@"; exit $?
