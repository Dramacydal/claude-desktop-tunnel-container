#!/bin/bash
# Brings up the tunnel according to $TUNNEL_MODE (adguard | proxy) and checks that traffic
# flows through it. The killswitch is set by entrypoint.sh and is not changed here, so
# on any error the network stays closed.
# Run from entrypoint.sh and manually (root) after fixing the cause of a failure:
#   docker exec claude-desktop-tunnel tunnel-up

STATE_FILE=/run/tunnel/state
# run.sh writes the mode and parameters on every container start.
if [ -f /etc/tunnel/env ]; then
    set -a
    # shellcheck disable=SC1091
    . /etc/tunnel/env
    set +a
fi
CONTAINER=${CONTAINER_NAME:-claude-desktop-tunnel}
SINGBOX_CONFIG=/etc/sing-box/config.json

fail() {
    echo "!! $*" >&2
    echo no-network > "$STATE_FILE"
    exit 1
}

up_adguard() {
    [ -n "$VPN_LOCATION" ] || fail "VPN_LOCATION is not set"
    echo "== Connecting AdGuard VPN ($VPN_LOCATION) =="
    local out rc
    out=$(mktemp)
    # Output goes to a file, not a pipe: otherwise `docker exec` waits for EOF while the daemon holds the pipe.
    adguardvpn-cli connect -l "$VPN_LOCATION" --boot -y >"$out" 2>&1 </dev/null
    rc=$?
    cat "$out"
    rm -f "$out"
    if [ "$rc" -ne 0 ]; then
        adguard_hint
        fail "adguardvpn-cli connect exited with code $rc"
    fi
}

adguard_hint() {
    if adguardvpn-cli status 2>&1 | grep -qiE \
        'not logged in|authentication required|login required|unauthorized|session expired|invalid session'; then
        echo "!! An AdGuard login is needed. Run:" >&2
        echo "!!   docker exec -it $CONTAINER adguardvpn-cli login" >&2
        echo "!!   docker exec $CONTAINER tunnel-up" >&2
    fi
}

up_proxy() {
    if [ -z "$PROXY_FILE" ] || [ ! -f "$PROXY_FILE" ]; then
        fail "PROXY_FILE is not set or not found"
    fi

    # The first non-empty, uncommented line is the active proxy.
    local proxy_url
    proxy_url=$(grep -vE '^[[:space:]]*(#|$)' "$PROXY_FILE" | head -n1 | tr -d '\r\n')
    [ -n "$proxy_url" ] || fail "No active proxy line in $PROXY_FILE"

    echo "== Generating sing-box config from $PROXY_FILE =="
    mkdir -p "$(dirname "$SINGBOX_CONFIG")"
    PROXY_URL="$proxy_url" python3 - > "$SINGBOX_CONFIG" <<'PYEOF' || fail "Failed to generate the sing-box config"
import json
import os
import sys
from urllib.parse import urlsplit

url = os.environ["PROXY_URL"].strip()
parsed = urlsplit(url)

scheme_map = {"socks5": "socks", "socks": "socks", "http": "http", "https": "http"}
if parsed.scheme not in scheme_map:
    sys.exit(f"!! Unsupported proxy scheme '{parsed.scheme}', expected socks5://, http:// or https://")
if not parsed.hostname or not parsed.port:
    sys.exit("!! Proxy URL must include host and port, e.g. socks5://user:pass@host:port")

outbound = {
    "type": scheme_map[parsed.scheme],
    "tag": "proxy-out",
    "server": parsed.hostname,
    "server_port": parsed.port,
}
if parsed.username:
    outbound["username"] = parsed.username
if parsed.password:
    outbound["password"] = parsed.password
# https:// — an HTTP proxy over TLS to the proxy server itself.
if parsed.scheme == "https":
    outbound["tls"] = {"enabled": True, "server_name": parsed.hostname}

config = {
    "log": {"level": "info", "output": "/var/log/sing-box.log"},
    "inbounds": [
        {
            "type": "tun",
            "interface_name": "tun0",
            "address": ["172.19.0.1/30"],
            "auto_route": True,
            "strict_route": True,
            "stack": "system",
        }
    ],
    "outbounds": [outbound, {"type": "direct", "tag": "direct-out"}],
    "dns": {
        "servers": [
            # Resolves the proxy's own name directly, bypassing the tunnel (otherwise a mutual
            # block). No leak: sing-box runs as root, and only it uses this
            # resolver.
            {"tag": "dns-direct", "address": "1.1.1.1", "detour": "direct-out"},
            # All other queries go as DoH through the proxy: UDP:53 cannot pass an http/https
            # proxy, while DoH uses TCP.
            {"tag": "proxy-dns", "address": "https://1.1.1.1/dns-query", "detour": "proxy-out"},
        ],
        "rules": [{"outbound": "proxy-out", "server": "dns-direct"}],
        "final": "proxy-dns",
    },
    "route": {
        # Without hijack-dns, DNS packets would go as raw UDP into proxy-out.
        "rules": [{"port": 53, "action": "hijack-dns"}],
        "final": "proxy-out",
        "auto_detect_interface": True,
    },
}
json.dump(config, sys.stdout, indent=2)
PYEOF

    # Rerun: remove the previous sing-box together with its tun0.
    if pkill -x sing-box 2>/dev/null; then
        for _ in $(seq 1 10); do
            ip link show tun0 >/dev/null 2>&1 || break
            sleep 1
        done
    fi

    echo "== Starting sing-box =="
    setsid nohup sing-box run -c "$SINGBOX_CONFIG" >>/var/log/sing-box.out 2>&1 </dev/null &
}

echo starting > "$STATE_FILE"

case "${TUNNEL_MODE:-}" in
    adguard) up_adguard ;;
    proxy)   up_proxy ;;
    *)       fail "TUNNEL_MODE must be adguard or proxy (currently: '${TUNNEL_MODE:-}')" ;;
esac

echo "== Waiting for tun0 =="
for _ in $(seq 1 30); do
    if ip link show tun0 >/dev/null 2>&1; then
        echo "== tun0 is up =="
        ip link set dev tun0 mtu 1400
        break
    fi
    sleep 1
done
if ! ip link show tun0 >/dev/null 2>&1; then
    [ "$TUNNEL_MODE" = adguard ] && adguard_hint
    echo "!! Log: docker exec $CONTAINER tail -40 /var/log/sing-box.log (proxy) or /root/.local/share/adguardvpn-cli/tunnel.log (adguard)" >&2
    fail "tun0 did not come up within 30 seconds — the network is closed by the killswitch"
fi

# Checked as claude, not root: the killswitch lets root out on any
# interface, so success as root would not prove traffic goes through the tunnel.
echo "== Verifying traffic flows through the tunnel =="
for i in $(seq 1 5); do
    resp=$(runuser -u claude -- curl -sS -m 10 -w '\n%{http_code}' http://ip-api.com/json 2>/dev/null || true)
    code=${resp##*$'\n'}
    body=${resp%$'\n'*}
    if [ "$code" = "200" ] && jq -e . >/dev/null 2>&1 <<<"$body"; then
        echo "== Tunnel OK: $(jq -r '"\(.query) (\(.city), \(.country))"' <<<"$body") =="
        echo ready > "$STATE_FILE"
        exit 0
    fi
    echo "  attempt $i/5 failed (http='${code:-none}'), retrying..."
    sleep 5
done
fail "tun0 is up, but ip-api.com does not return HTTP 200 with JSON after 5 attempts — the network is closed by the killswitch"
