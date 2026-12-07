function InstallationSpacePlan($seed,[string]$data,[string]$ro,[long]$sourceSize){
 # Conservative working budget: candidates, rollback copies and compression scratch.
 $sum=[long]0;$largest=[long]0
 foreach($s in $seed){$sum+=[long]$s.Size;$largest=[math]::Max($largest,[long]$s.Size)}
 @([pscustomobject]@{Path=$data;Bytes=3*$sum+2*$sourceSize+256MB;Purpose='сборка и временные файлы'},
   [pscustomobject]@{Path=$ro;Bytes=$sum+$largest+128MB;Purpose='оригиналы и безопасная замена'})
}
function AssertInstallationSpace($plan){
 if(-not ('MghPreflightDisk' -as [type])){
  Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class MghPreflightDisk {
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
 static extern bool GetVolumePathName(string path,System.Text.StringBuilder volume,uint length);
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
 static extern bool GetVolumeNameForVolumeMountPoint(string path,System.Text.StringBuilder name,uint length);
 public static string Volume(string path) {
  var mount=new System.Text.StringBuilder(32768);var name=new System.Text.StringBuilder(32768);
  if(!GetVolumePathName(path,mount,32768)||!GetVolumeNameForVolumeMountPoint(mount.ToString(),name,32768))throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
  return name.ToString();
 }
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
 public static extern bool GetDiskFreeSpaceEx(string path,out ulong available,out ulong total,out ulong free);
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
 static extern IntPtr CreateFile(string path,uint access,uint share,IntPtr security,uint creation,uint flags,IntPtr template);
 [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
 public static void CheckReplacement(string path) {
  var h=CreateFile(path,0x10000,7,IntPtr.Zero,3,0,IntPtr.Zero);
  if(h==new IntPtr(-1))throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
  CloseHandle(h);
 }
}
'@
 }
 # Group by actual volume, including mounted volumes and directory junctions.
 $groups=@{}
 foreach($row in $plan){
  $path=[IO.Path]::GetFullPath($row.Path)
  while(-not [IO.Directory]::Exists($path)){$parent=Split-Path $path -Parent;if(-not $parent -or $parent -eq $path){throw "Не найден диск: $($row.Path)"};$path=$parent}
  $key=[MghPreflightDisk]::Volume($path)
  if(-not $groups.ContainsKey($key)){$groups[$key]=[pscustomobject]@{Path=$path;Bytes=[long]0}}
  $groups[$key].Bytes+=[long]$row.Bytes
 }
 foreach($g in $groups.Values){
  [ulong]$available=0;[ulong]$total=0;[ulong]$free=0
  if(-not [MghPreflightDisk]::GetDiskFreeSpaceEx($g.Path,[ref]$available,[ref]$total,[ref]$free)){throw "Не удалось проверить свободное место: $($g.Path)"}
  if($available -lt $g.Bytes){throw ('Недостаточно места на диске {0}: свободно {1:N1} ГБ, для безопасной подготовки нужно примерно {2:N1} ГБ. Освободи место и повтори установку.' -f $g.Path,($available/1GB),($g.Bytes/1GB))}
 }
}
function AssertInstallationAccess($seed,[string]$ro,[string]$data){
 foreach($folder in @($data,$ro)){
  $probe=Join-Path $folder ('.mgh-preflight-'+[guid]::NewGuid().ToString('N')+'.tmp')
  try{[IO.File]::WriteAllText($probe,'MGHelper access check');[IO.File]::Delete($probe)}catch{throw "Нет доступа к папке $folder. Разреши запись в эту папку и повтори установку. Причина: $($_.Exception.Message)"}
 }
 foreach($s in $seed){
  $target=Join-Path $ro $s.RelativePath
  try{
   if((Get-Item -LiteralPath $target -Force).Attributes -band [IO.FileAttributes]::ReadOnly){throw 'У файла установлен атрибут «Только чтение».'}
   [MghPreflightDisk]::CheckReplacement($target)
   AssertTargetWritable $target
  }catch{throw "Файл РО занят или недоступен для замены: $target. Закрой GTA, Miami и Majestic Launcher. Если не помогло, проверь разрешения файла. Причина: $($_.Exception.Message)"}
 }
}
function SetRoSharedStore([string]$root,$seed){
 $script:RoSharedRoot=$null
 if(-not $root){return}
 $root=[IO.Path]::GetFullPath($root)
 if(-not(Test-Path -LiteralPath (Join-Path $root $seed[0].RelativePath) -PathType Leaf)){return}
 $shared=Join-Path $root '.MGHelper'
 if((Test-Path -LiteralPath $shared) -and ((Get-Item -LiteralPath $shared -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Хранилище .MGHelper не должно быть ссылкой на другую папку.'}
 $script:RoSharedRoot=$shared
}
function ReadSharedRoState($seed,$data){
 if(-not $script:RoSharedRoot){return}
 $rp=Join-Path $data 'installation.json'
 if(Test-Path -LiteralPath $rp){return}
 $file=Join-Path $script:RoSharedRoot 'recovery.json'
 if(-not(Test-Path -LiteralPath $file)){return}
 $saved=Get-Content -LiteralPath $file -Raw|ConvertFrom-Json
 if($saved.Version -ne 1 -or -not $saved.Receipt -or -not $saved.State){throw 'Повреждены сведения восстановления .MGHelper. Файлы игры не изменены.'}
 $game=Split-Path $script:RoSharedRoot
 $seen=@{}
 foreach($e in @($saved.Receipt.Archives)){
  $spec=$seed|Where-Object Name -eq $e.Name|Select-Object -First 1
  if(-not $spec -or $seen.ContainsKey($e.Name) -or [IO.Path]::GetFullPath($e.Target) -ne [IO.Path]::GetFullPath((Join-Path $game $spec.RelativePath))){throw 'Хранилище восстановления относится к другой папке РО или повреждено.'}
  if($e.OriginalHash -ne $spec.OriginalHash){return}
  $seen[$e.Name]=$true
  # Never import stale metadata over a newer game update.
  if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -notin @($e.Hash,$e.OriginalHash)){return}
 }
 if($seen.Count -ne @($seed).Count){throw 'Неполные сведения восстановления .MGHelper.'}
 foreach($owned in @($saved.State.Owned)){
  if($owned.Hash -notmatch '^[A-Fa-f0-9]{64}$' -or $owned.Baseline -ne ('Data\BaselinePayloads\'+$owned.Hash+'.bin')){throw 'Некорректная запись восстановления ресурсов.'}
  $source=Join-Path $script:RoSharedRoot ('BaselinePayloads\'+$owned.Hash+'.bin')
  if(-not(Test-Path -LiteralPath $source) -or (FileHash $source) -ne $owned.Hash){throw 'Повреждён ресурс восстановления .MGHelper.'}
 }
 foreach($owned in @($saved.State.Owned)){
  $dest=Join-Path $data ('BaselinePayloads\'+$owned.Hash+'.bin');[void][IO.Directory]::CreateDirectory((Split-Path $dest))
  Copy-Item -LiteralPath (Join-Path $script:RoSharedRoot ('BaselinePayloads\'+$owned.Hash+'.bin')) -Destination $dest -Force
  if((FileHash $dest) -ne $owned.Hash){throw 'Не удалось проверить импортированный ресурс восстановления.'}
 }
 $saved.State.LastJournal=''
 SaveJson $saved.State (Join-Path $data 'state.json');SaveJson $saved.Receipt $rp
 Write-Host 'Установка и данные восстановления найдены в папке РО. Оригиналы доступны новой копии программы.' -ForegroundColor Green
}
function PublishSharedRoState($data,$seed){
 if(-not $script:RoSharedRoot){return}
 $rp=Join-Path $data 'installation.json';$sp=Join-Path $data 'state.json'
 if(-not(Test-Path $rp) -or -not(Test-Path $sp)){return}
 $receipt=Get-Content -LiteralPath $rp -Raw|ConvertFrom-Json;$state=Get-Content -LiteralPath $sp -Raw|ConvertFrom-Json
 if($receipt.Status -notin @('Installed','OriginalsRestored')){return}
 foreach($e in @($receipt.Archives)){
  if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -ne $(if($receipt.Status -eq 'Installed'){$e.Hash}else{$e.OriginalHash})){return}
 }
 $targets=@{};foreach($s in $seed){$p=Join-Path (Split-Path $script:RoSharedRoot) $s.RelativePath;$targets[$s.Name]=[pscustomobject]@{Path=$p;Hash=(FileHash $p)}}
 $originalDir=EnsureOriginals $targets $seed ([pscustomobject]@{OriginalBackupRoot=''}) $data
 $receipt.OriginalDir=$originalDir
 foreach($e in $receipt.Archives){$e.OriginalFile=Join-Path $originalDir $e.Name}
 foreach($owned in @($state.Owned)){
  if($owned.Hash -notmatch '^[A-Fa-f0-9]{64}$' -or $owned.Baseline -ne ('Data\BaselinePayloads\'+$owned.Hash+'.bin')){throw 'Некорректный путь ресурса восстановления.'}
  $src=Join-Path (BridgeHome) $owned.Baseline;$dest=Join-Path $script:RoSharedRoot ('BaselinePayloads\'+$owned.Hash+'.bin')
  if((FileHash $src) -ne $owned.Hash){throw 'Повреждён ресурс восстановления.'}
  if(-not(Test-Path -LiteralPath $dest) -or (FileHash $dest) -ne $owned.Hash){[void][IO.Directory]::CreateDirectory((Split-Path $dest));Copy-Item -LiteralPath $src -Destination $dest -Force;if((FileHash $dest) -ne $owned.Hash){throw 'Не удалось проверить общую копию ресурса восстановления.'}}
 }
 SaveJson ([pscustomobject]@{Version=1;Receipt=$receipt;State=$state}) (Join-Path $script:RoSharedRoot 'recovery.json')
 SaveJson $receipt $rp
}
function SeedId($seed) {
 [string[]]$keys=@($seed|ForEach-Object {$_.Name+'|'+$_.OriginalHash})
 [Array]::Sort($keys,[StringComparer]::Ordinal)
 $bytes=[Text.Encoding]::UTF8.GetBytes(($keys -join "`n"))
 return (BytesHash $bytes).Substring(0,20)
}
function EnsureOriginals($targets,$seed,$config,$data) {
 $root=if($script:RoSharedRoot){Join-Path $script:RoSharedRoot 'Originals'}else{Join-Path $data 'Originals'};New-Item -ItemType Directory -Force -Path $root|Out-Null
 # Reuse the newest backup set that still matches this RO version, then extend it.
 # Adding a managed archive must never invalidate originals already proven for this build.
 $dir=$null;$known=@{};$verified=@{};$created=0
 foreach($d in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue|Sort-Object LastWriteTimeUtc -Descending)){
  $mp=Join-Path $d.FullName 'manifest.json'
  if(-not(Test-Path -LiteralPath $mp)){continue}
  $m=$null;try{$m=Get-Content -Raw $mp|ConvertFrom-Json}catch{continue}
  $entries=@($m.Archives|Where-Object {$_.Name -and $seed.Name -contains $_.Name})
  if(-not $entries.Count){continue}
  $ok=$true
  foreach($e in $entries){
   $s=$seed|Where-Object Name -eq $e.Name|Select-Object -First 1
   if($e.Hash -ne $s.OriginalHash){$ok=$false;break}
   $p=Join-Path $d.FullName $e.File
   if(-not(Test-Path -LiteralPath $p) -or (FileHash $p) -ne $e.Hash){$ok=$false;break};$verified[$p]=$e.Hash
  }
  if(-not $ok){continue}
  # Missing archives may only be added from a file that is still pristine.
  foreach($s in $seed){
   if(@($entries|Where-Object Name -eq $s.Name).Count -eq 1){continue}
   if($targets[$s.Name].Hash -ne $s.OriginalHash){$ok=$false;break}
  }
  if($ok){$dir=$d.FullName;foreach($e in $entries){$known[$e.Name]=$e};break}
 }
 if(-not $dir){$dir=Join-Path $root (SeedId $seed)}
 New-Item -ItemType Directory -Force -Path $dir|Out-Null
 $records=[Collections.Generic.List[object]]::new()
 foreach($s in $seed){
  $dest=Join-Path $dir $s.Name
  if(Test-Path -LiteralPath $dest){
   if(-not $verified.ContainsKey($dest) -and (FileHash $dest) -ne $s.OriginalHash){throw "Сохранённый оригинал повреждён или относится к другой версии: $($s.Name). Файлы игры не изменены."}
  }else{
   $src=$null
   if($targets[$s.Name].Hash -eq $s.OriginalHash){$src=$targets[$s.Name].Path}
   if(-not $src){$src=FindVerifiedOriginal $data $seed $s.Name}
   if(-not $src -and $config.OriginalBackupRoot){
    $import=Join-Path $config.OriginalBackupRoot ('Originals\'+$s.Name)
    if((Test-Path -LiteralPath $import) -and (FileHash $import) -eq $s.OriginalHash){$src=$import}
   }
   if(-not $src){throw "Перед первой установкой нужен чистый РО этой версии: $($s.Name) уже изменён. Выполни проверку файлов в лаунчере либо укажи свою проверенную чистую копию OriginalBackupRoot. Изменённые файлы не сохраняются под видом оригиналов."}
   Copy-Item -LiteralPath $src -Destination $dest -Force
   $created++
   if((FileHash $dest) -ne $s.OriginalHash -or (Get-Item -LiteralPath $dest).Length -ne $s.Size){throw 'Не удалось проверить сохранённый оригинал. Установка отменена.'}
  }
  $records.Add([pscustomobject]@{Name=$s.Name;File=$s.Name;Hash=$s.OriginalHash;Size=$s.Size;Target=$targets[$s.Name].Path;Ticks=(Get-Item -LiteralPath $dest).LastWriteTimeUtc.Ticks})
 }
 SaveJson ([pscustomobject]@{Version=2;CreatedUtc=[datetime]::UtcNow.ToString('o');Archives=@($records.ToArray())}) (Join-Path $dir 'manifest.json')
 Write-Host "Оригиналы проверены: $($records.Count). Новых копий: $created; повторно использовано: $($records.Count-$created)." -ForegroundColor Green
 return $dir
}
function FindVerifiedOriginal($data,$seed,[string]$name){
 $spec=$seed|Where-Object Name -eq $name|Select-Object -First 1
 if(-not $spec -or [IO.Path]::GetFileName($name) -ne $name){return $null}
 $roots=@((Join-Path $data 'Originals'));if($script:RoSharedRoot){$roots=@((Join-Path $script:RoSharedRoot 'Originals'))+$roots}
 foreach($root in $roots){foreach($dir in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)){
  if($dir.Attributes -band [IO.FileAttributes]::ReparsePoint){continue}
  $file=Join-Path $dir.FullName $name
  if(-not(Test-Path -LiteralPath $file -PathType Leaf)){continue}
  $item=Get-Item -LiteralPath $file
  if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){continue}
  if($item.Length -eq $spec.Size -and (FileHash $file) -eq $spec.OriginalHash){return $file}
 }}
 return $null
}
function WriteInstallationReceipt($state,$targets,$originalDir,$sourceFile,$sourceHash,$cleanHash,$run,$data,[bool]$prepareOnly=$false){
 $m=Get-Content -Raw (Join-Path $originalDir 'manifest.json')|ConvertFrom-Json
 $rows=@(foreach($t in $targets.Values){
  $installed=$state.Installed|Where-Object Name -eq $t.Name|Select-Object -First 1
  if(-not $installed -or (-not $prepareOnly -and (FileHash $t.Path) -ne $installed.Hash)){throw 'Финальная проверка установленного архива не пройдена'}
  $o=$m.Archives|Where-Object Name -eq $t.Name|Select-Object -First 1
  [pscustomobject]@{Name=$t.Name;Target=$t.Path;Hash=$installed.Hash;Size=$t.Size;OriginalHash=$o.Hash;OriginalFile=(Join-Path $originalDir $o.File)}
 })
 $metadata=@(foreach($p in @((Join-Path (Split-Path (Split-Path $sourceFile)) 'common.rpf'),(Join-Path $env:LOCALAPPDATA 'MiamiGraphics\install_state.json'))+@($script:sourceDependencyFiles)){if(Test-Path -LiteralPath $p){[pscustomobject]@{File=$p;Hash=(FileHash $p)}}})
 $receipt=[pscustomobject]@{MetadataSources=$metadata;Status='Installed';CreatedUtc=[datetime]::UtcNow.ToString('o');SourceFile=$sourceFile;SourceHash=$sourceHash;CleanHash=$cleanHash;Run=$run;OriginalDir=$originalDir;Archives=$rows}
 if($prepareOnly){return $receipt}
 SaveJson $receipt (Join-Path $data 'installation.json')
}
function VerifyInstallation($data,$run){
 $rp=Join-Path $data 'installation.json'
 if(-not(Test-Path -LiteralPath $rp)){throw 'У этого инструмента ещё нет подтверждённой установки. Выбери перенос редукса.'}
 $receipt=Get-Content -Raw $rp|ConvertFrom-Json
 $rows=@(foreach($e in $receipt.Archives){
  $hash=if(Test-Path -LiteralPath $e.Target){FileHash $e.Target}else{''}
  $status=if(-not $hash){'Missing'}elseif($hash -eq $e.Hash -and $receipt.Status -eq 'Installed'){'Installed'}elseif($hash -eq $e.OriginalHash){'Original'}else{'ChangedOrUpdated'}
  [pscustomobject]@{Name=$e.Name;Status=$status;Hash=$hash;Expected=$e.Hash;Target=$e.Target}
 })
 $all=($receipt.Status -eq 'Installed' -and @($rows|Where-Object Status -ne 'Installed').Count -eq 0)
 $sourceStatus=if(Test-Path -LiteralPath $receipt.SourceFile){if((FileHash $receipt.SourceFile) -eq $receipt.SourceHash){'Unchanged'}else{'Changed'}}else{'Missing'}
 foreach($m in $receipt.MetadataSources){if(-not(Test-Path -LiteralPath $m.File) -or (FileHash $m.File) -ne $m.Hash){$sourceStatus='Changed'}}
 $result=[pscustomobject]@{CheckedUtc=[datetime]::UtcNow.ToString('o');AllInstalled=$all;SourceStatus=$sourceStatus;Archives=$rows;VisualEffects='NotVerifiedByFileHashes'}
 SaveJson $result (Join-Path $run 'installed-verification.json')
 $labels=@{Installed='Редукс установлен';Original='Чистый оригинал';Missing='Файл отсутствует';ChangedOrUpdated='Изменён или обновлён'}
 $rows|Select-Object Name,@{Name='Состояние';Expression={$labels[$_.Status]}}|Format-Table -AutoSize|Out-Host
 if($all){Write-Host 'Все установленные файлы совпадают с проверенной установкой. Лаунчер их не заменил.' -ForegroundColor Green}
 elseif(@($rows|Where-Object Status -ne 'Original').Count -eq 0){Write-Host 'Сейчас стоят чистые оригиналы. Редукс не установлен.' -ForegroundColor Yellow}
 else{Write-Host 'Есть оригинальные, отсутствующие или изменённые файлы. Редукс полностью НЕ подтверждён. Обновление автоматически не перезаписывается.' -ForegroundColor Yellow}
 if($sourceStatus -ne 'Unchanged'){Write-Host "Сборка Miami: $sourceStatus. Для нового редукса выполни перенос заново." -ForegroundColor Yellow}
 Write-Host 'Отображение отдельных эффектов проверяется в игре. Побайтовый контроль подтверждает файлы, а не работу серверных эффектов.'
 return $result
}
function RestoreOriginals($data,$state,$statePath,$run,$config=$null){
 AssertStopped
 $rp=Join-Path $data 'installation.json'
 if(-not(Test-Path -LiteralPath $rp)){throw 'Нет подтверждённой установки и привязанной чистой копии для восстановления.'}
 $receipt=Get-Content -Raw $rp|ConvertFrom-Json
 if($receipt.Status -eq 'OriginalsRestored'){
  $allClean=$true;foreach($e in $receipt.Archives){if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -ne $e.OriginalHash){$allClean=$false;break}}
  if($allClean){ReleaseOriginalCopies $data $receipt $state ([bool]$config.KeepOriginalsAfterRestore);Write-Host 'Чистые оригиналы уже стоят. Повторное копирование не требуется.' -ForegroundColor Green;return}
 }
 $originalDir=$receipt.OriginalDir
 $m=Get-Content -Raw (Join-Path $originalDir 'manifest.json')|ConvertFrom-Json
 # Preflight all sources and all destinations before any game writes.
 foreach($e in $m.Archives){
  $p=Join-Path $originalDir $e.File
  if((FileHash $p) -ne $e.Hash){throw "Повреждён оригинал $($e.Name)"}
  $known=@($e.Hash)+@($receipt.Archives|Where-Object Name -eq $e.Name|ForEach-Object Hash)
  if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -notin $known){throw "РО изменился или обновился: $($e.Name). Старые оригиналы поверх неизвестной версии не устанавливаются."}
 }
 $entries=@(foreach($e in $m.Archives){
  if((FileHash $e.Target) -eq $e.Hash){continue}
  $before=Join-Path $run ('before-'+$e.Name);$after=Join-Path $originalDir $e.File
  Copy-Item -LiteralPath $e.Target -Destination $before
  [pscustomobject]@{Name=$e.Name;Target=$e.Target;Before=$before;BeforeHash=(FileHash $before);After=$after;AfterShared=$true;AfterHash=$e.Hash;Ticks=(Get-Item -LiteralPath $e.Target).LastWriteTimeUtc.Ticks}
 })
 $journal=[pscustomobject]@{Status='Prepared';Kind='RestoreOriginals';NativeAudioBefore=@($state.NativeAudioMoves|Where-Object {$_});NativeAudioAfter=@();ReceiptBefore=$receipt;LastJournalBefore=$state.LastJournal;Entries=$entries;InstalledBefore=@($state.Installed);OwnedBefore=@($state.Owned);InstalledAfter=@();OwnedAfter=@()}
 $jp=Join-Path $run 'transaction.json';SaveJson $journal $jp
 CommitJournal $journal $jp
 $state|Add-Member NoteProperty NativeAudioMoves @() -Force;$state.Installed=@();$state.Owned=@();$state.LastJournal='';SaveJson $state $statePath
 $receipt.Status='OriginalsRestored';SaveJson $receipt $rp
 ReleaseOriginalCopies $data $receipt $state ([bool]$config.KeepOriginalsAfterRestore)
 ClearOldRuns (Join-Path $data 'Runs') @($run)
 Write-Host 'Чистые оригиналы управляемых архивов восстановлены и проверены.' -ForegroundColor Green
}

function RestorePreviousMetadata($journal,$state,$statePath,$data){
 $state|Add-Member NoteProperty NativeAudioMoves @($journal.NativeAudioBefore|Where-Object {$_}) -Force
 $state.Installed=@($journal.InstalledBefore);$state.Owned=@($journal.OwnedBefore)
 $state.LastJournal=if($journal.LastJournalBefore){$journal.LastJournalBefore}else{''}
 # Only the last rollback is retained. An older install may have been pruned;
 # keep the restored state but do not leave a dangling rollback pointer.
 if($state.LastJournal -and -not(Test-Path -LiteralPath (Join-Path (BridgeHome) $state.LastJournal))){$state.LastJournal=''}
 SaveJson $state $statePath
 $rp=Join-Path $data 'installation.json'
 if($journal.ReceiptBefore){SaveJson $journal.ReceiptBefore $rp}
 elseif(Test-Path $rp){$r=Get-Content -Raw $rp|ConvertFrom-Json;$r.Status='RolledBack';SaveJson $r $rp}
}
# Keeps rollback and compression caches, drops stale prepared runs.
function ClearOldRuns($runs,$keep){
 $keepFull=@($keep|Where-Object {$_}|ForEach-Object {[IO.Path]::GetFullPath($_)})
 $dirs=@(Get-ChildItem -LiteralPath $runs -Directory -ErrorAction SilentlyContinue|Sort-Object Name -Descending)
 foreach($d in $dirs){
  $full=[IO.Path]::GetFullPath($d.FullName)
  $keepThis=$keepFull -contains $full
  if(-not $keepThis){
   $j=Join-Path $full 'transaction.json'
   if(Test-Path -LiteralPath $j){try{$o=Get-Content -Raw $j|ConvertFrom-Json;if($o.Status -eq 'Installing'){$keepThis=$true}}catch{$keepThis=$true}}
  }
  if($keepThis){continue}
  try{RemoveGeneratedItem $full $runs}catch{Write-Host "Не удалось очистить старую сборку: $($d.Name)" -ForegroundColor Yellow}
 }
}
function ReadRoTargetInventory($seed,[string]$root,$state,$receiptHashes){
 $rows=[Collections.Generic.List[object]]::new()
 foreach($s in @($seed)){
  $path=Join-Path $root $s.RelativePath
  $status='Missing';$size=$null;$hash='';$ticks=0
  if(Test-Path -LiteralPath $path -PathType Leaf){
   $item=Get-Item -LiteralPath $path;$size=$item.Length;$ticks=$item.LastWriteTimeUtc.Ticks
   if($size -ne $s.Size){$status='SizeMismatch'}else{
    $hash=FileHash $path
    $last=@($state.Installed|Where-Object Name -eq $s.Name|Select-Object -First 1)
    if($hash -eq $s.OriginalHash){$status='Original'}
    elseif(($last.Count -and $hash -eq $last[0].Hash) -or $hash -eq $receiptHashes[$s.Name]){$status='PreviousInstallation'}
    elseif($hash -in @($s.KnownHashes)){$status='KnownLocalHash'}
    else{$status='UnknownHash'}
   }
  }
  $rows.Add([pscustomobject]@{Name=$s.Name;Path=$path;Status=$status;Size=$size;ExpectedSize=$s.Size;Hash=$hash;ExpectedOriginalHash=$s.OriginalHash;Ticks=$ticks;RelativePath=$s.RelativePath})
 }
 return $rows.ToArray()
}

