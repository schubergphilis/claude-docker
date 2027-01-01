# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
"""Keep the README on the latest published stable image, pinned by digest.

readme.yml opens the pull request that moves README.md to a tag after
docker.yml publishes its image. Three things keep a reader off an image that
is not there, or a version that is not the latest: the README names one
version and its digest consistently, docker.yml calls the update only after
the publishing job, and scripts/update-readme-image.sh moves the README
forward and never to a release candidate.

The script runs here against a copy of the real README, since a wrong
comparison would move readers backwards or skip every update and nothing
else would notice.

Stdlib only, so CI's unit-test step keeps running with no install step.
"""

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / ".github" / "workflows"
README = ROOT / "README.md"
SCRIPT = ROOT / "scripts" / "update-readme-image.sh"
IMAGE = "ghcr.io/schubergphilis/claude-docker"
DIGEST_A = "sha256:" + "a" * 64
DIGEST_B = "sha256:" + "b" * 64


def job(text, name):
    """Return one top-level job of a workflow as its text, from its
    `  name:` line up to the next job key or the end of the file."""
    match = re.search(rf"^  {name}:\n(.*?)(?=^  [A-Za-z_-]+:|\Z)", text, re.MULTILINE | re.DOTALL)
    return match.group(1) if match else ""


class ReadmeContentTests(unittest.TestCase):
    def setUp(self):
        self.readme = README.read_text()

    def test_the_latest_release_line_names_one_version(self):
        lines = re.findall(r"^The latest release is \*\*(v\d+\.\d+\.\d+)\*\*\.", self.readme, re.MULTILINE)
        self.assertEqual(len(lines), 1, "README should name the latest release once")
        self.assertIn(f"{IMAGE}:{lines[0]}@sha256:", self.readme)

    def test_every_pull_reference_is_the_latest_version_by_digest(self):
        version = re.search(r"^The latest release is \*\*(v[\d.]+)\*\*", self.readme, re.MULTILINE).group(1)
        refs = re.findall(rf"{re.escape(IMAGE)}:[^\s`]+", self.readme)
        self.assertTrue(refs, "README should show the published image")
        for ref in refs:
            self.assertRegex(ref, rf"^{re.escape(IMAGE)}:{re.escape(version)}@sha256:[0-9a-f]{{64}}$")


class ReadmeWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.readme_wf = (WORKFLOWS / "readme.yml").read_text()
        self.docker = (WORKFLOWS / "docker.yml").read_text()

    def test_docker_calls_it_after_publishing(self):
        readme = job(self.docker, "readme")
        self.assertTrue(readme, "docker.yml should have a readme job")
        self.assertIn("needs: docker", readme)
        self.assertIn("if: startsWith(github.ref, 'refs/tags/v')", readme)
        self.assertIn("uses: ./.github/workflows/readme.yml", readme)
        self.assertIn("tag: ${{ github.ref_name }}", readme)

    def test_only_stable_tags_are_named(self):
        pattern = re.search(r'\[\[ ! "\$\{TAG\}" =~ (\S+) \]\]', self.readme_wf)
        self.assertIsNotNone(pattern, "readme.yml should test the tag")
        stable = re.compile(pattern.group(1))
        for tag in ("v1.2.3", "v10.20.30"):
            self.assertRegex(tag, stable)
        for tag in ("v1.2.3-rc.1", "v1.2", "1.2.3", "main"):
            self.assertNotRegex(tag, stable, f"{tag!r} must not reach the README")

    def test_the_image_is_checked_before_the_update(self):
        check = self.readme_wf.find("docker buildx imagetools inspect")
        update = self.readme_wf.find("- name: Open the pull request")
        self.assertNotEqual(check, -1, "readme.yml should check the image is published")
        self.assertLess(check, update)

    def test_the_digest_comes_from_the_registry(self):
        self.assertIn("{{json .Manifest.Digest}}", self.readme_wf)
        self.assertIn("^sha256:[0-9a-f]{64}$", self.readme_wf)

    def test_the_update_is_a_pull_request_never_a_push_to_main(self):
        self.assertIn("gh pr create --base main", self.readme_wf)
        self.assertNotRegex(self.readme_wf, r"HEAD:refs/heads/main\b", "never push to main")

    def test_the_update_runs_the_tested_script(self):
        self.assertIn('scripts/update-readme-image.sh "${TAG}" "${DIGEST}"', self.readme_wf)

    def test_only_the_publishing_job_can_write_packages(self):
        self.assertIn("packages: write", job(self.docker, "docker"))
        self.assertNotIn("packages:", job(self.docker, "readme"))
        self.assertNotIn("packages:", self.readme_wf)


class UpdateScriptTests(unittest.TestCase):
    """Run scripts/update-readme-image.sh on a copy of the real README."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        shutil.copy(README, self.root / "README.md")
        self.env = {**os.environ, "GITHUB_STEP_SUMMARY": str(self.root / "summary")}

    def run_script(self, tag, digest):
        return subprocess.run(
            ["bash", str(SCRIPT), tag, digest],
            cwd=self.root,
            env=self.env,
            capture_output=True,
            text=True,
        )

    def readme(self):
        return (self.root / "README.md").read_text()

    def test_moves_the_readme_to_a_newer_tag(self):
        result = self.run_script("v9.0.0", DIGEST_A)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout, r"^\d+\.\d+\.\d+\n$", "prints the version it replaced")
        text = self.readme()
        self.assertIn("The latest release is **v9.0.0**.", text)
        self.assertIn(f"{IMAGE}:v9.0.0@{DIGEST_A}", text)
        self.assertNotIn("v2.3.0", text)
        self.assertEqual(len(re.findall(re.escape(IMAGE) + r":v\d", text)), len(re.findall(re.escape(IMAGE) + r":v\d", README.read_text())))

    def test_leaves_the_readme_for_an_older_tag(self):
        before = self.readme()
        result = self.run_script("v1.0.0", DIGEST_A)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "", "prints nothing when it changes nothing")
        self.assertEqual(self.readme(), before)

    def test_leaves_the_readme_for_the_same_tag(self):
        before = self.readme()
        result = self.run_script("v2.3.0", DIGEST_B)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(self.readme(), before)

    def test_refuses_a_release_candidate(self):
        before = self.readme()
        result = self.run_script("v9.0.0-rc.1", DIGEST_A)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.readme(), before)

    def test_refuses_a_malformed_digest(self):
        before = self.readme()
        result = self.run_script("v9.0.0", "sha256:xyz")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.readme(), before)


if __name__ == "__main__":
    unittest.main()
