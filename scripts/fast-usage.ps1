# Fast usage engine for s4ti-backend.ps1 (dot-sourced in script scope after Initialize-S4ti).
# Runs S4TI's CollectResources sequentially on the calling thread for each character (avoiding
# non-thread-safe ProtoBuffer ProtoFactory / TrayItemContentCache static state inside Parallel.For),
# unions SearchLists once for BuildPackageList, then runs unmodified Pass2 + BuildUsageList per
# character on cloned ResourceKeyRef lists filtered to that character's SearchLists.
# No DLL patching, no parallel parsing threads, exact same usage rules.

$script:FastFilterCSharp = @"
using System;
using System.Collections;
using System.Collections.Generic;
using System.Reflection;

public static class S4tiFastUsageFilter
{
    private static MethodInfo _cloneMethod;
    private static FieldInfo _parentField;
    private static FieldInfo _depsField;
    private static MemberAccessor _keyAcc;
    private static MemberAccessor _keyTypeAcc;
    private static MemberAccessor _keyGroupAcc;
    private static MemberAccessor _keyInstAcc;

    private sealed class MemberAccessor
    {
        public PropertyInfo Prop;
        public FieldInfo Field;
        public object Get(object obj)
        {
            if (obj == null) return null;
            return Prop != null ? Prop.GetValue(obj, null) : Field.GetValue(obj);
        }
    }

