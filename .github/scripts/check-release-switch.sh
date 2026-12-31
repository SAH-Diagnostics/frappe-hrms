#!/usr/bin/env bash
set -euo pipefail

# check-release-switch.sh
# Purpose: Release, roll back and recover with remote/erp-slots.sh on real containers and a real
#          nginx, while requests keep arriving and jobs keep running (VC-891)
# Arguments:
#   $1 - image name and tag
#
# Run it after check-release-slots.sh, whose throwaway site and database it uses. For a CI runner
# only: it replaces the host's nginx site and trusts a certificate made up here.
#
# The old single container is a stand-in: the same container names, processes and separate Redis as
# docker-compose.yml, but made from the release image instead of being built by init.sh. Every other
# part is what a server runs.

IMAGE="${1:?Usage: $0 <image:tag>}"
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "FATAL: this rewrites the host's nginx and is for a CI runner only." >&2; exit 1; }

cd "$(dirname "${BASH_SOURCE[0]}")/../../docker"
SCRIPTS="$PWD/../.github/scripts"
SITE=erp.example.com
STATE_DIR=/var/lib/erp-slots
UPSTREAM=/etc/nginx/conf.d/erp-upstream.conf
SITES=/home/frappe/frappe-bench/sites
REDIS_IMAGE="$(sed -nE 's/^[[:space:]]*image:[[:space:]]*(redis:[^[:space:]]+)[[:space:]]*$/\1/p' compose.shared.yml)"
SITE_MOUNT="type=volume,source=docker_frappe-site-data,target=$SITES/$SITE,volume-subpath=$SITE"

umask 077
work="$(mktemp -d)"
env_file="$work/env"
password="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' erp-check-db | sed -n 's/^MYSQL_ROOT_PASSWORD=//p')"
[ -n "$password" ] || { echo "FATAL: run check-release-slots.sh first" >&2; exit 1; }

on_exit() {
    local status=$?
    touch "$work/stop"
    wait
    if [ "$status" -ne 0 ]; then
        echo "=== Slots, containers and last log lines ===" >&2
        sudo cat "$STATE_DIR/phase" "$UPSTREAM" >&2 || true
        sudo tail -n 60 "$STATE_DIR/last.log" >&2 || true
        sudo journalctl -u nginx -n 20 -o cat --no-pager >&2 || true
        sudo ss -Htanp "( sport = :80 or sport = :443 )" 2>&1 | head -10 >&2 || true
        docker ps --all >&2 || true
        for q in short default long; do
            echo "$q: $(docker exec erp-shared-queue-1 redis-cli LLEN "rq:queue:home-frappe-frappe-bench:$q") jobs waiting" >&2 || true
        done
        sql "SELECT method, last_execution, NOW() FROM \`tabScheduled Job Type\` ORDER BY last_execution DESC LIMIT 5" >&2 || true
        for c in $(docker ps --all --format '{{.Names}}' | grep -E '^(erp-(blue|green)-|docker-frappe-1$)'); do
            echo "--- $c" >&2
            docker logs --tail 20 "$c" >&2 2>&1 || true
        done
        cat "$work"/bad.* >&2 2> /dev/null || true
    fi
    rm -rf "$work"
}
trap on_exit EXIT

step() { echo "=== [$(date -u +%T)] $* ==="; }
die() { echo "FATAL: $*" >&2; exit 1; }
check() { # description, expected, actual
    [ "$2" = "$3" ] || die "$1: expected '$2', got '$3'"
    echo "✓ $1"
}

