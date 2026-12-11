import io
import json
import os
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import configure_microsoft_login as cml

TENANT = "11111111-2222-3333-4444-555555555555"
CLIENT = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
SECRET = "Abc8Q~not-a-real-secret_value.123"

ENV = {
	"FRAPPE_MS_LOGIN_ENABLED": "1",
	"FRAPPE_MS_TENANT_ID": TENANT,
	"FRAPPE_MS_CLIENT_ID": CLIENT,
	"FRAPPE_MS_CLIENT_SECRET": SECRET,
	"FRAPPE_MS_ALLOWED_DOMAINS": "sahdiagnostics.com",
}


class FakeSite:
	def __init__(self, key=None, secret=None, site_config=None, pass_login_disabled=0, callback=True):
		self.key = dict(key) if key is not None else None
		self.secret = secret
		self.site_config = site_config
		self.settings = {"disable_user_pass_login": pass_login_disabled}
		self.callback = callback
		self.saves = []
		self.set_values = []
		self.drop_fields = set()
		self.drop_secret = False
		self.drop_site_config = False

	def read_secret(self):
		return self.secret

	def read_site_config(self):
		return self.site_config

	def write_site_config(self, value):
		if not self.drop_site_config:
			self.site_config = json.loads(json.dumps(value))

	def callback_ready(self):
		return self.callback

	def hooks(self):
		return {
			"read_secret": self.read_secret,
			"read_site_config": self.read_site_config,
			"write_site_config": self.write_site_config,
			"callback_ready": self.callback_ready,
		}


class FakeDoc:
	def __init__(self, site, fields):
		self.site = site
		self.fields = dict(fields)

	def get(self, field):
		return self.fields.get(field)

	def set(self, field, value):
		self.fields[field] = value

	def _persist(self, action):
		secret = self.fields.pop("client_secret", None)
		if secret is not None and not self.site.drop_secret:
			self.site.secret = secret
		self.site.key = {k: v for k, v in self.fields.items() if k not in self.site.drop_fields}
		self.site.saves.append(action)

	def save(self, ignore_permissions=False):
		assert ignore_permissions
		self._persist("save")

	def insert(self, ignore_permissions=False):
		assert ignore_permissions
		self._persist("insert")


class FakeDB:
	def __init__(self, site):
		self.site = site
		self.committed = False
		self.rolled_back = False

	def exists(self, doctype, name):
		assert (doctype, name) == ("Social Login Key", "microsoft")
		return self.site.key is not None

	def get_value(self, doctype, name, field):
		assert (doctype, name, field) == ("Social Login Key", "microsoft", "enable_social_login")
		return self.site.key.get(field)

	def set_value(self, doctype, name, field, value):
		self.site.set_values.append((field, value))
		self.site.key[field] = value

	def get_single_value(self, doctype, field):
		assert doctype == "System Settings"
		return self.site.settings.get(field)

	def commit(self):
		self.committed = True

	def rollback(self):
		self.rolled_back = True


class FakeFrappe:
	def __init__(self, site):
		self.site = site
		self.db = FakeDB(site)
		self.destroyed = False

	def get_doc(self, doctype, name):
		assert (doctype, name) == ("Social Login Key", "microsoft")
		return FakeDoc(self.site, self.site.key)

	def new_doc(self, doctype):
		assert doctype == "Social Login Key"
		return FakeDoc(self.site, {})

	def init(self, site, sites_path):
		self.site_name = site

	def connect(self):
		pass

	def destroy(self):
		self.destroyed = True


def configured_site():
	site = FakeSite()
	cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())
	site.saves.clear()
	return site


