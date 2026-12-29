#!/bin/bash
# Unit tests of torware.sh. They need no root, no Docker and no network, and change
# nothing on this machine: bash tests/unit.sh
cd "$(dirname "$0")/.." || exit 1
WORK=$(mktemp -d) || exit 1
export INSTALL_DIR="$WORK/torware" TMPDIR="$WORK"
mkdir -p "$INSTALL_DIR"

# Everything except the last line, which starts the program
sed '$d' torware.sh > "$WORK/lib.sh"
# shellcheck source=/dev/null
. "$WORK/lib.sh"
trap 'rm -rf "$WORK"' EXIT

FAILED=0 COUNT=0
is() { # name, wanted, got
    COUNT=$((COUNT + 1))
    [ "$2" = "$3" ] && return
    FAILED=$((FAILED + 1))
    printf 'FAILED: %s\n  wanted: %s\n  got:    %s\n' "$1" "$2" "$3"
}
yes_() { local name="$1"; shift; "$@" >/dev/null 2>&1; is "$name" 0 "$?"; }
no_() { local name="$1"; shift; ! "$@" >/dev/null 2>&1; is "$name (must fail)" 0 "$?"; }

# No test may touch Docker or the network
docker() { return 1; }
curl() { return 1; }

# ── the script itself ──
yes_ "is_torware_script accepts this script" is_torware_script torware.sh
head -c 100000 torware.sh > "$WORK/half.sh"
no_ "is_torware_script refuses half a download" is_torware_script "$WORK/half.sh"
echo '404: Not Found' > "$WORK/404"
no_ "is_torware_script refuses an error page" is_torware_script "$WORK/404"
yes_ "the changelog has the current version" grep -q "^### v$VERSION " README.md

# ── checks of input ──
for v in 1 80 65535; do yes_ "port $v" validate_port "$v"; done
for v in 0 65536 080 -1 "" "1 2" abc; do no_ "port '$v'" validate_port "$v"; done
for v in example.com a.b-c.org; do yes_ "domain $v" valid_domain "$v"; done
for v in "" localhost "a b.com" 'a";b.com' -a.com 'x.com/y'; do no_ "domain '$v'" valid_domain "$v"; done
yes_ "IP" is_ipv4 203.0.113.9
for v in 1.2.3 1.2.3.256 a.b.c.d ""; do no_ "IP '$v'" is_ipv4 "$v"; done
yes_ "memory 512m" valid_memory 512m
no_ "memory 'x'" valid_memory x
yes_ "cpus 1.5" valid_cpus 1.5
no_ "cpus 'all'" valid_cpus all

# ── text ──
is "format_bytes" "1.50 MB" "$(format_bytes 1572864)"
is "format_bytes of 0" "0 B" "$(format_bytes 0)"
is "country name" "Germany" "$(country_code_to_name de)"
is "escape_md" 'a\_b' "$(escape_md a_b)"

# ── settings file ──
NICKNAME="My Relay_1" CONTACT_INFO='ops "x" <ops@example.org>' RELAY_TYPE=middle CONTAINER_COUNT=2 RELAY_TYPE_2=exit
BANDWIDTH=20 WEBTUNNEL_ENABLED=true WEBTUNNEL_DOMAIN=www.example.org WEBTUNNEL_PATH=abcDEF123456
yes_ "save_settings" save_settings
NICKNAME="" CONTACT_INFO="" RELAY_TYPE=bridge CONTAINER_COUNT=1 RELAY_TYPE_2="" WEBTUNNEL_ENABLED=false WEBTUNNEL_DOMAIN="" WEBTUNNEL_PATH=""
load_settings
is "nickname without forbidden characters" MyRelay1 "$NICKNAME"
is "contact without quotes" 'ops x <ops@example.org>' "$CONTACT_INFO"
is "relay type" "middle exit" "$RELAY_TYPE $(get_container_relay_type 2)"
is "WebTunnel settings" "true www.example.org abcDEF123456" "$WEBTUNNEL_ENABLED $WEBTUNNEL_DOMAIN $WEBTUNNEL_PATH"
is "settings are private" 600 "$(stat -c %a "$INSTALL_DIR/settings.conf")"

before=$(cksum < "$INSTALL_DIR/settings.conf")
for v in "NICKNAME='\$(touch $WORK/pwned)'" 'BANDWIDTH=`id`' "NICKNAME='a'; touch $WORK/pwned" "nonsense"; do
    printf '%s\n' "$v" > "$WORK/bad.conf"
    ( read_settings_file "$WORK/bad.conf" ) >/dev/null 2>&1
done
is "a settings file cannot run commands" no "$([ -e "$WORK/pwned" ] && echo yes || echo no)"
printf "PATH='/evil'\nIFS='x'\nBANDWIDTH='7'\n" > "$WORK/other.conf"
is "only our own settings are read" "same 7" "$(old=$PATH; read_settings_file "$WORK/other.conf"; [ "$PATH" = "$old" ] && echo "same $BANDWIDTH")"
printf "RELAY_TYPE='x'\nCONTAINER_COUNT='99'\nORPORT_BASE='0'\nTELEGRAM_START_HOUR='08'\nWEBTUNNEL_PATH='a b'\n" > "$WORK/odd.conf"
is "impossible values are replaced" "bridge 1 9001 8 -" "$(read_settings_file "$WORK/odd.conf"; echo "$RELAY_TYPE $CONTAINER_COUNT $ORPORT_BASE $TELEGRAM_START_HOUR ${WEBTUNNEL_PATH:--}")"
is "the settings file was not changed" "$before" "$(cksum < "$INSTALL_DIR/settings.conf")"

