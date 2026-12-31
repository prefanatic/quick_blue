"""Check workspace versions and federated dependency constraints."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

PACKAGES = ("quick_blue_platform_interface", "quick_blue_core", "quick_blue_darwin", "quick_blue_linux", "quick_blue_windows", "quick_blue_web", "quick_blue")


class PackageVersionTests(unittest.TestCase):
    def fixture(self, mutate=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").mkdir()
            script = root / "scripts/check-package-versions.sh"
            shutil.copyfile(Path(__file__).with_name("check-package-versions.sh"), script)
            for package in PACKAGES:
                (root / package).mkdir()
                dependencies = PACKAGES[:-1] if package == "quick_blue" else ((PACKAGES[0],) if package != PACKAGES[0] else ())
                if package == "quick_blue_linux":
                    dependencies += ("quick_blue_core",)
                (root / package / "pubspec.yaml").write_text(
                    f"name: {package}\nversion: 1.2.3\ndependencies:\n" +
                    "".join(f"  {name}: ^1.2.3\n" for name in dependencies))
            if mutate:
                path = root / mutate[0] / "pubspec.yaml"
                path.write_text(path.read_text().replace(mutate[1], mutate[2]))
            return subprocess.run(["bash", str(script)], capture_output=True, text=True)

    def test_valid(self):
        result = self.fixture()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_invalid_metadata(self):
        cases = [(package, "version: 1.2.3", "version: 9.0.0") for package in PACKAGES]
        cases += [("quick_blue", "version: 1.2.3", replacement) for replacement in
                  ("", 'version: "1.2.3"', "version: |\n  1.2.3")]
        for package in PACKAGES[1:]:
            cases.extend((package, "  quick_blue_platform_interface: ^1.2.3", replacement) for replacement in
                         ("", "  quick_blue_platform_interface: ^1.2.30", "  quick_blue_platform_interface: ^9.0.0",
                          "  quick_blue_platform_interface: ^1.2.3\n  quick_blue_platform_interface: ^9.0.0"))
        for mutation in cases:
            with self.subTest(mutation=mutation):
                result = self.fixture(mutation)
                self.assertEqual(result.returncode, 65, result.stdout + result.stderr)
                self.assertTrue(result.stderr.strip())

    def test_dev_dependency_does_not_cover_runtime_pin(self):
        result = self.fixture(('quick_blue_core', 'dependencies:', 'dev_dependencies:'))
        self.assertEqual(65, result.returncode)
        self.assertIn('quick_blue_platform_interface', result.stderr)

    def test_facade_dependency_membership(self):
        for dependency in PACKAGES[:-1]:
            for replacement in ("", f"  {dependency}: ^1.2.3\n  {dependency}: ^9.0.0"):
                with self.subTest(dependency=dependency, replacement=replacement):
                    result = self.fixture(("quick_blue", f"  {dependency}: ^1.2.3", replacement))
                    self.assertEqual(result.returncode, 65)
                    self.assertIn(dependency, result.stderr)


if __name__ == "__main__":
    unittest.main()
