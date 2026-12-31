#!/usr/bin/env bash
# Tests for how a deploy reaches the slots (VC-891): release-erp-slot.sh and send-release-image.sh on
# the runner, run-erp-slots.sh and refuse-live-slot.sh on the server, and the path the deploy
# workflows choose. `ssh` runs the command here, with sudo, systemd and docker as stubs.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.." || exit 1
REPO_ROOT="${REPO_ROOT:-$PWD}"
SCRIPTS="$REPO_ROOT/.github/scripts"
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
mkdir -p "$WORK/bin" "$WORK/home" "$WORK/scripts"
cp -R "$SCRIPTS/." "$WORK/scripts/"
# The steps that have their own tests only leave a trace here.
for f in check-boot-log sync-repo verify-site; do
    printf 'echo "%s $*" >> "$W/calls"\n[ "${FAIL_AT:-}" != %s ]\n' "$f" "$f" > "$WORK/scripts/remote/$f.sh"
done
sed -i.bak "s#DEPLOY_DIR=/opt/app .*#DEPLOY_DIR=$WORK/app#" "$WORK/scripts/release-erp-slot.sh"

cat > "$WORK/bin/ssh" <<'STUB'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -i | -p | -o) shift 2 ;; *) break ;; esac; done
shift
[[ "$*" != *poll* ]] || { n=$(($(cat "$W/polls" 2> /dev/null || echo 0) + 1)); echo "$n" > "$W/polls"; [ "$n" != "${ENDS_AT:-}" ] || { echo "line two" >> "$W/state/run.log"; echo 0 > "$W/state/run.status"; rm "$W/active"; }
    [[ " ${DROPPED:-} " != *" $n "* && "${DROPPED:-}" != all ]] || exit 255; }
exec bash -c "$*"
STUB
cat > "$WORK/bin/sudo" <<'STUB'
#!/usr/bin/env bash
echo "sudo: unable to resolve host secret-host-name" >&2
case "$1" in
    install) [ "$2 $3" != "-m 700" ] || { echo "install erp-slots" >> "$W/calls"; cat > "$W/erp-slots"; chmod +x "$W/erp-slots"; exit; } ;;
    docker) shift; exec docker "$@" ;;
    df) echo Filesystem; echo "x 1 1 ${DISK:-20000} 1% /"; exit ;;
esac
exec "$@"
STUB
cat > "$WORK/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
[ "$1" = is-active ] || { echo "systemctl $*" >> "$W/calls"; exit 0; }
[ -n "${BUSY:-}" ] || [ -e "$W/active" ]
STUB
# The command has ended by the first poll, or at poll ENDS_AT. A run that was killed leaves no result.
cat > "$WORK/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$W/calls"
[ -z "${NO_START:-}" ] || exit 1
[ -z "${KILLED:-}" ] || exit 0
[ -z "${ENDS_AT:-}" ] || { echo "line one" > "$W/state/run.log"; touch "$W/active"; exit 0; }
while [[ "$1" = --* ]]; do [[ "$1" != --setenv=* ]] || export "${1#--setenv=}"; shift; done
"$@"
STUB
cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
    "image inspect") echo 5000000000 ;;
    "image ls") printf 'sah-erp:%s\n' old one two ;;
    "image rm") echo "rm $3" >> "$W/calls" ;;
    "ps --all") [ -z "${NO_DOCKER:-}" ] || exit 1; cat "$W/ps" ;;
    "save "*) echo "image $2" ;;
    "load "*) [ -z "${NO_LOAD:-}" ] || exit 1; echo "load $(cat)" >> "$W/calls"; echo secret-from-docker ;;
esac
STUB
printf '#!/usr/bin/env bash\ncat\n' > "$WORK/bin/zstd"
printf '#!/usr/bin/env bash\n[ "$1" = -k ] && shift 2\nshift\nexec "$@"\n' > "$WORK/bin/timeout"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK"/bin/*
cat > "$WORK/fake-slots" <<'STUB'
#!/usr/bin/env bash
echo "erp-slots $* domain=$PUBLIC_DOMAIN" >> "$W/calls"
echo "line one"; echo "line two"
exit "${RESULT:-0}"
STUB
chmod +x "$WORK/fake-slots"

