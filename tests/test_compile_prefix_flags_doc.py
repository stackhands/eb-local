#!/usr/bin/env python3
"""Verify prefix flags appear cleanly as inline Org code in docs/orgmode/howto/compile.org."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
PAGE = ROOT / "docs" / "orgmode" / "howto" / "compile.org"


class CompilePrefixFlagsDocTests(unittest.TestCase):
    def test_prefix_flags_use_clean_org_verbatim(self):
        text = PAGE.read_text(encoding="utf-8")
        self.assertNotIn("=configure`", text)
        self.assertNotIn("\\_LOCAL\\_DEV\\_PREFIX", text)
        self.assertIn('-DCMAKE_INSTALL_PREFIX="$EB_LOCAL_DEV_PREFIX"', text)
        self.assertIn('--prefix="$EB_LOCAL_DEV_PREFIX"', text)


if __name__ == "__main__":
    unittest.main()
