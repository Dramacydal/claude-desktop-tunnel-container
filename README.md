# Claude Desktop in a container with a tunnel: AdGuard VPN or a proxy

One image, two ways out to the network. The mode is chosen on every container start (`--mode`), and the apps installed inside are kept. All app traffic goes through the tunnel; if there is no tunnel, there is no network (killswitch).

Combines `docker-claude-desktop` (AdGuard VPN CLI) and `docker-claude-desktop-2` (sing-box + proxy). ChatGPT is not installed in this version.

## Files

- `build.sh`, `Dockerfile`: the image.
- `run.sh`: creates, starts and recreates the container and starts apps in it.
- `entrypoint.sh`, `tunnel-up.sh`: run inside the container (killswitch, tunnel).
- `seccomp-userns.json`: seccomp profile for `--allow-userns`.
- `port-forward.sh`: helper for the host (see below).
- `.gitignore` keeps proxy files, `*.local.sh`, `start.sh` and home directories out of the repository: name your personal launch script `start.sh` or `*.local.sh`.

## How it works

- `build.sh` builds the image `claude-desktop-tunnel`. It contains both `adguardvpn-cli` and `sing-box`, so no rebuild is needed to switch modes.
- `run.sh` creates the container `claude-desktop-tunnel` only if it does not exist; an existing one (running or stopped) is reused: a stopped one is started with `docker start`. The container is never removed automatically, only you do that: `docker rm -f claude-desktop-tunnel`. Everything you installed inside survives stops. The app is started in it via `docker exec`. The mode, `--location` and the proxy file are passed into the container on every start (`/etc/tunnel/`), so the mode can be changed without recreating the container. If the container is currently running in another mode, `run.sh` refuses: run `docker stop claude-desktop-tunnel` first. If the container was created from an older image, `run.sh` warns. On every start it also copies the current `entrypoint.sh` and `tunnel-up` into the container. A fresh container can only be created while the image `claude-desktop-tunnel` exists: after deleting it, run `./build.sh` again.
- `entrypoint.sh` (PID 1):
  1. sets the killswitch (IPv4 and IPv6): only `lo`, root (tunnel infrastructure) and `tun0` are allowed out;
  2. applies `--redirect-port`;
  3. starts the persistent D-Bus and keyring for the apps;
  4. calls `tunnel-up`; on failure the container **does not stop**, it just stays without network.
- `tunnel-up.sh` brings up the tunnel of the selected mode, waits for `tun0` and checks `ip-api.com` **as the user `claude`**, i.e. under the killswitch. The state is written to `/run/tunnel/state` (`ready` or `no-network`).

The hostname is required (`--hostname NAME` or the `CONTAINER_HOSTNAME` environment variable) and the MAC (in `<home>/.container-mac`, do not delete it) is fixed. AdGuard identifies a device by this pair, so always use the same hostname. The hostname is a creation-time option: with an existing container a different value is ignored with a warning (change it with `--recreate`).

## Usage

Build:

```bash
./build.sh
./build.sh --build-arg CACHEBUST=$(date +%s)   # update Claude Desktop
```

