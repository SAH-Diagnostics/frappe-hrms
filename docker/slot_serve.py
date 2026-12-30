"""Web server of an ERP slot (VC-891): `bench serve --noreload` without Werkzeug's debugger.

frappe.app.serve() switches the interactive debugger on unless CI is set, and CI changes other
things as well. serve() imports run_simple when it is called, so replacing it here is enough.
Runs from the bench's sites folder.
"""

import os

import werkzeug.serving

run_simple = werkzeug.serving.run_simple


def run_without_debugger(*args, **kwargs):
	kwargs.update(use_debugger=False, use_evalex=False, use_reloader=False)
	return run_simple(*args, **kwargs)


if __name__ == "__main__":
	werkzeug.serving.run_simple = run_without_debugger

	from frappe.app import serve

	serve(port=8000, no_reload=True, site=os.environ["SITE_NAME"], sites_path=".")