class ParseEnv(unittest.TestCase):
	def test_off_by_default(self):
		self.assertEqual(cml.parse_env({}), {"enabled": False})

	def test_off_ignores_the_other_values(self):
		self.assertEqual(
			cml.parse_env({"FRAPPE_MS_LOGIN_ENABLED": "0", "FRAPPE_MS_TENANT_ID": "junk"}), {"enabled": False}
		)

	def test_enabled_config_is_normalised(self):
		config = cml.parse_env(
			dict(
				ENV,
				FRAPPE_MS_TENANT_ID=f" {TENANT.upper()} ",
				FRAPPE_MS_ALLOWED_DOMAINS=" SAHDiagnostics.com, sah.example.org ,sahdiagnostics.com,",
			)
		)
		self.assertEqual(
			config,
			{
				"enabled": True,
				"tenant_id": TENANT,
				"client_id": CLIENT,
				"client_secret": SECRET,
				"allowed_domains": ["sah.example.org", "sahdiagnostics.com"],
				"require_mfa": True,
			},
		)

	def test_mfa_requirement_can_be_switched_off(self):
		self.assertFalse(cml.parse_env(dict(ENV, FRAPPE_MS_REQUIRE_MFA="0"))["require_mfa"])

	def test_invalid_values_are_rejected(self):
		for name, value in (
			("FRAPPE_MS_LOGIN_ENABLED", "yes"),
			("FRAPPE_MS_REQUIRE_MFA", "true"),
			("FRAPPE_MS_TENANT_ID", ""),
			("FRAPPE_MS_TENANT_ID", "common"),
			("FRAPPE_MS_TENANT_ID", "organizations"),
			("FRAPPE_MS_CLIENT_ID", "not-a-guid"),
			("FRAPPE_MS_CLIENT_SECRET", "   "),
			("FRAPPE_MS_ALLOWED_DOMAINS", ""),
			("FRAPPE_MS_ALLOWED_DOMAINS", " , "),
			("FRAPPE_MS_ALLOWED_DOMAINS", "sahdiagnostics"),
			("FRAPPE_MS_ALLOWED_DOMAINS", "*.sahdiagnostics.com"),
			("FRAPPE_MS_ALLOWED_DOMAINS", "user@sahdiagnostics.com"),
		):
			with self.subTest(name=name, value=value):
				with self.assertRaises(cml.ConfigError):
					cml.parse_env(dict(ENV, **{name: value}))

	def test_error_never_echoes_the_secret(self):
		with self.assertRaises(cml.ConfigError) as raised:
			cml.parse_env(dict(ENV, FRAPPE_MS_TENANT_ID=SECRET))
		self.assertNotIn(SECRET, str(raised.exception))


class ApplyEnabled(unittest.TestCase):
	def test_creates_a_tenant_locked_key_that_refuses_sign_ups(self):
		site = FakeSite()
		changes = cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())
		self.assertEqual(site.saves, ["insert"])
		self.assertEqual(site.key["base_url"], f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0")
		self.assertEqual(
			site.key["authorize_url"], f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0/authorize"
		)
		self.assertEqual(
			site.key["access_token_url"], f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0/token"
		)
		self.assertNotIn("/common/", json.dumps(site.key))
		self.assertEqual(site.key["redirect_url"], "/api/method/sah_crm.auth.microsoft.callback")
		self.assertEqual(
			(site.key["sign_ups"], site.key["enable_social_login"], site.key["provider_name"]),
			("Deny", 1, "Microsoft"),
		)
		self.assertEqual(
			json.loads(site.key["auth_url_data"]),
			{"response_type": "code", "scope": "openid email profile", "prompt": "select_account"},
		)
		self.assertEqual(site.key["icon"], "/assets/frappe/icons/social/office_365.svg")
		self.assertEqual(site.secret, SECRET)
		self.assertNotIn("client_secret", site.key)
		self.assertEqual(
			site.site_config,
			{
				"tenant_id": TENANT,
				"client_id": CLIENT,
				"allowed_domains": ["sahdiagnostics.com"],
				"require_mfa": True,
			},
		)
		self.assertIn("client_secret", changes)

	def test_second_run_writes_nothing(self):
		site = configured_site()
		changes = cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())
		self.assertEqual((changes, site.saves), ([], []))

	def test_hand_edited_token_url_is_put_back(self):
		site = configured_site()
		site.key["access_token_url"] = "https://attacker.example/token"
		changes = cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())
		self.assertEqual(changes, ["access_token_url"])
		self.assertEqual(
			site.key["access_token_url"], f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0/token"
		)

	def test_hand_enabled_sign_ups_are_denied_again(self):
		site = configured_site()
		site.key["sign_ups"] = "Allow"
		self.assertEqual(cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks()), ["sign_ups"])
		self.assertEqual(site.key["sign_ups"], "Deny")

	def test_rotated_secret_is_written(self):
		site = configured_site()
		changes = cml.apply_config(
			FakeFrappe(site), cml.parse_env(dict(ENV, FRAPPE_MS_CLIENT_SECRET="rotated")), **site.hooks()
		)
		self.assertEqual((changes, site.secret), (["client_secret"], "rotated"))

	def test_auth_url_data_with_other_spacing_is_not_rewritten(self):
		site = configured_site()
		site.key["auth_url_data"] = json.dumps(
			{"scope": "openid email profile", "response_type": "code", "prompt": "select_account"}, indent=2
		)
		self.assertEqual(cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks()), [])

	def test_unreadable_auth_url_data_is_rewritten(self):
		site = configured_site()
		site.key["auth_url_data"] = "{not json"
		self.assertEqual(
			cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks()), ["auth_url_data"]
		)

	def test_changed_domains_update_the_site_config_only(self):
		site = configured_site()
		changes = cml.apply_config(
			FakeFrappe(site), cml.parse_env(dict(ENV, FRAPPE_MS_ALLOWED_DOMAINS="other.org")), **site.hooks()
		)
		self.assertEqual(changes, ["site config sah_microsoft_login"])
		self.assertEqual(site.site_config["allowed_domains"], ["other.org"])
		self.assertEqual(site.saves, [])


