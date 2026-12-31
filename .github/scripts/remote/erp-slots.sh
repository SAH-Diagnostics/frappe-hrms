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
#   retire-legacy        stop the old single container once nobody needs to go back to it
#   reconcile            after an interruption: one live slot, running the background services
#
# "legacy" is the single container the ERP ran in before it had slots (docker-compose.yml). It serves
# port 8000 like blue, but has its own Redis, so its jobs cannot be handed over: they are finished
# where they are. It must never be restarted while a slot is live. Its boot migrates the database and
# copies S3 over the site files.
#
# The nginx upstream file is the only record of which slot is live.
#
# Every line printed here ends up in a public Actions log. Compose, nginx and the containers can
# print host names and settings, so their output goes to a root-only file on the box instead.
set -uo pipefail

SLOT_FILES="${SLOT_FILES:-/opt/app/docker}"   # compose.slot.yml and compose.shared.yml of the release
ENV_FILE="${ENV_FILE:-/opt/app/.env}"
STATE_DIR="${STATE_DIR:-/var/lib/erp-slots}"
UPSTREAM="${UPSTREAM:-/etc/nginx/conf.d/erp-upstream.conf}"
NGINX_PID="${NGINX_PID:-/run/nginx.pid}"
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

# Two releases with the same fingerprint need no migration between them, in either direction.
same_schema() { # $1, $2 = images, or legacy
    local a b
    a="$(fingerprint "$1")" && b="$(fingerprint "$2")" && [ -n "$a" ] && [ -n "$b" ] \
        || { no "the migration fingerprint of a release could not be read"; return 1; }
    [ "$a" = "$b" ] || no "a database migration is needed between these two releases ($(diff <(echo "$a") <(echo "$b") | grep -c '^[<>]') differences), so they cannot share the database"
}

do_preflight() { # $1 = live slot, $2 = image; reports every reason, not only the first
    local bad=0 api config free disk connections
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

    if [ -n "$(image_of "$1")" ]; then
        same_schema "$(image_of "$1")" "$2" || bad=1
    else
        no "no record of the live release's image"; bad=1
    fi
    [ "$bad" = 0 ] || return 1
    say "✓ preflight passed: ${free} MB memory, ${disk} MB disk, $connections database connections free, no migration needed"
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

switch_traffic() { # $1 = slot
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

finish_first_move() { # traffic is on green
    # A reboot must not boot it again.
    quiet docker update --restart no "$LEGACY" || return 1
    # Requests that were open during the switch can still have queued a job there.
    wait_queue_empty legacy "$WORKER_TIMEOUT" && save_cache legacy && clear_cache green || return 1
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
    set_phase "rollback green legacy"
    quiet docker stop "$(box green scheduler)" || ! running "$(box green scheduler)" || return 1
    save_cache green || warn "continuing: getting the site back comes first"
    clear_cache legacy && switch_traffic legacy && finish_move_back
}

do_first_move() {
    set_phase "cutover legacy green"
    if ! { pause_legacy && wait_queue_empty legacy "$JOB_TIMEOUT" && save_cache legacy && clear_cache green && switch_traffic green; }; then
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
    [ "$2" = idle ] || load_live_slot || return 1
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

do_cutover() { # $1 = live slot, $2 = verified candidate
    set_phase "cutover $1 $2"
    if ! { stop_background "$1" release "$2" && save_cache "$1" && clear_cache "$2" && switch_traffic "$2"; }; then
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

do_reconcile() { # $1 = live slot, from nginx
    local idle phase
    idle="$(other "$1")"
    phase="$(cat "$STATE_DIR/phase" 2> /dev/null || echo idle)"
    if [ "$1" = legacy ] || [[ "$phase" = *legacy* ]]; then
        do_reconcile_legacy "$1" "$phase"
        return
    fi
    if ! running "$(box "$1" web)"; then
        quiet docker start "$(box "$1" cache)" "$(box "$1" web)"
        wait_healthy "$(box "$1" web)" || { no "$1 is live in nginx but does not start"; return 1; }
    fi
    [ "$phase" = idle ] || load_live_slot || return 1
    if [ -n "$(background_of "$idle")" ]; then
        suspend_queue && stop_background "$idle" rollback "$1" || return 1
    fi
    if [ "$phase" != idle ] && running "$(box "$idle" web)"; then
        save_cache "$idle" || warn "continuing: background work has to restart"
        clear_cache "$1" || warn "$1 may show old data for a while"
    fi
    [ "$phase" != "cutover $idle $1" ] || configure "$1"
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
        same_schema "$(image_of "$1")" legacy
        return
    fi
    [ "$target" = "$(other "$1")" ] && exists "$(box "$target" web)" || { no "there is no previous release to go back to"; return 1; }
    same_schema "$(cat "$STATE_DIR/$1/image")" "$(cat "$STATE_DIR/$target/image")" || return 1
    quiet docker start "$(box "$target" cache)" && quiet docker start "$(box "$target" web)" \
        && wait_healthy "$(box "$target" web)" || { no "the previous release does not start"; return 1; }
}

command="${1:-}"
image="${2:-}"
case "$command" in
    status | verify | cutover | rollback | reconcile | retire-legacy) ;;
    preflight | start | release) [[ "$image" =~ ^[a-z0-9][a-z0-9._/-]*:[A-Za-z0-9._-]+$ ]] || fail "usage: $0 $command <image:tag>" ;;
    *) fail "usage: $0 status|preflight|start|verify|cutover|release|rollback|reconcile|retire-legacy" ;;
esac

umask 077
mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" || fail "$STATE_DIR is not writable; run this as root"
if [ "$command" != status ]; then
    exec 9> "$STATE_DIR/lock"
    flock -n 9 || fail "another run is changing the slots"
    : > "$LOG"
fi
live="$(live_slot)" || exit 1
case "$command" in cutover | release | rollback | reconcile) [ -n "$PUBLIC_DOMAIN" ] || fail "PUBLIC_DOMAIN is required to check the public site" ;; esac
phase="$(cat "$STATE_DIR/phase" 2> /dev/null || echo idle)"
case "$command" in
    start | cutover | rollback | retire-legacy) [ "$phase" = idle ] || fail "an earlier run stopped part-way ($phase); run reconcile first" ;;
