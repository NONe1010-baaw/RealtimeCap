import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "Resources"))
import asr_bridge  # noqa: E402


class RootCauseBridgeTests(unittest.TestCase):
    def test_bridge_startup_keeps_signed_resources_unchanged(self):
        with tempfile.TemporaryDirectory() as tmp:
            resources = Path(tmp) / "Contents" / "Resources"
            resources.mkdir(parents=True)
            for script in (Path(ROOT) / "Resources").glob("asr_*.py"):
                shutil.copyfile(script, resources / script.name)
            before = set(resources.iterdir())
            env = dict(os.environ)
            env.pop("PYTHONDONTWRITEBYTECODE", None)
            env.pop("PYTHONPYCACHEPREFIX", None)
            subprocess.run([sys.executable, resources / "asr_bridge.py", "--help"],
                           env=env, check=True, capture_output=True, timeout=15)
            self.assertEqual(set(resources.iterdir()), before)

    def test_soft_speech_probability_is_continuous_and_clamped(self):
        lo = asr_bridge.soft_speech_probability(True, -90)
        mid = asr_bridge.soft_speech_probability(True, -40)
        hi = asr_bridge.soft_speech_probability(True, -5)
        self.assertGreaterEqual(lo, 0.5)
        self.assertLessEqual(hi, 1.0)
        self.assertLessEqual(lo, mid)
        self.assertLessEqual(mid, hi)
        self.assertEqual(asr_bridge.soft_speech_probability(False, 0), 0.0)

    def test_soft_speech_probability_never_returns_hard_zero_for_voice(self):
        # 旧实现语音状态只有 0/1 硬开关；低电平语音也必须是正数且 >0.5，上游静音门控才不会误杀
        for db in (-120, -65, -50, -30, -12, 0):
            p = asr_bridge.soft_speech_probability(True, db)
            self.assertGreaterEqual(p, 0.5)
            self.assertLessEqual(p, 1.0)


if __name__ == "__main__":
    unittest.main()
