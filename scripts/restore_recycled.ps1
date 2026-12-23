param(
    [Parameter(Mandatory=$true)][string]$JournalPath,
    [switch]$WhatIf
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Get-FileSha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        try {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        } catch [IO.IOException] {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        }
        return ([BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '').ToLowerInvariant()
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
        $sha.Dispose()
    }
}

function Write-JsonAtomic([string]$Path, $Object) {
    $json = $Object | ConvertTo-Json -Depth 12
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $json + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-RecycleInfo([string]$InfoPath) {
    $b = [IO.File]::ReadAllBytes($InfoPath)
    if ($b.Length -lt 28) { throw "Recycle metadata too short: $InfoPath" }
    $version = [BitConverter]::ToInt64($b, 0)
    if ($version -ne 2) { throw "Unsupported recycle metadata version $version in $InfoPath" }
    $originalSize = [BitConverter]::ToInt64($b, 8)
    $fileTime = [BitConverter]::ToInt64($b, 16)
    $chars = [BitConverter]::ToInt32($b, 24)
    if ($chars -le 0 -or (28 + $chars * 2) -gt $b.Length) { throw "Invalid recycle path length in $InfoPath" }
    $originalPath = [Text.Encoding]::Unicode.GetString($b, 28, $chars * 2).TrimEnd([char]0)
    return [pscustomobject]@{ OriginalSize = $originalSize; DeletedUtc = [DateTime]::FromFileTimeUtc($fileTime); OriginalPath = $originalPath }
}

$journalFull = [IO.Path]::GetFullPath($JournalPath)
if (-not (Test-Path -LiteralPath $journalFull -PathType Leaf)) { throw "Journal not found: $journalFull" }
$journal = [IO.File]::ReadAllText($journalFull, [Text.Encoding]::UTF8) | ConvertFrom-Json
$reportPath = $journalFull + '.restore.json'

$priorRestored = @{}
$previousRestoredCount = 0
if (Test-Path -LiteralPath $reportPath) {
    try {
        $prior = [IO.File]::ReadAllText($reportPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($prior.PSObject.Properties.Name -contains 'restored') {
            foreach ($r in @($prior.restored)) { $priorRestored[[string]$r.path] = $r }
        }
        $previousRestoredCount = $priorRestored.Count
    } catch {
        $priorRestored = @{}
    }
}

$candidates = @($journal.records | Where-Object { $_.status -eq 'recycled' -and $_.verified })
[array]::Reverse($candidates)

$restored = @()
$conflicts = @()

foreach ($rec in $candidates) {
    $target = [string]$rec.path
    $expectedSha = ([string]$rec.expected_sha256).ToLowerInvariant()
    $expectedSize = [int64]$rec.expected_size

    # 幂等：已还原且目标存在、哈希匹配则跳过（不计入本次新增）
    if ($priorRestored.ContainsKey($target)) {
        if (Test-Path -LiteralPath $target) {
            try {
                $h = Get-FileSha256 -Path $target
                if ($h -eq $expectedSha) { continue }
            } catch { }
        }
    }

    $isFolder = ($rec.PSObject.Properties.Name -contains 'recycle_mode') -and [string]$rec.recycle_mode -eq 'folder'
    $payload = Join-Path ([string]$rec.recycle_dir) ([string]$rec.recycle_payload)
    $meta = Join-Path ([string]$rec.recycle_dir) ([string]$rec.recycle_info)

    if (-not (Test-Path -LiteralPath $payload -PathType Leaf)) {
        $conflicts += [ordered]@{ path = $target; reason = 'payload_missing' }
        continue
    }
    $payloadHash = Get-FileSha256 -Path $payload
    if ($payloadHash -ne $expectedSha) {
        $conflicts += [ordered]@{ path = $target; reason = 'payload_hash_mismatch' }
        continue
    }

    if ($isFolder) {
        if (-not (Test-Path -LiteralPath $meta -PathType Leaf)) {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_missing' }
            continue
        }
        try {
            $metaObj = [IO.File]::ReadAllText($meta, [Text.Encoding]::UTF8) | ConvertFrom-Json
        } catch {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_parse_failed' }
            continue
        }
        if ([string]$metaObj.OriginalPath -ne $target) {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_path_mismatch' }
            continue
        }
        if ([int64]$metaObj.OriginalSize -ne $expectedSize) {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_size_mismatch' }
            continue
        }
    } else {
        if (-not (Test-Path -LiteralPath $meta -PathType Leaf)) {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_missing' }
            continue
        }
        try {
            $m = Read-RecycleInfo -InfoPath $meta
        } catch {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_parse_failed' }
            continue
        }
        if (-not $m.OriginalPath.Equals($target, [StringComparison]::OrdinalIgnoreCase)) {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_path_mismatch' }
            continue
        }
        if ($m.OriginalSize -ne $expectedSize) {
            $conflicts += [ordered]@{ path = $target; reason = 'meta_size_mismatch' }
            continue
        }
    }

    if (Test-Path -LiteralPath $target) {
        $conflicts += [ordered]@{ path = $target; reason = 'target_exists' }
        continue
    }

    if ($WhatIf) { continue }

    $parent = Split-Path -Parent $target
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }

    [IO.File]::Move($payload, $target)
    $afterHash = Get-FileSha256 -Path $target
    if ($afterHash -ne $expectedSha) {
        [IO.File]::Move($target, $payload)
        $conflicts += [ordered]@{ path = $target; reason = 'restore_hash_mismatch' }
        continue
    }
    Remove-Item -LiteralPath $meta -Force
    $restored += [ordered]@{ path = $target; sha256 = $afterHash }
}

$report = [ordered]@{
    journal_path = $journalFull
    completed_at = [DateTime]::UtcNow.ToString('o')
    restored = @($restored)
    conflicts = @($conflicts)
    previous_restored_count = $previousRestoredCount
}
if (-not $WhatIf) { Write-JsonAtomic -Path $reportPath -Object $report }

$newRestored = @($restored).Count
$totalRestored = $previousRestoredCount + $newRestored
$out = [ordered]@{
    ok = ($conflicts.Count -eq 0)
    restored_count = $newRestored
    total_restored_count = $totalRestored
    conflict_count = $conflicts.Count
    conflicts = @($conflicts)
    report_path = $reportPath
    dry_run = [bool]$WhatIf
}
Write-Output ($out | ConvertTo-Json -Depth 12)
if ($conflicts.Count -gt 0) { exit 1 } else { exit 0 }
