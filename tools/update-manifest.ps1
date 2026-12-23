[CmdletBinding()]
param(
    [string]$SkillDir = (Split-Path -Parent $PSScriptRoot),
    [string]$Version = '1.1.0'
)
$ErrorActionPreference = 'Stop'
function Get-Sha256Hex([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { return ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '').ToLowerInvariant() }
    finally { $fs.Dispose(); $sha.Dispose() }
}
$manifestPath = Join-Path $SkillDir 'manifest.json'
$baseObj = $null
if (Test-Path -LiteralPath $manifestPath) {
    $baseObj = [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
}
$rootFull = (Resolve-Path -LiteralPath $SkillDir).Path.TrimEnd('\')
$diskFiles = @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -Force | Where-Object { $_.FullName -ne $manifestPath -and $_.FullName -notlike '*\.git\*' })
$entries = @()
foreach ($f in ($diskFiles | Sort-Object FullName)) {
    $rel = $f.FullName.Substring($rootFull.Length + 1).Replace('\', '/')
    $entries += [ordered]@{ rel = $rel; bytes = [int64]$f.Length; sha256 = (Get-Sha256Hex $f.FullName) }
}
$outObj = [ordered]@{
    name = if ($baseObj) { $baseObj.name } else { 's4ti-cc-cleaner' }
    version = $Version
    backend = if ($baseObj) { $baseObj.backend } else { 'S4TI_250831 / 1.25.8.1' }
    platform = if ($baseObj) { $baseObj.platform } else { 'Windows 10/11 x64; Windows PowerShell 5.1; .NET Framework 4.x' }
    schema = 's4ti-backend-result/1'
    runtime_manifest = 'backend/runtime.sha256'
    runtime_files = 64
    files = $entries
}
$json = $outObj | ConvertTo-Json -Depth 20
$utf8NoBom = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText($manifestPath, $json + "`n", $utf8NoBom)
Write-Output ("MANIFEST_UPDATED name={0} version={1} entries={2} path={3}" -f $outObj.name, $Version, $entries.Count, $manifestPath)
