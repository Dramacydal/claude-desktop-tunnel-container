FROM debian:bookworm-slim

ARG PUID=1000
ARG PGID=1000

ENV LANG=C.UTF-8
ENV LC_ALL=C.UTF-8

RUN apt-get update -o Acquire::ForceIPv4=true && apt-get install -y -o Acquire::ForceIPv4=true --no-install-recommends \
    curl \
    ca-certificates \
    gnupg \
    git \
    jq \
    ripgrep \
    python3 \
    build-essential \
    unzip \
    openssh-client \
    less \
    vim \
    nano \
    gedit \
    thunar \
    chromium \
    xdg-utils \
    desktop-file-utils \
    xxd \
    binutils \
    file \
    dnsutils \
    iputils-ping \
    rsync \
    shellcheck \
    iptables \
    iproute2 \
    sudo \
    dbus-x11 \
    gnome-keyring \
    libsecret-1-0 \
    pulseaudio-utils \
    libnss3 \
    libgtk-3-0 \
    libxss1 \
    libasound2 \
    fonts-liberation \
    dbus-user-session \
    libglib2.0-bin \
    && rm -rf /var/lib/apt/lists/*

RUN curl -4 -fsSL https://deb.nodesource.com/setup_20.x | bash - && \
    apt-get install -y -o Acquire::ForceIPv4=true nodejs && \
    rm -rf /var/lib/apt/lists/*

RUN curl -4 -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | gpg --dearmor -o /usr/share/keyrings/githubcli-archive-keyring.gpg && \
    chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list && \
    apt-get update -o Acquire::ForceIPv4=true && \
    apt-get install -y -o Acquire::ForceIPv4=true --no-install-recommends gh && \
    rm -rf /var/lib/apt/lists/*

RUN curl -4 -fsSL https://packages.microsoft.com/config/debian/12/packages-microsoft-prod.deb -o /tmp/packages-microsoft-prod.deb && \
    dpkg -i /tmp/packages-microsoft-prod.deb && \
    rm /tmp/packages-microsoft-prod.deb && \
    apt-get update -o Acquire::ForceIPv4=true && \
    apt-get install -y -o Acquire::ForceIPv4=true --no-install-recommends dotnet-sdk-10.0 && \
    rm -rf /var/lib/apt/lists/*

# proxy mode: sing-box brings up tun0 and routes traffic into the proxy.
# Check the current version at https://github.com/SagerNet/sing-box/releases
ARG SING_BOX_VERSION=1.11.9
RUN set -eu; \
    ARCH=$(dpkg --print-architecture); \
    curl -4 -fsSL -o /tmp/sing-box.deb \
        "https://github.com/SagerNet/sing-box/releases/download/v${SING_BOX_VERSION}/sing-box_${SING_BOX_VERSION}_linux_${ARCH}.deb" && \
    dpkg -i /tmp/sing-box.deb && \
    rm /tmp/sing-box.deb

# adguard mode: AdGuard VPN CLI. The installer may return a non-zero code
# even on success, so the result is checked separately.
ENV USER=root
RUN curl -4 -fsSL https://raw.githubusercontent.com/AdguardTeam/AdGuardVPNCLI/master/scripts/release/install.sh -o /tmp/install-adguard.sh
RUN sh /tmp/install-adguard.sh -v < /dev/null || true
RUN test -x /opt/adguardvpn_cli/adguardvpn-cli && \
    ln -sf /opt/adguardvpn_cli/adguardvpn-cli /usr/local/bin/adguardvpn-cli

ARG CACHEBUST=1
RUN echo "cachebust=$CACHEBUST" && \
    curl -4 -fsSL https://pkg.claude-desktop-debian.dev/KEY.gpg | gpg --dearmor -o /usr/share/keyrings/claude-desktop-unofficial.gpg && \
    echo "deb [signed-by=/usr/share/keyrings/claude-desktop-unofficial.gpg arch=amd64,arm64] https://pkg.claude-desktop-debian.dev stable main" \
        > /etc/apt/sources.list.d/claude-desktop-unofficial.list && \
    apt-get update -o Acquire::ForceIPv4=true && apt-get install -y -o Acquire::ForceIPv4=true --no-install-recommends claude-desktop-unofficial && \
    rm -rf /var/lib/apt/lists/* && \
    update-desktop-database /usr/share/applications

# /usr/bin/chromium reads every file in /etc/chromium.d/ and appends to
# CHROMIUM_FLAGS, so the flag applies however it is launched. --no-sandbox is added
# only when user namespaces are unavailable (container without --allow-userns).
RUN mkdir -p /etc/chromium.d && \
    printf 'unshare -U true 2>/dev/null || CHROMIUM_FLAGS="$CHROMIUM_FLAGS --no-sandbox"\n' > /etc/chromium.d/no-sandbox && \
    update-alternatives --set x-www-browser /usr/bin/chromium
ENV BROWSER=/usr/bin/chromium

# Without a default handler, "open folder" in apps shows "No Apps available".
# System-wide, so a user's own choice in ~/.config/mimeapps.list still wins.
RUN mkdir -p /etc/xdg && \
    printf '[Default Applications]\ninode/directory=thunar.desktop\n' > /etc/xdg/mimeapps.list

# Session environment for all apps started via `docker exec`;
# entrypoint.sh creates the runtime dir, D-Bus and keyring at these paths.
ENV XDG_RUNTIME_DIR=/tmp/runtime-claude
ENV DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/runtime-claude/bus
ENV GNOME_KEYRING_CONTROL=/tmp/runtime-claude/keyring

# sudo for claude is password-only (sudo group, no NOPASSWD). The hash arrives as a
# BuildKit secret (build.sh) and ends up neither in an ARG nor in the image history.
# Without the secret the password is locked and sudo is unavailable. Starting the
# container does not need claude's sudo: the entrypoint runs as root.
# SUDO_REV changes on every build: the secret value is not part of the cache key,
# and without it a password change would not rebuild the layer.
ARG SUDO_REV=0
RUN --mount=type=secret,id=sudo_hash,required=false \
    echo "sudo-rev=$SUDO_REV" && \
    groupadd -g ${PGID} claude && \
    useradd -u ${PUID} -g ${PGID} -m -s /bin/bash claude && \
    usermod -aG sudo claude && \
    if [ -s /run/secrets/sudo_hash ]; then usermod -p "$(cat /run/secrets/sudo_hash)" claude; else passwd -l claude; fi

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY tunnel-up.sh /usr/local/bin/tunnel-up
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/tunnel-up && mkdir -p /etc/tunnel

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
