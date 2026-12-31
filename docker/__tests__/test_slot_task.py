"""Tests for docker/slot_task.py: counting workers, closing the site, and the record of a migration."""

import importlib.util
import os
import sys
import types
import unittest
from datetime import UTC, datetime, timedelta
from unittest import mock

PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "slot_task.py")
spec = importlib.util.spec_from_file_location("slot_task", PATH)
slot_task = importlib.util.module_from_spec(spec)
spec.loader.exec_module(slot_task)

STARTED = "2026-12-31T08:30:44.123456789Z"
START = datetime(2026, 12, 31, 8, 30, 44, 123456, tzinfo=UTC)


def worker(hostname, birth_date):
	return types.SimpleNamespace(hostname=hostname, birth_date=birth_date)


class TestWorkers(unittest.TestCase):
	def count(self, *registered):
		jobs = types.ModuleType("frappe.utils.background_jobs")
		jobs.get_workers = lambda: list(registered)
		modules = {
			"frappe": types.ModuleType("frappe"),
			"frappe.utils": types.ModuleType("frappe.utils"),
			"frappe.utils.background_jobs": jobs,
		}
		with mock.patch.dict(sys.modules, modules):
			return slot_task.workers(None, "new", STARTED)

	def test_counts_the_worker_of_the_container(self):
		self.assertEqual(self.count(worker("new", START + timedelta(seconds=2))), 1)

	def test_a_killed_worker_of_another_container_does_not_count(self):
		self.assertEqual(
			self.count(worker("new", START + timedelta(seconds=2)), worker("killed", START)),
			1,
		)

	def test_a_killed_worker_does_not_stand_in_for_one_that_is_missing(self):
		self.assertEqual(self.count(worker("killed", START + timedelta(seconds=2))), 0)

	def test_a_worker_from_before_the_container_was_restarted_does_not_count(self):
		self.assertEqual(self.count(worker("new", START - timedelta(minutes=3))), 0)

	def test_a_worker_without_a_start_time_does_not_count(self):
		self.assertEqual(self.count(worker("new", None)), 0)


class TestCloseSite(unittest.TestCase):
	def run_task(self, task):
		calls = []
		installer = types.ModuleType("frappe.installer")
		installer.update_site_config = lambda key, value, site_config_path: calls.append(
			(key, value, site_config_path)
		)
		with mock.patch.dict(
			sys.modules, {"frappe": types.ModuleType("frappe"), "frappe.installer": installer}
		):
			task(None)
		return calls

	def test_a_closed_site_does_not_answer_reads_either(self):
		"""In this container's own file: site_config.json would close the new release as well."""
		self.assertEqual(
			self.run_task(slot_task.close_site),
			[
				("allow_reads_during_maintenance", 0, "common_site_config.json"),
				("maintenance_mode", 1, "common_site_config.json"),
			],
		)

	def test_opening_removes_both_settings(self):
		"""Frappe removes a setting that is given the text None."""
		self.assertEqual(
			{(key, value) for key, value, _ in self.run_task(slot_task.open_site)},
			{("maintenance_mode", "None"), ("allow_reads_during_maintenance", "None")},
		)


class TestMigrationRecord(unittest.TestCase):
	def test_it_is_read_from_the_table_and_committed(self):
		frappe = mock.Mock()
		frappe.db.get_value.return_value = None
		self.assertEqual(slot_task.schema(frappe), "none")
		frappe.db.get_global.assert_not_called()
		self.assertEqual(slot_task.record_schema(frappe, "abc"), "recorded")
		frappe.db.set_global.assert_called_once_with("erp_release_schema", "abc")
		frappe.db.commit.assert_called_once_with()

	def test_started_and_completed_migrations_are_recorded_apart(self):
		frappe = mock.Mock()
		slot_task.record_migration(frappe, "run")
		slot_task.record_schema(frappe, "abc")
		self.assertEqual(len({call.args[0] for call in frappe.db.set_global.call_args_list}), 2)


if __name__ == "__main__":
	unittest.main()
