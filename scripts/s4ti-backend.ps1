$ErrorActionPreference = 'Stop'
$script:Invocation = $args
$script:Utf8 = New-Object Text.UTF8Encoding($false)
$script:Flags = [Reflection.BindingFlags]'Public,NonPublic,Instance,Static'
$script:SkillRoot = Split-Path -Parent $PSScriptRoot
$script:RuntimeDir = Join-Path $script:SkillRoot 'backend\runtime\S4TI_250831'
$script:RuntimeVersion = 'S4TI_250831 / 1.25.8.1'
function Write-Utf8([string]$Path,[string]$Text) {
  $full=[IO.Path]::GetFullPath($Path); $dir=Split-Path -Parent $full
  if(-not(Test-Path -LiteralPath $dir)){[void](New-Item -ItemType Directory -Path $dir -Force)}
  [IO.File]::WriteAllText($full,$Text,$script:Utf8)
}
function Set-Field($Obj,[string]$Name,$Value) {
  $t=if($Obj -is [Type]){$Obj}else{$Obj.GetType()}
  $f=$t.GetField($Name,$script:Flags)
  if($null -eq $f){throw "Backend field not found: $($t.FullName).$Name"}
  $f.SetValue($(if($f.IsStatic){$null}else{$Obj}),$Value)
}
function Get-DefaultDataRoot {
  $docs=[Environment]::GetFolderPath([Environment+SpecialFolder]::MyDocuments)
  $candidates=@()
  if($docs){$candidates+=Join-Path $docs 'Electronic Arts\The Sims 4'}
  foreach($n in 'OneDrive','OneDriveCommercial','OneDriveConsumer'){ $v=[Environment]::GetEnvironmentVariable($n); if($v){$candidates+=Join-Path $v 'Documents\Electronic Arts\The Sims 4'} }
  foreach($c in $candidates){if((Test-Path -LiteralPath (Join-Path $c 'Mods') -PathType Container)-and(Test-Path -LiteralPath (Join-Path $c 'Tray') -PathType Container)){return [IO.Path]::GetFullPath($c)}}
  return $null
}
function Initialize-S4ti([string]$ModsRoot,[string]$TrayRoot) {
  if(-not (Test-Path -LiteralPath $script:RuntimeDir -PathType Container)){throw 'Bundled S4TI runtime directory missing.'}
  $script:LoadDir=Join-Path ([IO.Path]::GetTempPath()) 's4ti-character-mods-host-1.25.8.1'
  if(-not (Test-Path -LiteralPath (Join-Path $script:LoadDir 'S4TI.exe') -PathType Leaf)){
    if(-not (Test-Path -LiteralPath $script:LoadDir)){[void](New-Item -ItemType Directory -Path $script:LoadDir -Force)}
    Copy-Item -Path (Join-Path $script:RuntimeDir '*') -Destination $script:LoadDir -Recurse -Force
    Get-ChildItem -LiteralPath $script:LoadDir -Recurse -File | Unblock-File -ErrorAction SilentlyContinue
  }
  [Environment]::CurrentDirectory=$script:LoadDir
  $script:resolveHandler=[ResolveEventHandler]{ param($sender,$e) $n=New-Object Reflection.AssemblyName($e.Name); foreach($ext in @('.dll','.exe')){ $p=Join-Path $script:LoadDir ($n.Name+$ext); if(Test-Path -LiteralPath $p){return [Reflection.Assembly]::LoadFrom($p)} }; return $null }
  [AppDomain]::CurrentDomain.add_AssemblyResolve($script:resolveHandler)
  foreach($file in @('Sims4.UserData.dll','Sims4.Common.dll','Sims4.GameInfo.dll','S4TI.Core.dll','Sims4.PackageHelper.dll','S4TI.exe')){ [void][Reflection.Assembly]::LoadFrom((Join-Path $script:LoadDir $file)) }
  $asg=[Reflection.Assembly]::LoadFrom((Join-Path $script:LoadDir 'Sims4.GameInfo.dll'))
  $gi=$asg.GetType('Sims4.GameInfo.GameInstallation',$true); $pi=$asg.GetType('Sims4.GameInfo.ProductInfo',$true)
  $sandbox=[IO.Path]::Combine([IO.Path]::GetTempPath(),'s4ti-character-mods-sandbox')
  $gameRoot=Join-Path $sandbox 'Game'; $eaRoot=Join-Path $sandbox 'EA'
  foreach($d in @($gameRoot,(Join-Path $gameRoot 'Data\Client'),(Join-Path $eaRoot 'Mods'),(Join-Path $eaRoot 'Tray'),(Join-Path $eaRoot 'Saves'),(Join-Path $sandbox 'Documents'))){if(-not(Test-Path -LiteralPath $d)){[void](New-Item -ItemType Directory -Path $d -Force)}}
  $prod=[Runtime.Serialization.FormatterServices]::GetUninitializedObject($pi)
  foreach($kv in @(@('Name','The Sims 4'),@('DisplayName','The Sims 4'),@('Locale','en_US'),@('ProductGuid','LOCAL-READONLY'),@('AppPath',$gameRoot),@('AppDataPath',$gameRoot),@('IsMixedMode',$false),@('IsInstalled',$true))){Set-Field $prod ('<'+$kv[0]+'>k__BackingField') $kv[1]}
  Set-Field $gi 'baseGame' $prod; Set-Field $gi 'userDataDir' $eaRoot; Set-Field $gi 'documentsDir' (Join-Path $sandbox 'Documents'); Set-Field $gi 'STATE_baseChecked' $true
  $script:ui=[Reflection.Assembly]::LoadFrom((Join-Path $script:LoadDir 'Sims4.UserData.dll')).GetType('Sims4.UserData.TrayItem',$true)
  $script:openMethod=$script:ui.GetMethod('Open',[type[]]@([string]))
  $script:core=[Reflection.Assembly]::LoadFrom((Join-Path $script:LoadDir 'S4TI.exe'))
  $script:trackerType=$script:core.GetType('Sims4.TrayImporterApp.CCTracking.CCTracker4',$true)
  $script:scanSourcesType=$script:trackerType.GetNestedType('ScanSources',[Reflection.BindingFlags]'Public,NonPublic')
  $bits=0; foreach($n in [Enum]::GetNames($script:scanSourcesType)){$bits=$bits -bor [int][Enum]::Parse($script:scanSourcesType,$n)}
  $script:cacheBits=[Enum]::ToObject($script:scanSourcesType,$bits)
  $script:ccType=$script:core.GetType('Sims4.TrayImporterApp.CCTracking.ContentCache',$true)
  $script:ftType=$script:core.GetType('Sims4.TrayImporterApp.CCTracking.FileTreeCache',$true)
  $script:foType=$script:core.GetType('Sims4.TrayImporterApp.CCTracking.FileOrigin',$true)
  $script:findCC=$script:trackerType.GetMethods($script:Flags)|Where-Object{$_.Name -eq 'FindCC' -and $_.GetParameters().Count -eq 1}|Select-Object -First 1
  $script:findUsages=$script:trackerType.GetMethods($script:Flags)|Where-Object{$_.Name -eq 'FindUsages' -and $_.GetParameters().Count -eq 3}|Select-Object -First 1
  $script:resetCache=$script:trackerType.GetMethod('ResetCache',$script:Flags)
  $script:ModsRoot=[IO.Path]::GetFullPath($ModsRoot)
  $script:TrayRoot=[IO.Path]::GetFullPath($TrayRoot)
}
function New-Tracker {
  if($null -ne $script:resetCache){[void]$script:resetCache.Invoke($null,@())}
  $t=[Activator]::CreateInstance($script:trackerType,$script:Flags,$null,[object[]]@($false,$false),$null)
  $cache=[Activator]::CreateInstance($script:ccType,$script:Flags,$null,@(),$null)
  foreach($pair in @(@('Commons','Common'),@('SDX','Sdx'),@('Deltas','Deltas'),@('Packs','Packs'),@('UserMods','UserMods'),@('Customs','Custom'))){$origin=[Enum]::Parse($script:foType,$pair[1]);$tree=[Activator]::CreateInstance($script:ftType,$script:Flags,$null,[object[]]@($origin),$null);$script:ccType.GetProperty($pair[0],$script:Flags).SetValue($cache,$tree,$null)}
  Set-Field $script:trackerType '_contentCache' $cache; Set-Field $t '_cachedSources' $script:cacheBits; Set-Field $t 'allowCustomSearch' $true
  $script:trackerType.GetProperty('AllowUserModsSearch',$script:Flags).SetValue($t,$false,$null);$script:trackerType.GetProperty('IncludeOriginals',$script:Flags).SetValue($t,$false,$null);$script:trackerType.GetProperty('IncludeOrphans',$script:Flags).SetValue($t,$false,$null);$script:trackerType.GetProperty('CustomSearchFolders',$script:Flags).SetValue($t,[string[]]@($script:ModsRoot),$null)
  return $t
}
function Open-Tray([string]$Path){return $script:openMethod.Invoke($null,[object[]]@([string]$Path))}
function Get-TrayProjection($Item,[string]$Path){return [ordered]@{id=([string]$Item.Metadata.Id);name=([string]$Item.Metadata.Name);type=([string]$Item.Metadata.Type);state=([string]$Item.StateFlags);source=$Path}}
function Get-Library([string]$TrayRoot){
  $paths=@(Get-ChildItem -LiteralPath $TrayRoot -Filter '*.trayitem' -File | Sort-Object Name)
  $items=@();$rows=@()
  foreach($f in $paths){try{$it=Open-Tray $f.FullName;$items+=$it;$rows+=Get-TrayProjection $it $f.FullName}catch{$rows+=[ordered]@{id='';name='';type='';state='OPEN_FAILED';source=$f.FullName;error=$_.Exception.Message}}}
  return [pscustomobject]@{Items=$items;Rows=$rows;Total=$paths.Count}
}
function Get-Sha256Lower([string]$Path){
  $sha=[System.Security.Cryptography.SHA256]::Create()
  try{
    try{$fs=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)}catch{$fs=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)}
    try{return ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-','').ToLowerInvariant()}finally{$fs.Dispose()}
  }finally{$sha.Dispose()}
}
function New-Opt([string]$Key,[string]$Label,[string]$Risk,[string]$Hint,[string]$Id=''){
  $h=[ordered]@{key=$Key;label_zh=$Label;risk_note_zh=$Risk;resume_hint=$Hint};if($Id){$h['id']=$Id};return $h
}
function New-DefaultOptions([string]$Cmd){
  $opts=@()
  if($Cmd -eq 'plan'){$opts+=New-Opt 'replan' '重新生成计划' '会重新计算归属与计划，不移动任何文件' '重新运行 ownership 与 plan'}
  $opts+=New-Opt 'abort_keep' '保持现状并停止' '不再执行任何文件移动或删除' '无需运行命令'
  return ,$opts
}
function Throw-BackendError([string]$Code,[string]$Stage,[string]$SummaryZh,[string]$Message,$Options=$null,$Details=$null,$Extra=$null,[string]$Recommended='abort_keep'){
  $script:ErrInfo=@{code=$Code;stage=$Stage;summary_zh=$SummaryZh;options=$Options;details=$Details;recommended_option=$Recommended;extra=$Extra}
  throw $Message
}
function Get-CandidateObj($It){
  return [ordered]@{id=([string]$It.Metadata.Id);name=([string]$It.Metadata.Name);state=([string]$It.StateFlags);source=([string]$It.FileName)}
}
function New-AmbiguousError($Matches){
  $cands=@($Matches|ForEach-Object{Get-CandidateObj $_})
  $opts=@()
  $max=[Math]::Min($cands.Count,10)
  for($i=0;$i -lt $max;$i++){
    $c=$cands[$i]
    $opts+=New-Opt 'select_candidate' ("选择角色 {0}（ID: {1}）" -f $c.name,$c.id) '仅处理该 ID 对应的角色，其它同名角色不受影响' ("--target " + $c.id) ([string]$c.id)
  }
  if($cands.Count -gt 1){
    $allIds=($cands|ForEach-Object{$_.id}) -join ' --target '
    $opts+=New-Opt 'select_group' ("把这 {0} 个同名角色全部作为一组处理" -f $cands.Count) '将合并评估这组角色的独占 MOD，组外角色仍受共享保护' ("--target " + $allIds)
  }
  $opts+=New-Opt 'abort_keep' '取消本次操作，保持现状' '不做任何改动' '无需运行命令'
  Throw-BackendError 'ambiguous_selector' 'selector' ("找到 {0} 个匹配的角色，请选择具体 ID 或确认按组处理" -f $cands.Count) "Ambiguous selector: $($Matches.Count) Tray entries match; specify a numeric id." $opts $cands ([ordered]@{candidates=$cands;no_mutation_performed=$true}) 'abort_keep'
}
function Select-Tray($Library,[string]$Name,[string]$Id){
  $m=@()
  foreach($it in $Library.Items){
    if($Id -and ([string]$it.Metadata.Id) -ne $Id){continue}
    if($Name -and -not [string]::Equals([string]$it.Metadata.Name,$Name,[StringComparison]::OrdinalIgnoreCase)){continue}
    if(-not $Id -and -not $Name){continue}
    $m+=$it
  }
  if($m.Count -eq 0){
    $opts=@(
      (New-Opt 'select_other_target' '换一个准确的名字或数字 ID 重试' '只改变选择条件，不改动文件' '用 --name <准确名字> 或 --target <数字id> 重跑'),
      (New-Opt 'abort_keep' '取消本次操作，保持现状' '不做任何改动' '无需运行命令')
    )
    $det=@([ordered]@{selector_name=$Name;selector_id=$Id})
    Throw-BackendError 'no_tray_match' 'selector' '没有找到匹配该名字或 ID 的角色' 'No Tray entry matches the exact selector (name/id).' $opts $det ([ordered]@{no_mutation_performed=$true}) 'abort_keep'
  }
  if($m.Count -gt 1){New-AmbiguousError $m}
  return $m[0]
}
function Invoke-UsageScan($Tracker,$Items){$arr=[Array]::CreateInstance($script:ui,@($Items).Count);$i=0;foreach($it in @($Items)){$arr.SetValue($it,$i);$i++};$a=[object[]]::new(3);$a[0]=$arr;$a[1]=[Threading.CancellationToken]::None;$a[2]=$null;$r=$script:findUsages.Invoke($Tracker,$a);return @($r)}
function Get-RefProjection($Refs){$out=@();foreach($r in @($Refs)){$parentLoc='';$parentKey='';if($null -ne $r.Parent){$parentLoc=[string]$r.Parent.Location;$parentKey=[string]$r.Parent.Key};$deps=@();foreach($d in @($r.DependencyReferences)){if($null -ne $d){$deps+=([string]$d.Key+' @ '+[string]$d.Location)}};$dups=@();foreach($d in @($r.Duplicates)){if($null -ne $d){$dups+=([string]$d.Key+' @ '+[string]$d.Location)}};$fs='';if($null -ne $r.FileSource){$fs=[string]$r.FileSource.FileName};$out+=[ordered]@{location=[string]$r.Location;file_source=$fs;origin=[string]$r.Origin;containers=[string]$r.Containers;key=[string]$r.Key;has_dependencies=[bool]$r.HasDependencies;has_duplicates=[bool]$r.HasDuplicates;is_duplicate=[bool]$r.IsDuplicate;parent_location=$parentLoc;parent_key=$parentKey;dependency_references=$deps;duplicates=$dups}};return $out}
function Get-UsageProjection($Usages){$out=@();foreach($u in @($Usages)){if([int]$u.UsageCount -le 0){continue};$rows=@();foreach($ru in @($u.Contents)){$owners=@();foreach($o in @($ru.Owners)){if($null -ne $o){$owners+=[ordered]@{id=[string]$o.Metadata.Id;name=[string]$o.Metadata.Name}}};$rows+=[ordered]@{usage_count=[int]$ru.UsageCount;owner_entries=@($owners).Count;owners=$owners;content_key=[string]$ru.Content.Key;location=[string]$ru.Content.Location}};$oid=@($rows|ForEach-Object{foreach($o in $_.owners){$o.id}}|Sort-Object -Unique);$out+=[ordered]@{name=[string]$u.Name;display_name=[string]$u.DisplayName;usage_count=[int]$u.UsageCount;resource_rows=$rows.Count;owner_entries=@($rows|ForEach-Object{$_.owner_entries}|Measure-Object -Sum).Sum;distinct_owner_ids=$oid;resources=$rows}};return $out}
function Parse-Options([object[]]$Tokens){$o=@{target=@();raw=$Tokens};$i=1;while($i -lt $Tokens.Count){$k=([string]$Tokens[$i]).TrimStart('-').ToLowerInvariant();if($k -in @('json','all','help','no-tray')){$o[$k]=$true;$i++;continue};if($i+1 -ge $Tokens.Count){Throw-BackendError 'missing_option_value' 'args' "参数 --$k 缺少值" "Missing value for --$k" (New-DefaultOptions $command) @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'};$v=[string]$Tokens[$i+1];if($k -in @('target','tray-file')){$o[$k]=@($o[$k])+@($v)}else{$o[$k]=$v};$i+=2};return $o}
function Require-Roots($O){$data=Get-DefaultDataRoot;$mods=if($O['mods-root']){[IO.Path]::GetFullPath([string]$O['mods-root'])}elseif($data){Join-Path $data 'Mods'}else{$null};$tray=if($O['tray-root']){[IO.Path]::GetFullPath([string]$O['tray-root'])}elseif($data){Join-Path $data 'Tray'}else{$null};if(-not $mods -or -not(Test-Path -LiteralPath $mods -PathType Container)){Throw-BackendError 'roots_not_found' 'roots' '找不到 Mods 目录，请检查路径或用 --mods-root 指定' 'Mods root not found; pass --mods-root.' (New-DefaultOptions $command) @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'};if(-not $tray -or -not(Test-Path -LiteralPath $tray -PathType Container)){Throw-BackendError 'roots_not_found' 'roots' '找不到 Tray 目录，请检查路径或用 --tray-root 指定' 'Tray root not found; pass --tray-root.' (New-DefaultOptions $command) @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'};return @{mods=$mods;tray=$tray}}
function Write-Result($Obj,$O){$s=ConvertTo-Json -InputObject $Obj -Depth 20;if($O -and $O['out']){Write-Utf8 ([string]$O['out']) ($s+[Environment]::NewLine)};if(($O -and $O['json']) -or -not ($O -and $O['out'])){Write-Output $s}else{Write-Output ('OK '+$Obj.operation)}}

function Assert-PlanFile($Path,[string]$ExpectedRoot,[string]$Category){
  $p=[IO.Path]::GetFullPath($Path)
  $root=[IO.Path]::GetFullPath($ExpectedRoot).TrimEnd('\')+'\'
  if(-not $p.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)){
    $msg=if($Category -eq 'mods'){"Exclusive package is outside approved Mods root: $p"}else{"Tray file is outside approved Tray root: $p"}
    Throw-BackendError 'path_outside_root' 'plan' "计划文件不在允许的 $Category 根目录内" $msg (New-DefaultOptions 'plan') @() ([ordered]@{path=$p;no_mutation_performed=$true}) 'abort_keep'
  }
  if($Category -eq 'tray' -and ([IO.Path]::GetDirectoryName($p).TrimEnd('\')).ToLowerInvariant() -ne ([IO.Path]::GetFullPath($ExpectedRoot).TrimEnd('\')).ToLowerInvariant()){
    Throw-BackendError 'path_outside_root' 'plan' "Tray 文件必须在 Tray 根目录顶层" "Tray file is outside approved Tray root (not top-level): $p" (New-DefaultOptions 'plan') @() ([ordered]@{path=$p;no_mutation_performed=$true}) 'abort_keep'
  }
  if(-not(Test-Path -LiteralPath $p -PathType Leaf)){Throw-BackendError 'file_missing' 'plan' "计划文件不存在：$p" "Planned file missing: $p" (New-DefaultOptions 'plan') @() ([ordered]@{path=$p;no_mutation_performed=$true}) 'replan'}
  $fi=Get-Item -LiteralPath $p -Force
  if(($fi.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){Throw-BackendError 'reparse_point_refused' 'plan' "拒绝处理重解析点文件：$p" "Reparse point refused: $p" (New-DefaultOptions 'plan') @() ([ordered]@{path=$p;no_mutation_performed=$true}) 'abort_keep'}
  return [ordered]@{name=$fi.Name;category=$Category;path=$p;size=$fi.Length;sha256=(Get-Sha256Lower $p)}
}

$command=if($script:Invocation -and $script:Invocation.Count -gt 0){[string]$script:Invocation[0]}else{''}
if(-not $command -or $command -in @('help','-h','--help')){Write-Output 's4ti-backend.ps1 doctor|list-tray|show|ownership|plan ... (see SKILL.md)';exit 0}
$o=$null;$script:ErrInfo=$null
try{
 $o=Parse-Options $script:Invocation
 $script:ErrInfo=$null
 if($command -eq 'doctor'){
  $issues=@();$manifestPath=Join-Path $script:SkillRoot 'backend\runtime.sha256';if(-not(Test-Path -LiteralPath $manifestPath)){throw 'runtime.sha256 missing'};$expected=@((ConvertFrom-Json ([IO.File]::ReadAllText($manifestPath,[Text.Encoding]::UTF8)))|ForEach-Object{$_});$matched=0;foreach($e in $expected){$p=Join-Path $script:SkillRoot ([string]$e.rel).Replace('/','\');if(Test-Path -LiteralPath $p -PathType Leaf){$h=(Get-Sha256Lower $p);if($h -eq ([string]$e.sha256).ToLower()){$matched++}else{$issues+="runtime hash mismatch: $($e.rel)"}}else{$issues+="runtime file missing: $($e.rel)"}};if($matched -ne $expected.Count){if($issues.Count -eq 0){$issues+='runtime manifest count mismatch'}}
  $data=$null;try{$data=Require-Roots $o}catch{$issues+=$_.Exception.Message}
  $res=[ordered]@{schema='s4ti-backend-result/1';operation='doctor';ok=($issues.Count -eq 0);backend_version=$script:RuntimeVersion;runtime_files=$expected.Count;runtime_hash_verified=$matched;windows=($env:OS -eq 'Windows_NT');powershell=$PSVersionTable.PSVersion.ToString();clr=[Environment]::Version.ToString();data=$data;issues=$issues}
  if($issues.Count){
    $res['code']='runtime_hash_mismatch';$res['stage']='doctor';$res['summary_zh']="技能运行时环境或路径检查未通过（$($issues.Count) 项）"
    $res['details']=@($issues|Select-Object -First 30|ForEach-Object{[ordered]@{issue=$_}});$res['details_total']=$issues.Count
    $res['state']=[ordered]@{no_mutation_performed=$true;runtime_hash_verified=$matched;runtime_files=$expected.Count}
    $res['options']=@((New-Opt 'abort_keep' '停止并检查安装/路径' '不修改任何游戏文件' '修复路径参数或技能运行时文件后重跑 doctor'));$res['recommended_option']='abort_keep'
  }
  Write-Result $res $o;if($issues.Count){exit 1}else{exit 0}
 }
 if($command -eq 'plan'){
  if(-not $o['ownership'] -or -not $o['out-dir']){Throw-BackendError 'missing_option_value' 'plan' 'plan 需要 --ownership 与 --out-dir 参数' 'plan requires --ownership <ownership.json> --out-dir <new dir>.' (New-DefaultOptions 'plan') @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'}
  $ownPath=[IO.Path]::GetFullPath([string]$o['ownership'])
  if(-not(Test-Path -LiteralPath $ownPath -PathType Leaf)){Throw-BackendError 'file_missing' 'plan' "找不到 ownership 文件：$ownPath" "Ownership file not found: $ownPath" (New-DefaultOptions 'plan') @() ([ordered]@{no_mutation_performed=$true}) 'replan'}
  $own=ConvertFrom-Json ([IO.File]::ReadAllText($ownPath,[Text.Encoding]::UTF8))
  if(-not $own.ok -or $own.operation -ne 'ownership'){Throw-BackendError 'invalid_ownership_file' 'plan' '输入的 ownership 文件不是成功的归属结果' 'Input is not a successful ownership result.' (New-DefaultOptions 'plan') @() ([ordered]@{no_mutation_performed=$true}) 'replan'}
  $modsRootFull=[IO.Path]::GetFullPath([string]$own.mods_root)
  $trayRootFull=[IO.Path]::GetFullPath([string]$own.tray_root)
  $outDir=[IO.Path]::GetFullPath([string]$o['out-dir'])
  $runJsonPath=Join-Path $outDir 'run.json'
  if(Test-Path -LiteralPath $runJsonPath -PathType Leaf){
    try{$existingRun=ConvertFrom-Json ([IO.File]::ReadAllText($runJsonPath,[Text.Encoding]::UTF8))}catch{Throw-BackendError 'run_dir_not_empty' 'plan' "输出目录已有无法识别的 run.json，为避免覆盖其他任务已拒绝：$outDir" "run.json in out-dir is not valid JSON; refusing overwrite: $outDir" (New-DefaultOptions 'plan') @() ([ordered]@{run_dir=$outDir;no_mutation_performed=$true}) 'abort_keep'}
    if($existingRun.status -eq 'completed'){Throw-BackendError 'run_dir_not_empty' 'plan' "该运行目录已完成过一次删除任务，请换一个全新的 --out-dir 目录：$outDir" "Run directory already completed a run; use a fresh --out-dir: $outDir" (New-DefaultOptions 'plan') @() ([ordered]@{run_dir=$outDir;no_mutation_performed=$true}) 'replan'}
  }
  $journalDefault=Join-Path $outDir 'recycle_journal.json'
  if(Test-Path -LiteralPath $journalDefault -PathType Leaf){
    try{$ej=ConvertFrom-Json ([IO.File]::ReadAllText($journalDefault,[Text.Encoding]::UTF8))}catch{$ej=$null}
    if($null -ne $ej -and $ej.status -in @('in_progress','stopped_on_failure','completed')){Throw-BackendError 'run_dir_not_empty' 'plan' "该输出目录已有回收日志记录，为避免混淆请换一个全新的 --out-dir：$outDir" "Run directory already contains a recycle journal; use a fresh --out-dir: $outDir" (New-DefaultOptions 'plan') @() ([ordered]@{run_dir=$outDir;no_mutation_performed=$true}) 'replan'}
  }

  $modActions=@()
  foreach($cand in @($own.exclusive_to_target_group)){$modActions+=Assert-PlanFile ([string]$cand.name) $modsRootFull 'mods'}

  $trayActions=@()
  if(-not $o['no-tray']){
    if(-not(Test-Path -LiteralPath $trayRootFull -PathType Container)){Throw-BackendError 'tray_files_missing' 'plan' "找不到 Tray 根目录：$trayRootFull" "Tray root not found: $trayRootFull" (New-DefaultOptions 'plan') @() ([ordered]@{tray_root=$trayRootFull;no_mutation_performed=$true}) 'replan'}
    $allTrayFiles=@(Get-ChildItem -LiteralPath $trayRootFull -File -Force -ErrorAction SilentlyContinue)
    $trayMap=@{}
    foreach($t in @($own.targets)){
      $srcPath=[string]$t.source;$hex=$null
      if($srcPath -and $srcPath -match '!(0x[0-9A-Fa-f]{16})\.'){$hex=$Matches[1]}
      elseif($t.id){try{$u=[Convert]::ToUInt64([string]$t.id);$hex=('0x{0:x16}' -f $u)}catch{$hex=$null}}
      $foundForTarget=@()
      if($hex){foreach($fi in $allTrayFiles){if($fi.Name -like "*!$hex.*"){$foundForTarget+=$fi;$trayMap[$fi.FullName.ToLowerInvariant()]=$fi}}}
      if($srcPath -and (Test-Path -LiteralPath $srcPath -PathType Leaf)){
        $srcFi=Get-Item -LiteralPath $srcPath -Force
        $foundForTarget+=$srcFi
        $trayMap[$srcFi.FullName.ToLowerInvariant()]=$srcFi
      }
      $hasTrayItem=@($foundForTarget|Where-Object{$_.Extension -ieq '.trayitem'}).Count -gt 0
      if(-not $hasTrayItem){Throw-BackendError 'tray_files_missing' 'plan' ("找不到角色 ID {0} 的 Tray 本体 .trayitem 文件，已停止生成计划" -f $t.id) "Planned .trayitem file missing for target id $($t.id)." (New-DefaultOptions 'plan') @([ordered]@{target_id=[string]$t.id}) ([ordered]@{target_id=[string]$t.id;no_mutation_performed=$true}) 'replan'}
    }
    foreach($k in @($trayMap.Keys|Sort-Object)){$fi=$trayMap[$k];$trayActions+=Assert-PlanFile $fi.FullName $trayRootFull 'tray'}
  }

  $warnings=@()
  if($modActions.Count -eq 0){$warnings+=@('no_exclusive_mods')}
  if(($modActions.Count + $trayActions.Count) -eq 0){
    Throw-BackendError 'empty_plan' 'plan' '本次没有任何可自动处理的独占 MOD 或 Tray 本体文件' 'Plan contains zero actionable files.' (New-DefaultOptions 'plan') @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'
  }

  if(-not(Test-Path -LiteralPath $outDir)){[void](New-Item -ItemType Directory -Path $outDir -Force)}
  $plan=[ordered]@{schema='s4ti-backend-cleanup-plan/1';created_at=[DateTime]::UtcNow.ToString('o');targets=$own.targets;environment=[ordered]@{mods_root=$modsRootFull;tray_root=$trayRootFull};actions=[ordered]@{tray=$trayActions;mods=$modActions};manual_retained=$own.manual_retained;dependency_only=$own.dependency_only;note='Only owner-backed exclusive .package files and the explicit target group Tray files are planned. Shared, ownerless dependencies and warning-named tuning packages are never auto-planned. Recycle only after explicit approval.'}
  if($warnings.Count){$plan['warnings']=$warnings}
  $planPath=Join-Path $outDir 'mods_plan.json'
  Write-Utf8 $planPath ((ConvertTo-Json -InputObject $plan -Depth 20)+[Environment]::NewLine)
  $runMeta=[ordered]@{schema='s4ti-run-meta/1';managed_by='s4ti-character-mods';status='planned';created_at=[DateTime]::UtcNow.ToString('o');run_dir=$outDir;warnings=$warnings;journal_path=$null}
  Write-Utf8 $runJsonPath ((ConvertTo-Json -InputObject $runMeta -Depth 10)+[Environment]::NewLine)
  $res=[ordered]@{schema='s4ti-backend-result/1';operation='plan';ok=$true;plan_path=$planPath;run_dir=$outDir;actionable_mods=$modActions.Count;actionable_tray=$trayActions.Count;actionable_bytes=[int64](($modActions|ForEach-Object{[int64]$_.size})|Measure-Object -Sum).Sum;manual_retained=@($own.manual_retained).Count;dependency_only=@($own.dependency_only).Count;warnings=$warnings}
  Write-Result $res $o;exit 0
 }
 if($command -notin @('list-tray','show','ownership')){Throw-BackendError 'unknown_command' 'args' "不支持的后端子命令：$command" "Unknown command: $command" (New-DefaultOptions $command) @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'}

 $roots=Require-Roots $o;Initialize-S4ti $roots.mods $roots.tray
 if($command -eq 'list-tray'){
  $lib=Get-Library $roots.tray;$ok=@($lib.Rows|Where-Object{$_.state -ne 'OPEN_FAILED'}).Count;$res=[ordered]@{schema='s4ti-backend-result/1';operation='list-tray';ok=($ok -eq $lib.Total -and $ok -gt 0);backend_version=$script:RuntimeVersion;tray_root=$roots.tray;mods_root=$roots.mods;total=$lib.Total;opened=$ok;items=$lib.Rows};Write-Result $res $o;exit 0
 }
 $lib=Get-Library $roots.tray
 if($command -eq 'show'){
  $it=Select-Tray $lib ([string]$o['name']) ([string]$o['id']);$t=New-Tracker;$refs=Get-RefProjection ($script:findCC.Invoke($t,[object[]]@($it)));$us=Get-UsageProjection (Invoke-UsageScan $t @($it));$idv=[string]$it.Metadata.Id
  foreach($u in $us){$u.directly_owned=([bool](@($u.distinct_owner_ids)|Where-Object{$_ -eq $idv}))}
  $direct=@($us|Where-Object{$_.directly_owned});$dep=@($us|Where-Object{-not $_.directly_owned});$paths=@($refs|Where-Object{$_.location -and $_.origin -in @('Custom','UserMods')}|ForEach-Object{$_.location}|Sort-Object -Unique)
  $res=[ordered]@{schema='s4ti-backend-result/1';operation='show';ok=$true;backend_version=$script:RuntimeVersion;tray=(Get-TrayProjection $it ([string]$it.FileName));summary=[ordered]@{resource_references=$refs.Count;physical_packages=$paths.Count;positive_package_rows=$us.Count;direct_owned_packages=$direct.Count;dependency_only_package_rows=$dep.Count};resource_references_detail=$refs;packages_direct=$direct;packages_dependency_only=$dep};Write-Result $res $o;exit 0
 }
 if($command -eq 'ownership'){
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $targets=@()
  foreach($sel in @($o.target)){
    if($sel -match '^\d+$'){$targets+=Select-Tray $lib '' ([string]$sel)}
    else{$targets+=Select-Tray $lib ([string]$sel) ''}
  }
  if($targets.Count -eq 0){Throw-BackendError 'missing_target' 'selector' 'ownership 需要至少一个 --target 角色名字或数字 ID' 'At least one --target name/id is required.' @((New-Opt 'select_other_target' '指定要查的角色 --target' '只改变查询目标' '重跑 ownership --target <名字或ID>'),(New-Opt 'abort_keep' '取消本次操作' '不做任何改动' '无需运行命令')) @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'}
  $engine=if($o['engine']){([string]$o['engine']).ToLowerInvariant()}else{'fast'}
  if($engine -notin @('fast','legacy')){Throw-BackendError 'invalid_engine' 'ownership' "--engine 只支持 fast 或 legacy，当前值：$engine" "Invalid --engine value: $engine" @((New-Opt 'abort_keep' '改用默认 fast 引擎重跑' 'fast 与 legacy 结果一致但更快' '去掉 --engine 参数重跑')) @() ([ordered]@{no_mutation_performed=$true}) 'abort_keep'}
  $targetIds=@($targets|ForEach-Object{[string]$_.Metadata.Id});$allIds=@($lib.Items|ForEach-Object{[string]$_.Metadata.Id});$remainingIds=@($allIds|Where-Object{$_ -notin $targetIds})
  if($engine -eq 'legacy'){
    $pos=@{};$own=@{}
    foreach($ti in $lib.Items){$tracker=New-Tracker;$us=Invoke-UsageScan $tracker @($ti);$tid=[string]$ti.Metadata.Id;foreach($u in $us){if($u.UsageCount -le 0){continue};$p=[string]$u.Name;if(-not $pos.ContainsKey($p)){$pos[$p]=New-Object 'System.Collections.Generic.HashSet[string]';$own[$p]=New-Object 'System.Collections.Generic.HashSet[string]'};[void]$pos[$p].Add($tid);foreach($ru in @($u.Contents)){foreach($ow in @($ru.Owners)){if($null -ne $ow -and [string]$ow.Metadata.Id -eq $tid){[void]$own[$p].Add($tid)}}}}}
  }else{
    . (Join-Path $PSScriptRoot 'fast-usage.ps1')
    $sets=Invoke-FastUsageSets $lib.Items $roots.mods
    $pos=$sets.pos;$own=$sets.own
  }
  $packages=@();foreach($p in @($pos.Keys|Sort-Object)){ $packages+=[ordered]@{name=$p;positive_trays=@($pos[$p]|Sort-Object);direct_owners=@($own[$p]|Sort-Object)} }
  $targetDirect=@($packages|Where-Object{@($_.direct_owners|Where-Object{$_ -in $targetIds}).Count -gt 0});$shared=@();$exclusive=@();$manual=@();$dependency=@()
  foreach($p in $targetDirect){$rp=@($p.positive_trays|Where-Object{$_ -in $remainingIds});$rd=@($p.direct_owners|Where-Object{$_ -in $remainingIds});if($rp.Count -gt 0 -or $rd.Count -gt 0){$p|Add-Member -NotePropertyName class -NotePropertyValue 'shared_with_remaining_trays' -Force;$shared+=$p;continue};if($p.name -match '(?i)donotdelete|globaltuning'){$p|Add-Member -NotePropertyName class -NotePropertyValue 'manual_retain_global_warning' -Force;$manual+=$p}else{$p|Add-Member -NotePropertyName class -NotePropertyValue 'exclusive_to_target_group' -Force;$exclusive+=$p}}
  foreach($p in $packages){if(-not(@($p.direct_owners|Where-Object{$_ -in $targetIds}).Count) -and @($p.positive_trays|Where-Object{$_ -in $targetIds}).Count){$p|Add-Member -NotePropertyName class -NotePropertyValue 'dependency_only_not_directly_owned' -Force;$dependency+=$p}}
  $per=@();foreach($tid in $targetIds){$matchedTarget=@($targets|Where-Object{[string]$_.Metadata.Id -eq $tid})[0];$per+=[ordered]@{id=$tid;name=[string]$matchedTarget.Metadata.Name;direct_package_count=@($packages|Where-Object{$_.direct_owners -contains $tid}).Count;source=[string]$matchedTarget.FileName}}
  $warnings=@();if($exclusive.Count -eq 0){$warnings+=@('no_exclusive_mods')}
  $sw.Stop()
  $res=[ordered]@{schema='s4ti-backend-result/1';operation='ownership';ok=$true;backend_version=$script:RuntimeVersion;mods_root=$roots.mods;tray_root=$roots.tray;tray_count=$lib.Total;target_count=$targetIds.Count;remaining_tray_count=$remainingIds.Count;targets=$per;summary=[ordered]@{target_direct_package_union=$targetDirect.Count;shared_with_remaining=$shared.Count;exclusive_to_target_group=$exclusive.Count;manual_retained=$manual.Count;dependency_only_rows=$dependency.Count};exclusive_to_target_group=$exclusive;manual_retained=$manual;dependency_only=$dependency;shared=$shared;packages=$packages;engine=$engine;elapsed_ms=$sw.ElapsedMilliseconds;warnings=$warnings};Write-Result $res $o;exit 0
 }
 throw "Unknown command: $command"
}catch{
  $info=$script:ErrInfo
  if($null -eq $info){
    $stage=if($command -eq 'ownership'){'ownership'}elseif($command -eq 'plan'){'plan'}elseif($command -eq 'doctor'){'doctor'}else{'cli'}
    $det=@()
    $curEx=$_.Exception
    $depth=0
    while($null -ne $curEx -and $depth -lt 6){
      $det+=[ordered]@{depth=$depth;exception=$curEx.GetType().FullName;message=$curEx.Message;stack=$curEx.StackTrace}
      $curEx=$curEx.InnerException
      $depth++
    }
    if($null -ne $script:FastStep){$det+=[ordered]@{fast_step=[string]$script:FastStep}}
    $info=@{code='unexpected_error';stage=$stage;summary_zh=("执行过程中出现意外情况：{0}" -f $_.Exception.Message);options=(New-DefaultOptions $command);details=$det;recommended_option='abort_keep';extra=@{no_mutation_performed=$true}}
  }
  $detList=@()
  if($null -ne $info.details){$detList=@($info.details)}
  $detTotal=$detList.Count
  $detSlice=if($detTotal -gt 30){@($detList[0..29])}else{$detList}
  $errRes=[ordered]@{schema='s4ti-backend-result/1';operation=$command;ok=$false;error=$_.Exception.Message;backend_version=$script:RuntimeVersion;code=[string]$info.code;stage=[string]$info.stage;summary_zh=[string]$info.summary_zh;details=$detSlice;details_total=$detTotal;state=$null;options=$info.options;recommended_option=[string]$info.recommended_option}
  $stateObj=[ordered]@{no_mutation_performed=$true}
  if($null -ne $info.extra){
    $ex=$info.extra
    if($ex -is [System.Collections.IDictionary]){
      foreach($k in $ex.Keys){if($k -ne 'no_mutation_performed' -and $k -ne 'candidates'){$stateObj[$k]=$ex[$k]};if($k -eq 'candidates'){$errRes['candidates']=$ex[$k]}}
    }else{
      foreach($p in $ex.PSObject.Properties){if($p.Name -notin @('no_mutation_performed','candidates')){$stateObj[$p.Name]=$p.Value};if($p.Name -eq 'candidates'){$errRes['candidates']=$p.Value}}
    }
  }
  $errRes.state=$stateObj
  Write-Result $errRes $o
  exit 1
}