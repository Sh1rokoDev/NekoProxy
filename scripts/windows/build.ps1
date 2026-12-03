param(
    [string]$Flutter = "",
    [ValidateNotNullOrEmpty()][string]$PreparedRulesDir
)

$ErrorActionPreference = "Stop"
$scripts = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent $scripts
$syncRules = Join-Path $scripts 'sync-rules.ps1'
. (Join-Path $scripts "version.ps1")
. (Join-Path $scripts "upstream.ps1")
$version = Get-NekoVersionInfo -Root $root
if ([string]::IsNullOrWhiteSpace($Flutter)) {
    $Flutter = (Get-Command flutter -ErrorAction SilentlyContinue).Source
}
if (-not $Flutter) {
    throw "Flutter not found on PATH. Install Flutter or pass -Flutter <flutter.bat>."
}

$go = (Get-Command go -ErrorAction Stop).Source
if (-not $env:GOPROXY) { $env:GOPROXY = 'https://goproxy.cn,direct' }
$outputDir = Join-Path $root 'build'
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null
$tags = 'with_gvisor,with_quic,with_wireguard,with_utls'
$coreVersion = if ($PreparedRulesDir) {
    & $syncRules -PreparedRulesDir $PreparedRulesDir
}

Invoke-WithLatestNekoRuntime -Root $root -CoreVersion $coreVersion -Build {
    param($SourceDir, $CoreVersion)
    if (-not $PreparedRulesDir) {
        & $syncRules -RuntimeDir $SourceDir -CoreVersion $CoreVersion -RequireLatest
    }
    Push-Location $SourceDir
    try {
        & $go build -tags $tags -trimpath -buildvcs=false -ldflags "-s -w -X main.version=$($version.Version)" -o (Join-Path $outputDir "nekoproxy-worker.exe") ./cmd/worker
        if ($LASTEXITCODE -ne 0) { throw "worker build failed" }
    } finally {
        Pop-Location
    }
}

$wintunDll = Join-Path $outputDir "wintun.dll"
if (-not (Test-Path $wintunDll)) {
    $wintunVersion = "0.14.1"
    $wintunSha256 = "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"
    $cache = Join-Path $env:LOCALAPPDATA "NekoProxy\cache"
    $zip = Join-Path $cache "wintun-$wintunVersion.zip"
    $extract = Join-Path $cache "wintun-$wintunVersion"
    New-Item -ItemType Directory -Force -Path $cache | Out-Null
    if (-not (Test-Path $zip)) {
        Invoke-WebRequest -Uri "https://www.wintun.net/builds/wintun-$wintunVersion.zip" -OutFile $zip -UseBasicParsing
    }
    $actual = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $wintunSha256) { throw "wintun archive checksum mismatch: $actual" }
    if (-not (Test-Path (Join-Path $extract "wintun\bin\amd64\wintun.dll"))) {
        Expand-Archive -Path $zip -DestinationPath $extract -Force
    }
    Copy-Item (Join-Path $extract "wintun\bin\amd64\wintun.dll") $wintunDll -Force
}

Push-Location $root
try {
    & $Flutter build windows --release "--build-number=$($version.BuildNumber)" "--dart-define=NEKO_VERSION=$($version.Version)" "--dart-define=NEKO_CORE_VERSION=$($NekoCoreVersion)"
    if ($LASTEXITCODE -ne 0) { throw "flutter build windows failed" }
} finally {
    Pop-Location
}
