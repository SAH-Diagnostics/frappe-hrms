#!/usr/bin/env bash
#
# Tests for how the MCP endpoint policy (docker/configure_mcp.py) is wired into the container boot.
#
#   T1-T3  init.sh runs the policy with the bench's interpreter, from the sites directory, after every
#          migrate (a Frappe patch switches the endpoint on during migrate) and before the cache is
#          cleared.
#   T4     a failing policy run does NOT abort init.sh under `set -e` (the ERP must still start).
#   T5     a successful policy run passes the site and init.sh carries on.
#
# Run:  bash docker/__tests__/init-mcp-policy.test.sh
# Exit: 0 = all pass, 1 = a failure

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INIT_SH="$HERE/../init.sh"

PASS=0
FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "init.sh wiring"
call=$(grep -n '^apply_mcp_policy$' "$INIT_SH" | cut -d: -f1)
last_migrate=$(grep -n 'bench --site "$SITE_NAME" migrate' "$INIT_SH" | tail -1 | cut -d: -f1)
clear=$(grep -n -F 'clear-cache' "$INIT_SH" | head -1 | cut -d: -f1)

if [ -n "$call" ]; then ok "T1 init.sh calls apply_mcp_policy"; else bad "T1 init.sh never calls apply_mcp_policy"; fi
if [ -n "$call" ] && [ -n "$last_migrate" ] && [ -n "$clear" ] && [ "$last_migrate" -lt "$call" ] && [ "$call" -lt "$clear" ]; then
    ok "T2 policy runs after the last migrate ($last_migrate) and before clear-cache ($clear)"
else
    bad "T2 policy call ($call) is not between the last migrate ($last_migrate) and clear-cache ($clear)"
fi
# shellcheck disable=SC2016  # single quotes deliberate: the pattern is literal init.sh text
if grep -qF 'cd "$BENCH_DIR/sites" && "$BENCH_DIR/env/bin/python" "$MCP_POLICY_SCRIPT" "$SITE_NAME"' "$INIT_SH"; then
    ok "T3 policy runs with the bench env python from sites/"
else
    bad "T3 policy is not run with the bench env python from sites/"
fi

sed -n '/^apply_mcp_policy() {/,/^}/p' "$INIT_SH" > "$TMP/hook.sh"
mkdir -p "$TMP/bench/sites" "$TMP/bench/env/bin"

run_hook() {
    cat > "$TMP/bench/env/bin/python" <<EOF
#!/usr/bin/env bash
echo "stub python cwd=\$(basename "\$PWD") args=\$*"
exit $1
EOF
    chmod +x "$TMP/bench/env/bin/python"
    bash -c "set -e
        BENCH_DIR='$TMP/bench'; SITE_NAME='erp.example'; MCP_POLICY_SCRIPT='/workspace/configure_mcp.py'
        source '$TMP/hook.sh'
        apply_mcp_policy
        echo AFTER_HOOK" 2>&1
}

out=$(run_hook 1); rc=$?
if [ $rc -eq 0 ] && grep -q AFTER_HOOK <<<"$out" && grep -q "MCP policy NOT applied" <<<"$out"; then
    ok "T4 failing policy is reported and boot continues under set -e"
else
    bad "T4 failing policy aborted boot or was silent (rc=$rc): $out"
fi

out=$(run_hook 0); rc=$?
if [ $rc -eq 0 ] && grep -q AFTER_HOOK <<<"$out" && ! grep -q "NOT applied" <<<"$out" \
    && grep -q "cwd=sites args=/workspace/configure_mcp.py erp.example" <<<"$out"; then
    ok "T5 successful policy run passes the site and continues"
else
    bad "T5 successful policy run misbehaved (rc=$rc): $out"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
