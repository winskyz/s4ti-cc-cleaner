param(
    [Parameter(Mandatory=$true)][string]$RunRoot,
    [int]$Window = 3,
    [string]$SandboxRecycleBin
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName Microsoft.VisualBasic

$IsFolderMode = -not [string]::IsNullOrWhiteSpace($SandboxRecycleBin)

function Write-JsonAtomic([string]$Path, $Object) {
    $json = $Object | ConvertTo-Json -Depth 12
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $json + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Test-PathInside([string]$Path, [string]$Root) {
    $p = $Path.TrimEnd('\')
    $r = $Root.TrimEnd('\')
    if ($p.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

$result = [ordered]@{
    ok = $true
    pruned = @()
    pruned_details = @()
    kept = @()
    skipped = @()
    sandbox_mode = $IsFolderMode
}

if (-not (Test-Path -LiteralPath $RunRoot -PathType Container)) {
    $result.ok = $false
    $result.error = "RunRoot not found or not a directory: $RunRoot"
    Write-Output ($result | ConvertTo-Json -Depth 12)
    exit 1
}

$runRootFull = [IO.Path]::GetFullPath($RunRoot)
$subDirs = @(Get-ChildItem -LiteralPath $runRootFull -Directory -Force)
$eligible = @()

foreach ($d in $subDirs) {
    $runJson = Join-Path $d.FullName 'run.json'
    if (-not (Test-Path -LiteralPath $runJson -PathType Leaf)) {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'no_run_json' }
        continue
    }
    try {
        $runMeta = [IO.File]::ReadAllText($runJson, [Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'run_json_parse_failed' }
        continue
    }
    if (-not ($runMeta.PSObject.Properties.Name -contains 'managed_by') -or [string]$runMeta.managed_by -ne 's4ti-character-mods') {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'managed_by_not_this_skill' }
        continue
    }
    if (-not ($runMeta.PSObject.Properties.Name -contains 'status') -or [string]$runMeta.status -ne 'completed') {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'status_not_completed' }
        continue
    }
    if (-not ($runMeta.PSObject.Properties.Name -contains 'completed_at') -or [string]::IsNullOrWhiteSpace([string]$runMeta.completed_at)) {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'missing_completed_at' }
        continue
    }

    $journalPath = $null
    if ($runMeta.PSObject.Properties.Name -contains 'journal_path' -and -not [string]::IsNullOrWhiteSpace([string]$runMeta.journal_path)) {
        $jp = [IO.Path]::GetFullPath([string]$runMeta.journal_path)
        if (-not (Test-PathInside $jp $d.FullName)) {
            $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'journal_path_outside_run_dir' }
            continue
        }
        $journalPath = $jp
    } else {
        $journalPath = Join-Path $d.FullName 'recycle_journal.json'
    }

    if (-not (Test-Path -LiteralPath $journalPath -PathType Leaf)) {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'journal_missing' }
        continue
    }
    try {
        $journal = [IO.File]::ReadAllText($journalPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'journal_parse_failed' }
        continue
    }
    if (-not ($journal.PSObject.Properties.Name -contains 'status') -or [string]$journal.status -ne 'completed') {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'journal_status_not_completed' }
        continue
    }
    $unverified = @($journal.records | Where-Object { -not ($_.status -eq 'recycled' -and $_.verified) })
    if ($unverified.Count -gt 0) {
        $result.skipped += [ordered]@{ dir = $d.FullName; reason = 'journal_has_unverified_records' }
        continue
    }

    $completedAt = [DateTime]::Parse([string]$runMeta.completed_at).ToUniversalTime()
    $eligible += [pscustomobject]@{ Dir = $d; CompletedAt = $completedAt; Name = $d.Name }
}

$eligible = @($eligible | Sort-Object CompletedAt)
$toPrune = @()
if ($Window -ge 2 -and $eligible.Count -ge $Window) {
    $toPrune = @($eligible | Select-Object -First ($Window - 1))
}
$prunedFullNames = @($toPrune | ForEach-Object { $_.Dir.FullName })
$kept = @($eligible | Where-Object { $prunedFullNames -notcontains $_.Dir.FullName })

foreach ($e in $toPrune) {
    $from = $e.Dir.FullName
    if ($IsFolderMode) {
        $destRoot = Join-Path ([IO.Path]::GetFullPath($SandboxRecycleBin)) '_pruned_runs'
        if (-not (Test-Path -LiteralPath $destRoot)) { New-Item -ItemType Directory -Path $destRoot -Force | Out-Null }
        $to = Join-Path $destRoot $e.Name
        if (Test-Path -LiteralPath $to) {
            $to = Join-Path $destRoot ($e.Name + '-' + [DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))
        }
        [IO.Directory]::Move($from, $to)

        $manifest = Join-Path $destRoot 'pruned-manifest.json'
        $entries = @()
        if (Test-Path -LiteralPath $manifest) {
            try { $entries = @(([IO.File]::ReadAllText($manifest, [Text.Encoding]::UTF8) | ConvertFrom-Json)) } catch { $entries = @() }
        }
        $entries += [ordered]@{ original_path = $from; moved_path = $to; moved_at = [DateTime]::UtcNow.ToString('o') }
        Write-JsonAtomic -Path $manifest -Object $entries
    } else {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory(
            $from,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
        $to = $null
    }
    $result.pruned += $e.Name
    $result.pruned_details += [ordered]@{ name = $e.Name; from = $from; to = $to }
}

$result.kept = @($kept | ForEach-Object { $_.Name })
Write-Output ($result | ConvertTo-Json -Depth 12)
exit 0
