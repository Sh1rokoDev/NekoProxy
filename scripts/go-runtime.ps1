$ErrorActionPreference = 'Stop'
if ($args.Count -eq 0) {
    throw 'Usage: pwsh ./scripts/go-runtime.ps1 <go command> [arguments]'
}

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'upstream.ps1')
$goArgs = $args
Invoke-WithLatestNekoRuntime -Root $root -UseWorkingTree -Build {
    & go @goArgs
    if ($LASTEXITCODE -ne 0) { throw "go $($goArgs[0]) failed with exit code $LASTEXITCODE." }
}
