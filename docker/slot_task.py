"""One small task inside a running ERP slot, for .github/scripts/remote/erp-slots.sh (VC-891).

Prints one line of state words or numbers and never site data: the caller's output is public.

Usage: slot_task.py <one of TASKS> [arguments of that task]
"""

import os
import sys
from datetime import datetime


def running_jobs(frappe):
	from frappe.utils.background_jobs import get_workers

	return sum(1 for worker in get_workers() if worker.get_current_job_id())


def pending_jobs(frappe):
	from frappe.utils.background_jobs import get_queues

	return running_jobs(frappe) + sum(queue.count for queue in get_queues())


def workers(frappe, hostname, started):
	"""Workers registered by this container since it started.

	A worker that was killed stays registered for minutes, so counting every worker would fail a good
	release after a crash.
	"""
	from frappe.utils.background_jobs import get_workers

	since = datetime.fromisoformat(started)
	return sum(1 for w in get_workers() if w.hostname == hostname and w.birth_date and w.birth_date >= since)


def free_connections(frappe):
	limit = int(frappe.db.sql("select @@max_connections")[0][0])
	used = int(frappe.db.sql("show status like 'Threads_connected'")[0][1])
	return limit - used


def files(frappe):
	"""The newest upload of each kind can be read from this slot's site folder."""
	states = []
	for kind, private in (("public", 0), ("private", 1)):
		urls = frappe.get_all(
			"File",
			filters={"is_private": private, "is_folder": 0, "file_url": ("like", "%/files/%")},
			order_by="creation desc",
			limit=1,
			pluck="file_url",
		)
		if not urls:
			states.append(f"{kind}:none")
			continue
		path = frappe.get_site_path(*([] if private else ["public"]), urls[0].lstrip("/"))
		states.append(f"{kind}:{'ok' if os.access(path, os.R_OK) else 'missing'}")
	return " ".join(states)


def save_cache(frappe):
	"""Write out what Frappe keeps only in this slot's Redis until a scheduled job saves it."""
	from frappe.deferred_insert import save_to_db
	from frappe.model.utils.link_count import update_link_count
	from frappe.model.utils.user_settings import sync_user_settings
	from frappe.utils.global_search import sync_global_search

	for save in (save_to_db, sync_user_settings, sync_global_search, update_link_count):
		save()
		frappe.db.commit()  # nosemgrep: frappe-semgrep-rules.rules.frappe-manual-commit
	return "saved"


def clear_cache(frappe):
	from frappe.website.utils import clear_website_cache

	frappe.clear_cache()
	clear_website_cache()
	return "cleared"


def pause_scheduler(frappe):
	"""In this container's own common config. site_config.json is shared with the other release."""
	from frappe.installer import update_site_config

	update_site_config("pause_scheduler", 1, site_config_path="common_site_config.json")
	return "paused"


def resume_scheduler(frappe):
	from frappe.installer import update_site_config

	update_site_config("pause_scheduler", "None", site_config_path="common_site_config.json")
	return "resumed"


TASKS = {
	"pause-scheduler": pause_scheduler,
	"resume-scheduler": resume_scheduler,
	"pending-jobs": pending_jobs,
	"running-jobs": running_jobs,
	"workers": workers,
	"free-connections": free_connections,
	"files": files,
	"save-cache": save_cache,
	"clear-cache": clear_cache,
}


def main(argv):
	import frappe

	task = TASKS[argv[1]]
	frappe.init(os.environ["SITE_NAME"], sites_path=".")
	frappe.connect()
	try:
		print(task(frappe, *argv[2:]))
	finally:
		frappe.destroy()


if __name__ == "__main__":
	main(sys.argv)