# ── relays ──
is "relay_ids" "1 2 webtunnel" "$(relay_ids | paste -sd' ' -)"
is "names" "torware torware-2 torware-webtunnel" "$(get_container_name 1) $(get_container_name 2) $(get_container_name webtunnel)"
is "the WebTunnel bridge is a bridge" bridge "$(get_container_relay_type webtunnel)"
is "nickname of relay 2" MyRelay12 "$(get_container_nickname 2)"
NICKNAME=ABCDEFGHIJKLMNOPQRS
is "a nickname has 19 characters at most" "19 19" "$(printf '%s' "$(get_container_nickname 2)" | wc -c | tr -d ' ') $(printf '%s' "$(get_container_nickname webtunnel)" | wc -c | tr -d ' ')"
is "port of relay 2" "9002 9101" "$(get_container_orport 2) $(get_container_ptport 2)"
yes_ "WebTunnel uses port 443" torware_port_user 443
no_ "port 8444 is free" torware_port_user 8444
generate_torrc 1 >/dev/null 2>&1; generate_torrc 2 >/dev/null 2>&1
is "a middle relay has no exit" 1 "$(grep -c '^ExitPolicy reject \*:\*' "$CONTAINERS_DIR/relay-1/torrc")"
is "an exit relay does" 1 "$(grep -c '^ExitRelay 1' "$CONTAINERS_DIR/relay-2/torrc")"

# ── answers of Tor ──
tor_answer=$'250-traffic/read=123\r\n250-traffic/written=456\r\n250+circuit-status=\n1 BUILT $A~x\n2 EXTENDED $B~y\n3 CLOSED\n.\n250+orconn-status=\n$A~x CONNECTED\n192.0.2.7:4444 CONNECTED\n$B~y LAUNCHED\n.\n250 OK'
is "traffic" "123 456" "$(parse_traffic_read <<< "$tor_answer") $(parse_traffic_written <<< "$tor_answer")"
is "circuits, connections" "2 2" "$(count_circuits <<< "$tor_answer") $(count_connections <<< "$tor_answer")"

# ── WebTunnel ──
get_tor_fingerprint() { echo 0123456789ABCDEF0123456789ABCDEF01234567; }
is "bridge line" "webtunnel [2001:db8:0123:4567:89ab:cdef:0123:4567]:443 0123456789ABCDEF0123456789ABCDEF01234567 url=https://www.example.org/abcDEF123456" "$(get_webtunnel_line)"
is "web server passes on only the secret path" "	handle /abcDEF123456 {" "$(webtunnel_caddyfile | grep 'handle /')"
is "random path" 24 "$(random_path | wc -c | tr -d ' ')"

# ── time ──
now=$(date +%s)
mkdir -p "$STATS_DIR"
for v in $(seq 60 -1 1); do echo "$((now - v * 60))|$([ "$v" -gt 30 ] && echo 1 || echo 0)"; done > "$STATS_DIR/uptime_log"
v=$(calc_uptime_pct 3600 | cut -d. -f1)
yes_ "availability: about half of the last hour ($v%)" [ "$v" -ge 46 -a "$v" -le 54 ]

# ── background scripts ──
yes_ "tracker script" regenerate_tracker_script
yes_ "Telegram script" telegram_generate_notify_script
for v in torware-tracker torware-telegram; do
    yes_ "$v.sh is valid" bash -n "$INSTALL_DIR/$v.sh"
    # A function that is used there but was not copied would fail only at run time
    missing=$(export LC_ALL=C; comm -12 \
        <(grep -oE '\b[a-z][a-z0-9]*_[a-z0-9_]+\b' "$INSTALL_DIR/$v.sh" | sort -u) \
        <(comm -23 <(declare -F | awk '{print $3}' | sort) <(sed -nE 's/^([a-z_0-9]+) ?\(\).*/\1/p' "$INSTALL_DIR/$v.sh" | sort)))
    is "$v.sh has every function it needs" "" "$missing"
done

# ── Telegram messages ──
telegram_api() { cat >> "$WORK/sent"; printf '%s\n' "$*" >> "$WORK/sent"; echo '{"ok":true}'; }
load_public_ip() { _PUBLIC_IP=192.0.2.1; }
TELEGRAM_ENABLED=true TELEGRAM_BOT_TOKEN=1:x TELEGRAM_CHAT_ID=7 MTPROXY_ENABLED=true
MTPROXY_SECRET=ee00112233445566778899aabbccddeeff636c6f7564666c6172652e636f6d
yes_ "MTProxy message" telegram_notify_mtproxy_started < /dev/null
is "it has the server and the secret" 2 "$(grep -cE '192\.0\.2\.1`|636c6f7564' "$WORK/sent")"
# Telegram bans bots that send such links
is "no proxy link in the text" 0 "$(grep -cE 'tg://|t\.me/proxy' "$WORK/sent")"

echo "$COUNT tests, $FAILED failed"
[ "$FAILED" -eq 0 ]
