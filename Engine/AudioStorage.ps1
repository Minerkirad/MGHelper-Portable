function InitializeAwcLayoutCodec {
 if('MiamiRoAwcLayout' -as [type]){return}
 Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Linq;
using System.Collections.Generic;
using System.Security.Cryptography;
public static class MiamiRoAwcLayout {
 const ulong OffsetMask=0x0FFFFFFFUL;
 public static void Verify(byte[] input,byte[] output,int table,int dataOffset,ulong[] infos) {
  if(output.Length<dataOffset || !input.AsSpan(0,table).SequenceEqual(output.AsSpan(0,table))) throw new InvalidDataException("AWC header changed");
  for(int i=0;i<infos.Length;i++) {
   ulong before=infos[i], after=BitConverter.ToUInt64(output,table+8*i);
   int size=(int)((before>>28)&OffsetMask), oldOffset=(int)(before&OffsetMask), newOffset=(int)(after&OffsetMask);
   if((before&~OffsetMask)!=(after&~OffsetMask) || oldOffset<dataOffset || newOffset<dataOffset || (long)oldOffset+size>input.Length || (long)newOffset+size>output.Length) throw new InvalidDataException("AWC chunk descriptor changed");
   if(!input.AsSpan(oldOffset,size).SequenceEqual(output.AsSpan(newOffset,size))) throw new InvalidDataException("AWC chunk bytes changed");
  }
  int end=table+8*infos.Length;
  if(!input.AsSpan(end,dataOffset-end).SequenceEqual(output.AsSpan(end,dataOffset-end))) throw new InvalidDataException("AWC header padding changed");
 }
 public static byte[] Pack(byte[] input,int table,int dataOffset,ulong[] infos,int[] aligns,bool[] isData) {
  if(table<16 || (long)table+8L*infos.Length>dataOffset || dataOffset>input.Length || aligns.Length!=infos.Length || isData.Length!=infos.Length) throw new InvalidDataException("AWC table bounds");
  var order=Enumerable.Range(0,infos.Length).OrderBy(i=>isData[i]).ThenBy(i=>infos[i]&OffsetMask).ThenBy(i=>i).ToArray();
  using var output=new MemoryStream(input.Length);output.Write(input,0,dataOffset);
  var found=new Dictionary<string,int>();var relocated=new ulong[infos.Length];
  foreach(int i in order) {
   ulong raw=infos[i];int size=(int)((raw>>28)&OffsetMask), oldOffset=(int)(raw&OffsetMask);
   if(BitConverter.ToUInt64(input,table+8*i)!=raw || oldOffset<dataOffset || (long)oldOffset+size>input.Length) throw new InvalidDataException("AWC original bounds");
   string key=(raw>>56).ToString("X2")+":"+size+":"+Convert.ToHexString(SHA256.HashData(input.AsSpan(oldOffset,size)));
   if(!found.TryGetValue(key,out int offset)) {
    int align=Math.Max(1,aligns[i]);while(output.Position%align!=0)output.WriteByte(0);
    if((ulong)output.Position>OffsetMask)throw new InvalidDataException("AWC offset overflow");
    offset=(int)output.Position;output.Write(input,oldOffset,size);found.Add(key,offset);
   } else if(!input.AsSpan(oldOffset,size).SequenceEqual(output.GetBuffer().AsSpan(offset,size))) throw new InvalidDataException("AWC duplicate hash mismatch");
   relocated[i]=(raw&~OffsetMask)|(uint)offset;
  }
  byte[] result=output.ToArray();for(int i=0;i<infos.Length;i++)BitConverter.GetBytes(relocated[i]).CopyTo(result,table+8*i);
  Verify(input,result,table,dataOffset,infos);return result;
 }
}
'@
}
function CompactAwcStorage([byte[]]$bytes,[string]$name,[string]$cacheDir=''){
 $bank=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($bytes,$name)
 if($bank.Version -ne 1 -or $bank.MultiChannelFlag -or $bank.SingleChannelEncryptFlag -or @($bank.ChunkInfos|Where-Object {$_.Type.ToString() -notin @('format','peak','markers','data')}).Count){return [pscustomobject]@{Bytes=$bytes;Saved=0;Skipped=$true;CacheHit=$false}}
 InitializeAwcLayoutCodec
 $plain=[byte[]]$bytes.Clone();if($bank.WholeFileEncrypted){[CodeWalker.GameFiles.AwcFile]::Decrypt_RSXXTEA($plain)}
 $table=16+$(if($bank.ChunkIndicesFlag){2*$bank.StreamCount}else{0})+4*$bank.StreamCount
 [uint64[]]$infos=@($bank.ChunkInfos.RawVal);$cached=$false;$out=$null;$path=$null
 if($cacheDir){
  $hash=BytesHash $bytes;$path=Join-Path $cacheDir ($hash+'-v1.awc');$meta=$path+'.json'
  if((Test-Path -LiteralPath $path) -and (Test-Path -LiteralPath $meta)){try{
   $m=Get-Content -LiteralPath $meta -Raw|ConvertFrom-Json
   if($m.SourceHash -ne $hash -or $m.Bytes -gt $bytes.Length -or $m.Bytes -lt $bank.DataOffset -or (Get-Item -LiteralPath $path).Length -ne $m.Bytes){throw 'Invalid native audio cache'}
   $candidate=[IO.File]::ReadAllBytes($path);if((BytesHash $candidate) -ne $m.Hash){throw 'Native audio cache hash mismatch'}
   [MiamiRoAwcLayout]::Verify($plain,$candidate,$table,$bank.DataOffset,$infos);$out=$candidate;$cached=$true
  }catch{Write-Host "Кэш звукового банка $name повреждён; пересчитываю." -ForegroundColor Yellow}}
 }
 if($null -eq $out){
  [int[]]$aligns=@($bank.ChunkInfos.Align);[bool[]]$isData=@($bank.ChunkInfos|ForEach-Object {$_.Type.ToString() -eq 'data'})
  $out=[MiamiRoAwcLayout]::Pack($plain,$table,$bank.DataOffset,$infos,$aligns,$isData)
 }
 if($out.Length -ge $bytes.Length){return [pscustomobject]@{Bytes=$bytes;Saved=0;Skipped=$false;CacheHit=$cached}}
 # Decode the descriptor structure again. Every original encoded audio/format
 # chunk is already checked byte-for-byte; no audio codec or resampler is used.
 $checked=[MiamiGraphics.Core.Services.GunSounds.AwcWaveReplacer]::Load($out,$name)
 if($checked.StreamCount -ne $bank.StreamCount -or $checked.Flags -ne $bank.Flags -or $checked.ChunkInfos.Count -ne $bank.ChunkInfos.Count){throw "AWC structure changed: $name"}
 for($i=0;$i -lt $bank.StreamInfos.Count;$i++){if($bank.StreamInfos[$i].RawVal -ne $checked.StreamInfos[$i].RawVal){throw "AWC stream ID/chunk count changed: $name"}}
 if($path -and -not $cached){try{
  New-Item -ItemType Directory -Force $cacheDir|Out-Null;$tmp=$path+'.new-'+[guid]::NewGuid().ToString('N')
  try{[IO.File]::WriteAllBytes($tmp,$out);[IO.File]::Move($tmp,$path,$true)}finally{if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -Force}}
  SaveJson ([pscustomobject]@{SourceHash=$hash;Hash=(BytesHash $out);Bytes=$out.Length}) ($path+'.json')
 }catch{Write-Host "Кэш $name не сохранён; проверенные данные используются без кэша." -ForegroundColor Yellow}}
 return [pscustomobject]@{Bytes=$out;Saved=$bytes.Length-$out.Length;Skipped=$false;CacheHit=$cached}
}
function PlanResidentStorage($file,$desired,[long]$limit,[long]$reserve,[string]$cacheDir){
 $h=[IO.File]::OpenHandle($file,'Open','Read','Read');try{$tree=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($h,'RESIDENT.rpf');$items=@($tree.Items)}finally{$h.Dispose()}
 $r=[CodeWalker.GameFiles.RpfFile]::new($file,'RESIDENT.rpf');$r.ScanStructure($null,$null);$needed=[long]$r.GetDefragmentedFileSize($true)
 $index=@{};foreach($item in $items){$index[$item.Path]=$item}
 foreach($entry in $desired.GetEnumerator()){
  if(-not $index.ContainsKey($entry.Key) -or $index[$entry.Key].Compressed){throw 'Native resident planning requires original native banks'}
  $needed+=[long]([Math]::Ceiling($entry.Value.Length/512.0)*512)-[long]([Math]::Ceiling($index[$entry.Key].Size/512.0)*512)
 }
 $changes=[Collections.Generic.Dictionary[string,byte[]]]::new();$rows=@();$goal=$limit-$reserve
 foreach($item in $items|Where-Object {$_.Path -match '\.awc$' -and -not $_.IsArchive}|Sort-Object Size -Descending){
  if($needed -le $goal){break}
  $bytes=if($desired.ContainsKey($item.Path)){$desired[$item.Path]}else{ReadPayload $file 'RESIDENT.rpf' $item.Path}
  $packed=CompactAwcStorage $bytes $item.Path $cacheDir
  if($packed.Saved -gt 0){
   $needed+=[long]([Math]::Ceiling($packed.Bytes.Length/512.0)*512)-[long]([Math]::Ceiling($bytes.Length/512.0)*512)
   $changes[$item.Path]=$packed.Bytes
  }
  $rows+=[pscustomobject]@{Bank=$item.Path;Saved=$packed.Saved;Skipped=$packed.Skipped;CacheHit=$packed.CacheHit}
 }
 [pscustomobject]@{Changes=$changes;Required=$needed;Limit=$limit;Reserved=$reserve;Banks=$rows;OriginalBanks=@($items.Path)}
}
