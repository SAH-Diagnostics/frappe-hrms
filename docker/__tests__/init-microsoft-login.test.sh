#!/usr/bin/env bash
#
# Run:  bash docker/__tests__/init-microsoft-login.test.sh
# Exit: 0 = all pass, 1 = a failure

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INIT_SH="$HERE/../init.sh"
COMPOSE="$HERE/../docker-compose.yml"
GEN_ENV="$HERE/../../.github/scripts/generate-env-file.sh"
WORKFLOW="$HERE/../../.github/workflows/deployment-controls.yml"

PASS=0
FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

line_of() { grep -n -F -- "$1" "$INIT_SH" | head -1 | cut -d: -f1; }

echo "init.sh wiring"
call=$(grep -n '^apply_microsoft_login$' "$INIT_SH" | cut -d: -f1)
crm=$(line_of 'install-app sah_crm')
twofa=$(grep -n '^apply_two_factor_policy$' "$INIT_SH" | cut -d: -f1)
clear=$(line_of 'clear-cache')

if [ -n "$call" ]; then ok "M1 init.sh calls apply_microsoft_login"; else bad "M1 init.sh never calls apply_microsoft_login"; fi
if [ -n "$call" ] && [ -n "$crm" ] && [ -n "$twofa" ] && [ -n "$clear" ] \
    && [ "$crm" -lt "$call" ] && [ "$twofa" -lt "$call" ] && [ "$call" -lt "$clear" ]; then
    ok "M2 runs after sah_crm install ($crm) and the 2FA policy ($twofa), before clear-cache ($clear)"
else
    bad "M2 call ($call) is not after sah_crm ($crm) and 2FA ($twofa) and before clear-cache ($clear)"
fi
if grep -q 'cd "$BENCH_DIR/sites" && "$BENCH_DIR/env/bin/python" "$MICROSOFT_LOGIN_SCRIPT" "$SITE_NAME"' "$INIT_SH" \
    && grep -q '^MICROSOFT_LOGIN_SCRIPT=.*/configure_microsoft_login.py"$' "$INIT_SH"; then
    ok "M3 configure_microsoft_login.py runs with the bench env python from sites/"
else
    bad "M3 configure_microsoft_login.py is not run with the bench env python from sites/"
fi

sed -n '/^apply_microsoft_login() {/,/^}/p' "$INIT_SH" > "$TMP/hook.sh"
mkdir -p "$TMP/bench/sites" "$TMP/bench/env/bin"

run_hook() {
    cat > "$TMP/bench/env/bin/python" <<EOF
#!/usr/bin/env bash
echo "stub python cwd=\$(basename "\$PWD") args=\$*"
exit $1
EOF
    chmod +x "$TMP/bench/env/bin/python"
    bash -c "set -e
        BENCH_DIR='$TMP/bench'; SITE_NAME='erp.example'; MICROSOFT_LOGIN_SCRIPT='/workspace/configure_microsoft_login.py'
        source '$TMP/hook.sh'
        apply_microsoft_login
        echo AFTER_HOOK" 2>&1
}

out=$(run_hook 1); rc=$?
if [ $rc -eq 0 ] && grep -q AFTER_HOOK <<<"$out" && grep -q "Microsoft sign-in NOT configured" <<<"$out"; then
    ok "M4 a failing run is reported and boot continues under set -e"
else
    bad "M4 a failing run aborted boot or was silent (rc=$rc): $out"
fi

out=$(run_hook 0); rc=$?
if [ $rc -eq 0 ] && grep -q AFTER_HOOK <<<"$out" && ! grep -q "NOT configured" <<<"$out" \
    && grep -q "cwd=sites args=/workspace/configure_microsoft_login.py erp.example" <<<"$out"; then
    ok "M5 a successful run passes the site and continues"
else
    bad "M5 a successful run misbehaved (rc=$rc): $out"
fi

echo "generate-env-file.sh"
if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "  SKIP: M6-M7 need bash >= 4 (this is ${BASH_VERSION}); CI runs them on ubuntu"
else
REQUIRED=(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION BUCKET_ACCESS_KEY_ID BUCKET_SECRET_ACCESS_KEY
    BUCKET_ENDPOINT BUCKET_NAME BUCKET_REGION DATABASE_ENDPOINT DATABASE_NAME DATABASE_PASSWORD DATABASE_PORT
    DATABASE_USERNAME ADMIN_PASSWORD FRAPPE_ENCRYPTION_KEY SITE_NAME SITE_URL EXISTING_SITE UPDATE_CODE)
