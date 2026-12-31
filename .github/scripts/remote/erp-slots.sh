#!/usr/bin/env bash
#
# Move the ERP from one slot to the other without taking the site down (VC-891).
#
# Runs as root ON the box. It must outlive the SSH session that starts it: a cutover that stops
# half way leaves the site up, but possibly without background jobs until `reconcile` runs.
#
#   status               which slot is live, and what each slot runs
#   preflight <image>    everything that could stop a release; changes nothing
#   start <image>        start that release in the other slot, web only
#   verify               check the slot that is not live on its own port
#   cutover              move background work and traffic to it; undone when a step fails
#   release <image>      reconcile, preflight, start, verify, cutover
#   rollback             go back to the previous release, from its stopped containers
#   maintenance <image> <snapshot>
#                        release a version the live one cannot share the database with: the site is
#                        closed while the database is migrated, and there is no rollback
#   reopen               after `maintenance` failed and the database was restored: open the site again,
#                        on the release from before
#   retire-legacy        stop the old single container once nobody needs to go back to it
#   reconcile            after an interruption: one live slot, running the background services
#
# "legacy" is the single container the ERP ran in before it had slots (docker-compose.yml). It serves
# port 8000 like blue, but has its own Redis, so its jobs cannot be handed over: they are finished
# where they are. It must never be restarted while a slot is live. Its boot migrates the database and
# copies S3 over the site files.
#
# The nginx upstream file is the only record of which slot is live. Which migration the database last
# had is recorded in the database, so that restoring a snapshot takes that back too.
#
# Every line printed here ends up in a public Actions log. Compose, nginx and the containers can
# print host names and settings, so their output goes to a root-only file on the box instead.
set -uo pipefail

SLOT_FILES="${SLOT_FILES:-/opt/app/docker}"   # compose files and release-compat.json of the release
ENV_FILE="${ENV_FILE:-/opt/app/.env}"
STATE_DIR="${STATE_DIR:-/var/lib/erp-slots}"
UPSTREAM="${UPSTREAM:-/etc/nginx/conf.d/erp-upstream.conf}"
NGINX_PID="${NGINX_PID:-/run/nginx.pid}"
OLD_ASSETS="${OLD_ASSETS:-/var/cache/erp-old-assets}" # render-nginx-conf.sh names it too
OLD_ASSET_DAYS="${OLD_ASSET_DAYS:-14}"
MEMINFO="${MEMINFO:-/proc/meminfo}"
DOCKER_ROOT="${DOCKER_ROOT:-/var/lib/docker}"
PUBLIC_DOMAIN="${PUBLIC_DOMAIN:-}"
MIN_MEMORY_MB="${MIN_MEMORY_MB:-1200}"
MIN_DISK_MB="${MIN_DISK_MB:-4000}"
MIN_CONNECTIONS="${MIN_CONNECTIONS:-20}"
START_TIMEOUT="${START_TIMEOUT:-300}"
JOB_TIMEOUT="${JOB_TIMEOUT:-600}"       # how long a release waits for running jobs before it gives up
WORKER_TIMEOUT="${WORKER_TIMEOUT:-1560}" # above Frappe's longest queue, 1500 seconds
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-330}"   # above the vhost's proxy_read_timeout, 300 seconds
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-120}"
LEGACY_BOOT_TIMEOUT="${LEGACY_BOOT_TIMEOUT:-1500}" # the old container rebuilds itself when the server starts
MIGRATE_TIMEOUT="${MIGRATE_TIMEOUT:-1500}" # how long to wait for a migration; it is never stopped
POLL="${POLL:-5}"

BACKGROUND="scheduler files-push socketio worker"
QUEUE=erp-shared-queue-1
LEGACY=docker-frappe-1

say() { echo "$*"; }
warn() { echo "WARNING: $*" >&2; }
fail() { echo "FATAL: $*" >&2; exit 1; }
no() { echo "✗ $*" >&2; return 1; }

LOG="$STATE_DIR/last.log"
quiet() { "$@" >> "$LOG" 2>&1; }

port_of() { [ "$1" = green ] && echo 8001 || echo 8000; }
other() { [ "$1" = green ] && echo blue || echo green; }
box() { [ "$1" = legacy ] && echo "$LEGACY" || echo "erp-$1-$2-1"; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>> "$LOG")" = true ]; }
exists() { docker inspect "$1" > /dev/null 2>&1; }
background_of() { local s; for s in $BACKGROUND; do running "$(box "$1" "$s")" && echo "$s"; done; return 0; }

live_slot() {
    local ports
    [ -f "$UPSTREAM" ] || { no "$UPSTREAM does not exist; run the nginx workflow for this server first"; return 1; }
    ports="$(sed -nE 's/^[[:space:]]*server[[:space:]]+127\.0\.0\.1:([0-9]+);[[:space:]]*$/\1/p' "$UPSTREAM")"
    case "$ports" in
        8000)
            if running "$LEGACY" || { exists "$LEGACY" && ! exists "$(box blue web)"; }; then echo legacy; else echo blue; fi
            ;;
        8001) echo green ;;
        *) no "$UPSTREAM does not name exactly one slot" ;;
    esac
}

set_phase() { echo "$*" > "$STATE_DIR/phase.tmp" && mv -f "$STATE_DIR/phase.tmp" "$STATE_DIR/phase"; }

compose() { # $1 = slot, then a compose command
    local slot="$1" dir="$STATE_DIR/$1"
    shift
    SLOT="$slot" SLOT_PORT="$(port_of "$slot")" ERP_IMAGE="$(cat "$dir/image")" \
        docker compose --env-file "$dir/env" -f "$dir/compose.slot.yml" "$@"
}

