"""Tests for docker/release_fingerprint.py (VC-891): what blocks a blue-green release.

Run: python3 -m unittest discover -s docker/__tests__ -p 'test_*.py'
"""

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

DOCKER = pathlib.Path(os.environ.get("REPO_ROOT") or pathlib.Path(__file__).parents[2]) / "docker"
sys.path.insert(0, str(DOCKER))

import release_fingerprint

VERSIONS = {"frappe": "v16.65.0", "erpnext": "v16.63.0", "hrms": "v16.60.3"}
FILES = {
	"README.md": "readme",
	"pyproject.toml": "[project]",
	"tests/test_flow.py": "test",
	".github/workflows/tests.yml": "ci",
	"sah_crm/hooks.py": 'app_name = "sah_crm"\n# after_migrate = ["x"]\n',
	"sah_crm/patches.txt": "[pre_model_sync]\n",
	"sah_crm/patches/backfill.py": "def execute(): pass",
	"sah_crm/fixtures/role.json": "[]",
	"sah_crm/public/js/desk.js": "js",
	"sah_crm/public/logo.svg": "svg",
	"sah_crm/auth/microsoft.py": "code",
	"sah_crm/sah_crm/doctype/pathway/pathway.json": "{}",
	"sah_crm/sah_crm/doctype/pathway/pathway.py": "code",
}


class FingerprintTest(unittest.TestCase):
	def setUp(self):
		tmp = tempfile.TemporaryDirectory()
		self.addCleanup(tmp.cleanup)
		self.bench = pathlib.Path(tmp.name)
		self.app = self.bench / "apps" / "sah_crm"
		(self.bench / "sites").mkdir()
		self.apps("frappe", "erpnext", "hrms", "sah_crm")
		for path, text in FILES.items():
			self.write(path, text)
		subprocess.run(["git", "init", "-q", self.app], check=True)
		self.base = self.take()

	def apps(self, *names):
		(self.bench / "sites" / "apps.txt").write_text("\n".join(names))

	def write(self, path, text):
		target = self.app / path
		target.parent.mkdir(parents=True, exist_ok=True)
		target.write_text(text)

	def take(self, **versions):
		subprocess.run(["git", "-C", self.app, "add", "-A"], check=True)
		return release_fingerprint.fingerprint(str(self.bench), {**VERSIONS, **versions})

	def test_same_release_is_equal(self):
		self.assertEqual(self.base, self.take())

	def test_edits_a_migration_acts_on_change_it(self):
		for path in (
			"sah_crm/hooks.py",
			"sah_crm/patches.txt",
			"sah_crm/patches/backfill.py",
			"sah_crm/fixtures/role.json",
			"sah_crm/sah_crm/doctype/pathway/pathway.json",
			"sah_crm/sah_crm/doctype/new_one/new_one.json",
			"sah_crm/data/regions.csv",
			"pyproject.toml",
		):
			with self.subTest(path):
				before = self.take()
				self.write(path, FILES.get(path, "") + "\nedited = 1\n")
				self.assertNotEqual(before, self.take())

	def test_a_removed_doctype_changes_it(self):
		(self.app / "sah_crm/sah_crm/doctype/pathway/pathway.json").unlink()
		self.assertNotEqual(self.base, self.take())

	def test_edits_a_migration_ignores_do_not(self):
		for path in (
			"README.md",
			"tests/test_flow.py",
			".github/workflows/tests.yml",
			"sah_crm/public/js/desk.js",
			"sah_crm/public/logo.svg",
			"sah_crm/auth/microsoft.py",
			"sah_crm/auth/added.py",
			"sah_crm/sah_crm/doctype/pathway/pathway.py",
		):
			with self.subTest(path):
				self.write(path, "edited")
				self.assertEqual(self.base, self.take())

	def test_with_a_migrate_hook_any_edit_changes_it(self):
		for hook in ("before_migrate", "after_migrate"):
			with self.subTest(hook):
				self.write("sah_crm/hooks.py", f'{hook} = ["sah_crm.setup.run"]\n')
				before = self.take()
				self.write("sah_crm/auth/microsoft.py", f"edited for {hook}")
				self.assertNotEqual(before, self.take())

	def test_every_pin_counts(self):
		for app in VERSIONS:
			with self.subTest(app):
				self.assertNotEqual(self.base, self.take(**{app: "v16.99.0"}))

	def test_the_app_list_must_match_the_versions(self):
		for names in (("frappe", "erpnext", "sah_crm"), ("frappe", "erpnext", "hrms", "sah_crm", "extra")):
			with self.subTest(names):
				self.apps(*names)
				with self.assertRaises(SystemExit):
					self.take()

	def test_the_install_order_counts(self):
		self.apps("frappe", "hrms", "erpnext", "sah_crm")
		self.assertNotEqual(self.base, self.take())

	def test_a_container_without_a_release_image_gives_the_same_output(self):
		for app, version in VERSIONS.items():
			init_file = self.bench / "apps" / app / app / "__init__.py"
			init_file.parent.mkdir(parents=True)
			init_file.write_text(f'import os\n__version__ = "{version[1:]}"\n')
		script = [sys.executable, DOCKER / "release_fingerprint.py", self.bench]
		outputs = [
			subprocess.run([*script, *args], check=True, capture_output=True, text=True).stdout
			for args in (["--installed"], [f"{app}={ref}" for app, ref in VERSIONS.items()])
		]
		self.assertEqual(outputs[0], outputs[1])
		init_file.write_text("")
		with self.assertRaisesRegex(SystemExit, "no pinned version"):
			release_fingerprint.main(["x", str(self.bench), "--installed"])

	def test_an_unpinned_version_is_refused(self):
		versions = {**VERSIONS, "frappe": "version-16"}
		with self.assertRaisesRegex(SystemExit, "no pinned version"):
			release_fingerprint.main(
				["x", str(self.bench), *(f"{app}={ref}" for app, ref in versions.items())]
			)


if __name__ == "__main__":
	unittest.main()
