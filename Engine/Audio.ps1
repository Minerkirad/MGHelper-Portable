# Sound packs are mapped by bank path AND complete stream-ID set. Audio is never
# resampled here. Unmatched RO banks remain intact and appear in the report.
function AudioTransferStatus($packs,$selectedFiles){
 $selected=@($selectedFiles|Where-Object {-not [string]::IsNullOrWhiteSpace([string]$_)}|Sort-Object -Unique)
 if(-not $selected.Count){return 'NotPrepared'}
 foreach($name in $selected){if(@($packs|Where-Object Archive -eq $name).Count -ne 1){return 'NeedsROAdaptation'}}
 if(@($packs|Where-Object {$_.Unsupported -gt 0 -or $_.StorageCompatible -eq $false}).Count){return 'NeedsROAdaptation'}
 if((@($packs|ForEach-Object Compatible)|Measure-Object -Sum).Sum -gt 0){return 'FilesPreparedRuntimeUnverified'}
 return 'NotPrepared'
}
function NativeAudioLayout($packs,[string[]]$previousMoves){
 $wp=$packs|Where-Object Archive -eq 'WEAPONS_PLAYER.rpf';$rp=$packs|Where-Object Archive -eq 'RESIDENT.rpf'
 $moved=@();$sum=0L;$ready=$true
 if($wp -and -not $wp.NativeStorageFits){
  $ready=$false
  if($rp -and $rp.NativeStorageFits){
   $need=[long]$wp.MinimumNativeBytes-$wp.LimitBytes+64KB
   $free=[long]$rp.LimitBytes-$rp.MinimumNativeBytes-64KB
   $choices=@($wp.Banks|Where-Object {$_.Status -eq 'Compatible' -and $_.Bank -match '^[a-zA-Z0-9_]+\.awc$' -and $_.Bank -notin @($rp.TargetBanks) -and $_.Bank -notin @($rp.Banks.Bank)})
   $best=$null
   # Prefer few relocations; within the same count move the fewest bytes.
   for($count=1;$count -le 3 -and -not $best;$count++){
    for($i=0;$i -lt $choices.Count;$i++){for($j=0;$j -lt $choices.Count;$j++){for($k=0;$k -lt $choices.Count;$k++){
     if(($count -eq 1 -and ($j -ne 0 -or $k -ne 0)) -or ($count -eq 2 -and ($j -le $i -or $k -ne 0)) -or ($count -eq 3 -and ($j -le $i -or $k -le $j))){continue}
     $set=@($choices[$i]);if($count -ge 2){$set+=@($choices[$j])};if($count -eq 3){$set+=@($choices[$k])}
     $bytes=[long](($set.Bytes|Measure-Object -Sum).Sum)
     if($bytes -ge $need -and $bytes -le $free -and (-not $best -or $bytes -lt $best.Bytes)){$best=[pscustomobject]@{Bytes=$bytes;Banks=@($set.Bank)}}
    }}}
   }
   if($best){$moved=@($best.Banks);$sum=$best.Bytes;$ready=$true}
  }
 }
 [pscustomobject]@{MovedBanks=$moved;MovedBytes=$sum;Ready=$ready;Active=($moved.Count -gt 0 -or @($previousMoves).Count -gt 0);ResidentNative=([bool]($rp -and $rp.NativeStorageFits) -or @($previousMoves).Count -gt 0);WeaponsNative=([bool]($wp -and ($wp.NativeStorageFits -or $moved.Count)) -or (@($previousMoves).Count -gt 0 -and -not $wp))}
}
function RedirectAudioContainers([byte[]]$bytes,[string[]]$banks){
 if(-not $banks.Count){return [pscustomobject]@{Bytes=$bytes;Changed=0}}
 $map=@{};foreach($bank in $banks){if($bank -notmatch '^[a-zA-Z0-9_]+\.awc$'){throw 'Invalid native audio bank name'};$name=[IO.Path]::GetFileNameWithoutExtension($bank);$map[[CodeWalker.GameFiles.JenkHash]::GenHash('weapons_player/'+$name)]=[CodeWalker.GameFiles.JenkHash]::GenHash('resident/'+$name)}
 $rel=[CodeWalker.GameFiles.RelFile]::new();$rel.Load([byte[]]$bytes.Clone(),$null);$before=@{};$changed=[Collections.Generic.HashSet[uint]]::new()
 foreach($node in $rel.RelDatas){
  $id=[uint]$node.NameHash.Hash;$sb=[Text.StringBuilder]::new();$node.WriteXml($sb,0);$before[$id]=$sb.ToString()
  if($node.PSObject.Properties['ContainerName'] -and $map.ContainsKey([uint]$node.ContainerName.Hash)){$node.ContainerName=[CodeWalker.GameFiles.MetaHash]::new([uint]$map[[uint]$node.ContainerName.Hash]);[void]$changed.Add($id)}
 }
 if(-not $changed.Count){return [pscustomobject]@{Bytes=$bytes;Changed=0}}
 $output=$rel.Save();$check=[CodeWalker.GameFiles.RelFile]::new();$check.Load($output,$null)
 if($check.RelDatas.Length -ne $before.Count){throw 'Audio relocation changed routing node count'}
 foreach($node in $check.RelDatas){$id=[uint]$node.NameHash.Hash;$prior=$before[$id];$sb=[Text.StringBuilder]::new();$node.WriteXml($sb,0);$after=$sb.ToString()
  if($changed.Contains($id)){$prior=[regex]::Replace($prior,'(?s)<ContainerName>.*?</ContainerName>','<ContainerName>SELECTED_BANK</ContainerName>');$after=[regex]::Replace($after,'(?s)<ContainerName>.*?</ContainerName>','<ContainerName>SELECTED_BANK</ContainerName>')}
  if($prior -cne $after){throw "Audio relocation changed unrelated sound data $id"}
 }
 [pscustomobject]@{Bytes=$output;Changed=$changed.Count}
}
function RemoveRootAudioBanks([string]$file,[string]$name,[string[]]$banks){
 if(-not $banks.Count){return}
 $archive=[RageLib.GTA5.ArchiveWrappers.RageArchiveWrapper7]::Open($file)
 try{foreach($bank in $banks){if($bank -notmatch '^[a-zA-Z0-9_]+\.awc$'){throw 'Invalid audio deletion path'};$entry=$archive.Root.GetFiles()|Where-Object Name -eq $bank;if($entry){$archive.Root.DeleteFile($entry)}};$archive.Flush()}finally{$archive.Dispose()}
 foreach($bank in $banks){if($null -ne (ReadPayload $file $name $bank)){throw "Relocated bank still present $name/$bank"}}
}
function NormalizeAwcEnvelope([byte[]]$bytes,[string]$name){
 $bank=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($bytes,$name)
 if(-not $bank.WholeFileEncrypted -or $bank.MultiChannelFlag -or $bank.SingleChannelEncryptFlag){return ,$bytes}
 $plain=[byte[]]$bytes.Clone();[CodeWalker.GameFiles.AwcFile]::Decrypt_RSXXTEA($plain)
 $roundtrip=[byte[]]$plain.Clone();[CodeWalker.GameFiles.AwcFile]::Encrypt_RSXXTEA($roundtrip)
 if(-not(SameBytes $bytes $roundtrip)){throw "AWC envelope roundtrip mismatch: $name"}
 $null=VerifyBellBank $bytes $plain ([uint[]]@()) $name
 return ,$plain
}
function MergeSubsetAudioBank([byte[]]$source,[byte[]]$target,[string]$name){
 $a=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($source,$name)
 $b=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($target,$name)
 if($a.MultiChannelFlag -or $b.MultiChannelFlag -or $a.SingleChannelEncryptFlag -or $b.SingleChannelEncryptFlag){return $null}
 foreach($id in $a.StreamDict.Keys){if(-not $b.StreamDict.ContainsKey($id)){return $null}}
 $sourcePrint=AwcStreamFingerprints $source $a;$targetPrint=AwcStreamFingerprints $target $b
 $expected=@{};foreach($id in $targetPrint.Keys){$expected[$id]=$targetPrint[$id]}
 $replaced=0
 # Copy encoded streams by ID. This also preserves intentional 1-Hz/empty
 # placeholders and avoids decoding/re-encoding hundreds of unchanged sounds.
 for($i=0;$i -lt $b.Streams.Length;$i++){
  $id=[uint]$b.Streams[$i].Hash.Hash
  if(-not $a.StreamDict.ContainsKey($id) -or $sourcePrint[$id] -eq $targetPrint[$id]){continue}
  $stream=$a.StreamDict[$id];$stream.Awc=$b;$b.Streams[$i]=$stream;$b.StreamDict[$id]=$stream;$expected[$id]=$sourcePrint[$id];$replaced++
 }
 $bytes=if($replaced){$b.BuildStreamInfos();$b.BuildChunkIndices();$b.BuildStreamDict();$b.Save()}else{$target}
 $verified=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($bytes,$name)
 $actual=AwcStreamFingerprints $bytes $verified
 if($actual.Count -ne $expected.Count){throw "AWC: изменилось число дорожек при переносе $name"}
 foreach($id in $expected.Keys){if($actual[$id] -ne $expected[$id]){throw "AWC: изменились исходные блоки звука $name/$id"}}
 [pscustomobject]@{Bytes=$bytes;SourceStreams=$a.StreamCount;TargetStreams=$b.StreamCount;Replaced=$replaced;PreservedExtra=($b.StreamCount-$a.StreamCount)}
}
function ReadCompatibleAudioPack($sourceFile,$targetFile,$archiveName){
 $sourceHash=FileHash $sourceFile;$targetHash=FileHash $targetFile
 $sh=[IO.File]::OpenHandle($sourceFile,'Open','Read','Read');$th=[IO.File]::OpenHandle($targetFile,'Open','Read','Read')
 $changes=[Collections.Generic.Dictionary[string,byte[]]]::new();$rows=[Collections.Generic.List[object]]::new();$minimumNativeBytes=0L
 try{
  $st=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($sh,$archiveName)
  $tt=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($th,$archiveName)
  $index=@{};foreach($item in $tt.Items){$index[$item.Path]=$item}
  foreach($item in $st.Items){
   if($item.Path -notmatch '\.awc$' -or $item.Resource -or $item.IsArchive){$rows.Add([pscustomobject]@{Bank=$item.Path;Status='Unsupported';Reason='Not an ordinary AWC bank'});continue}
   $match=$index[$item.Path]
   if(-not $match){$rows.Add([pscustomobject]@{Bank=$item.Path;Status='Unsupported';Reason='No corresponding RO bank'});continue}
   $source=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($sh,$st,$item)
   $target=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::Read($th,$tt,$match)
   $a=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($target,$item.Name)
   $b=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($source,$item.Name)
   $compatible=$a.StreamCount -eq $b.StreamCount -and $a.MultiChannelFlag -eq $b.MultiChannelFlag
   if($compatible){foreach($id in $a.StreamDict.Keys){if(-not $b.StreamDict.ContainsKey($id)){$compatible=$false;break}}}
   if(-not $compatible){
    # RO has extra collision streams. Keep those, import only known Miami IDs.
    $merged=$null
    if($archiveName -eq 'RESIDENT.rpf' -and $item.Path -eq 'collision.awc'){$merged=MergeSubsetAudioBank $source $target $item.Name}
    if($merged){
     $changes[$item.Path]=$merged.Bytes
     $rows.Add([pscustomobject]@{Bank=$item.Path;Status='Compatible';Method='MergeMatchingStreamIds';SourceStreams=$merged.SourceStreams;TargetStreams=$merged.TargetStreams;Replaced=$merged.Replaced;PreservedExtra=$merged.PreservedExtra;Bytes=$merged.Bytes.Length;Resampled=$false})
    }else{$rows.Add([pscustomobject]@{Bank=$item.Path;Status='Unsupported';Reason='Different stream IDs or channel layout';SourceStreams=$b.StreamCount;TargetStreams=$a.StreamCount})}
    continue
   }
   [byte[]]$packed=NormalizeAwcEnvelope $source $item.Name
   # Identical bytes need no PCM decode. When envelope normalization changes
   # bytes, NormalizeAwcEnvelope already verifies every decoded track once.
   $changes[$item.Path]=$packed
   $rows.Add([pscustomobject]@{Bank=$item.Path;Status='Compatible';Streams=$b.StreamCount;Bytes=$packed.Length;Resampled=$false})
  }
  # Definite lower bound: payloads alone must fit without RPF compression.
  foreach($entry in $tt.Items){
   if($changes.ContainsKey($entry.Path)){$minimumNativeBytes+=$changes[$entry.Path].Length}
   elseif($entry.Compressed){$minimumNativeBytes+=$entry.Uncompressed}
   else{$minimumNativeBytes+=$entry.Size}
  }
 }finally{$sh.Dispose();$th.Dispose()}
 if((FileHash $sourceFile) -ne $sourceHash -or (FileHash $targetFile) -ne $targetHash){throw 'Audio source/target changed during inspection'}
 $limit=(Get-Item -LiteralPath $targetFile).Length;$storageCompatible=$minimumNativeBytes -le $limit

 return [pscustomobject]@{SourceFile=$sourceFile;SourceHash=$sourceHash;Changes=$changes;Banks=@($rows.ToArray());TargetBanks=@($tt.Items|Where-Object Path -Match '\.awc$'|ForEach-Object Path);Unsupported=@($rows|Where-Object Status -eq 'Unsupported').Count;StorageCompatible=$true;NativeStorageFits=$storageCompatible;MinimumNativeBytes=$minimumNativeBytes;LimitBytes=$limit}
}

