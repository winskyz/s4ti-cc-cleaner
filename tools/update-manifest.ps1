[CmdletBinding()]
param(
    [string]$SkillDir = (Split-Path -Parent $PSScriptRoot),
    [string]$Version = '1.1.0',
    [string]$BackendVersion = 'S4TI_250831 / 1.25.8.1'
)

# Regenerate manifest.json after placing the proprietary backend/ runtime locally.
# `doctor` verifies backend/runtime.sha256 directly and does not require manifest.json.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $SkillDir).ProviderPath

$rtRoot = Join-Path $root 'backend\runtime\S4TI_250831'
if (-not (Test-Path -LiteralPath $rtRoot)) {
    throw "Backend runtime not found at $rtRoot. Place backend/runtime/S4TI_250831 and backend/runtime.sha256 first."
}
$rt = Get-ChildItem -LiteralPath $rtRoot -Recurse -File | Sort-Object FullName | ForEach-Object {
    @{ path = ('backend/runtime/S4TI_250831/' + ($_.FullName.Substring($rtRoot.Length).TrimStart('\') -replace '\\', '/')) }
}
$rv = @()
$revRoot = Join-Path $root 'backend\reverse'
if (Test-Path -LiteralPath $revRoot) {
    $rv = @(Get-ChildItem -LiteralPath $revRoot -Recurse -File | Sort-Object FullName | ForEach-Object {
        @{ path = ('backend/reverse/' + ($_.FullName.Substring($revRoot.Length).TrimStart('\') -replace '\\', '/')) }
    })
}
$skip = @('manifest.json', '.gitignore')
$files = Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object {
    $_.FullName -notlike (Join-Path $root 'backend') + '*' -and
    $_.FullName -notlike (Join-Path $root '.git') + '*' -and
    ($skip -notcontains $_.Name)
} | Sort-Object FullName | ForEach-Object {
    $rel = $_.FullName.Substring($root.Length).TrimStart('\') -replace '\\', '/'
    $h = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::OpenRead($_.FullName)
        try { $hex = ([BitConverter]::ToString($h.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose() }
    } finally { $h.Dispose() }
    @{ path = $rel; sha256 = $hex; size = [long]$_.Length }
}
$manifest = [ordered]@{
    name = 's4ti-cc-cleaner'
    version = $Version
    backend = $BackendVersion
    platform = 'win-x64'
    schema = 's4ti-backend-result/1'
    runtime_manifest = 'backend/runtime.sha256'
    runtime_files = @($rt)
    reverse_files = $rv
    files = @($files)
}
$out = Join-Path $root 'manifest.json'
[IO.File]::WriteAllText($out, ($manifest | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Wrote $out (runtime_files=$(@($rt).Count), reverse_files=$(@($rv).Count), files=$(@($files).Count))"
