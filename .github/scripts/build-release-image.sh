#!/usr/bin/env bash
set -euo pipefail

# build-release-image.sh
# Purpose: Build the ERP release image (docker/Dockerfile) on the runner (VC-891)
# Arguments:
#   $1 - image name and tag to create
#   $2 - sah_crm branch to install (each environment has its own)
#
# The versions are read from the files that already hold them, so there is one place to change
# each: the app pins in docker/init.sh and the bench base image in docker/docker-compose.yml.
# Needs no credentials: everything it downloads is public.

IMAGE="${1:?Usage: $0 <image:tag> <sah_crm branch>}"
SAH_CRM_BRANCH="${2:?Usage: $0 <image:tag> <sah_crm branch>}"
SAH_CRM_REPO="https://github.com/SAH-Diagnostics/sah_crm"

REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
INIT_SH="$REPO_ROOT/docker/init.sh"
COMPOSE_YML="$REPO_ROOT/docker/docker-compose.yml"

fail() {
    echo "FATAL: $*" >&2
    exit 1
}

pin() { # $1 = variable name; prints the default that init.sh would install
    local value
    value="$(sed -nE "s/^$1=\"\\$\{$1:-([^}\"]+)\}\".*/\1/p" "$INIT_SH")"
    [[ "$value" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$1 in docker/init.sh is not one pinned version: '$value'"
    echo "$value"
}

FRAPPE_REF="$(pin FRAPPE_REF)"
ERPNEXT_REF="$(pin ERPNEXT_REF)"
HRMS_REF="$(pin HRMS_REF)"

BENCH_IMAGE="$(sed -nE 's/^[[:space:]]*image:[[:space:]]*(frappe\/bench:[^[:space:]]+)[[:space:]]*$/\1/p' "$COMPOSE_YML" | sort -u)"
[[ "$BENCH_IMAGE" =~ ^frappe/bench:v[0-9.]+@sha256:[0-9a-f]{64}$ ]] \
    || fail "docker-compose.yml does not name exactly one bench image pinned by digest: '$BENCH_IMAGE'"

SAH_CRM_SHA="$(git ls-remote "$SAH_CRM_REPO" "refs/heads/$SAH_CRM_BRANCH" | cut -f1)"
[[ "$SAH_CRM_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "sah_crm has no branch '$SAH_CRM_BRANCH'"

echo "Building $IMAGE"
echo "  base    $BENCH_IMAGE"
echo "  frappe  $FRAPPE_REF"
echo "  erpnext $ERPNEXT_REF"
echo "  hrms    $HRMS_REF"
echo "  sah_crm $SAH_CRM_SHA ($SAH_CRM_BRANCH)"

docker build --pull --progress=plain --tag "$IMAGE" \
    --build-arg BENCH_IMAGE="$BENCH_IMAGE" \
    --build-arg FRAPPE_REF="$FRAPPE_REF" \
    --build-arg ERPNEXT_REF="$ERPNEXT_REF" \
    --build-arg HRMS_REF="$HRMS_REF" \
    --build-arg SAH_CRM_REPO="$SAH_CRM_REPO" \
    --build-arg SAH_CRM_BRANCH="$SAH_CRM_BRANCH" \
    --build-arg SAH_CRM_SHA="$SAH_CRM_SHA" \
    "$REPO_ROOT/docker"