task() { # $1 = slot, then a task of docker/slot_task.py; the legacy container does not carry that file
    local file=/home/frappe/release/slot_task.py input=/dev/null
    [ "$1" != legacy ] || { file=-; input="$SLOT_FILES/slot_task.py"; }
    timeout -k 10 120 docker exec -i -w /home/frappe/frappe-bench/sites "$(box "$1" web)" \
        /home/frappe/frappe-bench/env/bin/python "$file" "${@:2}" 2>> "$LOG" < "$input"
}
number() { [[ "$1" =~ ^-?[0-9]+$ ]]; }

# RQ's own switch: workers take no new job while the key exists. It expires, so a crash here cannot
# stop background work for good; every wait below renews it.
suspend_queue() { quiet docker exec "$QUEUE" redis-cli SET rq:suspended 1 EX 1800; }
resume_queue() { quiet docker exec "$QUEUE" redis-cli DEL rq:suspended; }

wait_healthy() { # $1 = container
    local waited=0
    while [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>> "$LOG")" != healthy ]; do
        [ "$waited" -lt "$START_TIMEOUT" ] || return 1
        sleep "$POLL"
        waited=$((waited + POLL))
    done
}

image_of() { [ "$1" = legacy ] && echo legacy || cat "$STATE_DIR/$1/image" 2> /dev/null; }
fingerprint() { # $1 = image, or legacy
    if [ "$1" = legacy ]; then
        timeout 120 docker exec -i "$LEGACY" python3 - /home/frappe/frappe-bench --installed 2>> "$LOG" < "$SLOT_FILES/release_fingerprint.py"
        return
    fi
    timeout 120 docker run --rm --network none --entrypoint cat "$1" /home/frappe/release-fingerprint.txt 2>> "$LOG"
}

# Two releases with the same schema id need no migration between them, in either direction.
schema_id() { # $1 = image, or legacy
    local text
    text="$(fingerprint "$1")" && [ -n "$text" ] || { no "the migration fingerprint of a release could not be read"; return 1; }
    sha256sum <<< "$text" | cut -c1-16
}
database_schema() { # $1 = live slot
    local id=none
    # The old container migrates at boot and records nothing.
    if [ "$1" != legacy ]; then
        id="$(task "$1" schema)" && [ -n "$id" ] || { no "the database could not be asked for its last migration"; return 1; }
    fi
    if [ "$id" = none ]; then schema_id "$(image_of "$1")"; else echo "$id"; fi
}
reviewed() { python3 "$SLOT_FILES/release_compat.py" "$SLOT_FILES/release-compat.json" "$1" "$2" 2>> "$LOG"; }
# A release can run on a newer database than its own when that pair was reviewed.
runs_on() { [ "$1" = "$2" ] || reviewed "$1" "$2" > /dev/null; } # $1 = schema of a release, $2 = of the database

# Sets MIGRATION: none, reviewed (both releases work after it) or blocked.
MIGRATION=blocked
FROM_TO=""
REHEARSAL=""
find_migration() { # $1 = live slot, $2 = image, or legacy
    local database old new
    new="$(schema_id "$2")" && old="$(schema_id "$(image_of "$1")")" && database="$(database_schema "$1")" || return 1
    FROM_TO="from $database to $new"
    if runs_on "$new" "$database"; then
        MIGRATION=none
    elif [ "$1" != legacy ] && runs_on "$old" "$new" && REHEARSAL="$(reviewed "$database" "$new")"; then
        MIGRATION=reviewed
    else
        MIGRATION=blocked
    fi
}
may_share_database() { # $1 = live slot, $2 = image, or legacy
    find_migration "$1" "$2" || return 1
    [ "$MIGRATION" = blocked ] || return 0
    no "a database migration is needed ($FROM_TO) that the live release was not shown to work with. Either add a reviewed entry to docker/release-compat.json, or release in a maintenance window with release_mode maintenance"
}

do_preflight() { # $1 = live slot, $2 = image, $3 = release|maintenance|closed; reports every reason, not only the first
    local bad=0 api config free disk connections migration
    if [ "$1" != legacy ] && running "$LEGACY"; then
        no "$LEGACY still runs, kept for going back to it; run retire-legacy before the next release"; bad=1
    fi
    running "$(box "$1" web)" || { no "$1 is live in nginx but its web container is not running"; bad=1; }
    docker image inspect "$2" > /dev/null 2>&1 || { no "the release image is not on this server"; bad=1; }

    api="$(docker version --format '{{.Server.APIVersion}}' 2>> "$LOG")"
    [ -n "$api" ] && [ "$(printf '1.45\n%s\n' "$api" | sort -V | head -1)" = 1.45 ] || { no "Docker API ${api:-unknown} is older than 1.45"; bad=1; }

    config="$(nginx -T 2>> "$LOG")"
    awk '$1 == "proxy_pass" { if ($2 == "http://erp_active;") n++; else bad = 1 } END { exit !(n && !bad) }' <<< "$config" \
        || { no "nginx does not send all traffic to erp_active, so a switch would do nothing; run the nginx workflow first"; bad=1; }

    free="$(awk '/^MemAvailable:/ { print int($2 / 1024) }' "$MEMINFO")"
    [ "${free:-0}" -ge "$MIN_MEMORY_MB" ] || { no "${free:-0} MB of memory available, $MIN_MEMORY_MB needed to run two slots"; bad=1; }
    disk="$(df -Pm "$DOCKER_ROOT" 2>> "$LOG" | awk 'NR == 2 { print $4 }')"
    [ "${disk:-0}" -ge "$MIN_DISK_MB" ] || { no "${disk:-0} MB of disk free, $MIN_DISK_MB needed"; bad=1; }
    connections="$(task "$1" free-connections)"
    number "$connections" && [ "$connections" -ge "$MIN_CONNECTIONS" ] || { no "${connections:-unknown} free database connections, $MIN_CONNECTIONS needed"; bad=1; }

    if [ -z "$(image_of "$1")" ]; then
        no "no record of the live release's image"; bad=1
    elif [ "$3" = release ]; then
        may_share_database "$1" "$2" || bad=1
    elif [ "$3" = maintenance ]; then
        find_migration "$1" "$2" || bad=1
        [ "$MIGRATION" != none ] || { no "this release needs no migration, so there is no reason to close the site; release it normally"; bad=1; }
    fi
    [ "$bad" = 0 ] || return 1
    case "$3 $MIGRATION" in
        "release none") migration="no migration needed" ;;
        "release reviewed") migration="reviewed migration $FROM_TO (rehearsal: $REHEARSAL)" ;;
        *) migration="the site is closed for the migration${FROM_TO:+ $FROM_TO}" ;;
    esac
    say "✓ preflight passed: ${free} MB memory, ${disk} MB disk, $connections database connections free, $migration"
}

