#!/usr/bin/env bash
#
# Tests for the ERP release image (VC-891): docker/Dockerfile, docker/.dockerignore,
# .github/scripts/build-release-image.sh and the secret scan in check-release-image.sh.
#
# docker and git are stubs, so nothing is built or downloaded here. The real build, and the checks
# that need one, run in .github/workflows/erp-release-image.yml.
#
# REPO_ROOT can be overridden to run the same assertions against another checkout.
#
# Run:  bash docker/__tests__/release-image.test.sh
# Exit: 0 = all pass, 1 = a failure

set -uo pipefail

REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
DOCKERFILE="$REPO_ROOT/docker/Dockerfile"
IGNORE="$REPO_ROOT/docker/.dockerignore"
BUILD="$REPO_ROOT/.github/scripts/build-release-image.sh"
CHECK="$REPO_ROOT/.github/scripts/check-release-image.sh"

passed=0
failed=0
check() { # description, expected, actual
    if [ "$2" = "$3" ]; then
        echo "  PASS $1"; passed=$((passed + 1))
    else
        echo "  FAIL $1 (expected '$2', got '$3')"; failed=$((failed + 1))
    fi
}

for f in "$DOCKERFILE" "$IGNORE" "$BUILD" "$CHECK"; do
    [ -f "$f" ] || { echo "  FAIL ${f#"$REPO_ROOT"/}: file missing"; echo "passed: 0   failed: 1"; exit 1; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

instructions="$(grep -vE '^[[:space:]]*#' "$DOCKERFILE" | awk '{ if (sub(/[[:space:]]*\\$/, "")) printf "%s ", $0; else print }')"

echo "T1: nothing private can reach the image"
rules="$(grep -vE '^[[:space:]]*(#|$)' "$IGNORE")"
check "T1 .dockerignore: everything is excluded first" '*' "$(head -1 <<< "$rules")"
check "T1 .dockerignore: after that, only plain file names are let in" "" \
    "$(tail -n +2 <<< "$rules" | grep -vE '^![A-Za-z0-9_-]+\.(sh|py|json)$')"
copied="$(grep -E '^(COPY|ADD) ' <<< "$instructions" | awk '{ for (i = 2; i < NF; i++) print $i }' | sort)"
check "T1 Dockerfile: copies exactly the files .dockerignore lets in" \
    "$(tail -n +2 <<< "$rules" | tr -d '!' | sort)" "$copied"
check "T1 Dockerfile: every copied file exists" "" \
    "$(while read -r f; do [ -f "$REPO_ROOT/docker/$f" ] || echo "$f"; done <<< "$copied")"
check "T1 Dockerfile: no secret-shaped ARG or ENV" 0 \
    "$(grep -E '^(ARG|ENV) ' <<< "$instructions" | grep -ciE 'password|secret|key|token')"
check "T1 Dockerfile: never creates, migrates or fetches a site" 0 \
    "$(grep -cE 'new-site|migrate|install-app|fetch-from-bucket' <<< "$instructions")"
echo

echo "T2: each app is installed at its own pin"
run="$(grep -E '^RUN set -eu; ' <<< "$instructions" | tr ';' '\n')"
check "T2 Dockerfile: no ARG has a default, so an unpinned build fails" 0 "$(grep -cE '^ARG [A-Z_]+=' <<< "$instructions")"
check "T2 Dockerfile: the base image is the one the build script passes" 'FROM ${BENCH_IMAGE}' "$(grep '^FROM ' <<< "$instructions")"
for want in \
    'bench init .*--frappe-branch "\$FRAPPE_REF" frappe-bench' \
    'bench get-app .*--branch "\$ERPNEXT_REF" https://github.com/frappe/erpnext( |$)' \
    'bench get-app .*--branch "\$HRMS_REF" https://github.com/frappe/hrms( |$)' \
    'bench get-app .*--branch "\$SAH_CRM_BRANCH" "\$SAH_CRM_REPO"( |$)' \
    'test "\$\(git -C apps/sah_crm rev-parse HEAD\)" = "\$SAH_CRM_SHA"'; do
    check "T2 Dockerfile: $want" 1 "$(grep -cE "$want" <<< "$run")"
done
check "T2 Dockerfile: no other app is installed" 4 "$(grep -cE 'bench (init|get-app)' <<< "$run")"
check "T2 Dockerfile: no install failure is swallowed" 0 "$(grep -cF '||' <<< "$run")"
check "T2 Dockerfile: no scheduled bench backup (it would copy the key into the bucket)" 1 "$(grep -c 'bench init .*--no-backups' <<< "$run")"
echo

echo "T3: build-release-image.sh passes the versions the repository already holds"
cat > "$WORK/bin/git" <<'STUB'
#!/usr/bin/env bash
[ "$1" = ls-remote ] && [ -z "${NO_BRANCH:-}" ] && printf '%040d\t%s\n' 7 "$3"
exit 0
STUB
cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1 ${2:-}" in
    "image inspect") printf '%s\n' "${IMAGE_ENV:-PATH=/usr/bin}" ;;
    "history "*)     printf '%s\n' "${IMAGE_HISTORY:-RUN true}" ;;
    "run "*)         cat > /dev/null; echo IN-IMAGE ;;
    *)               printf '%s\n' "$@" > "$T3_ARGS" ;;
