#!/usr/bin/env bash
set -euo pipefail

# check-release-slots.sh
# Purpose: Run two ERP slots from one release image, on a site made for the purpose (VC-891)
# Arguments:
#   $1 - image name and tag
#
# For a throwaway CI runner only: it creates the containers, the database and the site volume under
# the names a server uses. Every password is made up here and dies with the runner, which is why
# container logs may be printed when a check fails.

IMAGE="${1:?Usage: $0 <image:tag>}"
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "FATAL: this creates a site and is for a CI runner only." >&2; exit 1; }
if docker volume inspect docker_frappe-site-data > /dev/null 2>&1; then
    echo "FATAL: this host already has an ERP site volume." >&2
    exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../../docker"
SITE=erp.example.com
DB_IMAGE="$(sed -nE 's/^[[:space:]]*image:[[:space:]]*(mariadb:[^[:space:]]+)[[:space:]]*$/\1/p' docker-compose.yml)"
REDIS_QUEUE=redis://queue:6379
password="$(openssl rand -hex 16)"
key="$(openssl rand 32 | base64 | tr '+/' '-_')"

umask 077
env_file="$(mktemp)"
cat > "$env_file" <<ENV
ERP_IMAGE=$IMAGE
SITE_NAME=$SITE
SITE_URL=https://$SITE
DB_HOST=db
FRAPPE_ENCRYPTION_KEY=$key
FILES_BACK_UP_HOURS=off
ENV

port() { [ "$1" = blue ] && echo 8000 || echo 8001; }
slot() { # $1 = blue|green, then a compose command
    local slot="$1"
    shift
    SLOT="$slot" SLOT_PORT="$(port "$slot")" docker compose --env-file "$env_file" -f compose.slot.yml "$@"
}
in_web() { slot "$1" exec -T -w /home/frappe/frappe-bench/sites web ../env/bin/python -; } # Python on stdin

on_exit() {
    local status=$?
    if [ "$status" -ne 0 ]; then
        echo "=== Container status and last log lines ===" >&2
        docker ps --all >&2 || true
        for s in blue green; do slot "$s" --profile '*' logs --no-color --tail 40 >&2 || true; done
    fi
    rm -f "$env_file"
}
trap on_exit EXIT

check() { # description, expected, actual
    [ "$2" = "$3" ] || { echo "FATAL: $1: expected '$2', got '$3'" >&2; exit 1; }
    echo "✓ $1"
}

echo "=== Creating a throwaway database and site ==="
docker compose -f compose.shared.yml up -d --wait
docker run -d --name erp-check-db --network erp-shared --network-alias db -e MYSQL_ROOT_PASSWORD="$password" "$DB_IMAGE" \
    --character-set-server=utf8mb4 --collation-server=utf8mb4_unicode_ci --skip-character-set-client-handshake \
    --skip-innodb-read-only-compressed > /dev/null
for _ in $(seq 60); do
    docker exec -e MYSQL_PWD="$password" erp-check-db mysql -h 127.0.0.1 -u root -e 'SELECT 1' > /dev/null 2>&1 && break
    sleep 2
done
docker volume create docker_frappe-site-data > /dev/null
docker run --rm --user root -v docker_frappe-site-data:/data "$IMAGE" bash -c "mkdir /data/$SITE && chown 1000:1000 /data/$SITE"
docker run --rm -i --network erp-shared -e PASSWORD="$password" -e ENCRYPTION_KEY="$key" -e SITE="$SITE" \
    -e FRAPPE_REDIS_CACHE="$REDIS_QUEUE" -e FRAPPE_REDIS_QUEUE="$REDIS_QUEUE" \
    --mount "type=volume,source=docker_frappe-site-data,target=/home/frappe/frappe-bench/sites/$SITE,volume-subpath=$SITE" \
    "$IMAGE" bash -s <<'IN_IMAGE'
set -euo pipefail
bench new-site "$SITE" --force --db-host db --db-port 3306 --mariadb-root-username root --mariadb-root-password "$PASSWORD" \
    --admin-password "$PASSWORD" --mariadb-user-host-login-scope '%' \
    --install-app erpnext --install-app hrms --install-app sah_crm < /dev/null
