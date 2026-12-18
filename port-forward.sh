#!/bin/bash
# Run on the host (WSL), not in the container. Forwards a listening address to a target,
# e.g. to expose a service bound to loopback (Chromium remote debugging) at an address
# the container can reach through --redirect-port.
#
# Usage: port-forward.sh [BIND:]LISTEN_PORT [HOST:]TARGET_PORT [BIND_ADDRESS]
#   port-forward.sh 8100 8099                        # 0.0.0.0:8100 -> 127.0.0.1:8099
#   port-forward.sh 172.17.0.1:8100 8099             # listen only on the Docker bridge address
#   port-forward.sh 127.0.0.1:8100 example.com:8099  # forward to another host
# The optional third argument is the old way to set BIND (not allowed together with BIND:).
# IPv4 addresses and host names only (a colon separates the port).

usage() {
    echo "Usage: $0 [BIND:]LISTEN_PORT [HOST:]TARGET_PORT [BIND_ADDRESS]" >&2
    exit 1
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 ))
}

valid_host() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]
}

# split_endpoint ARG DEFAULT_HOST -> sets EP_HOST and EP_PORT
split_endpoint() {
    local arg=$1
    if [[ "$arg" == *:*:* ]]; then
        echo "!! '$arg': only IPv4 addresses and host names are supported" >&2
        usage
    elif [[ "$arg" == *:* ]]; then
        EP_HOST=${arg%:*}
        EP_PORT=${arg##*:}
        valid_host "$EP_HOST" || { echo "!! invalid host in '$arg'" >&2; usage; }
    else
        EP_HOST=$2
        EP_PORT=$arg
    fi
    valid_port "$EP_PORT" || { echo "!! invalid port in '$arg'" >&2; usage; }
}

[[ $# -eq 2 || $# -eq 3 ]] || usage

split_endpoint "$1" ""
BIND_ADDRESS=$EP_HOST
LISTEN_PORT=$EP_PORT
if [[ $# -eq 3 ]]; then
    if [[ -n "$BIND_ADDRESS" ]]; then
        echo "!! BIND is given twice (in the first and the third argument)" >&2
        usage
    fi
    BIND_ADDRESS=$3
    valid_host "$BIND_ADDRESS" || { echo "!! invalid bind address: $BIND_ADDRESS" >&2; usage; }
fi
BIND_ADDRESS=${BIND_ADDRESS:-0.0.0.0}

split_endpoint "$2" 127.0.0.1
TARGET_HOST=$EP_HOST
TARGET_PORT=$EP_PORT

if ! command -v socat >/dev/null; then
    echo "!! socat is not installed: sudo apt-get install -y socat" >&2
    exit 1
fi

echo "== $BIND_ADDRESS:$LISTEN_PORT -> $TARGET_HOST:$TARGET_PORT (Ctrl+C to stop) =="
exec socat "TCP-LISTEN:$LISTEN_PORT,bind=$BIND_ADDRESS,fork,reuseaddr" "TCP:$TARGET_HOST:$TARGET_PORT"
