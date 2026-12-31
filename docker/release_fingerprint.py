"""Print what a `bench migrate` of this release would act on (VC-891).

Two releases with the same output need no migration between them, so both can run on one database.
A difference blocks the normal blue-green path. Runs while the image is built.

frappe, erpnext and hrms are compared by version: any change of pin counts. sah_crm follows a
branch, so it is compared by file. Files that a migration cannot act on are left out; anything not
recognised is kept, because a needless maintenance window is cheaper than a missed migration.

Usage: release_fingerprint.py <bench folder> <app>=<version> ...
       release_fingerprint.py <bench folder> --installed

The second form reads the versions from the installed apps, for a container that was not made from a
release image.
"""

import ast
import os
import re
import subprocess
import sys

FILE_COMPARED_APP = "sah_crm"
INERT_SUFFIXES = (
	".py",
	".js",
	".ts",
	".jsx",
	".tsx",
	".vue",
	".css",
	".scss",
	".sass",
	".less",
	".md",
	".rst",
)
MIGRATE_HOOKS = {"before_migrate", "after_migrate"}


def is_inert(path, app):
	parts = path.split("/")
	if path == f"{app}/hooks.py" or "patches" in parts[:-1]:
		return False
	if parts[0] not in (app, "pyproject.toml") or parts[:2] == [app, "public"]:
		return True
	return parts[-1] == ".gitkeep" or path.endswith(INERT_SUFFIXES)


def has_migrate_hooks(source):
	return any(
		isinstance(node, ast.Name) and node.id in MIGRATE_HOOKS for node in ast.walk(ast.parse(source))
	)


def fingerprint(bench, versions):
	apps_file = os.path.join(bench, "sites", "apps.txt")
	# nosemgrep: frappe-semgrep-rules.rules.security.frappe-security-file-traversal
	with open(apps_file) as f:
		apps = f.read().split()
	if set(apps) != {*versions, FILE_COMPARED_APP}:
		raise SystemExit(f"FATAL: apps.txt lists {apps}, versions were given for {sorted(versions)}")
	lines = [f"app {app} {versions.get(app, 'by-file')}" for app in apps]

	root = os.path.join(bench, "apps", FILE_COMPARED_APP)
	hooks_file = os.path.join(root, FILE_COMPARED_APP, "hooks.py")
	# nosemgrep: frappe-semgrep-rules.rules.security.frappe-security-file-traversal
	with open(hooks_file) as f:
		every_file = has_migrate_hooks(f.read())
	listing = subprocess.run(
		["git", "-C", root, "ls-files", "--stage", "-z"], check=True, capture_output=True, text=True
	).stdout
	files = []
	for entry in [line for line in listing.split("\0") if line]:
		meta, path = entry.split("\t", 1)
		if every_file or not is_inert(path, FILE_COMPARED_APP):
			files.append(f"file {path} {meta.split()[1]}")
	if not files:
		raise SystemExit(f"FATAL: no file of {FILE_COMPARED_APP} was compared")
	return lines + sorted(files)


def installed_versions(bench):
	versions = {}
	for app in ("frappe", "erpnext", "hrms"):
		init_file = os.path.join(bench, "apps", app, app, "__init__.py")
		# nosemgrep: frappe-semgrep-rules.rules.security.frappe-security-file-traversal
		with open(init_file) as f:
			found = re.search(r'^__version__ = "([^"]+)"', f.read(), re.MULTILINE)
		versions[app] = f"v{found[1]}" if found else ""
	return versions


def main(argv):
	if argv[2:] == ["--installed"]:
		versions = installed_versions(argv[1])
	else:
		versions = dict(arg.split("=", 1) for arg in argv[2:])
	for app, version in versions.items():
		if not re.fullmatch(r"v\d+\.\d+\.\d+", version):
			raise SystemExit(f"FATAL: {app} has no pinned version: {version!r}")
	print("\n".join(fingerprint(argv[1], versions)))


if __name__ == "__main__":
	main(sys.argv)
