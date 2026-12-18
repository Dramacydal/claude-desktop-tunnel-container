#!/bin/bash
MODE=""
HOME_DIR=""
LOCATION=""
PROXY_PATH=""
MOUNT_WSL_DRIVES=0
DISABLE_IPV6=0
FORWARD_SSH_AGENT=1
CHECK_CLAUDE_UPDATE=0
NO_APP=0
RECREATE=0
ALLOW_USERNS=0
EXTRA_MOUNTS=()
EXTRA_PORTS=()
EXTRA_REDIRECTS=()
DNS_SERVERS=()

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
NAME=claude-desktop-tunnel
IMAGE=claude-desktop-tunnel
# Container snapshot for --recreate and the image the container is created from.
SNAPSHOT_IMAGE=claude-desktop-tunnel-snapshot
CREATE_IMAGE=$IMAGE
BASE_IMAGE_ID=""
RECREATED=0
# Required (--hostname or the CONTAINER_HOSTNAME environment variable):
# AdGuard identifies a device by the hostname + MAC pair, so it must stay the same.
CONTAINER_HOSTNAME=${CONTAINER_HOSTNAME:-}

USAGE1="Usage: $0 --mode adguard --hostname NAME --home DIR --location CODE [common options] [command]
       $0 --mode proxy   --hostname NAME --home DIR --proxy-path FILE [common options] [command]
--hostname (or the CONTAINER_HOSTNAME environment variable) is required: the container hostname, keep it the same between runs"
USAGE2="Common options: [--no-app] [--recreate] [--allow-userns] [--mount-wsl-drives] [--disable-ipv6] [--no-forward-ssh-agent] [--check-claude-update]
  [--mount src:dst ...] [--port [host-ip:]host-port:container-port[/tcp|/udp] ...]
  [--redirect-port local-port:remote-host:remote-port[/tcp|/udp] | from-to:remote-host[/tcp|/udp] ...] [--dns ip ...]
--recreate: stop, snapshot the container (keeps installed apps) and recreate it with the given creation options
--allow-userns: allow user namespaces (seccomp-userns.json) so Chromium/Electron sandboxes work without --no-sandbox
proxy file: first uncommented line, socks5:// or http:// or https:// [user:pass@]host:port"

need_value() {
    if [[ $# -lt 2 ]]; then
        echo "!! $1 requires a value" >&2
        exit 1
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)                need_value "$@"; MODE="$2"; shift 2 ;;
        --hostname)            need_value "$@"; CONTAINER_HOSTNAME="$2"; shift 2 ;;
        --home)                need_value "$@"; HOME_DIR="$2"; shift 2 ;;
        --location)            need_value "$@"; LOCATION="$2"; shift 2 ;;
        --proxy-path)          need_value "$@"; PROXY_PATH="$2"; shift 2 ;;
        --mount)               need_value "$@"; EXTRA_MOUNTS+=("$2"); shift 2 ;;
        --port)                need_value "$@"; EXTRA_PORTS+=("$2"); shift 2 ;;
        --redirect-port)       need_value "$@"; EXTRA_REDIRECTS+=("$2"); shift 2 ;;
        --dns)                 need_value "$@"; DNS_SERVERS+=("$2"); shift 2 ;;
        --no-app)              NO_APP=1; shift ;;
        --recreate)            RECREATE=1; shift ;;
        --allow-userns)        ALLOW_USERNS=1; shift ;;
        --mount-wsl-drives)    MOUNT_WSL_DRIVES=1; shift ;;
        --disable-ipv6)        DISABLE_IPV6=1; shift ;;
        --no-forward-ssh-agent) FORWARD_SSH_AGENT=0; shift ;;
        --check-claude-update) CHECK_CLAUDE_UPDATE=1; shift ;;
        --*)
            echo "Unknown option: $1" >&2
            echo "$USAGE1" >&2
            echo "$USAGE2" >&2
            exit 1
            ;;
        *) break ;;
    esac
done

DNS_ARGS=()
for d in "${DNS_SERVERS[@]}"; do
    if [[ ! "$d" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ && ! "$d" =~ ^[0-9a-fA-F:]+:[0-9a-fA-F:]*$ ]]; then
        echo "!! --dns '$d' ignored: expected an IPv4 or IPv6 address" >&2
        continue
    fi
    DNS_ARGS+=(--dns "$d")
