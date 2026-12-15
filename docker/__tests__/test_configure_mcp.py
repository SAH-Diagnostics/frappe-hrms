"""Tests for docker/configure_mcp.py — Frappe's MCP endpoint is kept off on every boot.

Runs on plain Python with no Frappe install: a fake `frappe` holds System Settings in memory
and records every write.

Run:  python3 -m unittest discover -s docker/__tests__ -p 'test_*.py'
"""

import io
import os
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import configure_mcp as cmcp


class FakeDB:
	def __init__(self, settings):
		self.settings = dict(settings)
		self.writes = []
		self.drop_writes = False
		self.committed = False
		self.rolled_back = False

	def get_single_value(self, doctype, field):
		assert doctype == "System Settings"
		return self.settings.get(field)

	def set_single_value(self, doctype, field, value):
		assert doctype == "System Settings"
		self.writes.append((field, value))
		if not self.drop_writes:
			self.settings[field] = value

	def commit(self):
		self.committed = True

	def rollback(self):
		self.rolled_back = True


class FakeMeta:
	def __init__(self, fields):
		self.fields = fields

	def has_field(self, fieldname):
		return fieldname in self.fields


class FakeFrappe:
	def __init__(self, settings=None, has_setting=True):
		self.db = FakeDB(settings if settings is not None else {"enable_mcp": 1})
		self.fields = {"enable_mcp"} if has_setting else set()
		self.destroyed = False

	def get_meta(self, doctype):
		assert doctype == "System Settings"
		return FakeMeta(self.fields)

	def init(self, site, sites_path):
		self.site = site

	def connect(self):
		pass

	def destroy(self):
		self.destroyed = True


def run_main(fake):
	out, err = io.StringIO(), io.StringIO()
	with mock.patch.dict(sys.modules, {"frappe": fake}), redirect_stdout(out), redirect_stderr(err):
		code = cmcp.main(["configure_mcp.py", "erp.example"])
	return code, out.getvalue(), err.getvalue()


class ApplyPolicyTest(unittest.TestCase):
	def test_switches_on_endpoint_off(self):
		fake = FakeFrappe({"enable_mcp": 1})
		changes = cmcp.apply_policy(fake)
		self.assertEqual(fake.db.settings["enable_mcp"], 0)
		self.assertEqual(changes, ["enable_mcp: 1 -> 0"])

	def test_string_value_from_the_database_is_switched_off(self):
		fake = FakeFrappe({"enable_mcp": "1"})
		cmcp.apply_policy(fake)
		self.assertEqual(fake.db.settings["enable_mcp"], 0)

	def test_already_off_writes_nothing(self):
		for value in (0, "0", None):
			with self.subTest(value=value):
				fake = FakeFrappe({"enable_mcp": value})
				self.assertEqual(cmcp.apply_policy(fake), [])
				self.assertEqual(fake.db.writes, [])

	def test_frappe_without_the_setting_is_left_alone(self):
		fake = FakeFrappe({}, has_setting=False)
		self.assertIsNone(cmcp.apply_policy(fake))
		self.assertEqual(fake.db.writes, [])

	def test_write_that_does_not_stick_is_refused(self):
		fake = FakeFrappe({"enable_mcp": 1})
		fake.db.drop_writes = True
		with self.assertRaises(cmcp.PolicyError):
			cmcp.apply_policy(fake)


class MainTest(unittest.TestCase):
	def test_success_commits_and_reports(self):
		fake = FakeFrappe({"enable_mcp": 1})
		code, out, _ = run_main(fake)
		self.assertEqual(code, 0)
		self.assertTrue(fake.db.committed)
		self.assertFalse(fake.db.rolled_back)
		self.assertTrue(fake.destroyed)
		self.assertIn("MCP policy applied — endpoint off; 1 change(s)", out)

	def test_missing_setting_is_reported_and_succeeds(self):
		fake = FakeFrappe({}, has_setting=False)
		code, out, _ = run_main(fake)
		self.assertEqual(code, 0)
		self.assertIn("no MCP endpoint", out)

	def test_read_back_mismatch_rolls_back_and_fails(self):
		fake = FakeFrappe({"enable_mcp": 1})
		fake.db.drop_writes = True
		code, _, err = run_main(fake)
		self.assertEqual(code, 1)
		self.assertTrue(fake.db.rolled_back)
		self.assertFalse(fake.db.committed)
		self.assertTrue(fake.destroyed)
		self.assertIn("read-back mismatch on enable_mcp", err)

	def test_unexpected_error_rolls_back_and_propagates(self):
		fake = FakeFrappe({"enable_mcp": 1})
		fake.get_meta = mock.Mock(side_effect=RuntimeError("db gone"))
		with self.assertRaises(RuntimeError):
			run_main(fake)
		self.assertTrue(fake.db.rolled_back)
		self.assertFalse(fake.db.committed)
		self.assertTrue(fake.destroyed)

	def test_wrong_arguments_print_usage(self):
		err = io.StringIO()
		with redirect_stderr(err):
			code = cmcp.main(["configure_mcp.py"])
		self.assertEqual(code, 2)
		self.assertIn("usage", err.getvalue())


if __name__ == "__main__":
	unittest.main()
