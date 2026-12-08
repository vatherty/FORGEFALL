# update_integrity.gd — shared integrity primitives for the in-game updaters.
# Purpose: ONE implementation of the three checks that decide whether a
# downloaded update may be executed. Before this existed, both updaters
# (Android APK + PC zip) checked only "the HTTP request succeeded" and then
# handed the bytes to the OS, so whoever controlled the update site — or
# anything between the player and it — got code execution on every client.
#
# The three checks:
#   1. TRANSPORT: the URL must be https.
#   2. ORIGIN:   the URL host must be one of the allowlisted hosts. The
#                manifest is fetched from a trusted base URL; a manifest
#                that points somewhere else is treated as hostile.
#   3. CONTENT:  the downloaded file's SHA-256 must equal the digest the
#                manifest declares. A mismatch deletes the file and the
#                install never runs.
#
# Residual risk, stated honestly: a fully compromised update site can
# change the digest in the manifest as well as the artefact. Closing that
# requires a signing key held offline, which this project does not have.
# These checks stop corrupt transfers, CDN/redirect tampering, and a
# manifest that has been swapped for one pointing at an attacker host.
#
# No class_name: referenced as `const UpdateIntegrity = preload(...)` so it
# parses standalone and cannot collide with an autoload.
extends RefCounted

## A SHA-256 digest in lowercase or uppercase hex.
const SHA256_HEX_LENGTH := 64

## Hosts allowed to serve an update for this project. `Tuning.UPDATE_BASE_URL`
## is added at call time; these cover the GitHub release assets the README
## says large downloads are served from.
const EXTRA_ALLOWED_HOSTS := [
	"github.com",
	"objects.githubusercontent.com",
	"raw.githubusercontent.com",
]


## True when `value` looks like a 64-character hex SHA-256 digest.
static func is_sha256_hex(value: String) -> bool:
	if value.length() != SHA256_HEX_LENGTH:
		return false
	for ch in value:
		if not ("0123456789abcdefABCDEF".contains(ch)):
			return false
	return true


## Lowercase host part of an absolute URL, or "" when it cannot be parsed.
## Hand-rolled on purpose: the updater must not depend on URL parsing
## behaviour that differs between platforms/builds.
static func url_host(url: String) -> String:
	var rest := ""
	if url.begins_with("https://"):
		rest = url.substr(8)
	elif url.begins_with("http://"):
		rest = url.substr(7)
	else:
		return ""
	var slash := rest.find("/")
	if slash >= 0:
		rest = rest.substr(0, slash)
	# Drop an optional userinfo section and port.
	var at := rest.rfind("@")
	if at >= 0:
		rest = rest.substr(at + 1)
	var colon := rest.rfind(":")
	if colon >= 0:
		rest = rest.substr(0, colon)
	return rest.to_lower()


## True when `url` is https AND its host is `allowed_hosts` (case-insensitive).
static func is_allowed_url(url: String, allowed_hosts: Array) -> bool:
	if not url.begins_with("https://"):
		return false
	var host := url_host(url)
	if host.is_empty():
		return false
	for allowed in allowed_hosts:
		if host == str(allowed).to_lower():
			return true
	return false


## The allowlist for this build: the update site's own host plus the GitHub
## asset hosts. Hosts not derived from Tuning.UPDATE_BASE_URL are ignored.
static func allowed_hosts(update_base_url: String) -> Array:
	var out: Array = []
	var base_host := url_host(update_base_url)
	if not base_host.is_empty():
		out.append(base_host)
	for h in EXTRA_ALLOWED_HOSTS:
		if h not in out:
			out.append(h)
	return out


## SHA-256 of `path` as lowercase hex, or "" when the file cannot be read.
static func file_sha256(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	return FileAccess.get_sha256(path).to_lower()


## True when `path` exists and hashes to `expected_hex`.
## An empty or malformed expectation is always false (fail closed).
static func verify_file(path: String, expected_hex: String) -> bool:
	if not is_sha256_hex(expected_hex):
		return false
	var actual := file_sha256(path)
	if actual.is_empty():
		return false
	return actual == expected_hex.to_lower()
