param(
    [string]$OutputDir = '',
    [switch]$InstallAndTest
)

$ErrorActionPreference = 'Stop'
if (-not $IsLinux) { throw 'Verify the Linux package on Linux.' }
$scripts = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent $scripts
. (Join-Path $scripts 'version.ps1')
. (Join-Path $scripts 'packaging.ps1')
$version = Get-NekoVersionInfo -Root $root
$dist = Resolve-NekoPackageDirectory -Root $root -OutputDir $OutputDir
$artifact = Join-Path $dist "NekoProxy-$($version.Version)-linux-x64.deb"
Assert-NekoPackageChecksum -Artifact $artifact

$architecture = & dpkg-deb --field $artifact Architecture
if ($LASTEXITCODE -ne 0 -or $architecture -cne 'amd64') { throw 'Expected an amd64 Linux package.' }
$tempRoot = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName
$stage = New-Item -ItemType Directory -Path (Join-Path $tempRoot "nekoproxy-linux-verify-$([guid]::NewGuid().ToString('N'))")
try {
    & dpkg-deb --extract $artifact $stage.FullName
    if ($LASTEXITCODE -ne 0) { throw 'Cannot extract the Linux package.' }
    $library = Join-Path $stage.FullName 'usr/lib/nekoproxy'
    $dependencies = & ldd (Join-Path $library 'nekoproxy')
    if ($LASTEXITCODE -ne 0 -or ($dependencies -match 'not found')) {
        throw ('Linux application dependencies are missing or invalid:' + "`n" + ($dependencies -join "`n"))
    }
    foreach ($worker in 'nekoproxy-worker', 'nekoproxy-tun-worker') {
        & /usr/bin/test -x (Join-Path $library $worker)
        if ($LASTEXITCODE -ne 0) { throw "Missing or non-executable Linux worker: $worker" }
    }
} finally {
    if ((Split-Path -Parent $stage.FullName) -ceq $tempRoot.TrimEnd('/')) {
        Remove-Item -LiteralPath $stage.FullName -Recurse -Force
    }
}

if ($InstallAndTest) {
    & sudo dpkg -i $artifact
    if ($LASTEXITCODE -ne 0) { throw 'Could not install the Linux package.' }
    & /usr/bin/test -c /dev/net/tun
    if ($LASTEXITCODE -ne 0) {
        & sudo modprobe tun
        if ($LASTEXITCODE -ne 0) { throw 'Could not load the Linux TUN module.' }
    }
    & sudo bash (Join-Path $root 'test/platform/linux/test-runtime.sh')
    if ($LASTEXITCODE -ne 0) { throw 'Linux package runtime verification failed.' }

    Push-Location $root
    try {
        & dart format --output=none --set-exit-if-changed lib/services/linux_system_proxy.dart test/linux_system_proxy_test.dart
        if ($LASTEXITCODE -ne 0) { throw 'Linux Dart format check failed.' }
        & flutter test --no-pub test/linux_system_proxy_test.dart test/config_compiler_test.dart
        if ($LASTEXITCODE -ne 0) { throw 'Linux Flutter tests failed.' }
    } finally {
        Pop-Location
    }
}
Write-Host 'Linux package verification passed.'
