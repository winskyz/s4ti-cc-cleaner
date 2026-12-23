[CmdletBinding()]
param(
    [string]$SkillDir = 'E:\M4测试\s4ti-skill-opt\skill',
    [string]$BaselineSkillDir = 'E:\M4测试\s4ti-skill-opt\baseline-skill',
    [string]$EvidenceDir = 'E:\M4测试\s4ti-skill-opt\evidence\verify-skill',
    [string]$WorkRoot = 'E:\M4测试\s4ti-skill-opt\test-work\verify-skill-run',
    [ValidateSet('all', 'ownership', 'plan', 'recycle-restore', 'sandbox-real', 'retention')]
    [string]$Scenario = 'all',
    [switch]$LiveRecycleBinSmoke,
    [string]$ModsRoot,
    [string]$TrayRoot
)

# ---------------------------------------------------------------------------
# verify-s4ti-character-mods harness
# Drives the real s4ti-character-mods CLI through Windows PowerShell 5.1 child
# processes. Never dot-sources backend/helper internals. All hashes are computed
# with pure .NET SHA-256 (the built-in file-hash cmdlet is intentionally not
# used: the child PSModulePath can be polluted by the host pwsh modules, which
# breaks built-in module resolution).
# ---------------------------------------------------------------------------

$ErrorActionPreference = 'Stop'

# Clean PSModulePath so every spawned PS 5.1 child sees only built-in modules.
$cleanModulePath = 'C:\Program Files\WindowsPowerShell\Modules;C:\Windows\system32\WindowsPowerShell\v1.0\Modules'
$env:PSModulePath = $cleanModulePath

$Pwsh51 = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$script:CmdIndex = 0
$script:CommandRecords = New-Object System.Collections.ArrayList
$script:StartedPids = New-Object System.Collections.Generic.List[int]
$script:CompletedJournals = New-Object System.Collections.Generic.List[string]
$script:ScenarioResults = New-Object System.Collections.ArrayList

$RunId = (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + $PID
$EvidenceRunDir = Join-Path $EvidenceDir $RunId
$CommandDir = Join-Path $EvidenceRunDir 'commands'
$SnapshotDir = Join-Path $EvidenceRunDir 'snapshots'
$WorkDir = Join-Path $WorkRoot $RunId
$SandboxRoot = Join-Path $WorkDir 'sandbox'
$SandboxMods = Join-Path $SandboxRoot 'Mods'
$SandboxTray = Join-Path $SandboxRoot 'Tray'
$SandboxBin = Join-Path $SandboxRoot 'RecycleBin'

New-Item -ItemType Directory -Force -Path $EvidenceRunDir, $CommandDir, $SnapshotDir, $WorkDir, $SandboxMods, $SandboxTray, $SandboxBin | Out-Null

$BackendScript = Join-Path $SkillDir 'scripts\s4ti-backend.ps1'
$RecycleScript = Join-Path $SkillDir 'scripts\recycle_files.ps1'
$RestoreScript = Join-Path $SkillDir 'scripts\restore_recycled.ps1'
$PruneScript = Join-Path $SkillDir 'scripts\prune_runs.ps1'

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------

function Write-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Object)
    $json = $Object | ConvertTo-Json -Depth 20
    [IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-JsonFileSafe {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-FileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::OpenRead($Path)
        try {
            $hash = $sha.ComputeHash($fs)
        } finally {
            $fs.Dispose()
        }
        return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-DirSnapshot {
    param([string]$Root)
    $list = New-Object System.Collections.ArrayList
    if ($Root -and (Test-Path -LiteralPath $Root)) {
        Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $rel = $_.FullName.Substring($Root.Length).TrimStart('\', '/')
            [void]$list.Add([pscustomobject]@{ rel = $rel; size = [long]$_.Length; sha256 = (Get-FileSha256 $_.FullName) })
        }
    }
    return ,$list
}

function Get-LibrarySnapshot {
    param([string]$ModsDir, [string]$TrayDir)
    $list = New-Object System.Collections.ArrayList
    foreach ($pair in @(@($ModsDir, 'Mods'), @($TrayDir, 'Tray'))) {
        $root = [string]$pair[0]
        $label = [string]$pair[1]
        if ($root -and (Test-Path -LiteralPath $root)) {
            Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
                $rel = $label + '\' + $_.FullName.Substring($root.Length).TrimStart('\', '/')
                [void]$list.Add([pscustomobject]@{ rel = $rel; size = [long]$_.Length; sha256 = (Get-FileSha256 $_.FullName) })
            }
        }
    }
    return ,$list
}

function Compare-Snapshot {
    param($Before, $After)
    $b = @{}
    foreach ($x in $Before) { $b[$x.rel] = $x }
    $a = @{}
    foreach ($x in $After) { $a[$x.rel] = $x }
    $missing = @($b.Keys | Where-Object { -not $a.ContainsKey($_) } | Sort-Object)
    $added = @($a.Keys | Where-Object { -not $b.ContainsKey($_) } | Sort-Object)
    $changed = @()
    foreach ($k in ($b.Keys | Sort-Object)) {
        if ($a.ContainsKey($k)) {
            if ($a[$k].sha256 -ne $b[$k].sha256 -or [long]$a[$k].size -ne [long]$b[$k].size) {
                $changed += $k
            }
        }
    }
    $diffCount = $missing.Count + $added.Count + $changed.Count
    return [pscustomobject]@{
        before_count = @($Before).Count
        after_count = @($After).Count
        missing = $missing
        added = $added
        changed = $changed
        diff_count = $diffCount
        consistent = ($diffCount -eq 0)
    }
}

function Get-RealBinSnapshot {
    $names = New-Object System.Collections.Generic.HashSet[string]
    $base = Join-Path $env:SystemDrive '\$Recycle.Bin'
    if (Test-Path -LiteralPath $base) {
        Get-ChildItem -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like '$I*' } |
            ForEach-Object { [void]$names.Add($_.FullName) }
    }
    return ,$names
}

function Invoke-ScriptFile {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [string]$Label = 'script'
    )
    $script:CmdIndex++
    $stdoutPath = Join-Path $CommandDir ("{0:D3}-stdout.txt" -f $script:CmdIndex)
    $stderrPath = Join-Path $CommandDir ("{0:D3}-stderr.txt" -f $script:CmdIndex)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('$ProgressPreference = ''SilentlyContinue''')
    [void]$sb.AppendLine('[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)')
    [void]$sb.AppendLine('$OutputEncoding = New-Object System.Text.UTF8Encoding($false)')
    $scriptAndArgs = @($ScriptPath) + @($Arguments)
    $quoted = @($scriptAndArgs | ForEach-Object { $s = [string]$_; if ($s -match '^--?[A-Za-z][A-Za-z0-9-]*$') { $s } else { "'" + $s.Replace("'", "''") + "'" } }) -join ' '
    [void]$sb.AppendLine("try { & $quoted; ``$code = if (``$null -ne ``$LASTEXITCODE) { [int]``$LASTEXITCODE } else { 0 } } catch { [Console]::Error.WriteLine(``$_.Exception.ToString()); ``$code = 1 }")
    [void]$sb.AppendLine('exit $code')
    $encCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($sb.ToString()))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Pwsh51
    $psi.Arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encCommand"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables['PSModulePath'] = $cleanModulePath
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $procId = 0
    $startedUtc = (Get-Date).ToUniversalTime().ToString('o')
    try {
        [void]$proc.Start()
        $procId = $proc.Id
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $outTask.Wait()
        $errTask.Wait()
        $exitCode = [int]$proc.ExitCode
        $stdout = $outTask.Result
        $stderr = $errTask.Result
    } finally {
        $proc.Dispose()
    }
    [IO.File]::WriteAllText($stdoutPath, [string]$stdout, (New-Object System.Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($stderrPath, [string]$stderr, (New-Object System.Text.UTF8Encoding($false)))

    # Backend JSON is read from the --out file (stdout can be 80-column wrapped).
    $outPath = $null
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        if ($Arguments[$i] -eq '--out' -and $i + 1 -lt $Arguments.Count) { $outPath = $Arguments[$i + 1] }
    }
    $json = Read-JsonFileSafe $outPath
    if ($null -eq $json -and $stdout) {
        try { $json = $stdout | ConvertFrom-Json } catch { $json = $null }
    }
    # Helper scripts: read the落盘 run_result.json named by the RESULT_JSON line.
    $resultPath = Get-ResultJsonPath -Stdout $stdout
    $resultJson = Read-JsonFileSafe $resultPath

    $record = [pscustomobject]@{
        label = $Label
        script = $ScriptPath
        arguments = $Arguments
        exit_code = [int]$exitCode
        pid = [int]$procId
        stdout_file = $stdoutPath
        stderr_file = $stderrPath
        out_json = $outPath
        result_json = $resultPath
        started_utc = $startedUtc
    }
    $script:StartedPids.Add([int]$procId)
    [void]$script:CommandRecords.Add($record)
    return [pscustomobject]@{ ExitCode = [int]$exitCode; Stdout = $stdout; Stderr = $stderr; Json = $json; ResultJson = $resultJson; ResultPath = $resultPath; Record = $record }
}

function Invoke-Backend {
    param([Parameter(Mandatory = $true)][string[]]$Arguments, [string]$Label = 'backend')
    Invoke-ScriptFile -ScriptPath $BackendScript -Arguments $Arguments -Label $Label
}

