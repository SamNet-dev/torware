#!/bin/bash
# Does Tor in the Docker images accept the configuration that Torware makes? Needs Docker.
# Nothing connects to the Tor network: the containers have no network, and Tor only
# checks its configuration. bash tests/images.sh
cd "$(dirname "$0")/.." || exit 1
WORK=$(mktemp -d) || exit 1
export INSTALL_DIR="$WORK/torware" TMPDIR="$WORK"
sed '$d' torware.sh > "$WORK/lib.sh"
# shellcheck source=/dev/null
. "$WORK/lib.sh"
trap 'rm -rf "$WORK"' EXIT
FAILED=0
check() { # name, command
    local name="$1" out
    shift
    if out=$("$@" 2>&1); then
        echo "ok: $name"
    else
        FAILED=1
        printf 'FAILED: %s\n%s\n' "$name" "$out"
    fi
}

# Keep what Torware gives to "docker run -d" instead of running it
docker() {
    case "$1 $2" in
        "run -d") shift 2; printf '%s\0' "$@" > "$WORK/run.$RUN_NAME"; RUN_NAME="$RUN_NAME.next" ;;
        "image inspect"|"network inspect") return 0 ;;
        "inspect -f") return 1 ;;
        *) return 0 ;;
    esac
}
port_in_use() { return 1; }
load_public_ip() { _PUBLIC_IP=192.0.2.1; }
webtunnel_supported() { return 0; }
prepare_relay_volume() { return 0; }

# Start a container with the same variables and files, but only to check the configuration
verify() { # name, shell command that checks
    local arg args=() skip=false image=""
    while IFS= read -r -d '' arg; do
        if [ "$skip" != "false" ]; then
            [ "$skip" = "drop" ] || args+=("$skip" "$arg")
            skip=false
            continue
        fi
        case "$arg" in
            -e|--memory) skip="$arg" ;;
            -v) skip="-v" ;;
            --init) ;;
            --*=*) ;;
            -*) skip="drop" ;;
            *) image="$arg" ;;
        esac
    done < "$WORK/run.$1"
    # The volumes with data are not needed
    local i keep=()
    for ((i = 0; i < ${#args[@]}; i += 2)); do
        [ "${args[i]}" = "-v" ] && [[ "${args[i+1]}" != /* ]] && continue
        keep+=("${args[i]}" "${args[i+1]}")
    done
    command docker run --rm --network none "${keep[@]}" --entrypoint sh "$image" -c "$2"
}
# This variable comes from the environment, so that the secret path is on no command line
export WEBTUNNEL_URL="https://www.example.org/abcDEF123456"
START='f=$(command -v start-tor.sh); sed "s/^exec tor .*/exit 0/; s/^tor .*/exit 0/" "$f" > /tmp/s && bash /tmp/s >/dev/null && tor --verify-config -f /etc/tor/torrc'

NICKNAME=TestRelay CONTACT_INFO="Test <test@example.org>" BANDWIDTH=10 DATA_CAP_GB=100
CONTAINER_COUNT=5 RELAY_TYPE=bridge RELAY_TYPE_2=middle RELAY_TYPE_3=exit RELAY_TYPE_4=exit EXIT_POLICY_4=full RELAY_TYPE_5=exit EXIT_POLICY_5=default
WEBTUNNEL_ENABLED=true WEBTUNNEL_DOMAIN=www.example.org WEBTUNNEL_PATH=abcDEF123456
for i in 1 2 3 4 5; do RUN_NAME="relay$i"; run_relay_container "$i" >/dev/null; done
RUN_NAME=webtunnel; run_webtunnel_container >/dev/null
RUN_NAME=mtproxy; MTPROXY_ENABLED=true MTPROXY_SECRET=ee00112233445566778899aabbccddeeff636c6f7564666c6172652e636f6d
run_mtproxy_container >/dev/null

check "obfs4 bridge" verify relay1 "$START"
# The files are private to root on the host
check "middle relay" verify relay2 'tor --verify-config -f /etc/tor/torrc'
check "exit relay, reduced policy" verify relay3 'tor --verify-config -f /etc/tor/torrc'
check "exit relay, full policy" verify relay4 'tor --verify-config -f /etc/tor/torrc'
check "exit relay, default policy" verify relay5 'tor --verify-config -f /etc/tor/torrc'
check "WebTunnel bridge" verify webtunnel "$START"
check "secret path of WebTunnel is on no command line" [ "$(cat "$WORK"/run.webtunnel* | grep -ac abcDEF123456)" = 0 ]
check "web server of WebTunnel" verify webtunnel.next 'caddy validate --config /etc/caddy/Caddyfile'
check "MTProxy secret" command docker run --rm "$MTPROXY_IMAGE" generate-secret --hex cloudflare.com
check "image of Snowflake" command docker run --rm --network none --entrypoint proxy "$SNOWFLAKE_IMAGE" -version
exit $FAILED
