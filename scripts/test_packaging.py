"""Test packaging helpers without downloading dependencies or building Flutter."""

import hashlib
import json
import shutil
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parent
POWERSHELL = shutil.which("pwsh")


@unittest.skipUnless(POWERSHELL, "PowerShell 7 is required")
class PackagingTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def run_script(self, script, *arguments):
        return subprocess.run(
            [POWERSHELL, "-NoProfile", "-NonInteractive", "-File", str(script), *map(str, arguments)],
            cwd=self.root,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )

    def test_checksums_and_manifest_are_written_to_custom_output(self):
        script = self.root / "package-sample.ps1"
        script.write_text(
            '''param($Helpers, $Apk)
$ErrorActionPreference = 'Stop'
. $Helpers
$dist = Resolve-NekoPackageDirectory -Root $PSScriptRoot -OutputDir 'custom output'
New-Item -ItemType Directory -Path $dist | Out-Null
$apkPath = Join-Path $dist 'sample.apk'
Copy-Item -LiteralPath $Apk -Destination $apkPath
Copy-NekoRulesManifest -Apk $apkPath -OutputDir $dist
Write-NekoPackageChecksum -Artifact $apkPath -Binary
Assert-NekoPackageChecksum -Artifact $apkPath -Binary
$debPath = Join-Path $dist 'sample.deb'
[IO.File]::WriteAllText($debPath, 'test')
Write-NekoPackageChecksum -Artifact $debPath
Assert-NekoPackageChecksum -Artifact $debPath
''',
            encoding="utf-8",
        )
        apk = self.root / "source.apk"
        manifest = b'{"schema":2}\n'
        with zipfile.ZipFile(apk, "w") as archive:
            archive.writestr("assets/flutter_assets/assets/rules/manifest.json", manifest)
        result = self.run_script(script, SCRIPTS / "packaging.ps1", apk)
        self.assertEqual(result.returncode, 0, result.stderr)
        dist = self.root / "custom output"
        self.assertEqual((dist / "rules-manifest.json").read_bytes(), manifest)
        for name, mode in (("sample.apk", "*"), ("sample.deb", " ")):
            digest = hashlib.sha256((dist / name).read_bytes()).hexdigest()
            self.assertEqual((dist / f"{name}.sha256").read_bytes(), f"{digest} {mode}{name}\n".encode())

    def prepared_rules(self):
        prepared = self.root / "prepared"
        prepared.mkdir()
        files = {}
        for kind in ("geosite", "geoip"):
            for region in ("cn", "us"):
                name = f"{kind}-{region}.srs"
                data = name.encode()
                (prepared / name).write_bytes(data)
                files[name] = {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
        releases = {kind: {"tag": "1", "sha256": "a" * 64, "size": 123} for kind in ("geosite", "geoip")}
        (prepared / "manifest.json").write_text(
            json.dumps({"schema": 2, "singBox": "v1.2.3", "files": files, "releases": releases}),
            encoding="utf-8",
        )
        return prepared

    def import_rules(self, prepared, *arguments):
        return self.run_script(
            SCRIPTS / "sync-rules.ps1", "-PreparedRulesDir", prepared, "-OutputDir", "assets", *arguments
        )

    def test_valid_rules_replace_stale_files_and_preserve_the_manifest(self):
        prepared = self.prepared_rules()
        output = self.root / "assets"
        output.mkdir()
        (output / "geoip-old.srs").write_bytes(b"old")
        result = self.import_rules(prepared)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[-1], "v1.2.3")
        self.assertEqual(
            {entry.name: entry.read_bytes() for entry in output.iterdir()},
            {entry.name: entry.read_bytes() for entry in prepared.iterdir()},
        )

    def test_invalid_or_incompatible_rules_leave_the_existing_manifest_alone(self):
        prepared = self.prepared_rules()
        output = self.root / "assets"
        output.mkdir()
        manifest = output / "manifest.json"
        manifest.write_bytes(b"existing")
        core_mismatch = self.import_rules(prepared, "-CoreVersion", "v1.2.4")
        self.assertNotEqual(core_mismatch.returncode, 0)
        self.assertIn("require sing-box v1.2.3", core_mismatch.stderr)

        rule = prepared / "geoip-cn.srs"
        rule.write_bytes(b"X" * rule.stat().st_size)
        corrupt = self.import_rules(prepared)
        self.assertNotEqual(corrupt.returncode, 0)
        self.assertIn("Invalid prepared rule file size or SHA-256", corrupt.stderr)

        rule.unlink()
        missing = self.import_rules(prepared)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("geoip-cn.srs", missing.stderr)
        self.assertEqual({entry.name: entry.read_bytes() for entry in output.iterdir()}, {"manifest.json": b"existing"})


if __name__ == "__main__":
    unittest.main()
