#!/usr/bin/env python3
"""Extract bilingual release notes from CHANGELOG.md and inject them into Sparkle appcast.xml.

Sparkle's `generate_appcast` only writes a single-language description per item.
This script renders both `### 简体中文` and `### English` sections for a release version
into HTML and writes `<description xml:lang="zh-Hans">` and `<description xml:lang="en">`
entries for the matching `<sparkle:version>` item so Sparkle picks the user's system language.
"""

from __future__ import annotations

import argparse
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from xml.sax.saxutils import escape


def format_inline(text: str) -> str:
    escaped = escape(text.strip())
    return re.sub(r"`([^`]+)`", r"<code>\1</code>", escaped)


def render_html(markdown: str) -> str:
    groups = re.split(r"^#### ", markdown, flags=re.MULTILINE)[1:]
    rendered: list[str] = []
    for group in groups:
        lines = group.strip().splitlines()
        if not lines:
            continue
        title = lines[0].strip()
        items = [
            f"<li>{format_inline(line[2:])}</li>"
            for line in lines[1:]
            if line.startswith("- ") and line[2:].strip()
        ]
        if items:
            rendered.append(f"<h3>{escape(title)}</h3>\n<ul>{''.join(items)}</ul>")
    return "\n".join(rendered)


def extract_version_section(changelog_text: str, version: str) -> str:
    pattern = re.compile(
        rf"^## {re.escape(version)}(?:\s|$).*?\n([\s\S]*?)(?=^## |\Z)",
        flags=re.MULTILINE,
    )
    match = pattern.search(changelog_text)
    if not match:
        raise ValueError(f"CHANGELOG.md has no section for version {version}")
    return match.group(1)


def extract_language_section(section: str, heading: str) -> str:
    pattern = re.compile(
        rf"^### {re.escape(heading)}\s*\n([\s\S]*?)(?=^### |\Z)",
        flags=re.MULTILINE,
    )
    match = pattern.search(section)
    if not match:
        raise ValueError(f"Missing '### {heading}' section in release notes")
    return match.group(1)


def extract_bilingual_html(changelog_text: str, version: str) -> tuple[str, str]:
    section = extract_version_section(changelog_text, version)
    zh_html = render_html(extract_language_section(section, "简体中文"))
    en_html = render_html(extract_language_section(section, "English"))
    if "<li>" not in zh_html or "<li>" not in en_html:
        raise ValueError(
            f"CHANGELOG.md section for {version} must contain bullet items for both 简体中文 and English"
        )
    for lang, html in (("zh-Hans", zh_html), ("en", en_html)):
        if "]]>" in html:
            raise ValueError(f"Release notes ({lang}) cannot contain ']]>'")
    return zh_html, en_html


def display_version_label(version: str, revision: int) -> str:
    return f"{version} ({revision})" if revision > 0 else version


def inject_notes_into_appcast(
    appcast_text: str,
    build: str,
    zh_html: str,
    en_html: str,
    display_version: str | None = None,
) -> str:
    version_tag = f"<sparkle:version>{build}</sparkle:version>"
    matched = 0

    def update_item(match: re.Match[str]) -> str:
        nonlocal matched
        item = match.group(0)
        if version_tag not in item:
            return item
        matched += 1

        # Remove any existing <description> elements (idempotent re-runs).
        item = re.sub(
            r"[ \t]*<description\b[^>]*>[\s\S]*?</description>[ \t]*\r?\n?",
            "",
            item,
        )

        enclosure_match = re.search(r"([ \t]*)<enclosure\b", item)
        if not enclosure_match:
            raise ValueError(f"Appcast item for build {build} has no <enclosure> element")

        indent = enclosure_match.group(1)
        descriptions = (
            f'{indent}<description xml:lang="zh-Hans"><![CDATA[{zh_html}]]></description>\n'
            f'{indent}<description xml:lang="en"><![CDATA[{en_html}]]></description>\n'
        )
        insert_at = enclosure_match.start()
        item = item[:insert_at] + descriptions + item[insert_at:]

        if display_version:
            escaped_label = escape(display_version)
            item = re.sub(
                r"<sparkle:shortVersionString>.*?</sparkle:shortVersionString>",
                lambda _: f"<sparkle:shortVersionString>{escaped_label}</sparkle:shortVersionString>",
                item,
            )
            item = re.sub(
                r"<title>.*?</title>",
                lambda _: f"<title>wdrop {escaped_label}</title>",
                item,
                count=1,
            )

        return item

    result = re.sub(r"<item\b[^>]*>[\s\S]*?</item>", update_item, appcast_text)
    if matched == 0:
        raise ValueError(f"Appcast has no <item> matching {version_tag}")
    if matched > 1:
        raise ValueError(f"Appcast has multiple <item> entries matching {version_tag}")

    ET.fromstring(result)
    return result


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Validate CHANGELOG.md bilingual notes and inject them into Sparkle appcast.xml."
    )
    parser.add_argument("--changelog", type=Path, required=True, help="Path to CHANGELOG.md")
    parser.add_argument("--version", required=True, help="Release version (e.g. 1.4.0)")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Validate that CHANGELOG.md has bilingual release notes for --version and exit",
    )
    parser.add_argument("--appcast", type=Path, help="Path to appcast.xml to update in place")
    parser.add_argument("--build", help="Sparkle CFBundleVersion (<sparkle:version>) to update")
    parser.add_argument(
        "--revision",
        type=int,
        default=0,
        help="Same-version build revision (0 omits suffix; >0 renders 'X.Y.Z (N)')",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        changelog_text = args.changelog.read_text(encoding="utf-8")
        zh_html, en_html = extract_bilingual_html(changelog_text, args.version)
        if args.check:
            print(f"Verified bilingual release notes for {args.version}")
            return 0

        if not args.appcast or not args.build:
            raise ValueError("--appcast and --build are required unless --check is set")

        appcast_text = args.appcast.read_text(encoding="utf-8")
        label = display_version_label(args.version, args.revision)
        updated = inject_notes_into_appcast(
            appcast_text=appcast_text,
            build=args.build,
            zh_html=zh_html,
            en_html=en_html,
            display_version=label,
        )
        args.appcast.write_text(updated, encoding="utf-8")
        print(f"Injected bilingual Sparkle release notes for wdrop {label} (build {args.build})")
        return 0
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
