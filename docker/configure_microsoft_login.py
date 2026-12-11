import importlib
import json
import os
import re
import sys

KEY_DOCTYPE = "Social Login Key"
PROVIDER = "microsoft"
AUTHORITY = "https://login.microsoftonline.com"
CALLBACK_MODULE = "sah_crm.auth.microsoft"
CALLBACK_PATH = f"/api/method/{CALLBACK_MODULE}.callback"
SITE_CONFIG_KEY = "sah_microsoft_login"
ICON = "/assets/frappe/icons/social/office_365.svg"
AUTH_URL_DATA = {"prompt": "select_account", "response_type": "code", "scope": "openid email profile"}

GUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
DOMAIN = re.compile(r"^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")


class ConfigError(Exception):
	pass


class ConfigRefused(ConfigError):
	def __init__(self, message, changes):
		super().__init__(message)
		self.changes = changes


def _flag(env, name, default):
	value = (env.get(name) or default).strip()
	if value not in ("0", "1"):
		raise ConfigError(f"{name} must be 0 or 1, got {value!r}")
	return value == "1"


def _guid(env, name):
	value = (env.get(name) or "").strip().lower()
	if not GUID.match(value):
		raise ConfigError(f"{name} must be a GUID")
	return value


def parse_env(env):
	if not _flag(env, "FRAPPE_MS_LOGIN_ENABLED", "0"):
		return {"enabled": False}

	secret = (env.get("FRAPPE_MS_CLIENT_SECRET") or "").strip()
	if not secret:
		raise ConfigError("FRAPPE_MS_CLIENT_SECRET is not set")

	domains = []
	for domain in (env.get("FRAPPE_MS_ALLOWED_DOMAINS") or "").split(","):
		domain = domain.strip().lower()
		if not domain:
			continue
		if not DOMAIN.match(domain):
			raise ConfigError(f"FRAPPE_MS_ALLOWED_DOMAINS has an invalid domain: {domain!r}")
		if domain not in domains:
			domains.append(domain)
	if not domains:
		raise ConfigError("FRAPPE_MS_ALLOWED_DOMAINS names no domains")

	return {
		"enabled": True,
		"tenant_id": _guid(env, "FRAPPE_MS_TENANT_ID"),
		"client_id": _guid(env, "FRAPPE_MS_CLIENT_ID"),
		"client_secret": secret,
		"allowed_domains": sorted(domains),
		"require_mfa": _flag(env, "FRAPPE_MS_REQUIRE_MFA", "1"),
	}


def desired_key(config):
	endpoint = f"{AUTHORITY}/{config['tenant_id']}/oauth2/v2.0"
	return {
		"enable_social_login": 1,
		"social_login_provider": "Custom",
		"provider_name": "Microsoft",
		"client_id": config["client_id"],
		"custom_base_url": 1,
		"base_url": endpoint,
		"authorize_url": f"{endpoint}/authorize",
		"access_token_url": f"{endpoint}/token",
		"redirect_url": CALLBACK_PATH,
		"api_endpoint": "",
		"api_endpoint_args": "",
		"auth_url_data": AUTH_URL_DATA,
		"user_id_property": "oid",
		"sign_ups": "Deny",
		"icon": ICON,
	}


def desired_site_config(config):
	return {
		"tenant_id": config["tenant_id"],
		"client_id": config["client_id"],
		"allowed_domains": config["allowed_domains"],
		"require_mfa": config["require_mfa"],
	}


def _current(field, value):
	if field == "auth_url_data":
		try:
			return json.loads(value or "{}")
		except ValueError:
			return None
	if isinstance(value, int) or field in ("enable_social_login", "custom_base_url"):
		return int(value or 0)
	return value or ""


def _stored(field, value):
	return json.dumps(value, sort_keys=True) if field == "auth_url_data" else value


def _key_enabled(frappe):
	if not frappe.db.exists(KEY_DOCTYPE, PROVIDER):
		return False
	return bool(int(frappe.db.get_value(KEY_DOCTYPE, PROVIDER, "enable_social_login") or 0))


def _switch_off(frappe):
	if not _key_enabled(frappe):
		return []
	frappe.db.set_value(KEY_DOCTYPE, PROVIDER, "enable_social_login", 0)
	return ["enable_social_login: 1 -> 0"]