reset() {
    rm -rf "$WORK/active" "$WORK/state" "$WORK/app" "$WORK/polls" "$WORK/boot.service"
    mkdir -p "$WORK/state/blue" "$WORK/state/green" "$WORK/app"
    echo sah-erp:one > "$WORK/state/blue/image"; echo sah-erp:two > "$WORK/state/green/image"
    echo "SECRET=1" > "$WORK/home/env"
    : > "$WORK/calls"
}
run() { # $1 = script, then its arguments; env from the caller; prints the exit status
    local rc=0 script="$1"
    shift
    env W="$WORK" PATH="$WORK/bin:$PATH" STATE_DIR="$WORK/state" ERP_SLOTS="$WORK/fake-slots" BOOT_UNIT="$WORK/boot.service" DOCKER_ROOT=/ \
        PUBLIC_DOMAIN="${DOMAIN-erp.example.com}" POLL_INTERVAL=0 UPSTREAM="$WORK/upstream.conf" \
        bash "$WORK/scripts/$script" "$@" > "$WORK/out" 2>&1 || rc=$?
    cat "$WORK/out" >> "$WORK/all-output"
    echo "$rc"
}
release() { run release-erp-slot.sh "$1" sah-erp:new https://erp.invalid/r.git "$WORK/home/env" u host.invalid 22 staging "$WORK/key"; }
said() { grep -c -- "$1" "$WORK/out"; }
steps() { cut -d' ' -f1 "$WORK/calls" | tr '\n' ' ' | sed 's/ $//'; }

echo "S1: a release"
reset
check "S1 it succeeds" 0 "$(release release)"
check "S1 the steps run in order, and the site is verified last" \
    "check-boot-log sync-repo install systemctl systemctl systemd-run erp-slots verify-site" "$(steps)"
check "S1 the switch script gets the image and the public address" 1 "$(grep -cx 'erp-slots release sah-erp:new domain=erp.example.com' "$WORK/calls")"
check "S1 it runs as a unit of its own, so a lost SSH session cannot stop it" 1 "$(grep -c '^systemd-run --quiet --collect --unit=erp-slots-run ' "$WORK/calls")"
check "S1 what it printed is shown once" "1 1" "$(said '^line one$') $(said '^line two$')"
check "S1 the settings are in place, for the owner only, and not left in the home folder" "SECRET=1 -rw------- gone" \
    "$(cat "$WORK/app/.env") $(ls -l "$WORK/app/.env" | cut -c1-10) $([ -e "$WORK/home/env" ] && echo left || echo gone)"
check "S1 the switch script on the server is this release's" yes "$(cmp -s "$WORK/erp-slots" "$SCRIPTS/remote/erp-slots.sh" && echo yes || echo no)"
check "S1 a reboot repairs an unfinished switch" "1 1 1" \
    "$(grep -cx "ExecStart=$WORK/fake-slots reconcile" "$WORK/boot.service") $(grep -cx 'Environment=PUBLIC_DOMAIN=erp.example.com' "$WORK/boot.service") $(grep -c '^systemctl enable .*boot.service' "$WORK/calls")"
check "S1 the site is verified with the slots in mind" 1 "$(grep -cE '^verify-site .* https://erp.example.com 900 15 slots$' "$WORK/calls")"

echo "S2: a release that does not succeed"
reset; check "S2 a failed switch fails the deploy, and is not verified" "yes 1 0" "$([ "$(RESULT=1 release release)" != 0 ] && echo yes) $(said 'did not succeed') $(grep -c '^verify-site' "$WORK/calls")"
check "S2 and what it printed is shown" 1 "$(said '^line two$')"
reset; check "S2 a run that was killed is not taken for a success" "1 1 0" "$(KILLED=1 release release) $(said 'ended without a result') $(grep -c '^verify-site' "$WORK/calls")"
reset; check "S2 an old result is not taken for this run's" "1 1" "$(echo 0 > "$WORK/state/run.status"; KILLED=1 release release) $(said 'ended without a result')"
reset; check "S2 a site that fails its check fails the deploy" 1 "$(FAIL_AT=verify-site release release)"
reset; check "S2 a boot log that would be lost stops it before anything changes" "1 check-boot-log" "$(FAIL_AT=check-boot-log release release) $(steps)"
reset; check "S2 a checkout that cannot be updated stops it" "1 check-boot-log sync-repo" "$(FAIL_AT=sync-repo release release) $(steps)"
reset; check "S2 an earlier run that is still going stops it" "1 1 0" "$(BUSY=1 release release) $(said 'still changing the slots') $(grep -c '^erp-slots' "$WORK/calls")"
reset; check "S2 a unit that does not start" "1 1" "$(NO_START=1 release release) $(said 'could not be started')"
reset; check "S2 no public address" "yes 0" "$([ "$(DOMAIN='' release release)" != 0 ] && echo yes) $(grep -c . "$WORK/calls")"
reset; check "S2 a public address that is not a hostname" "1 0" "$(DOMAIN='x y' release release) $(grep -c '^erp-slots' "$WORK/calls")"
reset; check "S2 an unknown command" "1 0" "$(release reboot) $(grep -c . "$WORK/calls")"

echo "S3: following it over a bad connection"
reset; check "S3 a few lost polls do no harm" "0 1" "$(DROPPED='1 2 3' release release) $(said '^line two$')"
reset; check "S3 a run of many polls is followed to its end, each line shown once" "0 1 1 6" \
    "$(ENDS_AT=6 release release) $(said '^line one$') $(said '^line two$') $(cat "$WORK/polls")"
reset; check "S3 lost polls are counted in a row, not in total" "0 1" \
    "$(MAX_MISSES=3 ENDS_AT=9 DROPPED='1 2 4 5 7 8' release release) $(said '^line two$')"
reset; check "S3 a server that stops answering ends the job, with the run left alone" "1 1 1" "$(DROPPED=all release release) $(said 'was not stopped') $(grep -c '^erp-slots' "$WORK/calls")"
reset
check "S3 a run that outlasts the job is left alone" "1 1" "$(FOLLOW_SECONDS=0 release release) $(said 'goes on, on the server')"

echo "S4: rollback, repair and retiring the old container"
for command in rollback reconcile reopen; do
    reset
    check "S4 $command: no new release files or settings, and the site is verified" "0 install systemctl systemctl systemd-run erp-slots verify-site" "$(release "$command") $(steps)"
    check "S4 $command: the switch script gets no image" 1 "$(grep -cx "erp-slots $command domain=erp.example.com" "$WORK/calls")"
done
reset; check "S4 retire-legacy" "0 install systemctl systemctl systemd-run erp-slots" "$(release retire-legacy) $(steps)"

echo "S4b: a maintenance release"
reset; check "S4b it takes the steps of a release, with the snapshot" "0 check-boot-log sync-repo install systemctl systemctl systemd-run erp-slots verify-site 1" \
    "$(SNAPSHOT_ID=snap-1 release maintenance) $(steps) $(grep -cx 'erp-slots maintenance sah-erp:new snap-1 domain=erp.example.com' "$WORK/calls")"
for bad in '' 'x y' 'x;reboot' '1'; do
    reset; check "S4b '$bad' is not a snapshot: nothing is sent" "1 0" "$(SNAPSHOT_ID="$bad" release maintenance) $(grep -c . "$WORK/calls")"
done
reset; check "S4b a snapshot id does not reach a normal release" "0 1" "$(SNAPSHOT_ID=snap-1 release release) $(grep -cx 'erp-slots release sah-erp:new domain=erp.example.com' "$WORK/calls")"

echo "S5: sending the image"
send() { run send-release-image.sh sah-erp:new u host.invalid 22 "$WORK/key"; }
reset; check "S5 it arrives" "0 1" "$(send) $(grep -cx 'load image sah-erp:new' "$WORK/calls")"
check "S5 only images of neither slot are removed first" "rm sah-erp:old" "$(grep '^rm' "$WORK/calls")"
reset; check "S5 too little disk: nothing is sent" "1 1 0" "$(DISK=8999 send) $(said '8999 MB of disk free, 9000 needed') $(grep -c '^load' "$WORK/calls")"
reset; check "S5 a server that does not take it fails the deploy" "1 1" "$(NO_LOAD=1 send) $(said 'did not take the image')"
reset; check "S5 just enough disk" 0 "$(DISK=9000 send)"
reset; check "S5 an earlier run is still going: no image is removed or sent" "1 0" "$(BUSY=1 send) $(grep -cE '^(rm|load)' "$WORK/calls")"
check "S5 the server's host name and Docker's output stay out of the public log" 0 "$(grep -cE 'secret-(host|from)' "$WORK/all-output")"

echo "S6: an in-place deploy is refused once the site runs in a slot"
refuse() { # $1 = port, then the containers; prints the exit status and what happened to the env file
    printf 'upstream erp_active {\n    server 127.0.0.1:%s;\n}\n' "$1" > "$WORK/upstream.conf"
    [ "$1" != none ] || rm "$WORK/upstream.conf"
    shift
    printf '%s\n' "$@" > "$WORK/ps"
    echo "SECRET=1" > "$WORK/home/env"
    echo "$(run remote/refuse-live-slot.sh "$WORK/home/env") $([ -e "$WORK/home/env" ] && echo kept || echo deleted)"
}
reset
check "S6 a server that never had slots" "0 kept" "$(refuse none 'docker-frappe-1 running')"
check "S6 one that has the upstream file only" "0 kept" "$(refuse 8000 'docker-frappe-1 running')"
check "S6 an empty server" "0 kept" "$(refuse none '')"
check "S6 the old container is broken, and there were never slots" "0 kept" "$(refuse 8000 'docker-frappe-1 restarting')"
check "S6 back on the old container" "0 kept" "$(refuse 8000 'docker-frappe-1 running' 'erp-green-web-1 exited')"
check "S6 green is live" "1 deleted" "$(refuse 8001 'docker-frappe-1 exited')"
check "S6 blue is live" "1 deleted" "$(refuse 8000 'docker-frappe-1 exited' 'erp-blue-web-1 running')"
check "S6 a slot runs beside the old container" "1 deleted" "$(refuse 8000 'docker-frappe-1 running' 'erp-green-web-1 running')"
check "S6 blue is live but has stopped" "1 deleted" "$(refuse 8000 'docker-frappe-1 exited' 'erp-blue-web-1 exited')"
check "S6 Docker does not answer" "1 deleted" "$(NO_DOCKER=1 refuse 8000 'docker-frappe-1 running')"

echo "S7: the path each deploy workflow takes"
choose() { # $1 = workflow, $2 = release_mode, $3 = strategy
    local rc=0
    awk '/^      - name: Choose the release path/ { b = 1; next } b && /^      - |^$/ { exit } b && r { sub(/^          /, ""); print } b && /^        run: \|/ { r = 1 }' \
        "$REPO_ROOT/.github/workflows/$1" > "$WORK/choose"
    : > "$WORK/chosen"
    SNAPSHOT_ID="${SNAPSHOT_ID:-}" RELEASE_MODE="$2" DEPLOY_STRATEGY="$3" GITHUB_OUTPUT="$WORK/chosen" bash -e "$WORK/choose" > /dev/null 2>&1 || rc=$?
    echo "$rc $(cat "$WORK/chosen")"
}
condition() { # $1 = workflow, $2 = step
    awk -v step="      - name: $2" '$0 == step { b = 1; next } b && /^      - / { exit } b && /^        if:/ { sub(/^        if: /, ""); print }' "$REPO_ROOT/.github/workflows/$1"
}
for wf in deploy-staging.yml deploy-prod.yml; do
    check "S7 $wf: releases in place until it is switched on" "      DEPLOY_STRATEGY: inplace" "$(grep -E '^ +DEPLOY_STRATEGY:' "$REPO_ROOT/.github/workflows/$wf")"
    check "S7 $wf: a normal release follows DEPLOY_STRATEGY" "0 path=in-place 0 path=release" "$(choose $wf normal inplace) $(choose $wf normal bluegreen)"
    check "S7 $wf: an unknown strategy or mode stops" "1  1 " "$(choose $wf normal blue) $(choose $wf reboot bluegreen)"
    check "S7 $wf: maintenance needs a snapshot, and is refused while deploys are in place" "1  1  0 path=maintenance" \
        "$(choose $wf maintenance bluegreen) $(SNAPSHOT_ID=snap-1 choose $wf maintenance inplace) $(SNAPSHOT_ID=snap-1 choose $wf maintenance bluegreen)"
    for mode in reopen rollback reconcile retire-legacy in-place; do
        check "S7 $wf: $mode, whatever the strategy" "0 path=$mode 0 path=$mode" "$(choose $wf $mode inplace) $(choose $wf $mode bluegreen)"
    done
    is="steps.path.outputs.path =="
    check "S7 $wf: the image is built and sent for a slot release only" "$is 'release' || $is 'maintenance' $is 'release' || $is 'maintenance'" "$(condition $wf 'Build the release image') $(condition $wf 'Send the release image')"
    check "S7 $wf: settings are uploaded only for a run that installs them" "$is 'release' || $is 'maintenance' || $is 'in-place'" "$(condition $wf 'Transfer environment file')"
    check "S7 $wf: exactly one of the two deploy steps runs" "$is 'in-place' steps.path.outputs.path != 'in-place'" \
        "$(condition $wf 'Deploy application') $(condition $wf 'Release, roll back or repair the slots')"
    check "S7 $wf: the image is built before any credential is fetched" yes \
        "$(awk '/name: Build the release image/ { b = NR } /name: (Setup AWS CLI|Configure AWS credentials)/ && !c { c = NR } END { print (b && c && b < c) ? "yes" : "no" }' "$REPO_ROOT/.github/workflows/$wf")"
done
check "S7 staging and production install their own branch of sah_crm" "staging main" \
    "$(for wf in deploy-staging.yml deploy-prod.yml; do sed -nE 's/.*build-release-image\.sh "\$ERP_IMAGE" ([a-z]+)$/\1/p' "$REPO_ROOT/.github/workflows/$wf"; done | xargs)"
check "S7 production refuses a reviewed migration without a staging rehearsal, before it builds; staging makes it" "1 0" \
    "$(for wf in deploy-prod.yml deploy-staging.yml; do grep -A 8 'name: Build the release image' "$REPO_ROOT/.github/workflows/$wf" | grep -B 1 'build-release-image.sh' | grep -c 'release_compat.py docker/release-compat.json --all-rehearsed'; done | xargs)"
check "S7 dev has no slots" 0 "$(grep -cE 'erp-slot|DEPLOY_STRATEGY' "$REPO_ROOT/.github/workflows/deploy-dev.yml")"

echo "-----------------------------------------"
echo "passed: $passed   failed: $failed"
[ "$failed" -eq 0 ]