esac
candidate="$(other "$live")"
move() { if [ "$live" = legacy ]; then do_first_move; else do_cutover "$live" "$candidate"; fi; }

case "$command" in
    status)
        say "live: $live   phase: $phase   previous: $(cat "$STATE_DIR/previous" 2> /dev/null || echo none)"
        ! running "$LEGACY" || say "legacy: $LEGACY running"
        for slot in blue green; do
            say "$slot: web $(running "$(box "$slot" web)" && echo running || echo stopped), background: $(background_of "$slot" | xargs | sed 's/^$/none/')"
        done
        ;;
    preflight) do_preflight "$live" "$image" || exit 1 ;;
    start) do_start "$candidate" "$image" || exit 1 ;;
    verify) do_verify "$candidate" || exit 1 ;;
    cutover)
        exists "$(box "$candidate" web)" || fail "no release was started in $candidate"
        same_schema "$(image_of "$live")" "$(image_of "$candidate")" && do_verify "$candidate" && move || exit 1
        ;;
    release)
        do_reconcile "$live" && do_preflight "$live" "$image" || exit 1
        if ! { do_start "$candidate" "$image" && do_verify "$candidate"; }; then
            quiet compose "$candidate" stop
            fail "the new release is not healthy; $live was not touched"
        fi
        move || exit 1
        ;;
    rollback)
        start_previous "$live" || exit 1
        target="$(cat "$STATE_DIR/previous")"
        do_verify "$target" || exit 1
        if [ "$target" = legacy ]; then do_move_back; else do_rollback "$live" "$target"; fi || fail "the rollback did not finish; run reconcile"
        say "✓ rolled back: $target is live"
        ;;
    retire-legacy) do_retire_legacy "$live" || exit 1 ;;
    reconcile) do_reconcile "$live" || exit 1 ;;
esac