class ApplyRefusals(unittest.TestCase):
	def test_disabled_password_login_switches_microsoft_off(self):
		site = configured_site()
		site.settings["disable_user_pass_login"] = 1
		with self.assertRaises(cml.ConfigRefused) as raised:
			cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())
		self.assertEqual(site.key["enable_social_login"], 0)
		self.assertEqual(raised.exception.changes, ["enable_social_login: 1 -> 0"])

	def test_missing_callback_switches_microsoft_off(self):
		site = configured_site()
		site.callback = False
		with self.assertRaises(cml.ConfigRefused) as raised:
			cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())
		self.assertIn("sah_crm.auth.microsoft.callback", str(raised.exception))
		self.assertEqual(site.key["enable_social_login"], 0)

	def test_missing_callback_on_a_fresh_site_creates_nothing(self):
		site = FakeSite(callback=False)
		with self.assertRaises(cml.ConfigRefused):
			cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())
		self.assertEqual((site.key, site.secret, site.site_config), (None, None, None))

	def test_field_that_does_not_stick_fails_the_read_back(self):
		site = FakeSite()
		site.drop_fields = {"sign_ups"}
		with self.assertRaisesRegex(cml.ConfigError, "sign_ups"):
			cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())

	def test_secret_that_does_not_stick_fails_the_read_back(self):
		site = FakeSite()
		site.drop_secret = True
		with self.assertRaisesRegex(cml.ConfigError, "client_secret"):
			cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())

	def test_site_config_that_does_not_stick_fails_the_read_back(self):
		site = FakeSite()
		site.drop_site_config = True
		with self.assertRaisesRegex(cml.ConfigError, "site config"):
			cml.apply_config(FakeFrappe(site), cml.parse_env(ENV), **site.hooks())


class ApplyDisabled(unittest.TestCase):
	def test_switches_an_enabled_key_off_and_keeps_its_settings(self):
		site = configured_site()
		changes = cml.apply_config(FakeFrappe(site), {"enabled": False}, **site.hooks())
		self.assertEqual(changes, ["enable_social_login: 1 -> 0"])
		self.assertEqual((site.key["enable_social_login"], site.key["sign_ups"]), (0, "Deny"))

	def test_nothing_to_do_on_a_site_without_the_key(self):
		site = FakeSite()
		self.assertEqual(cml.apply_config(FakeFrappe(site), {"enabled": False}, **site.hooks()), [])
		self.assertIsNone(site.key)

	def test_already_off_writes_nothing(self):
		site = configured_site()
		site.key["enable_social_login"] = 0
		self.assertEqual(cml.apply_config(FakeFrappe(site), {"enabled": False}, **site.hooks()), [])
		self.assertEqual(site.set_values, [])


