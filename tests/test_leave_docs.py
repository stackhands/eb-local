#!/usr/bin/env python3
"""What leave does with a v1, v2 or v3 record, as the pages say it."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
ORG = (
    ROOT / "docs" / "orgmode" / "explanation" / "dev-environment-lifecycle.org",
    ROOT / "docs" / "orgmode" / "reference" / "cli.org",
)
MD = (
    ROOT / "docs" / "explanation" / "dev-environment-lifecycle.md",
    ROOT / "docs" / "reference" / "cli.md",
)


class LeaveRecordDocs(unittest.TestCase):
    def test_a_v1_v2_or_v3_leave_leaves_v4_only_names_untouched(self):
        for page in ORG:
            text = page.read_text()
            self.assertIn("=CC=", text)
            self.assertIn("=CFLAGS=", text)
            self.assertIn("v4-only names untouched", text)
            self.assertIn("neither exports nor unsets", text)
            self.assertNotIn("fields they did not store are unset by =leave=", text)
            self.assertNotIn("unsets the later variables that record did not store", text)
        for page in MD:
            text = page.read_text()
            self.assertIn("`CC`", text)
            self.assertIn("`CFLAGS`", text)
            self.assertIn("v4-only names untouched", text)
            self.assertIn("neither exports nor unsets", text)
            self.assertNotIn("fields they did not store are unset by `leave`", text)
            self.assertNotIn("unsets the later variables that record did not store", text)


if __name__ == "__main__":
    unittest.main()