def apply_config(frappe, config, *, read_secret, read_site_config, write_site_config, callback_ready):
	if not config["enabled"]:
		return _switch_off(frappe)

	if int(frappe.db.get_single_value("System Settings", "disable_user_pass_login") or 0):
		raise ConfigRefused(
			"password login is disabled in System Settings; Microsoft sign-in must not be the only way in",
			_switch_off(frappe),
		)
	if not callback_ready():
		raise ConfigRefused(f"{CALLBACK_MODULE}.callback is not installed", _switch_off(frappe))

	exists = bool(frappe.db.exists(KEY_DOCTYPE, PROVIDER))
	doc = frappe.get_doc(KEY_DOCTYPE, PROVIDER) if exists else frappe.new_doc(KEY_DOCTYPE)
	changes = []
	for field, value in desired_key(config).items():
		if _current(field, doc.get(field)) != value:
			doc.set(field, _stored(field, value))
			changes.append(field)
	if read_secret() != config["client_secret"]:
		doc.set("client_secret", config["client_secret"])
		changes.append("client_secret")
	if changes:
		if exists:
			doc.save(ignore_permissions=True)
		else:
			doc.insert(ignore_permissions=True)

	if read_site_config() != desired_site_config(config):
		write_site_config(desired_site_config(config))
		changes.append(f"site config {SITE_CONFIG_KEY}")

	verify_config(frappe, config, read_secret=read_secret, read_site_config=read_site_config)
	return changes


def verify_config(frappe, config, *, read_secret, read_site_config):
	if not frappe.db.exists(KEY_DOCTYPE, PROVIDER):
		raise ConfigError(f"read-back: {KEY_DOCTYPE} {PROVIDER!r} does not exist")
	doc = frappe.get_doc(KEY_DOCTYPE, PROVIDER)
	for field, value in desired_key(config).items():
		if _current(field, doc.get(field)) != value:
			raise ConfigError(f"read-back mismatch on {field}")
	if read_secret() != config["client_secret"]:
		raise ConfigError("read-back mismatch on client_secret")
	if read_site_config() != desired_site_config(config):
		raise ConfigError(f"read-back mismatch on site config {SITE_CONFIG_KEY}")


def callback_ready():
	try:
		module = importlib.import_module(CALLBACK_MODULE)
	except Exception:
		return False
	return callable(getattr(module, "callback", None))


def main(argv):
	if len(argv) != 2:
		print("usage: configure_microsoft_login.py <site>", file=sys.stderr)
		return 2

	try:
		config = parse_env(os.environ)
	except ConfigError as e:
		print(f"Microsoft sign-in config error: {e}", file=sys.stderr)
		return 1

	import frappe
	from frappe.installer import update_site_config
	from frappe.utils.password import get_decrypted_password

	frappe.init(site=argv[1], sites_path=".")
	frappe.connect()
	try:
		changes = apply_config(
			frappe,
			config,
			read_secret=lambda: get_decrypted_password(
				KEY_DOCTYPE, PROVIDER, "client_secret", raise_exception=False
			),
			read_site_config=lambda: frappe.get_site_config().get(SITE_CONFIG_KEY),
			write_site_config=lambda value: update_site_config(SITE_CONFIG_KEY, value),
			callback_ready=callback_ready,
		)
		# Standalone boot script: Frappe never auto-commits here.
		frappe.db.commit()  # nosemgrep: frappe-semgrep-rules.rules.frappe-manual-commit
	except ConfigRefused as e:
		frappe.db.commit()  # nosemgrep: frappe-semgrep-rules.rules.frappe-manual-commit
		print(f"Microsoft sign-in refused: {e}; the sign-in button is off", file=sys.stderr)
		for change in e.changes:
			print(f"  {change}", file=sys.stderr)
		return 1
	except ConfigError as e:
		frappe.db.rollback()
		print(f"Microsoft sign-in config error: {e}", file=sys.stderr)
		return 1
	except Exception:
		frappe.db.rollback()
		raise
	finally:
		frappe.destroy()

	state = "ENABLED" if config["enabled"] else "disabled"
	print(f"Microsoft sign-in configured — {state}; {len(changes)} change(s)")
	for change in changes:
		print(f"  {change}")
	return 0


if __name__ == "__main__":
	sys.exit(main(sys.argv))