do_start() { # $1 = slot, $2 = image
    local dir="$STATE_DIR/$1" service
    for service in $BACKGROUND; do
        ! running "$(box "$1" "$service")" || { no "$1 already runs its $service; run reconcile first"; return 1; }
    done
    if [ -f "$dir/image" ]; then
        quiet compose "$1" --profile '*' down || { no "the old containers of $1 could not be removed"; return 1; }
    fi
    rm -f "$STATE_DIR/previous"
    install -d -m 700 "$dir" && install -m 600 "$ENV_FILE" "$dir/env" \
        && install -m 600 "$SLOT_FILES/compose.slot.yml" "$dir/compose.slot.yml" && echo "$2" > "$dir/image" || return 1
    quiet docker compose --env-file "$dir/env" -f "$SLOT_FILES/compose.shared.yml" up -d --no-recreate --wait || { no "the shared queue is not running"; return 1; }
    quiet compose "$1" up -d --wait --wait-timeout "$START_TIMEOUT" || { no "$1 did not become healthy"; return 1; }
    say "✓ $1 is up, web only"
}

http() { curl -sS -o /dev/null -w '%{http_code}' --max-time 20 "$@" 2>> "$LOG" || true; }

do_verify() { # $1 = slot
    local url asset state
    url="http://127.0.0.1:$(port_of "$1")"
    [ "$(http "$url/login")" = 200 ] || { no "$1: the login page does not answer"; return 1; }
    asset="$(curl -sS --max-time 20 "$url/login" 2>> "$LOG" | grep -oE '/assets/[^"]+\.bundle\.[A-Z0-9]+\.css' | sed -n 1p)"
    [ -n "$asset" ] && [ "$(http "$url$asset")" = 200 ] || { no "$1: a built asset of the login page does not answer"; return 1; }
    [ "$(http -X POST "$url/api/v2/method/ping")" = 200 ] && [ "$(http -X POST "$url/api/v2/mcp")" = 404 ] \
        || { no "$1: the MCP endpoint is not shown to be off"; return 1; }
    state="$(task "$1" files)"
    [[ "$state" =~ ^public:(ok|none)\ private:(ok|none)$ ]] || { no "$1: uploaded files or the database cannot be read (state: ${state:-unreachable})"; return 1; }
    say "✓ $1 answers on its own port: login, assets, database, files ($state), MCP off"
}

reload_nginx() {
    local master="" old="" pid waited=0
    master="$(cat "$NGINX_PID" 2>> "$LOG")"
    [ -n "$master" ] && old="$(pgrep -P "$master")"
    quiet nginx -t && quiet systemctl reload nginx || return 1
    # A reload leaves the old workers finishing the requests they already have.
    for pid in $old; do
        while kill -0 "$pid" 2> /dev/null; do
            [ "$waited" -lt "$DRAIN_TIMEOUT" ] || { warn "some old requests were still open after ${DRAIN_TIMEOUT}s"; return 0; }
            sleep "$POLL"
            waited=$((waited + POLL))
        done
    done
}

