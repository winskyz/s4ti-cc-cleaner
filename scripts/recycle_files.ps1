param(
    [Parameter(Mandatory=$true)][string]$PlanPath,
    [Parameter(Mandatory=$true)][string]$JournalPath,
    [int]$RetentionWindow = 3,
    [string]$SandboxRecycleBin
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName Microsoft.VisualBasic

# ---------------------------------------------------------------------------
# 基础工具函数
# ---------------------------------------------------------------------------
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

function Test-PathInside([string]$Path, [string]$Root) {
    $p = $Path.TrimEnd('\')
    $r = $Root.TrimEnd('\')
    if ($p.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-BinDirectory([string]$Path) {
    $root = [IO.Path]::GetPathRoot($Path)
    if ($root -notmatch '^[A-Za-z]:\\$') { throw "Not a drive-letter absolute path: $Path" }
    return (Join-Path (Join-Path ($root + '$Recycle.Bin') $script:Sid) '')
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

# ---------------------------------------------------------------------------
# 初始化：计划、journal、白名单根目录
# ---------------------------------------------------------------------------
$script:IsFolderMode = -not [string]::IsNullOrWhiteSpace($SandboxRecycleBin)
$script:JournalFull = [IO.Path]::GetFullPath($JournalPath)
$script:JournalDir = Split-Path -Parent $script:JournalFull
$script:PlanFull = $null
$script:Plan = $null
$script:Actions = @()
$script:ModsRoot = $null
$script:TrayRoot = $null
$script:Journal = $null
$script:Done = @{}
$script:NewlyRecycled = 0

$script:Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value

function Get-VerifiedCount {
    if ($null -eq $script:Journal) { return 0 }
    @($script:Journal.records | Where-Object { $_.status -eq 'recycled' -and $_.verified }).Count
}
function Get-VerifiedPaths {
    if ($null -eq $script:Journal) { return @() }
    @($script:Journal.records | Where-Object { $_.status -eq 'recycled' -and $_.verified } | ForEach-Object { $_.path })
}

function Save-RunResult([string]$ResultPath, $Object, [switch]$AlsoWriteExceptionReport) {
    if (-not (Test-Path -LiteralPath $script:JournalDir)) {
        New-Item -ItemType Directory -Path $script:JournalDir -Force | Out-Null
    }
    Write-JsonAtomic -Path $ResultPath -Object $Object
    if ($AlsoWriteExceptionReport) {
        $repPath = Join-Path $script:JournalDir 'exception_report.json'
        Write-JsonAtomic -Path $repPath -Object $Object
    }
}

function Exit-WithFailure([string]$Stage, [string]$Code, [string]$SummaryZh, $FailedItem, $Options, [string]$RecommendedOption) {
    $state = [ordered]@{
        verified_completed = (Get-VerifiedCount)
        not_started = (@($script:Actions).Count - (Get-VerifiedCount))
        verified_paths = @(Get-VerifiedPaths)
        journal_path = $script:JournalFull
        plan_path = $script:PlanFull
        newly_recycled = $script:NewlyRecycled
    }
    $details = @()
    if ($null -ne $FailedItem) { $details += [ordered]@{ path = $FailedItem.path; error = $FailedItem.error } }
    $result = [ordered]@{
        ok = $false
        status = if ($null -ne $script:Journal) { [string]$script:Journal.status } else { 'stopped_on_failure' }
        stage = $Stage
        code = $Code
        summary_zh = $SummaryZh
        failed_item = $FailedItem
        state = $state
        options = $Options
        recommended_option = $RecommendedOption
        details = $details
        details_total = $details.Count
    }
    Save-RunResult (Join-Path $script:JournalDir 'run_result.json') $result -AlsoWriteExceptionReport
    Write-Output ("JOURNAL {0} status={1} verified={2}/{3}" -f $script:JournalFull, $result.status, (Get-VerifiedCount), @($script:Actions).Count)
    Write-Output ("RESULT_JSON {0}" -f (Join-Path $script:JournalDir 'run_result.json'))
    exit 1
}

try {
    $script:PlanFull = [IO.Path]::GetFullPath($PlanPath)
    if (-not (Test-Path -LiteralPath $script:PlanFull -PathType Leaf)) { throw "Plan not found: $($script:PlanFull)" }
    $planText = [IO.File]::ReadAllText($script:PlanFull, [Text.Encoding]::UTF8)
    $script:Plan = $planText | ConvertFrom-Json

    if ($script:Plan.PSObject.Properties.Name -contains 'actions') {
        foreach ($prop in $script:Plan.actions.PSObject.Properties) {
            foreach ($a in @($prop.Value)) { $script:Actions += $a }
        }
    }
    if (@($script:Actions).Count -eq 0) { throw 'Plan contains no actions.' }

    $envProp = if ($script:Plan.PSObject.Properties.Name -contains 'environment') { $script:Plan.environment } else { $null }
    if ($null -ne $envProp -and $envProp.PSObject.Properties.Name -contains 'mods_root') {
        $script:ModsRoot = [IO.Path]::GetFullPath([string]$envProp.mods_root).TrimEnd('\')
    }
    if ($null -ne $envProp -and $envProp.PSObject.Properties.Name -contains 'tray_root') {
        $script:TrayRoot = [IO.Path]::GetFullPath([string]$envProp.tray_root).TrimEnd('\')
    }

    if (Test-Path -LiteralPath $script:JournalFull) {
        $script:Journal = [IO.File]::ReadAllText($script:JournalFull, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ([string]$script:Journal.plan_path -ne $script:PlanFull) { throw 'Existing journal belongs to another plan.' }
    } else {
        $planSha = if ($script:Plan.PSObject.Properties.Name -contains 'plan_sha256' -and $script:Plan.plan_sha256) {
            [string]$script:Plan.plan_sha256
        } else { Get-FileSha256 $script:PlanFull }
        $script:Journal = [pscustomobject]@{
            schema = 's4ti-recycle-journal/1'
            plan_path = $script:PlanFull
            plan_sha256 = $planSha
            started_utc = [DateTime]::UtcNow.ToString('o')
            status = 'in_progress'
            records = @()
            updated_utc = [DateTime]::UtcNow.ToString('o')
            completed_utc = $null
        }
    }

    foreach ($r in @($script:Journal.records)) {
        if ($r.status -eq 'recycled' -and $r.verified) { $script:Done[$r.path.ToLowerInvariant()] = $r }
    }
} catch {
    $fi = [ordered]@{ path = $script:PlanFull; error = $_.Exception.Message; still_at_source = $false }
    $opts = @(
        [ordered]@{ key = 'replan'; label_zh = '重新计算归属并生成新计划'; risk_note_zh = '计划文件无法读取或与现场不符，需重新运行 ownership 与 plan。'; resume_hint = '重新运行 ownership 生成归属 JSON，再运行 plan 生成新的 mods_plan.json。' },
        [ordered]@{ key = 'abort_keep'; label_zh = '取消本次操作'; risk_note_zh = '保持现状，不移动任何文件。'; resume_hint = '不执行任何操作。' }
    )
    Exit-WithFailure 'recycle_precheck' 'precheck_failed' '回收计划初始化失败，本次没有移动任何文件。' $fi $opts 'replan'
}

# ---------------------------------------------------------------------------
# 全量预检：先检查完所有未完成动作，再删第一个文件
# ---------------------------------------------------------------------------
function Invoke-Precheck($a) {
    $path = [IO.Path]::GetFullPath([string]$a.path)
    if (-not [IO.Path]::IsPathRooted($path)) { return 'Path is not absolute.' }
    $cat = [string]$a.category
    $allowedRoot = $null
    if ($cat -eq 'tray') { $allowedRoot = $script:TrayRoot }
    elseif ($cat -eq 'mods') { $allowedRoot = $script:ModsRoot }
    elseif ($cat -eq 'test' -and (($script:Plan.PSObject.Properties.Name -contains 'schema') -and [string]$script:Plan.schema -eq 'recycle-probe/1')) { $allowedRoot = $null }
    else { return "Unknown action category: $cat" }

    if ($null -ne $allowedRoot) {
        if ([string]::IsNullOrEmpty($allowedRoot)) { return "Plan does not declare the approved $cat root." }
        if (-not (Test-PathInside $path $allowedRoot)) { return "Path is outside the approved $cat root." }
    }

    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return 'Source file not found.' }
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if ($item.PSIsContainer) { return 'Directories are not accepted by this file recycle helper.' }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return 'Reparse point refused.' }

    $expectedSize = [int64]$a.size
    if ($item.Length -ne $expectedSize) { return "Size changed: expected $expectedSize, got $($item.Length)" }
    $hash = Get-FileSha256 -Path $item.FullName
    if ($hash -ne ([string]$a.sha256).ToLowerInvariant()) { return 'SHA-256 differs from the approved plan.' }

    if ($script:IsFolderMode) {
        $bin = [IO.Path]::GetFullPath($SandboxRecycleBin)
        if (-not [IO.Path]::IsPathRooted($bin)) { return 'Sandbox recycle bin must be an absolute path.' }
        $binTrim = $bin.TrimEnd('\')
        if ($null -ne $script:ModsRoot -and ($binTrim.Equals($script:ModsRoot, [StringComparison]::OrdinalIgnoreCase) -or (Test-PathInside $bin $script:ModsRoot))) {
            return 'Sandbox recycle bin must not equal or be inside mods_root.'
        }
        if ($null -ne $script:TrayRoot -and ($binTrim.Equals($script:TrayRoot, [StringComparison]::OrdinalIgnoreCase) -or (Test-PathInside $bin $script:TrayRoot))) {
            return 'Sandbox recycle bin must not equal or be inside tray_root.'
        }
        if ($bin -match [regex]::Escape('$Recycle.Bin')) { return 'Sandbox recycle bin must not be a system $Recycle.Bin directory.' }
        if (-not (Test-Path -LiteralPath $bin -PathType Container)) {
            New-Item -ItemType Directory -Path $bin -Force | Out-Null
        }
    } else {
        $bin = Get-BinDirectory $item.FullName
        if (-not (Test-Path -LiteralPath $bin -PathType Container)) { return "Current user's recycle bin directory is unavailable: $bin" }
    }
    return $null
}

$precheckFailures = @()
foreach ($a in @($script:Actions)) {
    $path = [IO.Path]::GetFullPath([string]$a.path)
    if ($script:Done.ContainsKey($path.ToLowerInvariant())) { continue }
    $err = Invoke-Precheck $a
    if ($null -ne $err) { $precheckFailures += [pscustomobject]@{ path = $path; error = $err } }
}

if ($precheckFailures.Count -gt 0) {
    $script:Journal.status = 'precheck_failed'
    $script:Journal.updated_utc = [DateTime]::UtcNow.ToString('o')
    Write-JsonAtomic -Path $script:JournalFull -Object $script:Journal

    $first = $precheckFailures[0]
    $stillAtSource = Test-Path -LiteralPath $first.path
    $fi = [ordered]@{ path = $first.path; error = $first.error; still_at_source = $stillAtSource }
    $opts = @(
        [ordered]@{ key = 'replan'; label_zh = '重新计算归属并生成新计划'; risk_note_zh = '计划与现场不一致，需重新运行 ownership 与 plan 生成新计划后再回收。'; resume_hint = '重新运行 ownership 生成归属 JSON，再运行 plan 生成新的 mods_plan.json。' },
        [ordered]@{ key = 'abort_keep'; label_zh = '取消本次操作'; risk_note_zh = '保持现状，不移动任何文件。'; resume_hint = '不执行任何操作。' }
    )
    Exit-WithFailure 'recycle_precheck' 'precheck_failed' '回收前预检未通过，本次没有移动任何文件，请重新生成计划。' $fi $opts 'replan'
}

# ---------------------------------------------------------------------------
# 执行循环：真回收站提速 / 沙盒文件夹回收
# ---------------------------------------------------------------------------
$knownI = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
if (-not $script:IsFolderMode) {
    $seededBins = @{}
    foreach ($a in @($script:Actions)) {
        $path = [IO.Path]::GetFullPath([string]$a.path)
        if ($script:Done.ContainsKey($path.ToLowerInvariant())) { continue }
        $bin0 = Get-BinDirectory $path
        if (-not $seededBins.ContainsKey($bin0)) {
            $seededBins[$bin0] = $true
            foreach ($f in [IO.Directory]::EnumerateFiles($bin0, '$I*')) { [void]$knownI.Add([IO.Path]::GetFileName($f)) }
        }
    }
}

function Map-ErrorCode($_ex) {
    $ex = $_ex.Exception
    $msg = $ex.Message
    if ($msg -match 'Source path still exists') { return 'source_still_exists' }
    # Walk InnerException chain (method invocation wraps IOException in MethodInvocationException)
    $cur = $ex
    $depth = 0
    while ($null -ne $cur -and $depth -lt 6) {
        if ($cur -is [IO.FileNotFoundException] -or $cur -is [IO.DirectoryNotFoundException]) { return 'file_missing' }
        $cur = $cur.InnerException
        $depth++
    }
    $cur = $ex
    $depth = 0
    while ($null -ne $cur -and $depth -lt 6) {
        if ($cur -is [UnauthorizedAccessException] -or $cur -is [IO.IOException]) { return 'file_locked_or_access_denied' }
        $cur = $cur.InnerException
        $depth++
    }
    if ($msg -match 'payload missing|payload size mismatch|payload SHA-256|metadata size mismatch|metadata path mismatch') { return 'recycle_verify_failed' }
    if ($msg -match 'recycle entry|metadata entry|Recycle metadata') { return 'recycle_info_not_found' }
    if ($msg -match 'not found|missing') { return 'file_missing' }
    return 'recycle_execute_error'
}

foreach ($a in @($script:Actions)) {
    $path = [IO.Path]::GetFullPath([string]$a.path)
    if ($script:Done.ContainsKey($path.ToLowerInvariant())) { continue }

    $cat = [string]$a.category
    $expectedSize = [int64]$a.size
    $expectedSha = ([string]$a.sha256).ToLowerInvariant()
    $hashBefore = Get-FileSha256 -Path $path
    $rec = [ordered]@{
        id = [string]$a.name
        category = $cat
        path = $path
        expected_size = $expectedSize
        expected_sha256 = $expectedSha
        sha256_before = $hashBefore
        status = 'pending'
        verified = $false
        started_utc = [DateTime]::UtcNow.ToString('o')
    }

    try {
        if ($script:IsFolderMode) {
            $bin = [IO.Path]::GetFullPath($SandboxRecycleBin)
            $payloadDir = Join-Path $bin 'payload'
            $metaDir = Join-Path $bin 'meta'
            if (-not (Test-Path -LiteralPath $payloadDir)) { New-Item -ItemType Directory -Path $payloadDir -Force | Out-Null }
            if (-not (Test-Path -LiteralPath $metaDir)) { New-Item -ItemType Directory -Path $metaDir -Force | Out-Null }

            $ext = [IO.Path]::GetExtension($path)
            $guid = [Guid]::NewGuid().ToString('N')
            $payloadRel = 'payload\' + $guid + $ext
            $metaRel = 'meta\' + $guid + '.json'
            $payloadFull = Join-Path $bin $payloadRel
            $metaFull = Join-Path $bin $metaRel

            $metaObj = [ordered]@{ OriginalPath = $path; OriginalSize = $expectedSize; DeletedUtc = [DateTime]::UtcNow.ToString('o') }
            Write-JsonAtomic -Path $metaFull -Object $metaObj

            [IO.File]::Move($path, $payloadFull)

            if (Test-Path -LiteralPath $path) { throw 'Source path still exists after recycle request.' }
            if (-not (Test-Path -LiteralPath $payloadFull -PathType Leaf)) { throw "Recycle payload missing: $payloadRel" }
            $payloadItem = Get-Item -LiteralPath $payloadFull -Force
            if ($payloadItem.Length -ne $expectedSize) { throw 'Recycled payload size mismatch.' }

            $metaRead = [IO.File]::ReadAllText($metaFull, [Text.Encoding]::UTF8) | ConvertFrom-Json
            if ([string]$metaRead.OriginalPath -ne $path) { throw 'Recycle metadata path mismatch.' }
            if ([int64]$metaRead.OriginalSize -ne $expectedSize) { throw 'Recycled metadata size mismatch.' }

            $hashAfter = Get-FileSha256 -Path $payloadFull
            if ($hashAfter -ne $expectedSha) { throw 'Recycled payload SHA-256 mismatch.' }

            $rec.recycle_mode = 'folder'
            $rec.recycle_dir = $bin
            $rec.recycle_info = $metaRel
            $rec.recycle_payload = $payloadRel
            $rec.recycle_original_path = $path
            $rec.deleted_utc = [DateTime]::UtcNow.ToString('o')
            $rec.recycle_payload_size = $payloadItem.Length
            $rec.sha256_after = $hashAfter
            $rec.verified = $true
            $rec.status = 'recycled'
            $rec.completed_utc = [DateTime]::UtcNow.ToString('o')
        } else {
            $bin = Get-BinDirectory $path
            $rec.recycle_dir = $bin
            $rec.requested_utc = [DateTime]::UtcNow.ToString('o')

            [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
                $path,
                [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
                [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin,
                [Microsoft.VisualBasic.FileIO.UICancelOption]::ThrowException)

            $sw = [Diagnostics.Stopwatch]::StartNew()
            $matched = @()
            while ($true) {
                if (Test-Path -LiteralPath $path) { throw 'Source path still exists after recycle request.' }
                foreach ($f in [IO.Directory]::EnumerateFiles($bin, '$I*')) {
                    $fn = [IO.Path]::GetFileName($f)
                    if (-not $knownI.Contains($fn)) {
                        try {
                            $m = Read-RecycleInfo -InfoPath $f
                            if ($m.OriginalPath.Equals($path, [StringComparison]::OrdinalIgnoreCase)) {
                                $matched += [pscustomobject]@{ Info = $f; Meta = $m; Name = $fn }
                            }
                        } catch { continue }
                    }
                }
                if ($matched.Count -ge 1) { break }
                if ($sw.ElapsedMilliseconds -ge 500) { break }
                Start-Sleep -Milliseconds 10
            }

            if ($matched.Count -ne 1) { throw "Expected one new recycle entry for the source path, observed $($matched.Count)." }
            $match = $matched[0]
            $payloadName = '$R' + $match.Name.Substring(2)
            $payload = Join-Path $bin $payloadName
            if (-not (Test-Path -LiteralPath $payload -PathType Leaf)) { throw "Recycle payload missing: $payloadName" }

            $payloadItem = Get-Item -LiteralPath $payload -Force
            if ($payloadItem.Length -ne $expectedSize -or $match.Meta.OriginalSize -ne $expectedSize) { throw 'Recycled payload size mismatch.' }
            $hashAfter = Get-FileSha256 -Path $payload
            if ($hashAfter -ne $expectedSha) { throw 'Recycled payload SHA-256 mismatch.' }
            if ($match.Meta.OriginalPath -ne $path) { throw 'Recycle metadata path mismatch.' }

            [void]$knownI.Add($match.Name)
            $rec.recycle_info = $match.Name
            $rec.recycle_payload = $payloadName
            $rec.recycle_original_path = $match.Meta.OriginalPath
            $rec.deleted_utc = $match.Meta.DeletedUtc.ToString('o')
            $rec.recycle_payload_size = $payloadItem.Length
            $rec.sha256_after = $hashAfter
            $rec.verified = $true
            $rec.status = 'recycled'
            $rec.completed_utc = [DateTime]::UtcNow.ToString('o')
        }

        # 同 path 旧的非完成记录替换，不重复累加；已完成记录绝不删改
        $script:Journal.records = @($script:Journal.records | Where-Object { $_.path -ne $path })
        $script:Journal.records = @($script:Journal.records) + @([pscustomobject]$rec)
        $script:Journal.updated_utc = [DateTime]::UtcNow.ToString('o')
        Write-JsonAtomic -Path $script:JournalFull -Object $script:Journal
        $script:NewlyRecycled++
        Write-Output ("RECYCLED {0} -> {1} sha256={2}" -f $rec.id, $rec.recycle_payload, $rec.sha256_after)
    } catch {
        $errMsg = $_.Exception.Message
        $code = Map-ErrorCode $_

        $rec.status = 'failed'
        $rec.error = $errMsg
        $rec.failed_utc = [DateTime]::UtcNow.ToString('o')
        $script:Journal.records = @($script:Journal.records | Where-Object { $_.path -ne $path })
        $script:Journal.records = @($script:Journal.records) + @([pscustomobject]$rec)
        $script:Journal.status = 'stopped_on_failure'
        $script:Journal.updated_utc = [DateTime]::UtcNow.ToString('o')
        Write-JsonAtomic -Path $script:JournalFull -Object $script:Journal

        $stillAtSource = Test-Path -LiteralPath $path
        $verifiedCount = Get-VerifiedCount
        $verifyClass = $code -in @('recycle_verify_failed', 'recycle_info_not_found', 'source_still_exists')
        $lockClass = $code -in @('file_locked_or_access_denied', 'file_missing')

        $opts = @()
        if ($verifyClass) {
            $opts += [ordered]@{ key = 'abort_keep'; label_zh = '保持现状，不再执行操作'; risk_note_zh = '回收结果与计划核验不一致，先人工核查回收站与源目录现场，再决定下一步。'; resume_hint = '不自动继续；核查完成后如需回滚可运行 restore_recycled.ps1 -JournalPath <journal路径>。' }
            if ($verifiedCount -gt 0) {
                $opts += [ordered]@{ key = 'rollback'; label_zh = '还原本批已验证文件'; risk_note_zh = '将已完成回收的文件移回原路径。'; resume_hint = "运行 restore_recycled.ps1 -JournalPath $script:JournalFull" }
            }
            $opts += [ordered]@{ key = 'resume'; label_zh = '人工核查后续跑'; risk_note_zh = '须先人工确认现场无残留、无冲突后再继续，否则可能造成文件丢失。'; resume_hint = "确认现场后，用相同 -PlanPath $script:PlanFull 和 -JournalPath $script:JournalFull 重新运行回收脚本续跑。" }
            $recommended = 'abort_keep'
        } elseif ($lockClass -and $stillAtSource) {
            $opts += [ordered]@{ key = 'resume'; label_zh = '解除占用后续跑'; risk_note_zh = '请确认游戏已关闭、文件未被其它程序占用。'; resume_hint = "确认游戏已关闭/占用解除后，用相同 -PlanPath $script:PlanFull 和 -JournalPath $script:JournalFull 重新运行回收脚本续跑。" }
            $opts += [ordered]@{ key = 'abort_keep'; label_zh = '取消本次操作'; risk_note_zh = '保持现状，不移动任何文件。'; resume_hint = '不执行任何操作。' }
            if ($verifiedCount -gt 0) {
                $opts += [ordered]@{ key = 'rollback'; label_zh = '还原本批已验证文件'; risk_note_zh = '将已完成回收的文件移回原路径。'; resume_hint = "运行 restore_recycled.ps1 -JournalPath $script:JournalFull" }
            }
            $recommended = 'resume'
        } else {
            $opts += [ordered]@{ key = 'abort_keep'; label_zh = '保持现状，不再执行操作'; risk_note_zh = '现场状态不明，先人工核查源目录与回收站。'; resume_hint = '不自动继续；核查完成后再决定。' }
            if ($verifiedCount -gt 0) {
                $opts += [ordered]@{ key = 'rollback'; label_zh = '还原本批已验证文件'; risk_note_zh = '将已完成回收的文件移回原路径。'; resume_hint = "运行 restore_recycled.ps1 -JournalPath $script:JournalFull" }
            }
            $recommended = 'abort_keep'
        }

        $summaryZh = switch ($code) {
            'file_missing' { '源文件在回收前已不存在，计划可能已过期。' }
            'hash_mismatch' { '文件哈希与计划不一致，已停止回收。' }
            'file_locked_or_access_denied' { '文件被占用或拒绝访问，已停止回收。' }
            'source_still_exists' { '回收后源文件仍然存在，核验未通过，已停止。' }
            'recycle_info_not_found' { '未找到唯一的回收站元数据记录，核验未通过，已停止。' }
            'recycle_verify_failed' { '回收站载荷核验未通过（大小或哈希不一致），已停止。' }
            default { '回收执行过程中发生异常，已停止。' }
        }

        $fi = [ordered]@{ path = $path; error = $errMsg; still_at_source = $stillAtSource }
        Exit-WithFailure 'recycle_execute' $code $summaryZh $fi $opts $recommended
    }
}

# ---------------------------------------------------------------------------
# 全部完成：更新 run.json、自动保留清理
# ---------------------------------------------------------------------------
$verifiedCount = Get-VerifiedCount
if ($verifiedCount -eq @($script:Actions).Count) {
    $script:Journal.status = 'completed'
    $script:Journal.completed_utc = [DateTime]::UtcNow.ToString('o')
    Write-JsonAtomic -Path $script:JournalFull -Object $script:Journal
}

$runResultObj = [ordered]@{
    ok = $true
    status = 'completed'
    completed_count = $verifiedCount
    newly_recycled = $script:NewlyRecycled
    total_count = @($script:Actions).Count
    journal_path = $script:JournalFull
    plan_path = $script:PlanFull
    pruned_runs = $null
    prune_warning = $null
}

$runJsonPath = Join-Path $script:JournalDir 'run.json'
$runJsonLegal = $false
$runUpdateWarning = $null
if (Test-Path -LiteralPath $runJsonPath) {
    try {
        $runMeta = [IO.File]::ReadAllText($runJsonPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($runMeta.PSObject.Properties.Name -contains 'managed_by' -and [string]$runMeta.managed_by -eq 's4ti-character-mods') {
            $runJsonLegal = $true
            $runMeta | Add-Member -NotePropertyName status -NotePropertyValue 'completed' -Force
            $runMeta | Add-Member -NotePropertyName completed_at -NotePropertyValue ([DateTime]::UtcNow.ToString('o')) -Force
            $runMeta | Add-Member -NotePropertyName journal_path -NotePropertyValue $script:JournalFull -Force
            Write-JsonAtomic -Path $runJsonPath -Object $runMeta
        }
    } catch {
        $runUpdateWarning = $_.Exception.Message
    }
}

if ($RetentionWindow -gt 0 -and $runJsonLegal) {
    try {
        $runRoot = Split-Path -Parent $script:JournalDir
        $pruneScript = Join-Path $PSScriptRoot 'prune_runs.ps1'
        $ps51 = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $pruneScript, '-RunRoot', $runRoot, '-Window', [string]$RetentionWindow)
        if ($script:IsFolderMode) { $argList += @('-SandboxRecycleBin', $SandboxRecycleBin) }
        $pruneOut = & $ps51 @argList
        if ($LASTEXITCODE -ne 0) { throw "prune_runs.ps1 exited with code $LASTEXITCODE" }
        $pruneText = ($pruneOut -join "`n")
        $pruneObj = $pruneText | ConvertFrom-Json
        $runResultObj.pruned_runs = $pruneObj
    } catch {
        $runResultObj.prune_warning = $_.Exception.Message
    }
}
if ($null -ne $runUpdateWarning) { $runResultObj.prune_warning = $runUpdateWarning }

Save-RunResult (Join-Path $script:JournalDir 'run_result.json') $runResultObj
Write-Output ("JOURNAL {0} status={1} verified={2}/{3}" -f $script:JournalFull, $script:Journal.status, (Get-VerifiedCount), @($script:Actions).Count)
Write-Output ("RESULT_JSON {0}" -f (Join-Path $script:JournalDir 'run_result.json'))
exit 0
