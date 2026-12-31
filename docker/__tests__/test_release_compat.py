"""Tests for docker/release_compat.py (VC-891): which migrations count as reviewed."""

import contextlib
import io
import json
import os
import pathlib
import sys
import tempfile
import unittest

DOCKER = pathlib.Path(os.environ.get("REPO_ROOT") or pathlib.Path(__file__).parents[2]) / "docker"
sys.path.insert(0, str(DOCKER))

import release_compat

A, B, C = "a" * 16, "b" * 16, "c" * 16
RUN = "https://github.com/SAH-Diagnostics/frappe-hrms/actions/runs/123"


def entry(**changes):
	return {"from": A, "to": B, "both_versions_work": "adds an optional field", "rehearsal": RUN, **changes}


class TestReleaseCompat(unittest.TestCase):
	def run_main(self, entries, *args):
		"""What it prints, or the exit status it stops with."""
		with tempfile.TemporaryDirectory() as folder:
			path = pathlib.Path(folder) / "release-compat.json"
			path.write_text(json.dumps({"reviewed": entries}))
			out = io.StringIO()
			try:
				with contextlib.redirect_stdout(out):
					release_compat.main(["release_compat.py", str(path), *args])
			except SystemExit as e:
				return e.code
			return out.getvalue().strip()

	def test_the_exact_pair_is_found_with_its_rehearsal(self):
		self.assertEqual(self.run_main([entry(to=C), entry()], A, B), RUN)

	def test_another_pair_or_direction_is_not(self):
		self.assertEqual(self.run_main([entry()], B, A), 1)
		self.assertEqual(self.run_main([entry()], A, C), 1)
		self.assertEqual(self.run_main([], A, B), 1)

	def test_an_entry_without_a_rehearsal_says_so_and_fails_the_production_check(self):
		new = entry()
		del new["rehearsal"]
		self.assertEqual(self.run_main([new], A, B), "not rehearsed yet")
		self.assertIn(f"{A} to {B}", self.run_main([new], "--all-rehearsed"))
		self.assertEqual(self.run_main([entry()], "--all-rehearsed"), "")

	def test_a_wrong_entry_stops_everything(self):
		for wrong in (
			entry(to="new"),
			entry(to=A),
			entry(both_versions_work=" "),
			entry(both_versions_work=True),
			entry(rehearsal="https://example.com/1"),
			entry(rehersal=RUN),
			{},
			"text",
		):
			with self.subTest(wrong=wrong):
				self.assertIn("FATAL", str(self.run_main([entry(to=C), wrong], A, C)))
		self.assertIn("twice", self.run_main([entry(), entry()], A, B))

	def test_the_file_in_this_repository_is_valid(self):
		release_compat.load(DOCKER / "release-compat.json")


if __name__ == "__main__":
	unittest.main()
