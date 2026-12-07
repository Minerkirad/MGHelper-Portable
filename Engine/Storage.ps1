function RemoveGeneratedItem($path,$root){
 $base=[IO.Path]::GetFullPath($root).TrimEnd('\','/')
 $full=[IO.Path]::GetFullPath($path)
 if(-not $full.StartsWith($base+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw "Cleanup outside its data directory: $full"}
 if(-not(Test-Path -LiteralPath $full)){return}
 foreach($p in @($base,$full)){if((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Cleanup refused for a linked path: $p"}}
 $item=Get-Item -LiteralPath $full
 if($item.PSIsContainer -and @(Get-ChildItem -LiteralPath $full -Recurse -Force|Where-Object {$_.Attributes -band [IO.FileAttributes]::ReparsePoint}).Count){throw "Cleanup refused for a directory containing links: $full"}
 Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop
}
function ReleaseOriginalCopies($data,$receipt,$state,[bool]$keep){
 if($keep -or @($state.Installed).Count -or @($state.Owned).Count){return}
 if(-not @($receipt.Archives).Count){throw 'Cannot release originals without verified game destinations'}
 foreach($e in $receipt.Archives){if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -ne $e.OriginalHash){throw 'Original copies retained: game files are not all clean'}}
 # Backups beside RO belong to the game installation, not to this app folder.
 if($script:RoSharedRoot){
  foreach($leaf in @('prepared.json','baselines.json','BaselinePayloads','ArchiveBuildCache')){RemoveGeneratedItem (Join-Path $data $leaf) $data}
  return
 }
 if($receipt.OriginalDir -and (Test-Path -LiteralPath $receipt.OriginalDir)){
  RemoveGeneratedItem $receipt.OriginalDir (Join-Path $data 'Originals')
 }
 foreach($leaf in @('prepared.json','baselines.json','BaselinePayloads','ArchiveBuildCache')){RemoveGeneratedItem (Join-Path $data $leaf) $data}
 $receipt.Status='OriginalsRestored';$receipt.OriginalDir=''
 foreach($e in $receipt.Archives){$e.OriginalFile=''}
 SaveJson $receipt (Join-Path $data 'installation.json')
 Write-Host 'Чистые файлы в игре проверены. Дополнительная копия оригиналов и временные базы удалены.' -ForegroundColor Green
}
function RemoveBuildScratch($run){
 foreach($d in Get-ChildItem -LiteralPath $run -Directory){
  if($d.Name -notmatch '^(stage-|lossless-fit-|native-packing-)'){continue}
  # Retain small verification reports, discard payload copies and compressor work.
  $reports=@(Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Filter '*.json')
  foreach($report in $reports){$id=BytesHash ([Text.Encoding]::UTF8.GetBytes($report.FullName));Copy-Item -LiteralPath $report.FullName -Destination (Join-Path $run ('packing-'+$id.Substring(0,12)+'.json')) -Force}
  RemoveGeneratedItem $d.FullName $run
 }
}
function PreparedKey($targets,$desired,$overlays,$state,$config,$metadata){
 $code=@(Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter '*.ps1'|Where-Object Name -notin @('Menu.ps1','Bootstrap.ps1')|Sort-Object Name|ForEach-Object {$_.Name+'|'+(FileHash $_.FullName)})
 $files=@(foreach($arc in @($desired.Keys|Sort-Object)){foreach($p in @($desired[$arc].Keys|Sort-Object)){$arc+'|'+$p+'|'+(BytesHash $desired[$arc][$p])}})
 $packs=@($overlays|ForEach-Object {$_.Path+'|'+$(if($null -eq $_.Bytes){'absent'}else{BytesHash $_.Bytes})})
 $installed=@($targets.Values|Sort-Object Name|Select-Object Name,Path,Hash,Size)
 return BytesHash ([Text.Encoding]::UTF8.GetBytes(([pscustomobject]@{Version=1;Code=$code;Files=$files;Packs=$packs;Targets=$installed;State=$state;Config=$config;Metadata=$metadata}|ConvertTo-Json -Depth 30 -Compress)))
}
function FastPreparationKey($files,$targets,$state,$config){
 $inputs=@(foreach($file in @($files|Where-Object {$_}|ForEach-Object {[IO.Path]::GetFullPath($_)}|Sort-Object -Unique)){
  [pscustomobject]@{File=$file;Hash=$(if(Test-Path -LiteralPath $file -PathType Leaf){FileHash $file}else{'Absent'})}
 })
 $archives=@($targets.Values|Sort-Object Name|Select-Object Name,Path,Hash,Size)
 return BytesHash ([Text.Encoding]::UTF8.GetBytes(([pscustomobject]@{Version=1;Inputs=$inputs;Targets=$archives;State=$state;Config=$config}|ConvertTo-Json -Depth 30 -Compress)))
}
function FastPreparationFiles($source,$clean,$miami,$data,$original,$state=$null){
 $files=@((Join-Path $source 'update\update.rpf'),(Join-Path $source 'common.rpf'),(Join-Path $source 'GTA5.exe'),$clean,
  (Join-Path $source 'x64\audio\sfx\RESIDENT.rpf'),(Join-Path $source 'x64\audio\sfx\WEAPONS_PLAYER.rpf'),
  (Join-Path $env:LOCALAPPDATA 'MiamiGraphics\install_state.json'),(Join-Path $env:LOCALAPPDATA 'MiamiGraphics\svoy_installed.json'),
  (Join-Path $data 'baselines.json'),(Join-Path $data 'installation.json'))
 foreach($name in 'RageLib.dll','RageLib.GTA5.dll','CodeWalker.Core.dll','MiamiGraphics.Core.dll','mg_core.dll','MiamiCore.exe','Miami Graphics.runtimeconfig.json','MiamiCore.runtimeconfig.json',
  'additionals\rukzak\miami_rukzak_v2.rpf','additionals\carlogos\miami_cars.rpf','additionals\fastjoin\playerswitch.meta'){$files+=Join-Path $miami $name}
 $keys=Join-Path $miami 'additionals\keys'
 if(Test-Path -LiteralPath $keys){$files+=@(Get-ChildItem -LiteralPath $keys -File|ForEach-Object FullName)}
 $files+=@(Get-ChildItem -LiteralPath $PSScriptRoot -File|Where-Object {$_.Extension -in @('.ps1','.dll','.json') -and $_.Name -notin @('Bootstrap.ps1','Menu.ps1')}|ForEach-Object FullName)
 if($original){foreach($name in 'update.rpf','common.rpf','x64a.rpf','x64g.rpf','RESIDENT.rpf','WEAPONS_PLAYER.rpf'){$files+=Join-Path $original $name}}
 foreach($owned in @($state.Owned)){if($owned.Baseline){$files+=Join-Path (BridgeHome) $owned.Baseline}}
 return @($files)
}
function ReadFastPrepared($data,$fastKey,$targets){
 if(-not $fastKey){return $null}
 $index=Join-Path $data 'prepared.json'
 if(-not(Test-Path -LiteralPath $index)){return $null}
 try{
  $p=Get-Content -LiteralPath $index -Raw|ConvertFrom-Json
  if($p.FastKey -ne $fastKey){return $null}
  $result=ReadPrepared $data $p.Key $targets
  if($result){$result|Add-Member NoteProperty HasGaps ([bool]$p.HasGaps);$result|Add-Member NoteProperty Key $p.Key}
  return $result
 }catch{return $null}
}
function ReadPrepared($data,$key,$targets){
 $index=Join-Path $data 'prepared.json';if(-not(Test-Path -LiteralPath $index)){return $null}
 try{
  $p=Get-Content -Raw $index|ConvertFrom-Json;if($p.Key -ne $key){return $null}
  $path=[IO.Path]::GetFullPath((Join-Path (BridgeHome) $p.Journal))
  $runs=[IO.Path]::GetFullPath((Join-Path $data 'Runs')).TrimEnd('\')+'\'
  if(-not $path.StartsWith($runs,[StringComparison]::OrdinalIgnoreCase)){return $null}
  if(-not(Test-Path -LiteralPath $path) -or (FileHash $path) -ne $p.Hash){return $null}
  $j=Get-Content -Raw $path|ConvertFrom-Json;if($j.Status -ne 'Prepared'){return $null}
  foreach($e in $j.Entries){
   if($targets[$e.Name].Hash -ne $e.BeforeHash -or $targets[$e.Name].Path -ne $e.Target){return $null}
   foreach($file in @(@($e.Before,$e.BeforeHash),@($e.After,$e.AfterHash))){if(-not(Test-Path -LiteralPath $file[0]) -or (FileHash $file[0]) -ne $file[1]){return $null}}
  }
  $baselineHashes=@{};foreach($e in $j.OwnedAfter){$file=Join-Path (BridgeHome) $e.Baseline;if(-not(Test-Path -LiteralPath $file)){return $null};if(-not $baselineHashes.ContainsKey($file)){$baselineHashes[$file]=FileHash $file};if($baselineHashes[$file] -ne $e.Hash){return $null}}
  return [pscustomobject]@{Path=$path;Journal=$j}
 }catch{Write-Host 'Готовая сборка недоступна или повреждена: будет выполнена новая проверенная сборка.' -ForegroundColor Yellow;return $null}
}

# Retain a completed archive across a later preparation failure. Hard links share
# physical storage with the run; filesystems without them simply skip this cache.
function ReadArchiveBuildCache($data,$key,$arc,$beforeHash,$dest,$size){
 if($key -notmatch '^[A-Fa-f0-9]{64}$' -or $arc -notmatch '^(update|common|x64a|x64g|RESIDENT|WEAPONS_PLAYER)\.rpf$'){return $null}
 $dir=Join-Path (Join-Path $data 'ArchiveBuildCache') $key;$file=Join-Path $dir $arc;$meta=$file+'.json'
 if(-not(Test-Path -LiteralPath $file) -or -not(Test-Path -LiteralPath $meta)){return $null}
 try{
  $m=Get-Content -LiteralPath $meta -Raw|ConvertFrom-Json
  if($m.Key -ne $key -or $m.BeforeHash -ne $beforeHash -or $m.Size -ne $size -or (Get-Item -LiteralPath $file).Length -ne $size -or (FileHash $file) -ne $m.Hash){throw 'Archive cache mismatch'}
  $null=New-Item -ItemType HardLink -Path $dest -Target $file -ErrorAction Stop
  return $m
 }catch{Write-Host "Кэш $arc недоступен: выполняю обычную проверенную сборку." -ForegroundColor Yellow;return $null}
}
function SaveArchiveBuildCache($data,$key,$arc,$beforeHash,$file,$hash,$verification){
 if($key -notmatch '^[A-Fa-f0-9]{64}$' -or $arc -notmatch '^(update|common|x64a|x64g|RESIDENT|WEAPONS_PLAYER)\.rpf$'){return}
 $root=Join-Path $data 'ArchiveBuildCache';$dir=Join-Path $root $key
 try{
  New-Item -ItemType Directory -Force $dir|Out-Null
  foreach($old in Get-ChildItem -LiteralPath $root -Directory){if($old.Name -ne $key){RemoveGeneratedItem $old.FullName $root}}
  $cache=Join-Path $dir $arc
  if(Test-Path -LiteralPath $cache){RemoveGeneratedItem $cache $dir}
  $null=New-Item -ItemType HardLink -Path $cache -Target $file -ErrorAction Stop
  SaveJson ([pscustomobject]@{Key=$key;BeforeHash=$beforeHash;Hash=$hash;Size=(Get-Item -LiteralPath $file).Length;Verification=@($verification)}) ($cache+'.json')
 }catch{Write-Host "Промежуточный кэш $arc не сохранён; сборка продолжена." -ForegroundColor Yellow}
}
