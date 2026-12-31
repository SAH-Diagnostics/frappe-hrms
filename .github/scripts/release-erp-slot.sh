#!/usr/bin/env bash
set -euo pipefail

# release-erp-slot.sh
# Purpose: Run one release, rollback or repair of the ERP slots on the server, and follow it (VC-891)
# Arguments:
#   $1 - release | maintenance | reopen | rollback | reconcile | retire-legacy (see remote/erp-slots.sh)
#   $2 - image name and tag, already on the server; used by `release` and `maintenance` only
#   $3 - REPO_URL
#   $4 - ENV_FILE_SOURCE (the uploaded env file on the server; used with an image only)
#   $5 - lightsail_user
#   $6 - lightsail_host
#   $7 - lightsail_port
#   $8 - BRANCH_NAME
#   $9 - ssh_key_path (default: ~/.ssh/lightsail_key)
# Environment: PUBLIC_DOMAIN (required), SNAPSHOT_ID (required by `maintenance`), ALLOW_DIRTY, HEALTHCHECK_TIMEOUT
#
# The work runs on the server as a systemd unit. Losing this script does not stop it.

if [ $# -lt 8 ]; then
    echo "Usage: $0 <command> <image:tag> <REPO_URL> <ENV_FILE_SOURCE> <lightsail_user> <lightsail_host> <lightsail_port> <BRANCH_NAME> [ssh_key_path]" >&2
    exit 1
fi

COMMAND="$1"
IMAGE="$2"
REPO_URL="$3"
ENV_FILE_SOURCE="$4"
BRANCH_NAME="$8"
DEPLOY_DIR=/opt/app   # erp-slots.sh reads the release's files and settings from here
: "${PUBLIC_DOMAIN:?PUBLIC_DOMAIN is required: a switch is checked on the public address}"
# ssh hands its arguments to a shell on the server, so nothing but a hostname may pass.
[[ "$PUBLIC_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "FATAL: PUBLIC_DOMAIN is not a hostname" >&2; exit 1; }
POLL_INTERVAL="${POLL_INTERVAL:-10}"
FOLLOW_SECONDS="${FOLLOW_SECONDS:-2100}"
MAX_MISSES="${MAX_MISSES:-12}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/ssh-liveness-opts.sh"
SSH_OPTS=(-i "${9:-$HOME/.ssh/lightsail_key}" -p "$7" -o StrictHostKeyChecking=accept-new "${SSH_LIVENESS_OPTS[@]}")
SSH_TARGET="$5@$6"

case "$COMMAND" in
    release | maintenance)
        run=("$COMMAND" "$IMAGE")
        if [ "$COMMAND" = maintenance ]; then
            [[ "${SNAPSHOT_ID:-}" =~ ^[A-Za-z][A-Za-z0-9:-]{0,254}$ ]] || { echo "FATAL: SNAPSHOT_ID is not the id of a database snapshot" >&2; exit 1; }
            run+=("$SNAPSHOT_ID")
        fi
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- "$ENV_FILE_SOURCE" < "$SCRIPT_DIR/remote/check-boot-log.sh"
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- "$DEPLOY_DIR" "$REPO_URL" "$BRANCH_NAME" "${ALLOW_DIRTY:-false}" \
            < "$SCRIPT_DIR/remote/sync-repo.sh"
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "mv -f '$ENV_FILE_SOURCE' '$DEPLOY_DIR/.env' && chmod 600 '$DEPLOY_DIR/.env'"
        ;;
    reopen | rollback | reconcile | retire-legacy) run=("$COMMAND") ;;
    *) echo "FATAL: unknown command '$COMMAND'" >&2; exit 1 ;;
esac

ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo install -m 700 /dev/stdin /usr/local/sbin/erp-slots 2> /dev/null" < "$SCRIPT_DIR/remote/erp-slots.sh" \
    || { echo "FATAL: the switch script could not be installed on the server. The running site was not touched." >&2; exit 1; }
echo "=== $COMMAND, on the server ==="
ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- start "$PUBLIC_DOMAIN" "${run[@]}" < "$SCRIPT_DIR/remote/run-erp-slots.sh"

line=1
misses=0
result=running
deadline=$((SECONDS + FOLLOW_SECONDS))
while [ "$result" = running ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
        echo "FATAL: still running after ${FOLLOW_SECONDS}s. It was not stopped and goes on, on the server. Run this workflow with release_mode reconcile later: it says how the run ended and repairs it if needed." >&2
        exit 1
    fi
    sleep "$POLL_INTERVAL"
    output="$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- poll "$line" < "$SCRIPT_DIR/remote/run-erp-slots.sh")" || output=""
    last="$(tail -n 1 <<< "$output")"
    if ! [[ "$last" =~ ^@status\ (running|lost|[0-9]+)$ ]]; then
        misses=$((misses + 1))
        [ "$misses" -lt "$MAX_MISSES" ] || { echo "FATAL: the server stopped answering. The run was not stopped and goes on there." >&2; exit 1; }
        continue
    fi
    misses=0
    result="${BASH_REMATCH[1]}"
    printed="$(sed '$d' <<< "$output")"
    [ -n "$printed" ] || continue
    echo "$printed"
    line=$((line + $(wc -l <<< "$printed")))
done
case "$result" in
    0) ;;
    lost) echo "FATAL: the run ended without a result, as after a reboot. Run this workflow with release_mode reconcile." >&2; exit 1 ;;
    *) echo "FATAL: $COMMAND did not succeed; the reason is above." >&2; exit 1 ;;
esac

[ "$COMMAND" != retire-legacy ] || exit 0
ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- "$DEPLOY_DIR" docker/docker-compose.yml "https://$PUBLIC_DOMAIN" "${HEALTHCHECK_TIMEOUT:-900}" 15 slots \
    < "$SCRIPT_DIR/remote/verify-site.sh"
echo "✓ $COMMAND finished and the site is verified"
