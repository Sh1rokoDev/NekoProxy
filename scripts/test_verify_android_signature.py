"""Exercise the Android release certificate verifier with a real APK."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = Path(__file__).with_name("verify-android-signature.ps1")
POWERSHELL = shutil.which("pwsh") or shutil.which("powershell")
APKSIGNER_OUTPUTS = {
    "v2": "V2 Signer: certificate SHA-256 digest: ",
    "legacy": "Signer #1 certificate SHA-256 digest: ",
}
DEBUG_CERT = "a217f3966727104664a1f17e017d551d132b2c90fcd131582127269434723bf0"


@unittest.skipUnless(POWERSHELL, "PowerShell is required")
class VerifyAndroidSignatureTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.apk = next(
            (
                path
                for path in (
                    ROOT / "build/app/outputs/flutter-apk/app-release.apk",
                    ROOT / "build/app/outputs/flutter-apk/app-debug.apk",
                )
                if path.is_file()
            ),
            None,
        )
        cls.keystore = Path.home() / ".android" / "debug.keystore"
        builds = Path(os.environ.get("ANDROID_HOME", "")) / "build-tools"
        cls.apksigner = next(
            (builds / version / "apksigner.bat" for version in ("37.0.0", "36.0.0", "35.0.0") if (builds / version / "apksigner.bat").is_file()),
            None,
        )
        java_home = os.environ.get("JAVA_HOME")
        cls.keytool = Path(java_home) / "bin/keytool.exe" if java_home else None
        if not all((cls.apk, cls.keystore.is_file(), cls.apksigner, cls.keytool and cls.keytool.is_file())):
            cls.apk = None

    def setUp(self):
        if not self.apk:
            self.skipTest("A real APK, Android debug keystore and build tools are unavailable")

    def run_verifier(self, tmp, apk=None, apksigner=None, apksigner_output=None):
        with mock.patch.dict(os.environ, {"TMP": str(tmp), "TEMP": str(tmp)}):
            return subprocess.run(
                [
                    POWERSHELL,
                    "-NoProfile",
                    "-NonInteractive",
                    "-File",
                    str(SCRIPT),
                    "-Apk",
                    str(apk or self.apk),
                    "-Keystore",
                    str(self.keystore),
                    "-Alias",
                    "androiddebugkey",
                    "-Apksigner",
                    str(apksigner or self.apksigner),
                    "-Keytool",
                    str(self.keytool),
                    *(["-ApksignerOutput", str(apksigner_output)] if apksigner_output else []),
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                env={**os.environ, "NEKO_ANDROID_STORE_PASSWORD": "android"},
            )

    def test_accepts_the_current_and_legacy_apksigner_formats(self):
        for name, prefix in APKSIGNER_OUTPUTS.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "apksigner-output.txt"
                output.write_text(prefix + DEBUG_CERT + "\n", encoding="utf-8")
                result = self.run_verifier(tmp, apksigner_output=output)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    [path for path in Path(tmp).iterdir() if path.suffix == ".pem"],
                    [],
                )

    def test_rejects_a_different_certificate(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "apksigner-output.txt"
            output.write_text(
                "V2 Signer: certificate SHA-256 digest: " + "0" * 64 + "\n",
                encoding="utf-8",
            )
            result = self.run_verifier(tmp, apksigner_output=output)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("not signed with the configured release certificate", result.stderr)

    def test_rejects_a_missing_apk(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = self.run_verifier(tmp, apk=Path(tmp) / "missing.apk")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("APK not found", result.stderr)


if __name__ == "__main__":
    unittest.main()