function Invoke-Recycler {
    param([Parameter(Mandatory = $true)][string[]]$Arguments, [string]$Label = 'recycle')
    Invoke-ScriptFile -ScriptPath $RecycleScript -Arguments $Arguments -Label $Label
}

function Invoke-Restorer {
    param([Parameter(Mandatory = $true)][string[]]$Arguments, [string]$Label = 'restore')
    Invoke-ScriptFile -ScriptPath $RestoreScript -Arguments $Arguments -Label $Label
}

function Invoke-Pruner {
    param([Parameter(Mandatory = $true)][string[]]$Arguments, [string]$Label = 'prune')
    Invoke-ScriptFile -ScriptPath $PruneScript -Arguments $Arguments -Label $Label
}

function Get-ResultJsonPath {
    param([string]$Stdout)
    if (-not $Stdout) { return $null }
    foreach ($line in ($Stdout -split "`r?`n")) {
        if ($line -match '^RESULT_JSON\s+(.+)$') { return $Matches[1].Trim() }
    }
    return $null
}

function Resolve-GameRoots {
    # Script scope assignment is required so values persist beyond this function.
    $candidateParents = @()
    $regPersonal = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -Name Personal -ErrorAction SilentlyContinue).Personal
    if ($regPersonal) { $candidateParents += [Environment]::ExpandEnvironmentVariables($regPersonal) }
    $candidates = @([Environment]::GetFolderPath('MyDocuments'), $regPersonal, $env:OneDrive, $env:OneDriveConsumer) | Where-Object { $_ } | Select-Object -Unique
    foreach ($c in $candidates) {
        if ($c -and -not ($candidateParents -contains $c)) { $candidateParents += $c }
    }
    if (-not $script:ModsRoot) {
        foreach ($c in $candidateParents) {
            foreach ($rel in @('Electronic Arts\The Sims 4\Mods', 'Documents\Electronic Arts\The Sims 4\Mods')) {
                $p = Join-Path $c $rel
                if (Test-Path -LiteralPath $p) { $script:ModsRoot = [IO.Path]::GetFullPath($p); break }
            }
            if ($script:ModsRoot) { break }
        }
    }
    if (-not $script:TrayRoot) {
        foreach ($c in $candidateParents) {
            foreach ($rel in @('Electronic Arts\The Sims 4\Tray', 'Documents\Electronic Arts\The Sims 4\Tray')) {
                $p = Join-Path $c $rel
                if (Test-Path -LiteralPath $p) { $script:TrayRoot = [IO.Path]::GetFullPath($p); break }
            }
            if ($script:TrayRoot) { break }
        }
    }
    # Fallback: ask the backend itself (authoritative root discovery) via list-tray.
    if (-not $script:ModsRoot -or -not $script:TrayRoot) {
        $ltOut = Join-Path $WorkDir ('resolve-roots-list-tray.json')
        $lt = Invoke-Backend -Arguments @('list-tray', '--out', $ltOut) -Label 'resolve-roots'
        $j = $lt.Json
        if ($null -eq $j) { $j = Read-JsonFileSafe $ltOut }
        if ($null -ne $j) {
            if (-not $script:ModsRoot -and $j.mods_root) { $script:ModsRoot = [string]$j.mods_root }
            if (-not $script:TrayRoot -and $j.tray_root) { $script:TrayRoot = [string]$j.tray_root }
        }
    }
}

function Get-ClassPaths {
    param($Json)
    $sets = @{}
    foreach ($field in @('exclusive_to_target_group', 'shared', 'dependency_only', 'manual_retained')) {
        $sets[$field] = @(@($Json.$field) | ForEach-Object { $_.name } | Sort-Object)
    }
    return $sets
}

function Compare-Classification {
    param($A, $B)
    $sa = Get-ClassPaths $A
    $sb = Get-ClassPaths $B
    $diff = 0
    foreach ($k in $sa.Keys) {
        $x = @($sa[$k])
        $y = @($sb[$k])
        if ($x.Count -ne $y.Count) { $diff += [Math]::Abs($x.Count - $y.Count); continue }
        for ($i = 0; $i -lt $x.Count; $i++) {
            if ($x[$i] -ne $y[$i]) { $diff++ }
        }
    }
    return $diff
}

function Copy-TrayFiles {
    param($Target, [string]$RealTrayRoot, [string]$SandboxTrayRoot)
    $copied = New-Object System.Collections.Generic.List[string]
    if (-not $Target.source) { return ,$copied }
    $src = $Target.source
    if (-not (Test-Path -LiteralPath $src)) { return ,$copied }
    $dir = Split-Path $src -Parent
    $leaf = Split-Path $src -Leaf
    $id16 = $null
    if ($leaf -match '!(0x[0-9A-Fa-f]{16})\.') {
        $id16 = $Matches[1].ToLowerInvariant()
    } else {
        $id16 = '0x{0:x16}' -f [uint64]$Target.id
    }
    Get-ChildItem -LiteralPath $dir -File -Force | Where-Object { $_.Name -like "*!$id16.*" } | ForEach-Object {
        $dest = Join-Path $SandboxTrayRoot $_.Name
        Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
        [void]$copied.Add($dest)
    }
    if (-not $copied.Contains($src)) {
        Copy-Item -LiteralPath $src -Destination (Join-Path $SandboxTrayRoot $leaf) -Force
        [void]$copied.Add((Join-Path $SandboxTrayRoot $leaf))
    }
    return ,$copied
}

function New-AmbiguousTrayFixture {
    param($SourceItem, [string]$TempTrayRoot)
    if (-not $SourceItem.source) { return $null }
    if (-not (Test-Path -LiteralPath $SourceItem.source)) { return $null }
    $srcDir = Split-Path $SourceItem.source -Parent
    $leaf = Split-Path $SourceItem.source -Leaf
    $origId16 = $null
    if ($leaf -match '!(0x[0-9A-Fa-f]{16})\.') { $origId16 = $Matches[1].ToLowerInvariant() }
    if (-not $origId16) { $origId16 = ('0x{0:x16}' -f [uint64]$SourceItem.id) }
    $g = [guid]::NewGuid().ToString('N')
    $newA = '0x' + $g.Substring(0, 16)
    $newB = '0x' + $g.Substring(16, 16)
    Get-ChildItem -LiteralPath $srcDir -File -Force | Where-Object { $_.Name -like "*!$origId16.*" } | ForEach-Object {
        $fLeaf = $_.Name
        if ($fLeaf -match '^(?<prefix>.*!)0x[0-9a-fA-F]{16}(?<ext>\..*)$') {
            $prefix = $Matches['prefix']
            $ext = $Matches['ext']
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $TempTrayRoot ($prefix + $newA + $ext)) -Force
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $TempTrayRoot ($prefix + $newB + $ext)) -Force
        }
    }
    return [pscustomobject]@{ Name = [string]$SourceItem.name; TrayRoot = $TempTrayRoot }
}

function Copy-PackageSet {
    param([string[]]$PackageNames, [string]$RealModsRoot, [string]$SandboxModsRoot)
    $copied = New-Object System.Collections.Generic.List[string]
    foreach ($p in $PackageNames) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            $dest = Join-Path $SandboxModsRoot (Split-Path $p -Leaf)
            Copy-Item -LiteralPath $p -Destination $dest -Force
            [void]$copied.Add($dest)
        }
    }
    return ,$copied
}

function Select-FixtureCandidate {
    param($Items, [long]$MaxBytes = 300MB, [int]$MaxCandidates = 1)
    $chosen = New-Object System.Collections.ArrayList
    foreach ($it in $Items) {
        if ($chosen.Count -ge $MaxCandidates) { break }
        $ownOut = Join-Path $SnapshotDir ("ownership-cand-{0}.json" -f $it.id)
        $own = Invoke-Backend -Arguments @('ownership', '--target', [string]$it.id, '--engine', 'fast', '--json', '--out', $ownOut) -Label "ownership-cand-$($it.id)"
        if ($own.ExitCode -ne 0 -or -not $own.Json.ok) {
            if ($own.Json.code -eq 'unexpected_error') { throw "Backend unexpected_error on candidate $($it.id): $($own.Json.error)" }
            continue
        }
        $excl = @($own.Json.exclusive_to_target_group)
        if ($excl.Count -eq 0) { continue }
        $size = 0L
        $missing = $false
        foreach ($pkg in $excl) {
            if (Test-Path -LiteralPath $pkg.name) { $size += (Get-Item -LiteralPath $pkg.name).Length } else { $missing = $true; break }
        }
        if ($missing -or $size -ge $MaxBytes) { continue }
        [void]$chosen.Add([pscustomobject]@{
            Item = $it
            Ownership = $own.Json
            Exclusive = $excl
            Shared = @($own.Json.shared)
            ExclusiveBytes = $size
        })
    }
    return ,$chosen
}

function New-FakePackage {
    param([string]$Dir, [string]$Name, [int]$Size = 1024)
    $path = Join-Path $Dir $Name
    $bytes = New-Object byte[] $Size
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    [IO.File]::WriteAllBytes($path, $bytes)
    return $path
}