erp() {
    sudo env PUBLIC_DOMAIN="$SITE" SLOT_FILES="$PWD" ENV_FILE="$env_file" START_TIMEOUT=150 VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-45}" POLL=2 \
        JOB_TIMEOUT="${JOB_TIMEOUT:-600}" bash "$SCRIPTS/remote/erp-slots.sh" "$@"
}
# The way a deploy runs it: as a systemd unit, followed by polling.
unit() {
    sudo install -m 700 "$SCRIPTS/remote/erp-slots.sh" /usr/local/sbin/erp-slots
    bash -s -- start "$SITE" "$@" < "$SCRIPTS/remote/run-erp-slots.sh"
    local line=1 output result
    for _ in $(seq 200); do
        output="$(bash -s -- poll "$line" < "$SCRIPTS/remote/run-erp-slots.sh")"
        result="$(tail -n 1 <<< "$output")"
        output="$(sed '$d' <<< "$output")"
        [ -z "$output" ] || { echo "$output"; line=$((line + $(wc -l <<< "$output"))); }
        [ "$result" = "@status running" ] || break
        sleep 3
    done
    [ "$result" = "@status 0" ] || die "the unit ended with '$result'"
}
status() { erp status | sed -n 1p; }
refused() { # description, text the refusal must contain, then the erp-slots.sh command
    local what="$1" text="$2" out
    shift 2
    if out="$(erp "$@" 2>&1)"; then echo "$out" >&2; die "$what: the command succeeded"; fi
    echo "$out"
    grep -qF "$text" <<< "$out" || die "$what: the reason is missing: $text"
    echo "✓ $what"
}

sql() { docker exec -e MYSQL_PWD="$password" erp-check-db mysql -h 127.0.0.1 -u root -N -B "$database" -e "$1"; }
job_rows() { sql "SELECT CONCAT(SUM(description = 'start $1'), ' ', SUM(description = 'end $1')) FROM tabToDo"; }

long_job() { # $1 = container of the live web server, $2 = name, $3 = seconds; returns once it runs
    docker exec -i -w "$SITES" "$1" /home/frappe/frappe-bench/env/bin/python - <<PY
import frappe
frappe.init("$SITE")
frappe.connect()
frappe.enqueue("frappe.slot_check.job", queue="short", at_front=True, n="$2", seconds=$3)
PY
    for _ in $(seq 60); do
        [[ "$(job_rows "$2")" != "1 "* ]] || return 0
        sleep 1
    done
    die "the job $2 did not start"
}

