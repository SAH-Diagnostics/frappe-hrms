#!/usr/bin/env bash
#
# Refuse an in-place deploy to a box whose site runs in a blue or green slot (VC-891).
#
# deploy-docker-app.sh pipes this to the box before it changes anything. An in-place deploy there
# would start a second set of background jobs beside the live ones, and its boot migrates the shared
# database and copies S3 over the live files.
#
# $1 is the uploaded env file. It holds secrets, so a refused deploy deletes it.
set -uo pipefail

ENV_FILE="${1:?ENV_FILE is required}"
UPSTREAM="${UPSTREAM:-/etc/nginx/conf.d/erp-upstream.conf}"

trap '[ "$?" -eq 0 ] || rm -f -- "$ENV_FILE"' EXIT

refuse() {
    echo "FATAL: $1" >&2
    echo "Nothing was changed. Release with DEPLOY_STRATEGY bluegreen, or run this workflow with release_mode" >&2
    echo "rollback to return to the old container first, while it still runs." >&2
    exit 1
}

# </dev/null: this script arrives on stdin. sudo and docker errors can carry the host name.
if ! containers="$(timeout 60 sudo docker ps --all --format '{{.Names}} {{.State}}' < /dev/null 2> /dev/null)"; then
    refuse "the containers on this server could not be listed, so a live slot cannot be ruled out."
fi
slots="$(grep -E '^erp-(blue|green)-' <<< "$containers")"

if grep -qs '127\.0\.0\.1:8001;' "$UPSTREAM"; then refuse "the green slot is live."; fi
if grep -q ' running$' <<< "$slots"; then refuse "a slot is running on this server."; fi
if [ -n "$slots" ] && ! grep -qx 'docker-frappe-1 running' <<< "$containers"; then
    refuse "this server has moved to slots, and the old container does not run."
fi
echo "✓ no slot is live on this server"
