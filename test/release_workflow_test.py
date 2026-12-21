#!/usr/bin/env python3
"""static checks on .github/workflows/release.yml to catch release bugs precommit."""

import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"
WORKFLOWS_DIR = ROOT / ".github/workflows"
RELEASE_NOTES = ROOT / ".github/release-notes.md"
MAKEFILE = ROOT / "Makefile"
BUMP_SCRIPT = ROOT / "scripts/bump.py"
SHA_USES = re.compile(r"^\s*-?\s*uses:\s*([^\s#]+)")
FULL_SHA = re.compile(r"^[^@]+@[0-9a-f]{40}$")
BAD_TAG_GLOB = re.compile(r"v\[0-9\]\+")
LOCAL_PATH = re.compile(r"(?:/home/|/Users/)")


class ReleaseWorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = WORKFLOW.read_text(encoding="utf-8")

    def test_exists_and_ascii(self):
        self.assertTrue(WORKFLOW.is_file())
        self.assertTrue(self.text.isascii(), "workflow must be ASCII only")

    def test_tag_glob_and_strict_regex(self):
        top = self.text.split("\njobs:", 1)[0]
        self.assertIsNone(
            BAD_TAG_GLOB.search(top),
            "github actions tag filters use glob syntax, not regex '+'",
        )
        self.assertIn("v[0-9]*.[0-9]*.[0-9]*", top)
        self.assertIn(r"^v[0-9]+\.[0-9]+\.[0-9]+$", self.text)

    def test_actions_pinned_to_full_sha(self):
        uses = [
            m.group(1)
            for line in self.text.splitlines()
            if (m := SHA_USES.match(line))
        ]
        self.assertTrue(uses, "expected at least one uses: step")
        for ref in uses:
            self.assertRegex(ref, FULL_SHA, f"action not pinned to 40-char sha: {ref}")

    def test_concurrency_and_least_privilege(self):
        self.assertIn("group: release-${{ github.ref }}", self.text)
        self.assertIn("cancel-in-progress: false", self.text)
        # top-level permissions must be read-only (write belongs only on publish)
        top = self.text.split("\njobs:", 1)[0]
        self.assertIn("contents: read", top)
        self.assertNotIn("contents: write", top)
        self.assertIn("\n  publish:\n", self.text)
        publish = self.text.split("\n  publish:\n", 1)[1]
        self.assertIn("contents: write", publish)
        self.assertIn("actions: read", publish)

    def test_no_workflow_level_secrets_or_local_paths(self):
        top_non_comment = "\n".join(
            line
            for line in self.text.split("\njobs:", 1)[0].splitlines()
            if not line.lstrip().startswith("#")
        )
        self.assertNotIn(
            "secrets.",
            top_non_comment,
            "scope secrets to individual steps, not workflow env",
        )
        self.assertIsNone(LOCAL_PATH.search(self.text), "no local home paths in workflow")

    def test_uses_gh_release_and_checksums(self):
        self.assertNotIn("softprops/action-gh-release", self.text)
        self.assertIn("gh release create", self.text)
        self.assertIn('--title "$GITHUB_REF_NAME"', self.text)
        self.assertIn("--verify-tag", self.text)
        self.assertIn("--generate-notes", self.text)
        self.assertIn("gh release view", self.text)
        self.assertIn("SHA256SUMS", self.text)

    def test_android_manifest_and_signing_guards(self):
        self.assertIn("pubspec.yaml", self.text)
        self.assertIn("$RUNNER_TEMP/release.jks", self.text)
        self.assertIn("if: always()", self.text)
        self.assertIn("aapt2", self.text)
        self.assertIn("apksigner", self.text)
        self.assertIn("CN=Android Debug", self.text)

    def test_cargo_build_locked_and_remapped(self):
        if "cargo build" in self.text:
            self.assertIn("--locked", self.text)
            self.assertIn("--remap-path-prefix", self.text)

    def test_manifest_version_matches_tag(self):
        check = self.text.split("\n  check:\n", 1)[1].split("\n  android:\n", 1)[0]
        self.assertIn("GITHUB_REF_NAME#v", check)
        self.assertIn("pubspec.yaml", check)

    def test_release_notes_template_and_publish_wiring(self):
        self.assertTrue(RELEASE_NOTES.is_file(), "expected .github/release-notes.md")
        notes = RELEASE_NOTES.read_text(encoding="utf-8")
        self.assertTrue(notes.isascii(), "release-notes.md must be ASCII only")
        self.assertIn("## install", notes)
        self.assertIn("## quick start", notes)
        self.assertIn("https://github.com/khimaros/veilist", notes)
        self.assertIn("reap install github.com/khimaros/veilist", notes)
        self.assertIn("SHA256SUMS", notes)
        publish = self.text.split("\n  publish:\n", 1)[1].split("\n  pages:\n", 1)[0]
        self.assertIn("actions/checkout@", publish)
        self.assertIn('--notes "$(cat .github/release-notes.md)"', publish)
        self.assertIn("--generate-notes", publish)

    def test_obtainium_and_reap_asset_names(self):
        self.assertIn("app-arm64-v8a-release.apk", self.text)
        self.assertIn("veilist-${GITHUB_REF_NAME#v}-linux-x64.tar.gz", self.text)

    def test_tag_only_github_pages(self):
        self.assertFalse(
            (WORKFLOWS_DIR / "pages.yml").exists(),
            "Pages deploy must live in tag-only release.yml, not a branch pages.yml",
        )
        top = self.text.split("\njobs:", 1)[0]
        self.assertNotIn("pages: write", top)
        self.assertNotIn("id-token: write", top)
        self.assertIn("actions/upload-pages-artifact@", self.text)
        self.assertIn("\n  pages:\n", self.text)
        pages = self.text.split("\n  pages:\n", 1)[1]
        self.assertIn("pages: write", pages)
        self.assertIn("id-token: write", pages)
        self.assertIn("name: github-pages", pages)
        self.assertIn("actions/deploy-pages@", pages)


