#!/usr/bin/env python3
"""Unit tests for Scripts/update-appcast-notes.py."""

from __future__ import annotations

import importlib.util
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().with_name("update-appcast-notes.py")
SPEC = importlib.util.spec_from_file_location("update_appcast_notes", SCRIPT_PATH)
assert SPEC and SPEC.loader
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)

SAMPLE_CHANGELOG = """# Changelog

## Unreleased

### 简体中文

#### 新增

- 支持 macOS 14 Sonoma 及更高版本

### English

#### Added

- wdrop now runs on macOS 14 Sonoma and later

## 1.4.0 - 2026-12-09

### 简体中文

#### 新增

- 支持 macOS 14 Sonoma 及更高版本

#### 修复

- 修复 `<tag>` 与 `a & b` 转义显示

### English

#### Added

- wdrop now runs on macOS 14 Sonoma and later

#### Fixed

- Fix `<tag>` and `a & b` escaping
"""

SAMPLE_APPCAST = """<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <title>wdrop</title>
        <item>
            <title>1.4.0</title>
            <pubDate>Wed, 09 Dec 2026 02:00:00 +0000</pubDate>
            <sparkle:version>29</sparkle:version>
            <sparkle:shortVersionString>1.4.0</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
            <enclosure url="https://github.com/yepyeel/wdrop/releases/download/v1.4.0/wdrop-1.4.0.dmg" length="13311825" type="application/octet-stream" sparkle:edSignature="abc=="/>
        </item>
        <item>
            <title>wdrop 1.3.11</title>
            <pubDate>Fri, 04 Dec 2026 13:56:13 +0800</pubDate>
            <sparkle:version>24</sparkle:version>
            <sparkle:shortVersionString>1.3.11</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
            <description xml:lang="zh-Hans"><![CDATA[<h3>修复</h3>
<ul><li>旧版本说明</li></ul>]]></description>
            <description xml:lang="en"><![CDATA[<h3>Fixed</h3>
<ul><li>Old release note</li></ul>]]></description>
            <enclosure url="https://github.com/yepyeel/wdrop/releases/download/v1.3.11/wdrop-1.3.11.dmg" length="13297879" type="application/octet-stream" sparkle:edSignature="xyz=="/>
        </item>
    </channel>
</rss>
"""


class UpdateAppcastNotesTests(unittest.TestCase):
    def test_extract_bilingual_html_escapes_and_formats_code(self) -> None:
        zh_html, en_html = MOD.extract_bilingual_html(SAMPLE_CHANGELOG, "1.4.0")
        self.assertIn("<h3>新增</h3>\n<ul><li>支持 macOS 14 Sonoma 及更高版本</li></ul>", zh_html)
        self.assertIn("<code>&lt;tag&gt;</code>", zh_html)
        self.assertIn("<code>a &amp; b</code>", zh_html)
        self.assertIn("<h3>Added</h3>\n<ul><li>wdrop now runs on macOS 14 Sonoma and later</li></ul>", en_html)
        self.assertIn("<code>&lt;tag&gt;</code>", en_html)

    def test_inject_is_idempotent_and_preserves_other_items(self) -> None:
        zh_html, en_html = MOD.extract_bilingual_html(SAMPLE_CHANGELOG, "1.4.0")
        once = MOD.inject_notes_into_appcast(SAMPLE_APPCAST, "29", zh_html, en_html, "1.4.0")
        twice = MOD.inject_notes_into_appcast(once, "29", zh_html, en_html, "1.4.0")
        self.assertEqual(once, twice)

        root = ET.fromstring(once)
        items = root.findall("./channel/item")
        self.assertEqual(len(items), 2)

        first = items[0]
        self.assertEqual(first.findtext("title"), "wdrop 1.4.0")
        descs = first.findall("description")
        self.assertEqual(len(descs), 2)
        langs = {d.attrib["{http://www.w3.org/XML/1998/namespace}lang"]: d.text for d in descs}
        self.assertEqual(langs["zh-Hans"], zh_html)
        self.assertEqual(langs["en"], en_html)

        # Older item stays intact
        second = items[1]
        self.assertEqual(second.findtext("title"), "wdrop 1.3.11")
        self.assertEqual(len(second.findall("description")), 2)

    def test_revision_suffix_updates_title_and_short_version(self) -> None:
        zh_html, en_html = MOD.extract_bilingual_html(SAMPLE_CHANGELOG, "1.4.0")
        label = MOD.display_version_label("1.4.0", 2)
        updated = MOD.inject_notes_into_appcast(SAMPLE_APPCAST, "29", zh_html, en_html, label)
        self.assertIn("<title>wdrop 1.4.0 (2)</title>", updated)
        self.assertIn("<sparkle:shortVersionString>1.4.0 (2)</sparkle:shortVersionString>", updated)

    def test_missing_version_or_language_fails(self) -> None:
        with self.assertRaises(ValueError):
            MOD.extract_bilingual_html(SAMPLE_CHANGELOG, "9.9.9")
        with self.assertRaises(ValueError):
            MOD.extract_bilingual_html("## 1.4.0\n\n### 简体中文\n\n#### 新增\n\n- 仅中文\n", "1.4.0")

    def test_cli_check_and_inject(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            changelog = Path(tmp) / "CHANGELOG.md"
            appcast = Path(tmp) / "appcast.xml"
            changelog.write_text(SAMPLE_CHANGELOG, encoding="utf-8")
            appcast.write_text(SAMPLE_APPCAST, encoding="utf-8")

            self.assertEqual(
                MOD.main(["--check", "--changelog", str(changelog), "--version", "1.4.0"]),
                0,
            )
            self.assertEqual(
                MOD.main(
                    [
                        "--changelog",
                        str(changelog),
                        "--appcast",
                        str(appcast),
                        "--version",
                        "1.4.0",
                        "--build",
                        "29",
                        "--revision",
                        "0",
                    ]
                ),
                0,
            )
            result = appcast.read_text(encoding="utf-8")
            self.assertIn('<description xml:lang="zh-Hans">', result)
            self.assertIn('<description xml:lang="en">', result)


if __name__ == "__main__":
    unittest.main()
