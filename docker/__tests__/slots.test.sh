#!/usr/bin/env bash
#
# Tests for the blue-green slots (VC-891): docker/compose.shared.yml, docker/compose.slot.yml,
# docker/slot.sh and docker/slot_serve.py.
#
# The Compose files are read as YAML and slot.sh runs against stubs, so no container starts here.
# .github/scripts/check-release-slots.sh runs two real slots in erp-release-image.yml.
#
# REPO_ROOT can be overridden to run the same assertions against another checkout.
#
# Run:  bash docker/__tests__/slots.test.sh
# Exit: 0 = all pass, 1 = a failure

set -uo pipefail

REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
D="$REPO_ROOT/docker"

passed=0
failed=0
check() { # description, expected, actual
    if [ "$2" = "$3" ]; then
        echo "  PASS $1"; passed=$((passed + 1))
    else
        echo "  FAIL $1 (expected '$2', got '$3')"; failed=$((failed + 1))
    fi
}

for f in compose.shared.yml compose.slot.yml slot.sh slot_serve.py; do
    [ -f "$D/$f" ] || { echo "  FAIL docker/$f: file missing"; echo "passed: 0   failed: 1"; exit 1; }
done

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

to_json() { ruby -ryaml -rjson -e 't = File.read(ARGV[0]); puts JSON.generate(YAML.respond_to?(:unsafe_load) ? YAML.unsafe_load(t) : YAML.load(t))' "$1"; }
to_json "$D/compose.slot.yml" > "$WORK/slot.json"
to_json "$D/compose.shared.yml" > "$WORK/shared.json"
to_json "$D/docker-compose.yml" > "$WORK/old.json"
q() { # $1 = slot|shared|old, $2 = Python expression over c (the file) and s (its services)
    python3 -c '
import json, sys
c = json.load(open(sys.argv[1])); s = c["services"]
v = eval(sys.argv[2])
print(" ".join(map(str, v)) if isinstance(v, (list, tuple)) else v)' "$WORK/$1.json" "$2" 2>&1 | tail -1
}

echo "S1: an inactive slot has no background process"
check "S1 slot: without a profile, only the cache and the web server start" "cache web" \
    "$(q slot 'sorted(n for n in s if not s[n].get("profiles"))')"
check "S1 slot: the background profile is the four that consume, schedule or push" "files-push scheduler socketio worker" \
    "$(q slot 'sorted(n for n in s if s[n].get("profiles") == ["background"])')"
check "S1 slot: configure is a one-shot of its own" "['configure'] no" "$(q slot '[s["configure"]["profiles"], s["configure"]["restart"]]')"
check "S1 slot: each service runs its own role" "True" \
    "$(q slot 'all(s[n]["command"] == ["bash", "/home/frappe/release/slot.sh", n] for n in s if n != "cache")')"
check "S1 slot: a worker gets longer than Frappe's longest job (1500s) to finish" 26m "$(q slot 's["worker"]["stop_grace_period"]')"
echo

echo "S2: the slots share the queue and nothing else in Redis"
check "S2 slot: the cache is on the slot's own network only" slot "$(q slot 's["cache"]["networks"]')"
check "S2 slot: every ERP container reaches both networks" "True" "$(q slot 'all(s[n]["networks"] == ["slot", "shared"] for n in s if n != "cache")')"
check "S2 slot: every ERP container uses this slot's cache and the shared queue" "True" \
    "$(q slot 'all(s[n]["environment"]["FRAPPE_REDIS_CACHE"] == "redis://cache:6379" and s[n]["environment"]["FRAPPE_REDIS_QUEUE"] == "redis://queue:6379" for n in s if n != "cache")')"
check "S2 slot: the shared network is the shared project's" "True erp-shared erp-shared" \
    "$(q slot '[c["networks"]["shared"]["external"], c["networks"]["shared"]["name"]]') $(q shared 'c["networks"]["shared"]["name"]')"
check "S2 shared: the queue survives a restart, on a named volume" "redis-server --appendonly yes ['queue-data:/data'] erp-queue-data" \
    "$(q shared 's["queue"]["command"] + [s["queue"]["volumes"], c["volumes"]["queue-data"]["name"]]')"