# A browser tab opened before a switch still asks for the built files of its release. nginx looks here
# when the live slot does not have one. Only files with a hash in their name: the others exist in
# every release, and an old copy must not stand in for one.
keep_assets() { # $1 = slot that is about to stop serving
    # shellcheck disable=SC2016
    install -d -m 755 "$OLD_ASSETS" \
        && timeout -k 10 120 docker exec -w /home/frappe/frappe-bench/sites "$(box "$1" web)" bash -c 'set -o pipefail
            find -L assets/*/dist -type f -name "*.bundle.*" ! -name "*.map" -print0 | tar --null -T - -chf -' 2>> "$LOG" \
        | tar -C "$OLD_ASSETS" --no-same-owner -xmf - 2>> "$LOG" && chmod -R u=rwX,go=rX "$OLD_ASSETS" \
        || warn "the built files of $1 were not kept; a browser tab that is already open may need a reload"
    find "$OLD_ASSETS" -type f -mtime +"$OLD_ASSET_DAYS" -delete 2>> "$LOG"
}

switch_traffic() { # $1 = slot
    keep_assets "$(live_slot)"
    cp -p "$UPSTREAM" "$STATE_DIR/upstream.before" || return 1
    printf 'upstream erp_active {\n    server 127.0.0.1:%s;\n}\n' "$(port_of "$1")" > "$UPSTREAM.new" \
        && chmod 644 "$UPSTREAM.new" && mv -f "$UPSTREAM.new" "$UPSTREAM" || return 1
    if ! reload_nginx; then
        cp -p "$STATE_DIR/upstream.before" "$UPSTREAM.new" && mv -f "$UPSTREAM.new" "$UPSTREAM"
        quiet nginx -t && quiet systemctl reload nginx
        no "nginx refused the change; the previous one is back in place"
        return 1
    fi
    say "✓ requests go to $1"
}

# A run that died between writing the upstream file and the reload left nginx on the other side.
load_live_slot() { reload_nginx || no "nginx refuses its configuration; nothing was changed"; }

# $3 is a slot whose web server can be asked about the shared queue: not the one that may be broken.
stop_background() { # $1 = slot, $2 = release|rollback, $3 = slot to ask
    local waited=0 jobs
    # The scheduler first: its lock is inside the container, so it cannot see another slot's.
    quiet docker stop "$(box "$1" scheduler)" || ! running "$(box "$1" scheduler)" || return 1
    suspend_queue || return 1
    while jobs="$(task "$3" running-jobs)"; [ "$jobs" != 0 ]; do
        if [ "$waited" -ge "$JOB_TIMEOUT" ]; then
            [ "$2" = rollback ] && break
            no "background jobs were still running after ${JOB_TIMEOUT}s (count: ${jobs:-unknown}); none was stopped"
            return 1
        fi
        sleep "$POLL"
        waited=$((waited + POLL))
        suspend_queue || return 1
    done
    # One SIGTERM lets a worker finish the job it has; a second would kill that job. A worker that was
    # already waiting on the queue can still have taken one, hence the timeout.
    if running "$(box "$1" worker)"; then
        quiet docker stop -t "$WORKER_TIMEOUT" "$(box "$1" worker)" || return 1
    fi
    quiet docker stop "$(box "$1" files-push)" "$(box "$1" socketio)"
    [ -z "$(background_of "$1")" ] || { no "$1 still runs: $(background_of "$1" | xargs)"; return 1; }
    say "✓ $1 has stopped its background services; no job was cut short"
}

start_background() { # $1 = slot
    local service boxes=""
    [ -z "$(background_of "$(other "$1")")" ] || { no "$(other "$1") still runs background services"; return 1; }
    for service in $BACKGROUND; do exists "$(box "$1" "$service")" && boxes="$boxes $(box "$1" "$service")"; done
    if [ "$(wc -w <<< "$boxes")" -eq "$(wc -w <<< "$BACKGROUND")" ]; then
        # shellcheck disable=SC2086
        quiet docker start $boxes || return 1
    else
        quiet compose "$1" --profile background up -d --no-recreate --wait --wait-timeout "$START_TIMEOUT" || return 1
    fi
    resume_queue || return 1
    say "✓ $1 runs the background services"
}

verify_live() { # $1 = slot
    local waited=0 state workers
    while :; do
        state=""
        [ "$(http --resolve "$PUBLIC_DOMAIN:443:127.0.0.1" "https://$PUBLIC_DOMAIN/login")" = 200 ] || state="the public login page does not answer"
        [ "$(background_of "$1" | wc -l)" -eq "$(wc -w <<< "$BACKGROUND")" ] || state="a background service is not running"
        # shellcheck disable=SC2046
        workers="$(task "$1" workers $(docker inspect -f '{{.Config.Hostname}} {{.State.StartedAt}}' "$(box "$1" worker)" 2>> "$LOG"))"
        [ "$workers" = 1 ] || state="its worker is not on the queue (count: ${workers:-unknown})"
        [ -n "$state" ] || break
        [ "$waited" -lt "$VERIFY_TIMEOUT" ] || { no "$1 is live but $state"; return 1; }
        sleep "$POLL"
        waited=$((waited + POLL))
    done
    say "✓ $1 is live: the public login page answers and its worker is on the queue"
}

save_cache() { [ "$(task "$1" save-cache)" = saved ] || no "$1: data held only in its cache could not be saved"; }
clear_cache() { [ "$(task "$1" clear-cache)" = cleared ] || no "$1: its cache could not be cleared"; }

retire() { # $1 = slot; stopped, not removed: after a release these containers are the rollback
    quiet docker stop "$(box "$1" web)" && quiet docker stop "$(box "$1" cache)" || warn "$1 could not be stopped"
}

migrating() { running "$(box "$1" migrate)"; }

# Waits for the migration container of a slot. Its exit status is still there after this script was
# killed. Returns 2 while it runs: nothing may start or stop beside it, and killing it is worse.
finish_migration() { # $1 = slot whose release migrates
    local result
    timeout "$MIGRATE_TIMEOUT" docker wait "$(box "$1" migrate)" > /dev/null 2>> "$LOG"
    ! migrating "$1" || { no "the migration still runs after ${MIGRATE_TIMEOUT}s; it was not stopped. Run reconcile when it has ended"; return 2; }
    result="$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$(box "$1" migrate)" 2>> "$LOG")"
    [ "$result" = "exited 0" ] || { no "the database migration did not complete (${result:-never started}); its output is in the journal of the server"; return 1; }
    [ "$(task "$1" record-schema "$(schema_id "$(image_of "$1")")")" = recorded ] || { no "the finished migration could not be recorded"; return 1; }
    say "✓ the database is migrated"
}

migrate() { # $1 = slot whose release migrates
    local id
    id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
    # On the server first: reopen refuses a database that holds any id of this list.
    echo "$id" >> "$STATE_DIR/migrations" && [ "$(task "$1" record-migration "$id")" = recorded ] || { no "the migration could not be recorded, so it was not started"; return 1; }
    quiet compose "$1" --profile migrate up -d --no-deps --force-recreate migrate || { no "the migration could not be started"; return 1; }
    finish_migration "$1"
}

# With the live release still answering, on the database of the new one.
migrate_live() { # $1 = live slot, $2 = slot whose release migrates
    migrate "$2" || return
    save_cache "$1" && clear_cache "$1" && do_verify "$2"
}

configure() { quiet compose "$1" --profile configure run --rm -T configure || warn "a release setting was not applied; see $LOG on the server"; }

# Waits until a queue has nothing queued and nothing running.
wait_queue_empty() { # $1 = slot, $2 = seconds
    local waited=0 silent=0 jobs
    while :; do
        jobs="$(task "$1" pending-jobs)"
        [ "$jobs" != 0 ] || return 0
        if number "$jobs"; then silent=0; else silent=$((silent + 1)); fi
        [ "$silent" -lt 3 ] || { no "$1: its queue cannot be read"; return 1; }
        [ "$waited" -lt "$2" ] || { no "$1: background jobs were still waiting or running after ${2}s (count: ${jobs:-unknown}); none was stopped"; return 1; }
        sleep "$POLL"
        waited=$((waited + POLL))
    done
}

pause_legacy() {
    [ "$(task legacy pause-scheduler)" = paused ] || { no "the scheduler of $LEGACY could not be paused"; return 1; }
    quiet docker exec -u root "$LEGACY" service cron stop || warn "the file backup of $LEGACY was not stopped; it may copy files to S3 once more"
}
resume_legacy() {
    quiet docker update --restart unless-stopped "$LEGACY" || return 1
    [ "$(task legacy resume-scheduler)" = resumed ] || { no "the scheduler of $LEGACY could not be started again"; return 1; }
    quiet docker exec -u root "$LEGACY" service cron start || warn "the file backup of $LEGACY did not start again"
    say "✓ $LEGACY does the background work again"
}

# Stopped by a reboot in the middle of a move. Its restart policy is off by then, and it must stay
# off: its boot would migrate the database and copy S3 over the site files.
legacy_lost() { ! running "$LEGACY" && [ "$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$LEGACY" 2>> "$LOG")" != unless-stopped ]; }

# Whichever way the move was going, green is the only side that can still serve.
finish_without_legacy() { # $1 = live slot
    warn "$LEGACY stopped during the move and must not be started again, so green takes over. Jobs it had not run yet will not run"
    set_phase "cutover legacy green"
    quiet docker start "$(box green cache)" "$(box green web)"
    wait_healthy "$(box green web)" || { no "green does not start"; return 1; }
    clear_cache green || return 1
    [ "$1" = green ] || switch_traffic green || return 1
    [ "$(task green record-schema "$(schema_id "$(image_of green)")")" = recorded ] || return 1
    configure green
    start_background green && verify_live green || return 1
    rm -f "$STATE_DIR/previous"
    set_phase idle
    say "✓ green is live and runs the background services; there is no way back to $LEGACY"
}

finish_first_move() { # traffic is on green
    # Requests that were open during the switch can still have queued a job there.
    wait_queue_empty legacy "$WORKER_TIMEOUT" && save_cache legacy && clear_cache green || return 1
    [ "$(task green record-schema "$(schema_id "$(image_of green)")")" = recorded ] || return 1
    configure green
    start_background green && verify_live green || return 1
    echo legacy > "$STATE_DIR/previous"
    set_phase idle
    say "✓ first move done: green is live, $LEGACY keeps running without work for going back to it"
}

finish_move_back() { # traffic is on the legacy container
    # The two do not share a queue, so green finishes its own before it stops.
    resume_queue || return 1
    if running "$(box green worker)"; then
        wait_queue_empty green "$WORKER_TIMEOUT" || warn "jobs may be left in the slots' queue; they run when a slot is live again"
    elif [ "$(task green pending-jobs)" != 0 ]; then
        warn "jobs are left in the slots' queue; they run when a slot is live again"
    fi
    stop_background green rollback green && resume_queue || return 1
    save_cache green || warn "continuing: getting the background work back comes first"
    clear_cache legacy || warn "legacy may show old data for a while"
    resume_legacy || return 1
    [ "$(http --resolve "$PUBLIC_DOMAIN:443:127.0.0.1" "https://$PUBLIC_DOMAIN/login")" = 200 ] || { no "the public login page does not answer"; return 1; }
    retire green
    rm -f "$STATE_DIR/previous"
    set_phase idle
}

do_move_back() {
    running "$LEGACY" || { no "$LEGACY has stopped, so there is nothing to go back to; run reconcile"; return 1; }
    set_phase "rollback green legacy"
    quiet docker stop "$(box green scheduler)" || ! running "$(box green scheduler)" || return 1
    save_cache green || warn "continuing: getting the site back comes first"
    clear_cache legacy && switch_traffic legacy && finish_move_back
}

do_first_move() {
    set_phase "cutover legacy green"
    if ! { pause_legacy && wait_queue_empty legacy "$JOB_TIMEOUT" && save_cache legacy && clear_cache green \
        && quiet docker update --restart no "$LEGACY" && switch_traffic green; }; then
        if resume_legacy; then
            retire green
            set_phase idle
            no "the move was abandoned; $LEGACY is still live and does all the work"
        else
            no "the move was abandoned and $LEGACY is live, but its scheduler did not restart; run reconcile"
        fi
        return 1
    fi
    if finish_first_move; then return 0; fi
    warn "the move failed after the switch; going back to $LEGACY"
    if do_move_back; then no "the move was undone; $LEGACY is live"; else no "going back did not finish; run reconcile"; fi
    return 1
}

do_reconcile_legacy() { # $1 = live, $2 = phase; the legacy container is on one side of the unfinished run
    local waited=0
    [ "$2" = idle ] || load_live_slot || return 1
    if [ "$2" != idle ] && legacy_lost; then finish_without_legacy "$1"; return; fi
    if [ "$1" = legacy ] && [ "$2" != idle ]; then
        until [ "$(http http://127.0.0.1:8000/login)" = 200 ]; do
            [ "$waited" -lt "$LEGACY_BOOT_TIMEOUT" ] || { no "$LEGACY does not answer"; return 1; }
            sleep "$POLL"
            waited=$((waited + POLL))
        done
    fi
    case "$1 $2" in
        "green cutover legacy green") finish_first_move ;;
        "legacy rollback green legacy") finish_move_back ;;
        "green rollback green legacy")
            start_background green || return 1
            set_phase idle
            say "✓ green is live and runs the background services; $LEGACY is still there to go back to"
            ;;
        legacy\ *)
            running "$LEGACY" || { no "$LEGACY is live in nginx but does not run"; return 1; }
            [ "$2" = idle ] || resume_legacy || return 1
            [ "$2" = idle ] || retire green
            rm -f "$STATE_DIR/previous"
            set_phase idle
            say "✓ $LEGACY is live and does the background work"
            ;;
    esac
}

do_retire_legacy() { # $1 = live slot
    [ "$1" != legacy ] || { no "$LEGACY is live"; return 1; }
    exists "$LEGACY" || { no "there is no $LEGACY on this server"; return 1; }
    if running "$LEGACY"; then
        wait_queue_empty legacy 0 && save_cache legacy && quiet docker stop "$LEGACY" || return 1
    fi
    for service in redis mariadb; do ! running "docker-$service-1" || quiet docker stop "docker-$service-1" || return 1; done
    rm -f "$STATE_DIR/previous"
    say "✓ $LEGACY is stopped; the next release can use its port"
}

do_rollback() { # $1 = slot to leave, $2 = slot to return to, already verified
    set_phase "rollback $1 $2"
    suspend_queue || return 1
    save_cache "$1" || warn "continuing: getting the site back comes first"
    clear_cache "$2" || return 1
    # Traffic first: the release being left may be what is broken. The queue is suspended meanwhile.
    switch_traffic "$2" || return 1
    save_cache "$1" || true
    clear_cache "$2" || true
    stop_background "$1" rollback "$2" || return 1
    start_background "$2" || return 1
    verify_live "$2" || return 1
    retire "$1"
    # The release just left is not one to go back to.
    rm -f "$STATE_DIR/previous"
    set_phase idle
}

do_cutover() { # $1 = live slot, $2 = verified candidate, $3 = none|reviewed: the migration in between
    set_phase "cutover $1 $2"
    if ! { stop_background "$1" release "$2" && save_cache "$1" && { [ "$3" = none ] || migrate_live "$1" "$2"; } \
        && clear_cache "$2" && switch_traffic "$2"; }; then
        if [ "$3" != none ]; then
            ! migrating "$2" || { no "$1 is live, without background work until the migration has ended and reconcile has run"; return 1; }
            # The database can be partly migrated, and the live release remembers how it was.
            save_cache "$1" && clear_cache "$1" || warn "$1 may show old data for a while"
        fi
        if start_background "$1"; then
            retire "$2"
            set_phase idle
            no "the release was abandoned; $1 is still live and does all the work"
        else
            no "the release was abandoned and $1 is live, but its background services did not restart; run reconcile"
        fi
        return 1
    fi
    # Requests that were open during the switch wrote to the old cache, and changed data behind the new one.
    if save_cache "$1" && clear_cache "$2"; then
        configure "$2"
        if start_background "$2" && verify_live "$2"; then
            retire "$1"
            echo "$1" > "$STATE_DIR/previous"
            set_phase idle
            say "✓ released: $2 is live, $1 is kept for rollback"
            return 0
        fi
    fi
    warn "the release failed after the switch; going back to $1"
    if do_rollback "$2" "$1"; then
        no "the release was rolled back; $1 is live"
    else
        no "the automatic rollback did not finish; run reconcile"
    fi
    return 1
}

# A maintenance release. The phase says what the database is:
#   maintenance   as it was, so the old release can be opened again
#   migrating     unknown: the site stays closed until a migration completes or a snapshot is restored
#   opening       migrated: only the new release can be opened
site_answers() { [ "$(http --resolve "$PUBLIC_DOMAIN:443:127.0.0.1" "https://$PUBLIC_DOMAIN/login")" = "$1" ]; }

close_site() { # $1 = live slot
    local waited=0
    [ "$(task "$1" close-site)" = closed ] || { no "the site could not be closed"; return 1; }
    # Frappe reads the setting again after a minute.
    until site_answers 503; do
        [ "$waited" -lt "$VERIFY_TIMEOUT" ] || { no "the site still answers"; return 1; }
        sleep "$POLL"
        waited=$((waited + POLL))
    done
    # Requests from before that moment can still write. A reload waits for them.
    reload_nginx || return 1
    date -u +%FT%TZ > "$STATE_DIR/closed-at" || return 1
    say "✓ the site is closed, and nothing has written to the database since $(cat "$STATE_DIR/closed-at")"
}

open_old() { # $1 = live slot, $2 = the other; the database is as it was
    set_phase "maintenance $1 $2"
    clear_cache "$1" && [ "$(task "$1" open-site)" = opened ] && start_background "$1" && verify_live "$1" || return 1
    retire "$2"
    rm -f "$STATE_DIR/previous" "$STATE_DIR/migrations" "$STATE_DIR/snapshot" "$STATE_DIR/closed-at"
    set_phase idle
}

stays_closed() {
    no "THE SITE STAYS CLOSED. Either run release_mode maintenance again with a release that corrects this, or restore the database and run release_mode reopen"
    no "To lose nothing, restore to a point in time: $(cat "$STATE_DIR/closed-at" 2> /dev/null), when the site had closed. Snapshot $(cat "$STATE_DIR/snapshot" 2> /dev/null) is older: restoring it loses what was saved between the two"
}

open_new() { # $1 = live slot, closed; $2 = slot whose release migrated the database
    set_phase "opening $1 $2"
    clear_cache "$2" && do_verify "$2" && switch_traffic "$2" || { stays_closed; return 1; }
    configure "$2"
    start_background "$2" || { no "$2 is live, but its background services did not start; run reconcile"; return 1; }
    retire "$1"
    rm -f "$STATE_DIR/previous" "$STATE_DIR/migrations" "$STATE_DIR/snapshot" "$STATE_DIR/closed-at"
    set_phase idle
    verify_live "$2" || { no "there is no way back to $1: release a correction"; return 1; }
    say "✓ released after maintenance: $2 is live; $1 cannot run on this database, so there is no rollback"
}

migrate_closed() { # $1 = live slot, closed; $2 = slot whose release migrates
    set_phase "migrating $1 $2"
    migrate "$2" || { migrating "$2" || stays_closed; return 1; }
    open_new "$1" "$2"
}

do_maintenance() { # $1 = live slot, $2 = verified candidate
    rm -f "$STATE_DIR/migrations"
    set_phase "maintenance $1 $2"
    if ! { stop_background "$1" release "$2" && close_site "$1" && save_cache "$1"; }; then
        if open_old "$1" "$2"; then no "the release was abandoned before the migration; $1 is live and does all the work"; else no "$1 could not be opened again; run reconcile"; fi
        return 1
    fi
    migrate_closed "$1" "$2"
}

do_reconcile_maintenance() { # $1 = live slot, $2 = the other, $3 = phase
    local result=0
    load_live_slot || return 1
    # At boot they can still be starting. The closed one answers 503, so its health says nothing.
    quiet docker start "$(box "$1" cache)" "$(box "$1" web)" "$(box "$2" cache)" "$(box "$2" web)"
    ! running "$(box "$2" web)" || wait_healthy "$(box "$2" web)" || warn "$2 is not healthy"
    case "$3" in
        maintenance\ *) open_old "$1" "$2" && say "✓ $1 is open again; the database was not migrated" ;;
        opening\ *) open_new "$1" "$2" ;;
        migrating\ *)
            finish_migration "$2" || result=$?
            case "$result" in
                0) open_new "$1" "$2" ;;
                1) stays_closed ;;
                *) return 1 ;;
            esac
            ;;
    esac
}

do_reopen() { # $1 = live slot, $2 = the other
    local id
    ! migrating "$2" || { no "the migration still runs"; return 1; }
    id="$(task "$1" last-migration)"
    [ -n "$id" ] || { no "the database does not answer"; return 1; }
    ! grep -qsxF -- "$id" "$STATE_DIR/migrations" || { no "the database still holds the migration that failed. Restore it first: $1 cannot run on it"; return 1; }
    open_old "$1" "$2" && say "✓ $1 is open again on the restored database"
}

do_reconcile() { # $1 = live slot, from nginx
    local idle phase
    idle="$(other "$1")"
    phase="$(cat "$STATE_DIR/phase" 2> /dev/null || echo idle)"
    if [ "$1" = legacy ] || [[ "$phase" = *legacy* ]]; then
        do_reconcile_legacy "$1" "$phase"
        return
    fi
    case "$phase" in
        "maintenance $1 "* | "migrating $1 "* | "opening $1 "*) do_reconcile_maintenance "$1" "$idle" "$phase"; return ;;
    esac
    if ! running "$(box "$1" web)"; then
        quiet docker start "$(box "$1" cache)" "$(box "$1" web)"
        wait_healthy "$(box "$1" web)" || { no "$1 is live in nginx but does not start"; return 1; }
    fi
    if [ "$phase" = "cutover $1 $idle" ] && exists "$(box "$idle" migrate)"; then
        finish_migration "$idle" || [ $? != 2 ] || return 1
        save_cache "$1" && clear_cache "$1" || warn "$1 may show old data for a while"
    fi
    [ "$phase" = idle ] || load_live_slot || return 1
    if [ -n "$(background_of "$idle")" ]; then
        suspend_queue && stop_background "$idle" rollback "$1" || return 1
    fi
    if [ "$phase" != idle ] && running "$(box "$idle" web)"; then
        save_cache "$idle" || warn "continuing: background work has to restart"
        clear_cache "$1" || warn "$1 may show old data for a while"
    fi
    case "$phase" in "cutover $idle $1" | "opening $idle $1") configure "$1" ;; esac
    if [ "$(background_of "$1" | wc -l)" -ne "$(wc -w <<< "$BACKGROUND")" ]; then
        start_background "$1" || return 1
    else
        resume_queue || return 1
    fi
    if [ "$phase" != idle ] && exists "$(box "$idle" web)"; then
        retire "$idle"
        case "$phase" in
            "cutover $idle $1") echo "$idle" > "$STATE_DIR/previous" ;;
            "rollback $1 $idle") ;;
            *) rm -f "$STATE_DIR/previous" ;;
        esac
    fi
    set_phase idle
    say "✓ $1 is live and runs the background services (last run ended in: $phase)"
}

start_previous() { # $1 = live slot
    local target
    target="$(cat "$STATE_DIR/previous" 2> /dev/null)"
    if [ "$target" = legacy ]; then
        running "$LEGACY" || { no "$LEGACY has stopped. Starting it again is not a rollback: it would migrate the database and copy S3 over the site files"; return 1; }
        may_share_database "$1" legacy && [ "$MIGRATION" = none ]
        return
    fi
    [ "$target" = "$(other "$1")" ] && exists "$(box "$target" web)" || { no "there is no previous release to go back to"; return 1; }
    find_migration "$1" "$(image_of "$target")" || return 1
    [ "$MIGRATION" = none ] || { no "the database was migrated since, and the previous release was not shown to work on it"; return 1; }
    quiet docker start "$(box "$target" cache)" && quiet docker start "$(box "$target" web)" \
        && wait_healthy "$(box "$target" web)" || { no "the previous release does not start"; return 1; }
}

command="${1:-}"
image="${2:-}"
snapshot="${3:-}"
case "$command" in
    status | verify | cutover | rollback | reconcile | retire-legacy | reopen) ;;
    maintenance)
        [[ "$image" =~ ^[a-z0-9][a-z0-9._/-]*:[A-Za-z0-9._-]+$ && "$snapshot" =~ ^[A-Za-z][A-Za-z0-9:-]{0,254}$ ]] \
            || fail "usage: $0 maintenance <image:tag> <id of a database snapshot made just before>"
        ;;
    preflight | start | release) [[ "$image" =~ ^[a-z0-9][a-z0-9._/-]*:[A-Za-z0-9._-]+$ ]] || fail "usage: $0 $command <image:tag>" ;;
    *) fail "usage: $0 status|preflight|start|verify|cutover|release|rollback|maintenance|reopen|reconcile|retire-legacy" ;;
esac

umask 077
mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" || fail "$STATE_DIR is not writable; run this as root"
if [ "$command" != status ]; then
    exec 9> "$STATE_DIR/lock"
    flock -n 9 || fail "another run is changing the slots"
    : > "$LOG"
fi
live="$(live_slot)" || exit 1
case "$command" in cutover | release | rollback | maintenance | reopen | reconcile) [ -n "$PUBLIC_DOMAIN" ] || fail "PUBLIC_DOMAIN is required to check the public site" ;; esac
phase="$(cat "$STATE_DIR/phase" 2> /dev/null || echo idle)"
case "$command" in
    start | cutover | rollback | retire-legacy) [ "$phase" = idle ] || fail "an earlier run stopped part-way ($phase); run reconcile first" ;;
esac
candidate="$(other "$live")"
move() { if [ "$live" = legacy ]; then do_first_move; else do_cutover "$live" "$candidate" "$MIGRATION"; fi; }
repair() {
    do_reconcile "$live" || return 1
    [ "$(live_slot)" = "$live" ] || no "the earlier maintenance release has been completed instead of this one; start this one again"
}

case "$command" in
    status)
        say "live: $live   phase: $phase   previous: $(cat "$STATE_DIR/previous" 2> /dev/null || echo none)"
        ! running "$LEGACY" || say "legacy: $LEGACY running"
        for slot in blue green; do
            say "$slot: web $(running "$(box "$slot" web)" && echo running || echo stopped), background: $(background_of "$slot" | xargs | sed 's/^$/none/')"
        done
        ;;
    preflight) do_preflight "$live" "$image" release || exit 1 ;;
    start) do_start "$candidate" "$image" || exit 1 ;;
    verify) do_verify "$candidate" || exit 1 ;;
    cutover)
        exists "$(box "$candidate" web)" || fail "no release was started in $candidate"
        may_share_database "$live" "$(image_of "$candidate")" && do_verify "$candidate" && move || exit 1
        ;;
    release)
        repair && do_preflight "$live" "$image" release || exit 1
        if ! { do_start "$candidate" "$image" && do_verify "$candidate"; }; then
            quiet compose "$candidate" stop
            fail "the new release is not healthy; $live was not touched"
        fi
        move || exit 1
        ;;
    rollback)
        target="$(cat "$STATE_DIR/previous" 2> /dev/null)"
        if ! { start_previous "$live" && do_verify "$target"; }; then
            [ "$target" != "$candidate" ] || quiet compose "$candidate" stop
            exit 1
        fi
        if [ "$target" = legacy ]; then do_move_back; else do_rollback "$live" "$target"; fi || fail "the rollback did not finish; run reconcile"
        say "✓ rolled back: $target is live"
        ;;
    maintenance)
        [ "$live" != legacy ] || fail "the first move cannot carry a migration; release this version in place first"
        case "$phase" in
            "migrating $live "* | "opening $live "*)
                ! migrating "$candidate" || fail "the migration of the earlier run is still going; run reconcile when it has ended"
                quiet compose "$candidate" --profile '*' stop
                # A snapshot made since then holds the failed migration, so it is not one to go back to.
                say "the snapshot to go back to is still the first one: $(cat "$STATE_DIR/snapshot")"
                set_phase "migrating $live $candidate"
                # Not verified first: the new release may not work on a half migrated database.
                do_preflight "$live" "$image" closed && do_start "$candidate" "$image" || { stays_closed; exit 1; }
                migrate_closed "$live" "$candidate" || exit 1
                ;;
            *)
                repair && do_preflight "$live" "$image" maintenance || exit 1
                if ! { do_start "$candidate" "$image" && do_verify "$candidate"; }; then
                    quiet compose "$candidate" stop
                    fail "the new release is not healthy; $live was not touched"
                fi
                echo "$snapshot" > "$STATE_DIR/snapshot"
                do_maintenance "$live" "$candidate" || exit 1
                ;;
        esac
        ;;
    reopen)
        case "$phase" in "migrating $live "* | "opening $live "*) ;; *) fail "the site is not closed by an unfinished maintenance release" ;; esac
        do_reopen "$live" "$candidate" || exit 1
        ;;
    retire-legacy) do_retire_legacy "$live" || exit 1 ;;
    reconcile) do_reconcile "$live" || exit 1 ;;
esac
