#!/bin/bash
# The sudo password for user claude is asked at build time and passed to
# Docker as a BuildKit secret (a hash, not the password; it stays out of image history).
# Non-interactive: SUDO_PASSWORD_HASH='$6$...' ./build.sh
# Extra arguments are passed to docker build, for example:
#   ./build.sh --build-arg CACHEBUST=$(date +%s)   # update Claude Desktop

if [[ -z "${SUDO_PASSWORD_HASH:-}" ]]; then
    read -rsp "sudo password for user claude: " pass1; echo
    read -rsp "repeat: " pass2; echo
    if [[ -z "$pass1" || "$pass1" != "$pass2" ]]; then
        echo "!! password is empty or does not match" >&2
        exit 1
    fi
    SUDO_PASSWORD_HASH=$(printf '%s' "$pass1" | openssl passwd -6 -stdin) || exit 1
fi

secret_file=$(mktemp)
trap 'rm -f "$secret_file"' EXIT
printf '%s' "$SUDO_PASSWORD_HASH" > "$secret_file"

DOCKER_BUILDKIT=1 docker build --network=host -t claude-desktop-tunnel \
    --build-arg PUID="$(id -u)" --build-arg PGID="$(id -g)" \
    --build-arg SUDO_REV="$(date +%s)" \
    --secret id=sudo_hash,src="$secret_file" "$@" .