check "S2 shared: holds only the queue" queue "$(q shared 'list(s)')"
check "S2 both: Redis is docker-compose.yml's pin" "$(q old 's["redis"]["image"]') $(q old 's["redis"]["image"]')" \
    "$(q slot 's["cache"]["image"]') $(q shared 's["queue"]["image"]')"
echo

echo "S3: a slot cannot be reached from outside, or lose or replace the site's data"
check "S3 slot: only the web server is published, on loopback" "web ['127.0.0.1:\${SLOT_PORT:?SLOT_PORT must be set}:8000']" \
    "$(q slot '[x for n in s if s[n].get("ports") for x in (n, s[n]["ports"])]')"
check "S3 shared: the queue is not published" "True" "$(q shared 'not s["queue"].get("ports")')"
check "S3 slot: the site volume is the existing one, external" "True docker_frappe-site-data" \
    "$(q slot '[c["volumes"]["site-data"]["external"], c["volumes"]["site-data"]["name"]]')"
check "S3 slot: it is the only volume" site-data "$(q slot 'list(c["volumes"])')"
check "S3 slot: each ERP container mounts the site folder in place, and nothing else" "True" \
    "$(q slot 'all(s[n]["volumes"] == [{"type": "volume", "source": "site-data", "target": "/home/frappe/frappe-bench/sites/${SITE_NAME:?SITE_NAME must be set}", "volume": {"subpath": "${SITE_NAME}"}}] for n in s if n != "cache")')"
check "S3 slot: every container of both projects logs to journald under one tag" "True True" \
    "$(for f in slot shared; do q "$f" 'all(s[n]["logging"] == {"driver": "journald", "options": {"tag": "erp"}} for n in s)'; done | tr '\n' ' ' | sed 's/ $//')"
