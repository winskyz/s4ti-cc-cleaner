param([switch]$CompareLegacy)
$ErrorActionPreference='Stop'
$skill=Split-Path -Parent $PSScriptRoot
$cli=Join-Path $skill 'scripts\s4ti-backend.ps1'
$baseCli=Join-Path (Split-Path -Parent $skill) 'baseline-skill\scripts\s4ti-backend.ps1'
$scratch=Join-Path ([IO.Path]::GetTempPath()) ('s4ti-character-mods-test-'+$PID)
New-Item -ItemType Directory -Path $scratch -Force | Out-Null

function Get-Sha256LowerLocal([string]$Path){
  $sha=[System.Security.Cryptography.SHA256]::Create()
  try{$fs=[IO.File]::OpenRead($Path);try{return ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-','').ToLowerInvariant()}finally{$fs.Dispose()}}finally{$sha.Dispose()}
}
function RunCli([string]$Script,[string[]]$CliArgs,[string]$OutName){
  $out=Join-Path $scratch $OutName
  $all=@($CliArgs)+@('--json','--out',$out)
  $argLine=(@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$Script+'"'))+($all|ForEach-Object{if($_ -match '\s'){'"'+$_.Replace('"','\"')+'"'}else{$_}})) -join ' '
  $p=Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -ArgumentList $argLine -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $scratch ($OutName+'.stdout')) -RedirectStandardError (Join-Path $scratch ($OutName+'.stderr'))
  $obj=if(Test-Path -LiteralPath $out){[IO.File]::ReadAllText($out,[Text.Encoding]::UTF8)|ConvertFrom-Json}else{$null}
  return [pscustomobject]@{Code=$p.ExitCode;Obj=$obj}
}
function Find-ModsAndTray(){
  $docCandidates=@([Environment]::GetFolderPath('MyDocuments'))
  foreach($n in 'OneDrive','OneDriveCommercial','OneDriveConsumer'){$v=[Environment]::GetEnvironmentVariable($n);if($v){$docCandidates+=Join-Path $v 'Documents'}}
  foreach($d in $docCandidates){if($d -and (Test-Path -LiteralPath (Join-Path $d 'Electronic Arts\The Sims 4\Tray') -PathType Container)){return (Join-Path $d 'Electronic Arts\The Sims 4')}}
  $ltOut=Join-Path $scratch 'autodiscover-tray.json'
  $allArgs=@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$cli+'"'),'list-tray','--json','--out',('"'+$ltOut+'"'))
  $p=Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -ArgumentList ($allArgs -join ' ') -Wait -PassThru -WindowStyle Hidden
  if($p.ExitCode -eq 0 -and (Test-Path -LiteralPath $ltOut)){$j=[IO.File]::ReadAllText($ltOut,[Text.Encoding]::UTF8)|ConvertFrom-Json;return [string]$j.tray_root.Replace('\Tray','')}
  throw 'Cannot locate The Sims 4 data root'
}
$simRoot=Find-ModsAndTray
$modsRoot=Join-Path $simRoot 'Mods';$trayRoot=Join-Path $simRoot 'Tray'
$beforePkgs=@(Get-ChildItem -LiteralPath $modsRoot -Recurse -Filter '*.package' -File).Count
$beforeTray=@(Get-ChildItem -LiteralPath $trayRoot -Filter '*.trayitem' -File).Count

