#!/usr/bin/env bash
set -euo pipefail

# check-release-image.sh
# Purpose: Check a built ERP release image before anything uses it (VC-891)
# Arguments:
#   $1 - image name and tag

IMAGE="${1:?Usage: $0 <image:tag>}"

fail() {
    echo "FATAL: $*" >&2
    exit 1
}

# Names only: a value found here would otherwise be printed into a public log.
names="$({
    docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE" | cut -d= -f1
    docker history --no-trunc --format '{{.CreatedBy}}' "$IMAGE" | { grep -oE '[A-Za-z_]+=' || true; } | tr -d '='
} | { grep -iE 'password|secret|encryption_key|access_key|private_key|token' || true; } | sort -u)"
[ -z "$names" ] || fail "the image carries secret-shaped settings: $(tr '\n' ' ' <<< "$names")"

docker run --rm -i --network none --entrypoint bash "$IMAGE" -s <<'IN_IMAGE'
set -euo pipefail
cd /home/frappe/frappe-bench
fail() { echo "FATAL: $*" >&2; exit 1; }

[ "$(id -un)" = frappe ] || fail "the image does not run as frappe"
for app in frappe erpnext hrms sah_crm; do
    grep -qx "$app" sites/apps.txt || fail "$app is not in apps.txt"
    env/bin/python -c "import $app" || fail "$app cannot be imported"
done
[ -s sites/assets/assets.json ] || fail "no built assets"
python3 - <<'PY'
import json, os
missing = [p for p in json.load(open("sites/assets/assets.json")).values()
           if not os.path.exists("sites" + p)]
if missing:
    raise SystemExit(f"FATAL: {len(missing)} assets are listed but were not built, e.g. {missing[0]}")
PY
found="$(find /home/frappe -path '*/apps' -prune -o \( -name site_config.json -o -name .env \) -print)"
[ -z "$found" ] || fail "the image holds a site config or an env file: $found"
aws --version > /dev/null
grep -q '^file sah_crm/' /home/frappe/release-fingerprint.txt || fail "the release fingerprint is missing or empty"
for f in /home/frappe/push-to-bucket.sh /home/frappe/bucket-env.sh /home/frappe/release/configure_{2fa,mcp,microsoft_login}.py \
    /home/frappe/release/slot.sh /home/frappe/release/slot_serve.py /home/frappe/release/slot_task.py; do
    [ -r "$f" ] || fail "$f is missing"
done
echo "✓ four apps import, every listed asset exists, no site, env file or secret in the image"
IN_IMAGE
