#!/bin/bash
# Installs Torware for real, uses it, updates it and removes it. Only for a machine that
# is thrown away afterwards (GitHub Actions, a virtual machine): it needs root and
# Docker. Only the Telegram proxy is started, so nothing joins the Tor network.
# sudo TORWARE_TEST=yes bash tests/install.sh
cd "$(dirname "$0")/.." || exit 1
if [ "$TORWARE_TEST" != "yes" ] || [ "$EUID" -ne 0 ] || [ -e /opt/torware ]; then
    echo "Run this as root with TORWARE_TEST=yes, on a test machine without Torware."
    exit 1
fi
step() { # wanted exit code, command
    local want="$1" got
    shift
    echo "::group::$*"
    "$@" < /dev/null
    got=$?
    echo "::endgroup::"
    [ "$got" = "$want" ] && { echo "ok: $*"; return; }
    echo "FAILED: $* (exit code $got, wanted $want)"
    docker ps -a
    docker logs --tail 30 mtproxy
    exit 1
}
running() { [ "$(docker inspect -f '{{.State.Running}}' mtproxy 2>/dev/null)" = "$1" ]; }
secret() { sed -n "s/^MTPROXY_SECRET='\(.*\)'/\1/p" /opt/torware/settings.conf; }

mkdir -p /opt/torware
printf "RELAY_TYPE='none'\nCONTAINER_COUNT='0'\nMTPROXY_ENABLED='true'\nMTPROXY_PORT='18443'\n" > /opt/torware/settings.conf
step 0 bash torware.sh --force
step 0 running true
step 0 torware status
step 0 torware health
step 0 torware version
step 0 torware stop
step 0 running false
step 0 torware start
step 0 running true
old=$(secret)
step 0 torware restart
step 0 [ -n "$old" ]
step 0 [ "$old" = "$(secret)" ]
step 1 torware nonsense
step 0 systemctl is-active torware-tracker
sleep 3
step 0 [ "$(docker inspect -f '{{.RestartCount}}' mtproxy)" = "0" ]
echo "::group::uninstall"
printf 'yes\n' | script -qec "torware uninstall" /dev/null
echo "::endgroup::"
step 1 [ -e /opt/torware ]
step 1 [ -e /usr/local/bin/torware ]
step 1 docker container inspect mtproxy
step 0 [ -z "$(ls /etc/systemd/system/torware* 2>/dev/null)" ]
echo "All good."
