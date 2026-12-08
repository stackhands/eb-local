#!/usr/bin/env python3
"""Check the Org documentation sources under docs/orgmode/ and docs/source/conf.py.

Each Org source is listed once in the table of contents of the front page or of
its section's index, generated RST and API pages are not committed, and every
site URL referenced in src/*.zig points to a real Org page.
"""
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
DOCS = ROOT / "docs"
ORG = DOCS / "orgmode"
CONF = DOCS / "source" / "conf.py"
API = "reference/api/"


def sources():
    return sorted(path.relative_to(ORG) for path in ORG.rglob("*.org"))


def toctree_entries(rel):
    """The pages the toctrees of REL list, as paths under docs/orgmode/ without a suffix."""
    entries = []
    text = (ORG / rel).read_text(encoding="utf-8")
    for block in re.findall(r"#\+begin_export rst\n(.*?)#\+end_export", text, re.S):
        for body in re.findall(r"\.\. toctree::\n((?:(?:   .*)?\n)*)", block):
            for raw in body.splitlines():
                line = raw.strip()
                if not line or line.startswith(":"):
                    continue
                entries.append(str((Path(rel).parent / line).as_posix()))
    return entries


class OrgPages(unittest.TestCase):
    def test_each_org_source_has_its_page_in_one_table_of_contents(self):
        listed, pending = [], [Path("index.org")]
        while pending:
            current = pending.pop()
            entries = [entry for entry in toctree_entries(current) if not entry.startswith(API) and not entry.startswith("api/")]
            listed += entries
            pending += [Path(entry + ".org") for entry in entries]
        self.assertEqual(
            sorted(listed),
            sorted(str(rel.with_suffix("")) for rel in sources() if rel != Path("index.org")),
        )

    def test_no_generated_rst_or_md_or_api_pages_are_committed(self):
        tracked_rst = subprocess.run(
            ["git", "ls-files", "docs/source/**/*.rst", "docs/source/*.rst", "docs/source/" + API, "docs/**/*.md", "docs/*.md"],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        if tracked_rst.returncode != 0:
            self.skipTest("not in a git checkout")
        self.assertEqual(tracked_rst.stdout, "")
        for ignored_path in ("docs/source/index.rst", "docs/source/" + API + "zig/index.md"):
            ignored = subprocess.run(["git", "check-ignore", "-q", ignored_path], cwd=ROOT)
            self.assertEqual(ignored.returncode, 0, f".gitignore should ignore {ignored_path}")

    def test_each_address_of_the_site_in_the_code_names_a_page(self):
        site = re.search(r'^html_baseurl = "(.*)"$', CONF.read_text(encoding="utf-8"), re.M).group(1)
        code = "".join(path.read_text(encoding="utf-8") for path in sorted((ROOT / "src").glob("*.zig")))
        pages = re.findall(re.escape(site) + r"([\w/-]+)\.html", code)
        self.assertIn("explanation/install-variables", pages)
        self.assertEqual([page for page in pages if not (ORG / f"{page}.org").is_file()], [])


if __name__ == "__main__":
    unittest.main()
