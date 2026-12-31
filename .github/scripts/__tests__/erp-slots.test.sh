#!/usr/bin/env bash
# Tests for .github/scripts/remote/erp-slots.sh: which steps run, in which order, and what is left
# after a failure or an interruption. Docker, nginx and curl are stubs that keep state, so a step
# that is only logged but has no effect fails here. Four rules are watched on every call:
#   TWO-BACKGROUNDS  both slots run a background service at the same time
#   LEGACY-STARTED   the old single container is started again, which would migrate and copy S3 back
#   SITE-DOWN        nginx sends requests to a slot whose web server is stopped
#   WRONG-DATABASE   after a migration that only the new release can use, the old one is open or works
set -uo pipefail
# Each part has its own state, so without an argument they run side by side.
PART="${1:-}"
if [ -z "$PART" ]; then
    outputs="$(mktemp -d)"
    trap 'rm -rf "$outputs"' EXIT
    printf '%s\n' R14 R13 R6 R9 R12 R8 R11 R10 R4 R2 R1 R3 R5 R7 | xargs -P 8 -I{} sh -c 'bash "$1" "$2" > "$3/$2" 2>&1; :' _ "$0" {} "$outputs"
    cat "$outputs"/*
    passed="$(cat "$outputs"/* | grep -c '^  PASS ')"
    failed="$(cat "$outputs"/* | grep -c '^  FAIL ')"
    finished="$(cat "$outputs"/* | grep -c '^part finished$')"
    echo "-----------------------------------------"
    echo "passed: $passed   failed: $failed   parts finished: $finished of 14"
    [ "$failed" -eq 0 ] && [ "$finished" -eq 14 ]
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
    if (W / "migrated").exists() and not (W / "reviewed").exists():
        old = "blue" if (W / "migrated").read_text() == "green" else "green"
        if (live == f"erp-{old}-web-1" and not (W / f"closed-{old}").exists()) or any(up(f"erp-{old}-{b}-1") for b in BG): log("WRONG-DATABASE")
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
    if "ExitCode" in line: print("running 0" if up(n) else "exited " + (W / "migrate-exit").read_text())
    if "RestartPolicy" in line: print((W / "policy").read_text().strip())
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
if a[0] == "wait": log(line); sys.exit(0 if (C / a[1]).exists() else 1)
if a[0] == "exec":
    n = next(x for x in a if x.startswith("erp-") or x == LEGACY); t = "workers" if "workers" in a else a[-1]
    if not up(n): sys.exit(1)
    slot = "legacy" if n == LEGACY else n.split("-")[1]
    if "bash" in a:
        log(f"assets {slot}"); d = W / "built" / slot / "assets/frappe/dist/js"; d.mkdir(parents=True, exist_ok=True)
        (d / f"desk.bundle.{slot}.js").write_text(slot); sys.exit(subprocess.run(["tar", "-C", str(W / "built" / slot), "-cf", "-", "assets"]).returncode)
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
    if a[-2] in ("record-schema", "record-migration"): log(f"{a[-2]} {slot}"); (W / ("db" + a[-2][6:])).write_text(t); print("recorded"); sys.exit(0)
    log(f"{t} {slot}")
    if t in ("schema", "last-migration"):
        f = W / {"schema": "db-schema", "last-migration": "db-migration"}[t]; print(f.read_text() if f.exists() else "none"); sys.exit(0)
    if t == "close-site": (W / f"closed-{slot}").touch(); print("closed"); sys.exit(0)
    if t == "open-site": (W / f"closed-{slot}").unlink(missing_ok=True); rules(); print("opened"); sys.exit(0)
    print({"workers": int(a[-2:] == [f"host-of-erp-{slot}-worker-1", "2026-01-01T00:00:00.123456789Z"] and up(f"erp-{slot}-worker-1") and not os.environ.get("NO_WORKER") == slot), "free-connections": os.environ.get("CONNECTIONS", "80"),
           "files": os.environ.get("FILES", "public:ok private:ok"), "save-cache": "saved", "clear-cache": "cleared"}[t]); sys.exit(0)
if a[0] == "compose":
    if "compose.shared.yml" in line: log("shared up"); sys.exit(0)
    s = os.environ["SLOT"]; log(f"compose {s} " + " ".join(x for x in a[5:]))
    if "down" in a:
        for f in C.glob(f"erp-{s}-*"): f.unlink()
        (W / f"closed-{s}").unlink(missing_ok=True)
    elif "stop" in a:
        for f in C.glob(f"erp-{s}-*"): f.write_text("stopped")
    elif "migrate" in a:
        put(f"erp-{s}-migrate-1", "running" if os.environ.get("STILL_MIGRATING") else "stopped")
        (W / "migrate-exit").write_text(os.environ.get("MIGRATE_EXIT", "0")); (W / "migrated").write_text(s)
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
[ "${BROKEN_AFTER:-}" != "$slot" ] || [ ! -e "$W/migrated" ] || code=500
[ ! -e "$W/closed-$slot" ] || [ -n "${NEVER_CLOSES:-}" ] || code=503
[[ "$url" != https://* ]] || [ "${BROKEN_PUBLIC:-}" != "$slot" ] || code=500
[[ "$url" != *.css ]] || code="${ASSET:-$code}"
[[ "$url" != */api/v2/mcp ]] || code="${MCP:-404}"
[[ "$*" == *http_code* ]] && printf '%s' "$code" || echo '<link href="/assets/frappe/dist/css/website.bundle.AB12.css">'
STUB
printf '#!/usr/bin/env bash\n[ "$1" = -k ] && shift 2\nshift\nexec "$@"\n' > "$WORK/bin/timeout"
printf '#!/usr/bin/env bash\nexit "${LOCKED:-0}"\n' > "$WORK/bin/flock"
# An old nginx worker, in $W/draining, ends at the third wait.
cat > "$WORK/bin/sleep" <<'STUB'
#!/usr/bin/env bash
[ -s "$W/draining" ] || exit 0
echo x >> "$W/drain-waits"
[ -n "${NEVER_DRAINS:-}" ] || [ "$(wc -l < "$W/drain-waits")" -lt 3 ] || { kill "$(cat "$W/draining")"; : > "$W/draining"; echo drained >> "$W/calls"; /bin/sleep 0.1; }
STUB
printf '#!/usr/bin/env bash\necho Filesystem; echo "x 1 1 ${DISK:-9000} 1%% /"\n' > "$WORK/bin/df"
printf '#!/usr/bin/env bash\ncat "$W/draining" 2> /dev/null\n' > "$WORK/bin/pgrep"
# -IS: a Python that skips its site packages starts several times faster, and this one starts often.
sed -i.bak "1s|.*|#!$(python3 -c 'import sys; print(sys.executable)') -IS|" "$WORK/bin/docker" && rm "$WORK/bin/docker.bak"
chmod +x "$WORK"/bin/*
echo "secret=1" > "$WORK/env"
cp "$REPO_ROOT/docker/slot_task.py" "$REPO_ROOT/docker/release_fingerprint.py" "$REPO_ROOT/docker/release_compat.py" "$WORK/files/"
: > "$WORK/files/compose.slot.yml"; : > "$WORK/files/compose.shared.yml"
echo 1 > "$WORK/nginx.pid"

BG="files-push scheduler socketio worker"
id_of() { printf 'app frappe v16\n%s\n' "$1" | sha256sum | cut -c1-16; }
review() { # pairs like same:new, from and to; writes the reviewed migrations
    local pair list=""
    rm -f "$WORK/reviewed"
    for pair in "$@"; do
        list="$list${list:+, }{\"from\": \"$(id_of "${pair%:*}")\", \"to\": \"$(id_of "${pair#*:}")\", \"both_versions_work\": \"test\"}"
        touch "$WORK/reviewed"
    done
    echo "{\"reviewed\": [$list]}" > "$WORK/files/release-compat.json"
}
reset() { # $1 = live slot
    local s
    rm -rf "$WORK/state" "$WORK/containers" "$WORK/paused" "$WORK/policy" "$WORK"/pending-* "$WORK"/closed-* "$WORK"/db-* "$WORK"/migrate* "$WORK"/drain* "$WORK/old-assets"
    review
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
        NGINX_PID="$WORK/nginx.pid" MEMINFO="$WORK/meminfo" OLD_ASSETS="$WORK/old-assets" DOCKER_ROOT="$WORK" PUBLIC_DOMAIN="${DOMAIN-erp.example.com}" \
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
    echo "$line phase:$(cut -d' ' -f1 "$WORK/state/phase" 2> /dev/null || echo idle) previous:$(cat "$WORK/state/previous" 2> /dev/null || echo none) broken-rules:$(grep -cE '^(TWO-BACKGROUNDS|LEGACY-STARTED|SITE-DOWN|WRONG-DATABASE)$' "$WORK/calls")"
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
reset blue; mkdir -p "$WORK/old-assets/assets"; touch -t 202001010000 "$WORK/old-assets/assets/ancient.js"; erp release erp:v2 > /dev/null
kept="$WORK/old-assets/assets/frappe/dist/js"
check "R1 the built files of the old slot are kept for open tabs, before the switch" "yes blue" "$(in_order '^assets blue' '^traffic green') $(cat "$kept/desk.bundle.blue.js")"
check "R1 nginx can read them" "-rw-r--r-- drwxr-xr-x drwxr-xr-x" "$(ls -l "$kept/desk.bundle.blue.js" | cut -c1-10) $(ls -ld "$kept" | cut -c1-10) $(ls -ld "$WORK/old-assets" | cut -c1-10)"
check "R1 files of long ago are removed" no "$([ -e "$WORK/old-assets/assets/ancient.js" ] && echo yes || echo no)"
erp release erp:v3 > /dev/null
check "R1 the files of two releases back are still there" "blue green" "$(cat "$kept/desk.bundle.blue.js") $(cat "$kept/desk.bundle.green.js")"
check "R1 two releases in a row end in the first slot" "blue blue:wb green:- phase:idle previous:green broken-rules:0" "$(state)"
check "R1 the image of the live release is recorded" "erp:v3" "$(cat "$WORK/state/blue/image")"
check "R1 the settings of a slot are for root only" "-rw-------" "$(ls -l "$WORK/state/blue/env" | cut -c1-10)"
open_request() { /bin/sleep 60 & echo $! > "$WORK/draining"; }
reset blue; open_request
check "R1 a request that was open during the switch is waited for, before the old slot is touched" "0 yes" "$(erp release erp:v2) $(in_order '^traffic green' '^drained' '^save-cache blue' '^stop erp-blue-web')"
reset blue; open_request; open="$(cat "$WORK/draining")"
check "R1 one that does not end is reported, and does not hold up the release for ever" "0 1 0" "$(NEVER_DRAINS=1 erp release erp:v2) $(said 'some old requests were still open') $(grep -c drained "$WORK/calls")"
kill "$open"
reset blue
check "R1 built files that cannot be kept do not stop a release" "0 1 green blue:- green:wb phase:idle previous:blue broken-rules:0" \
    "$(FAIL_ON='assets/' erp release erp:v2) $(said 'were not kept') $(state)"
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
check "R5 a previous release that is not healthy: traffic and work stay" "1 green blue:- green:wb phase:idle previous:blue broken-rules:0 0" "$(BROKEN=blue erp rollback) $(state) $(grep -cE '^(traffic|queue|stop|start .*worker)' "$WORK/calls")"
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
check "R7 the script never flushes Redis, force-kills or removes a volume" 0 "$(grep -cE -i 'flushall|flushdb|docker (kill|rm)|--volumes|down.* -v|prune' <<< "$code")"
echo
fi

if [ "$PART" = R8 ] || [ "$PART" = R9 ] || [ "$PART" = R14 ]; then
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
check "R8 the steps run in the safe order" yes "$(in_order '^compose green up' '^pause legacy' '^cron stop' '^pending-jobs legacy' '^save-cache legacy' '^clear-cache green' '^update --restart no' '^traffic green' \
    '^pending-jobs legacy' '^save-cache legacy' '^clear-cache green' '^compose green .*configure' '^compose green .*background')"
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
cut_move release 'update --restart no' "$on_legacy"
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

if [ "$PART" = R14 ]; then
echo "R14: the server restarts during the first move, or during the way back"
# The restart policy decides what a reboot leaves running.
reboot() { [ "$(cat "$WORK/policy")" != no ] || printf stopped > "$WORK/containers/docker-frappe-1"; }
forward="green blue:- green:wb phase:idle previous:none broken-rules:0 old:stopped/no"
cut_by_reboot() { # $1 = release|rollback, $2 = the call it is cut at, $3 = the state wanted
    if [ "$1" = release ]; then legacy; else moved; fi
    KILL_AT="$2" erp "$1" erp:v2 > /dev/null
    check "R14 a reboot during $1 at '$2': the script died there" KILLED "$(tail -1 "$WORK/calls")"
    reboot
    check "R14 a reboot during $1 at '$2': one side serves with all the work" "0 $3" "$(REBOOTED=1 erp reconcile) $(state) $(old)"
}
cut_by_reboot release 'pause-scheduler' "$on_legacy"
cut_by_reboot release 'nginx -t' "$forward"
cut_by_reboot release 'run --rm -T configure' "$forward"
cut_by_reboot release 'erp-green-web-1.* workers' "$forward"
cut_by_reboot rollback 'nginx -t' "$forward"
cut_by_reboot rollback 'erp-green-web-1.* pending-jobs' "$forward"
check "R14 and it says that jobs can be missing" 1 "$(said 'had not run yet will not run')"
check "R14 and the next release works" "0 blue blue:wb green:- phase:idle previous:green broken-rules:0" "$(erp release erp:v3) $(state)"
cut_by_reboot rollback 'stop -t 1560 erp-green-worker' "$forward"
cut_by_reboot rollback 'resume-scheduler' "$on_legacy"
moved; KILL_AT='erp-green-web-1.* pending-jobs' erp rollback > /dev/null; reboot
REBOOTED=1 KILL_AT='profile background up|start .*erp-green-worker' erp reconcile > /dev/null
check "R14 the repair itself can be cut and repeated" "0 $forward" "$(REBOOTED=1 erp reconcile) $(state) $(old)"
echo
fi

if [ "$PART" = R10 ]; then
echo "R10: a release with a reviewed migration"
export SCHEMA_v2=new
moved="green blue:- green:wb phase:idle previous:blue broken-rules:0"
reset blue; review same:new
check "R10 it goes live without closing the site" "0 $moved 0" "$(erp release erp:v2) $(state) $(grep -c '^close-site' "$WORK/calls")"
check "R10 the migration runs after the old work stopped and before the switch" yes "$(in_order '^stop -t 1560 erp-blue-worker' '^save-cache blue' '^record-migration green' '^compose green .*migrate up' '^wait erp-green-migrate-1' \
    '^record-schema green' '^save-cache blue' '^clear-cache blue' '^clear-cache green' '^traffic green' '^compose green .*background')"
check "R10 the rollback runs the old release on the new database" "0 $back" "$(erp rollback) $(state)"
check "R10 the same release again needs no second migration" "0 $moved 0" "$(erp release erp:v2) $(state) $(grep -c 'migrate up' "$WORK/calls")"
reset blue; review same:other
check "R10 an entry for another pair does not count" "1 1 $untouched" "$(erp release erp:v2) $(said "from $(id_of same) to $(id_of new)") $(state)"
check "R10 and the refusal names both ways out" "1 1" "$(said 'docker/release-compat.json') $(said 'release_mode maintenance')"
reset blue; review new:same
check "R10 a return to a release from before a reviewed migration runs without migrating back" "0 $moved 0" "$(erp release erp:v2) $(state) $(grep -c 'migrate up' "$WORK/calls")"
reset blue; echo '{"reviewed": [{}]}' > "$WORK/files/release-compat.json"
check "R10 a file of entries with a mistake allows nothing" "1 $untouched" "$(erp release erp:v2) $(state)"
reset blue; review same:new
check "R10 the migration fails: the old release works on, with its cache read again" "1 $back 0 yes" \
    "$(MIGRATE_EXIT=1 erp release erp:v2) $(state) $(grep -c '^traffic' "$WORK/calls") $(in_order '^wait' '^clear-cache blue' '^start .*erp-blue-worker')"
check "R10 and a later attempt can migrate" "0 $moved 1" "$(erp release erp:v2) $(state) $(grep -c 'migrate up' "$WORK/calls")"
reset blue; review same:new
check "R10 the new release does not work on the migrated database: never switched to" "1 $back 0" "$(BROKEN_AFTER=green erp release erp:v2) $(state) $(grep -c '^traffic' "$WORK/calls")"
reset blue; review same:new
check "R10 the public site fails after the switch: undone" "1 $back" "$(BROKEN_PUBLIC=green erp release erp:v2) $(state)"
reset blue; review same:new
check "R10 a migration that outlasts the wait is left alone, with no background work beside it" "1 1 blue blue:w green:w phase:cutover previous:none broken-rules:0" \
    "$(STILL_MIGRATING=1 erp release erp:v2) $(said 'was not stopped') $(state)"
check "R10 reconcile waits for it too" "1 blue blue:w green:w phase:cutover previous:none broken-rules:0" "$(erp reconcile) $(state)"
printf stopped > "$WORK/containers/erp-green-migrate-1"
check "R10 and repairs the slots once it has ended" "0 $back" "$(erp reconcile) $(state)"
for step in 'record-migration' 'migrate up' 'wait erp-green-migrate' 'record-schema'; do
    reset blue; review same:new; KILL_AT="$step" erp release erp:v2 > /dev/null
    check "R10 killed at '$step': the script died there" KILLED "$(tail -1 "$WORK/calls")"
    check "R10 killed at '$step': one live slot with all the work" "0 $back" "$(erp reconcile) $(state)"
done
reset blue; review same:new; erp release erp:v2 > /dev/null; erp rollback > /dev/null
export SCHEMA_v3=newer
review same:new same:newer
check "R10 after a rollback, a migration counts from what the database has" "1 1" "$(erp release erp:v3) $(said "from $(id_of new) to $(id_of newer)")"
review same:new new:newer
check "R10 and the live release has to work with it as well" "1 1" "$(erp release erp:v3) $(said "from $(id_of new) to $(id_of newer)")"
review same:new new:newer same:newer
check "R10 both reviewed: it is released" "0 1" "$(erp release erp:v3) $(grep -c 'migrate up' "$WORK/calls")"
reset blue; review same:new; FAIL_ON='erp-blue-web-1.* schema' check "R10 a database that cannot be asked is not taken for an unchanged one" "1 1" \
    "$(FAIL_ON='erp-blue-web-1.* schema' erp release erp:v2) $(said 'could not be asked for its last migration')"
unset SCHEMA_v2 SCHEMA_v3
echo
fi

if [ "$PART" = R11 ] || [ "$PART" = R12 ] || [ "$PART" = R13 ]; then
export SCHEMA_v2=new SCHEMA_v3=new
closed() { [ -e "$WORK/closed-$1" ] && echo closed || echo open; }
restore() { rm -f "$WORK"/db-* "$WORK/migrated"; }
done_green="green blue:- green:wb phase:idle previous:none broken-rules:0"
shut="blue blue:w green:w phase:migrating previous:none broken-rules:0 closed"
fail_it() { reset blue; MIGRATE_EXIT=1 erp maintenance erp:v2 snap-1; }
fi

if [ "$PART" = R11 ]; then
echo "R11: a release in a maintenance window"
reset blue
check "R11 the new release is live, with no way back" "0 $done_green" "$(erp maintenance erp:v2 snap-1) $(state)"
check "R11 nothing writes when the migration starts, and the site opens only after it" yes "$(in_order '^compose green up' '^stop erp-blue-scheduler' '^stop -t 1560 erp-blue-worker' '^close-site blue' '^traffic blue' '^save-cache blue' \
    '^record-migration green' '^compose green .*migrate up' '^wait erp-green-migrate-1' '^record-schema green' '^clear-cache green' '^traffic green' '^compose green .*background')"
check "R11 the moment to restore to is printed" 1 "$(said 'nothing has written to the database since 2')"
check "R11 a rollback is refused" "1 $done_green" "$(erp rollback) $(state)"
rm "$WORK/migrated"   # v3 can use the new database too
check "R11 the next normal release needs no migration" "0 blue blue:wb green:- phase:idle previous:green broken-rules:0 open" "$(erp release erp:v3) $(state) $(closed green)"
for bad in '' '1' 'x;reboot' '--x'; do
    reset blue; check "R11 '$bad' is not a snapshot" "1 0" "$(erp maintenance erp:v2 "$bad") $(grep -c . "$WORK/calls")"
done
reset blue; check "R11 a release without a migration does not close the site" "1 1 $untouched" "$(SCHEMA_v2=same erp maintenance erp:v2 snap-1) $(said 'no reason to close the site') $(state)"
reset blue; check "R11 too little disk: nothing is closed" "1 $untouched open" "$(DISK=100 erp maintenance erp:v2 snap-1) $(state) $(closed blue)"
reset blue; check "R11 a new release that is not healthy: nothing is closed" "1 $untouched open 0" "$(BROKEN=green erp maintenance erp:v2 snap-1) $(state) $(closed blue) $(grep -c '^close-site' "$WORK/calls")"
reset blue; echo 999 > "$WORK/jobs"
check "R11 a job that does not end: abandoned, nothing migrated" "1 $untouched open 0" "$(JOB_TIMEOUT=20 erp maintenance erp:v2 snap-1) $(state) $(closed blue) $(grep -c 'migrate up' "$WORK/calls")"
reset blue
check "R11 a site that goes on answering is not migrated" "1 1 $untouched open 0" "$(NEVER_CLOSES=1 erp maintenance erp:v2 snap-1) $(said 'the site still answers') $(state) $(closed blue) $(grep -c 'migrate up' "$WORK/calls")"
rm -rf "$WORK/state" "$WORK"/containers/*; reset blue; rm -rf "$WORK/state" "$WORK"/containers/*; printf running > "$WORK/containers/docker-frappe-1"
check "R11 the first move cannot carry a migration" "1 1" "$(erp maintenance erp:v2 snap-1) $(said 'the first move cannot carry a migration')"
reset blue; review same:new
check "R11 a reviewed migration can still be done in a window" "0 $done_green" "$(erp maintenance erp:v2 snap-1) $(state)"
reset blue
check "R11 the public site fails at the end: reported, and a correction can be released" "1 1 $done_green 0" \
    "$(BROKEN_PUBLIC=green erp maintenance erp:v2 snap-1) $(said 'release a correction') $(state) $(erp release erp:v3)"
echo
fi

if [ "$PART" = R12 ]; then
echo "R12: a maintenance release that fails"
check "R12 the migration fails: the site stays closed" "1 1 $shut" "$(fail_it) $(said 'STAYS CLOSED') $(state) $(closed blue)"
check "R12 it names the time to restore to, and that the snapshot is older" 1 "$(said "point in time: $(cat "$WORK/state/closed-at"), .*Snapshot snap-1 is older")"
check "R12 a repair or a reboot does not open it" "1 $shut" "$(MIGRATE_EXIT=1 erp reconcile) $(state) $(closed blue)"
check "R12 nor does a normal release or a rollback" "1 1 $shut" "$(erp release erp:v3) $(erp rollback) $(state) $(closed blue)"
check "R12 it is not opened on a database that was not restored" "1 1 $shut" "$(erp reopen) $(said 'Restore it first') $(state) $(closed blue)"
check "R12 nor when the database does not answer" "1 1 $shut" "$(FAIL_ON='last-migration' erp reopen) $(said 'does not answer') $(state) $(closed blue)"
restore; check "R12 once restored, the old release is open with all the work" "0 $untouched open" "$(erp reopen) $(state) $(closed blue)"
check "R12 and the next maintenance release starts afresh" "0 $done_green" "$(erp maintenance erp:v2 snap-2) $(state)"
fail_it > /dev/null
check "R12 a corrected release completes it" "0 $done_green 1" "$(erp maintenance erp:v3 snap-1) $(state) $(grep -c 'migrate up' "$WORK/calls")"
fail_it > /dev/null; closed_at="$(cat "$WORK/state/closed-at")"
check "R12 a second failure still names the first snapshot and time" "1 1" "$(MIGRATE_EXIT=1 erp maintenance erp:v3 snap-9) $(said "$closed_at, .*Snapshot snap-1 is older")"
fail_it > /dev/null; cp "$WORK/db-migration" "$WORK/migrated-first"; MIGRATE_EXIT=1 erp maintenance erp:v3 snap-1 > /dev/null
check "R12 failed twice: the database of the first attempt is refused as well" "1 1" \
    "$(mv "$WORK/migrated-first" "$WORK/db-migration"; erp reopen) $(said 'Restore it first')"
fail_it > /dev/null; check "R12 a correction that does not start: still closed" "1 1 closed" "$(FAIL_ON='up -d --wait .*SLOT=green' erp maintenance erp:v3 snap-1) $(said 'STAYS CLOSED') $(closed blue)"
reset blue
check "R12 the new release does not work after the migration: still closed" "1 1 blue blue:w green:w phase:opening previous:none broken-rules:0 closed" \
    "$(BROKEN_AFTER=green erp maintenance erp:v2 snap-1) $(said 'STAYS CLOSED') $(state) $(closed blue)"
check "R12 and a repair opens it when it does" "0 $done_green" "$(erp reconcile) $(state)"
reset blue; BROKEN_AFTER=green erp maintenance erp:v2 snap-1 > /dev/null; KILL_AT='up -d --wait' erp maintenance erp:v3 snap-1 > /dev/null
check "R12 a correction killed before its migration is not opened by a repair" "1 blue blue:w green:- phase:migrating previous:none broken-rules:0 closed" "$(erp reconcile) $(state) $(closed blue)"
reset blue
check "R12 a migration that outlasts the wait: closed, and nothing beside it" "1 1 $shut" "$(STILL_MIGRATING=1 erp maintenance erp:v2 snap-1) $(said 'was not stopped') $(state) $(closed blue)"
check "R12 no second attempt and no reopening while it runs" "1 1 0" "$(erp maintenance erp:v3 snap-1) $(erp reopen) $(grep -cE '^(compose|stop|start)' "$WORK/calls")"
printf stopped > "$WORK/containers/erp-green-migrate-1"
check "R12 a repair completes the release once it has ended" "0 $done_green" "$(erp reconcile) $(state)"
reset blue; check "R12 reopen without a maintenance release" "1 1 $untouched" "$(erp reopen) $(said 'not closed by an unfinished') $(state)"
echo
fi

if [ "$PART" = R13 ]; then
echo "R13: a maintenance release killed part-way, then reconcile"
killed() { # $1 = the call to die at, $2 = the state after reconcile
    reset blue; KILL_AT="$1" erp maintenance erp:v2 snap-1 > /dev/null
    check "R13 killed at '$1': the script died there" KILLED "$(tail -1 "$WORK/calls")"
    check "R13 killed at '$1': after reconcile" "$2" "$(erp reconcile) $(state) $(closed blue)"
}
killed 'stop erp-blue-scheduler' "0 $untouched open"
killed 'close-site' "0 $untouched open"
killed 'nginx -t' "0 $untouched open"
killed 'save-cache' "0 $untouched open"
killed 'record-migration' "1 $shut"
check "R13 killed before the migration: reopen needs no restore" "0 $untouched open" "$(erp reopen) $(state) $(closed blue)"
killed 'wait erp-green-migrate' "0 $done_green closed"
killed 'record-schema' "0 $done_green closed"
killed 'clear-cache' "0 $done_green closed"
killed 'run --rm -T configure' "0 $done_green closed"
check "R13 and the release settings are applied by reconcile" 1 "$(grep -c '^compose green .*configure' "$WORK/calls")"
killed 'profile background up' "0 $done_green closed"
killed 'stop erp-blue-web' "0 $done_green closed"
reset blue; KILL_AT='wait erp-green-migrate' erp maintenance erp:v2 snap-1 > /dev/null
check "R13 a release started after that completes the earlier one, and says so" "1 1 $done_green" "$(erp release erp:v3) $(said 'has been completed instead') $(state)"
fail_it > /dev/null; restore; KILL_AT='open-site' erp reopen > /dev/null
check "R13 reopening killed part-way is finished by a repair" "0 $untouched open" "$(erp reconcile) $(state) $(closed blue)"
echo
fi

echo "part finished"
[ "$failed" -eq 0 ]
