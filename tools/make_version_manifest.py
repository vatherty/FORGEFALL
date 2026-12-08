#!/usr/bin/env python3
"""Generate the FORGEFALL update manifests WITH their integrity digests.

The in-game updaters now refuse a manifest that does not carry a SHA-256 for
the current platform (scripts/core/update_integrity.gd), because before that
the updater executed whatever it downloaded. This script is the publish-flow
side of that contract: it hashes the real artefacts and writes the manifests,
so a release cannot be published with a missing or stale digest by accident.

Usage:
  ./tools/make_version_manifest.py \
      --version-code 50 --version-name 0.7.0 \
      --changelog "Two new maps." \
      --apk   builds/forgefall-v0.7.0-debug.apk \
      --linux builds/forgefall-v0.7.0-linux.zip \
      --windows builds/forgefall-v0.7.0-windows.zip \
      --out-dir updates

Writes:
  <out>/version.json     {version_code, version_name, changelog, apk_url, apk_sha256}
  <out>/version_pc.json  {version_code, version_name, changelog,
                          windows_url, windows_sha256, linux_url, linux_sha256}

URLs default to <base-url>/<filename> and must be https on an allowlisted
host (the project Pages host, github.com, or the GitHub asset CDN) or the
updater will reject the manifest.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import sys

DEFAULT_BASE = "https://vatherty.github.io/Forgefall-updates/"
ALLOWED_HOSTS = {
    "vatherty.github.io",
    "github.com",
    "objects.githubusercontent.com",
    "raw.githubusercontent.com",
}


def sha256_of(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def url_host(url: str) -> str:
    if "://" not in url:
        return ""
    rest = url.split("://", 1)[1]
    return rest.split("/", 1)[0].split("@")[-1].split(":")[0].lower()


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--version-code", type=int, required=True)
    ap.add_argument("--version-name", required=True)
    ap.add_argument("--changelog", default="")
    ap.add_argument("--apk")
    ap.add_argument("--linux")
    ap.add_argument("--windows")
    ap.add_argument("--base-url", default=DEFAULT_BASE)
    ap.add_argument("--out-dir", default="updates")
    args = ap.parse_args(argv)

    if args.version_code <= 0:
        print("ERROR: --version-code must be positive (the updater ignores 0).", file=sys.stderr)
        return 2
    if not (args.apk or args.linux or args.windows):
        print("ERROR: give at least one of --apk/--linux/--windows.", file=sys.stderr)
        return 2

    base = args.base_url.rstrip("/") + "/"
    if not base.startswith("https://"):
        print("ERROR: --base-url must be https.", file=sys.stderr)
        return 2
    if url_host(base) not in ALLOWED_HOSTS:
        print(f"ERROR: base host '{url_host(base)}' is not allowlisted.", file=sys.stderr)
        return 2

    def entry(path_arg: str) -> dict[str, str]:
        p = pathlib.Path(path_arg)
        if not p.is_file():
            raise SystemExit(f"ERROR: no such artefact: {p}")
        return {"url": base + p.name, "sha256": sha256_of(p)}

    out = pathlib.Path(args.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    wrote = []

    if args.apk:
        apk = entry(args.apk)
        doc = {
            "version_code": args.version_code,
            "version_name": args.version_name,
            "changelog": args.changelog,
            "apk_url": apk["url"],
            "apk_sha256": apk["sha256"],
        }
        (out / "version.json").write_text(json.dumps(doc, indent=2) + "\n")
        wrote.append((out / "version.json", doc))

    if args.linux or args.windows:
        doc = {
            "version_code": args.version_code,
            "version_name": args.version_name,
            "changelog": args.changelog,
        }
        if args.windows:
            win = entry(args.windows)
            doc["windows_url"] = win["url"]
            doc["windows_sha256"] = win["sha256"]
        if args.linux:
            lin = entry(args.linux)
            doc["linux_url"] = lin["url"]
            doc["linux_sha256"] = lin["sha256"]
        (out / "version_pc.json").write_text(json.dumps(doc, indent=2) + "\n")
        wrote.append((out / "version_pc.json", doc))

    for path, doc in wrote:
        print(f"wrote {path}")
        for key, value in doc.items():
            if key.endswith("_sha256"):
                print(f"  {key}: {value}")
    print("Upload the ARTEFACTS first, then these manifests.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