function New-ScaffoldPlan {
    param(
        [string]$PlanPath,
        [string]$ModsRoot,
        [string]$TrayRoot,
        $TargetItems,
        [string[]]$ModFiles,
        [string[]]$TrayFiles
    )
    $actions = New-Object System.Collections.ArrayList
    foreach ($f in $ModFiles) {
        if ($f -and (Test-Path -LiteralPath $f)) {
            $item = Get-Item -LiteralPath $f
            [void]$actions.Add([pscustomobject]@{ name = $item.Name; category = 'mods'; path = $item.FullName; size = [long]$item.Length; sha256 = (Get-FileSha256 $f) })
        }
    }
    foreach ($f in $TrayFiles) {
        if ($f -and (Test-Path -LiteralPath $f)) {
            $item = Get-Item -LiteralPath $f
            [void]$actions.Add([pscustomobject]@{ name = $item.Name; category = 'tray'; path = $item.FullName; size = [long]$item.Length; sha256 = (Get-FileSha256 $f) })
        }
    }
    $modActions = @($actions | Where-Object { $_.category -eq 'mods' })
    $trayActions = @($actions | Where-Object { $_.category -eq 'tray' })
    $plan = [pscustomobject]@{
        schema = 's4ti-backend-cleanup-plan/1'
        created_at = (Get-Date).ToUniversalTime().ToString('o')
        targets = $TargetItems
        environment = @{ mods_root = $ModsRoot; tray_root = $TrayRoot }
        actions = @{ tray = $trayActions; mods = $modActions }
        manual_retained = @()
        dependency_only = @()
        note = 'verification scaffold plan'
    }
    Write-JsonFile $PlanPath $plan
    return $plan
}

function Add-ScenarioResult {
    param([string]$Scenario, [bool]$Ok, [string]$Reason, $Extra)
    [void]$script:ScenarioResults.Add([pscustomobject]@{ scenario = $Scenario; ok = $Ok; reason = $Reason; extra = $Extra })
}

# ---------------------------------------------------------------------------
# Scenario: ownership selectors and fast/legacy engines
# ---------------------------------------------------------------------------

function Invoke-ScenarioOwnership {
    $blocked = @()
    try {
        $list = Invoke-Backend -Arguments @('list-tray', '--json', '--out', (Join-Path $EvidenceRunDir 'tray-real.json')) -Label 'list-tray-real'
        if ($list.ExitCode -ne 0 -or -not $list.Json.ok) { throw "list-tray failed: exit=$($list.ExitCode) code=$($list.Json.code)" }
        $items = @($list.Json.items)
        $opened = @($items | Where-Object { ($_.state -ne 'OPEN_FAILED' -and [string]$_.state -like '*LoadSuccess*') })
        if ($opened.Count -eq 0) { throw 'real library has no OPENED tray items' }
        $target = $opened[0]

        $fast = Invoke-Backend -Arguments @('ownership', '--target', [string]$target.id, '--engine', 'fast', '--json', '--out', (Join-Path $EvidenceRunDir 'ownership-fast.json')) -Label 'ownership-fast'
        if ($fast.ExitCode -ne 0 -or -not $fast.Json.ok) { throw "ownership fast failed: exit=$($fast.ExitCode) code=$($fast.Json.code)" }
        if ([string]$fast.Json.engine -ne 'fast') { throw "engine field not fast: $($fast.Json.engine)" }
        if ($null -eq $fast.Json.elapsed_ms) { throw 'elapsed_ms missing' }
        foreach ($t in @($fast.Json.targets)) {
            if (-not $t.source) { throw 'targets[].source missing' }
        }

        $legacy = Invoke-Backend -Arguments @('ownership', '--target', [string]$target.id, '--engine', 'legacy', '--json', '--out', (Join-Path $EvidenceRunDir 'ownership-legacy.json')) -Label 'ownership-legacy'
        if ($legacy.ExitCode -ne 0 -or -not $legacy.Json.ok) { throw "ownership legacy failed: exit=$($legacy.ExitCode)" }
        $classDiff = Compare-Classification $fast.Json $legacy.Json
        if ($classDiff -ne 0) { throw "fast/legacy classification diff=$classDiff" }

        $showExact = Invoke-Backend -Arguments @('show', '--name', [string]$target.name, '--json', '--out', (Join-Path $EvidenceRunDir 'show-exact.json')) -Label 'show-exact'
        if ($showExact.ExitCode -ne 0 -or -not $showExact.Json.ok) { throw "show exact name failed: exit=$($showExact.ExitCode)" }
        $lowerName = [string]$target.name
        $showLower = Invoke-Backend -Arguments @('show', '--name', $lowerName.ToLowerInvariant(), '--json', '--out', (Join-Path $EvidenceRunDir 'show-lower.json')) -Label 'show-lower'
        if ($showLower.ExitCode -ne 0 -or -not $showLower.Json.ok) { throw 'case-insensitive lower name did not resolve' }
        if ([string]$showLower.Json.tray.id -ne [string]$showExact.Json.tray.id) { throw 'case-insensitive match resolved to a different id' }

        $missName = 'zzz-no-such-name-' + [guid]::NewGuid().ToString('N')
        $miss = Invoke-Backend -Arguments @('show', '--name', $missName, '--json', '--out', (Join-Path $EvidenceRunDir 'show-miss.json')) -Label 'show-miss'
        if ($miss.ExitCode -ne 1 -or [string]$miss.Json.code -ne 'no_tray_match') { throw "expected no_tray_match, got exit=$($miss.ExitCode) code=$($miss.Json.code)" }
        $missKeys = @($miss.Json.options | ForEach-Object { $_.key })
        foreach ($k in @('select_other_target', 'abort_keep')) {
            if ($missKeys -notcontains $k) { throw "no_tray_match options missing $k" }
        }

        # Harness-built ambiguous fixture: two copies of one ASCII-name character's
        # Tray files under different instance ids, keeping the same Metadata.Name.
        $ascii = $opened | Where-Object { [string]$_.name -match '^[\x20-\x7E]+$' } | Select-Object -First 1
        if ($null -eq $ascii) { throw 'no pure-ASCII name tray item available for ambiguous fixture' }
        $ambTray = Join-Path $WorkDir 'ambiguous-tray'
        New-Item -ItemType Directory -Force -Path $ambTray | Out-Null
        $ambFixture = New-AmbiguousTrayFixture -SourceItem $ascii -TempTrayRoot $ambTray
        if ($null -eq $ambFixture) { throw 'could not build ambiguous tray fixture' }
        try {
            $amb = Invoke-Backend -Arguments @('ownership', '--target', $ambFixture.Name, '--engine', 'fast', '--tray-root', $ambTray, '--json', '--out', (Join-Path $EvidenceRunDir 'ownership-ambiguous.json')) -Label 'ownership-ambiguous'
            if ($amb.ExitCode -ne 1 -or [string]$amb.Json.code -ne 'ambiguous_selector') { throw "expected ambiguous_selector, got exit=$($amb.ExitCode) code=$($amb.Json.code)" }
            if (@($amb.Json.candidates).Count -lt 2) { throw 'ambiguous candidates less than 2' }
            $ambKeys = @($amb.Json.options | ForEach-Object { $_.key })
            foreach ($k in @('select_candidate', 'select_group', 'abort_keep')) {
                if ($ambKeys -notcontains $k) { throw "ambiguous options missing $k" }
            }
            if ([string]$amb.Json.recommended_option -ne 'abort_keep') { throw 'ambiguous recommended_option not abort_keep' }
        } finally {
            if (Test-Path -LiteralPath $ambTray) { Remove-Item -LiteralPath $ambTray -Recurse -Force }
        }

        if ($opened.Count -ge 2) {
            $grp = Invoke-Backend -Arguments @('ownership', '--target', [string]$opened[0].id, '--target', [string]$opened[1].id, '--engine', 'fast', '--json', '--out', (Join-Path $EvidenceRunDir 'ownership-group.json')) -Label 'ownership-group'
            if ($grp.ExitCode -ne 0 -or -not $grp.Json.ok) { throw "group ownership failed: exit=$($grp.ExitCode)" }
            if ([int]$grp.Json.target_count -ne 2) { throw "group target_count=$($grp.Json.target_count), expected 2" }
            $grpLegacy = Invoke-Backend -Arguments @('ownership', '--target', [string]$opened[0].id, '--target', [string]$opened[1].id, '--engine', 'legacy', '--json', '--out', (Join-Path $EvidenceRunDir 'ownership-group-legacy.json')) -Label 'ownership-group-legacy'
            if ($grpLegacy.ExitCode -ne 0 -or -not $grpLegacy.Json.ok) { throw 'group legacy ownership failed' }
            $grpDiff = Compare-Classification $grp.Json $grpLegacy.Json
            if ($grpDiff -ne 0) { throw "group fast/legacy diff=$grpDiff" }
        }

        Add-ScenarioResult -Scenario 'ownership' -Ok $true -Reason ($blocked -join '; ') -Extra @{ blocked = $blocked }
    } catch {
        Add-ScenarioResult -Scenario 'ownership' -Ok $false -Reason $_.Exception.Message -Extra @{ blocked = $blocked }
    }
}

# ---------------------------------------------------------------------------
# Scenario: plan merging of Tray files and exclusive mods
# ---------------------------------------------------------------------------

