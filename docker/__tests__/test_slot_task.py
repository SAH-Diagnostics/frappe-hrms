"""Tests for docker/slot_task.py: which registered workers count as the live slot's own."""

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


if __name__ == "__main__":
	unittest.main()
