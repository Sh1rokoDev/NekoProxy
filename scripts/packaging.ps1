function Resolve-NekoPackageDirectory {
    param([Parameter(Mandatory)][string]$Root, [string]$OutputDir)

    if ([string]::IsNullOrWhiteSpace($OutputDir)) {
        $OutputDir = Join-Path $Root 'dist'
    }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDir)
}

function Get-NekoPackageChecksumLine {
    param([Parameter(Mandatory)][string]$Artifact, [switch]$Binary)

    if (-not (Test-Path -LiteralPath $Artifact -PathType Leaf)) {
        throw "Package not found: $Artifact"
    }
    $hash = (Get-FileHash -LiteralPath $Artifact -Algorithm SHA256).Hash.ToLowerInvariant()
    $mode = if ($Binary) { '*' } else { ' ' }
    return "$hash $mode$([IO.Path]::GetFileName($Artifact))"
}

function Write-NekoPackageChecksum {
    param([Parameter(Mandatory)][string]$Artifact, [switch]$Binary)

    $line = Get-NekoPackageChecksumLine -Artifact $Artifact -Binary:$Binary
    [IO.File]::WriteAllText("$Artifact.sha256", "$line`n")
}

function Assert-NekoPackageChecksum {
    param([Parameter(Mandatory)][string]$Artifact, [switch]$Binary)

    $expected = Get-NekoPackageChecksumLine -Artifact $Artifact -Binary:$Binary
    $lines = [IO.File]::ReadAllLines("$Artifact.sha256")
    if ($lines.Length -ne 1 -or $lines[0] -cne $expected) {
        throw "SHA-256 verification failed: $Artifact"
    }
}

function Copy-NekoRulesManifest {
    param(
        [Parameter(Mandatory)][string]$OutputDir,
        [Parameter(Mandatory, ParameterSetName = 'Desktop')][string]$FlutterAssets,
        [Parameter(Mandatory, ParameterSetName = 'Android')][string]$Apk
    )

    $destination = Join-Path $OutputDir 'rules-manifest.json'
    if ($FlutterAssets) {
        Copy-Item -LiteralPath (Join-Path $FlutterAssets 'assets/rules/manifest.json') -Destination $destination -Force
        return
    }

    $archive = [IO.Compression.ZipFile]::OpenRead($Apk)
    try {
        $entry = $archive.GetEntry('assets/flutter_assets/assets/rules/manifest.json')
        if ($null -eq $entry) { throw "Rules manifest not found in $Apk" }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destination, $true)
    } finally {
        $archive.Dispose()
    }
}
