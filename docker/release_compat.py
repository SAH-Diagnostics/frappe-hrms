"""Look up a reviewed database migration in release-compat.json (VC-891).

A release that changes the database can only go live without closing the site when both versions work
on the new database layout. Somebody has to have checked that, for exactly this pair:

    {
      "reviewed": [
        {
          "from": "0123456789abcdef",
          "to": "fedcba9876543210",
          "both_versions_work": "Adds one optional field to Employee. The old release never reads it.",
          "rehearsal": "https://github.com/SAH-Diagnostics/frappe-hrms/actions/runs/123"
        }
      ]
    }

A refused release prints `from` and `to`. `rehearsal` is the staging run that made this migration;
it is left out until that run exists, and production does not accept an entry without it.

Usage: release_compat.py <file> <from> <to>       prints the rehearsal; exit status 1 without an entry
       release_compat.py <file> --all-rehearsed   exit status 1 when an entry has no rehearsal
"""

import json
import re
import sys

FIELDS = {"from", "to", "both_versions_work", "rehearsal"}
RUN = r"https://github\.com/SAH-Diagnostics/frappe-hrms/actions/runs/\d+"


def problem(entry):
	if not isinstance(entry, dict) or set(entry) - FIELDS:
		return f"an entry has other fields than {sorted(FIELDS)}"
	if not all(re.fullmatch(r"[0-9a-f]{16}", str(entry.get(key))) for key in ("from", "to")):
		return "`from` and `to` must be the two values a refused release prints"
	if entry["from"] == entry["to"]:
		return "`from` and `to` are the same"
	reason = entry.get("both_versions_work")
	if not isinstance(reason, str) or not reason.strip():
		return "`both_versions_work` must say why"
	if "rehearsal" in entry and not re.fullmatch(RUN, str(entry["rehearsal"])):
		return "`rehearsal` must be the link of a workflow run"
	return None


def load(path):
	# nosemgrep: frappe-semgrep-rules.rules.security.frappe-security-file-traversal
	with open(path) as f:
		entries = json.load(f)["reviewed"]
	for entry in entries:
		if found := problem(entry):
			raise SystemExit(f"FATAL: release-compat.json: {found}")
	pairs = [(entry["from"], entry["to"]) for entry in entries]
	if len(pairs) != len(set(pairs)):
		raise SystemExit("FATAL: release-compat.json: a pair is listed twice")
	return entries


def main(argv):
	entries = load(argv[1])
	if argv[2:] == ["--all-rehearsed"]:
		missing = [f"{entry['from']} to {entry['to']}" for entry in entries if "rehearsal" not in entry]
		if missing:
			raise SystemExit(f"FATAL: release-compat.json: no staging rehearsal for {', '.join(missing)}")
		return
	source, target = argv[2:]
	for entry in entries:
		if (entry["from"], entry["to"]) == (source, target):
			print(entry.get("rehearsal", "not rehearsed yet"))
			return
	raise SystemExit(1)


if __name__ == "__main__":
	main(sys.argv)