python3 - <<'PY'
import json, os
path = f"sites/{os.environ['SITE']}/site_config.json"
conf = json.load(open(path))
conf["encryption_key"] = os.environ["ENCRYPTION_KEY"]
json.dump(conf, open(path, "w"), indent=1)
PY
echo slot-check > "sites/$SITE/public/files/slot-check.txt"
IN_IMAGE

echo "=== Blue live, green a candidate ==="
slot blue --profile background up -d --wait --wait-timeout 300
slot green up -d --wait --wait-timeout 300

check "blue runs its background services" "cache files-push scheduler socketio web worker" "$(slot blue --profile '*' ps --services --status running | sort | xargs)"
check "green runs none" "cache web" "$(slot green --profile '*' ps --services --status running | sort | xargs)"
check "nothing is published beyond loopback" "127.0.0.1:8000 127.0.0.1:8001" \
    "$(docker ps --format '{{.Ports}}' | tr ',' '\n' | sed -nE 's/^ *(.*)->.*/\1/p' | sort -u | xargs)"

get() { curl -sS --max-time 30 "$@"; }
for s in blue green; do
    url="http://127.0.0.1:$(port "$s")"
    check "$s: the login page answers" 200 "$(get -o /dev/null -w '%{http_code}' "$url/login")"
    asset="$(get "$url/login" | grep -oE '/assets/[^"]+\.bundle\.[A-Z0-9]+\.css' | sed -n 1p || true)"
    check "$s: a built asset of that page answers" 200 "$(get -o /dev/null -w '%{http_code}' "$url${asset:-/no-asset-found}")"
    check "$s: an uploaded file answers" slot-check "$(get "$url/files/slot-check.txt")"
    check "$s: Werkzeug's debugger is off" text/html \
        "$(get -o /dev/null -w '%{content_type}' "$url/?__debugger__=yes&cmd=resource&f=debugger.js" | cut -d';' -f1)"
done

jar="$(mktemp)"
get -o /dev/null -c "$jar" --data-urlencode usr=Administrator --data-urlencode "pwd=$password" "http://127.0.0.1:8000/api/method/login"
check "a session opened on blue is signed in on green" '{"message":"Administrator"}' \
    "$(get -b "$jar" "http://127.0.0.1:8001/api/method/frappe.auth.get_logged_user" | tr -d ' ')"
rm -f "$jar"

slot blue exec -T cache redis-cli set slot-check blue > /dev/null
check "green does not see blue's cache" "" "$(slot green exec -T cache redis-cli get slot-check | tr -d '\r')"

run_job() { # $1 = slot that queues it
    in_web "$1" <<PY
import time
import frappe
from frappe.utils.background_jobs import get_workers
frappe.init("$SITE")
frappe.connect()
job = frappe.enqueue("frappe.ping", queue="short")
for _ in range(180):
    if job.get_status(refresh=True) in ("finished", "failed"):
        break
    time.sleep(1)
print(job.get_status(refresh=True).value, len(get_workers()))
PY
}
check "a job queued by green is run by blue's worker, the only one" "finished 1" "$(run_job green)"

echo "=== Release settings, then blue goes away ==="
slot green --profile configure run --rm -T configure
check "the MCP endpoint is off" 404 "$(get -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:8001/api/v2/mcp)"
slot blue --profile background stop
check "green still answers" 200 "$(get -o /dev/null -w '%{http_code}' http://127.0.0.1:8001/login)"
slot green --profile background up -d --wait --wait-timeout 300
check "green's worker runs a job on the same queue" "finished 1" "$(run_job green)"
check "both slots' logs are in the journal under one tag" 2 \
    "$(sudo journalctl CONTAINER_TAG=erp -o json --output-fields=CONTAINER_NAME --no-pager -q | grep -oE 'erp-(blue|green)-' | sort -u | wc -l)"
echo "=== Two slots verified ==="
