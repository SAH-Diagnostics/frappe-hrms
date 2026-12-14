"""Keep Frappe's MCP endpoint switched off on every container boot.

Run by docker/init.sh with the bench's own interpreter, from the bench `sites` directory:

    ../env/bin/python /workspace/configure_mcp.py <site>

Frappe v16.60+ serves an MCP endpoint that lets any signed-in Desk user connect an AI client
to the site with their own permissions, and a Frappe patch switches it on during
`bench migrate` (System Settings > enable_mcp). Nobody has decided to open the HR and payroll
data to AI clients, so the endpoint stays off, and a change made by hand in the UI is put back
on the next deploy. Switching it on is a code change to this file, made deliberately.

On a Frappe version without the setting there is nothing to switch off, and the script says so.
"""

import sys

SETTINGS_DOCTYPE = "System Settings"
FIELD = "enable_mcp"


class PolicyError(Exception):
	pass


def apply_policy(frappe):
	"""Switch the endpoint off. Returns a list of the changes made."""
	if not frappe.get_meta(SETTINGS_DOCTYPE).has_field(FIELD):
		return None

	changes = []
	current = frappe.db.get_single_value(SETTINGS_DOCTYPE, FIELD)
	if int(current or 0) != 0:
		frappe.db.set_single_value(SETTINGS_DOCTYPE, FIELD, 0)
		changes.append(f"{FIELD}: {current!r} -> 0")

	found = frappe.db.get_single_value(SETTINGS_DOCTYPE, FIELD)
	if int(found or 0) != 0:
		raise PolicyError(f"read-back mismatch on {FIELD}: expected 0, found {found!r}")
	return changes


def main(argv):
	if len(argv) != 2:
		print("usage: configure_mcp.py <site>", file=sys.stderr)
		return 2

	import frappe

	frappe.init(site=argv[1], sites_path=".")
	frappe.connect()
	try:
		changes = apply_policy(frappe)
		# Standalone boot script, not a request or job: Frappe never auto-commits here, so the
		# setting is lost unless committed explicitly (rolled back below on any failure).
		frappe.db.commit()  # nosemgrep: frappe-semgrep-rules.rules.frappe-manual-commit
	except PolicyError as e:
		frappe.db.rollback()
		print(f"MCP policy error: {e}", file=sys.stderr)
		return 1
	except Exception:
		frappe.db.rollback()
		raise
	finally:
		frappe.destroy()

	if changes is None:
		print("MCP policy: this Frappe version has no MCP endpoint; nothing to switch off")
		return 0
	print(f"MCP policy applied — endpoint off; {len(changes)} change(s)")
	for change in changes:
		print(f"  {change}")
	return 0


if __name__ == "__main__":
	sys.exit(main(sys.argv))