class Main(unittest.TestCase):
	def run_main(self, env, site):
		fake = FakeFrappe(site)
		out, err = io.StringIO(), io.StringIO()
		modules = {
			"frappe": fake,
			"frappe.installer": mock.Mock(
				update_site_config=lambda key, value: site.write_site_config(value)
			),
			"frappe.utils.password": mock.Mock(get_decrypted_password=lambda *a, **k: site.read_secret()),
		}
		fake.get_site_config = lambda: {"sah_microsoft_login": site.site_config}
		with (
			mock.patch.dict(os.environ, env, clear=True),
			mock.patch.dict(sys.modules, modules),
			mock.patch.object(cml, "callback_ready", site.callback_ready),
			redirect_stdout(out),
			redirect_stderr(err),
		):
			code = cml.main(["configure_microsoft_login.py", "erp.example.test"])
		return code, out.getvalue(), err.getvalue(), fake

	def test_success_commits_and_reports_without_the_secret(self):
		code, out, err, fake = self.run_main(ENV, FakeSite())
		self.assertEqual(code, 0)
		self.assertTrue(fake.db.committed and fake.destroyed)
		self.assertIn("Microsoft sign-in configured — ENABLED", out)
		self.assertNotIn(SECRET, out + err)

	def test_disabled_reports_disabled(self):
		code, out, _err, _fake = self.run_main({}, FakeSite())
		self.assertEqual(code, 0)
		self.assertIn("Microsoft sign-in configured — disabled; 0 change(s)", out)

	def test_refusal_commits_the_switch_off_and_exits_non_zero(self):
		site = configured_site()
		site.callback = False
		code, _out, err, fake = self.run_main(ENV, site)
		self.assertEqual(code, 1)
		self.assertTrue(fake.db.committed)
		self.assertFalse(fake.db.rolled_back)
		self.assertIn("the sign-in button is off", err)
		self.assertEqual(site.key["enable_social_login"], 0)

	def test_read_back_failure_rolls_back_and_exits_non_zero(self):
		site = FakeSite()
		site.drop_secret = True
		code, _out, err, fake = self.run_main(ENV, site)
		self.assertEqual(code, 1)
		self.assertTrue(fake.db.rolled_back and fake.destroyed)
		self.assertFalse(fake.db.committed)
		self.assertNotIn(SECRET, err)

	def test_unexpected_error_propagates(self):
		site = FakeSite()
		site.callback_ready = mock.Mock(side_effect=RuntimeError("boom"))
		with self.assertRaises(RuntimeError):
			self.run_main(ENV, site)

	def test_bad_env_exits_before_touching_the_site(self):
		site = FakeSite()
		code, _out, err, fake = self.run_main(dict(ENV, FRAPPE_MS_CLIENT_ID="nope"), site)
		self.assertEqual(code, 1)
		self.assertIn("FRAPPE_MS_CLIENT_ID must be a GUID", err)
		self.assertFalse(fake.db.committed or fake.db.rolled_back)

	def test_missing_site_argument_is_a_usage_error(self):
		err = io.StringIO()
		with redirect_stderr(err):
			self.assertEqual(cml.main(["configure_microsoft_login.py"]), 2)


class CallbackReady(unittest.TestCase):
	def test_missing_module_is_not_ready(self):
		with mock.patch.object(cml.importlib, "import_module", side_effect=ImportError("no sah_crm")):
			self.assertFalse(cml.callback_ready())

	def test_module_without_callback_is_not_ready(self):
		with mock.patch.object(cml.importlib, "import_module", return_value=object()):
			self.assertFalse(cml.callback_ready())

	def test_module_with_callback_is_ready(self):
		with mock.patch.object(cml.importlib, "import_module", return_value=mock.Mock(callback=lambda: None)):
			self.assertTrue(cml.callback_ready())


if __name__ == "__main__":
	unittest.main()
