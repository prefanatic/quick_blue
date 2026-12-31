"""Host-side checks for targets that require Xcode or WinRT to build in full."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
EXAMPLE = ROOT / "quick_blue/example"


class RunnerTest(unittest.TestCase):
    def test_apple_test_targets_use_registered_plugin(self):
        plugin = yaml.safe_load((ROOT / "quick_blue_darwin/pubspec.yaml").read_text())
        for platform in ("ios", "macos"):
            with self.subTest(platform=platform):
                source = (EXAMPLE / platform / "RunnerTests/RunnerTests.swift").read_text()
                entry = plugin["flutter"]["plugin"]["platforms"][platform]
                self.assertIn(f"import {plugin['name']}\n", source)
                self.assertIn(entry["pluginClass"], source)

    def run_cpp(self, source):
        compiler = shutil.which("g++") or shutil.which("clang++")
        if not compiler:
            self.skipTest("Requires a host C++17 compiler")
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "probe"
            subprocess.run([compiler, "-std=c++17", "-x", "c++", "-", "-o", binary],
                           input=source, text=True, check=True)
            subprocess.run([binary], check=True, cwd=tmp)

    def test_console_reopen(self):
        runner = (EXAMPLE / "windows/runner/utils.cpp").read_text()
        console = runner[runner.index("void CreateAndAttachConsole"):runner.index("std::vector")]
        self.run_cpp("""
#include <iostream>
#include <vector>
#include <cstdio>
#include <utility>
using Calls = std::vector<std::pair<int, int>>;
Calls calls;
FILE* failed;
bool AllocConsole() { return true; }
void FlutterDesktopResyncOutputStreams() {}
int freopen_s(FILE** out, const char*, const char*, FILE* stream) {
  *out = failed == stream ? nullptr : stream;
  return failed == stream ? 1 : 0;
}
int _fileno(FILE* stream) { return stream == stdout ? 10 : 20; }
int _dup2(int src, int dst) { calls.emplace_back(src, dst); return 0; }
""" + console + """
int main() {
  failed = stderr;
  CreateAndAttachConsole();
  if (calls != Calls{{10, 1}}) return 1;
  calls.clear();
  failed = stdout;
  CreateAndAttachConsole();
  return calls != Calls{{20, 2}};
}
""")

    def test_windows_service_data_wire_order(self):
        source = (ROOT / "quick_blue_windows/windows/quick_blue_windows_plugin.cpp").read_text()
        start = source.index("bytes.size() >= 16) {") + len("bytes.size() >= 16) {")
        end = source.index("uuid = to_uuidstr(guid);", start)
        self.run_cpp("""
#include <algorithm>
#include <cstdint>
#include <vector>
namespace winrt {
struct guid { uint32_t Data1; uint16_t Data2, Data3; uint8_t Data4[8]; };
}
int main() {
  std::vector<uint8_t> bytes{15,14,13,12,11,10,9,8,7,6,5,4,3,2,1,0,42};
""" + source[start:end] + """
  if (guid.Data1 != 0x00010203 || guid.Data2 != 0x0405 ||
      guid.Data3 != 0x0607 || bytes[16] != 42) return 1;
  for (int i = 0; i < 8; i++) if (guid.Data4[i] != 8+i) return 1;
}
""")
if __name__ == "__main__":
    unittest.main()
