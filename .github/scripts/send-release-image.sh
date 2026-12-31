#!/usr/bin/env bash
set -euo pipefail

# send-release-image.sh
# Purpose: Copy a release image from the runner to the server's Docker over SSH (VC-891)
# Arguments:
#   $1 - image name and tag
#   $2 - lightsail_user
#   $3 - lightsail_host
#   $4 - lightsail_port
#   $5 - ssh_key_path (default: ~/.ssh/lightsail_key)
#
# It changes nothing that is running. sudo and Docker errors can carry the server's host name and this
# output is public, so they are not shown.

if [ $# -lt 4 ]; then
    echo "Usage: $0 <image:tag> <lightsail_user> <lightsail_host> <lightsail_port> [ssh_key_path]" >&2
    exit 1
fi

IMAGE="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/ssh-liveness-opts.sh"
SSH_OPTS=(-i "${5:-$HOME/.ssh/lightsail_key}" -p "$4" -o StrictHostKeyChecking=accept-new "${SSH_LIVENESS_OPTS[@]}")
SSH_TARGET="$2@$3"

size_mb="$(($(docker image inspect --format '{{.Size}}' "$IMAGE") / 1000000))"
ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- make-room "$size_mb" < "$SCRIPT_DIR/remote/run-erp-slots.sh"

echo "=== Sending the release image ($size_mb MB before compression) ==="
docker save "$IMAGE" | zstd -T0 -3 -q | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo docker load > /dev/null 2>&1" \
    || { echo "FATAL: the server did not take the image. Nothing that runs was changed." >&2; exit 1; }
echo "✓ the release image is on the server"
