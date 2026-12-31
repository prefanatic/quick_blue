"""Exercise the checked-in workflows and launch profiles against this workspace."""
from fnmatch import fnmatchcase
from pathlib import Path
import re
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
EXAMPLE = ROOT / "quick_blue/example"
WORKFLOWS = ROOT / ".github/workflows"
RELEASE = yaml.safe_load((WORKFLOWS / "example-release.yml").read_text())


def commands(job):
    return "\n".join(step.get("run", "") for step in RELEASE["jobs"][job]["steps"])


class RepositoryConfigurationTest(unittest.TestCase):
    def test_release_sdk_tracks_tested_flutter(self):
        ci = yaml.safe_load((WORKFLOWS / "ci.yml").read_text())
        self.assertEqual(RELEASE["env"]["FLUTTER_VERSION"], ci["env"]["FLUTTER_VERSION"])

    def test_simulator_build_uses_debug_mode(self):
        self.assertRegex(commands("build-ios"), r"flutter build ios --simulator --debug\s")

    def test_macos_archive_uses_xcode_product(self):
        config = ROOT / "quick_blue/example/macos/Runner/Configs/AppInfo.xcconfig"
        product = re.search(r"^PRODUCT_NAME = (.+)$", config.read_text(), re.M).group(1)
        self.assertIn(f"/Release/{product}.app ", commands("build-macos"))

    def test_editor_profiles_point_to_app(self):
        launch = (ROOT / ".vscode/launch.json").read_text()
        directories = re.findall(r'"cwd":\s*"([^"]+)"', launch)
        self.assertTrue(directories)
        for path in directories:
            self.assertTrue((ROOT / path / 'lib/main.dart').is_file(), path)

    def test_maintenance_tests_trigger_their_workflow(self):
        # BaseLoader preserves the literal key "on".
        events = yaml.load((WORKFLOWS / "docs.yml").read_text(), Loader=yaml.BaseLoader)["on"]
        for event in ("push", "pull_request"):
            inputs = [
                *(ROOT / "scripts").glob("test_*.py"),
                *EXAMPLE.glob("*/RunnerTests/RunnerTests.swift"),
                EXAMPLE / "windows/runner/utils.cpp",
                ROOT / "quick_blue_windows/windows/quick_blue_windows_plugin.cpp",
            ]
            for path in inputs:
                rel = path.relative_to(ROOT).as_posix()
                with self.subTest(event=event, path=rel):
                    self.assertTrue(any(fnmatchcase(rel, pattern)
                                        for pattern in events[event]["paths"]))

    def test_guest_resolves_all_workspace_members(self):
        runner = (ROOT / "scripts/windows-integration-test/run-quick-blue-test.ps1").read_text()
        # A cached guest must either always resolve, or check all workspace inputs.
        self.assertIn("Invoke-Native 'flutter' -Arguments @('pub', 'get')", runner)
        if "Test-PubGetNeeded" in runner:
            members = yaml.safe_load((ROOT / "pubspec.yaml").read_text())["workspace"]
            for member in members:
                self.assertIn(member.replace("/", "\\") + "\\pubspec.yaml", runner)