done
# The host resolver is not inherited: fixed public ones by default.
if [[ ${#DNS_ARGS[@]} -eq 0 ]]; then
    DNS_ARGS=(--dns 8.8.8.8 --dns 1.1.1.1)
fi

if [[ "$CHECK_CLAUDE_UPDATE" -eq 1 ]]; then
    docker run --rm "${DNS_ARGS[@]}" "$IMAGE" --check-claude-update
    exit $?
fi

if [[ -z "$CONTAINER_HOSTNAME" ]]; then
    echo "!! --hostname (or the CONTAINER_HOSTNAME environment variable) is required" >&2
    echo "$USAGE1" >&2
    exit 1
fi
if [[ ${#CONTAINER_HOSTNAME} -gt 253 || ! "$CONTAINER_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
    echo "!! hostname '$CONTAINER_HOSTNAME' is not valid: expected letters, digits and '-' (dot-separated labels allowed)" >&2
    exit 1
fi

if [[ -z "$HOME_DIR" || ( "$MODE" != adguard && "$MODE" != proxy ) ]]; then
    echo "$USAGE1" >&2
    echo "$USAGE2" >&2
    exit 1
fi
if [[ "$MODE" == adguard && -z "$LOCATION" ]]; then
    echo "!! --mode adguard requires --location" >&2
    exit 1
fi
if [[ "$MODE" == proxy ]]; then
    if [[ -z "$PROXY_PATH" ]]; then
        echo "!! --mode proxy requires --proxy-path" >&2
        exit 1
    fi
    if [[ ! -f "$PROXY_PATH" ]]; then
        echo "!! --proxy-path '$PROXY_PATH' does not exist" >&2
        exit 1
    fi
    PROXY_PATH=$(realpath "$PROXY_PATH")
fi

mkdir -p "$HOME_DIR"
HOME_DIR=$(realpath "$HOME_DIR")

# The MAC is stored in home and reused every time the container is recreated.
MAC_FILE="$HOME_DIR/.container-mac"
if [[ ! -f "$MAC_FILE" ]]; then
    printf '02:%02x:%02x:%02x:%02x:%02x\n' \
        $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) \
        > "$MAC_FILE"
fi
CONTAINER_MAC=$(cat "$MAC_FILE")

if [[ -d /mnt/wslg ]]; then
    # WSL2: WSLg keeps the X11/Wayland/PulseAudio sockets in one directory.
    AUDIO_RUNTIME_DIR="/mnt/wslg/runtime-dir"
else
    AUDIO_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
fi
if [[ ! -d "$AUDIO_RUNTIME_DIR" ]]; then
    echo "!! Runtime dir $AUDIO_RUNTIME_DIR not found — audio passthrough will likely fail" >&2
fi
PULSE_SOCKET="unix:${AUDIO_RUNTIME_DIR}/pulse/native"

DRIVE_MOUNTS=()
if [[ "$MOUNT_WSL_DRIVES" -eq 1 ]]; then
    if [[ -d /mnt/wslg ]]; then
        while IFS= read -r drive; do
            DRIVE_MOUNTS+=(-v "$drive:$drive")
        done < <(mount | awk '$3 ~ "^/mnt/[a-z]$" {print $3}')
        if [[ ${#DRIVE_MOUNTS[@]} -eq 0 ]]; then
            echo "!! --mount-wsl-drives: no /mnt/<letter> drives found to mount" >&2
        fi
    else
        echo "!! --mount-wsl-drives ignored: not running under WSL2" >&2
    fi
fi

EXTRA_MOUNT_ARGS=()
for m in "${EXTRA_MOUNTS[@]}"; do
    src="${m%%:*}"
    dst="${m#*:}"
    if [[ -z "$src" || -z "$dst" || "$src" == "$m" ]]; then
        echo "!! --mount '$m' ignored: expected format src-path:dst-path" >&2
        continue
    fi
    if [[ ! -e "$src" ]]; then
        echo "!! --mount: source '$src' does not exist on the host" >&2
    fi
    EXTRA_MOUNT_ARGS+=(-v "$src:$dst")
done

EXTRA_PORT_ARGS=()
for p in "${EXTRA_PORTS[@]}"; do
    if [[ ! "$p" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}:)?[0-9]*:[0-9]+(/(tcp|udp))?$ ]]; then
        echo "!! --port '$p' ignored: expected format [host-ip:]host-port:container-port[/tcp|/udp]" >&2
        continue
    fi
    EXTRA_PORT_ARGS+=(-p "$p")
done

REDIRECT_PORTS=""
REDIRECT_SYSCTLS=()
for r in "${EXTRA_REDIRECTS[@]}"; do
    if [[ "$r" =~ ^([0-9]+)-([0-9]+):[^:/]+(/(tcp|udp))?$ ]]; then
        if (( BASH_REMATCH[1] >= BASH_REMATCH[2] || BASH_REMATCH[2] > 65535 )); then
            echo "!! --redirect-port '$r' ignored: range must be from < to <= 65535" >&2
            continue
        fi
    elif [[ ! "$r" =~ ^[0-9]+:[^:/]+:[0-9]+(/(tcp|udp))?$ ]]; then
        echo "!! --redirect-port '$r' ignored: expected local-port:remote-host:remote-port[/tcp|/udp] or from-to:remote-host[/tcp|/udp]" >&2
        continue
    fi
    REDIRECT_PORTS+="${r},"
done
if [[ -n "$REDIRECT_PORTS" ]]; then
    # DNAT of a connection to 127.0.0.1 needs route_localnet; sysctl -w is blocked
    # by AppArmor in a running container, so it is set at creation.
    REDIRECT_SYSCTLS=(
        --sysctl net.ipv4.conf.all.route_localnet=1
        --sysctl net.ipv4.conf.default.route_localnet=1
    )
fi

SSH_AGENT_ARGS=()
if [[ "$FORWARD_SSH_AGENT" -eq 1 ]]; then
    # The agent socket path changes after a WSL restart, so it must not be mounted
    # into a long-lived container. Instead the current socket is hard-linked into
    # the home directory (already mounted) on every run.
    SSH_AGENT_ARGS=(-e SSH_AUTH_SOCK=/home/claude/.ssh-agent.sock)
    if [[ -n "${SSH_AUTH_SOCK:-}" && -S "$SSH_AUTH_SOCK" ]]; then
        ln -fL "$SSH_AUTH_SOCK" "$HOME_DIR/.ssh-agent.sock" 2>/dev/null ||
            [[ "$SSH_AUTH_SOCK" -ef "$HOME_DIR/.ssh-agent.sock" ]] ||
            echo "!! SSH agent forwarding: cannot hard-link $SSH_AUTH_SOCK into $HOME_DIR (different filesystems?)" >&2
    else
        echo "!! SSH agent forwarding: \$SSH_AUTH_SOCK not set or not a valid socket on the host — is ssh-agent running? (pass --no-forward-ssh-agent to silence this)" >&2
    fi

    [[ -f "$HOME/.ssh/config" ]] && SSH_AGENT_ARGS+=(-v "$HOME/.ssh/config:/home/claude/.ssh/config:ro")
    [[ -f "$HOME/.ssh/known_hosts" ]] && SSH_AGENT_ARGS+=(-v "$HOME/.ssh/known_hosts:/home/claude/.ssh/known_hosts")
fi

IPV6_SYSCTLS=()
if [[ "$DISABLE_IPV6" -eq 1 ]]; then
    IPV6_SYSCTLS=(
        --sysctl net.ipv6.conf.all.disable_ipv6=1
        --sysctl net.ipv6.conf.default.disable_ipv6=1
    )
fi

# The AdGuard directory is always mounted: the login survives a mode switch.
ADGUARD_CONFIG_DIR="$HOME_DIR/.adguard-vpn-config"
mkdir -p "$ADGUARD_CONFIG_DIR"

APP_CMD=("${@:-claude-desktop-unofficial}")

container_exists() {
    docker container inspect "$NAME" >/dev/null 2>&1
}

container_exists_named() {
    docker container inspect "$1" >/dev/null 2>&1
}

# The image the container was originally built from (after --recreate it is
# inherited from the snapshot, not equal to the snapshot).
base_image_of() {
    local base
    base=$(docker container inspect -f '{{index .Config.Labels "tunnel.base-image"}}' "$1" 2>/dev/null)
    if [[ -n "$base" ]]; then
        echo "$base"
    else
        docker container inspect -f '{{.Image}}' "$1" 2>/dev/null
    fi
}

container_running() {
    [[ "$(docker container inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" == "true" ]]
}

# Mode, location and proxy are passed on every start as files copied into the
# container (docker cp works on a stopped container too), not through the container
# environment, which cannot be changed after creation.
push_config() {
    # The container may come from an older image or snapshot (--recreate), so the
    # current scripts are copied in on every start. Owned by root: the unprivileged
    # user must not be able to edit what runs as root.
    tar -C "$SCRIPT_DIR" --owner=0 --group=0 --numeric-owner --mode=755 \
        --transform='s/^tunnel-up\.sh$/tunnel-up/' -cf - entrypoint.sh tunnel-up.sh \
        | docker cp - "$NAME:/usr/local/bin/" >/dev/null || return 1
    local tmp
    tmp=$(mktemp)
    {
        printf 'TUNNEL_MODE=%q\n' "$MODE"
        if [[ "$MODE" == adguard ]]; then
            printf 'VPN_LOCATION=%q\n' "$LOCATION"
        else
            printf 'PROXY_FILE=/etc/tunnel/proxy.conf\n'
        fi
    } > "$tmp"
    docker cp "$tmp" "$NAME:/etc/tunnel/env" >/dev/null || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    if [[ "$MODE" == proxy ]]; then
        docker cp "$PROXY_PATH" "$NAME:/etc/tunnel/proxy.conf" >/dev/null || return 1
    fi
}

running_mode() {
    docker exec "$NAME" bash -c '. /etc/tunnel/env 2>/dev/null; echo "$TUNNEL_MODE"' 2>/dev/null
}

container_state() {
    docker exec "$NAME" cat /run/tunnel/state 2>/dev/null
}

LOG_PID=""
start_log_follower() {
    docker logs -f "$@" "$NAME" 2>&1 &
    LOG_PID=$!
}
stop_log_follower() {
    if [[ -n "$LOG_PID" ]]; then
        kill "$LOG_PID" 2>/dev/null
        wait "$LOG_PID" 2>/dev/null
        LOG_PID=""
    fi
}
trap stop_log_follower EXIT

print_no_network_help() {
    echo "!! The tunnel is down — the network in the container is closed by the killswitch. Apps start, but without network." >&2
    if [[ "$MODE" == adguard ]]; then
        echo "!! If an AdGuard login is needed:  docker exec -it $NAME adguardvpn-cli login" >&2
        echo "!! Then:                           docker exec $NAME tunnel-up" >&2
        echo "!! Status:                         docker exec $NAME adguardvpn-cli status" >&2
    else
        echo "!! Check the log:                  docker exec $NAME tail -40 /var/log/sing-box.log" >&2
        echo "!! After fixing $PROXY_PATH:  docker cp $PROXY_PATH $NAME:/etc/tunnel/proxy.conf && docker exec $NAME tunnel-up" >&2
    fi
}

# Waits until the entrypoint finishes starting (the tunnel is up or has failed).
wait_for_ready() {
    local state
    while true; do
        if ! container_running; then
            stop_log_follower
            echo "!! Container exited during startup — see the output above (full log: docker logs $NAME, kept until the next run.sh)" >&2
            return 1
        fi
        state=$(container_state)
        case "$state" in
            ready)
                stop_log_follower
                return 0
                ;;
            no-network)
                stop_log_follower
                print_no_network_help
                return 0
                ;;
        esac
        sleep 1
    done
}

# Docker's default seccomp profile blocks unprivileged user namespaces, which the
# Chromium sandbox needs; the profile next to this script also allows them.
SECCOMP_ARGS=()
if [[ "$ALLOW_USERNS" -eq 1 ]]; then
    SECCOMP_PROFILE="$SCRIPT_DIR/seccomp-userns.json"
    if [[ ! -f "$SECCOMP_PROFILE" ]]; then
        echo "!! --allow-userns: $SECCOMP_PROFILE not found" >&2
        exit 1
    fi
    SECCOMP_ARGS=(--security-opt "seccomp=$SECCOMP_PROFILE")
fi

create_container() {
    docker create --init \
        --cap-add=NET_ADMIN \
        --device=/dev/net/tun \
        --shm-size=1g \
        --tmpfs /run/tunnel:rw,mode=755 \
        --mac-address="$CONTAINER_MAC" \
        --hostname="$CONTAINER_HOSTNAME" \
        --label "tunnel.base-image=$BASE_IMAGE_ID" \
        "${DNS_ARGS[@]}" \
        "${IPV6_SYSCTLS[@]}" \
        "${REDIRECT_SYSCTLS[@]}" \
        "${SECCOMP_ARGS[@]}" \
        -v "$HOME_DIR:/home/claude" \
        -v "$ADGUARD_CONFIG_DIR:/root/.local/share/adguardvpn-cli" \
        -v /tmp/.X11-unix:/tmp/.X11-unix \
        -v "$AUDIO_RUNTIME_DIR:$AUDIO_RUNTIME_DIR" \
        "${DRIVE_MOUNTS[@]}" \
        "${EXTRA_MOUNT_ARGS[@]}" \
        "${EXTRA_PORT_ARGS[@]}" \
        "${SSH_AGENT_ARGS[@]}" \
        -e DISPLAY="${DISPLAY:-:0}" \
        -e WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}" \
        -e PULSE_SERVER="$PULSE_SOCKET" \
        -e CONTAINER_NAME="$NAME" \
        -e PORT_REDIRECTS="$REDIRECT_PORTS" \
        --name "$NAME" \
        "$CREATE_IMAGE" >/dev/null
}

# --recreate: the snapshot keeps everything installed inside; the new container
# is created from it with the new options. The old one is renamed and removed only
# after the new one is created successfully.
if [[ "$RECREATE" -eq 1 ]]; then
    if ! container_exists; then
        echo "!! --recreate: $NAME does not exist, nothing to recreate (run without --recreate)" >&2
        exit 1
    fi
    if container_exists_named "$NAME.old"; then
        echo "!! --recreate: leftover $NAME.old exists from an earlier failed attempt. Check it, then: docker rm -f $NAME.old" >&2
        exit 1
    fi
    BASE_IMAGE_ID=$(base_image_of "$NAME")
    echo "== Recreate: stopping $NAME and taking a snapshot ($SNAPSHOT_IMAGE) =="
    docker stop "$NAME" >/dev/null || exit 1
    docker commit "$NAME" "$SNAPSHOT_IMAGE" >/dev/null || { echo "!! docker commit failed, $NAME left untouched (stopped)" >&2; exit 1; }
    docker rename "$NAME" "$NAME.old" || exit 1
    CREATE_IMAGE=$SNAPSHOT_IMAGE
    RECREATED=1
fi

# The container is never removed automatically: it can only be recreated manually
# (docker rm -f). An existing one, even stopped, is simply started;
# the mode is chosen on every start.
if container_exists; then
    current_image=$(base_image_of "$NAME")
    latest_image=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null)
    if [[ -n "$latest_image" && "$current_image" != "$latest_image" ]]; then
        echo "!! $NAME was created from an older image than the current build. To switch to the new one (in-container changes are lost): docker rm -f $NAME" >&2
    fi
    existing_hostname=$(docker container inspect -f '{{.Config.Hostname}}' "$NAME" 2>/dev/null)
    if [[ -n "$existing_hostname" && "$existing_hostname" != "$CONTAINER_HOSTNAME" ]]; then
        echo "!! $NAME has hostname '$existing_hostname', requested '$CONTAINER_HOSTNAME': the hostname is a creation-time option and is ignored. To change it: --recreate (or docker rm -f $NAME)" >&2
    fi
    echo "== Reusing existing $NAME. Creation-time options (--home/--mount/--port/--redirect-port/--dns/--allow-userns/...) are ignored; to change them: docker rm -f $NAME ==" >&2
    if container_running; then
        active_mode=$(running_mode)
        if [[ "$active_mode" != "$MODE" ]]; then
            echo "!! $NAME is running in mode '$active_mode', requested '$MODE'. Stop it first: docker stop $NAME" >&2
            exit 1
        fi
    else
        push_config || exit 1
        since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        docker start "$NAME" >/dev/null || exit 1
        start_log_follower --since "$since"
    fi
else
    if [[ -z "$BASE_IMAGE_ID" ]]; then
        BASE_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null)
    fi
    if ! create_container; then
        if [[ "$RECREATED" -eq 1 ]]; then
            docker rename "$NAME.old" "$NAME" && echo "!! Creating the new container failed; the previous one is restored (stopped). Snapshot: $SNAPSHOT_IMAGE" >&2
        fi
        exit 1
    fi
    if [[ "$RECREATED" -eq 1 ]]; then
        docker rm "$NAME.old" >/dev/null
        echo "== Recreated $NAME from snapshot with the new creation options ==" >&2
    fi
    push_config || exit 1
    docker start "$NAME" >/dev/null || exit 1
    start_log_follower
fi

wait_for_ready || exit 1

if [[ "$NO_APP" -eq 1 ]]; then
    echo "== $NAME is up, no app launched. Start apps with run.sh --mode ... [command], or: docker exec -it -u claude $NAME <command> =="
    exit 0
fi

EXEC_ARGS=(-u claude -w /home/claude -e USER=claude -e LOGNAME=claude)

if [[ $# -eq 0 ]]; then
    # The default app is detached from the terminal: closing the terminal does not
    # close it. Its output goes to a log inside the container.
    docker exec -d "${EXEC_ARGS[@]}" "$NAME" \
        bash -c 'exec "$@" >>"/tmp/${1##*/}.log" 2>&1' bash "${APP_CMD[@]}"
    echo "== ${APP_CMD[0]} started in $NAME (detached; output: docker exec $NAME cat /tmp/${APP_CMD[0]##*/}.log) =="
else
    EXEC_TTY=(-i)
    [[ -t 0 && -t 1 ]] && EXEC_TTY=(-it)
    docker exec "${EXEC_TTY[@]}" "${EXEC_ARGS[@]}" "$NAME" "${APP_CMD[@]}"
fi
