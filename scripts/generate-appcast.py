#!/usr/bin/env python3
"""Generates/updates Sparkle 2 `appcast.xml` for Postmark.

Signs the local DMG with Sparkle's `sign_update` binary (using SPARKLE_PRIV_KEY
via stdin in CI, or the local macOS Keychain when run interactively) and merges
the release entry into any existing appcast feed so prior releases stay intact.

Usage:
    python3 scripts/generate-appcast.py \
        --dmg build/Postmark.dmg \
        --version 0.2.0 \
        --build 1 \
        --tag v0.2.0 \
        --output appcast.xml \
        [--existing https://bencolson.github.io/Postmark/appcast.xml]
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from email.utils import format_datetime
from pathlib import Path

REPO = "bencolson/Postmark"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
MIN_MACOS = "14.0"

ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)


def find_sign_update(root: Path) -> Path:
    candidates: list[Path] = []
    if env_bin := os.environ.get("SPARKLE_BIN_DIR"):
        candidates.append(Path(env_bin) / "sign_update")
    candidates.extend([
        root / "build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update",
        root / ".build/artifacts/sparkle/Sparkle/bin/sign_update",
        root / "bin/sign_update",
    ])
    if on_path := shutil.which("sign_update"):
        candidates.append(Path(on_path))

    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate

    sys.exit(
        "❌ Could not find Sparkle's `sign_update` binary. "
        "Run `make build` first so Xcode resolves the Sparkle package, or set SPARKLE_BIN_DIR."
    )


def sign_dmg(sign_update: Path, dmg: Path) -> str:
    priv_key = os.environ.get("SPARKLE_PRIV_KEY", "").strip()
    if priv_key:
        proc = subprocess.run(
            [str(sign_update), "--ed-key-file", "-", "-p", str(dmg)],
            input=priv_key + "\n",
            capture_output=True,
            text=True,
            check=False,
        )
    else:
        proc = subprocess.run(
            [str(sign_update), "-p", str(dmg)],
            capture_output=True,
            text=True,
            check=False,
        )

    if proc.returncode != 0:
        sys.exit(f"❌ sign_update failed ({proc.returncode}): {proc.stderr.strip()}")

    sig = proc.stdout.strip().splitlines()[-1].strip()
    if not sig:
        sys.exit("❌ sign_update produced an empty EdDSA signature")
    return sig


def load_existing_items(source: str | None) -> list[ET.Element]:
    if not source:
        return []
    raw: bytes | None = None
    if source.startswith(("http://", "https://")):
        try:
            with urllib.request.urlopen(source, timeout=15) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return []
            print(f"⚠️  Could not fetch existing appcast ({exc}) — starting fresh")
            return []
        except Exception as exc:
            print(f"⚠️  Could not fetch existing appcast ({exc}) — starting fresh")
            return []
    else:
        p = Path(source)
        if not p.is_file():
            return []
        raw = p.read_bytes()

    try:
        tree = ET.fromstring(raw)
    except ET.ParseError as exc:
        print(f"⚠️  Existing appcast was invalid XML ({exc}) — starting fresh")
        return []

    channel = tree.find("channel")
    return list(channel.findall("item")) if channel is not None else []


def item_version_key(item: ET.Element) -> tuple[str, str]:
    ver = item.findtext(f"{{{SPARKLE_NS}}}version") or ""
    short = item.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or ""
    return (ver, short)


def make_item(version: str, build: str, tag: str, dmg: Path, signature: str) -> ET.Element:
    release_url = f"https://github.com/{REPO}/releases/tag/{tag}"
    dmg_url = f"https://github.com/{REPO}/releases/download/{tag}/{dmg.name}"
    length = str(dmg.stat().st_size)

    item = ET.Element("item")
    ET.SubElement(item, "title").text = f"Version {version}"
    ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = build
    ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = MIN_MACOS
    ET.SubElement(item, f"{{{SPARKLE_NS}}}releaseNotesLink").text = release_url
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, "link").text = release_url
    ET.SubElement(
        item,
        "enclosure",
        {
            "url": dmg_url,
            f"{{{SPARKLE_NS}}}edSignature": signature,
            "length": length,
            "type": "application/octet-stream",
        },
    )
    return item


def main() -> int:
    root_dir = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Generate Sparkle 2 appcast.xml for Postmark.")
    parser.add_argument("--dmg", required=True, type=Path, help="Path to notarized Postmark.dmg")
    parser.add_argument("--version", required=True, help="Marketing SemVer (e.g. 0.2.0)")
    parser.add_argument("--build", required=True, help="Monotonic build number (CFBundleVersion)")
    parser.add_argument("--tag", help="GitHub release tag (defaults to v<version>)")
    parser.add_argument("--existing", help="Existing appcast.xml file path or URL to preserve history")
    parser.add_argument("--output", default="appcast.xml", type=Path, help="Output appcast.xml path")
    args = parser.parse_args()

    if not args.dmg.is_file():
        sys.exit(f"❌ DMG not found: {args.dmg}")

    tag = args.tag or f"v{args.version}"
    sign_update = find_sign_update(root_dir)
    signature = sign_dmg(sign_update, args.dmg)

    new_item = make_item(args.version, args.build, tag, args.dmg, signature)
    existing_items = [
        it for it in load_existing_items(args.existing)
        if item_version_key(it) != (args.build, args.version)
    ]

    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Postmark"
    ET.SubElement(channel, "link").text = f"https://github.com/{REPO}"
    ET.SubElement(channel, "description").text = "Inbox triage and production-doc forwarding for Apple Mail."
    ET.SubElement(channel, "language").text = "en"

    channel.append(new_item)
    for old_item in existing_items[:20]:
        channel.append(old_item)

    ET.indent(rss, space="  ")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    ET.ElementTree(rss).write(args.output, encoding="utf-8", xml_declaration=True)
    print(f"✅ Wrote {args.output} (v{args.version} build {args.build}, {1 + len(existing_items[:20])} item(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
