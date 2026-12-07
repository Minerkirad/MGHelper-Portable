$script:BridgeEngineRevision='2026.12.07-launchers.1'
function BridgeHome {
 if((Split-Path $PSScriptRoot -Leaf) -eq 'Engine'){return Split-Path $PSScriptRoot -Parent}
 return $PSScriptRoot
}
function ResourceBody([byte[]]$raw){
 if($raw.Length -lt 16){throw 'Truncated RSC resource'}
 $body=[byte[]]::new($raw.Length-16)
 [Buffer]::BlockCopy($raw,16,$body,0,$body.Length)
 return ,$body
}
$ErrorActionPreference='Stop'
function SaveJson($value,$path){
 $path=[IO.Path]::GetFullPath($path)
 $tmp=$path+'.new-'+[guid]::NewGuid().ToString('N')
 $attributes=$null;$changed=$false
 try{
  [IO.File]::WriteAllText($tmp,($value|ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
  if([IO.File]::Exists($path)){
   $attributes=[IO.File]::GetAttributes($path)
   if($attributes -band [IO.FileAttributes]::ReadOnly){
    [IO.File]::SetAttributes($path,($attributes -band (-bnot [IO.FileAttributes]::ReadOnly)));$changed=$true
   }
  }
  for($attempt=0;;$attempt++){
   try{[IO.File]::Move($tmp,$path,$true);break}catch{
    $code=$_.Exception.GetBaseException().HResult -band 0xffff
    if($attempt -ge 4 -or $code -notin @(5,32,33)){throw}
    Start-Sleep -Milliseconds 150
   }
  }
 }catch{
  throw "Не удалось сохранить JSON: $path. Закрой программы, использующие этот файл, и проверь доступ к папке. Причина: $($_.Exception.GetBaseException().Message)"
 }finally{
  if($changed -and [IO.File]::Exists($path)){[IO.File]::SetAttributes($path,$attributes)}
  if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)}
 }
}
function EnableStableHashRoot([string]$root){
 if(-not $root){return}
 if(-not $script:stableHashCache){$script:stableHashCache=@{}}
 $script:stableHashRoots=@($script:stableHashRoots|Where-Object {$_})+([IO.Path]::GetFullPath($root).TrimEnd('\')+'\')
}
function CloseStableHashCache {
 if($script:stableHashCache){foreach($entry in $script:stableHashCache.Values){$entry.Stream.Dispose()}}
 $script:stableHashCache=@{};$script:stableHashRoots=@()
}
function ReleaseStableHashFile($p){
 $path=[IO.Path]::GetFullPath($p)
 if($script:stableHashCache -and $script:stableHashCache.ContainsKey($path)){$script:stableHashCache[$path].Stream.Dispose();$script:stableHashCache.Remove($path)}
}
function FileHash($p,[switch]$Uncached){
 $path=[IO.Path]::GetFullPath($p);$stable=$false
 foreach($root in $script:stableHashRoots){if($root -and $path.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)){$stable=$true;break}}
 if($Uncached -or -not $stable){return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash}
 if($script:stableHashCache.ContainsKey($path)){return $script:stableHashCache[$path].Hash}
 # Reuse a digest only while Windows denies writes, deletion and renaming of
 # the same open file. Length/timestamps alone are not a safe hash cache.
 $stream=[IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read,1MB,[IO.FileOptions]::SequentialScan)
 try{$sha=[Security.Cryptography.SHA256]::Create();try{$hash=[Convert]::ToHexString($sha.ComputeHash($stream))}finally{$sha.Dispose()};$script:stableHashCache[$path]=[pscustomobject]@{Stream=$stream;Hash=$hash};return $hash}catch{$stream.Dispose();throw}
}
function ResolveMiamiSource([string]$selected,[string]$settingsFolder,[string[]]$alternatives=@()){
 $stateFile=Join-Path $settingsFolder 'install_state.json';$state=$null;$toc=$null
 if(Test-Path -LiteralPath $stateFile){$state=Get-Content -LiteralPath $stateFile -Raw|ConvertFrom-Json}
 $tocFile=Join-Path $settingsFolder 'update_rpf_toc.json'
 if(Test-Path -LiteralPath $tocFile){try{$toc=Get-Content -LiteralPath $tocFile -Raw|ConvertFrom-Json}catch{}}
 $expected=([string]$state.PostInstallSha256).Trim();$checked=[Collections.Generic.List[object]]::new()
 $candidates=@($selected)
 if($toc.Path -and [IO.Path]::IsPathRooted([string]$toc.Path) -and [IO.Path]::GetFileName([string]$toc.Path) -ieq 'update.rpf' -and [IO.Path]::GetFileName((Split-Path ([string]$toc.Path) -Parent)) -ieq 'update'){$candidates+=Split-Path (Split-Path ([string]$toc.Path) -Parent) -Parent}
 $candidates+=@($alternatives)
 foreach($root in @($candidates|Where-Object {$_}|Select-Object -Unique)){
  $file=Join-Path $root 'update\update.rpf';if(-not(Test-Path -LiteralPath $file -PathType Leaf)){continue}
  $stream=$null
  try{
   # Deny concurrent writers while computing this installation's fingerprint.
   $stream=[IO.File]::Open($file,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
   $hash=(Get-FileHash -InputStream $stream -Algorithm SHA256).Hash
  }catch{if($root -eq $selected){throw "Не удалось прочитать источник Miami. Закрой установку/обновление Miami и повтори запуск. Файл: $file. Причина: $($_.Exception.Message)"};continue}
  finally{if($stream){$stream.Dispose()}}
  $checked.Add([pscustomobject]@{Root=[IO.Path]::GetFullPath($root);File=$file;Hash=$hash;Bytes=(Get-Item -LiteralPath $file).Length})
  if(-not $expected -or $hash -ieq $expected){return [pscustomobject]@{Status=$(if(-not $expected){'NoReceiptHash'}elseif($selected -and [IO.Path]::GetFullPath($root) -ieq [IO.Path]::GetFullPath($selected)){'Matched'}else{'CorrectedSourcePath'});SourceGta=[IO.Path]::GetFullPath($root);ExpectedHash=$expected;ActualHash=$hash;MiamiRecordedPath=$toc.Path;Checked=@($checked.ToArray())}}
 }
 return [pscustomobject]@{Status='Mismatch';SourceGta=$selected;ExpectedHash=$expected;ActualHash=$(if($checked.Count){$checked[0].Hash}else{''});MiamiRecordedPath=$toc.Path;Checked=@($checked.ToArray())}
}
function BytesHash($b){[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]]$b))}
function SameBytes($a,$b){[MiamiRoBytes]::Same([byte[]]$a,[byte[]]$b)}
function RememberKnownHashes($targets,$targetsFile){
 try{
  $list=@(Get-Content -Raw $targetsFile|ConvertFrom-Json);$changed=$false
  foreach($e in $list){$t=$targets[$e.Name];if(-not $t -or -not $t.Hash){continue};if($t.Hash -notin @($e.KnownHashes)){$e.KnownHashes=@($e.KnownHashes)+$t.Hash;$changed=$true}}
  if($changed){SaveJson @($list) $targetsFile}
 }catch{Write-Host "Не удалось записать известные хеши в targets.json: $($_.Exception.Message)" -ForegroundColor Yellow}
}
function AssertStopped {
 $procs=@(Get-Process -ErrorAction SilentlyContinue|Where-Object ProcessName -match '(?i)^GTA(?:5|V)|majestic|^RussiaOnline$|^Miami(?: Graphics|Graphics)?$')
 $game=@($procs|Where-Object ProcessName -match '(?i)^GTA(?:5|V)')
 if($game.Count){throw 'Закрой игру GTA и запусти батник ещё раз.'}
 $launcher=@($procs|Where-Object ProcessName -match '(?i)majestic|^RussiaOnline$')
 if($launcher.Count){
  throw 'Закрой игру, Majestic Launcher и Россия Онлайн (RussiaOnline) полностью, включая трей, и запусти батник ещё раз.'
 }
 if(@($procs|Where-Object ProcessName -match '(?i)^Miami(?: Graphics|Graphics)?$').Count){throw 'Закрой Miami Graphics полностью, включая трей, затем повтори установку.'}
}
function Payload($h,$toc,$path){
 if(-not $script:tocIndexes){$script:tocIndexes=[Collections.Generic.Dictionary[object,object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)}
 if(-not $script:nestedTocs){$script:nestedTocs=[Collections.Generic.Dictionary[object,object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)}
 function IndexToc($t){
  if(-not $script:tocIndexes.ContainsKey($t)){$ix=@{};foreach($item in $t.Items){$ix[$item.Path]=$item};$script:tocIndexes[$t]=$ix}
  return $script:tocIndexes[$t]
 }
 while($path -match '^(.*?\.rpf)/(.+)$'){
  $outerName=$Matches[1];$path=$Matches[2]
  $outer=(IndexToc $toc)[$outerName]
  if(-not $outer){return $null}
  if(-not $script:nestedTocs.ContainsKey($outer)){$script:nestedTocs[$outer]=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadNested($h,$outer)}
  $toc=$script:nestedTocs[$outer]
 }
 $entry=(IndexToc $toc)[$path]
 if(-not $entry){return $null}
 return ,([MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($h,$toc,$entry))
}
function ReadPayload($file,$name,$path){
 $h=[IO.File]::OpenHandle($file,'Open','Read','Read')
 try{$t=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($h,$name);return ,(Payload $h $t $path)}finally{$h.Dispose()}
}
function RpfInnerHashes($bytes,$name){
 if($null -eq $bytes){return $null}
 $tmp=Join-Path $env:TEMP ('miami-ov-'+[guid]::NewGuid().ToString('N')+'.rpf')
 [IO.File]::WriteAllBytes($tmp,$bytes)
 try{
  $h=[IO.File]::OpenHandle($tmp,'Open','Read','Read')
  try{
   $t=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($h,$name)
   $out=[Collections.Generic.Dictionary[string,string]]::new()
   foreach($i in $t.Items){
    $b=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($h,$t,$i)
    $hash=$null
    if($i.Resource -and $b.Length -gt 16 -and [Text.Encoding]::ASCII.GetString($b,0,4) -eq 'RSC7'){
     try{
      $headerHash=BytesHash ([byte[]]$b[0..15])
      $bodyHash=BytesHash ([CodeWalker.GameFiles.ResourceBuilder]::Decompress((ResourceBody $b)))
      $hash='RSC7|'+$headerHash+'|'+$bodyHash
     }catch{}
    }
    if(-not $hash){$hash='RAW|'+(BytesHash $b)}
    $out[$i.Path]=$hash
   }
   return ,$out
  }finally{$h.Dispose()}
 }finally{Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue}
}
function OverlayContentSame($oldBytes,$newBytes,$name){
 if($null -eq $oldBytes -or $null -eq $newBytes){return $false}
 try{
  $a=RpfInnerHashes $oldBytes $name;$b=RpfInnerHashes $newBytes $name
  if($a.Count -ne $b.Count){return $false}
  foreach($k in $a.Keys){if(-not $b.ContainsKey($k)){return $false};if($a[$k] -ne $b[$k]){return $false}}
  return $true
 }catch{return $false}
}
function IsMajesticOnly($p){
 $p=([string]$p).Replace('\','/').ToLowerInvariant()
 if($p -match '\.(ymap|ytyp|ybn|ymf)$'){return $true}
 if($null -eq $script:majesticOnlyPaths){$script:majesticOnlyPaths=@(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'majestic-only-paths.json') -Raw|ConvertFrom-Json)}
 foreach($path in $script:majesticOnlyPaths){if($p -eq $path -or $p.StartsWith($path+'/')){return $true}}
 return $false
}
function IsArmorEntry($path){return $path -match '(^|/)mp_[mf]_freemode_01_[^/]+/task_(?:\d{3}_u\.ydd|diff_\d{3}_[a-z]_uni\.ytd)$'}
function IsSupported($p){
 if(IsArmorEntry $p){return $false}
 if(IsMajesticOnly $p){return $false}
 if($p -match '(?i)medic|jewel'){return $false}
 if($p -eq 'x64/patch/data/cdimages/scaleform_minimap.rpf/minimap.gfx'){return $true}
 if($config.KeepCustomMinimap -and $p -match '(?i)minimap|radar|mapzoom'){return $false}
 if($p -match '\.(ytd|gfx)$'){return $true}
 if($p -match '^x64/data/(effects/(vfxvehicleinfo|vfxpedinfo|vfxinteriorinfo|lensartefacts|vfxfogvolumeinfo|vfxregioninfo)|metadata/explosion)\.ymt$'){return $true}
 if($p -match '^x64/patch/data/effects/ptfx(?:_hi|_lo)?\.rpf/core\.ypt$'){return $true}
 if($p -match '^x64/audio/config/(sounds\.dat54|categories\.dat22)\.rel$'){return $true}
 if($p -match '^common/data/(visualsettings\.dat|materials/procedural\.meta|cloudkeyframes\.xml)$'){return $true}
 if($p -match '^common/data/effects/(decals|decals_cs|wheelfx|bloodfx|entityfx|weaponfx|firefx|liquidfx|ptxclipregions)\.dat$'){return $true}
 if($p -match '^common/data/(branchbend_maxshadersetting|branchbend_windsettings|fragment|grasslodsettings|grassshadowlodsettings|terraintessellation)\.xml$'){return $true}
 if($p -match '^common/data/timecycle/timecycle_mods_[1-4]\.xml$'){return $true}
 return $false
}
function InitializeFastRpfCompare {
 if('MiamiRoStoredCompare' -as [type]){return}
 Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Buffers;
using Microsoft.Win32.SafeHandles;
public static class MiamiRoStoredCompare {
 static void ReadExactly(SafeFileHandle h,byte[] buffer,int count,long offset){
  int done=0;while(done<count){int n=RandomAccess.Read(h,buffer.AsSpan(done,count-done),offset+done);if(n==0)throw new EndOfStreamException("Truncated archive while comparing");done+=n;}
 }
 public static bool Equal(SafeFileHandle a,long atA,SafeFileHandle b,long atB,long size){
  if(atA<0||atB<0||size<0)throw new InvalidDataException("Invalid archive range");
  if(size==0)return true;
  int block=(int)Math.Min(4*1024*1024L,size);
  byte[] x=ArrayPool<byte>.Shared.Rent(block),y=ArrayPool<byte>.Shared.Rent(block);
  try{for(long n=0;n<size;n+=block){int count=(int)Math.Min(block,size-n);ReadExactly(a,x,count,atA+n);ReadExactly(b,y,count,atB+n);if(!x.AsSpan(0,count).SequenceEqual(y.AsSpan(0,count)))return false;}return true;}
  finally{ArrayPool<byte>.Shared.Return(x);ArrayPool<byte>.Shared.Return(y);}
 }
}
'@
}
function CompareSourceTree($dh,$dt,$ch,$ct,$prefix,$rows){
 InitializeFastRpfCompare
 $index=@{};if($ct){foreach($i in $ct.Items){$index[$i.Path]=$i}}
 foreach($i in $dt.Items){
  $j=$index[$i.Path];$p=$prefix+$i.Path
  if($i.IsArchive){
   # Most DLC containers are byte-identical to clean GTA. Compare such a
   # container once instead of opening and reading every texture inside it.
   if($j -and $j.IsArchive -and $i.Name -ceq $j.Name -and $i.Size -eq $j.Size -and -not $i.Compressed -and -not $j.Compressed -and -not $i.Encrypted -and -not $j.Encrypted){
    $identical=$false
    try{
     $identical=[MiamiRoStoredCompare]::Equal($dh,$i.At,$ch,$j.At,$i.Size)
    }catch{}
    if($identical){$script:unchangedContainers++;continue}
   }
   $dn=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadNested($dh,$i)
   $cn=if($j -and $j.IsArchive){[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadNested($ch,$j)}else{$null}
   CompareSourceTree $dh $dn $ch $cn ($p+'/') $rows
  }else{
   $script:scannedLeaves++
   if($script:scannedLeaves % 500 -eq 0){Write-Host "Просмотрено записей источника: $script:scannedLeaves"}
   if((IsArmorEntry $p) -or (IsMajesticOnly $p)){$rows.Add([pscustomobject]@{Path=$p;Status='Ignored';Supported=$false});continue}
   # No clean entry means added: do not read payloads that may never transfer.
   if(-not $j){$rows.Add([pscustomobject]@{Path=$p;Status='Added';Supported=(IsSupported $p)});continue}
   $sameMetadata=$i.Resource -eq $j.Resource -and $i.Size -eq $j.Size -and $i.SystemFlags -eq $j.SystemFlags -and $i.GraphicsFlags -eq $j.GraphicsFlags -and $i.Uncompressed -eq $j.Uncompressed -and $i.Encrypted -eq $j.Encrypted -and $i.Compressed -eq $j.Compressed -and $i.Name -ceq $j.Name -and $dt.Aes -eq $ct.Aes
   if($sameMetadata){
    # RpfReader normalizes the first 16 resource bytes from these TOC flags.
    $skip=if($i.Resource){16L}else{0L}
    if($i.Size -ge $skip -and [MiamiRoStoredCompare]::Equal($dh,($i.At+$skip),$ch,($j.At+$skip),($i.Size-$skip))){$script:storedEqualLeaves++;continue}
   }
   $a=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($dh,$dt,$i)
   $b=if($j){[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($ch,$ct,$j)}else{$null}
   if(-not (SameBytes $a $b)){$rows.Add([pscustomobject]@{Path=$p;Status=$(if($j){'Changed'}else{'Added'});Supported=(IsSupported $p)})}
  }
 }
 if($ct){$di=@{};foreach($i in $dt.Items){$di[$i.Path]=$true};foreach($j in $ct.Items){if(-not $di.ContainsKey($j.Path)){$rows.Add([pscustomobject]@{Path=$prefix+$j.Path;Status='Removed';Supported=$false})}}}
}
function BuildArchive($name,$source,$dest,$changes,$stage){
 Copy-Item -LiteralPath $source -Destination $dest
 if(-not $changes.Count){return}
 New-Item -ItemType Directory -Force $stage|Out-Null
 $actions=[Collections.Generic.List[MiamiGraphics.Core.Parser.PatchAction]]::new()
 foreach($kv in $changes.GetEnumerator()){
  $fn='payload-'+$actions.Count+'.bin';[IO.File]::WriteAllBytes((Join-Path $stage $fn),$kv.Value)
  $a=[MiamiGraphics.Core.Parser.PatchAction]::new();$a.Type=[MiamiGraphics.Core.Parser.ActionType]::Import
  $a.TargetPath=$kv.Key;$a.SourcePath=$fn;$a.Size=$kv.Value.Length;$a.Sha256=(BytesHash $kv.Value).ToLowerInvariant();$a.PreserveAsIs=$true
  $a.IsWholeReplaceNestedRpf=$kv.Key.EndsWith('.rpf');$actions.Add($a)
 }
 $engine=[MiamiGraphics.Core.Injector.RpfInjectEngine]::new($stage)
 if(-not $engine.InjectSmartRebuild($dest,$actions,$stage)){throw $engine.LastError}
}
function SealArchive($dest,$name,$size){
 $r=[CodeWalker.GameFiles.RpfFile]::new($dest,$name);$r.ScanStructure($null,$null)
 if((Get-Item -LiteralPath $dest).Length -gt $size){
  function OpenTree($n){foreach($c in $n.Children){OpenTree $c};[CodeWalker.GameFiles.RpfFile]::SetEncryptionType($n,[CodeWalker.GameFiles.RpfEncryption]::OPEN)}
  OpenTree $r;$r=[CodeWalker.GameFiles.RpfFile]::new($dest,$name);$r.ScanStructure($null,$null)
  $required=$r.GetDefragmentedFileSize($true);if($required -gt $size){throw "Архив $name не помещается: нужно $required байт, доступно $size. Эта сборка не совместима с текущим лимитом РО. Установка отменена."}
  [CodeWalker.GameFiles.RpfFile]::Defragment($r,$null,$true)
  $r=[CodeWalker.GameFiles.RpfFile]::new($dest,$name);$r.ScanStructure($null,$null)
 }
 [CodeWalker.GameFiles.RpfFile]::SetEncryptionType($r,[CodeWalker.GameFiles.RpfEncryption]::OPEN)
 if((Get-Item -LiteralPath $dest).Length -gt $size){throw 'Archive size overflow'}
 $f=[IO.File]::Open($dest,'Open','ReadWrite','None');try{$f.SetLength($size)}finally{$f.Dispose()}
 if(-not [MiamiGraphics.Core.Injector.ArchiveFixer]::Fix($dest)){throw "Не удалось запечатать $name"}
}
function VerifyExpectedPayload($actual,$expected,$path,[bool]$isArchive){
 if(SameBytes $actual $expected){return}
 if(-not $isArchive){throw "Несовпадение запланированного файла: $path"}
 # Recursive defragmentation may change nested TOC offsets and trailing padding.
 # Accept that encoding change only after comparing EVERY expected leaf byte.
 $root=Join-Path (BridgeHome) 'Data\ContainerVerification'
 $folder=Join-Path $root ([guid]::NewGuid().ToString('N'))
 New-Item -ItemType Directory -Path $folder -Force|Out-Null
 $before=Join-Path $folder 'expected.rpf';$after=Join-Path $folder 'actual.rpf'
 try{
  [IO.File]::WriteAllBytes($before,[byte[]]$expected);[IO.File]::WriteAllBytes($after,[byte[]]$actual)
  $empty=[Collections.Generic.Dictionary[string,byte[]]]::new();$deleted=[Collections.Generic.HashSet[string]]::new()
  $check=VerifyArchive $before $after ([IO.Path]::GetFileName($path)) $empty $deleted
  Write-Host "Проверено содержимое перепакованного $path — $($check.Checked) файлов, без изменений данных."
 }finally{
  foreach($file in @($before,$after)){if(Test-Path -LiteralPath $file){Remove-Item -LiteralPath $file -Force}}
  if(-not(Get-ChildItem -LiteralPath $folder -Force)){[IO.Directory]::Delete($folder)}
 }
}
function VerifyTree($ah,$at,$bh,$bt,$prefix,$allowed,$deleted,$stats){
 InitializeFastRpfCompare
 $ai=@{};$bi=@{};foreach($i in $at.Items){$ai[$i.Path]=$i};foreach($i in $bt.Items){$bi[$i.Path]=$i}
 foreach($i in $at.Items){
  $p=$prefix+$i.Path;$j=$bi[$i.Path]
  if(-not $j){if($deleted.Contains($p)){$stats.Deleted++;continue};throw "Незапланированное удаление: $p"}
  if($i.IsArchive -ne $j.IsArchive -or $i.Resource -ne $j.Resource){throw "Тип файла изменён: $p"}
  if($i.IsArchive -and -not $allowed.ContainsKey($p)){
   if(-not $j.IsArchive){throw "Тип архива изменён: $p"}
   VerifyTree $ah ([MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadNested($ah,$i)) $bh ([MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadNested($bh,$j)) ($p+'/') $allowed $deleted $stats
  }else{
   # Identical stored bytes with identical decoding metadata imply identical
   # logical bytes. Planned replacements still take the full expected-byte path.
   if(-not $i.IsArchive -and -not $allowed.ContainsKey($p) -and
      $i.Size -eq $j.Size -and $i.SystemFlags -eq $j.SystemFlags -and
      $i.GraphicsFlags -eq $j.GraphicsFlags -and $i.Uncompressed -eq $j.Uncompressed -and
      $i.Encrypted -eq $j.Encrypted -and $i.Compressed -eq $j.Compressed -and
      $i.Name -ceq $j.Name -and $at.Aes -eq $bt.Aes){
    $skip=if($i.Resource){16L}else{0L}
    if($i.Size -ge $skip -and [MiamiRoStoredCompare]::Equal($ah,($i.At+$skip),$bh,($j.At+$skip),($i.Size-$skip))){$stats.Checked++;continue}
   }
   $a=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($ah,$at,$i);$b=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($bh,$bt,$j);$stats.Checked++
   if($allowed.ContainsKey($p)){VerifyExpectedPayload $b $allowed[$p] $p $j.IsArchive}
   if(-not (SameBytes $a $b)){if(-not $allowed.ContainsKey($p)){throw "Незапланированная правка: $p"};$stats.Changed++}
  }
 }
 foreach($j in $bt.Items){if(-not $ai.ContainsKey($j.Path)){$p=$prefix+$j.Path;if(-not $allowed.ContainsKey($p)){throw "Незапланированное добавление: $p"};$b=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($bh,$bt,$j);VerifyExpectedPayload $b $allowed[$p] $p $j.IsArchive;$stats.Added++}}
}
function VerifyArchive($before,$after,$name,$allowed,$deleted){
 $a=[IO.File]::OpenHandle($before,'Open','Read','Read');$b=[IO.File]::OpenHandle($after,'Open','Read','Read')
 $stats=@{Name=$name;Checked=0;Changed=0;Added=0;Deleted=0}
 try{$ta=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($a,$name);$tb=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($b,$name);VerifyTree $a $ta $b $tb '' $allowed $deleted $stats}finally{$a.Dispose();$b.Dispose()}
 return [pscustomobject]$stats
}
function CopyPayloadBytes($source,$destination){
 $inputStream=$null;$outputStream=$null
 try{
  $inputStream=[IO.FileStream]::new($source,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read,1MB,[IO.FileOptions]::SequentialScan)
  $outputStream=[IO.FileStream]::new($destination,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None,1MB,[IO.FileOptions]::SequentialScan)
  $inputStream.CopyTo($outputStream,1MB);$outputStream.Flush($true)
 }finally{if($outputStream){$outputStream.Dispose()};if($inputStream){$inputStream.Dispose()}}
}
function WriteFileLockDiagnostics([string[]]$paths){
 if(-not $paths.Count){return}
 try{
  if(-not ('MghDiagnostics.FileUsers' -as [type])){Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
namespace MghDiagnostics {
 public sealed class FileUser { public int Pid; public string Name; }
 public static class FileUsers {
  [StructLayout(LayoutKind.Sequential)] struct UniqueProcess { public uint Pid; public System.Runtime.InteropServices.ComTypes.FILETIME Started; }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Info {
   public UniqueProcess Process;
   [MarshalAs(UnmanagedType.ByValTStr,SizeConst=256)] public string Name;
   [MarshalAs(UnmanagedType.ByValTStr,SizeConst=64)] public string Service;
   public int Type; public uint Status; public uint Session;
   [MarshalAs(UnmanagedType.Bool)] public bool Restartable;
  }
  [DllImport("rstrtmgr.dll",CharSet=CharSet.Unicode)] static extern uint RmStartSession(out uint session,uint flags,StringBuilder key);
  [DllImport("rstrtmgr.dll",CharSet=CharSet.Unicode)] static extern uint RmRegisterResources(uint session,uint count,[MarshalAs(UnmanagedType.LPArray,ArraySubType=UnmanagedType.LPWStr)] string[] files,uint appCount,IntPtr apps,uint serviceCount,IntPtr services);
  [DllImport("rstrtmgr.dll")] static extern uint RmGetList(uint session,out uint needed,ref uint count,[In,Out] Info[] apps,ref uint reasons);
  [DllImport("rstrtmgr.dll")] static extern uint RmEndSession(uint session);
  public static FileUser[] Query(string[] files) {
   uint session; uint result=RmStartSession(out session,0,new StringBuilder(33));
   if(result!=0) throw new InvalidOperationException("RmStartSession: "+result);
   try {
    result=RmRegisterResources(session,(uint)files.Length,files,0,IntPtr.Zero,0,IntPtr.Zero);
    if(result!=0) throw new InvalidOperationException("RmRegisterResources: "+result);
    uint needed=0,count=0,reasons=0; Info[] rows=null;
    for(int attempt=0;attempt<4;attempt++) {
     result=RmGetList(session,out needed,ref count,rows,ref reasons);
     if(result==0) { var users=new List<FileUser>(); for(int i=0;i<count;i++) users.Add(new FileUser{Pid=(int)rows[i].Process.Pid,Name=rows[i].Name}); return users.ToArray(); }
     if(result!=234 || needed>4096) throw new InvalidOperationException("RmGetList: "+result);
     count=needed;rows=new Info[count];
    }
    throw new InvalidOperationException("RmGetList: process list changed repeatedly");
   } finally { RmEndSession(session); }
  }
 }
}
'@}
  $users=@([MghDiagnostics.FileUsers]::Query($paths))
  $report=[pscustomobject]@{Files=$paths;Processes=$users;QueryError=''}
  if($users.Count){Write-Host ('Эти файлы используют: '+(($users|ForEach-Object {$_.Name+' (PID '+$_.Pid+')'}) -join ', ')) -ForegroundColor Yellow}
  else{Write-Host 'Windows не сообщила, какой процесс удерживает файл.' -ForegroundColor Yellow}
 }catch{$report=[pscustomobject]@{Files=$paths;Processes=@();QueryError=$_.Exception.Message};Write-Host "Не удалось определить процесс: $($_.Exception.Message)" -ForegroundColor Yellow}
 $script:FileLockReports=@($script:FileLockReports)+$report
}
function InvokeSharingRetry([scriptblock]$action,[string]$context,[string[]]$paths=@(),[int]$MaxAttempts=12){
 for($attempt=0;$attempt -lt $MaxAttempts;$attempt++){
  try{return (& $action)}catch{
   $exception=$_.Exception;$sharing=$false
   while($exception){if(($exception.HResult -band 0xffff) -in @(32,33)){$sharing=$true;break};$exception=$exception.InnerException}
   if(-not $sharing){throw}
   if($attempt -eq $MaxAttempts-1){WriteFileLockDiagnostics $paths;throw}
   if($attempt -eq 0){Write-Host "Файл временно занят: $context. Повторяю операцию..." -ForegroundColor Yellow}
   Start-Sleep -Milliseconds ([int][math]::Min(1000,100*[math]::Pow(2,$attempt)))
  }
 }
}
function RemoveStagedFile([string]$path){
 try{
  ReleaseStableHashFile $path
  if([IO.File]::Exists($path)){InvokeSharingRetry {[IO.File]::Delete($path)} "очистка $path" @($path) -MaxAttempts 4}
 }catch{
  # A disposable sibling must never mask an installation/preflight exception.
  Write-Host "Не удалось удалить временный файл: $path. Он оставлен для последующей очистки. Причина: $($_.Exception.Message)" -ForegroundColor Yellow
 }
}
function AssertTargetWritable($target){
 $first=$target+'.miami-access-'+[guid]::NewGuid().ToString('N')+'.tmp';$second=$first+'.swap'
 try{
  # Atomic replacement writes a new sibling, then replaces the directory entry.
  # Opening the old payload for in-place writes requests unnecessary permissions.
  $existing=[IO.File]::Open($target,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read);$existing.Dispose()
  [IO.File]::WriteAllText($first,'write check');[IO.File]::WriteAllText($second,'replace check')
  InvokeSharingRetry {[IO.File]::Replace($second,$first,[System.Management.Automation.Language.NullString]::Value)} "проверка доступа $target"
 }catch{throw "Нет доступа для замены файла РО: $target. Закрой игру и лаунчер. Если ошибка останется, проверь разрешение на изменение этой папки. Причина: $($_.Exception.Message)"}
 finally{foreach($p in @($first,$second)){RemoveStagedFile $p}}
}
function ReplaceVerified($source,$target,$hash,$ticks){
 if((FileHash $source) -ne $hash){throw "Checksum mismatch: $source"}
 # Mutable destinations and staging files must never retain hash-cache handles.
 ReleaseStableHashFile $target
 $beforeHash=InvokeSharingRetry {FileHash $target -Uncached} "чтение $target"
 $tmp=$target+'.miami-sync-'+[guid]::NewGuid().ToString('N')+'.tmp'
 try{
  $volume=[IO.DriveInfo]::new([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($target)))
  $needed=(Get-Item -LiteralPath $source).Length+16MB
  if($volume.IsReady -and $volume.AvailableFreeSpace -lt $needed){throw "Недостаточно места на диске для замены файла: $target. Нужно свободно не менее $([math]::Ceiling($needed/1MB)) МБ."}
  CopyPayloadBytes $source $tmp
  if((InvokeSharingRetry {FileHash $tmp -Uncached} "проверка $tmp") -ne $hash){throw 'Staged checksum mismatch'}
  InvokeSharingRetry {
   if((FileHash $target -Uncached) -ne $beforeHash){throw "Файл РО изменился перед заменой: $target. Замена остановлена."}
   [IO.File]::Replace($tmp,$target,[System.Management.Automation.Language.NullString]::Value)
  } "замена $target" @($tmp,$target)
  InvokeSharingRetry {[IO.File]::SetLastWriteTimeUtc($target,[datetime]::new([long]$ticks,[DateTimeKind]::Utc))} "дата файла $target"
  if((InvokeSharingRetry {FileHash $target -Uncached} "проверка $target") -ne $hash){throw 'Post-install checksum mismatch'}
 }finally{
  RemoveStagedFile $tmp
 }
}
function RollbackJournal($journal,$journalPath){
 ResolveJournalPaths $journal $journalPath
 AssertStopped
 foreach($e in $journal.Entries){$known=@($e.BeforeHash,$e.AfterHash)+@($journal.ResetBeforeInstall|Where-Object Name -eq $e.Name|ForEach-Object Hash);$h=FileHash $e.Target;if($h -notin $known){throw "Откат остановлен: файл изменился после установки: $($e.Name)"};if((FileHash $e.Before) -ne $e.BeforeHash){throw 'Rollback backup mismatch'}}
 for($i=$journal.Entries.Count-1;$i -ge 0;$i--){$e=$journal.Entries[$i];if((FileHash $e.Target) -ne $e.BeforeHash){ReplaceVerified $e.Before $e.Target $e.BeforeHash $e.Ticks}}
 $journal.Status='RolledBack';SaveJson $journal $journalPath
}
function CommitJournal($journal,$journalPath,[int]$FailAfter=0,[int]$FailAfterReset=0){
 ResolveJournalPaths $journal $journalPath
 AssertStopped
 foreach($e in $journal.Entries){if((FileHash $e.Target) -ne $e.BeforeHash){throw "Файл РО изменился во время подготовки: $($e.Name)"};if((FileHash $e.Before) -ne $e.BeforeHash -or (FileHash $e.After) -ne $e.AfterHash){throw 'Transaction backup/candidate mismatch'}}
 foreach($e in $journal.Entries){AssertTargetWritable $e.Target}
 $clean=@{};foreach($c in @($journal.ResetBeforeInstall|Where-Object {$_})){
  if($clean.ContainsKey($c.Name) -or -not @($journal.Entries|Where-Object Name -eq $c.Name).Count){throw 'Invalid clean-install plan'}
  if((FileHash $c.Source) -ne $c.Hash){throw 'Clean-install original checksum mismatch'}
  $clean[$c.Name]=$c
 }
 $journal.Status='Installing';SaveJson $journal $journalPath
 try{
  if($clean.Count){
   Write-Host 'Возвращаю чистые оригиналы перед установкой нового редукса...'
   $resetCount=0
   foreach($e in $journal.Entries){if(-not $clean.ContainsKey($e.Name)){continue};AssertStopped;$c=$clean[$e.Name];if((FileHash $e.Target) -ne $e.BeforeHash){throw 'Target changed before clean reset'};if($e.BeforeHash -ne $c.Hash){ReplaceVerified $c.Source $e.Target $c.Hash $e.Ticks};$resetCount++;if($FailAfterReset -gt 0 -and $resetCount -eq $FailAfterReset){throw 'TEST: clean reset interruption'}}
   Write-Host 'Оригиналы проверены. Устанавливаю новый редукс...'
  }
  $n=0
  foreach($e in $journal.Entries){
   AssertStopped
   $expected=if($clean.ContainsKey($e.Name)){$clean[$e.Name].Hash}else{$e.BeforeHash}
   if((FileHash $e.Target) -ne $expected){throw 'Target changed before replacement'}
   if($expected -ne $e.AfterHash){ReplaceVerified $e.After $e.Target $e.AfterHash $e.Ticks}
   $n++;if($FailAfter -gt 0 -and $n -eq $FailAfter){throw 'TEST: injected transaction failure'}
  }
  $journal.Status='Installed';SaveJson $journal $journalPath
 }catch{
  $failure=$_
  try{RollbackJournal $journal $journalPath}catch{throw "Установка прервана: $($failure.Exception.Message). Автоматический откат не завершён: $($_.Exception.Message). Журнал: $journalPath"}
  throw $failure
 }
}
function ResolveJournalPaths($journal,$journalPath){
 $dir=Split-Path $journalPath
 foreach($e in $journal.Entries){
  if(-not $e.BeforeShared){$e.Before=Join-Path $dir ([IO.Path]::GetFileName($e.Before))}
  if(-not $e.AfterShared){$e.After=Join-Path $dir ([IO.Path]::GetFileName($e.After))}
 }
}
function PublishBundle($entries,$toolRoot,[bool]$restore){
 $bundle=Split-Path $toolRoot;$sp=Join-Path $bundle 'state.json'
 if(-not(Test-Path $sp) -or -not(Test-Path (Join-Path $bundle 'Current'))){return}
 $bs=Get-Content -Raw $sp|ConvertFrom-Json
 foreach($e in $entries){
  $be=$bs.Archives|Where-Object Name -eq $e.Name|Select-Object -First 1;if(-not $be){continue}
  $source=if($restore){$e.Before}else{$e.After};$hash=if($restore){$e.BeforeHash}else{$e.AfterHash}
  if((FileHash $source) -ne $hash){throw 'Save mirror source mismatch'}
  if(-not $restore){
   $rel='Rollback\Sync-'+(Split-Path (Split-Path $e.Before) -Leaf)+'\'+$e.Name
   $p=Join-Path $bundle $rel;New-Item -ItemType Directory -Force (Split-Path $p)|Out-Null
   Copy-Item -LiteralPath $e.Before -Destination $p -Force
   if((FileHash $p) -ne $e.BeforeHash){throw 'Save rollback mirror mismatch'}
   $be.PreviousFile=$rel;$be.PreviousHash=$e.BeforeHash;$be.PreviousMtimeUtcTicks=$e.Ticks
  }
  $p=Join-Path $bundle ('Current\'+$e.Name);Copy-Item -LiteralPath $source -Destination $p -Force
  if((FileHash $p) -ne $hash){throw 'Save current mirror mismatch'}
  $be.GraphicsHash=$hash
 }
 $bs.Version='Consolidated-Sync';SaveJson $bs $sp
 $cp=Join-Path $bundle 'checksums.json'
 if(Test-Path $cp){$checks=Get-Content -Raw $cp|ConvertFrom-Json;foreach($e in $entries){$rel='Current\'+$e.Name;$c=$checks|Where-Object File -eq $rel;foreach($item in $c){$item.Sha256=FileHash (Join-Path $bundle $rel);$item.Size=(Get-Item (Join-Path $bundle $rel)).Length}};SaveJson $checks $cp}
}

function DeflateBytes([byte[]]$bytes){
 $ms=[IO.MemoryStream]::new()
 $z=[IO.Compression.DeflateStream]::new($ms,[IO.Compression.CompressionLevel]::SmallestSize,$true)
 try{$z.Write($bytes,0,$bytes.Length)}finally{$z.Dispose()}
 $packed=$ms.ToArray();$ms.Dispose()
 return ,$packed
}
function SameResourceContent($path,[byte[]]$a,[byte[]]$b){
 if(SameBytes $a $b){return $true}
 if($path -notmatch '\.(ytd|ypt)$' -or $a.Length -lt 17 -or $b.Length -lt 17){return $false}
 if([Text.Encoding]::ASCII.GetString($a,0,4) -ne 'RSC7'){return $false}
 if(-not(SameBytes ([byte[]]$a[0..15]) ([byte[]]$b[0..15]))){return $false}
 try{
  $da=[CodeWalker.GameFiles.ResourceBuilder]::Decompress((ResourceBody $a))
  $db=[CodeWalker.GameFiles.ResourceBuilder]::Decompress((ResourceBody $b))
  return (SameBytes $da $db)
 }catch{return $false}
}
function CompactNativeArchive($dest,$name,$allowed,$reportPath,[int]$iterations=0){
 # Repack direct files; preserve nested RPF containers verbatim.
 $rows=[Collections.Generic.List[object]]::new()
 $cacheDir=Join-Path (BridgeHome) 'Data\NativeCompressionCache';New-Item -ItemType Directory -Path $cacheDir -Force|Out-Null
 $packing=Join-Path (Split-Path $dest) ('native-packing-'+[guid]::NewGuid().ToString('N'));New-Item -ItemType Directory -Path $packing|Out-Null
 $h=[IO.File]::OpenHandle($dest,'Open','Read','Read')
 try{
  $toc=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($h,$name)
  foreach($i in $toc.Items){

   [byte[]]$raw=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($h,$toc,$i)
   $packed=$null;$decoded=$raw
   $compressible=-not $i.IsArchive -and $i.Path -notmatch '\.awc$'
   if($i.Resource){try{$decoded=[CodeWalker.GameFiles.ResourceBuilder]::Decompress((ResourceBody $raw))}catch{$compressible=$false}}
   $id=$rows.Count.ToString('D4')
   if($compressible){
    $decodedHash=BytesHash $decoded
    # A stronger, already verified stream is also valid in the fast pass.
    # Do not rebuild dozens of containers with worse compression while a
    # smaller encoding of the exact same bytes is already available locally.
    $levels=@(@($iterations,5,30)|Where-Object {$_ -ge $iterations}|Sort-Object -Descending -Unique)
    foreach($level in $levels){
     $cacheFile=Join-Path $cacheDir ($decodedHash+$(if($level -eq 5){''}elseif($level -eq 0){'-ld12'}else{'-i'+$level})+'.deflate')
     if(Test-Path -LiteralPath $cacheFile){try{$candidate=[IO.File]::ReadAllBytes($cacheFile);if(($null -eq $packed -or $candidate.Length -lt $packed.Length) -and (SameBytes ([CodeWalker.GameFiles.ResourceBuilder]::Decompress($candidate)) $decoded)){$packed=$candidate}}catch{}}
    }
    if($null -eq $packed){[IO.File]::WriteAllBytes((Join-Path $packing ($id+'.decoded')),$decoded)}
   }
   # Check every compressed stream before it is allowed into the candidate.
   if($null -ne $packed){$check=[CodeWalker.GameFiles.ResourceBuilder]::Decompress($packed);if(-not(SameBytes $decoded $check)){throw 'Lossless compression roundtrip mismatch'}}
   $rows.Add([pscustomobject]@{Path=$i.Path;Name=$i.Name;Resource=$i.Resource;Raw=$raw;Packed=$packed;DecodedHash=(BytesHash $decoded);Id=$id;Compressible=$compressible})
  }
 }finally{$h.Dispose()}
 if(@(Get-ChildItem -LiteralPath $packing -Filter '*.decoded' -File).Count){
 & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File (Join-Path $PSScriptRoot 'ZopfliWorker.ps1') -Folder $packing -Iterations $iterations
 if($LASTEXITCODE -ne 0){throw 'Lossless compression worker failed'}
 }else{Write-Host 'Сжатие: все ресурсы уже есть в проверенном кэше.'}
 foreach($row in $rows){if($row.Compressible){if($null -eq $row.Packed){$row.Packed=[IO.File]::ReadAllBytes((Join-Path $packing ($row.Id+'.packed')))};$decoded=[CodeWalker.GameFiles.ResourceBuilder]::Decompress($row.Packed);if((BytesHash $decoded) -ne $row.DecodedHash){throw 'Lossless stream contents mismatch'};[IO.File]::WriteAllBytes((Join-Path $cacheDir ($row.DecodedHash+$(if($iterations -eq 5){''}elseif($iterations -eq 0){'-ld12'}else{'-i'+$iterations})+'.deflate')),$row.Packed)}}
 $temp=$dest+'.lossless-'+[guid]::NewGuid().ToString('N')
 $arc=[RageLib.GTA5.ArchiveWrappers.RageArchiveWrapper7]::Create($temp)
 $report=[Collections.Generic.List[object]]::new()
 try{
  $dirs=@{''=$arc.Root}
  foreach($row in $rows){
   $parts=$row.Path.Split('/');$prefix='';$parent=$arc.Root
   for($n=0;$n -lt $parts.Length-1;$n++){$prefix+=$parts[$n]+'/';if(-not $dirs.ContainsKey($prefix)){$new=$parent.CreateDirectory();$new.Name=$parts[$n];$dirs[$prefix]=$new};$parent=$dirs[$prefix]}
   [byte[]]$b=$row.Raw;$changed=$false
   if($row.Resource){
    if($null -ne $row.Packed -and $row.Packed.Length -lt $b.Length-16){$joined=[byte[]]::new(16+$row.Packed.Length);[Buffer]::BlockCopy($b,0,$joined,0,16);[Buffer]::BlockCopy($row.Packed,0,$joined,16,$row.Packed.Length);$b=$joined;$allowed[$row.Path]=$b;$changed=$true}
    $f=$parent.CreateResourceFile();$f.Name=$row.Name;$f.ImportRaw($b,[BitConverter]::ToUInt32($b,8),[BitConverter]::ToUInt32($b,12))
   }else{
    $f=$parent.CreateBinaryFile();$f.Name=$row.Name;$f.IsEncrypted=$false;$f.IsCompressed=$false
    if($null -ne $row.Packed -and $row.Packed.Length -lt $b.Length){
     $f.UncompressedSize=$row.Packed.Length;$f.Import([IO.MemoryStream]::new([byte[]]$row.Packed))
     $rf=$f.GetType().GetField('file',[Reflection.BindingFlags]'NonPublic,Instance').GetValue($f)
     $rf.FileSize=[uint32]$row.Packed.Length;$rf.FileUncompressedSize=[uint32]$b.Length
    }else{$f.UncompressedSize=$b.Length;$f.Import([IO.MemoryStream]::new($b))}
   }
   $report.Add([pscustomobject]@{Path=$row.Path;DecodedHash=$row.DecodedHash;RecompressedResource=$changed})
  }
  $arc.Flush()
 }finally{$arc.Dispose()}
 # The new writer is OPEN; length is finalized and sealed by SealArchive afterwards.
 [IO.File]::Move($temp,$dest,$true)
 SaveJson @($report.ToArray()) $reportPath
 # Remove only temporary compressor inputs/outputs from this invocation.
 $resolvedPacking=(Resolve-Path -LiteralPath $packing).Path
 $resolvedParent=(Resolve-Path -LiteralPath (Split-Path $dest)).Path
 if(-not $resolvedPacking.StartsWith($resolvedParent+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw 'Unexpected compression scratch location'}
 foreach($scratch in Get-ChildItem -LiteralPath $resolvedPacking -File){
  if($scratch.Name -match '^\d+\.(decoded|packed)$'){Remove-Item -LiteralPath $scratch.FullName -Force}
 }
 if(-not(Get-ChildItem -LiteralPath $resolvedPacking -Force)){[IO.Directory]::Delete($resolvedPacking)}
}

function CompressImportedText($dest,$name,$allowed){
 $payloads=@{};$handle=[IO.File]::OpenHandle($dest,'Open','Read','Read')
 try{$toc=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($handle,$name);foreach($item in $toc.Items){
  $text=$item.Path -match '\.(xml|dat|meta|txt)$'
  if(-not $item.IsArchive -and -not $item.Resource -and $text){$payloads[$item.Path]=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($handle,$toc,$item)}
 }}finally{$handle.Dispose()}
 $selected=@($payloads.Keys)
 if(-not $selected.Count){return}
 $r=[CodeWalker.GameFiles.RpfFile]::new($dest,$name);$r.ScanStructure($null,$null)
 [CodeWalker.GameFiles.RpfFile]::SetEncryptionType($r,[CodeWalker.GameFiles.RpfEncryption]::OPEN)
 $arc=[RageLib.GTA5.ArchiveWrappers.RageArchiveWrapper7]::Open($dest)
 try{
  function PackTextDirectory($dir,$prefix){
   foreach($f in $dir.GetFiles()){
    $p=$prefix+$f.Name
    if($p -notin $selected){continue}
    # RpfReader already decrypted the selected resident bank into payloads.
    # Re-store it as ordinary compressed binary, then verify logical bytes.
    if($f.IsEncrypted -and -not($name -in @('RESIDENT.rpf','WEAPONS_PLAYER.rpf') -and $p -match '\.awc$' -and $allowed.ContainsKey($p))){continue}
    [byte[]]$bytes=$payloads[$p];$packed=DeflateBytes $bytes
    $currentFile=$f.GetType().GetField('file',[Reflection.BindingFlags]'NonPublic,Instance').GetValue($f)
    if($f.IsCompressed -and $packed.Length -ge $currentFile.FileSize){continue}
    if($packed.Length -ge $bytes.Length){continue}
    if(-not(SameBytes ([CodeWalker.GameFiles.ResourceBuilder]::Decompress($packed)) $bytes)){throw 'Text compression roundtrip mismatch'}
    $f.IsEncrypted=$false;$f.IsCompressed=$false;$f.UncompressedSize=$packed.Length
    $f.Import([IO.MemoryStream]::new([byte[]]$packed))
    $rf=$f.GetType().GetField('file',[Reflection.BindingFlags]'NonPublic,Instance').GetValue($f)
    $rf.FileSize=[uint32]$packed.Length;$rf.FileUncompressedSize=[uint32]$bytes.Length
   }
   foreach($child in $dir.GetDirectories()){PackTextDirectory $child ($prefix+$child.Name+'/')}
  }
  PackTextDirectory $arc.Root ''
  $arc.Flush()
 }finally{$arc.Dispose()}
}

# Last-resort lossless packing. Preserve each nested archive's logical contents
# and verify it independently before allowing a whole-container replacement.
function ArchiveWritable($file,$name){
 try{
  $r=[CodeWalker.GameFiles.RpfFile]::new($file,$name)
  # The second constructor argument is a relative path, NOT the crypto name.
  # RO uses hashed disk filenames; NG TOCs require the canonical archive name.
  $r.Name=$name;$r.NameLower=$name.ToLowerInvariant()
  $r.ScanStructure($null,$null)
  $n=@($r.AllEntries).Count
  try{$r.Close()}catch{}
  return [pscustomobject]@{Writable=$true;Entries=$n;Error=''}
 }catch{
  return [pscustomobject]@{Writable=$false;Entries=0;Error=$_.Exception.Message}
 }
}
function SamplesHash($samples){
 if($null -eq $samples){return 'NULL'}
 $b=[byte[]]::new($samples.Length*2);[Buffer]::BlockCopy($samples,0,$b,0,$b.Length)
 return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($b))
}
# Reads one entry out of an archive without trusting the caller to pass a TOC.
function ArchiveEntryBytes($file,$name,$path){
 $h=[IO.File]::OpenHandle($file,'Open','Read','Read')
 try{
  $t=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($h,$name)
  $i=$t.Items|Where-Object {$_.Path -eq $path}|Select-Object -First 1
  if(-not $i){return $null}
  return ,([MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($h,$t,$i))
 }finally{$h.Dispose()}
}
function GainWav($path,[double]$gainDb){
 if(-not(Test-Path -LiteralPath $path)){return $null}
 $src=[MiamiGraphics.Core.Services.GunSounds.WavPcm]::ReadFile($path,$true)
 if($src.IsEmpty){return $null}
 $g=[Math]::Pow(10.0,$gainDb/20.0);$s=[short[]]::new($src.Samples.Length)
 for($i=0;$i -lt $s.Length;$i++){$v=[double]$src.Samples[$i]*$g;if($v -gt 32767){$v=32767};if($v -lt -32768){$v=-32768};$s[$i]=[short][Math]::Round($v)}
 return [pscustomobject]@{Wave=[MiamiGraphics.Core.Services.GunSounds.WavPcm]::new($src.SampleRate,$s);Source=$src}
}
function AwcStreamFingerprints([byte[]]$bytes,$bank){
 if(-not ('MiamiRoAwcFingerprint' -as [type])){Add-Type -TypeDefinition @'
using System;
using System.Security.Cryptography;
public static class MiamiRoAwcFingerprint {
 public static string Hash(byte[] bytes,ulong[] infos) {
  Array.Sort(infos,(a,b)=>(a>>56).CompareTo(b>>56));
  using var hash=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
  foreach(ulong info in infos) {
   int offset=(int)(info&0x0FFFFFFFUL), size=(int)((info>>28)&0x0FFFFFFFUL);
   if(offset<0 || size<0 || (long)offset+size>bytes.Length)throw new ArgumentException($"AWC chunk bounds: offset={offset}, size={size}, length={bytes.Length}");
   hash.AppendData(BitConverter.GetBytes(info&~0x0FFFFFFFUL));hash.AppendData(bytes.AsSpan(offset,size));
  }
  return Convert.ToHexString(hash.GetHashAndReset());
 }
}
'@}
 $plain=$bytes
 if($bank.WholeFileEncrypted){$plain=[byte[]]$bytes.Clone();[CodeWalker.GameFiles.AwcFile]::Decrypt_RSXXTEA($plain)}
 $result=@{}
 foreach($stream in $bank.Streams){$chunks=[uint64[]]::new($stream.Chunks.Length);$i=0;foreach($chunk in $stream.Chunks){$chunks[$i]=$chunk.ChunkInfo.RawVal;$i++};$result[[uint]$stream.Hash.Hash]=[MiamiRoAwcFingerprint]::Hash($plain,$chunks)}
 return $result
}
function BuildBellBank([byte[]]$bank,$waves,[string]$name){
 $rep=[Collections.Generic.Dictionary[uint,MiamiGraphics.Core.Services.GunSounds.WavPcm]]::new()
 foreach($k in $waves.Keys){$rep[[uint]$k]=$waves[$k]}
 [object]$report=$null
 $maximumRate=[Math]::Max(22050,[int](($waves.Values|Measure-Object -Property SampleRate -Maximum).Maximum))
 $bytes=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Replace($bank,$rep,[ref]$report,$name,$maximumRate,[Collections.Generic.List[uint]]::new())
 # Whole-bank encryption defeats lossless RPF compression. For resident mono
 # banks without per-stream encryption, remove only that reversible envelope.
 $parsed=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($bytes,$name)
 if($parsed.WholeFileEncrypted -and -not $parsed.MultiChannelFlag -and -not $parsed.SingleChannelEncryptFlag){
  $plain=[byte[]]$bytes.Clone();[CodeWalker.GameFiles.AwcFile]::Decrypt_RSXXTEA($plain)
  $roundtrip=[byte[]]$plain.Clone();[CodeWalker.GameFiles.AwcFile]::Encrypt_RSXXTEA($roundtrip)
  if(-not(SameBytes $bytes $roundtrip)){throw 'AWC envelope roundtrip mismatch'}
  $null=VerifyBellBank $bytes $plain ([uint[]]@()) $name
  $bytes=$plain
 }
 $verified=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($bytes,$name)
 foreach($id in $waves.Keys){
  $expected=$waves[$id];$actual=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::ReadWave($verified,[uint]$id)
  if($expected.SampleRate -ne $actual.SampleRate -or $expected.SampleCount -ne $actual.SampleCount -or (SamplesHash $expected.Samples) -ne (SamplesHash $actual.Samples)){
   throw "Звуковая дорожка $name/$id требует адаптации частоты. Запись с изменёнными сэмплами отменена; нужна проверенная исходная копия РО."
  }
 }
 return [pscustomobject]@{Bytes=$bytes;Report=$report}
}
function ReadInstalledBellWaves($sourceGta,[string[]]$parts,[double]$gainDb){
 $file=Join-Path $sourceGta 'x64\audio\sfx\RESIDENT.rpf'
 if(-not(Test-Path -LiteralPath $file)){throw 'Не найден установленный звуковой банк Miami RESIDENT.rpf.'}
 $hash=FileHash $file
 $bytes=ReadPayload $file 'RESIDENT.rpf' 'collision.awc'
 $bank=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($bytes,'collision.awc')
 $waves=@{};$info=@();$gain=[Math]::Pow(10.0,$gainDb/20.0)
 foreach($part in $parts){
  $id=[uint][MiamiGraphics.Core.Services.GunSounds.HitSounds]::CarrierWave($part)
  if(-not $bank.StreamDict.ContainsKey($id)){throw "В установленном банке Miami нет дорожки колокольчика: $part"}
  if($bank.StreamDict[$id].SamplesPerSecond -lt 1000 -or $bank.StreamDict[$id].SamplesPerSecond -gt 192000){throw "В Miami вместо выбранного колокольчика ($part) установлена служебная дорожка без пригодной частоты. Повторно примени выбранный звук в Miami и дождись завершения установки."}
  $wave=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::ReadWave($bank,$id)
  if($wave.IsEmpty){throw "Дорожка колокольчика Miami пуста: $part"}
  $samples=[short[]]::new($wave.Samples.Length)
  for($i=0;$i -lt $samples.Length;$i++){$samples[$i]=[short][Math]::Round([Math]::Clamp([double]$wave.Samples[$i]*$gain,-32768.0,32767.0))}
  $waves[$id]=[MiamiGraphics.Core.Services.GunSounds.WavPcm]::new($wave.SampleRate,$samples)
  $info+=[pscustomobject]@{Part=$part;Carrier=$id;SourceRate=$wave.SampleRate;SourceSamples=$wave.SampleCount;SourcePeakDb=$wave.PeakDb;GainDb=$gainDb}
 }
 if((FileHash $file) -ne $hash){throw 'Банк Miami изменился во время чтения; повтори проверку.'}
 return [pscustomobject]@{File=$file;Hash=$hash;Waves=$waves;Info=$info}
}
# A bell replacement is only accepted when every other track stays bit-identical.
function VerifyBellBank([byte[]]$before,[byte[]]$after,[uint[]]$carriers,[string]$name){
 $a=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($before,$name)
 $b=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($after,$name)
 $rawA=AwcStreamFingerprints $before $a;$rawB=AwcStreamFingerprints $after $b
 if($a.StreamCount -ne $b.StreamCount){throw "AWC: изменилось число дорожек ($($a.StreamCount) → $($b.StreamCount))"}
 $n=0
 foreach($id in @($a.StreamDict.Keys)){
  if(-not $b.StreamDict.ContainsKey([uint]$id)){throw "AWC: missing stream $id"}
  if($carriers -contains [uint]$id){continue}
  if($rawA[[uint]$id] -eq $rawB[[uint]$id]){$n++;continue}
  if($a.StreamDict[[uint]$id].SamplesPerSecond -lt 1000 -or $b.StreamDict[[uint]$id].SamplesPerSecond -lt 1000){throw "AWC: служебная дорожка $name/$id изменилась"}
  $x=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::ReadWave($a,[uint]$id)
  $y=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::ReadWave($b,[uint]$id)
  if($x.SampleRate -ne $y.SampleRate -or $x.SampleCount -ne $y.SampleCount -or (SamplesHash $x.Samples) -ne (SamplesHash $y.Samples)){throw ('AWC: посторонняя дорожка 0x{0:X8} изменилась' -f [uint]$id)}
  $n++
 }
 $rows=@()
 foreach($c in $carriers){
  $w=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::ReadWave($b,$c)
  if($w.IsEmpty){throw "AWC: дорожка 0x$('{0:X8}' -f $c) пуста после замены"}
  $rows+=[pscustomobject]@{Carrier=$c;SampleRate=$w.SampleRate;Samples=$w.SampleCount;PeakDb=$w.PeakDb;Duration=$w.DurationSeconds}
 }
 return [pscustomobject]@{Compared=$n;Waves=$rows}
}
function FitArchiveLosslessly($dest,$name,$size,$allowed,$folder){
 function RequiredBytes($file,$label){
  $r=[CodeWalker.GameFiles.RpfFile]::new($file,$label);$r.ScanStructure($null,$null)
  return $r.GetDefragmentedFileSize($true)
 }
 $requiredBytes=RequiredBytes $dest $name
 if($requiredBytes -le $size){return}
 # Whole-container replacement below must not hide a missing planned import.
 foreach($key in @($allowed.Keys)){
  $actual=ReadPayload $dest $name $key
  if(-not(SameBytes $actual $allowed[$key])){throw "До перепаковки не найдено запланированное содержимое: $name/$key"}
 }
 New-Item -ItemType Directory -Force -Path $folder|Out-Null
 $handle=[IO.File]::OpenHandle($dest,'Open','Read','Read')
 try{
  $toc=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($handle,$name)
  $children=@($toc.Items|Where-Object IsArchive|Sort-Object Size -Descending)
 }finally{$handle.Dispose()}
 # Native AWC payloads cannot benefit from RPF resource compression. Their
 # lossless layout has already been planned before the graphical build.
 if(-not $children.Count -and @($toc.Items|Where-Object {$_.Path -notmatch '\.awc$'}).Count -eq 0){
  throw "Нативный звуковой архив $name не помещается; повторное сжатие AWC не поможет. Файлы игры не изменены."
 }
 $report=[Collections.Generic.List[object]]::new()
 foreach($effort in @(0,5,30)){
  if($requiredBytes -le $size){break}
  # Root resources need every compression effort too, not only the fast pass.
  Write-Host "Сжатие основных ресурсов $name, уровень $effort..."
  if($effort -eq 0 -or $name -ne 'update.rpf'){CompactNativeArchive $dest $name $allowed (Join-Path $folder ("root-compression-$effort.json")) $effort}
  $requiredBytes=RequiredBytes $dest $name
  if($requiredBytes -le $size){break}
 $batch=[Collections.Generic.Dictionary[string,byte[]]]::new()
 $childNumber=0
 foreach($child in $children){
  $childNumber++
  Write-Host "Вложенные архивы: $childNumber/$($children.Count), уровень $effort"
  if($requiredBytes -le $size){break}
  Write-Host "Перепаковка без потери качества: $($child.Path). Это может занять несколько минут."
  $before=Join-Path $folder 'container-before.rpf';$after=Join-Path $folder 'container-after.rpf'
  [byte[]]$raw=ReadPayload $dest $name $child.Path
  [IO.File]::WriteAllBytes($before,$raw);[IO.File]::WriteAllBytes($after,$raw)
  $local=[Collections.Generic.Dictionary[string,byte[]]]::new()
  CompactNativeArchive $after $child.Name $local (Join-Path $folder 'container-compression.json') $effort
  $empty=[Collections.Generic.HashSet[string]]::new()
  $verification=VerifyArchive $before $after $child.Name $local $empty
  $saved=$raw.Length-(Get-Item -LiteralPath $after).Length
  $report.Add([pscustomobject]@{Path=$child.Path;Iterations=$effort;SavedBytes=$saved;Verification=$verification})
  if($saved -gt 0){
   [byte[]]$packed=[IO.File]::ReadAllBytes($after)
   $batch[$child.Path]=$packed
  }
  SaveJson @($report.ToArray()) (Join-Path $folder 'lossless-fit.json')
  # Flush once enough space may have been recovered. Do not compress unrelated
  # containers after the parent already fits its fixed-size slot.
  $batchSavings=0L
  foreach($entry in $report){if($entry.Iterations -eq $effort -and $batch.ContainsKey($entry.Path)){$batchSavings+=[long]$entry.SavedBytes}}
  if($batch.Count -and $batchSavings -ge ($requiredBytes-$size)){
   $rebuilt=Join-Path $folder 'parent-rebuilt.rpf'
   BuildArchive $name $dest $rebuilt $batch (Join-Path $folder 'parent-stage')
   $null=VerifyArchive $dest $rebuilt $name $batch $empty
   [IO.File]::Move($rebuilt,$dest,$true)
   $requiredBytes=RequiredBytes $dest $name
   foreach($key in $batch.Keys){$allowed[$key]=$batch[$key]}
   $batch.Clear()
  }
 }
 if($batch.Count){
  Write-Host "Собираю ${name}: вложенных замен $($batch.Count), один проход..."
  $rebuilt=Join-Path $folder 'parent-rebuilt.rpf'
  BuildArchive $name $dest $rebuilt $batch (Join-Path $folder 'parent-stage')
  $empty=[Collections.Generic.HashSet[string]]::new()
  $null=VerifyArchive $dest $rebuilt $name $batch $empty
  [IO.File]::Move($rebuilt,$dest,$true)
  $requiredBytes=RequiredBytes $dest $name
  foreach($key in $batch.Keys){$allowed[$key]=$batch[$key]}
 }
 }
 if($requiredBytes -gt $size){
  Write-Host "Перепаковка основных ресурсов $name без потери качества..."
  CompactNativeArchive $dest $name $allowed (Join-Path $folder 'root-compression.json')
 }
 # Verification reports stay; disposable full-container copies do not.
 $scratchRoot=(Resolve-Path -LiteralPath $folder).Path
 foreach($leaf in @('container-before.rpf','container-after.rpf','parent-rebuilt.rpf')){
  $scratch=Join-Path $scratchRoot $leaf
  if(Test-Path -LiteralPath $scratch){Remove-Item -LiteralPath $scratch -Force}
 }
 $stage=Join-Path $scratchRoot 'parent-stage'
 if(Test-Path -LiteralPath $stage){
  foreach($file in Get-ChildItem -LiteralPath $stage -File){
   if($file.Name -match '^payload-\d+\.bin$'){Remove-Item -LiteralPath $file.FullName -Force}
  }
  if(-not(Get-ChildItem -LiteralPath $stage -Force)){[IO.Directory]::Delete($stage)}
 }
}

function OpenInstallerLock {
 $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
 $mutex=[Threading.Mutex]::new($false,('Local\MiamiRoInstaller-'+$sid));$owned=$false
 try{
  try{$owned=$mutex.WaitOne(0)}catch [Threading.AbandonedMutexException]{$owned=$true}
  if(-not $owned){throw 'Другая копия установщика уже работает. Дождись её завершения или закрой её окно.'}
  return $mutex
 }finally{if(-not $owned){$mutex.Dispose()}}
}
function FindMiamiCleanUpdate([string]$sourceGta,[string]$gameVersion=''){
 $cleanDir=Join-Path $sourceGta 'miami-graphics\clean'
 $candidates=@(Get-ChildItem -LiteralPath $cleanDir -Filter 'update_*.rpf.mgbak' -File -ErrorAction SilentlyContinue)
 if(-not $gameVersion){$exe=Join-Path $sourceGta 'GTA5.exe';if(Test-Path -LiteralPath $exe){$gameVersion=(Get-Item -LiteralPath $exe).VersionInfo.FileVersion}}
 if($gameVersion){
  $candidates=@($candidates|Where-Object {$_.Name -match '^update_([\d.]+)\.rpf\.mgbak$' -and $Matches[1] -eq $gameVersion})
 }
 if($candidates.Count -ne 1){
  $hint=if($gameVersion){" для версии GTA $gameVersion"}else{''}
  throw "Не найдена одна однозначная чистая копия update.rpf$hint. Укажи подходящий CleanUpdate в config.json; старые версии не выбираются автоматически."
 }
 return $candidates[0].FullName
}
function AssertMiamiRuntime([string]$app){
 if([Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString() -ne 'X64'){throw 'Нужен PowerShell 7 x64. Текущая архитектура процесса не поддерживается.'}
 $required=6;$runtime=Join-Path $app 'Miami Graphics.runtimeconfig.json'
 if(Test-Path -LiteralPath $runtime){
  $meta=Get-Content -LiteralPath $runtime -Raw|ConvertFrom-Json
  if($meta.runtimeOptions.tfm -match '^net(\d+)\.'){$required=[Math]::Max($required,[int]$Matches[1])}
 }
 if([Environment]::Version.Major -lt $required){throw "PowerShell слишком старый для этой версии Miami. Обнови PowerShell 7 x64: требуется .NET $required или новее, сейчас $([Environment]::Version.Major)."}
}

function ClearPayloadReadCaches {
 $script:tocIndexes=$null;$script:nestedTocs=$null
}
