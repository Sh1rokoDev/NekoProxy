param(
    [Parameter(Mandatory)][string]$Apk,
    [Parameter(Mandatory)][string]$Keystore,
    [Parameter(Mandatory)][string]$Alias,
    [Parameter(Mandatory)][string]$Apksigner,
    [Parameter(Mandatory)][string]$Keytool,
    [string]$ApksignerOutput,
    [switch]$CheckPackageChecksum
)

$ErrorActionPreference = "Stop"

if ($CheckPackageChecksum) {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'packaging.ps1')
    Assert-NekoPackageChecksum -Artifact $Apk -Binary
}

function Get-CertificateFingerprint {
    param([Parameter(Mandatory)][string]$Path)

    $pem = [IO.File]::ReadAllText($Path)
    $match = [Text.RegularExpressions.Regex]::Match(
        $pem,
        '-----BEGIN CERTIFICATE-----([\s\S]*?)-----END CERTIFICATE-----'
    )
    if (-not $match.Success) {
        throw "Could not read the exported certificate in $Path."
    }
    try {
        $der = [Convert]::FromBase64String(($match.Groups[1].Value -replace '\s', ''))
    } catch {
        throw "Could not decode the exported certificate in $Path."
    }
    return [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData($der)
    ).ToLowerInvariant()
}

function Get-SignerFingerprint {
    param([string[]]$Lines)

    $fingerprints = foreach ($line in $Lines) {
        $match = [Text.RegularExpressions.Regex]::Match($line, '^\s*V\d+ Signer: certificate SHA-256 digest: ([0-9a-fA-F]{64})\s*$')
        if ($match.Success) {
            $match.Groups[1].Value.ToLowerInvariant()
            continue
        }
        $match = [Text.RegularExpressions.Regex]::Match($line, '^\s*Signer #\d+ certificate SHA-256 digest: ([0-9a-fA-F]{64})\s*$')
        if ($match.Success) { $match.Groups[1].Value.ToLowerInvariant() }
    }
    return @($fingerprints | Sort-Object -Unique)
}

if (-not (Test-Path -LiteralPath $Apk -PathType Leaf)) {
    throw "APK not found: $Apk"
}
if (-not (Test-Path -LiteralPath $Keystore -PathType Leaf)) {
    throw "Keystore not found: $Keystore"
}
if (-not (Test-Path -LiteralPath $Apksigner -PathType Leaf)) {
    throw "apksigner not found: $Apksigner"
}
if (-not (Test-Path -LiteralPath $Keytool -PathType Leaf)) {
    throw "keytool not found: $Keytool"
}

$cert = Join-Path ([IO.Path]::GetTempPath()) ("nekoproxy-cert-" + [guid]::NewGuid().ToString("N") + ".pem")
try {
    & $Keytool -exportcert -rfc -keystore $Keystore -alias $Alias `
        -storepass:env NEKO_ANDROID_STORE_PASSWORD -file $cert
    if ($LASTEXITCODE -ne 0) { throw "Could not export the release certificate." }
    $expected = Get-CertificateFingerprint $cert

    if ($ApksignerOutput) {
        $verification = [IO.File]::ReadAllLines($ApksignerOutput)
    } else {
        $verification = & $Apksigner verify --print-certs $Apk
        if ($LASTEXITCODE -ne 0) { throw "APK signature verification failed." }
    }
    $signers = @(Get-SignerFingerprint $verification)
    if ($signers.Count -ne 1 -or $signers[0] -ne $expected) {
        throw "APK is not signed with the configured release certificate."
    }
} finally {
    if (Test-Path -LiteralPath $cert) { Remove-Item -LiteralPath $cert -Force }
}
