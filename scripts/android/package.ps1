param(
    [string]$OutputDir = ""
)

$ErrorActionPreference = "Stop"
$scripts = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent $scripts
. (Join-Path $scripts "version.ps1")
. (Join-Path $scripts "packaging.ps1")
$version = Get-NekoVersionInfo -Root $root
$OutputDir = Resolve-NekoPackageDirectory -Root $root -OutputDir $OutputDir
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

$apk = Join-Path $root "build\app\outputs\flutter-apk\app-release.apk"
if (-not (Test-Path -LiteralPath $apk -PathType Leaf)) {
    throw 'Android build output is missing. Run scripts/android/build.ps1 first.'
}
$apkName = "NekoProxy-$($version.Version)-android-arm64.apk"
$target = Join-Path $OutputDir $apkName
Copy-Item -LiteralPath $apk -Destination $target -Force
Write-NekoPackageChecksum -Artifact $target -Binary
Copy-NekoRulesManifest -Apk $target -OutputDir $OutputDir
Write-Host "APK: $target"
