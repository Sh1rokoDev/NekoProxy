param(
    [string]$Flutter = "",
    [ValidateNotNullOrEmpty()][string]$PreparedRulesDir
)

$ErrorActionPreference = "Stop"
$scripts = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent $scripts
$syncRules = Join-Path $scripts 'sync-rules.ps1'
. (Join-Path $scripts 'version.ps1')
. (Join-Path $scripts 'upstream.ps1')
if (-not $IsLinux -or [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw 'Build the Linux package on x86_64 Linux.'
}
if (-not $Flutter) { $Flutter = (Get-Command flutter -ErrorAction Stop).Source }
$go = (Get-Command go -ErrorAction Stop).Source
$version = Get-NekoVersionInfo -Root $root
$coreVersion = if ($PreparedRulesDir) {
    & $syncRules -PreparedRulesDir $PreparedRulesDir
}

$tempRoot = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName
$stage = New-Item -ItemType Directory -Path (Join-Path $tempRoot "nekoproxy-linux-$([guid]::NewGuid().ToString('N'))")
try {
    $worker = Join-Path $stage.FullName 'nekoproxy-worker'
    $tags = 'with_gvisor,with_quic,with_wireguard,with_utls'
    Invoke-WithLatestNekoRuntime -Root $root -CoreVersion $coreVersion -Build {
        param($SourceDir, $CoreVersion)
        if (-not $PreparedRulesDir) {
            & $syncRules -RuntimeDir $SourceDir -CoreVersion $CoreVersion -RequireLatest
        }

        Push-Location $SourceDir
        try {
            & $go test -tags $tags ./...
            if ($LASTEXITCODE -ne 0) { throw 'Linux runtime tests failed.' }
            & $go build -tags $tags -trimpath -buildvcs=false -ldflags "-s -w -X main.version=$($version.Version)" -o $worker ./cmd/worker
            if ($LASTEXITCODE -ne 0) { throw 'Linux worker build failed.' }
        } finally {
            Pop-Location
        }
    }

    Push-Location $root
    try {
        & $Flutter build linux --release --target-platform=linux-x64 "--build-number=$($version.BuildNumber)" "--dart-define=NEKO_VERSION=$($version.Version)" "--dart-define=NEKO_CORE_VERSION=$NekoCoreVersion"
        if ($LASTEXITCODE -ne 0) { throw 'Flutter Linux build failed.' }
    } finally {
        Pop-Location
    }

    $workerOutput = Join-Path $root 'build/linux/x64/release/nekoproxy-worker'
    Move-Item -LiteralPath $worker -Destination $workerOutput -Force
} finally {
    if ((Split-Path -Parent $stage.FullName) -ceq $tempRoot.TrimEnd('/')) {
        Remove-Item -LiteralPath $stage.FullName -Recurse -Force
    }
}