try{
  $r=RunCli $cli @('doctor') 'doctor.json';if($r.Code -ne 0 -or -not $r.Obj.ok -or $r.Obj.runtime_hash_verified -ne 64){throw 'doctor failed'};Write-Host 'PASS doctor: bundled runtime 64/64 hashes verified'
  $r=RunCli $cli @('list-tray') 'tray.json';if($r.Code -ne 0 -or -not $r.Obj.ok -or $r.Obj.total -ne $beforeTray -or $r.Obj.opened -ne $beforeTray){throw 'list-tray failed'};Write-Host "PASS list-tray: $($r.Obj.opened)/$($r.Obj.total) opened"
  $candidate=@($r.Obj.items|Where-Object{$_.state -ne 'OPEN_FAILED' -and ([string]$_.id) -match '^\d+$'}|Sort-Object {[decimal]$_.id}|Select-Object -First 1)
  if($candidate.Count -ne 1){throw 'no opened Tray with numeric id for dynamic smoke test'};$selectedId=[string]$candidate[0].id

  $r=RunCli $cli @('show','--id',$selectedId) 'show.json';$s=$r.Obj
  if($r.Code -ne 0 -or -not $s.ok -or $s.operation -ne 'show' -or ([string]$s.tray.id) -ne $selectedId){throw 'show failed for selected Tray'}
  $refs=@($s.resource_references_detail);$direct=@($s.packages_direct);$dep=@($s.packages_dependency_only)
  if($s.summary.resource_references -ne $refs.Count -or $s.summary.positive_package_rows -ne ($direct.Count+$dep.Count) -or $s.summary.direct_owned_packages -ne $direct.Count -or $s.summary.dependency_only_package_rows -ne $dep.Count){throw 'show summary does not match detail arrays'}
  foreach($p in $direct){if(-not (@($p.distinct_owner_ids|ForEach-Object{[string]$_}) -contains $selectedId) -or -not $p.directly_owned){throw 'a direct package lacks a matching backend Owner'}}
  foreach($p in $dep){if(@($p.distinct_owner_ids|ForEach-Object{[string]$_}) -contains $selectedId){throw 'an Owner-backed package was classified dependency-only'}}
  Write-Host 'PASS show: summary matches detail arrays; direct and dependency-only rows are disjoint and Owner-consistent'

  $r=RunCli $cli @('ownership','--target',$selectedId) 'ownership.json';$s=$r.Obj;$o=$s
  if($r.Code -ne 0 -or -not $s.ok -or $s.operation -ne 'ownership' -or $s.engine -ne 'fast' -or $s.tray_count -ne $beforeTray -or $s.remaining_tray_count -ne ($beforeTray-1) -or $s.target_count -ne 1 -or ([string]$s.targets[0].id) -ne $selectedId){throw 'default fast ownership failed for selected Tray'}
  if(-not $s.targets[0].source -or -not (Test-Path -LiteralPath ([string]$s.targets[0].source) -PathType Leaf)){throw 'ownership target source path missing'}
  $sum=$s.summary;$exclusive=@($s.exclusive_to_target_group);$shared=@($s.shared);$manual=@($s.manual_retained);$dependency=@($s.dependency_only)
  if($s.targets[0].direct_package_count -ne $direct.Count -or $sum.target_direct_package_union -ne $direct.Count -or $sum.dependency_only_rows -ne $dep.Count){throw 'ownership direct/dependency count disagrees with show'}
  if(($exclusive.Count+$shared.Count+$manual.Count) -ne $sum.target_direct_package_union -or $exclusive.Count -ne $sum.exclusive_to_target_group -or $shared.Count -ne $sum.shared_with_remaining -or $manual.Count -ne $sum.manual_retained){throw 'ownership classification totals do not close'}
  foreach($p in $exclusive){if($p.class -ne 'exclusive_to_target_group' -or ([string]$p.name -match '(?i)donotdelete|globaltuning')){throw 'unsafe or misclassified exclusive package'}}
  Write-Host "PASS ownership (engine=fast): show counts, per-target counts and classification totals agree"

  if($CompareLegacy -and (Test-Path -LiteralPath $baseCli)){
    $rl=RunCli $baseCli @('ownership','--target',$selectedId) 'ownership-baseline.json';$ol=$rl.Obj
    if($rl.Code -ne 0 -or -not $ol.ok){throw 'baseline legacy ownership failed'}
    $namesFast=@($s.packages|ForEach-Object{[string]$_.name}|Sort-Object)
    $namesLeg=@($ol.packages|ForEach-Object{[string]$_.name}|Sort-Object)
    if(($namesFast -join '|') -ne ($namesLeg -join '|')){throw 'fast vs baseline package set differs'}
    foreach($pf in @($s.packages)){
      $pl=@($ol.packages|Where-Object{$_.name -eq $pf.name})[0]
      if(($pf.positive_trays -join ',') -ne ($pl.positive_trays -join ',') -or ($pf.direct_owners -join ',') -ne ($pl.direct_owners -join ',')){throw "fast vs baseline positive_trays/direct_owners differ for $($pf.name)"}
    }
    Write-Host 'PASS compare-legacy: fast packages/positive_trays/direct_owners identical to baseline-skill'
  }

  $planDir=Join-Path $scratch 'plan'
  $r=RunCli $cli @('plan','--ownership',(Join-Path $scratch 'ownership.json'),'--out-dir',$planDir) 'plan-result.json'
  if($r.Code -ne 0 -or -not $r.Obj.ok -or $r.Obj.actionable_mods -ne $exclusive.Count -or $r.Obj.manual_retained -ne $manual.Count -or $r.Obj.dependency_only -ne $dependency.Count){throw 'plan summary disagrees with ownership'}
  $plan=ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $planDir 'mods_plan.json'),[Text.Encoding]::UTF8))
  $actions=@($plan.actions.mods);$trayActions=@($plan.actions.tray)
  $normTrayRoot=[IO.Path]::GetFullPath($trayRoot).TrimEnd('\')
  if($actions.Count -ne $exclusive.Count -or $trayActions.Count -lt 1){throw 'plan actions disagree with proven exclusives / expected non-empty merged tray actions'}
  foreach($a in @($actions)+@($trayActions)){if(([string]$a.sha256) -notmatch '^[0-9a-f]{64}$' -or [int64]$a.size -le 0){throw 'planned action lacks a valid size/SHA-256 binding'}}
  $srcNorm=[IO.Path]::GetFullPath([string]$s.targets[0].source)
  if(@($trayActions|Where-Object{[IO.Path]::GetFullPath([string]$_.path) -eq $srcNorm -and $_.category -eq 'tray'}).Count -ne 1){throw 'merged plan must include the target .trayitem file exactly once'}
  foreach($ta in $trayActions){if([IO.Path]::GetDirectoryName([string]$ta.path).TrimEnd('\') -ine $normTrayRoot){throw 'tray action outside Tray root'}}
  $runMeta=[IO.File]::ReadAllText((Join-Path $planDir 'run.json'),[Text.Encoding]::UTF8)|ConvertFrom-Json
  if($runMeta.status -ne 'planned' -or $runMeta.managed_by -ne 's4ti-character-mods'){throw 'run.json metadata invalid'}
  $rNotray=RunCli $cli @('plan','--ownership',(Join-Path $scratch 'ownership.json'),'--out-dir',(Join-Path $scratch 'plan-notray'),'--no-tray') 'plan-notray.json'
  if($rNotray.Code -ne 0 -or $rNotray.Obj.actionable_tray -ne 0 -or $rNotray.Obj.actionable_mods -ne $exclusive.Count){throw '--no-tray plan mismatch'}
  Write-Host "PASS plan: merged plan has $($actions.Count) exclusive mod(s) + $($trayActions.Count) tray file(s); --no-tray works; run.json written"

  $r=RunCli $cli @('show','--name','__missing_exact_name__') 'missing.json'
  if($r.Code -eq 0 -or $r.Obj.ok -or $r.Obj.code -ne 'no_tray_match' -or @($r.Obj.options).Count -lt 1){throw 'missing selector must fail closed with code no_tray_match and options'}
  $lowerName=([string]$candidate[0].name).ToLowerInvariant()
  $rc=RunCli $cli @('show','--name',$lowerName) 'case-insensitive.json'
  if($rc.Code -ne 0 -or -not $rc.Obj.ok -or ([string]$rc.Obj.tray.id) -ne $selectedId){throw 'case-insensitive --name must match exact name ignoring case'}

  $dupTray=Join-Path $scratch 'dup-tray'
  New-Item -ItemType Directory -Path $dupTray -Force|Out-Null
  Copy-Item -LiteralPath ([string]$candidate[0].source) -Destination (Join-Path $dupTray 'copy_a.trayitem')
  Copy-Item -LiteralPath ([string]$candidate[0].source) -Destination (Join-Path $dupTray 'copy_b.trayitem')
  $ra=RunCli $cli @('ownership','--target',$lowerName,'--tray-root',$dupTray) 'ambig.json'
  if($ra.Code -eq 0 -or $ra.Obj.ok -or $ra.Obj.code -ne 'ambiguous_selector' -or @($ra.Obj.candidates).Count -ne 2 -or @($ra.Obj.options).Count -lt 2 -or -not $ra.Obj.summary_zh){throw 'ambiguous selector must fail closed with candidates and options'}
  Write-Host 'PASS selectors: missing fails with no_tray_match, name case-insensitive, duplicates fail closed with candidates and options (no auto-merge)'

  $afterPkgs=@(Get-ChildItem -LiteralPath $modsRoot -Recurse -Filter '*.package' -File).Count
  $afterTray=@(Get-ChildItem -LiteralPath $trayRoot -Filter '*.trayitem' -File).Count
  if($beforePkgs -ne $afterPkgs -or $beforeTray -ne $afterTray){throw 'read/plan commands modified real directories'}
  Write-Host "PASS read-only: Mods packages $beforePkgs, trayitems $beforeTray unchanged"
  Write-Host 'ALL NEW SKILL TESTS PASSED'
}finally{
  if(Test-Path -LiteralPath $scratch){Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue}
}