esac
STUB
chmod +x "$WORK/bin/git" "$WORK/bin/docker"
build() { # $1 = repository root; prints the exit status
    local rc=0
    rm -f "$WORK/args"
    PATH="$WORK/bin:$PATH" T3_ARGS="$WORK/args" REPO_ROOT="$1" bash "$BUILD" erp:test staging > "$WORK/out" 2>&1 || rc=$?
    echo "$rc"
}
pin_in_init() { grep -E "^$1=" "$REPO_ROOT/docker/init.sh" | sed -E 's/.*:-([^}]*)\}.*/\1/'; }
check "T3 build: succeeds" 0 "$(build "$REPO_ROOT")"
for var in FRAPPE_REF ERPNEXT_REF HRMS_REF; do
    check "T3 build: $var is init.sh's pin" 1 "$(grep -cxF "$var=$(pin_in_init "$var")" "$WORK/args")"
done
check "T3 build: the base image is docker-compose.yml's, with its digest" 1 \
    "$(grep -cxF "BENCH_IMAGE=$(grep -m1 -oE 'frappe/bench:[^ ]+' "$REPO_ROOT/docker/docker-compose.yml")" "$WORK/args")"
check "T3 build: sah_crm is the branch's commit" "1 1" \
    "$(grep -cxF 'SAH_CRM_BRANCH=staging' "$WORK/args") $(grep -cxE 'SAH_CRM_SHA=0{39}7' "$WORK/args")"
check "T3 build: every ARG of the Dockerfile is passed, and nothing else" \
    "$(grep -E '^ARG ' <<< "$instructions" | awk '{ print $2 }' | sort)" \
    "$(grep -oE '^[A-Z_]+=' "$WORK/args" | tr -d '=' | sort)"
check "T3 build: the build context is docker/" "$REPO_ROOT/docker" "$(tail -1 "$WORK/args")"

variant() { # $1 = file under docker/, $2 = sed expression; prints exit status and whether docker ran
    rm -rf "$WORK/repo"
    mkdir -p "$WORK/repo/docker"
    cp "$REPO_ROOT/docker/init.sh" "$REPO_ROOT/docker/docker-compose.yml" "$WORK/repo/docker/"
    sed "$2" "$REPO_ROOT/docker/$1" > "$WORK/repo/docker/$1"
    echo "$(build "$WORK/repo") $([ -f "$WORK/args" ] && echo built || echo refused)"
}
check "T3 build: a pin that is a branch is refused" "1 refused" "$(variant init.sh 's/:-v16\.[0-9.]*}/:-version-16}/')"
check "T3 build: a missing pin is refused" "1 refused" "$(variant init.sh '/^HRMS_REF=/d')"
check "T3 build: a pin assigned twice is refused" "1 refused" "$(variant init.sh 's/^\(ERPNEXT_REF=.*\)$/\1\
ERPNEXT_REF="${ERPNEXT_REF:-v16.1.0}"/')"
check "T3 build: a base image without a digest is refused" "1 refused" "$(variant docker-compose.yml 's/@sha256:[0-9a-f]*//')"
check "T3 build: an unknown sah_crm branch is refused" "1 refused" \
    "$(NO_BRANCH=1 build "$REPO_ROOT") $([ -f "$WORK/args" ] && echo built || echo refused)"
echo

echo "T4: check-release-image.sh refuses an image that carries a secret, without printing it"
scan() { # env from the caller; prints: exit status, whether the in-image checks ran
    local rc=0
    PATH="$WORK/bin:$PATH" bash "$CHECK" erp:test > "$WORK/out" 2>&1 || rc=$?
    echo "$rc $(grep -c IN-IMAGE "$WORK/out")"
}
check "T4 check: a clean image goes on to the in-image checks" "0 1" "$(scan)"
check "T4 check: a secret in the environment is refused" "1 0" "$(IMAGE_ENV='DB_PASSWORD=hunter2' scan)"
check "T4 check: its name is printed and its value is not" "1 0" \
    "$(grep -c DB_PASSWORD "$WORK/out") $(grep -c hunter2 "$WORK/out")"
check "T4 check: a secret passed as a build argument is refused" "1 0" \
    "$(IMAGE_HISTORY='RUN |1 FRAPPE_ENCRYPTION_KEY=hunter2 /bin/sh -c true' scan)"
echo

echo "-----------------------------------------"
echo "passed: $passed   failed: $failed"
[ "$failed" -eq 0 ]