http() { curl -sS --max-time 60 --resolve "$SITE:443:127.0.0.1" "$@"; }
request() { # $1 = kind, $2 = text the answer must contain, then curl arguments
    local kind="$1" text="$2" code
    shift 2
    code="$(http -o "$work/body.$kind" -w '%{http_code}' "$@" 2> "$work/error.$kind" || true)"
    if [ "$code" = 200 ] && grep -qF -- "$text" "$work/body.$kind"; then
        echo "$kind" >> "$work/good.$kind"
        return 0
    fi
    echo "$(date -u +%T) $kind: status $code $(head -c 200 "$work/error.$kind") $(tr -d '\n' < "$work/body.$kind" 2> /dev/null | grep -oE '"(exc_type|exception)": *"[^"]{0,160}' | head -2 | tr '\n' ' ')" >> "$work/bad.$kind"
    return 1
}
until_stopped() { while [ ! -e "$work/stop" ]; do "$@" || true; done; }
reads() {
    request login 'id="login_email"' "https://$SITE/login" || true
    request asset "" "https://$SITE$asset" || true
    request old-asset old-asset-of-one "https://$SITE$OLD_ASSET" || true
    request session Administrator -b "$work/jar" "https://$SITE/api/method/frappe.auth.get_logged_user" || true
    request file slot-check-private -b "$work/jar" "https://$SITE/private/files/slot-check-private.txt" || true
    sleep 0.1
}
slow_read() { request slow done -b "$work/jar" "https://$SITE/api/method/frappe.slot_check.slow"; }
writes() {
    [ ! -e "$work/no-writes" ] || { sleep 0.5; return 0; }
    n=$((n + 1))
    ! request write "" -b "$work/jar" -X POST -d "n=$n" "https://$SITE/api/method/frappe.slot_check.write" || echo "$n" >> "$work/written"
    sleep 0.5
}
background_twice() { # a service that runs in both slots at the same moment
    docker ps --format '{{.Names}}' | sed -nE 's/^erp-(blue|green)-(worker|scheduler|files-push|socketio)-1$/\2/p' | sort | uniq -d \
        | sed "s/^/$(date -u +%T) in both slots: /" >> "$work/bad.background"
    echo sample >> "$work/good.background"
    sleep 1
}

step "Images: two compatible releases, three that need a migration, two that are broken"
variant() { # $1 = tag, $2 = what is different, as a shell command
    docker build --quiet --tag "erp-check:$1" - > /dev/null <<DOCKERFILE
FROM $IMAGE
USER root
COPY <<'PY' /home/frappe/frappe-bench/apps/frappe/frappe/slot_check.py
import time

import frappe


def note(text):
	frappe.get_doc({"doctype": "ToDo", "description": text}).insert(ignore_permissions=True)
	frappe.db.commit()


def job(n, seconds=0):
	note(f"start {n}")
	time.sleep(seconds)
	note(f"end {n}")


@frappe.whitelist()
def write(n):
	note(f"write {n}")
	frappe.enqueue("frappe.slot_check.job", queue="short", n=n)


@frappe.whitelist()
def slow():
	time.sleep(4)
	return "done"
PY
RUN chmod 644 /home/frappe/frappe-bench/apps/frappe/frappe/slot_check.py && $2
USER frappe
DOCKERFILE
}
# Only release one has this built file, so an open tab of that release asks for it after every switch.
OLD_ASSET=/assets/frappe/dist/js/slot-check.bundle.ONEONE11.js
variant one "echo one > /home/frappe/release/name && echo old-asset-of-one > $SITES$OLD_ASSET && chmod 644 $SITES$OLD_ASSET"
variant two "echo two > /home/frappe/release/name"
migrating() { # $1 = tag, $2 = the field it adds to ToDo, $3 = year of that change, $4 = body of its patch
    variant "$1" "echo 'file $1' >> /home/frappe/release-fingerprint.txt && cd /home/frappe/frappe-bench/apps/frappe/frappe \
        && printf 'def execute():\\n\\t$4\\n' > slot_check_$2.py && chmod 644 slot_check_$2.py && printf '\\nfrappe.slot_check_$2\\n' >> patches.txt \
        && python3 -I -c \"import json; p = 'desk/doctype/todo/todo.json'; d = json.load(open(p)); d['fields'].append({'fieldname': '$2', 'fieldtype': 'Data', 'label': '$2'}); d['field_order'].append('$2'); d['modified'] = '$3-01-01 00:00:00.000000'; json.dump(d, open(p, 'w'))\""
}
migrating migrates check_one 2030 pass
migrating migrates-badly check_bad 2031 "raise Exception"
migrating migrates-more check_two 2032 pass
variant no-web "sed -i -E 's/^( +web\\)).*/\\1 exit 1 ;;/' /home/frappe/release/slot.sh && grep -qE '^ +web\\) exit 1 ;;' /home/frappe/release/slot.sh"
variant no-worker "sed -i -E 's/^( +worker\\)).*/\\1 exit 1 ;;/' /home/frappe/release/slot.sh && grep -qE '^ +worker\\) exit 1 ;;' /home/frappe/release/slot.sh"

step "The server as it is today: one container behind nginx"
# Killed, not stopped: the worker stays registered on the queue for minutes, as after a server crash.
docker ps --all --quiet --filter name=^erp-blue- --filter name=^erp-green- | xargs docker rm --force --volumes > /dev/null
key="$(docker run --rm --mount "$SITE_MOUNT" erp-check:one python3 -c "import json; print(json.load(open('$SITES/$SITE/site_config.json'))['encryption_key'])")"
cat > "$env_file" <<ENV
SITE_NAME=$SITE
SITE_URL=https://$SITE
DB_HOST=db
FRAPPE_ENCRYPTION_KEY=$key
FILES_BACK_UP_HOURS=off
FRAPPE_2FA_ENABLED=0
ENV
# check-release-slots.sh left two-factor sign-in on, and the requests below sign in with a password.
SLOT=green SLOT_PORT=8001 ERP_IMAGE=erp-check:one docker compose --env-file "$env_file" -f compose.slot.yml \
    --profile configure run --rm -T configure
SLOT=green SLOT_PORT=8001 ERP_IMAGE=erp-check:one docker compose --env-file "$env_file" -f compose.slot.yml --profile '*' down

database="$(docker exec -e MYSQL_PWD="$password" erp-check-db mysql -h 127.0.0.1 -u root -N -B \
    -e "SELECT table_schema FROM information_schema.tables WHERE table_name = 'tabToDo'")"
docker run -d --name docker-redis-1 --network erp-shared --network-alias old-redis "$REDIS_IMAGE" > /dev/null
docker run -d --name docker-frappe-1 --network erp-shared --restart unless-stopped -p 127.0.0.1:8000:8000 \
    -e SITE_NAME="$SITE" --mount "$SITE_MOUNT" erp-check:one bash -c '
        set -e
        cd /home/frappe/frappe-bench
        printf "%s" "{\"db_host\": \"db\", \"db_port\": 3306, \"redis_cache\": \"redis://old-redis:6379\",
            \"redis_queue\": \"redis://old-redis:6379\", \"redis_socketio\": \"redis://old-redis:6379\",
            \"default_site\": \"$SITE_NAME\", \"webserver_port\": 443}" > sites/common_site_config.json
        printf "%s\n" "web: bench serve --port 8000" "socketio: node apps/frappe/socketio.js" \
            "schedule: bench schedule" "worker: bench worker" > Procfile
        sudo service cron start
        exec bench start' > /dev/null
for _ in $(seq 90); do
    ! curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:8000/api/method/ping 2> /dev/null || break
    sleep 2
done

command -v nginx > /dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq nginx; }
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$SITE" -addext "subjectAltName=DNS:$SITE" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2> /dev/null
sudo install -d "/etc/letsencrypt/live/$SITE"
sudo install -m 600 "$work/key.pem" "/etc/letsencrypt/live/$SITE/privkey.pem"
sudo install -m 644 "$work/cert.pem" "/etc/letsencrypt/live/$SITE/fullchain.pem"
sudo install -m 644 "$work/cert.pem" /usr/local/share/ca-certificates/erp-check.crt
sudo update-ca-certificates > /dev/null 2>&1
bash "$SCRIPTS/render-nginx-conf.sh" "$SITE" "$work/vhost"
sudo rm -f /etc/nginx/sites-enabled/default
sudo install -m 644 "$work/vhost" /etc/nginx/sites-enabled/erp
printf 'upstream erp_active {\n    server 127.0.0.1:8000;\n}\n' | sudo tee "$UPSTREAM" > /dev/null
sudo chmod 644 "$UPSTREAM"
sudo nginx -t
sudo systemctl restart nginx
echo "127.0.0.1 $SITE" | sudo tee -a /etc/hosts > /dev/null
check "the old container serves the site" "live: legacy   phase: idle   previous: none" "$(status)"

