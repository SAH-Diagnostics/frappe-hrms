#!/usr/bin/env bash
set -euo pipefail

# slot.sh
# Purpose: Start one process of an ERP slot inside the release image (VC-891)
# Arguments:
#   $1 - web | worker | scheduler | socketio | files-push | configure | migrate
#
# The other slot is serving users from the same database and the same site folder, so this never
# creates or restores a site and never writes the encryption key. docker/init.sh still does those for
# local development and the in-place deploy. Only the `migrate` role changes the database layout, and
# only .github/scripts/remote/erp-slots.sh starts it.

ROLE="${1:?Usage: slot.sh web|worker|scheduler|socketio|files-push|configure|migrate}"

BENCH_DIR="${BENCH_DIR:-/home/frappe/frappe-bench}"
RELEASE_DIR="${RELEASE_DIR:-/home/frappe/release}"
PUSH_SCRIPT="${PUSH_SCRIPT:-/home/frappe/push-to-bucket.sh}"
MOUNTINFO="${MOUNTINFO:-/proc/self/mountinfo}"
: "${SITE_NAME:?}" "${DB_HOST:?}" "${DB_PORT:?}" "${ENCRYPTION_KEY:?}" "${FRAPPE_REDIS_CACHE:?}" "${FRAPPE_REDIS_QUEUE:?}"

SITES_DIR="$BENCH_DIR/sites"
SITE_DIR="$SITES_DIR/$SITE_NAME"
PYTHON="$BENCH_DIR/env/bin/python"

fail() {
    echo "FATAL: $*" >&2
    exit 1
}

# The same rule as init.sh's assert_site_mount: a real directory on its own mount.
if [ -L "$SITE_DIR" ] || [ ! -d "$SITE_DIR" ] || [ "$(cd "$SITE_DIR" && pwd -P)" != "$SITE_DIR" ] \
    || ! awk -v p="$SITE_DIR" '$5 == p { found = 1 } END { exit !found }' "$MOUNTINFO"; then
    fail "$SITE_DIR is not the site volume mounted in place"
fi

# Prints a state word, never the key.
key_state="$(SITE_CONFIG="$SITE_DIR/site_config.json" python3 - <<'PY'
import json, os
try:
    with open(os.environ["SITE_CONFIG"]) as f:
        current = json.load(f).get("encryption_key")
except FileNotFoundError:
    print("no-site")
except Exception:
    print("unreadable")
else:
    print("absent" if not current else "match" if current == os.environ["ENCRYPTION_KEY"] else "mismatch")
PY
)"
[ "$key_state" = match ] || fail "the site's encryption key is not the deploy key (state: $key_state); a slot only joins a site that already carries it"

COMMON_CONFIG="$SITES_DIR/common_site_config.json" python3 - <<'PY'
import json, os
path = os.environ["COMMON_CONFIG"]
try:
    with open(path) as f:
        conf = json.load(f)
except FileNotFoundError:
    conf = {}
conf.update(
    db_host=os.environ["DB_HOST"],
    db_port=int(os.environ["DB_PORT"]),
    redis_cache=os.environ["FRAPPE_REDIS_CACHE"],
    redis_queue=os.environ["FRAPPE_REDIS_QUEUE"],
    redis_socketio=os.environ["FRAPPE_REDIS_QUEUE"],
    default_site=os.environ["SITE_NAME"],
    webserver_port=443,
    # A switch pauses the workers for minutes. Above this many waiting jobs, 500 unless it is set,
    # Frappe answers 503 to every request that queues one, and so to most saves.
    max_queued_jobs=10000,
)
with open(path + ".tmp", "w") as f:
    json.dump(conf, f, indent=1)
os.replace(path + ".tmp", path)
PY

cd "$SITES_DIR"

push_files() {
    local hours="${FILES_BACK_UP_HOURS:-}" pid=""
    if [ "$hours" = off ]; then
        echo "WARNING: FILES_BACK_UP_HOURS is 'off'; uploaded files are NOT being backed up to S3."
        exec sleep infinity
    fi
    [[ "$hours" =~ ^([1-9]|1[0-9]|2[0-4])$ ]] || fail "FILES_BACK_UP_HOURS is '$hours', not a whole number of hours from 1 to 24"
    [ -n "${BUCKET_NAME:-}" ] || fail "BUCKET_NAME is not set; refusing to guess a bucket"
    trap 'kill "$pid" 2>/dev/null || true; exit 0' TERM INT
    while :; do
        "$PUSH_SCRIPT" & pid=$!
        wait "$pid" || echo "WARNING: the push to S3 failed; the next one is in $hours hour(s)." >&2
        sleep "$((hours * 3600))" & pid=$!
        wait "$pid"
    done
}

# Everything is attempted, as at a boot of init.sh, and the exit status says whether all of it held.
configure() {
    local status=0 url policy
    step() { "$@" || { echo "✗ not applied: $STEP" >&2; status=1; }; }
    frappe() { "$PYTHON" -m frappe.utils.bench_helper frappe --site "$SITE_NAME" "$@"; }

    if [ -n "${SITE_URL:-}" ]; then
        url="${SITE_URL%/}"
        [[ "$url" == http*://* ]] || url="https://$url"
        STEP="host_name" step frappe set-config host_name "$url"
    fi
    STEP="webserver_port" step frappe set-config webserver_port 443
    STEP="developer_mode" step frappe set-config developer_mode 0
    STEP="scheduler" step frappe enable-scheduler
    for policy in mcp 2fa microsoft_login; do
        STEP="$policy policy" step "$PYTHON" "$RELEASE_DIR/configure_$policy.py" "$SITE_NAME"
    done
    return "$status"
}

# A Frappe patch switches the MCP endpoint on, and a failed migration can have got that far.
migrate_database() {
    local status=0
    "$PYTHON" -m frappe.utils.bench_helper frappe --site "$SITE_NAME" migrate || status=1
    "$PYTHON" "$RELEASE_DIR/configure_mcp.py" "$SITE_NAME" || status=1
    return "$status"
}

case "$ROLE" in
    web)        exec "$PYTHON" "$RELEASE_DIR/slot_serve.py" ;;
    worker)     exec "$PYTHON" -m frappe.utils.bench_helper frappe worker ;;
    scheduler)  exec "$PYTHON" -m frappe.utils.bench_helper frappe schedule ;;
    socketio)   exec node "$BENCH_DIR/apps/frappe/socketio.js" ;;
    files-push) push_files ;;
    configure)  configure ;;
    migrate)    migrate_database ;;
    *)          fail "unknown role '$ROLE'" ;;
esac
