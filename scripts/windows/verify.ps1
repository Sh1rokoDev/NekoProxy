param([string]$OutputDir = '')

$ErrorActionPreference = 'Stop'
$scripts = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent $scripts
. (Join-Path $scripts 'version.ps1')
. (Join-Path $scripts 'packaging.ps1')
$version = Get-NekoVersionInfo -Root $root
$dist = Resolve-NekoPackageDirectory -Root $root -OutputDir $OutputDir
$base = "NekoProxy-$($version.Version)-windows-x64"
$zip = Join-Path $dist "$base.zip"
$setup = Join-Path $dist "$base-setup.exe"
Assert-NekoPackageChecksum -Artifact $zip -Binary
Assert-NekoPackageChecksum -Artifact $setup -Binary

$archive = [IO.Compression.ZipFile]::OpenRead($zip)
try {
    $entries = @($archive.Entries | Where-Object Length -gt 0 | ForEach-Object { $_.FullName.Replace('\', '/') })
    foreach ($path in 'nekoproxy.exe', 'nekoproxy-worker.exe', 'wintun.dll', 'data/flutter_assets/assets/rules/manifest.json') {
        if ("NekoProxy-windows-x64/$path" -cnotin $entries) {
            throw "Windows ZIP is missing $path."
        }
    }
} finally {
    $archive.Dispose()
}

$installer = [IO.BinaryReader]::new([IO.File]::OpenRead($setup))
try {
    $stream = $installer.BaseStream
    if ($stream.Length -lt 64 -or $installer.ReadUInt16() -ne 0x5a4d) {
        throw "Invalid Windows installer DOS header: $setup"
    }
    $stream.Position = 0x3c
    $peOffset = $installer.ReadUInt32()
    if ($peOffset -lt 64 -or $peOffset -gt $stream.Length - 4) {
        throw "Invalid Windows installer PE offset: $setup"
    }
    $stream.Position = $peOffset
    if ($installer.ReadUInt32() -ne 0x00004550) {
        throw "Invalid Windows installer PE header: $setup"
    }
} finally {
    $installer.Dispose()
}
Write-Host 'Windows package verification passed.'