# Restore native Resident storage when all payloads fit; the planner keeps
# the weapon archive separate because its native payloads can exceed its limit.
function CompressedAudioPaths([string]$file,[string]$name){
 $h=[IO.File]::OpenHandle($file,'Open','Read','Read')
 try{$toc=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($h,$name);return @($toc.Items|Where-Object {$_.Path -match '\.awc$' -and $_.Compressed}|ForEach-Object Path)}finally{$h.Dispose()}
}
function NormalizeAudioStorage([string]$file,[string]$name,[string[]]$onlyPaths=@()){
 $paths=@(CompressedAudioPaths $file $name|Where-Object {-not $onlyPaths.Count -or $_ -in $onlyPaths});if(-not $paths.Count){return}
 $payloads=@{};foreach($p in $paths){$payloads[$p]=ReadPayload $file $name $p}
 $r=[CodeWalker.GameFiles.RpfFile]::new($file,$name);$r.ScanStructure($null,$null)
 [CodeWalker.GameFiles.RpfFile]::SetEncryptionType($r,[CodeWalker.GameFiles.RpfEncryption]::OPEN)
 $archive=[RageLib.GTA5.ArchiveWrappers.RageArchiveWrapper7]::Open($file)
 try{
  function UnpackAudioDirectory($dir,[string]$prefix){
   foreach($entry in $dir.GetFiles()){
    $path=$prefix+$entry.Name;if(-not $payloads.ContainsKey($path)){continue}
    [byte[]]$bytes=$payloads[$path];$entry.IsEncrypted=$false;$entry.IsCompressed=$false;$entry.UncompressedSize=$bytes.Length
    $stream=[IO.MemoryStream]::new($bytes)
    try{$entry.Import($stream)}finally{$stream.Dispose()}
   }
   foreach($child in $dir.GetDirectories()){UnpackAudioDirectory $child ($prefix+$child.Name+'/')}
  }
  UnpackAudioDirectory $archive.Root '';$archive.Flush()
 }finally{$archive.Dispose()}
 if(@(CompressedAudioPaths $file $name|Where-Object {-not $onlyPaths.Count -or $_ -in $onlyPaths}).Count){throw "Не удалось восстановить несжатое хранение AWC: $name"}
 foreach($path in $paths){if(-not(SameBytes (ReadPayload $file $name $path) $payloads[$path])){throw "При исправлении упаковки изменились байты звукового банка: $name/$path"}}
 Write-Host "Хранение AWC исправлено без изменения звука: $name, банков $($paths.Count)."
}
