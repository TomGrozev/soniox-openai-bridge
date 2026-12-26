#!/usr/bin/env python3
"""Tests for scripts/gen-security-md.py."""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "gen-security-md.py"


def run_gen(app_dir, *args):
    return subprocess.run(
        [sys.executable, str(SCRIPT), str(app_dir), *args],
        capture_output=True,
        text=True,
    )


class GenSecurityMdTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.app_dir = Path(self._tmp.name)
        self.write_grype(
            """\
# Accepted findings
ignore:
  - vulnerability: CVE-2099-0002
    reason: "second finding; review by 2099-02-01"
  - vulnerability: CVE-2099-0001
    reason: "first finding | with pipe; review by 2099-01-01"
"""
        )
        self.write_template(
            "# Security\n\n## Accepted\n\n{{ACCEPTED}}\n\nEnd.\n"
        )

    def tearDown(self):
        self._tmp.cleanup()

    def write_grype(self, content):
        (self.app_dir / ".grype.yaml").write_text(content, encoding="utf-8")

    def write_template(self, content):
        (self.app_dir / "SECURITY.md.tmpl").write_text(content, encoding="utf-8")

    def generated(self):
        return (self.app_dir / "SECURITY.md").read_text(encoding="utf-8")

    def test_generates_sorted_table_from_accepted_entries(self):
        result = run_gen(self.app_dir)
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.generated()
        self.assertIn("2 accepted vulnerability ID(s)", text)
        row_one = "| `CVE-2099-0001` | first finding \\| with pipe; review by 2099-01-01 |"
        row_two = "| `CVE-2099-0002` | second finding; review by 2099-02-01 |"
        self.assertIn(row_one, text)
        self.assertIn(row_two, text)
        self.assertLess(text.index(row_one), text.index(row_two))
        self.assertTrue(text.startswith("# Security\n\n## Accepted\n\n"))
        self.assertTrue(text.endswith("\n\nEnd.\n"))

    def test_replaces_placeholder_and_is_idempotent(self):
        first = run_gen(self.app_dir)
        self.assertEqual(first.returncode, 0, first.stderr)
        before = self.generated()
        second = run_gen(self.app_dir)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(before, self.generated())

    def test_missing_files_skips_with_success(self):
        self.app_dir.joinpath(".grype.yaml").unlink()
        result = run_gen(self.app_dir)
        self.assertEqual(result.returncode, 0)
        self.assertFalse((self.app_dir / "SECURITY.md").exists())

    def test_check_passes_when_in_sync(self):
        run_gen(self.app_dir)
        result = run_gen(self.app_dir, "--check")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_check_fails_when_stale(self):
        run_gen(self.app_dir)
        (self.app_dir / "SECURITY.md").write_text("stale\n", encoding="utf-8")
        result = run_gen(self.app_dir, "--check")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("gen-security-md.py", result.stderr)
        self.assertEqual(self.generated(), "stale\n")

    def test_check_fails_when_output_missing(self):
        result = run_gen(self.app_dir, "--check")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.app_dir / "SECURITY.md").exists())

    def test_entry_without_reason_renders_empty_reason(self):
        self.write_grype("ignore:\n  - vulnerability: CVE-2099-0003\n")
        result = run_gen(self.app_dir)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("| `CVE-2099-0003` |  |", self.generated())

    def test_quoted_and_unquoted_values_with_comments(self):
        self.write_grype(
            """\
ignore: # accepted findings
  - vulnerability: "CVE-2099-0005" # quoted id
    reason: unquoted reason # trailing comment
  - vulnerability: CVE-2099-0006
    reason: 'single quoted reason'
"""
        )
        result = run_gen(self.app_dir)
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.generated()
        self.assertIn("| `CVE-2099-0005` | unquoted reason |", text)
        self.assertIn("| `CVE-2099-0006` | single quoted reason |", text)

    def test_check_fails_when_grype_missing(self):
        (self.app_dir / ".grype.yaml").unlink()
        result = run_gen(self.app_dir, "--check")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing", result.stderr)
        self.assertFalse((self.app_dir / "SECURITY.md").exists())

    def test_check_fails_when_template_missing(self):
        (self.app_dir / "SECURITY.md.tmpl").unlink()
        result = run_gen(self.app_dir, "--check")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing", result.stderr)

    def test_unsupported_entry_shapes_fail(self):
        cases = {
            "package only": "ignore:\n  - package: glibc\n",
            "missing vulnerability": 'ignore:\n  - reason: "x"\n',
            "unexpected key": (
                "ignore:\n  - vulnerability: CVE-2099-0004\n"
                "    package: glibc\n"
            ),
            "block scalar reason": (
                "ignore:\n  - vulnerability: CVE-2099-0004\n"
                "    reason: >-\n      folded text\n"
            ),
            "escaped quotes": (
                "ignore:\n  - vulnerability: CVE-2099-0004\n"
                '    reason: "a \\"quoted\\" word"\n'
            ),
            "missing ignore block": "# just a comment\n",
        }
        for name, content in cases.items():
            with self.subTest(name=name):
                self.write_grype(content)
                out = self.app_dir / "SECURITY.md"
                if out.exists():
                    out.unlink()
                result = run_gen(self.app_dir)
                self.assertNotEqual(result.returncode, 0, name)
                self.assertIn("error:", result.stderr, name)
                self.assertFalse(out.exists(), name)


if __name__ == "__main__":
    unittest.main()