http -o /dev/null -c "$work/jar" --data-urlencode usr=Administrator --data-urlencode "pwd=$password" "https://$SITE/api/method/login"
for kind in public private; do
    echo "slot-check-$kind" > "$work/slot-check-$kind.txt"
    check "a $kind file is uploaded" 200 "$(http -o /dev/null -w '%{http_code}' -b "$work/jar" -F "file=@$work/slot-check-$kind.txt" \
        -F "is_private=$([ "$kind" = private ] && echo 1 || echo 0)" "https://$SITE/api/method/upload_file")"
done
asset="$(http "https://$SITE/login" | grep -oE '/assets/[^"]+\.bundle\.[A-Z0-9]+\.css' | sed -n 1p)"
n=0
until_stopped reads &
until_stopped slow_read &
until_stopped writes &
until_stopped background_twice &
sleep 5
[ -z "$(cat "$work"/bad.* 2> /dev/null)" ] || die "requests fail before anything was switched"

step "Releases that must not go live"
refused "a release that needs a migration is blocked" "a database migration is needed" release erp-check:migrates
refused "a release that does not start leaves the old container alone" "legacy was not touched" release erp-check:no-web
check "the old container is still live" "live: legacy   phase: idle   previous: none" "$(status)"

step "First move, with a job running in the old container"
erp start erp-check:two
long_job docker-frappe-1 first-move 30
erp cutover
check "green is live" "live: green   phase: idle   previous: legacy" "$(status)"
check "the running job finished, once" "1 1" "$(job_rows first-move)"
check "the old container would not start again after a reboot" no "$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' docker-frappe-1)"
refused "the next release waits for the old container to be retired" "run retire-legacy" release erp-check:one

