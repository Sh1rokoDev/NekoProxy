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
$OutputDir = (Resolve-Path -LiteralPath $OutputDir).ProviderPath
$packageName = "NekoProxy-$($version.Version)-windows-x64"

$release = Join-Path $root "build\windows\x64\runner\Release"
if (-not (Test-Path -LiteralPath $release -PathType Container)) {
    throw 'Windows build outputs are missing. Run scripts/windows/build.ps1 first.'
}

$target = Join-Path $OutputDir "NekoProxy-windows-x64"
if (Test-Path -LiteralPath $target) {
    $staged = Get-Item -LiteralPath $target -Force
    if (-not $staged.PSIsContainer -or ($staged.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Split-Path -Parent $staged.FullName) -ne $OutputDir) {
        throw "Unsafe Windows package staging directory: $target"
    }
    Remove-Item -LiteralPath $staged.FullName -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $target | Out-Null
# Incremental builds may retain binaries shipped by older releases.
Copy-Item (Join-Path $release "*") $target -Recurse -Exclude "nekoproxy-helper.exe", "libcronet.dll"
Copy-Item (Join-Path $root "LICENSE") $target
Copy-Item (Join-Path $root "README.md") $target
$readmeIcons = Join-Path $target "assets\icons"
New-Item -ItemType Directory -Force -Path $readmeIcons | Out-Null
Copy-Item (Join-Path $root "assets\icons\app_icon.png") $readmeIcons
New-Item -ItemType Directory -Force -Path (Join-Path $target "third_party") | Out-Null
Copy-Item (Join-Path $root "third_party\THIRD_PARTY_NOTICES.md") (Join-Path $target "third_party")
Copy-Item (Join-Path $root "third_party\wintun-LICENSE.txt") (Join-Path $target "third_party")
Copy-Item (Join-Path $root "third_party\wfp-LICENSE.txt") (Join-Path $target "third_party")

$zipName = "$packageName.zip"
$zip = Join-Path $OutputDir $zipName
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
Compress-Archive -LiteralPath $target -DestinationPath $zip
Write-NekoPackageChecksum -Artifact $zip -Binary
Write-Host "Portable package: $zip"

$makensis = (Get-Command makensis -ErrorAction SilentlyContinue).Source
if (-not $makensis) {
    $candidates = @(
        (Join-Path $env:ProgramFiles "NSIS\makensis.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\NSIS\makensis.exe")
    )
    if (${env:ProgramFiles(x86)}) {
        $candidates += Join-Path ${env:ProgramFiles(x86)} "NSIS\makensis.exe"
    }
    foreach ($candidate in $candidates) {
        if (Test-Path $candidate) {
            $makensis = $candidate
            break
        }
    }
}
if (-not $makensis) {
    throw "NSIS not found. Install NSIS 3.x or add makensis.exe to PATH; the portable ZIP was written to $zip."
}

$fileVersion = "$($version.BaseVersion).$($version.BuildNumber)"
& $makensis "/V2" "/INPUTCHARSET" "UTF8" `
    "/DFILE_VERSION=$fileVersion" `
    "/DDISPLAY_VERSION=$($version.Version)" `
    "/DOUTPUT_DIR=$OutputDir" `
    "/DPAYLOAD_DIR=$target" `
    (Join-Path $PSScriptRoot "installer-windows.nsi")
if ($LASTEXITCODE -ne 0) { throw "NSIS build failed" }
$setupName = "$packageName-setup.exe"
$setup = Join-Path $OutputDir $setupName
if (-not (Test-Path $setup)) { throw "Installer was not created: $setup" }
Write-NekoPackageChecksum -Artifact $setup -Binary
Copy-NekoRulesManifest -FlutterAssets (Join-Path $target 'data/flutter_assets') -OutputDir $OutputDir
Write-Host "Installer: $setup"