check "S3 slot: the encryption key is required" "True" \
    "$(q slot 'all(s[n]["environment"]["ENCRYPTION_KEY"].startswith("${FRAPPE_ENCRYPTION_KEY:?") for n in s if n != "cache")')"
check "S3 slot: a missing image is never looked up in a registry" "True" "$(q slot 'all(s[n]["pull_policy"] == "never" for n in s if n != "cache")')"
check "S3 slot: the bucket keys reach only the file push" files-push "$(q slot '[n for n in s if any(k.startswith("BUCKET_") for k in s[n].get("environment", {}))]')"
check "S3 slot: the sign-in secret reaches only configure" configure "$(q slot '[n for n in s if "FRAPPE_MS_CLIENT_SECRET" in s[n].get("environment", {})]')"
check "S3 slot: configure gets every sign-in setting docker-compose.yml passes" \
    "$(q old 'sorted(e.split("=")[0] for e in s["frappe"]["environment"] if e.startswith("FRAPPE_"))')" \
    "$(q slot 'sorted(e for e in s["configure"]["environment"] if e.startswith("FRAPPE_") and "REDIS" not in e)')"
echo

echo "S4: slot.sh joins an existing site and never changes one"
code="$(grep -vE '^[[:space:]]*#' "$D/slot.sh")"
check "S4 slot.sh: never creates, installs, restores or fetches" 0 "$(grep -cE 'new-site|install-app|restore|fetch-from-bucket|reinstall' <<< "$code")"
BENCH="$WORK/bench"
SITE="$BENCH/sites/erp.example.com"
mkdir -p "$SITE" "$BENCH/env/bin" "$WORK/bin" "$WORK/release"
cat > "$BENCH/env/bin/python" <<'STUB'
#!/usr/bin/env bash
echo "$PWD|$*" >> "$CALLS"
[ -z "${FAIL_ON:-}" ] || [[ "$*" != *"$FAIL_ON"* ]]
STUB
printf '#!/usr/bin/env bash\necho "$PWD|node $*" >> "$CALLS"\n' > "$WORK/bin/node"
printf '#!/usr/bin/env bash\necho "sleep $*" >> "$CALLS"\n[ "$1" = infinity ] || kill -TERM "$PPID"\n' > "$WORK/bin/sleep"
printf '#!/usr/bin/env bash\necho push >> "$CALLS"\nexit "${PUSH_RC:-0}"\n' > "$WORK/push"
chmod +x "$BENCH/env/bin/python" "$WORK/bin/"* "$WORK/push"
KEY="throwaway-key-for-this-test"
reset() {
    printf '{"db_name": "erp", "encryption_key": "%s"}' "$KEY" > "$SITE/site_config.json"
    printf '{"live_reload": true, "webserver_port": 8000}' > "$BENCH/sites/common_site_config.json"
    echo "1 2 0:1 / $SITE rw - ext4 /dev/x rw" > "$WORK/mounts"
}
slot() { # $1 = role; env from the caller; prints the exit status
    local rc=0
    : > "$WORK/calls"
    env SITE_NAME=erp.example.com DB_HOST=db.invalid DB_PORT=3306 ENCRYPTION_KEY="${WITH_KEY-$KEY}" \
        FRAPPE_REDIS_CACHE=redis://cache:6379 FRAPPE_REDIS_QUEUE=redis://queue:6379 \
        BENCH_DIR="$BENCH" RELEASE_DIR="$WORK/release" PUSH_SCRIPT="$WORK/push" MOUNTINFO="$WORK/mounts" \
        CALLS="$WORK/calls" PATH="$WORK/bin:$PATH" bash "$D/slot.sh" "$1" > "$WORK/out" 2>&1 || rc=$?
    echo "$rc"
}
calls() { sed "s#$WORK#W#g" "$WORK/calls" | tr '\n' ';'; }
reset
for want in \
    "web W/bench/sites|W/release/slot_serve.py;" \
    "worker W/bench/sites|-m frappe.utils.bench_helper frappe worker;" \
    "scheduler W/bench/sites|-m frappe.utils.bench_helper frappe schedule;" \
    "socketio W/bench/sites|node W/bench/apps/frappe/socketio.js;"; do
    check "S4 slot.sh: ${want%% *} starts exactly its own process" "0 ${want#* }" "$(slot "${want%% *}") $(calls)"
done
check "S4 slot.sh: an unknown role is refused" "1 " "$(slot everything) $(calls)"
conf() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$BENCH/sites/common_site_config.json" "$1"; }
check "S4 slot.sh: the common config points at this slot's cache and the shared queue" "redis://cache:6379 redis://queue:6379 redis://queue:6379" \
    "$(conf redis_cache) $(conf redis_queue) $(conf redis_socketio)"
check "S4 slot.sh: and at the database, the site and port 443" "db.invalid 3306 erp.example.com 443" \
    "$(conf db_host) $(conf db_port) $(conf default_site) $(conf webserver_port)"
check "S4 slot.sh: and lets jobs wait while a switch has paused the workers" 10000 "$(conf max_queued_jobs)"
check "S4 slot.sh: and keeps what the image had set" True "$(conf live_reload)"
before="$(cat "$SITE/site_config.json")"
refused() { check "S4 slot.sh: $1" "1 " "$(slot web) $(calls)"; }
WITH_KEY=another-key refused "a site with another key is refused"
check "S4 slot.sh: and neither key is printed" 0 "$(grep -cE "another-key|$KEY" "$WORK/out")"
check "S4 slot.sh: and the site's key is left alone" "$before" "$(cat "$SITE/site_config.json")"
echo '{"db_name": "erp"}' > "$SITE/site_config.json"
refused "a site without a key is refused"
check "S4 slot.sh: and no key is written" 0 "$(grep -c encryption_key "$SITE/site_config.json")"
rm "$SITE/site_config.json"; refused "an empty volume is refused"
check "S4 slot.sh: and no site is created" "" "$(ls -A "$SITE")"
reset; : > "$WORK/mounts"; refused "a site folder that is not a mount is refused"
reset; mv "$SITE" "$WORK/elsewhere"; ln -s "$WORK/elsewhere" "$SITE"; refused "a symlinked site folder is refused"
rm "$SITE"; mv "$WORK/elsewhere" "$SITE"; reset
echo

echo "S5: the file push and the release settings"
push() { FILES_BACK_UP_HOURS="$1" BUCKET_NAME="${2-bucket}" slot files-push; }
check "S5 files-push: pushes at once, then waits the interval" "0 push;sleep 7200;" "$(push 2) $(calls)"
check "S5 files-push: a failed push is reported and the loop goes on" "0 push;sleep 3600; 1" \
    "$(PUSH_RC=1 push 1) $(calls) $(grep -c '^WARNING: the push to S3 failed' "$WORK/out")"
check "S5 files-push: 'off' pushes nothing and says so" "0 sleep infinity; 1" "$(push off) $(calls) $(grep -c 'NOT being backed up' "$WORK/out")"
for hours in "" 0 25 08 1.5; do
    check "S5 files-push: '$hours' hours is refused" "1 " "$(push "$hours") $(calls)"
done
check "S5 files-push: no bucket is refused" "1 " "$(push 1 "") $(calls)"
P='W/bench/sites|-m frappe.utils.bench_helper frappe --site erp.example.com'
R='W/bench/sites|W/release'
settings="$P set-config host_name https://erp.example.com;$P set-config webserver_port 443;$P set-config developer_mode 0;$P enable-scheduler;$R/configure_mcp.py erp.example.com;$R/configure_2fa.py erp.example.com;$R/configure_microsoft_login.py erp.example.com;"
check "S5 configure: applies every setting once" "0 $settings" "$(SITE_URL=erp.example.com/ slot configure) $(calls)"
for part in host_name enable-scheduler configure_mcp configure_2fa configure_microsoft_login; do
    check "S5 configure: when $part fails, the rest still runs and the run fails" "1 $settings" \
        "$(FAIL_ON=$part SITE_URL=https://erp.example.com slot configure) $(calls)"
done
echo

echo "S5b: the database migration"
check "S5b compose: it has a profile of its own and is never started again" "['migrate'] no" "$(q slot '[s["migrate"]["profiles"], s["migrate"]["restart"]]')"
check "S5b slot.sh: only the migrate role migrates" "$(printf '%s\n' 'migrate_database() {' 'migrate || status=1' 'migrate_database ;;')" \
    "$(grep migrate <<< "$code" | grep -v 'Usage' | sed -E 's/.*(migrate \|\|)/\1/; s/.*(migrate_database ;;)/\1/')"
migration="$P migrate;$R/configure_mcp.py erp.example.com;"
check "S5b migrate: the database, then the MCP endpoint off" "0 $migration" "$(slot migrate) $(calls)"
check "S5b migrate: a migration that fails is reported, and MCP is still switched off" "1 $migration" "$(FAIL_ON='erp.example.com migrate' slot migrate) $(calls)"
check "S5b migrate: MCP left on is a failure" "1 $migration" "$(FAIL_ON=configure_mcp slot migrate) $(calls)"
echo

echo "S6: the web server runs without Werkzeug's debugger"
mkdir -p "$WORK/py/werkzeug" "$WORK/py/frappe"
: > "$WORK/py/werkzeug/__init__.py"; : > "$WORK/py/frappe/__init__.py"
echo 'def run_simple(*a, **k): print(a, sorted(k.items()))' > "$WORK/py/werkzeug/serving.py"
cat > "$WORK/py/frappe/app.py" <<'STUB'
def serve(port, no_reload, site, sites_path):
    from werkzeug.serving import run_simple
    run_simple("0.0.0.0", port, site, use_reloader=not no_reload, use_debugger=True, use_evalex=True, threaded=True)
STUB
check "S6 slot_serve.py: port 8000, this site, threads on; debugger, console and reloader off" \
    "('0.0.0.0', 8000, 'erp.example.com') [('threaded', True), ('use_debugger', False), ('use_evalex', False), ('use_reloader', False)]" \
    "$(SITE_NAME=erp.example.com PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$WORK/py" python3 "$D/slot_serve.py" 2>&1 | tail -1)"
echo

echo "-----------------------------------------"
echo "passed: $passed   failed: $failed"
[ "$failed" -eq 0 ]