check "green does not have the old release's built file, and nginx still answers it" "404 200" \
    "$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:8001$OLD_ASSET") $(http -o /dev/null -w '%{http_code}' "https://$SITE$OLD_ASSET")"
check "a built file nobody has is still a 404" 404 "$(http -o /dev/null -w '%{http_code}' "https://$SITE/assets/frappe/dist/js/none.bundle.NONE1111.js")"

step "Back to the old container, with a job running in green"
long_job erp-green-web-1 move-back 30
erp rollback
check "the old container is live" "live: legacy   phase: idle   previous: none" "$(status)"
check "the running job finished, once" "1 1" "$(job_rows move-back)"
long_job docker-frappe-1 after-move-back 1
check "its scheduler is on again" 0 "$(docker exec docker-frappe-1 grep -c pause_scheduler "$SITES/common_site_config.json" || true)"

step "First move again, then the old container is retired"
sudo install -d /opt/app
sudo cp -R "$PWD" /opt/app/
sudo install -m 600 "$env_file" /opt/app/.env
unit release erp-check:two
unit retire-legacy
check "green is live and the old container is stopped" "live: green   phase: idle   previous: none false" \
    "$(status) $(docker inspect -f '{{.State.Running}}' docker-frappe-1)"

step "A release whose worker does not run is undone"
refused "it is rolled back" "the release was rolled back; green is live" release erp-check:no-worker
check "green is live" "live: green   phase: idle   previous: none" "$(status)"

step "A normal release, with a job running"
erp start erp-check:one
long_job erp-green-web-1 release 30
erp cutover
check "blue is live" "live: blue   phase: idle   previous: green" "$(status)"
check "the running job finished, once" "1 1" "$(job_rows release)"

step "Rollback that does not wait for the running job, so the worker is told to stop during it"
long_job erp-blue-web-1 rollback 40
JOB_TIMEOUT=2 erp rollback
check "green is live" "live: green   phase: idle   previous: none" "$(status)"
check "the running job finished, once" "1 1" "$(job_rows rollback)"

killed_cutover() { # $1 = command that succeeds when it is time to kill it
    local pid
    erp cutover &
    pid=$!
    for _ in $(seq 600); do
        if eval "$1"; then
            sudo pkill -KILL -f '[r]emote/erp-slots.sh cutover'
            wait "$pid" 2> /dev/null || true
            sleep 5
            return 0
        fi
        kill -0 "$pid" 2> /dev/null || die "the cutover ended before it could be killed"
        sleep 0.1
    done
    die "the moment to kill the cutover never came"
}

step "A cutover killed before the switch"
erp start erp-check:one
long_job erp-green-web-1 killed-before 30
killed_cutover "sudo grep -qs '^cutover green blue' $STATE_DIR/phase"
refused "nothing else runs before the repair" "run reconcile first" rollback
erp reconcile
check "green is live" "live: green   phase: idle   previous: none" "$(status)"

step "A cutover killed after the switch, repaired by the unit that runs at boot"
erp start erp-check:one
killed_cutover "grep -q 127.0.0.1:8000 $UPSTREAM"
sudo systemctl start erp-slots-reconcile.service
check "the unit is set to run at boot" enabled "$(systemctl is-enabled erp-slots-reconcile.service)"
check "blue is live" "live: blue   phase: idle   previous: green" "$(status)"
check "the job from before the first kill finished, once" "1 1" "$(job_rows killed-before)"

has_column() { sql "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = '$database' AND table_name = 'tabToDo' AND column_name = '$1'"; }