class BumpScriptTest(unittest.TestCase):
    def _run_bump(self, content: str, *args: str) -> tuple[subprocess.CompletedProcess[str], str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            pubspec = root / "pubspec.yaml"
            pubspec.write_text(content, encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(BUMP_SCRIPT), "--root", str(root), *args],
                capture_output=True,
                text=True,
                check=False,
            )
            return proc, pubspec.read_text(encoding="utf-8")

    def test_script_and_makefile_target_exist(self):
        self.assertTrue(BUMP_SCRIPT.is_file(), "expected scripts/bump.py")
        text = BUMP_SCRIPT.read_text(encoding="utf-8")
        self.assertTrue(text.isascii(), "scripts/bump.py must be ASCII only")
        makefile = MAKEFILE.read_text(encoding="utf-8")
        for target in (
            "build",
            "lint",
            "test",
            "test-e2e",
            "precommit",
            "bump",
            "release",
            "clean",
            "clean-intermediates",
        ):
            self.assertRegex(makefile, rf"(?m)^{re.escape(target)}:", f"missing target {target}")
        self.assertIn("scripts/bump.py", makefile)
        self.assertIn("dist/veilist-web.tar.gz", makefile)
        self.assertIn("--exclude=.last_build_id", makefile)
        self.assertIn("build: build-web", makefile)

    def test_default_minor_bump_and_follow_up_command(self):
        src = "name: veilist\n# keep comment\nversion: 0.9.6+9600000\n"
        proc, updated = self._run_bump(src)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("# keep comment\n", updated)
        self.assertIn("version: 0.10.0+10000000\n", updated)
        self.assertIn("0.9.6+9600000 -> 0.10.0+10000000", proc.stdout)
        self.assertIn(
            'git commit -am "release v0.10.0" && git tag v0.10.0 && git push && git push origin v0.10.0',
            proc.stdout,
        )

    def test_patch_and_major_levels_preserve_abi_stride(self):
        src = "name: veilist\nversion: 0.9.6+9600000\n"
        proc, updated = self._run_bump(src, "--level", "patch")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        # historical 0.9.6+9600000 sits above formula 9070000; keep +10000 abi stride
        self.assertIn("version: 0.9.7+9610000\n", updated)

        proc, updated = self._run_bump(src, "--level", "major")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("version: 1.0.0+100000000\n", updated)

    def test_explicit_version_and_build_override(self):
        src = "name: veilist\nversion: 0.9.6+9600000\n"
        proc, updated = self._run_bump(src, "--version", "v0.10.2")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("version: 0.10.2+10020000\n", updated)

        proc, updated = self._run_bump(src, "--version", "0.10.0", "--build", "9700000")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("version: 0.10.0+9700000\n", updated)

    def test_invalid_version_leaves_pubspec_untouched(self):
        src = "name: veilist\nversion: 0.9.6+9600000\n"
        proc, updated = self._run_bump(src, "--version", "not-semver")
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(updated, src)


if __name__ == "__main__":
    unittest.main()
