#!/usr/bin/env bash
# Tests for .github/scripts/remote/erp-slots.sh: which steps run, in which order, and what is left
# after a failure or an interruption. Docker, nginx and curl are stubs that keep state, so a step
# that is only logged but has no effect fails here. Three rules are watched on every call:
#   TWO-BACKGROUNDS  both slots run a background service at the same time
#   LEGACY-STARTED   the old single container is started again, which would migrate and copy S3 back
#   SITE-DOWN        nginx sends requests to a slot whose web server is stopped
set -uo pipefail
# Each part has its own state, so without an argument they run side by side.
PART="${1:-}"
if [ -z "$PART" ]; then
    outputs="$(mktemp -d)"
    trap 'rm -rf "$outputs"' EXIT
    printf '%s\n' R1 R2 R3 R4 R5 R6 R7 R8 R9 | xargs -P 4 -I{} sh -c 'bash "$1" "$2" > "$3/$2" 2>&1; :' _ "$0" {} "$outputs"
    cat "$outputs"/*
    passed="$(cat "$outputs"/* | grep -c '^  PASS ')"
    failed="$(cat "$outputs"/* | grep -c '^  FAIL ')"
    finished="$(cat "$outputs"/* | grep -c '^part finished$')"
    echo "-----------------------------------------"
    echo "passed: $passed   failed: $failed   parts finished: $finished of 9"
    [ "$failed" -eq 0 ] && [ "$finished" -eq 9 ]
    exit
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../../.." || exit 1
REPO_ROOT="${REPO_ROOT:-$PWD}"
SCRIPT="$REPO_ROOT/.github/scripts/remote/erp-slots.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
passed=0
failed=0
check() { # description, expected, actual
    if [ "$2" = "$3" ]; then
        passed=$((passed + 1)); echo "  PASS $1"
    else
        failed=$((failed + 1)); echo "  FAIL $1 (expected '$2', got '$3')"
    fi
}
mkdir -p "$WORK/bin" "$WORK/files"
cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env python3
import os, pathlib, re, subprocess, sys
W = pathlib.Path(os.environ["W"]); C = W / "containers"; a = sys.argv[1:]; line = " ".join(a)
LEGACY = "docker-frappe-1"; WEB = ["cache", "web"]; BG = ["worker", "scheduler", "socketio", "files-push"]
def log(text):
    with open(W / "calls", "a") as f: f.write(text + "\n")
def up(n): return (C / n).exists() and (C / n).read_text() == "running"
def put(n, s): (C / n).write_text(s)
def rules():
    if all(any(up(f"erp-{s}-{b}-1") for b in BG) for s in ("blue", "green")): log("TWO-BACKGROUNDS")
    if up(LEGACY) and not (W / "paused").exists() and any(up(f"erp-green-{b}-1") for b in BG): log("TWO-BACKGROUNDS")
    if ":8001;" in (W / "loaded").read_text(): live = "erp-green-web-1"
    else: live = "erp-blue-web-1" if (C / "erp-blue-web-1").exists() else LEGACY
    if not up(live) and not os.environ.get("REBOOTED"): log("SITE-DOWN")
def finish(code=0, out=""):
    rules()
    if out: print(out)
    print("secret-from-a-container", file=sys.stderr)
    sys.exit(code)
for rule in filter(None, os.environ.get("FAIL_ON", "").split(";")):
    if re.search(rule, line + " SLOT=" + os.environ.get("SLOT", "")):
        log("FAILED " + line); finish(1)
if (os.environ.get("KILL_AT") and re.search(os.environ["KILL_AT"], line)):
    log("KILLED"); os.kill(int((W / "pid").read_text()), 9); sys.exit(1)
if a[0] == "inspect":
    n = a[-1]
    if not (C / n).exists(): sys.exit(1)
    if "Hostname" in line: print(f"host-of-{n} 2026-01-01T00:00:00.123456789Z")
    if "Running" in line: print("true" if up(n) else "false")
    if "Health" in line: print("healthy" if up(n) else "starting")
    sys.exit(0)
if a[0] == "image": sys.exit(0 if a[-1] in (W / "images").read_text().split() else 1)
if a[0] == "version": print(os.environ.get("API", "1.47")); sys.exit(0)
if a[0] == "run": print("app frappe v16"); print(os.environ.get("SCHEMA_" + a[a.index("cat") + 1].split(":")[1], "same")); sys.exit(0)
if a[0] in ("start", "stop"):
    names = [x for x in a[1:] if x.startswith("erp-") or x.startswith("docker-")]
    log(line)
    if any(not (C / n).exists() for n in names): finish(1)
    if a[0] == "start" and LEGACY in names: log("LEGACY-STARTED")
    for n in names: put(n, "running" if a[0] == "start" else "stopped")
    finish()
if a[0] == "exec" and "redis-cli" in a: log("queue " + ("suspend" if "SET" in a else "resume")); sys.exit(0)
if a[0] == "update": log(line); (W / "policy").write_text(a[2]); sys.exit(0)
if a[0] == "exec":
    n = next(x for x in a if x.startswith("erp-") or x == LEGACY); t = "workers" if "workers" in a else a[-1]
    if not up(n): sys.exit(1)
    slot = "legacy" if n == LEGACY else n.split("-")[1]
    if "cron" in a: log(f"cron {t}"); sys.exit(0)
    if t == "--installed": print("app frappe v16"); print(os.environ.get("SCHEMA_legacy", "same")); sys.exit(0)
    if slot == "legacy" and "def pause_scheduler" not in sys.stdin.read(): sys.exit(1)
    if t == "pending-jobs":
        f = W / f"pending-{slot}"; left = int(f.read_text()) if f.exists() else 0
        if 0 < left < 900: f.write_text(str(left - 1))
        log(f"pending-jobs {slot}"); print(left); sys.exit(0)
    if t == "pause-scheduler": log("pause " + slot); (W / "paused").touch(); print("paused"); sys.exit(0)
    if t == "resume-scheduler": log("unpause " + slot); (W / "paused").unlink(missing_ok=True); rules(); print("resumed"); sys.exit(0)
    if t == "running-jobs":
        left = int((W / "jobs").read_text()); (W / "jobs").write_text(str(max(left - 1, 0) if left < 900 else left)); print(1 if left else 0); sys.exit(0)
    log(f"{t} {slot}")
    print({"workers": int(a[-2:] == [f"host-of-erp-{slot}-worker-1", "2026-01-01T00:00:00.123456789Z"] and up(f"erp-{slot}-worker-1") and not os.environ.get("NO_WORKER") == slot), "free-connections": os.environ.get("CONNECTIONS", "80"),
           "files": os.environ.get("FILES", "public:ok private:ok"), "save-cache": "saved", "clear-cache": "cleared"}[t]); sys.exit(0)
if a[0] == "compose":
    if "compose.shared.yml" in line: log("shared up"); sys.exit(0)
    s = os.environ["SLOT"]; log(f"compose {s} " + " ".join(x for x in a[5:]))
    if "down" in a:
        for f in C.glob(f"erp-{s}-*"): f.unlink()
    elif "stop" in a:
        for f in C.glob(f"erp-{s}-*"): f.write_text("stopped")
    elif "up" in a:
        for n in WEB + (BG if "background" in a else []): put(f"erp-{s}-{n}-1", "running")
    finish()
sys.exit("unexpected docker call: " + line)
STUB
cat > "$WORK/bin/nginx" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -T ] && { cat "$W/vhost"; exit 0; }
[ "${KILL_AT:-}" != "nginx -t" ] || { echo KILLED >> "$W/calls"; kill -KILL "$(cat "$W/pid")"; exit 1; }
[ -z "${NGINX_REFUSES:-}" ] || ! grep -q "$NGINX_REFUSES" "$W/upstream.conf"
STUB
cat > "$WORK/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
cp "$W/upstream.conf" "$W/loaded"
grep -q ':8000;' "$W/upstream.conf" && echo "traffic blue" >> "$W/calls" || echo "traffic green" >> "$W/calls"
STUB
cat > "$WORK/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
case "$url" in
    https://*) port="$(grep -oE '[0-9]+;' "$W/loaded" | tr -d ';')" ;;
    *) port="$(sed -E 's#.*:([0-9]+)/.*#\1#' <<< "$url")" ;;
esac
slot="$([ "$port" = 8000 ] && echo blue || echo green)"
box="erp-$slot-web-1"
[ "$port" = 8001 ] || [ -e "$W/containers/$box" ] || { slot=legacy; box=docker-frappe-1; }
code=200
[ "$(cat "$W/containers/$box" 2> /dev/null)" = running ] || code=502
[ "${BROKEN:-}" != "$slot" ] || code=500
[[ "$url" != https://* ]] || [ "${BROKEN_PUBLIC:-}" != "$slot" ] || code=500
[[ "$url" != *.css ]] || code="${ASSET:-$code}"
[[ "$url" != */api/v2/mcp ]] || code="${MCP:-404}"
[[ "$*" == *http_code* ]] && printf '%s' "$code" || echo '<link href="/assets/frappe/dist/css/website.bundle.AB12.css">'
STUB
printf '#!/usr/bin/env bash\n[ "$1" = -k ] && shift 2\nshift\nexec "$@"\n' > "$WORK/bin/timeout"
printf '#!/usr/bin/env bash\nexit "${LOCKED:-0}"\n' > "$WORK/bin/flock"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"
printf '#!/usr/bin/env bash\necho Filesystem; echo "x 1 1 ${DISK:-9000} 1%% /"\n' > "$WORK/bin/df"
printf '#!/usr/bin/env bash\nexit 1\n' > "$WORK/bin/pgrep"
# -IS: a Python that skips its site packages starts several times faster, and this one starts often.
sed -i.bak "1s|.*|#!$(python3 -c 'import sys; print(sys.executable)') -IS|" "$WORK/bin/docker" && rm "$WORK/bin/docker.bak"
chmod +x "$WORK"/bin/*
echo "secret=1" > "$WORK/env"
cp "$REPO_ROOT/docker/slot_task.py" "$REPO_ROOT/docker/release_fingerprint.py" "$WORK/files/"
: > "$WORK/files/compose.slot.yml"; : > "$WORK/files/compose.shared.yml"
echo 1 > "$WORK/nginx.pid"

BG="files-push scheduler socketio worker"
reset() { # $1 = live slot
    local s
    rm -rf "$WORK/state" "$WORK/containers" "$WORK/paused" "$WORK/policy" "$WORK"/pending-*
    mkdir -p "$WORK/state/$1" "$WORK/containers"
    echo "erp:v1" > "$WORK/state/$1/image"; : > "$WORK/state/$1/env"
    for s in cache web $BG; do printf running > "$WORK/containers/erp-$1-$s-1"; done
    printf 'upstream erp_active {\n    server 127.0.0.1:%s;\n}\n' "$([ "$1" = blue ] && echo 8000 || echo 8001)" > "$WORK/upstream.conf"
    cp "$WORK/upstream.conf" "$WORK/loaded"
    printf '        proxy_pass http://erp_active;\n        proxy_pass http://erp_active;\n' > "$WORK/vhost"
    echo "erp:v1 erp:v2 erp:v3" > "$WORK/images"
    echo "MemAvailable: 2500000 kB" > "$WORK/meminfo"
    echo 0 > "$WORK/jobs"
    : > "$WORK/calls"
}
erp() { # env from the caller; prints the exit status
    local rc=0
    [ -n "${KEEP_CALLS:-}" ] || : > "$WORK/calls"
    env W="$WORK" PATH="$WORK/bin:$PATH" SLOT_FILES="$WORK/files" ENV_FILE="$WORK/env" STATE_DIR="$WORK/state" UPSTREAM="$WORK/upstream.conf" \
        NGINX_PID="$WORK/nginx.pid" MEMINFO="$WORK/meminfo" DOCKER_ROOT="$WORK" PUBLIC_DOMAIN="${DOMAIN-erp.example.com}" \
        bash -c 'echo $$ > "$W/pid"; exec bash "$@"' _ "$SCRIPT" "$@" > "$WORK/out" 2>&1 || rc=$?
    cat "$WORK/out" >> "$WORK/all-output"
    echo "$rc"
}
on() { [ "$(cat "$WORK/containers/erp-$1-$2-1" 2> /dev/null)" = running ]; }
state() { # live slot, then what each slot runs: w = web, b = every background service, p = some of them
    local s x n line
    line="$(grep -q ':8000;' "$WORK/upstream.conf" && echo blue || echo green)"
    for s in blue green; do
        x=""; n=0
        on "$s" web && x=w
        for b in $BG; do on "$s" "$b" && n=$((n + 1)); done
        [ "$n" = 0 ] || { [ "$n" = 4 ] && x="${x}b" || x="${x}p"; }
        line="$line $s:${x:--}"
    done
    cmp -s "$WORK/upstream.conf" "$WORK/loaded" || line="$line nginx-not-reloaded"
    echo "$line phase:$(cut -d' ' -f1 "$WORK/state/phase" 2> /dev/null || echo idle) previous:$(cat "$WORK/state/previous" 2> /dev/null || echo none) broken-rules:$(grep -cE '^(TWO-BACKGROUNDS|LEGACY-STARTED|SITE-DOWN)$' "$WORK/calls")"
}
at() { grep -nE -m1 -- "$1" "$WORK/calls" | cut -d: -f1; }
in_order() { # patterns, each first found after the one before
    local last=0 n p
    for p in "$@"; do
        n="$(awk -v from="$last" -v p="$p" 'NR > from && $0 ~ p { print NR; exit }' "$WORK/calls")"
        [ -n "$n" ] || { echo "missing after line $last: $p"; return; }
        last="$n"
    done
    echo yes
}
said() { grep -c -- "$1" "$WORK/out"; }

untouched="blue blue:wb green:- phase:idle previous:none broken-rules:0"
back="$untouched"

if [ "$PART" = R1 ]; then
echo "R1: a release"
for from in blue green; do
    to="$([ "$from" = blue ] && echo green || echo blue)"
    reset "$from"
    want="$to $([ "$from" = blue ] && echo "blue:- green:wb" || echo "blue:wb green:-") phase:idle previous:$from broken-rules:0"
    check "R1 $from to $to: the new slot is live with all the background work, the old one is kept" "0 $want" "$(erp release erp:v2) $(state)"
    check "R1 $from to $to: the steps run in the safe order" yes "$(in_order "^compose $to up" "^stop erp-$from-scheduler" '^queue suspend' "^stop -t 1560 erp-$from-worker" \
        "^save-cache $from" "^clear-cache $to" "^traffic $to" "^save-cache $from" "^clear-cache $to" "^compose $to .*configure" "^compose $to .*background" '^queue resume' "^stop erp-$from-web")"
    check "R1 $from to $to: the worker gets one signal" 1 "$(grep -c "erp-$from-worker-1" "$WORK/calls")"
done
reset blue; echo 5 > "$WORK/jobs"
check "R1 a job that ends in time is waited for" "0 $(echo "green blue:- green:wb phase:idle previous:blue broken-rules:0")" "$(erp release erp:v2) $(state)"
reset blue; erp release erp:v2 > /dev/null; erp release erp:v3 > /dev/null
check "R1 two releases in a row end in the first slot" "blue blue:wb green:- phase:idle previous:green broken-rules:0" "$(state)"
check "R1 the image of the live release is recorded" "erp:v3" "$(cat "$WORK/state/blue/image")"
check "R1 the settings of a slot are for root only" "-rw-------" "$(ls -l "$WORK/state/blue/env" | cut -c1-10)"
reset blue
check "R1 a setting that was not applied is reported, and the release stands" "0 1 green blue:- green:wb phase:idle previous:blue broken-rules:0" \
    "$(FAIL_ON='run --rm -T configure' erp release erp:v2) $(said 'a release setting was not applied') $(state)"
echo
fi

if [ "$PART" = R2 ]; then
echo "R2: preflight refuses, and nothing changes"
refuse() { # description, message; env from the caller
    check "R2 $1" "1 1 $untouched 0" "$(erp release erp:v2) $(said "$2") $(state) $(grep -cE '^(compose|stop|start|traffic|shared)' "$WORK/calls")"
}
reset blue; SCHEMA_v2=changed refuse "a release that needs a migration" "a database migration is needed"
reset blue; echo "erp:v1" > "$WORK/images"; refuse "an image that is not on the server" "not on this server"
reset blue; echo "MemAvailable: 1000000 kB" > "$WORK/meminfo"; refuse "too little memory" "MB of memory available"
reset blue; DISK=100 refuse "too little disk" "MB of disk free"
reset blue; CONNECTIONS=3 refuse "too few database connections" "free database connections"
reset blue; FAIL_ON='free-connections' refuse "a database that does not answer" "unknown free database connections"
reset blue; API=1.43 refuse "an old Docker" "older than 1.45"
reset blue; printf '        proxy_pass http://frappe;\n' > "$WORK/vhost"; refuse "a vhost that does not use the upstream" "does not send all traffic to erp_active"
reset blue; printf '        proxy_pass http://localhost:8000;\n' >> "$WORK/vhost"; refuse "a vhost that uses it for some requests only" "does not send all traffic to erp_active"
reset green; printf running > "$WORK/containers/docker-frappe-1"
check "R2 the old single container still kept beside a live slot" "1 1 green blue:- green:wb phase:idle previous:none broken-rules:0" \
    "$(touch "$WORK/paused"; erp release erp:v2) $(said 'run retire-legacy before the next release') $(state)"
reset blue; rm "$WORK/state/blue/image"; refuse "a live release with no record" "no record of the live release"
reset blue; DISK=100 CONNECTIONS=3 erp release erp:v2 > /dev/null
check "R2 every reason is reported at once" 2 "$(said '^✗')"
reset blue; check "R2 preflight alone changes nothing" "0 $untouched 0" "$(erp preflight erp:v2) $(state) $(grep -cE '^(compose|stop|start|traffic|shared|queue)' "$WORK/calls")"
for bad in 'server 127.0.0.1:9000;' "$(printf 'server 127.0.0.1:8000;\nserver 127.0.0.1:8001;')" ''; do
    reset blue; echo "$bad" > "$WORK/upstream.conf"
    check "R2 an upstream file that names no single slot ('$(tr '\n' ' ' <<< "$bad")')" "1 1 0" "$(erp release erp:v2) $(said 'exactly one slot') $(grep -c . "$WORK/calls")"
done
reset blue; rm "$WORK/upstream.conf"
check "R2 no upstream file" "1 1" "$(erp release erp:v2) $(said 'does not exist')"
reset blue; check "R2 another run holds the lock" "1 1 0" "$(LOCKED=1 erp release erp:v2) $(said 'another run') $(grep -c . "$WORK/calls")"
reset blue; check "R2 no public domain to check" "1 $untouched" "$(DOMAIN='' erp release erp:v2) $(state)"
for bad in '' 'erp' 'erp:v2;reboot' '--rm:x'; do
    reset blue; check "R2 '$bad' is not an image" "1 0" "$(erp release "$bad") $(grep -c . "$WORK/calls")"
done
echo
fi

if [ "$PART" = R3 ]; then
echo "R3: a candidate that is not healthy never gets traffic or work"
unhealthy() { # description; env from the caller
    reset blue
    check "R3 $1" "1 $untouched 0" "$(erp release erp:v2) $(state) $(grep -cE '^(stop|start|traffic|queue suspend)' "$WORK/calls")"
}
FAIL_ON='up -d --wait .*SLOT=green' unhealthy "it does not start"
BROKEN=green unhealthy "its login page fails"
ASSET=404 unhealthy "its assets are missing"
MCP=401 unhealthy "its MCP endpoint is on"
FILES="public:missing private:ok" unhealthy "a public file cannot be read"
FILES="public:ok private:missing" unhealthy "a private file cannot be read"
FAIL_ON='erp-green-web-1.* files' unhealthy "its database cannot be reached"
echo
fi

if [ "$PART" = R4 ]; then
echo "R4: a failure during the switch"
reset blue; echo 999 > "$WORK/jobs"
check "R4 a job that does not end: the release is abandoned" "1 1 $untouched" "$(JOB_TIMEOUT=20 erp release erp:v2) $(said 'none was stopped') $(state)"
check "R4 and the worker was never signalled" 0 "$(grep -c 'stop.*worker' "$WORK/calls")"
check "R4 and the queue is resumed" "queue resume" "$(grep '^queue' "$WORK/calls" | tail -1)"
check "R4 and the scheduler is started again" yes "$(in_order '^stop erp-blue-scheduler' '^start .*erp-blue-scheduler')"
reset blue
check "R4 nginx refuses the file: the previous one is back" "1 $untouched" "$(NGINX_REFUSES=8001 erp release erp:v2) $(state)"
for step in 'save-cache' 'clear-cache'; do
    reset blue; check "R4 $step fails before the switch: abandoned" "1 $untouched 0" "$(FAIL_ON="$step" erp release erp:v2) $(state) $(grep -c '^traffic green' "$WORK/calls")"
done
reset blue
check "R4 the public site fails after the switch: rolled back" "1 $back" "$(BROKEN_PUBLIC=green erp release erp:v2) $(state)"
check "R4 traffic goes back before the workers are waited for" yes "$(in_order '^traffic green' '^traffic blue' '^stop erp-green-scheduler' '^stop -t 1560 erp-green-worker' '^start .*erp-blue-worker')"
check "R4 what the failed release held in its cache is saved" yes "$(in_order '^traffic green' '^save-cache green' '^traffic blue')"
check "R4 the failed release cannot be rolled back to" "1 $back" "$(erp rollback) $(state)"
reset blue
check "R4 its worker never registers on the queue: rolled back" "1 1 $back" "$(NO_WORKER=green erp release erp:v2) $(said 'its worker is not on the queue') $(state)"
reset blue
check "R4 the new background services do not start: rolled back" "1 $back" "$(FAIL_ON='background.*SLOT=green' erp release erp:v2) $(state)"
echo
fi

if [ "$PART" = R5 ]; then
echo "R5: a rollback on request"
reset blue; erp release erp:v2 > /dev/null
check "R5 the previous release is live again with all the work" "0 $back" "$(erp rollback) $(state)"
check "R5 its containers are started again, never made again" 0 "$(grep -c '^compose blue' "$WORK/calls")"
check "R5 the steps run in the safe order" yes "$(in_order '^start erp-blue-cache' '^start erp-blue-web' '^queue suspend' '^save-cache green' '^clear-cache blue' '^traffic blue' \
    '^stop erp-green-scheduler' '^stop -t 1560 erp-green-worker' '^start .*erp-blue-worker' '^queue resume' '^stop erp-green-web')"
reset blue; erp release erp:v2 > /dev/null; echo 999 > "$WORK/jobs"
check "R5 a job that does not end still gets the worker's full stop time" "0 1" "$(JOB_TIMEOUT=20 erp rollback) $(grep -c '^stop -t 1560 erp-green-worker' "$WORK/calls")"
reset blue; erp release erp:v2 > /dev/null
check "R5 a live release too broken to save its cache is still left" "0 $back" "$(FAIL_ON='save-cache' erp rollback) $(state)"
reset blue; check "R5 nothing to go back to" "1 $untouched" "$(erp rollback) $(state)"
reset blue; erp release erp:v2 > /dev/null
check "R5 a previous release with another database layout" "1 green blue:- green:wb phase:idle previous:blue broken-rules:0" "$(SCHEMA_v1=old erp rollback) $(state)"
echo
fi

if [ "$PART" = R6 ]; then
echo "R6: killed part-way, then reconcile"
interrupted() { # $1 = release|rollback, $2 = the docker call to die at, $3 = the state wanted after reconcile
    reset blue
    [ "$1" = release ] || erp release erp:v2 > /dev/null
    check "R6 $1 killed at '$2': the script died there" "137 KILLED" "$(KILL_AT="$2" erp "$1" erp:v2) $(tail -1 "$WORK/calls")"
    if [ "$(cut -d' ' -f1 "$WORK/state/phase" 2> /dev/null || echo idle)" != idle ]; then
        check "R6 $1 killed at '$2': no new run until reconcile" "1 1" "$(erp rollback) $(said 'run reconcile first')"
    fi
    check "R6 $1 killed at '$2': one live slot with all the work" "0 $3" "$(erp reconcile) $(state)"
    check "R6 $1 killed at '$2': the queue is running" "queue resume" "$(grep '^queue' "$WORK/calls" | tail -1)"
}
interrupted release 'stop erp-blue-scheduler' "$back"
interrupted release 'SET rq:suspended' "$back"
interrupted release 'stop -t 1560 erp-blue-worker' "$back"
interrupted release 'save-cache' "$back"
interrupted release 'nginx -t' "green blue:- green:wb phase:idle previous:blue broken-rules:0"
check "R6 and the requests nginx still sent to the old slot are moved before it stops" yes "$(in_order '^traffic green' '^stop erp-blue-web')"
interrupted release 'run --rm -T configure' "green blue:- green:wb phase:idle previous:blue broken-rules:0"
check "R6 and the release settings are applied by reconcile" 1 "$(grep -c '^compose green .*configure' "$WORK/calls")"
interrupted release 'profile background up' "green blue:- green:wb phase:idle previous:blue broken-rules:0"
interrupted release 'erp-green-web-1.* workers' "green blue:- green:wb phase:idle previous:blue broken-rules:0"
interrupted release 'stop erp-blue-web' "green blue:- green:wb phase:idle previous:blue broken-rules:0"
interrupted rollback 'nginx -t' "$back"
interrupted rollback 'stop erp-green-scheduler' "$back"
interrupted rollback 'stop -t 1560 erp-green-worker' "$back"
interrupted rollback 'start .*erp-blue-worker' "$back"
reset blue; KILL_AT='nginx -t' erp release erp:v2 > /dev/null
check "R6 nginx refuses its configuration during the repair: nothing is stopped" "1 1 0" "$(NGINX_REFUSES=8001 erp reconcile) $(said 'nginx refuses') $(grep -c '^stop' "$WORK/calls")"
reset blue; for c in "$WORK"/containers/*; do printf stopped > "$c"; done
check "R6 everything is stopped: the live slot comes back" "0 blue blue:wb green:- phase:idle previous:none broken-rules:0" "$(REBOOTED=1 erp reconcile) $(state)"
reset blue; check "R6 nothing to repair: nothing is restarted" "0 $untouched 0" "$(erp reconcile) $(state) $(grep -cE '^(start|stop|compose)' "$WORK/calls")"
echo
fi

if [ "$PART" = R7 ]; then
echo "R7: single steps, and what is printed"
reset blue; erp start erp:v2 > /dev/null
check "R7 start gives the candidate no background work" "blue blue:wb green:w phase:idle previous:none broken-rules:0" "$(state)"
check "R7 cutover after start" "0 green blue:- green:wb phase:idle previous:blue broken-rules:0" "$(erp cutover) $(state)"
reset blue; erp start erp:v2 > /dev/null
check "R7 cutover alone does not get round the migration check" "1 blue blue:wb green:w phase:idle previous:none broken-rules:0" "$(SCHEMA_v2=changed erp cutover) $(state)"
reset blue; check "R7 cutover with nothing started" "1 $untouched" "$(erp cutover) $(state)"
reset blue; check "R7 status changes nothing" "0 1 0" "$(erp status) $(said '^live: blue') $(grep -c . "$WORK/calls")"
check "R7 no container output or setting is printed" 0 "$(grep -cE 'secret' "$WORK/all-output")"
check "R7 it goes to a root-only file (non-vacuous)" "yes -rw-------" "$(reset blue; erp release erp:v2 > /dev/null; grep -q secret-from-a-container "$WORK/state/last.log" && echo yes) $(ls -l "$WORK/state/last.log" | cut -c1-10)"
code="$(grep -vE '^[[:space:]]*#' "$SCRIPT")"
check "R7 the script never flushes Redis, migrates, force-kills or removes a volume" 0 "$(grep -cE -i 'flushall|flushdb|(bench|frappe|--site) .*migrate|docker (kill|rm)|--volumes|down.* -v|prune' <<< "$code")"
echo
fi

if [ "$PART" = R8 ] || [ "$PART" = R9 ]; then
legacy() { # a server that has never had slots
    reset blue
    rm -rf "$WORK/state" "$WORK"/containers/*
    for s in frappe redis mariadb; do printf running > "$WORK/containers/docker-$s-1"; done
    echo unless-stopped > "$WORK/policy"
}
moved() { legacy; erp release erp:v2 > /dev/null; : > "$WORK/calls"; }
old() { # the old container: what it does, and what a reboot would do with it
    local x=stopped
    [ "$(cat "$WORK/containers/docker-frappe-1")" = running ] && { [ -e "$WORK/paused" ] && x=idle || x=working; }
    echo "old:$x/$(cat "$WORK/policy")"
}
on_legacy="blue blue:- green:- phase:idle previous:none broken-rules:0 old:working/unless-stopped"
on_green="green blue:- green:wb phase:idle previous:legacy broken-rules:0 old:idle/no"
fi

if [ "$PART" = R8 ]; then
echo "R8: the first move, from the old single container to a slot"
legacy
check "R8 green is live with all the work; the old container runs on, idle, and a reboot leaves it off" "0 $on_green" "$(erp release erp:v2) $(state) $(old)"
check "R8 the steps run in the safe order" yes "$(in_order '^compose green up' '^pause legacy' '^cron stop' '^pending-jobs legacy' '^save-cache legacy' '^clear-cache green' '^traffic green' \
    '^update --restart no' '^pending-jobs legacy' '^save-cache legacy' '^clear-cache green' '^compose green .*configure' '^compose green .*background')"
check "R8 the old container is never stopped or signalled" 0 "$(grep -cE '^(stop|start).*docker-' "$WORK/calls")"
legacy; echo 4 > "$WORK/pending-legacy"
check "R8 its queued jobs are finished first" "0 $on_green" "$(erp release erp:v2) $(state) $(old)"
legacy; echo 999 > "$WORK/pending-legacy"
check "R8 jobs that do not end: abandoned, and it works on" "1 1 $on_legacy 0" "$(JOB_TIMEOUT=20 erp release erp:v2) $(said 'none was stopped') $(state) $(old) $(grep -c '^traffic' "$WORK/calls")"
check "R8 and its file backup runs again" "cron start" "$(grep '^cron' "$WORK/calls" | tail -1)"
legacy; check "R8 a release that needs a migration is refused" "1 1 $on_legacy 0" \
    "$(SCHEMA_legacy=old erp release erp:v2) $(said 'a database migration is needed') $(state) $(old) $(grep -cE '^(compose|pause|update|traffic)' "$WORK/calls")"
legacy; check "R8 a candidate that is not healthy: nothing was paused" "1 $on_legacy 0" "$(BROKEN=green erp release erp:v2) $(state) $(old) $(grep -cE '^(pause|update|traffic)' "$WORK/calls")"
legacy; check "R8 nginx refuses the file" "1 $on_legacy" "$(NGINX_REFUSES=8001 erp release erp:v2) $(state) $(old)"
legacy; check "R8 the scheduler cannot be paused" "1 $on_legacy" "$(FAIL_ON=pause-scheduler erp release erp:v2) $(state) $(old)"
legacy; check "R8 the public site fails after the switch: undone" "1 1 $on_legacy" "$(BROKEN_PUBLIC=green erp release erp:v2) $(said 'the move was undone') $(state) $(old)"
check "R8 traffic goes back before green's work is waited for, and only then does the old one start scheduling" yes \
    "$(in_order '^traffic green' '^stop erp-green-scheduler' '^save-cache green' '^clear-cache legacy' '^traffic blue' '^pending-jobs green' '^stop -t 1560 erp-green-worker' '^update --restart unless-stopped' '^unpause legacy' '^cron start')"
legacy; check "R8 green's background services do not start: undone" "1 $on_legacy" "$(FAIL_ON='background.*SLOT=green' erp release erp:v2) $(state) $(old)"

moved; check "R8 going back on request" "0 $on_legacy" "$(erp rollback) $(state) $(old)"
check "R8 going back: the slots' queue is not left suspended" "queue resume" "$(grep '^queue' "$WORK/calls" | tail -1)"
moved; check "R8 going back to a public site that does not answer is reported" "1 1 1 old:working/unless-stopped" \
    "$(BROKEN_PUBLIC=legacy erp rollback) $(said 'the public login page does not answer') $(said 'run reconcile') $(old)"
moved; echo 3 > "$WORK/pending-green"
check "R8 going back: jobs queued in the slot are run there first" "0 yes" "$(erp rollback) $(in_order '^traffic blue' '^pending-jobs green' '^pending-jobs green' '^stop -t 1560 erp-green-worker')"
moved; printf stopped > "$WORK/containers/docker-frappe-1"
check "R8 going back is refused once the old container has stopped" "1 1 green blue:- green:wb phase:idle previous:legacy broken-rules:0" "$(erp rollback) $(said 'is not a rollback') $(state)"
moved; check "R8 going back is refused when the database layout differs" "1 $on_green" "$(SCHEMA_legacy=old erp rollback) $(state) $(old)"
moved; check "R8 the next release waits until the old container is retired" "1 $on_green" "$(erp release erp:v3) $(state) $(old)"
check "R8 retire-legacy stops it, its Redis and its unused database" "0 green blue:- green:wb phase:idle previous:none broken-rules:0 stopped stopped stopped" \
    "$(erp retire-legacy) $(state) $(cat "$WORK/containers/docker-frappe-1") $(cat "$WORK/containers/docker-redis-1") $(cat "$WORK/containers/docker-mariadb-1")"
check "R8 and then the next release goes to blue" "0 blue blue:wb green:- phase:idle previous:green broken-rules:0" "$(erp release erp:v3) $(state)"
moved; echo 2 > "$WORK/pending-legacy"
check "R8 retire-legacy refuses while a job is left" "1 $on_green" "$(erp retire-legacy) $(state) $(old)"
legacy; check "R8 retire-legacy refuses while it is live" "1 $on_legacy" "$(erp retire-legacy) $(state) $(old)"
legacy; check "R8 status names it" "0 1" "$(erp status) $(said '^live: legacy')"
echo
fi

if [ "$PART" = R9 ]; then
echo "R9: the first move killed part-way, then reconcile"
cut_move() { # $1 = release|rollback, $2 = the docker call to die at, $3 = the state wanted
    if [ "$1" = release ]; then legacy; else moved; fi
    check "R9 $1 killed at '$2': the script died there" "137 KILLED" "$(KILL_AT="$2" erp "$1" erp:v2) $(tail -1 "$WORK/calls")"
    check "R9 $1 killed at '$2': reconcile leaves one side with all the work" "0 $3" "$(erp reconcile) $(state) $(old)"
}
cut_move release 'pause-scheduler' "$on_legacy"
cut_move release 'service cron stop' "$on_legacy"
cut_move release 'legacy|docker-frappe-1.* save-cache' "$on_legacy"
cut_move release 'nginx -t' "$on_green"
cut_move release 'update --restart no' "$on_green"
cut_move release 'run --rm -T configure' "$on_green"
cut_move release 'profile background up' "$on_green"
cut_move release 'erp-green-web-1.* workers' "$on_green"
cut_move rollback 'stop erp-green-scheduler' "$on_green"
cut_move rollback 'erp-green-web-1.* save-cache' "$on_green"
cut_move rollback 'nginx -t' "$on_legacy"
cut_move rollback 'erp-green-web-1.* pending-jobs' "$on_legacy"
cut_move rollback 'stop -t 1560 erp-green-worker' "$on_legacy"
cut_move rollback 'update --restart unless-stopped' "$on_legacy"
cut_move rollback 'resume-scheduler' "$on_legacy"
cut_move rollback 'stop erp-green-web' "$on_legacy"
legacy; check "R9 nothing to repair on a server without slots" "0 $on_legacy 0" "$(erp reconcile) $(state) $(old) $(grep -cE '^(start|stop|compose|pause|unpause|update)' "$WORK/calls")"
echo
fi

echo "part finished"
[ "$failed" -eq 0 ]