    private static MemberAccessor MakeAccessor(Type type, string name)
    {
        if (type == null) return null;
        var ma = new MemberAccessor();
        ma.Prop = type.GetProperty(name, BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
        if (ma.Prop == null) ma.Field = type.GetField(name, BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
        return ma;
    }

    public static void Init(Type refType, object sampleRef)
    {
        _cloneMethod = typeof(object).GetMethod("MemberwiseClone", BindingFlags.Instance | BindingFlags.NonPublic);
        _parentField = refType.GetField("_parent", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
        _depsField = refType.GetField("_dependencyReferences", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
        _keyAcc = MakeAccessor(refType, "Key");
        if (sampleRef != null && _keyAcc != null)
        {
            object k = _keyAcc.Get(sampleRef);
            if (k != null)
            {
                Type kt = k.GetType();
                _keyTypeAcc = MakeAccessor(kt, "Type");
                _keyGroupAcc = MakeAccessor(kt, "Group");
                _keyInstAcc = MakeAccessor(kt, "Instance");
            }
        }
    }

    private static HashSet<ulong> ToSet(ulong[] values)
    {
        return values == null ? new HashSet<ulong>() : new HashSet<ulong>(values);
    }

    public static void FilterInto(
        object[] refs,
        IList outputList,
        ulong[] casParts,
        ulong[] skinTones,
        ulong[] aspir,
        ulong[] traits,
        ulong[] lotTraits,
        ulong[] presets,
        ulong[] faceSliders,
        ulong[] bodySliders,
        ulong[] objects,
        object[] resourceKeys)
    {
        HashSet<ulong> cas = ToSet(casParts);
        HashSet<ulong> skin = ToSet(skinTones);
        HashSet<ulong> asp = ToSet(aspir);
        HashSet<ulong> tr = ToSet(traits);
        HashSet<ulong> lot = ToSet(lotTraits);
        HashSet<ulong> pr = ToSet(presets);
        HashSet<ulong> fs = ToSet(faceSliders);
        HashSet<ulong> bs = ToSet(bodySliders);
        HashSet<ulong> ob = ToSet(objects);
        object[] rk = resourceKeys ?? new object[0];

        for (int i = 0; i < refs.Length; i++)
        {
            object item = refs[i];
            object keyObj = _keyAcc.Get(item);
            if (keyObj == null) continue;
            uint typeVal = Convert.ToUInt32(_keyTypeAcc.Get(keyObj));
            bool match = false;

            switch (typeVal)
            {
                case 55242443u: // CASPART
                    match = cas.Contains(Convert.ToUInt64(_keyInstAcc.Get(keyObj)));
                    break;
                case 55867754u: // SKINTONE
                    match = skin.Contains(Convert.ToUInt64(_keyInstAcc.Get(keyObj)));
                    break;
                case 1415235194u: // DATA
                    {
                        uint g = Convert.ToUInt32(_keyGroupAcc.Get(keyObj));
                        ulong inst = Convert.ToUInt64(_keyInstAcc.Get(keyObj));
                        match = (g == 2161773u && asp.Contains(inst)) || (g == 6282508u && tr.Contains(inst)) || (g == 1935269u && lot.Contains(inst));
                    }
                    break;
                case 2635774068u: // SCPT
                    match = pr.Contains(Convert.ToUInt64(_keyInstAcc.Get(keyObj)));
                    break;
                case 3321263678u: // SMOD
                    match = fs.Contains(Convert.ToUInt64(_keyInstAcc.Get(keyObj))) || bs.Contains(Convert.ToUInt64(_keyInstAcc.Get(keyObj)));
                    break;
                case 832458525u: // OBJCATALOG
                    match = ob.Contains(Convert.ToUInt64(_keyInstAcc.Get(keyObj)));
                    break;
                default:
                    match = Array.IndexOf(rk, keyObj) >= 0;
                    break;
            }

            if (match)
            {
                object clone = _cloneMethod.Invoke(item, null);
                if (_parentField != null) _parentField.SetValue(clone, null);
                if (_depsField != null) _depsField.SetValue(clone, null);
                outputList.Add(clone);
            }
        }
    }
}
"@

function Initialize-FastUsageFilterType {
  if(-not ('S4tiFastUsageFilter' -as [type])){
    Add-Type -TypeDefinition $script:FastFilterCSharp -Language CSharp -ErrorAction Stop
  }
}

function Invoke-FastUsageSets($Items, [string]$ModsRoot) {
  Initialize-FastUsageFilterType
  $itemList = @($Items)
  if($itemList.Count -eq 0){ return @{pos=@{};own=@{}} }
  $trayArr = [Array]::CreateInstance($script:ui, $itemList.Count)
  for($i=0; $i -lt $itemList.Count; $i++){ $trayArr.SetValue($itemList[$i], $i) }

  $tracker = New-Tracker
  $mCollectOne = $script:trackerType.GetMethod('CollectResources', $script:Flags)
  $mBuild = $script:trackerType.GetMethod('BuildPackageList', $script:Flags)
  $mPass2 = $script:trackerType.GetMethod('Pass2', $script:Flags)
  $mBuildUsage = $script:trackerType.GetMethod('BuildUsageList', $script:Flags)
  foreach($m in @($mCollectOne,$mBuild,$mPass2,$mBuildUsage)){ if($null -eq $m){ throw 'fast engine: required CCTracker4 internal method not found' } }
  if($mCollectOne.GetParameters().Count -ne 3){ throw "fast engine: unexpected CollectResources parameter count: $($mCollectOne.GetParameters().Count)" }

  $slType = $mBuildUsage.GetParameters()[2].ParameterType.GetElementType()
  $slProps = @{}
  foreach($n in @('CASParts','SkinTones','SimAspirations','SimTraits','LotTraits','CASPresets','FaceSliders','BodySliders','Objects','ResourceKeys')){
    $slProps[$n] = $slType.GetProperty($n, $script:Flags)
    if($null -eq $slProps[$n]){ throw "fast engine: SearchLists property missing: $n" }
  }

  $customFolders = [string[]]@($ModsRoot)
  $token = [Threading.CancellationToken]::None
  $keysAll = $trayArr
  $colls = New-Object object[] $itemList.Count

  # Sequential CollectResources on the calling thread: ProtoBuffer ProtoFactory and
  # TrayItemContentCache._lastTrayItem are only ever touched by one thread.
  $script:FastStep = 'collect_seq'
  for($i=0; $i -lt $itemList.Count; $i++){
    $script:FastStep = "collect_seq_index_$i"
    $colls[$i] = $mCollectOne.Invoke($tracker, [object[]]@($itemList[$i], $token, $null))
  }

  $script:FastStep = 'union_search_lists'
  $u64Props = @('CASParts','SkinTones','SimAspirations','SimTraits','CASPresets','FaceSliders','BodySliders','Objects','LotTraits')
  $u64Lists = @{}
  foreach($n in $u64Props){ $u64Lists[$n] = New-Object 'System.Collections.Generic.List[uint64]' }
  $rkType = $slProps['ResourceKeys'].PropertyType.GetElementType()
  $rkList = New-Object System.Collections.ArrayList
  for($i=0; $i -lt $colls.Count; $i++){
    $c = $colls[$i]
    if($null -eq $c){ continue }
    foreach($n in $u64Props){
      $vals = $slProps[$n].GetValue($c, $null)
      if($null -ne $vals){ foreach($v in $vals){ $u64Lists[$n].Add([uint64]$v) } }
    }
    $rks = $slProps['ResourceKeys'].GetValue($c, $null)
    if($null -ne $rks){ foreach($r in $rks){ [void]$rkList.Add($r) } }
  }
  $slAll = [Activator]::CreateInstance($slType)
  foreach($n in $u64Props){
    $a = [uint64[]]$u64Lists[$n].ToArray()
    [Array]::Sort($a)
    $d = New-Object 'System.Collections.Generic.List[uint64]'
    for($k=0; $k -lt $a.Length; $k++){ if($k -eq 0 -or $a[$k] -ne $a[$k-1]){ $d.Add($a[$k]) } }
    $final = [uint64[]]$d.ToArray()
    $slProps[$n].SetValue($slAll, $final, $null)
  }
  $tmpRk = [Array]::CreateInstance($rkType, $rkList.Count)
  for($k=0; $k -lt $rkList.Count; $k++){ $tmpRk.SetValue($rkList[$k], $k) }
  [Array]::Sort($tmpRk)
  $dedupRk = New-Object System.Collections.ArrayList
  for($k=0; $k -lt $tmpRk.Length; $k++){
    if($k -eq 0 -or -not [object]::Equals($tmpRk.GetValue($k-1), $tmpRk.GetValue($k))){ [void]$dedupRk.Add($tmpRk.GetValue($k)) }
  }
  $rkFinal = [Array]::CreateInstance($rkType, $dedupRk.Count)
  for($k=0; $k -lt $dedupRk.Count; $k++){ $rkFinal.SetValue($dedupRk[$k], $k) }
  $slProps['ResourceKeys'].SetValue($slAll, $rkFinal, $null)

  $script:FastStep = 'build_package_list'
  $baseList = $mBuild.Invoke($tracker, [object[]]@($customFolders, $slAll, $token))
  if($null -eq $baseList -or $baseList.Count -eq 0){ $script:FastStep = 'completed'; return @{pos=@{};own=@{}} }

  $refType = $mBuildUsage.GetParameters()[0].ParameterType.GetGenericArguments()[0]
  $listType = [Type]::GetType('System.Collections.Generic.List`1').MakeGenericType(@($refType))
  [S4tiFastUsageFilter]::Init($refType, $baseList[0])
  [object[]]$baseObjArr = $baseList.ToArray()

  $pos=@{}; $own=@{}
  $script:FastStep = 'per_item_loop'
  for($i=0; $i -lt $itemList.Count; $i++){
    $sl = $colls[$i]
    if($null -eq $sl){ continue }
    $list = [Activator]::CreateInstance($listType)
    $rkObj = $slProps['ResourceKeys'].GetValue($sl, $null)
    [object[]]$rkArr = if($null -ne $rkObj){ $rkObj }else{ @() }

    [S4tiFastUsageFilter]::FilterInto(
      $baseObjArr,
      [System.Collections.IList]$list,
      [System.UInt64[]]($slProps['CASParts'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['SkinTones'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['SimAspirations'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['SimTraits'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['LotTraits'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['CASPresets'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['FaceSliders'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['BodySliders'].GetValue($sl, $null)),
      [System.UInt64[]]($slProps['Objects'].GetValue($sl, $null)),
      $rkArr
    )

    $script:FastStep = "pass2_index_$i"
    [void]$mPass2.Invoke($tracker, [object[]]@($list, [Threading.CancellationToken]::None))
    $keysOne = [Array]::CreateInstance($script:ui, 1); $keysOne.SetValue($keysAll[$i], 0)
    $slsOne = [Array]::CreateInstance($slType, 1); $slsOne.SetValue($sl, 0)
    $script:FastStep = "build_usage_index_$i"
    $ru = $mBuildUsage.Invoke($tracker, [object[]]@($list, $keysOne, $slsOne, $customFolders, [Threading.CancellationToken]::None))

    $tid = [string]$itemList[$i].Metadata.Id
    foreach($u in @($ru)){
      if($null -eq $u -or [int]$u.UsageCount -le 0){ continue }
      $p = [string]$u.Name
      if(-not $pos.ContainsKey($p)){
        $pos[$p] = New-Object 'System.Collections.Generic.HashSet[string]'
        $own[$p] = New-Object 'System.Collections.Generic.HashSet[string]'
      }
      [void]$pos[$p].Add($tid)
      foreach($r in @($u.Contents)){
        foreach($ow in @($r.Owners)){
          if($null -ne $ow -and [string]$ow.Metadata.Id -eq $tid){ [void]$own[$p].Add($tid) }
        }
      }
    }
  }
  $script:FastStep = 'completed'
  return @{pos=$pos;own=$own}
}