function Invoke-ScenarioPlan {
    $blocked = @()
    try {
        if (-not (Test-Path -LiteralPath $BackendScript)) { throw "backend script not found: $BackendScript" }
        Resolve-GameRoots
        if (-not $ModsRoot -or -not (Test-Path -LiteralPath $ModsRoot)) { throw 'real Mods root not resolved' }
        if (-not $TrayRoot -or -not (Test-Path -LiteralPath $TrayRoot)) { throw 'real Tray root not resolved' }

        $list = Invoke-Backend -Arguments @('list-tray', '--json', '--out', (Join-Path $EvidenceRunDir 'plan-tray-real.json')) -Label 'plan-list-tray'
        if ($list.ExitCode -ne 0 -or -not $list.Json.ok) { throw 'plan list-tray failed' }
        $items = @($list.Json.items | Where-Object { ($_.state -ne 'OPEN_FAILED' -and [string]$_.state -like '*LoadSuccess*') })
        if ($items.Count -eq 0) { throw 'no OPENED tray items for plan fixture' }

        $candidates = Select-FixtureCandidate -Items $items
        if ($candidates.Count -eq 0) { throw 'no candidate character with non-empty exclusive set under 300 MB for plan fixture' }
        $pick = $candidates[0]

        $planSandboxMods = Join-Path $WorkDir 'plan-sandbox\Mods'
        $planSandboxTray = Join-Path $WorkDir 'plan-sandbox\Tray'
        New-Item -ItemType Directory -Force -Path $planSandboxMods, $planSandboxTray | Out-Null
        $trayCopied = Copy-TrayFiles -Target $pick.Item -RealTrayRoot $TrayRoot -SandboxTrayRoot $planSandboxTray
        $exclNames = @($pick.Exclusive | ForEach-Object { $_.name })
        $modCopied = Copy-PackageSet -PackageNames $exclNames -RealModsRoot $ModsRoot -SandboxModsRoot $planSandboxMods
        $sharedNames = @($pick.Shared | Select-Object -First 3 | ForEach-Object { $_.name })
        Copy-PackageSet -PackageNames $sharedNames -RealModsRoot $ModsRoot -SandboxModsRoot $planSandboxMods | Out-Null

        $ownOut = Join-Path $EvidenceRunDir 'plan-ownership.json'
        $own = Invoke-Backend -Arguments @('ownership', '--target', [string]$pick.Item.id, '--engine', 'fast', '--mods-root', $planSandboxMods, '--tray-root', $planSandboxTray, '--json', '--out', $ownOut) -Label 'plan-ownership'
        if ($own.ExitCode -ne 0 -or -not $own.Json.ok) { throw "plan ownership failed: exit=$($own.ExitCode) code=$($own.Json.code)" }

        $runDir1 = Join-Path $WorkDir 'plan-run-1'
        New-Item -ItemType Directory -Force -Path $runDir1 | Out-Null
        $plan1 = Invoke-Backend -Arguments @('plan', '--ownership', $ownOut, '--out-dir', $runDir1, '--json', '--out', (Join-Path $runDir1 'plan-result.json')) -Label 'plan-merged'
        if ($plan1.ExitCode -ne 0 -or -not $plan1.Json.ok) { throw "merged plan failed: exit=$($plan1.ExitCode) code=$($plan1.Json.code)" }
        $plan1File = Join-Path $runDir1 'mods_plan.json'
        if (-not (Test-Path -LiteralPath $plan1File)) { throw 'mods_plan.json not written' }
        $plan1Json = Get-Content -LiteralPath $plan1File -Raw -Encoding UTF8 | ConvertFrom-Json
        $trayActions = @($plan1Json.actions.tray)
        $modActions = @($plan1Json.actions.mods)
        if ($trayActions.Count -eq 0) { throw 'merged plan tray actions empty' }
        foreach ($t in $trayActions) {
            if ($t.category -ne 'tray') { throw 'tray action category wrong' }
            if ($t.path -notlike "*!0x*") { throw "tray action not top-level !0x match: $($t.path)" }
            if (-not (Test-Path -LiteralPath $t.path)) { throw "tray action source missing: $($t.path)" }
        }
        foreach ($m in $modActions) {
            if ($m.category -ne 'mods') { throw 'mods action category wrong' }
            if (-not (Test-Path -LiteralPath $m.path)) { throw "mods action source missing: $($m.path)" }
            if ([string]::IsNullOrEmpty($m.sha256)) { throw 'mods action sha256 missing' }
        }

        $runDir2 = Join-Path $WorkDir 'plan-run-2'
        New-Item -ItemType Directory -Force -Path $runDir2 | Out-Null
        $plan2 = Invoke-Backend -Arguments @('plan', '--ownership', $ownOut, '--out-dir', $runDir2, '--no-tray', '--json', '--out', (Join-Path $runDir2 'plan-result.json')) -Label 'plan-no-tray'
        if ($plan2.ExitCode -ne 0 -or -not $plan2.Json.ok) { throw "no-tray plan failed: exit=$($plan2.ExitCode)" }
        $plan2Json = Get-Content -LiteralPath (Join-Path $runDir2 'mods_plan.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if (@($plan2Json.actions.tray).Count -ne 0) { throw 'no-tray plan still has tray actions' }

        # No-exclusive input: copy the target Tray files into an empty sandbox
        # Tray root and run ownership once against an empty Mods root. With no
        # referenced packages, exclusive_to_target_group is deterministically
        # empty; this does not require the real library to contain one.
        $emptySandboxTray = Join-Path $WorkDir 'plan-empty-sandbox\Tray'
        $emptySandboxMods = Join-Path $WorkDir 'plan-empty-sandbox\Mods'
        New-Item -ItemType Directory -Force -Path $emptySandboxTray, $emptySandboxMods | Out-Null
        Copy-TrayFiles -Target $pick.Item -RealTrayRoot $TrayRoot -SandboxTrayRoot $emptySandboxTray | Out-Null
        $emptyOwnOut = Join-Path $EvidenceRunDir 'plan-empty-ownership.json'
        $emptyOwn = Invoke-Backend -Arguments @('ownership', '--target', [string]$pick.Item.id, '--engine', 'fast', '--mods-root', $emptySandboxMods, '--tray-root', $emptySandboxTray, '--json', '--out', $emptyOwnOut) -Label 'plan-empty-ownership'
        if ($emptyOwn.ExitCode -ne 0 -or -not $emptyOwn.Json.ok) { throw 'empty-exclusive ownership failed' }
        if (@($emptyOwn.Json.exclusive_to_target_group).Count -ne 0) { throw 'empty sandbox ownership still reports exclusive mods' }

        $emptyRunDir = Join-Path $WorkDir 'plan-run-empty'
        New-Item -ItemType Directory -Force -Path $emptyRunDir | Out-Null
        $warnPlan = Invoke-Backend -Arguments @('plan', '--ownership', $emptyOwnOut, '--out-dir', $emptyRunDir, '--mods-root', $emptySandboxMods, '--tray-root', $emptySandboxTray, '--json', '--out', (Join-Path $emptyRunDir 'plan-result.json')) -Label 'plan-warnings'
        if ($warnPlan.ExitCode -ne 0 -or -not $warnPlan.Json.ok) { throw "warning plan failed: exit=$($warnPlan.ExitCode)" }
        $warnPlanJson = Get-Content -LiteralPath (Join-Path $emptyRunDir 'mods_plan.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if (@($warnPlanJson.actions.mods).Count -ne 0) { throw 'warning plan mods not zero' }
        if (@($warnPlanJson.actions.tray).Count -eq 0) { throw 'warning plan tray empty' }
        $warnRunMeta = Get-Content -LiteralPath (Join-Path $emptyRunDir 'run.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $warns1 = @($warnPlanJson.warnings)
        $warns2 = @($warnRunMeta.warnings)
        $warnResultWarns = @($warnPlan.Json.warnings)
        if ($warns1 -notcontains 'no_exclusive_mods' -or $warns2 -notcontains 'no_exclusive_mods' -or $warnResultWarns -notcontains 'no_exclusive_mods') { throw 'no_exclusive_mods warning missing in result/plan/run meta' }

        $emptyRunDir2 = Join-Path $WorkDir 'plan-run-empty-2'
        New-Item -ItemType Directory -Force -Path $emptyRunDir2 | Out-Null
        $emptyPlan = Invoke-Backend -Arguments @('plan', '--ownership', $emptyOwnOut, '--out-dir', $emptyRunDir2, '--no-tray', '--mods-root', $emptySandboxMods, '--tray-root', $emptySandboxTray, '--json', '--out', (Join-Path $emptyRunDir2 'plan-result.json')) -Label 'plan-empty'
        if ($emptyPlan.ExitCode -ne 1 -or [string]$emptyPlan.Json.code -ne 'empty_plan') { throw "expected empty_plan, got exit=$($emptyPlan.ExitCode) code=$($emptyPlan.Json.code)" }

        $runMeta1 = Get-Content -LiteralPath (Join-Path $runDir1 'run.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$runMeta1.schema -ne 's4ti-run-meta/1') { throw 'run.json schema wrong' }
        if ([string]$runMeta1.managed_by -ne 's4ti-character-mods') { throw 'run.json managed_by wrong' }
        if ([string]$runMeta1.status -ne 'planned') { throw 'run.json status not planned' }
        if (-not ($runMeta1.PSObject.Properties['journal_path'])) { throw 'run.json journal_path property missing' }

        $reuseDir = Join-Path $WorkDir 'plan-run-reuse'
        New-Item -ItemType Directory -Force -Path $reuseDir | Out-Null
        $completedMeta = [pscustomobject]@{
            schema = 's4ti-run-meta/1'
            managed_by = 's4ti-character-mods'
            status = 'completed'
            created_at = (Get-Date).ToUniversalTime().ToString('o')
            completed_at = (Get-Date).ToUniversalTime().ToString('o')
            run_dir = $reuseDir
            warnings = @()
            journal_path = $null
        }
        Write-JsonFile (Join-Path $reuseDir 'run.json') $completedMeta
        $reuse = Invoke-Backend -Arguments @('plan', '--ownership', $ownOut, '--out-dir', $reuseDir, '--json', '--out', (Join-Path $reuseDir 'plan-result.json')) -Label 'plan-reuse'
        if ($reuse.ExitCode -ne 1 -or [string]$reuse.Json.code -ne 'run_dir_not_empty') { throw "expected run_dir_not_empty, got exit=$($reuse.ExitCode) code=$($reuse.Json.code)" }

        Add-ScenarioResult -Scenario 'plan' -Ok $true -Reason ($blocked -join '; ') -Extra @{ blocked = $blocked }
    } catch {
        Add-ScenarioResult -Scenario 'plan' -Ok $false -Reason $_.Exception.Message -Extra @{ blocked = $blocked }
    }
}

# ---------------------------------------------------------------------------
# Scenario: recycle precheck, resume, rollback, restore
# ---------------------------------------------------------------------------

function Invoke-ScenarioRecycleRestore {
    try {
        if (-not (Test-Path -LiteralPath $RecycleScript)) { throw "recycle script not found: $RecycleScript" }
        if (-not (Test-Path -LiteralPath $RestoreScript)) { throw "restore script not found: $RestoreScript" }

        $rsSandbox = Join-Path $WorkDir 'recycle-sandbox'
        $rsMods = Join-Path $rsSandbox 'Mods'
        $rsTray = Join-Path $rsSandbox 'Tray'
        $rsBackup = Join-Path $WorkDir 'recycle-backup'
        New-Item -ItemType Directory -Force -Path $rsMods, $rsTray, $rsBackup | Out-Null

        $pkgA = New-FakePackage -Dir $rsMods -Name 'pkg-a.package' -Size 1024
        $pkgB = New-FakePackage -Dir $rsMods -Name 'pkg-b.package' -Size 1024
        $pkgC = New-FakePackage -Dir $rsMods -Name 'pkg-c.package' -Size 1024
        $trayA = New-FakePackage -Dir $rsTray -Name '0x00000000000000aa.trayitem' -Size 512
        foreach ($f in @($pkgA, $pkgB, $pkgC, $trayA)) {
            Copy-Item -LiteralPath $f -Destination (Join-Path $rsBackup (Split-Path $f -Leaf)) -Force
        }

        $planPath = Join-Path $rsSandbox 'mods_plan.json'
        $journalPath = Join-Path $rsSandbox 'recycle_journal.json'
        $targetMeta = @([pscustomobject]@{ id = 1; name = 'fixture-a'; source = $trayA })
        New-ScaffoldPlan -PlanPath $planPath -ModsRoot $rsMods -TrayRoot $rsTray -TargetItems $targetMeta -ModFiles @($pkgA, $pkgB, $pkgC) -TrayFiles @($trayA) | Out-Null

        # Precheck: tamper pkg-b, expect zero move.
        $tamperBytes = New-Object byte[] 1024
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($tamperBytes) } finally { $rng.Dispose() }
        [IO.File]::WriteAllBytes($pkgB, $tamperBytes)
        $pre = Invoke-Recycler -Arguments @('-PlanPath', $planPath, '-JournalPath', $journalPath, '-SandboxRecycleBin', $SandboxBin) -Label 'recycle-precheck'
        if ($pre.ExitCode -ne 1) { throw "precheck recycler exit=$($pre.ExitCode), expected 1" }
        $preResult = $pre.ResultJson
        if ($null -eq $preResult) { throw 'run_result.json not parsed after precheck' }
        if ([string]$preResult.code -ne 'precheck_failed') { throw "precheck code=$($preResult.code), expected precheck_failed" }
        if ([long]$preResult.state.newly_recycled -ne 0) { throw 'precheck moved files' }
        foreach ($f in @($pkgA, $pkgB, $pkgC, $trayA)) {
            if (-not (Test-Path -LiteralPath $f)) { throw "file moved during precheck: $f" }
        }

        # Restore pkg-b from backup, then lock pkg-c to force partial failure.
        Copy-Item -LiteralPath (Join-Path $rsBackup (Split-Path $pkgB -Leaf)) -Destination $pkgB -Force
        $lockStream = [IO.File]::Open($pkgC, 'Open', 'Read', 'ReadWrite')
        $partial = $null
        try {
            $partial = Invoke-Recycler -Arguments @('-PlanPath', $planPath, '-JournalPath', $journalPath, '-SandboxRecycleBin', $SandboxBin) -Label 'recycle-partial'
        } finally {
            $lockStream.Dispose()
        }
        if ($partial.ExitCode -ne 1) { throw "partial recycler exit=$($partial.ExitCode), expected 1" }
        $partialResult = $partial.ResultJson
        if ($null -eq $partialResult) { throw 'partial run_result.json not parsed' }
        if ([string]$partialResult.status -ne 'stopped_on_failure') { throw "partial status=$($partialResult.status), expected stopped_on_failure" }
        if ($null -eq $partialResult.failed_item) { throw 'partial failed_item missing' }
        $optKeys = @($partialResult.options | ForEach-Object { $_.key })
        foreach ($k in @('resume', 'abort_keep')) {
            if ($optKeys -notcontains $k) { throw "partial options missing $k" }
        }
        if ([long]$partialResult.state.verified_completed -gt 0 -and $optKeys -notcontains 'rollback') { throw 'rollback option missing after completed items' }

        # Resume with the same plan and journal.
        $resume = Invoke-Recycler -Arguments @('-PlanPath', $planPath, '-JournalPath', $journalPath, '-SandboxRecycleBin', $SandboxBin) -Label 'recycle-resume'
        if ($resume.ExitCode -ne 0) { throw "resume recycler exit=$($resume.ExitCode)" }
        $journal = Get-Content -LiteralPath $journalPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$journal.status -ne 'completed') { throw "journal status=$($journal.status), expected completed" }
        foreach ($rec in @($journal.records)) {
            if ($rec.status -ne 'recycled' -or -not $rec.verified) { throw "journal record not verified: $($rec.path)" }
        }
        $script:CompletedJournals.Add($journalPath)

        # WhatIf restore must not move anything.
        $whatIf = Invoke-Restorer -Arguments @('-JournalPath', $journalPath, '-WhatIf') -Label 'restore-whatif'
        if ($whatIf.ExitCode -ne 0) { throw "whatif restore exit=$($whatIf.ExitCode)" }
        if (-not $whatIf.Json.dry_run) { throw 'whatif restore dry_run not true' }

        # Real restore.
        $restore = Invoke-Restorer -Arguments @('-JournalPath', $journalPath) -Label 'restore-j1'
        if ($restore.ExitCode -ne 0) { throw "restore j1 exit=$($restore.ExitCode)" }
        $restoreReport = Read-JsonFileSafe ($journalPath + '.restore.json')
        if ($null -eq $restoreReport) { throw 'restore report missing' }
        foreach ($rec in @($journal.records)) {
            if (-not (Test-Path -LiteralPath $rec.path)) { throw "restored file missing: $($rec.path)" }
            $hash = Get-FileSha256 $rec.path
            if ($hash -ne [string]$rec.expected_sha256) { throw "restored hash mismatch: $($rec.path)" }
        }

        # Conflict test on a second small journal.
        $rs2Sandbox = Join-Path $WorkDir 'recycle-sandbox-2'
        $rs2Mods = Join-Path $rs2Sandbox 'Mods'
        $rs2Tray = Join-Path $rs2Sandbox 'Tray'
        New-Item -ItemType Directory -Force -Path $rs2Mods, $rs2Tray | Out-Null
        $pkgX = New-FakePackage -Dir $rs2Mods -Name 'pkg-x.package' -Size 768
        $pkgY = New-FakePackage -Dir $rs2Mods -Name 'pkg-y.package' -Size 768
        $plan2Path = Join-Path $rs2Sandbox 'mods_plan.json'
        $journal2Path = Join-Path $rs2Sandbox 'recycle_journal.json'
        New-ScaffoldPlan -PlanPath $plan2Path -ModsRoot $rs2Mods -TrayRoot $rs2Tray -TargetItems @([pscustomobject]@{ id = 2; name = 'fixture-b'; source = $pkgX }) -ModFiles @($pkgX, $pkgY) -TrayFiles @() | Out-Null
        $rec2 = Invoke-Recycler -Arguments @('-PlanPath', $plan2Path, '-JournalPath', $journal2Path, '-SandboxRecycleBin', $SandboxBin) -Label 'recycle-j2'
        if ($rec2.ExitCode -ne 0) { throw "journal2 recycle exit=$($rec2.ExitCode)" }
        $script:CompletedJournals.Add($journal2Path)

        # Pre-place a placeholder at pkg-x target to force a restore conflict.
        [IO.File]::WriteAllText($pkgX, 'placeholder-do-not-overwrite')
        $conflict = Invoke-Restorer -Arguments @('-JournalPath', $journal2Path) -Label 'restore-j2-conflict'
        if ($conflict.ExitCode -ne 1) { throw "conflict restore exit=$($conflict.ExitCode), expected 1" }
        $conflictResult = $conflict.ResultJson
        if ($null -eq $conflictResult) { $conflictResult = $conflict.Json }
        if (@($conflictResult.conflicts).Count -eq 0) { throw 'conflict list empty' }
        $placeholder = Get-Content -LiteralPath $pkgX -Raw
        if ($placeholder -ne 'placeholder-do-not-overwrite') { throw 'restore overwrote the placeholder' }
        if (-not (Test-Path -LiteralPath $pkgY)) { throw 'conflict test deleted conflict-free file' }

        # Remove placeholder and finish restore cleanly.
        Remove-Item -LiteralPath $pkgX -Force
        $restore2 = Invoke-Restorer -Arguments @('-JournalPath', $journal2Path) -Label 'restore-j2-clean'
        if ($restore2.ExitCode -ne 0) { throw "clean restore exit=$($restore2.ExitCode)" }
        foreach ($f in @($pkgX, $pkgY)) {
            if (-not (Test-Path -LiteralPath $f)) { throw "restored file missing after clean restore: $f" }
        }

        Add-ScenarioResult -Scenario 'recycle-restore' -Ok $true -Reason $null -Extra @{}
    } catch {
        Add-ScenarioResult -Scenario 'recycle-restore' -Ok $false -Reason $_.Exception.Message -Extra @{}
    }
}

# ---------------------------------------------------------------------------
# Scenario: sandboxed real-character end-to-end recycling and restore
# ---------------------------------------------------------------------------

function Invoke-ScenarioSandboxReal {
    try {
        Resolve-GameRoots
        if (-not $ModsRoot -or -not (Test-Path -LiteralPath $ModsRoot)) { throw 'real Mods root not resolved' }
        if (-not $TrayRoot -or -not (Test-Path -LiteralPath $TrayRoot)) { throw 'real Tray root not resolved' }

        $realModsBefore = Get-DirSnapshot $ModsRoot
        $realTrayBefore = Get-DirSnapshot $TrayRoot
        $realBinBefore = Get-RealBinSnapshot
        Write-JsonFile (Join-Path $SnapshotDir 'real-mods-before.json') $realModsBefore
        Write-JsonFile (Join-Path $SnapshotDir 'real-tray-before.json') $realTrayBefore
        Write-JsonFile (Join-Path $SnapshotDir 'real-bin-i-before.json') @($realBinBefore)

        $list = Invoke-Backend -Arguments @('list-tray', '--json', '--out', (Join-Path $EvidenceRunDir 'sandbox-tray-real.json')) -Label 'sandbox-list-tray'
        if ($list.ExitCode -ne 0 -or -not $list.Json.ok) { throw 'sandbox list-tray failed' }
        $items = @($list.Json.items | Where-Object { ($_.state -ne 'OPEN_FAILED' -and [string]$_.state -like '*LoadSuccess*') })
        if ($items.Count -eq 0) { throw 'no OPENED tray items for sandbox fixture' }

        $candidates = Select-FixtureCandidate -Items $items
        if ($candidates.Count -eq 0) { throw 'no candidate character with non-empty exclusive set under 300 MB; cannot build sandbox fixture' }
        $pickA = $candidates[0]
        $control = $null
        $controlOwn = $null
        $commonSharedPaths = @()
        $triedControl = 0
        foreach ($it in $items) {
            if ([string]$it.id -eq [string]$pickA.Item.id) { continue }
            if ($triedControl -ge 10) { break }
            $triedControl++
            $cOut = Join-Path $EvidenceRunDir ("sandbox-control-ownership-{0}.json" -f $it.id)
            $cOwn = Invoke-Backend -Arguments @('ownership', '--target', [string]$it.id, '--engine', 'fast', '--json', '--out', $cOut) -Label 'sandbox-control-ownership'
            if ($cOwn.ExitCode -ne 0 -or -not $cOwn.Json.ok) { continue }
            $cSharedSet = @{}
            foreach ($cs in @($cOwn.Json.shared)) { $cSharedSet[[string]$cs.name] = $true }
            $common = @($pickA.Shared | ForEach-Object { [string]$_.name } | Where-Object { $cSharedSet.ContainsKey($_) } | Select-Object -First 3)
            if ($common.Count -gt 0) {
                $control = $it
                $controlOwn = $cOwn
                $commonSharedPaths = $common
                break
            }
        }

        Copy-TrayFiles -Target $pickA.Item -RealTrayRoot $TrayRoot -SandboxTrayRoot $SandboxTray | Out-Null
        $exclANames = @($pickA.Exclusive | ForEach-Object { $_.name })
        Copy-PackageSet -PackageNames $exclANames -RealModsRoot $ModsRoot -SandboxModsRoot $SandboxMods | Out-Null
        Copy-PackageSet -PackageNames $commonSharedPaths -RealModsRoot $ModsRoot -SandboxModsRoot $SandboxMods | Out-Null
        if ($null -ne $control) {
            Copy-TrayFiles -Target $control -RealTrayRoot $TrayRoot -SandboxTrayRoot $SandboxTray | Out-Null
            $controlExcl = @($controlOwn.Json.exclusive_to_target_group | ForEach-Object { $_.name })
            Copy-PackageSet -PackageNames $controlExcl -RealModsRoot $ModsRoot -SandboxModsRoot $SandboxMods | Out-Null
        }

        $sandboxBefore = Get-LibrarySnapshot -ModsDir $SandboxMods -TrayDir $SandboxTray
        Write-JsonFile (Join-Path $SnapshotDir 'sandbox-before.json') $sandboxBefore

        $sandboxList = Invoke-Backend -Arguments @('list-tray', '--mods-root', $SandboxMods, '--tray-root', $SandboxTray, '--json', '--out', (Join-Path $EvidenceRunDir 'sandbox-list-after-seed.json')) -Label 'sandbox-list-seed'
        if ($sandboxList.ExitCode -ne 0 -or -not $sandboxList.Json.ok) { throw 'sandbox list-tray after seed failed' }
        $seedIds = @($sandboxList.Json.items | ForEach-Object { [string]$_.id })
        if ($seedIds -notcontains [string]$pickA.Item.id) { throw 'target character not opened in sandbox' }

        $ownOut = Join-Path $EvidenceRunDir 'sandbox-ownership.json'
        $own = Invoke-Backend -Arguments @('ownership', '--target', [string]$pickA.Item.id, '--engine', 'fast', '--mods-root', $SandboxMods, '--tray-root', $SandboxTray, '--json', '--out', $ownOut) -Label 'sandbox-ownership'
        if ($own.ExitCode -ne 0 -or -not $own.Json.ok) { throw "sandbox ownership failed: exit=$($own.ExitCode) code=$($own.Json.code)" }

        $runDir = Join-Path $WorkDir 'sandbox-plan-run'
        New-Item -ItemType Directory -Force -Path $runDir | Out-Null
        $plan = Invoke-Backend -Arguments @('plan', '--ownership', $ownOut, '--out-dir', $runDir, '--json', '--out', (Join-Path $runDir 'plan-result.json')) -Label 'sandbox-plan'
        if ($plan.ExitCode -ne 0 -or -not $plan.Json.ok) { throw "sandbox plan failed: exit=$($plan.ExitCode) code=$($plan.Json.code)" }
        $planFile = Join-Path $runDir 'mods_plan.json'
        $planJson = Get-Content -LiteralPath $planFile -Raw -Encoding UTF8 | ConvertFrom-Json

        $journalPath = Join-Path $runDir 'recycle_journal.json'
        $recycle = Invoke-Recycler -Arguments @('-PlanPath', $planFile, '-JournalPath', $journalPath, '-SandboxRecycleBin', $SandboxBin) -Label 'sandbox-recycle'
        if ($recycle.ExitCode -ne 0) { throw "sandbox recycle exit=$($recycle.ExitCode)" }
        $journal = Get-Content -LiteralPath $journalPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$journal.status -ne 'completed') { throw "sandbox journal status=$($journal.status)" }
        foreach ($rec in @($journal.records)) {
            if ($rec.status -ne 'recycled' -or -not $rec.verified) { throw "sandbox record not verified: $($rec.path)" }
            if ([string]$rec.recycle_mode -ne 'folder') { throw 'sandbox record recycle_mode not folder' }
            if ([string]$rec.recycle_dir -ne $SandboxBin) { throw 'recycle_dir not sandbox bin root' }
            if ([string]$rec.recycle_payload -notlike 'payload\*') { throw "recycle_payload wrong: $($rec.recycle_payload)" }
            if ([string]$rec.recycle_info -notlike 'meta\*.json') { throw "recycle_info wrong: $($rec.recycle_info)" }
            if (Test-Path -LiteralPath $rec.path) { throw "source still exists after recycle: $($rec.path)" }
        }
        $script:CompletedJournals.Add($journalPath)

        # Shared packages (as classified by sandbox ownership itself) retained in place with unchanged hash.
        $sandboxSharedPaths = @($own.Json.shared | ForEach-Object { [string]$_.name })
        if ($sandboxSharedPaths.Count -eq 0) { throw 'sandbox ownership reported 0 shared packages for 2-character shared fixture' }
        foreach ($sharedPath in $sandboxSharedPaths) {
            if (-not (Test-Path -LiteralPath $sharedPath -PathType Leaf)) { throw "shared package missing in place: $sharedPath" }
            $leaf = Split-Path $sharedPath -Leaf
            $beforeEntry = @($sandboxBefore | Where-Object { $_.rel -eq ('Mods\' + $leaf) }) | Select-Object -First 1
            if ($null -eq $beforeEntry) { throw "shared package missing from sandbox-before snapshot: $leaf" }
            if ((Get-FileSha256 $sharedPath) -ne [string]$beforeEntry.sha256) { throw "shared package hash changed: $sharedPath" }
        }

        # Target gone, control still opens.
        $afterList = Invoke-Backend -Arguments @('list-tray', '--mods-root', $SandboxMods, '--tray-root', $SandboxTray, '--json', '--out', (Join-Path $EvidenceRunDir 'sandbox-list-after-recycle.json')) -Label 'sandbox-list-after'
        if ($afterList.ExitCode -ne 0 -or -not $afterList.Json.ok) { throw 'sandbox list-tray after recycle failed' }
        $afterIds = @($afterList.Json.items | ForEach-Object { [string]$_.id })
        if ($afterIds -contains [string]$pickA.Item.id) { throw 'target id still present after recycle' }
        if ($null -ne $control) {
            $showControl = Invoke-Backend -Arguments @('show', '--id', [string]$control.id, '--mods-root', $SandboxMods, '--tray-root', $SandboxTray, '--json', '--out', (Join-Path $EvidenceRunDir 'sandbox-control-show.json')) -Label 'sandbox-control-show'
            if ($showControl.ExitCode -ne 0 -or -not $showControl.Json.ok) { throw 'control character did not open after recycle' }
        }

        # Real bin untouched: zero new $I entries.
        $realBinAfter = Get-RealBinSnapshot
        $newI = @($realBinAfter | Where-Object { -not $realBinBefore.Contains($_) })
        if ($newI.Count -ne 0) { throw "real recycle bin gained $($newI.Count) new ``$I entries" }

        # Real library untouched.
        $realModsAfter = Get-DirSnapshot $ModsRoot
        $realTrayAfter = Get-DirSnapshot $TrayRoot
        $modsDiff = Compare-Snapshot $realModsBefore $realModsAfter
        $trayDiff = Compare-Snapshot $realTrayBefore $realTrayAfter
        if (-not $modsDiff.consistent) { throw "real Mods snapshot diff: $($modsDiff.diff_count)" }
        if (-not $trayDiff.consistent) { throw "real Tray snapshot diff: $($trayDiff.diff_count)" }

        # Restore and compare sandbox manifest.
        $restore = Invoke-Restorer -Arguments @('-JournalPath', $journalPath) -Label 'sandbox-restore'
        if ($restore.ExitCode -ne 0) { throw "sandbox restore exit=$($restore.ExitCode)" }
        $sandboxAfter = Get-LibrarySnapshot -ModsDir $SandboxMods -TrayDir $SandboxTray
        $sandboxDiff = Compare-Snapshot $sandboxBefore $sandboxAfter
        Write-JsonFile (Join-Path $SnapshotDir 'sandbox-after-restore.json') $sandboxAfter
        Write-JsonFile (Join-Path $SnapshotDir 'restore-consistency.json') $sandboxDiff
        if (-not $sandboxDiff.consistent) {
            throw "sandbox restore diff: missing=$($sandboxDiff.missing.Count) added=$($sandboxDiff.added.Count) changed=$($sandboxDiff.changed.Count)"
        }

        Add-ScenarioResult -Scenario 'sandbox-real' -Ok $true -Reason $null -Extra @{ target_id = [string]$pickA.Item.id; exclusive_bytes = $pickA.ExclusiveBytes }
    } catch {
        Add-ScenarioResult -Scenario 'sandbox-real' -Ok $false -Reason $_.Exception.Message -Extra @{}
    }
}

# ---------------------------------------------------------------------------
# Scenario: retention pruning of run directories
# ---------------------------------------------------------------------------

function New-CompletedRunDir {
    param([string]$Root, [string]$Name, [datetime]$CompletedAt)
    $dir = Join-Path $Root $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $journalPath = Join-Path $dir 'recycle_journal.json'
    $record = [pscustomobject]@{
        id = 'dummy.package'
        category = 'mods'
        path = (Join-Path $dir 'dummy.package')
        expected_size = 128
        expected_sha256 = ('{0}' -f [guid]::NewGuid().ToString('N'))
        status = 'recycled'
        verified = $true
    }
    $journal = [pscustomobject]@{
        schema = 's4ti-recycle-journal/1'
        plan_path = (Join-Path $dir 'mods_plan.json')
        plan_sha256 = [guid]::NewGuid().ToString('N')
        started_utc = $CompletedAt.ToString('o')
        status = 'completed'
        records = @($record)
        updated_utc = $CompletedAt.ToString('o')
        completed_utc = $CompletedAt.ToString('o')
    }
    Write-JsonFile $journalPath $journal
    $runMeta = [pscustomobject]@{
        schema = 's4ti-run-meta/1'
        managed_by = 's4ti-character-mods'
        status = 'completed'
        created_at = $CompletedAt.ToString('o')
        completed_at = $CompletedAt.ToString('o')
        run_dir = $dir
        warnings = @()
        journal_path = $journalPath
    }
    Write-JsonFile (Join-Path $dir 'run.json') $runMeta
    return $dir
}

function Invoke-ScenarioRetention {
    try {
        if (-not (Test-Path -LiteralPath $PruneScript)) { throw "prune script not found: $PruneScript" }
        $runRoot = Join-Path $WorkDir 'retention-runs'
        New-Item -ItemType Directory -Force -Path $runRoot | Out-Null

        $base = Get-Date '2026-01-01T00:00:00Z'
        $validNames = @('run-1', 'run-2', 'run-3', 'run-4', 'run-5')
        for ($i = 0; $i -lt 5; $i++) {
            [void](New-CompletedRunDir -Root $runRoot -Name $validNames[$i] -CompletedAt $base.AddHours($i))
        }

        # Decoy: stopped_on_failure
        $decoy1 = Join-Path $runRoot 'decoy-failed'
        New-Item -ItemType Directory -Force -Path $decoy1 | Out-Null
        $decoy1Journal = [pscustomobject]@{ schema = 's4ti-recycle-journal/1'; status = 'stopped_on_failure'; records = @() }
        Write-JsonFile (Join-Path $decoy1 'recycle_journal.json') $decoy1Journal
        Write-JsonFile (Join-Path $decoy1 'run.json') ([pscustomobject]@{ schema = 's4ti-run-meta/1'; managed_by = 's4ti-character-mods'; status = 'stopped_on_failure'; completed_at = $null; journal_path = (Join-Path $decoy1 'recycle_journal.json') })

        # Decoy: precheck_failed
        $decoy2 = Join-Path $runRoot 'decoy-precheck'
        New-Item -ItemType Directory -Force -Path $decoy2 | Out-Null
        $decoy2Journal = [pscustomobject]@{ schema = 's4ti-recycle-journal/1'; status = 'precheck_failed'; records = @() }
        Write-JsonFile (Join-Path $decoy2 'recycle_journal.json') $decoy2Journal
        Write-JsonFile (Join-Path $decoy2 'run.json') ([pscustomobject]@{ schema = 's4ti-run-meta/1'; managed_by = 's4ti-character-mods'; status = 'precheck_failed'; completed_at = $null; journal_path = (Join-Path $decoy2 'recycle_journal.json') })

        # Decoy: no run.json
        $decoy3 = Join-Path $runRoot 'decoy-nojson'
        New-Item -ItemType Directory -Force -Path $decoy3 | Out-Null
        Write-JsonFile (Join-Path $decoy3 'recycle_journal.json') ([pscustomobject]@{ schema = 's4ti-recycle-journal/1'; status = 'completed'; records = @() })

        # Decoy: unverified journal record
        $decoy4 = Join-Path $runRoot 'decoy-unverified'
        New-Item -ItemType Directory -Force -Path $decoy4 | Out-Null
        $decoy4Journal = [pscustomobject]@{
            schema = 's4ti-recycle-journal/1'
            status = 'completed'
            records = @([pscustomobject]@{ id = 'x.package'; category = 'mods'; path = (Join-Path $decoy4 'x.package'); status = 'recycled'; verified = $false })
        }
        Write-JsonFile (Join-Path $decoy4 'recycle_journal.json') $decoy4Journal
        Write-JsonFile (Join-Path $decoy4 'run.json') ([pscustomobject]@{ schema = 's4ti-run-meta/1'; managed_by = 's4ti-character-mods'; status = 'completed'; completed_at = (Get-Date).ToUniversalTime().ToString('o'); journal_path = (Join-Path $decoy4 'recycle_journal.json') })

        # Decoy: missing journal
        $decoy5 = Join-Path $runRoot 'decoy-nojournal'
        New-Item -ItemType Directory -Force -Path $decoy5 | Out-Null
        Write-JsonFile (Join-Path $decoy5 'run.json') ([pscustomobject]@{ schema = 's4ti-run-meta/1'; managed_by = 's4ti-character-mods'; status = 'completed'; completed_at = (Get-Date).ToUniversalTime().ToString('o'); journal_path = (Join-Path $decoy5 'recycle_journal.json') })

        $prune = Invoke-Pruner -Arguments @('-RunRoot', $runRoot, '-Window', '3', '-SandboxRecycleBin', $SandboxBin) -Label 'prune-retention'
        if ($prune.ExitCode -ne 0) { throw "prune exit=$($prune.ExitCode)" }
        $pr = $prune.Json
        if ($null -eq $pr) { $pr = $prune.ResultJson }
        if ($null -eq $pr) { throw 'prune result JSON not parsed' }
        if (-not $pr.ok) { throw 'prune ok not true' }
        $pruned = @($pr.pruned | ForEach-Object { [string]$_ })
        $kept = @($pr.kept | ForEach-Object { [string]$_ })
        # Single prune call with Window=3 and 5 eligible dirs: prune the oldest
        # Window-1=2 (run-1, run-2); keep run-3, run-4, run-5.
        foreach ($n in @('run-1', 'run-2')) {
            if ($pruned -notcontains $n) { throw "expected $n pruned" }
        }
        foreach ($n in @('run-3', 'run-4', 'run-5')) {
            if ($kept -notcontains $n) { throw "expected $n kept" }
            if ($pruned -contains $n) { throw "$n should be kept, not pruned" }
        }
        # skipped elements are {dir=<full path>, reason}; compare leaf names.
        $skipped = @($pr.skipped | ForEach-Object { Split-Path -Leaf ([string]$_.dir) })
        foreach ($d in @('decoy-failed', 'decoy-precheck', 'decoy-nojson', 'decoy-unverified', 'decoy-nojournal')) {
            if ($skipped -notcontains $d) { throw "decoy $d not in skipped" }
            if (-not (Test-Path -LiteralPath (Join-Path $runRoot $d))) { throw "decoy $d was moved" }
        }

        $prunedDir = Join-Path $SandboxBin '_pruned_runs'
        if (-not (Test-Path -LiteralPath $prunedDir)) { throw '_pruned_runs folder missing' }
        foreach ($n in @('run-1', 'run-2')) {
            if (Test-Path -LiteralPath (Join-Path $runRoot $n)) { throw "pruned dir still in run root: $n" }
        }
        foreach ($n in @('run-3', 'run-4', 'run-5')) {
            if (-not (Test-Path -LiteralPath (Join-Path $runRoot $n))) { throw "kept dir missing from run root: $n" }
        }
        $manifestPath = Join-Path $prunedDir 'pruned-manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { throw 'pruned manifest missing' }
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (@($manifest).Count -ne 2) { throw "pruned manifest records=$(@($manifest).Count), expected 2" }

        Add-ScenarioResult -Scenario 'retention' -Ok $true -Reason $null -Extra @{}
    } catch {
        Add-ScenarioResult -Scenario 'retention' -Ok $false -Reason $_.Exception.Message -Extra @{}
    }
}

# ---------------------------------------------------------------------------
# Opt-in real Recycle Bin smoke check
# ---------------------------------------------------------------------------

function Invoke-LiveRecycleBinSmoke {
    try {
        $liveDir = Join-Path $WorkDir 'live-smoke'
        $liveMods = Join-Path $liveDir 'Mods'
        $liveTray = Join-Path $liveDir 'Tray'
        New-Item -ItemType Directory -Force -Path $liveMods, $liveTray | Out-Null
        $liveFile = New-FakePackage -Dir $liveMods -Name 'live-smoke.package' -Size 512
        $liveHashBefore = Get-FileSha256 $liveFile

        $livePlan = Join-Path $liveDir 'mods_plan.json'
        $liveJournal = Join-Path $liveDir 'recycle_journal.json'
        New-ScaffoldPlan -PlanPath $livePlan -ModsRoot $liveMods -TrayRoot $liveTray -TargetItems @([pscustomobject]@{ id = 999; name = 'live-smoke'; source = $liveFile }) -ModFiles @($liveFile) -TrayFiles @() | Out-Null

        $liveBefore = Get-RealBinSnapshot
        $liveRecycle = Invoke-Recycler -Arguments @('-PlanPath', $livePlan, '-JournalPath', $liveJournal) -Label 'live-recycle'
        if ($liveRecycle.ExitCode -ne 0) { throw "live recycle exit=$($liveRecycle.ExitCode)" }
        if (Test-Path -LiteralPath $liveFile) { throw 'live file still at source after real-bin recycle' }
        $script:CompletedJournals.Add($liveJournal)

        $liveRestore = Invoke-Restorer -Arguments @('-JournalPath', $liveJournal) -Label 'live-restore'
        if ($liveRestore.ExitCode -ne 0) { throw "live restore exit=$($liveRestore.ExitCode)" }
        if (-not (Test-Path -LiteralPath $liveFile)) { throw 'live file missing after restore' }
        if ((Get-FileSha256 $liveFile) -ne $liveHashBefore) { throw 'live file hash changed after restore' }
        $liveAfter = Get-RealBinSnapshot
        $newI = @($liveAfter | Where-Object { -not $liveBefore.Contains($_) })
        $goneI = @($liveBefore | Where-Object { -not $liveAfter.Contains($_) })
        Add-ScenarioResult -Scenario 'live-recycle-bin-smoke' -Ok $true -Reason $null -Extra @{ new_i_after_restore = $newI.Count; removed_i = $goneI.Count }
    } catch {
        Add-ScenarioResult -Scenario 'live-recycle-bin-smoke' -Ok $false -Reason $_.Exception.Message -Extra @{}
    }
}

# ---------------------------------------------------------------------------
# Main flow
# ---------------------------------------------------------------------------

$selectedScenarios = if ($Scenario -eq 'all') { @('ownership', 'plan', 'recycle-restore', 'sandbox-real', 'retention') } else { @($Scenario) }

foreach ($s in $selectedScenarios) {
    switch ($s) {
        'ownership' { Invoke-ScenarioOwnership }
        'plan' { Invoke-ScenarioPlan }
        'recycle-restore' { Invoke-ScenarioRecycleRestore }
        'sandbox-real' { Invoke-ScenarioSandboxReal }
        'retention' { Invoke-ScenarioRetention }
    }
}

if ($LiveRecycleBinSmoke) {
    Invoke-LiveRecycleBinSmoke
}

# Final restore pass for any journal still recycled (best effort, in finally style).
$restoreConsistency = $null
try {
    foreach ($journal in $script:CompletedJournals) {
        if (Test-Path -LiteralPath $journal) {
            $already = $journal + '.restore.json'
            $reportJson = $null
            if (Test-Path -LiteralPath $already) {
                try { $reportJson = Get-Content -LiteralPath $already -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $reportJson = $null }
            }
            $missing = @()
            $journalObj = Get-Content -LiteralPath $journal -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($rec in @($journalObj.records)) {
                if ($rec.status -eq 'recycled' -and $rec.verified -and -not (Test-Path -LiteralPath $rec.path)) { $missing += $rec.path }
            }
            if ($missing.Count -gt 0) {
                $fix = Invoke-Restorer -Arguments @('-JournalPath', $journal) -Label 'final-restore'
                if ($fix.ExitCode -ne 0) { Write-JsonFile (Join-Path $EvidenceRunDir 'final-restore-warning.json') ([pscustomobject]@{ journal = $journal; exit_code = $fix.ExitCode; stderr = $fix.Stderr }) }
            }
        }
    }

    # Sandbox manifest consistency against the sandbox-real initial snapshot when that scenario ran.
    $sandboxBeforePath = Join-Path $SnapshotDir 'sandbox-before.json'
    if (Test-Path -LiteralPath $sandboxBeforePath) {
        $sandboxBefore = Get-Content -LiteralPath $sandboxBeforePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $sandboxAfter = Get-LibrarySnapshot -ModsDir $SandboxMods -TrayDir $SandboxTray
        $restoreConsistency = Compare-Snapshot $sandboxBefore $sandboxAfter
        Write-JsonFile (Join-Path $SnapshotDir 'restore-consistency-final.json') $restoreConsistency
    }
} catch {
    $restoreConsistency = [pscustomobject]@{ consistent = $false; reason = $_.Exception.Message; diff_count = -1 }
}

$commandRecordsPath = Join-Path $EvidenceRunDir 'command-records.json'
Write-JsonFile $commandRecordsPath $script:CommandRecords

$overallOk = $true
foreach ($r in $script:ScenarioResults) {
    if (-not $r.ok) { $overallOk = $false }
}
if ($null -ne $restoreConsistency -and -not $restoreConsistency.consistent) { $overallOk = $false }

$summary = [pscustomobject]@{
    run_id = $RunId
    scenario_requested = $Scenario
    selected_scenarios = $selectedScenarios
    scenarios = @($script:ScenarioResults)
    restore_consistency = $restoreConsistency
    evidence_dir = $EvidenceRunDir
    work_dir = $WorkDir
    started_utc = (Get-Date).ToUniversalTime().ToString('o')
    overall_ok = $overallOk
}
Write-JsonFile (Join-Path $EvidenceRunDir 'summary.json') $summary

# Latest-run pointer.
$latest = [pscustomobject]@{ run_id = $RunId; evidence_dir = $EvidenceRunDir; updated_utc = (Get-Date).ToUniversalTime().ToString('o'); overall_ok = $overallOk }
Write-JsonFile (Join-Path $EvidenceDir 'latest-run.json') $latest

# Clean scratch work directory only; evidence stays in place.
try {
    if (Test-Path -LiteralPath $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force }
} catch {
    Write-JsonFile (Join-Path $EvidenceRunDir 'scratch-cleanup-warning.json') ([pscustomobject]@{ reason = $_.Exception.Message; work_dir = $WorkDir })
}

# All child processes are synchronously awaited inside Invoke-ScriptFile, so none remain.
# Do not kill by recorded PID here: exited PIDs can be reused by unrelated processes.

if ($overallOk) { exit 0 } else { exit 1 }
