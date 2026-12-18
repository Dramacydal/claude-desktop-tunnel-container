#!/bin/bash
set -e

if [ "${1:-}" = "--check-claude-update" ]; then
    echo "== Checking for claude-desktop-unofficial updates =="
    if apt-get update -qq -o Acquire::ForceIPv4=true \
        -o Dir::Etc::SourceList=/etc/apt/sources.list.d/claude-desktop-unofficial.list \
        -o Dir::Etc::SourceParts=/dev/null >/dev/null 2>&1; then
        installed_version=$(dpkg-query -W -f='${Version}' claude-desktop-unofficial 2>/dev/null || true)
        candidate_version=$(apt-cache policy claude-desktop-unofficial 2>/dev/null | awk '/Candidate:/ {print $2}')
        if [[ -n "$candidate_version" && "$installed_version" != "$candidate_version" ]]; then
            echo "!! claude-desktop-unofficial is outdated: installed $installed_version, latest $candidate_version"
            echo ""
            echo "To update, rebuild the image with a cache-bust:"
            echo "  ./build.sh --build-arg CACHEBUST=\$(date +%s)"
        else
            echo "== claude-desktop-unofficial is up to date ($installed_version) =="
        fi
    else
        echo "!! Could not check for claude-desktop-unofficial updates (no network) — try again in a moment"
    fi
    exit 0
fi

STATE_FILE=/run/tunnel/state
mkdir -p "$(dirname "$STATE_FILE")"
echo starting > "$STATE_FILE"

echo "== Killswitch: blocking everything except lo / root (tunnel infra) / tun0 =="
iptables -F OUTPUT
iptables -P OUTPUT DROP
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A OUTPUT -m owner --uid-owner 0 -j ACCEPT
iptables -A OUTPUT -o tun0 -j ACCEPT

# IPv6 is closed the same way: iptables does not cover it, and a leak around the tunnel
# is still a leak. If ip6tables is unavailable and a global IPv6 address exists, do not start.
if ip6tables -F OUTPUT 2>/dev/null; then
    ip6tables -P OUTPUT DROP
    ip6tables -A OUTPUT -o lo -j ACCEPT
    ip6tables -A OUTPUT -m owner --uid-owner 0 -j ACCEPT
    ip6tables -A OUTPUT -o tun0 -j ACCEPT
elif ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
    echo "!! ip6tables is unavailable but the container has a global IPv6 address — the killswitch cannot be guaranteed, stopping" >&2
    exit 1
fi

if [ -n "${PORT_REDIRECTS:-}" ]; then
    echo "== Applying port redirects =="
    # The default route is read before the tunnel comes up: redirected traffic
    # must keep using the original path.
    _default_route_dev=$(ip route show default | head -1 | awk '{for(i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}')
    _default_route_via=$(ip route show default | head -1 | awk '{for(i=1;i<=NF;i++) if ($i=="via") print $(i+1)}')
    _redirect_rule_pref=100
    IFS=',' read -ra _redirects <<< "$PORT_REDIRECTS"
    for r in "${_redirects[@]}"; do
        [ -z "$r" ] && continue
        proto="tcp"
        case "$r" in
            */udp) proto="udp"; r="${r%/udp}" ;;
            */tcp) proto="tcp"; r="${r%/tcp}" ;;
        esac
        local_port="${r%%:*}"
        rest="${r#*:}"
        if [[ "$local_port" == *-* ]]; then
            # Range "from-to:remote-host": the same port numbers on the remote host.
            remote_host="$rest"
            dport="${local_port/-/:}"
            remote_dport="$dport"
            dnat_to="$remote_host"
            echo "  $local_port/$proto -> $remote_host (same ports, bypasses tunnel)"
        else
            remote_host="${rest%%:*}"
            remote_port="${rest#*:}"
            dport="$local_port"
            remote_dport="$remote_port"
            dnat_to="$remote_host:$remote_port"
            echo "  $local_port/$proto -> $remote_host:$remote_port (bypasses tunnel)"
        fi
        if [ -n "$_default_route_dev" ]; then
            if [ -n "$_default_route_via" ]; then
                ip route replace "$remote_host/32" via "$_default_route_via" dev "$_default_route_dev"
            else
                ip route replace "$remote_host/32" dev "$_default_route_dev"
            fi
            # Both AdGuard (AUTO) and sing-box (auto_route) use policy routing with a rule
            # that is consulted before main. A rule with a lower pref makes main
            # be checked first for this address.
            ip rule add to "$remote_host" lookup main pref "$_redirect_rule_pref" 2>/dev/null
            _redirect_rule_pref=$((_redirect_rule_pref + 1))
        else
            echo "  !! could not determine the pre-tunnel default route — this redirect may still go through the tunnel" >&2
        fi
        iptables -t nat -A OUTPUT -p "$proto" --dport "$dport" -j DNAT --to-destination "$dnat_to"
        # Without MASQUERADE the source stays 127.0.0.1 and the reply never returns.
        iptables -t nat -A POSTROUTING -p "$proto" -d "$remote_host" --dport "$remote_dport" -j MASQUERADE
        # DNAT has already rewritten the destination, so this rule matches only this redirect.
        iptables -A OUTPUT -p "$proto" -d "$remote_host" --dport "$remote_dport" -j ACCEPT
    done
fi

# The container survives a stop: D-Bus and keyring sockets from the previous run
# would remain in /tmp and break the new dbus-daemon.
rm -rf "${XDG_RUNTIME_DIR:?}"
mkdir -p "$XDG_RUNTIME_DIR"
chown claude:claude "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

mkdir -p /home/claude/.local/share/keyrings
chown -R claude:claude /home/claude/.local/share/keyrings

LAUNCHER_CONFIG="/home/claude/.config/claude-desktop-debian/environment"
if [ ! -f "$LAUNCHER_CONFIG" ]; then
    echo "== Setting CLAUDE_PASSWORD_STORE=gnome-libsecret (session keyring) =="
    mkdir -p "$(dirname "$LAUNCHER_CONFIG")"
    echo "CLAUDE_PASSWORD_STORE=gnome-libsecret" > "$LAUNCHER_CONFIG"
    chown -R claude:claude /home/claude/.config
fi

as_claude() {
    sudo -E -u claude -H env USER=claude LOGNAME=claude "$@"
}

echo "== Registering claude:// URL handler (for OAuth/login redirects) =="
as_claude XDG_DATA_HOME=/home/claude/.local/share xdg-mime default claude-desktop-unofficial.desktop x-scheme-handler/claude

# One long-lived D-Bus session and keyring for all apps started via
# `docker exec`: the paths are set in the image (ENV), so no wrappers are needed.
echo "== Starting persistent D-Bus session and keyring =="
as_claude dbus-daemon --session --address="$DBUS_SESSION_BUS_ADDRESS" --fork --nopidfile
printf '\n' | as_claude gnome-keyring-daemon --unlock --components=secrets,pkcs11 >/dev/null
printf '\n' | as_claude gnome-keyring-daemon --start --components=secrets,pkcs11 >/dev/null

# A tunnel failure (no login, dead proxy) does not stop the container: the killswitch
# has already closed the network, and tunnel-up can be rerun manually.
echo "== Bringing up tunnel =="
tunnel-up || echo "!! Tunnel is down — network stays blocked by the killswitch. Fix the cause and run: docker exec ${CONTAINER_NAME:-claude-desktop-tunnel} tunnel-up" >&2
if [ "$(cat "$STATE_FILE")" = starting ]; then
    echo no-network > "$STATE_FILE"
fi

echo "== Container is up (state: $(cat "$STATE_FILE")) =="
exec sleep infinity