step "A release with a reviewed migration, with the old release still answering"
reviewed_pair="$({ erp preflight erp-check:migrates 2>&1 || true; } | sed -nE 's/.*\(from ([0-9a-f]{16}) to ([0-9a-f]{16})\).*/"from": "\1", "to": "\2"/p')"
[ -n "$reviewed_pair" ] || die "the refusal does not name the pair to review"
echo "{\"reviewed\": [{$reviewed_pair, \"both_versions_work\": \"adds one field\"}]}" > release-compat.json
long_job erp-blue-web-1 migration 30
erp release erp-check:migrates
check "green is live" "live: green   phase: idle   previous: blue" "$(status)"
check "the database is migrated" 1 "$(has_column check_one)"
check "the running job finished, once" "1 1" "$(job_rows migration)"
sleep 10
erp rollback
check "the old release is live on the migrated database" "live: blue   phase: idle   previous: none 1" "$(status) $(has_column check_one)"

step "The checks a deploy makes on the live slot"
# The writes fill the short queue, which a worker empties before it takes a scheduled job. On a slow
# runner that never ends, and the scheduler looks stopped.
touch "$work/no-writes"
bash -s -- /opt/app docker/docker-compose.yml "https://$SITE" 300 15 slots < "$SCRIPTS/remote/verify-site.sh"
rm "$work/no-writes"

step "What the requests saw"
touch "$work/stop"
wait
last="$(tail -n 1 "$work/written")"
for _ in $(seq 120); do
    [ "$(job_rows "$last")" != "1 1" ] || break
    sleep 2
done
for kind in login asset old-asset session file slow write background; do
    [ -s "$work/good.$kind" ] || die "no $kind sample was taken"
    [ ! -s "$work/bad.$kind" ] || die "$kind: $(wc -l < "$work/bad.$kind") of $(wc -l < "$work/good.$kind") failed"
    echo "✓ $kind: $(wc -l < "$work/good.$kind"), none failed"
done
sort "$work/written" > "$work/expected"
for kind in write start end; do
    sql "SELECT SUBSTRING_INDEX(description, ' ', -1) FROM tabToDo WHERE description REGEXP '^$kind [0-9]+\$'" | sort > "$work/stored"
    check "every $kind is stored exactly once" "" "$(diff "$work/expected" "$work/stored" | head -5)"
done
public() { http -o /dev/null -w '%{http_code}' "https://$SITE/login"; }

step "A maintenance release whose migration fails, and the database restored"
export VERIFY_TIMEOUT=120
docker exec -e MYSQL_PWD="$password" erp-check-db mysqldump -h 127.0.0.1 -u root --single-transaction "$database" > "$work/snapshot.sql"
refused "the site stays closed" "THE SITE STAYS CLOSED" maintenance erp-check:migrates-badly snapshot-1
check "nobody gets in" 503 "$(public)"
check "the database is left half migrated" 1 "$(has_column check_bad)"
refused "a repair does not open it" "THE SITE STAYS CLOSED" reconcile
refused "it is not opened on that database" "Restore it first" reopen
docker exec -e MYSQL_PWD="$password" erp-check-db mysql -h 127.0.0.1 -u root \
    -e "DROP DATABASE \`$database\`; CREATE DATABASE \`$database\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
docker exec -i -e MYSQL_PWD="$password" erp-check-db mysql -h 127.0.0.1 -u root "$database" < "$work/snapshot.sql"
erp reopen
check "the old release is open on the restored database" "live: blue   phase: idle   previous: none 200 0" "$(status) $(public) $(has_column check_bad)"
long_job erp-blue-web-1 after-restore 1

step "A maintenance release"
erp maintenance erp-check:migrates-more snapshot-2
check "green is live on the migrated database" "live: green   phase: idle   previous: none 200 1" "$(status) $(public) $(has_column check_two)"
long_job erp-green-web-1 after-maintenance 1
refused "there is no rollback" "there is no previous release" rollback
step "Switch, rollback, migration and recovery verified"