At build time `build.sh` asks for the sudo password of the user `claude` (it is passed as a BuildKit secret: neither the password nor the hash ends up in the image history, only the hash in the image's own `/etc/shadow`). Non-interactive: `SUDO_PASSWORD_HASH='$6$...' ./build.sh`. To change the password, rebuild the image. If no hash is passed (plain `docker build`), `sudo` is unavailable to `claude`.

AdGuard (`--hostname`, `--home` and `--location` are required):

```bash
./run.sh --mode adguard --hostname claude-desktop-tunnel-container --home ~/claude-home --location DE
```

Proxy (`--hostname` and `--home` are required; file: the first line without `#`, like `socks5://user:pass@host:port`, also `http://` and `https://`):

```bash
./run.sh --mode proxy --hostname claude-desktop-tunnel-container --home ~/claude-home --proxy-path ~/proxy.conf
```

Per-start options: `--mode`, `--location`, `--proxy-path`, `--no-app` (container only), `--check-claude-update`, `--recreate` (see below). A command at the end replaces the default app (`./run.sh --mode ... bash`, `... chromium`); running the default app again only brings the open window to the front.

Creation-time options (applied only when the container is created): `--hostname`, `--home`, `--mount src:dst`, `--mount-wsl-drives`, `--port`, `--redirect-port`, `--dns`, `--disable-ipv6`, `--no-forward-ssh-agent`, `--allow-userns`. For an existing container they are ignored; change them with `--recreate`.

Switching the mode (or `--location`, or the proxy file) without losing what is installed:

```bash
docker stop claude-desktop-tunnel
./run.sh --mode proxy --hostname claude-desktop-tunnel-container --home ~/claude-home --proxy-path ~/proxy.conf
```

Changing creation options (`--mount`, `--mount-wsl-drives`, `--port`, `--redirect-port`, `--dns`, `--disable-ipv6`, `--no-forward-ssh-agent`) **while keeping what is installed**:

```bash
./run.sh --recreate --mode adguard --hostname claude-desktop-tunnel-container --home ~/claude-home --location DE --mount /data:/data
```

`--recreate` stops the container, takes a snapshot of it (`docker commit` into the image `claude-desktop-tunnel-snapshot`), creates a new container from the snapshot with the given options and removes the old one only after that succeeds (if creation fails, the old one is restored). Pass **all** the creation options you need again, not only the changed ones. Limitations: the new container keeps the installed packages and the image of the snapshot (a new `Dockerfile`, e.g. new packages, is not picked up), and every `--recreate` adds a layer to the snapshot. The scripts `entrypoint.sh` and `tunnel-up` are different: `run.sh` copies the current ones into the container (owned by root) on every start, so script changes apply to an existing container without rebuilding it. Data in `--home` is not touched.

Updating the image (a new `build.sh`) and changing `--home` still require `docker rm -f claude-desktop-tunnel` and a clean container: everything installed inside outside `--home` is erased. Data in `--home` and the AdGuard login (`<home>/.adguard-vpn-config`) are kept.

## Browser sandboxes (`--allow-userns`)

Chromium and Electron apps fail with `No usable sandbox!` because Docker's default seccomp profile forbids unprivileged user namespaces. `--allow-userns` creates the container with `seccomp-userns.json`, so they run without `--no-sandbox`. The bundled Chromium adds `--no-sandbox` by itself only when user namespaces are unavailable; the Claude Desktop launcher still passes its own `--no-sandbox`. It widens the kernel surface available inside the container; the killswitch is not affected. It is a creation-time option: add it to an existing container with `--recreate`, and pass it again on every later `--recreate`.

`seccomp-userns.json` is the default profile of [moby v27.5.1](https://github.com/moby/moby/blob/v27.5.1/profiles/seccomp/default.json) (Apache-2.0) with `clone`, `unshare` and `setns` allowed unconditionally.

## Reaching services outside the container (`--redirect-port`)

`--redirect-port` makes a local port inside the container (including `127.0.0.1:<port>`) reach a service outside it, such as an MCP server or a database on the host. It is the opposite of `--port`, which publishes a container port to the host.

```bash
--redirect-port 8745:172.29.48.1:8745     # one port: local-port:remote-host:remote-port
--redirect-port 8000-8100:172.29.48.1     # a range: the same port numbers on the remote host
--redirect-port 9000-9005:10.0.0.5/udp    # /tcp (default) or /udp
```

- A range lets you start new services on those ports later without recreating the container. Keep ranges narrow: **any** outgoing connection to a port in the range is redirected, whatever its destination, so do not cover ports like 80 or 443.
- This traffic **bypasses the tunnel**: it goes straight to the listed host. It is the one deliberate hole in the killswitch.
- The service must listen on an address the container can reach (not only `127.0.0.1` on the host side).
- Which address: for a service on **Windows** use the Windows address in the WSL network (`ip route show default` in WSL, e.g. `172.29.48.1`; in NAT mode it can change after a WSL restart). For a service inside **WSL** use the Docker bridge address of WSL (`ip -4 addr show docker0`, usually `172.17.0.1`) and make it listen on `0.0.0.0`.
- It is a creation-time option: add or change redirects with `--recreate`, passing all of them again.

## Exposing a loopback-only service (`port-forward.sh`)

Some services listen only on `127.0.0.1` of the host (for example Chromium with remote debugging). `port-forward.sh` runs on the host (needs `socat`) and republishes such a port on an address the container can reach:

```bash
./port-forward.sh 172.17.0.1:8100 8099      # listen on the Docker bridge address only, forward to 127.0.0.1:8099
./port-forward.sh 8100 8099                 # listen on 0.0.0.0 (visible to the whole network)
./port-forward.sh 127.0.0.1:8100 example.com:8099   # [BIND:]LISTEN_PORT [HOST:]TARGET_PORT
```

Then add `--redirect-port 8100:172.17.0.1:8100` (or a range) to the container. A remote-debugging port gives full control of the browser (pages, cookies, sessions): prefer the bridge address over `0.0.0.0` and a separate browser profile.

## SSH agent forwarding

The agent socket path changes after a WSL restart, so it is not mounted into the container. On every run `run.sh` hard-links the current socket to `<home>/.ssh-agent.sock`, which the container sees as `SSH_AUTH_SOCK`. After a WSL restart (or an agent restart) start the container with `run.sh`, not `docker start`, to refresh the link. A hard link needs `$SSH_AUTH_SOCK` (usually in `/tmp`) and `--home` on the same filesystem; `run.sh` warns if they are not. `~/.ssh/config` (read-only) and `~/.ssh/known_hosts` are mounted too when they exist. Disable all of this with `--no-forward-ssh-agent`.

A container created before this change still mounts the old socket path and fails to start after a WSL restart: recreate it once with `--recreate`.

## Installing extra software

The package lists are removed from the image to keep it small, so run `sudo apt-get update` before the first `apt-get install` in a new container (the `sudo` password is the one set in `build.sh`). The image is Debian 12 with, among others, Chromium, gedit and Thunar (the default handler for folders). Packages installed by hand live in the container and are lost with `docker rm -f`; add what you always need to the `Dockerfile`. Apps that bring their own Qt (for example XnView MP) need `libxcb-cursor0`, `libxcb-icccm4`, `libxcb-keysyms1`, `libxcb-xkb1` and `libxkbcommon-x11-0`.

## Stopping and saved logins

Use File → Exit in the apps before `docker stop`: apps started with `docker exec` get no `SIGTERM` and are killed, so anything not yet written to disk is lost.

Claude Desktop keeps its tokens in the session keyring (`CLAUDE_PASSWORD_STORE=gnome-libsecret` in `<home>/.config/claude-desktop-debian/environment`). With `basic` they are not saved, and the app asks to verify the computer on every start. The entrypoint writes this file only if it does not exist. The keyring has an empty password, so protect the home directory like a password.

## If there is no network

The container and apps start, but the network is closed. `run.sh` prints a hint. The same applies if the tunnel drops later: traffic does not go out directly, the network just stops.

`tunnel-up` runs once, when the container starts. After fixing the cause, or after a drop, run it by hand (restarting the container with `docker stop` and `run.sh` does the same):

```bash
docker exec claude-desktop-tunnel tunnel-up
```

AdGuard, a login is needed (first run or an expired session; `adguardvpn-cli login` alone does not bring the tunnel up):

```bash
docker exec -it claude-desktop-tunnel adguardvpn-cli login
docker exec claude-desktop-tunnel tunnel-up
```

Proxy not responding: fix `proxy.conf` on the host, copy it into the container and restart the tunnel: `docker cp ~/proxy.conf claude-desktop-tunnel:/etc/tunnel/proxy.conf && docker exec claude-desktop-tunnel tunnel-up`. Log: `docker exec claude-desktop-tunnel tail -40 /var/log/sing-box.log`.

AdGuard status: `docker exec claude-desktop-tunnel adguardvpn-cli status`.

## Killswitch: what to know

- It is set before the tunnel starts and is not removed on failures.
- Root is allowed out on any interface (that is how the tunnel daemons work). Apps run as `claude`; its `sudo` requires a password. Whoever knows the password can reset the killswitch or go out as root. Admin actions without the password: `docker exec -u root claude-desktop-tunnel <command>`.
- `--redirect-port` deliberately bypasses the tunnel for the listed `host:port`.
- If `ip6tables` is unavailable and the container has a global IPv6 address, the container does not start.