: > "$TMP/secrets"
for v in "${REQUIRED[@]}"; do echo "$v=x" >> "$TMP/secrets"; done

bash "$GEN_ENV" "$TMP/secrets" "$TMP/env.without" >/dev/null 2>&1
if grep -qx 'SITE_URL=x' "$TMP/env.without" 2>/dev/null && ! grep -q '^FRAPPE_MS_' "$TMP/env.without"; then
    ok "M6 Microsoft sign-in vars are omitted when the secret lacks them"
else
    bad "M6 generate-env-file failed or wrote Microsoft sign-in vars that were not in the secret"
fi

cp "$TMP/secrets" "$TMP/secrets.with"
cat >> "$TMP/secrets.with" <<'EOF'
FRAPPE_MS_LOGIN_ENABLED=1
FRAPPE_MS_TENANT_ID=11111111-2222-3333-4444-555555555555
FRAPPE_MS_CLIENT_ID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
FRAPPE_MS_CLIENT_SECRET=Abc8Q~x.y_z-0=
FRAPPE_MS_ALLOWED_DOMAINS=sahdiagnostics.com,sah.example.org
FRAPPE_MS_REQUIRE_MFA=0
EOF
bash "$GEN_ENV" "$TMP/secrets.with" "$TMP/env.with" >/dev/null 2>&1
expected="FRAPPE_MS_LOGIN_ENABLED=1
FRAPPE_MS_TENANT_ID=11111111-2222-3333-4444-555555555555
FRAPPE_MS_CLIENT_ID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
FRAPPE_MS_CLIENT_SECRET=Abc8Q~x.y_z-0=
FRAPPE_MS_ALLOWED_DOMAINS=sahdiagnostics.com,sah.example.org
FRAPPE_MS_REQUIRE_MFA=0"
if [ "$(grep '^FRAPPE_MS_' "$TMP/env.with" 2>/dev/null)" = "$expected" ]; then
    ok "M7 every Microsoft sign-in var in the secret is passed through unchanged"
else
    bad "M7 Microsoft sign-in vars were not passed through: $(grep -c '^FRAPPE_MS_' "$TMP/env.with" 2>/dev/null) of 6"
fi
fi

echo "secrets.env sourcing"
printf 'FRAPPE_MS_CLIENT_SECRET=Abc8Q~x.y_z-0=\nFRAPPE_MS_ALLOWED_DOMAINS=sahdiagnostics.com,sah.example.org\n' > "$TMP/secrets.ms"
if bash -e -c "source '$TMP/secrets.ms' && [ \"\$FRAPPE_MS_CLIENT_SECRET\" = 'Abc8Q~x.y_z-0=' ] \
    && [ \"\$FRAPPE_MS_ALLOWED_DOMAINS\" = 'sahdiagnostics.com,sah.example.org' ]" >/dev/null 2>&1; then
    ok "M8 an Entra-shaped client secret and a domain list survive the deploy's source unquoted"
else
    bad "M8 an Entra-shaped client secret or the domain list is changed by source"
fi

echo "docker-compose.yml"
if grep -qF 'FRAPPE_MS_LOGIN_ENABLED=${FRAPPE_MS_LOGIN_ENABLED:-0}' "$COMPOSE" \
    && grep -qF 'FRAPPE_MS_REQUIRE_MFA=${FRAPPE_MS_REQUIRE_MFA:-1}' "$COMPOSE"; then
    ok "M9 compose defaults keep Microsoft sign-in off and require MFA when it is on"
else
    bad "M9 compose does not default Microsoft sign-in to off with MFA required"
fi
missing=""
for v in FRAPPE_MS_TENANT_ID FRAPPE_MS_CLIENT_ID FRAPPE_MS_CLIENT_SECRET FRAPPE_MS_ALLOWED_DOMAINS; do
    grep -qF -- "- $v=\${$v:-}" "$COMPOSE" || missing="$missing $v"
done
if [ -z "$missing" ]; then
    ok "M10 compose passes the tenant, client and domain settings into the container"
else
    bad "M10 compose does not pass:$missing"
fi

echo "CI"
if grep -qF 'bash docker/__tests__/init-microsoft-login.test.sh' "$WORKFLOW"; then
    ok "M11 deployment-controls.yml runs this suite"
else
    bad "M11 deployment-controls.yml does not run this suite"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
