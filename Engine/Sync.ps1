param(
 [ValidateSet('Check','Prepare','Apply','Restore','Verify','Originals')][string]$Mode='Apply',
 [string]$SourceGta='', [string]$RussiaOnline='', [string]$MiamiApp='', [string]$CleanUpdate='',
 [switch]$NonInteractive, [switch]$SkipLauncherCheck
)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
if($PSVersionTable.PSVersion.Major -lt 7){throw 'Требуется PowerShell 7.'}
$global:SkipLauncherCheck=$SkipLauncherCheck.IsPresent
. "$PSScriptRoot\Core.ps1"
. "$PSScriptRoot\Lifecycle.ps1"
. "$PSScriptRoot\Audio.ps1"
. "$PSScriptRoot\AudioStorage.ps1"
. "$PSScriptRoot\Effects.ps1"
. "$PSScriptRoot\Storage.ps1"
. "$PSScriptRoot\Report.ps1"
. "$PSScriptRoot\Selections.ps1"
$script:performanceRows=[Collections.Generic.List[object]]::new()
$script:performanceWatch=[Diagnostics.Stopwatch]::StartNew();$script:performanceStage='Startup';$script:performanceAt=0.0
function StartPerformanceStage([string]$name){
 $now=$script:performanceWatch.Elapsed.TotalSeconds
 $row=[pscustomobject]@{Stage=$script:performanceStage;Seconds=[math]::Round($now-$script:performanceAt,3);TotalSeconds=[math]::Round($now,3)}
 $script:performanceRows.Add($row)
 Write-Host ('[Время] {0}: {1:N1} с' -f $row.Stage,$row.Seconds)
 $script:performanceStage=$name;$script:performanceAt=$now
}
Add-Type -TypeDefinition 'using System; public static class MiamiRoBytes { public static bool Same(byte[] a, byte[] b) { if(a==null || b==null) return a==b; return a.AsSpan().SequenceEqual(b); } }'
$configFile=Join-Path $PSScriptRoot 'config.json'
if(-not(Test-Path -LiteralPath $configFile)){
 SaveJson ([pscustomobject]@{SourceGta='';RussiaOnline='';MiamiApp='';CleanUpdate='';KeepCustomMinimap=$true;BellGainDb=0;OriginalBackupRoot='';KeepOriginalsAfterRestore=$false}) $configFile
}
try{$config=Get-Content -LiteralPath $configFile -Raw|ConvertFrom-Json;if($null -eq $config -or $config.GetType() -ne [System.Management.Automation.PSCustomObject]){throw 'Expected settings object'}}catch{throw 'Повреждён config.json в папке программы. Удали этот файл: при следующем запуске он будет создан заново. Сохранённые пути находятся отдельно в Data\paths.json.'}
$data=Join-Path (BridgeHome) 'Data';$runs=Join-Path $data 'Runs'
New-Item -ItemType Directory -Force $data,$runs|Out-Null
$sharedSeed=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'targets.json') -Raw|ConvertFrom-Json
$sharedRo=$RussiaOnline
if(-not $sharedRo){$sharedRo=$config.RussiaOnline}
if(-not $sharedRo -and (Test-Path -LiteralPath (Join-Path $data 'paths.json'))){try{$sharedRo=(Get-Content -LiteralPath (Join-Path $data 'paths.json') -Raw|ConvertFrom-Json).RussiaOnline}catch{}}
SetRoSharedStore $sharedRo $sharedSeed
$lockStream=$null;$installerMutex=$null;$transcribing=$false;$operationFailed=$false
$privateTemp=$null;$previousTemp=$env:TEMP;$previousTmp=$env:TMP
try{
 $installerMutex=OpenInstallerLock
 if($Mode -eq 'Apply'){Write-Host "PREFLIGHT`tПроверяем запущенные программы...";AssertStopped}
 $lockStream=[IO.File]::Open((Join-Path $data 'sync.lock'),'OpenOrCreate','ReadWrite','None')
 $run=Join-Path $runs (([datetime]::UtcNow.ToString('yyyyMMdd-HHmmss'))+'-'+[guid]::NewGuid().ToString('N').Substring(0,6))
 New-Item -ItemType Directory -Path $run|Out-Null
 $privateTemp=Join-Path $run 'Temp'
 [void][IO.Directory]::CreateDirectory($privateTemp)
 $tempProbe=Join-Path $privateTemp 'write-test.tmp'
 [IO.File]::WriteAllText($tempProbe,'ok');[IO.File]::Delete($tempProbe)
 $env:TEMP=$privateTemp;$env:TMP=$privateTemp
 Start-Transcript -LiteralPath (Join-Path $run 'console.log')|Out-Null;$transcribing=$true
 if($script:BridgeEngineRevision -ne '2026.12.06-preflight.1'){throw 'Неполное обновление Engine: Sync.ps1 и Core.ps1 из разных выпусков. Замени всю папку Engine из ZIP, сохранив свою Data.'}
 $engineInfo=[pscustomobject]@{Revision=$script:BridgeEngineRevision;Directory=$PSScriptRoot;CoreHash=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'Core.ps1') -Algorithm SHA256).Hash;ProcessId=$PID;PowerShell=$PSVersionTable.PSVersion.ToString()}
 SaveJson $engineInfo (Join-Path $run 'engine-info.json')
 Write-Host "Движок MGHelper: $($engineInfo.Revision). Engine: $PSScriptRoot"
 if(-not $script:RoSharedRoot -and $Mode -in @('Originals','Verify')){
  [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'ReduxBridge.Discovery.dll')))
  $restoreRoots=@([ReduxBridgeDiscovery.Finder]::Known([string]$sharedSeed[0].RelativePath).Targets|Where-Object {Test-Path -LiteralPath (Join-Path $_ '.MGHelper\recovery.json')}|Select-Object -Unique)
  if($restoreRoots.Count -eq 1){SetRoSharedStore $restoreRoots[0] $sharedSeed}
  elseif($restoreRoots.Count -gt 1){throw 'Найдено несколько папок РО с резервными копиями. Выбери нужную папку в разделе «Папки».'}
 }
 ReadSharedRoState $sharedSeed $data
 $statePath=Join-Path $data 'state.json'
 $state=if(Test-Path -LiteralPath $statePath){Get-Content -Raw $statePath|ConvertFrom-Json}else{[pscustomobject]@{Version=1;Installed=@();Owned=@();LastJournal=''}}
 $receiptFile=Join-Path $data 'installation.json'
 $receiptHashes=@{}
 if(Test-Path -LiteralPath $receiptFile){try{$rc=Get-Content -Raw $receiptFile|ConvertFrom-Json;foreach($ra in @($rc.Archives)){if($ra.Name -and $ra.Hash){$receiptHashes[$ra.Name]=$ra.Hash}}}catch{}}
 foreach($f in Get-ChildItem -LiteralPath $data -Filter 'transaction.json' -Recurse -File){
  $j=Get-Content -Raw $f.FullName|ConvertFrom-Json
  if($j.Status -eq 'Installing'){Write-Host 'Найден незавершённый запуск. Восстанавливаю предыдущие файлы.';RollbackJournal $j $f.FullName;RestorePreviousMetadata $j $state $statePath $data}
 }
 # Recover a completed install if power was lost after replacement but before state.json was saved.
 foreach($f in Get-ChildItem -LiteralPath $runs -Filter 'transaction.json' -Recurse -File|Sort-Object LastWriteTimeUtc -Descending){
  $j=Get-Content -Raw $f.FullName|ConvertFrom-Json
  if($j.Status -ne 'Installed' -or $j.Kind -eq 'RestoreOriginals' -or -not $j.InstalledAfter){continue}
  $rel=[IO.Path]::GetRelativePath((BridgeHome),$f.FullName)
  if($state.LastJournal -ne $rel){
   $journalMatches=$true;foreach($e in $j.Entries){if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -ne $e.AfterHash){$journalMatches=$false;break}}
   if($journalMatches){$state|Add-Member NoteProperty NativeAudioMoves @($j.NativeAudioAfter|Where-Object {$_}) -Force;$state.Installed=@($j.InstalledAfter);$state.Owned=@($j.OwnedAfter);$state.LastJournal=$rel;SaveJson $state $statePath;Write-Host 'Состояние последней завершённой установки восстановлено из журнала.'}
  }
  break
 }
 # Recover receipt metadata only when the completed transaction still matches every target.
 $latest=@(Get-ChildItem -LiteralPath $runs -Filter transaction.json -Recurse -File|Sort-Object LastWriteTimeUtc -Descending|Select-Object -First 1)
 if($latest.Count){
  $j=Get-Content -Raw $latest[0].FullName|ConvertFrom-Json
  if($j.Status -eq 'Installed' -and $j.ReceiptAfter){
   $ok=$true;foreach($e in $j.ReceiptAfter.Archives){if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -ne $e.Hash){$ok=$false;break}}
   if($ok){SaveJson $j.ReceiptAfter (Join-Path $data 'installation.json');$receiptHashes=@{};foreach($ra in @($j.ReceiptAfter.Archives)){if($ra.Name -and $ra.Hash){$receiptHashes[$ra.Name]=$ra.Hash}}}
  }
  if($j.Status -eq 'Installed' -and $j.Kind -eq 'RestoreOriginals'){
   $ok=$true;foreach($e in $j.Entries){if(-not(Test-Path -LiteralPath $e.Target) -or (FileHash $e.Target) -ne $e.AfterHash){$ok=$false;break}}
   if($ok){$state|Add-Member NoteProperty NativeAudioMoves @() -Force;$state.Installed=@();$state.Owned=@();$state.LastJournal='';SaveJson $state $statePath;$rp=Join-Path $data 'installation.json';if(Test-Path $rp){$r=Get-Content -Raw $rp|ConvertFrom-Json;$r.Status='OriginalsRestored';SaveJson $r $rp}}
  }
 }
 if($Mode -eq 'Verify'){$result=VerifyInstallation $data $run;if(-not $result.AllInstalled){exit 2};return}
 if($Mode -eq 'Originals'){RestoreOriginals $data $state $statePath $run $config;PublishSharedRoState $data $sharedSeed;return}
 if($Mode -eq 'Restore'){
  if(-not $state.LastJournal){throw 'У этого батника ещё нет выполненной установки для отката.'}
  $jp=Join-Path (BridgeHome) $state.LastJournal;$j=Get-Content -Raw $jp|ConvertFrom-Json
  if($j.Status -ne 'Installed'){throw 'Последняя установка уже отменена или не была завершена.'}
  RollbackJournal $j $jp
  RestorePreviousMetadata $j $state $statePath $data
  PublishBundle $j.Entries (BridgeHome) $true
  $rp=Join-Path $data 'installation.json';if(Test-Path $rp){$r=Get-Content -Raw $rp|ConvertFrom-Json;$r.Status='RolledBack';SaveJson $r $rp}
  if(-not @($state.Installed).Count -and $j.ReceiptAfter){ReleaseOriginalCopies $data $j.ReceiptAfter $state ([bool]$config.KeepOriginalsAfterRestore)}
  ClearOldRuns $runs @($run,$(if($state.LastJournal){Split-Path (Join-Path (BridgeHome) $state.LastJournal) -Parent}))
  Write-Host 'Откат выполнен и проверен.' -ForegroundColor Green
  return
 }
 if($Mode -eq 'Apply'){Write-Host "PREFLIGHT`tПроверяем запущенные программы...";AssertStopped}
 [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'ReduxBridge.Discovery.dll')))
 $discoveryProbe=[string](@(Get-Content -Raw "$PSScriptRoot\targets.json"|ConvertFrom-Json)[0].RelativePath)
 $knownFolders=[ReduxBridgeDiscovery.Finder]::Known($discoveryProbe)
 $script:diskFolders=$null
 $script:diskSearchMask=0
 function SearchDiskFolders([int]$needed=7,[bool]$stopWhenFound=$false) {
  if($null -eq $script:diskFolders -or ($script:diskSearchMask -band $needed) -ne $needed){
   Write-Host 'Ищу папки GTA, РО и Miami на всех локальных дисках. Это может занять время...' -ForegroundColor Cyan
   $result=[ReduxBridgeDiscovery.Finder]::ScanNeeded([ReduxBridgeDiscovery.Finder]::LocalRoots(),$discoveryProbe,$needed,$stopWhenFound,[Threading.CancellationToken]::None,$null)
   if($stopWhenFound){return $result}
   $script:diskFolders=$result
   $script:diskSearchMask=$needed
  }
  return $script:diskFolders
 }
 function ChoosePath($explicit,$configured,$candidates,$testChild,$title){
  foreach($p in @($explicit,$configured)+@($candidates)){
   if($p -and (Test-Path -LiteralPath (Join-Path $p $testChild))){return (Resolve-Path -LiteralPath $p).Path}
  }
  $needed=if($testChild -eq 'update\update.rpf'){1}elseif($testChild -eq 'MiamiGraphics.Core.dll'){4}else{2}
  $found=SearchDiskFolders $needed $true
  foreach($p in @($found.Sources)+@($found.Targets)+@($found.Miami)){
   if($p -and (Test-Path -LiteralPath (Join-Path $p $testChild))){return $p}
  }
  if($NonInteractive){throw "Не найдено: $title. Выбери папку через кнопку «Папки»."}
  $p=(Read-Host "$title — вставь полный путь к папке").Trim('"')
  if(-not(Test-Path -LiteralPath (Join-Path $p $testChild))){throw "Неверный путь: $p"}
  return (Resolve-Path -LiteralPath $p).Path
 }
 $localPaths=$null;$localPathsFile=Join-Path $data 'paths.json'
 if(Test-Path -LiteralPath $localPathsFile){try{$localPaths=Get-Content -LiteralPath $localPathsFile -Raw|ConvertFrom-Json}catch{}}
 $sourceCandidates=@($knownFolders.Sources)+@($localPaths.SourceGta)
 $SourceGta=ChoosePath $SourceGta $config.SourceGta $sourceCandidates 'update\update.rpf' 'GTA V с установленным редуксом Miami'
 $sourceValidation=ResolveMiamiSource $SourceGta (Join-Path $env:LOCALAPPDATA 'MiamiGraphics') $sourceCandidates
 if($sourceValidation.Status -eq 'Mismatch'){
  $found=SearchDiskFolders 1 $false
  $extra=@($found.Sources|Where-Object {$_ -notin @($sourceValidation.Checked.Root)})
  if($extra.Count){$retry=ResolveMiamiSource '' (Join-Path $env:LOCALAPPDATA 'MiamiGraphics') $extra;if($retry.Status -ne 'Mismatch'){$sourceValidation=$retry}}
 }
 SaveJson $sourceValidation (Join-Path $run 'miami-source-validation.json')
 if($sourceValidation.Status -eq 'Mismatch'){
  throw "Файлы GTA не совпадают с данными установленного редукса Miami. Проверь путь GTA через кнопку «Папки»: он должен совпадать с Miami. Если путь верный, сведения Miami устарели. Диагностика: $(Join-Path $run 'miami-source-validation.json')"
 }
 if($sourceValidation.Status -eq 'CorrectedSourcePath'){Write-Host "Найдена другая папка с установленным редуксом Miami: $($sourceValidation.SourceGta). Использую её." -ForegroundColor Cyan}
 $SourceGta=$sourceValidation.SourceGta
 $MiamiApp=ChoosePath $MiamiApp $config.MiamiApp (@($knownFolders.Miami)+@($localPaths.MiamiApp,(Join-Path $env:ProgramFiles 'Miami Graphics\app'),(Join-Path $env:LOCALAPPDATA 'Programs\Miami Graphics\app'))) 'MiamiGraphics.Core.dll' 'Папка приложения Miami Graphics (app)'
 $seed=Get-Content -Raw "$PSScriptRoot\targets.json"|ConvertFrom-Json
 $roProbe=$seed[0].RelativePath
 $roCandidates=@(Get-PSDrive -PSProvider FileSystem|ForEach-Object {Join-Path $_.Root 'Games\MAJESTIC_GTA\Russia Online'})
 $roCandidates=@($localPaths.RussiaOnline)+@($knownFolders.Targets)+$roCandidates
 $launcherPaths=Join-Path $env:APPDATA 'majestic-launcher\Multiplayer\majestic.json'
 if(Test-Path -LiteralPath $launcherPaths){try{$launcherSettings=Get-Content -LiteralPath $launcherPaths -Raw|ConvertFrom-Json;if($launcherSettings.gtapath){$roCandidates=@($launcherSettings.gtapath)+$roCandidates}}catch{}}
 $RussiaOnline=ChoosePath $RussiaOnline $config.RussiaOnline $roCandidates $roProbe 'Папка Russia Online'
 if($Mode -eq 'Apply'){
  Write-Host "PREFLIGHT`tПроверяем свободное место и доступ к файлам..."
  AssertInstallationSpace (InstallationSpacePlan $seed $data $RussiaOnline (Get-Item -LiteralPath (Join-Path $SourceGta 'update\update.rpf')).Length)
  AssertInstallationAccess $seed $RussiaOnline $data
 }
 SetRoSharedStore $RussiaOnline $seed
 ReadSharedRoState $seed $data
 if(Test-Path -LiteralPath $statePath){$state=Get-Content -LiteralPath $statePath -Raw|ConvertFrom-Json}
 if(Test-Path -LiteralPath $receiptFile){$rc=Get-Content -LiteralPath $receiptFile -Raw|ConvertFrom-Json;$receiptHashes=@{};foreach($ra in @($rc.Archives)){if($ra.Name -and $ra.Hash){$receiptHashes[$ra.Name]=$ra.Hash}}}
 SaveJson ([pscustomobject]@{SourceGta=$SourceGta;RussiaOnline=$RussiaOnline;MiamiApp=$MiamiApp}) $localPathsFile
 if(-not $CleanUpdate){$CleanUpdate=$config.CleanUpdate}
 if(-not $CleanUpdate){
  $CleanUpdate=FindMiamiCleanUpdate $SourceGta
 }
 if(-not(Test-Path -LiteralPath $CleanUpdate)){throw 'Чистый update.rpf не найден. Без него нельзя отличить редукс от изменений версии игры.'}
 $CleanUpdate=(Resolve-Path -LiteralPath $CleanUpdate).Path
 $exe=Join-Path $SourceGta 'GTA5.exe'
 if(Test-Path $exe){
  $version=(Get-Item -LiteralPath $exe).VersionInfo.FileVersion
  if([IO.Path]::GetFileName($CleanUpdate) -match 'update_([\d.]+)\.rpf\.mgbak$' -and $version -ne $Matches[1]){throw "Версия GTA $version не совпадает с чистой копией $($Matches[1]). Выбери правильный CleanUpdate."}
 }
 EnableStableHashRoot $SourceGta
 $sourceCommon=Join-Path $SourceGta 'common.rpf';$sourceCommonHash=if(Test-Path -LiteralPath $sourceCommon){FileHash $sourceCommon}else{''}
 $sourceFile=Join-Path $SourceGta 'update\update.rpf'
 if($sourceFile -eq $CleanUpdate){throw 'Источник и чистая копия совпадают'}
 Write-Host "Источник Miami: $SourceGta`nРоссия Онлайн: $RussiaOnline`nРежим: $Mode"
 AssertMiamiRuntime $MiamiApp
 [AppContext]::SetData('APP_CONTEXT_BASE_DIRECTORY',$MiamiApp+'\')
 foreach($dll in @('RageLib.dll','RageLib.GTA5.dll','CodeWalker.Core.dll','MiamiGraphics.Core.dll')){$null=[Reflection.Assembly]::LoadFrom((Join-Path $MiamiApp $dll))}
 [MiamiGraphics.Core.Services.GunSounds.GunSoundKeys]::Ensure((Join-Path $MiamiApp 'additionals\keys'))
 $targets=@{};$desired=@{};$details=[Collections.Generic.List[object]]::new()
 $miamiState=Join-Path $env:LOCALAPPDATA 'MiamiGraphics\install_state.json'
 $script:sourceDependencyFiles=@();$sourceDependencyHashes=@{}
 $settingsBytes=if(Test-Path $miamiState){[IO.File]::ReadAllBytes($miamiState)}else{$null}
 $miamiSettings=if($null -ne $settingsBytes){[Text.Encoding]::UTF8.GetString($settingsBytes)|ConvertFrom-Json}else{$null}
 $miamiSettingsHash=if($null -ne $settingsBytes){BytesHash $settingsBytes}else{''}
 function Setting($o,$key){
  if($null -eq $o){return $null}
  foreach($p in $o.PSObject.Properties){if($p.Name -eq $key){return $p.Value};if($p.Value -is [pscustomobject]){$v=Setting $p.Value $key;if($null -ne $v){return $v}}}
  return $null
 }
 $inventory=@(ReadRoTargetInventory $seed $RussiaOnline $state $receiptHashes)
 $diagnosticFile=Join-Path $run 'ro-version.json'
 SaveJson ([pscustomobject]@{Version=1;RussiaOnline=$RussiaOnline;HasInstallationState=(@($state.Installed).Count -gt 0);HasReceipt=(Test-Path -LiteralPath $receiptFile);Archives=$inventory}) $diagnosticFile
 $unrecognized=@($inventory|Where-Object Status -in @('Missing','SizeMismatch','UnknownHash'))
 if($unrecognized.Count){
  foreach($entry in $unrecognized){Write-Host ("РО: {0}; {1}; размер {2}/{3}; SHA256 {4}" -f $entry.Name,$entry.Status,$entry.Size,$entry.ExpectedSize,$entry.Hash) -ForegroundColor Yellow}
  throw "Не распознаны файлы РО: $($unrecognized.Name -join ', '). Это может быть другая версия игры, изменённый файл или прежний перенос без его Data. Актуальная РО не обязательно совпадает с поддерживаемой версией. Если перенос уже был, запусти прежнюю папку программы с её Data и верни оригиналы. Если это чистая РО после проверки лаунчером, отправь ro-version.json для адаптации. Файлы игры не изменены. Диагностика: $diagnosticFile"
 }
 foreach($entry in $inventory){
  $targets[$entry.Name]=[pscustomobject]@{Name=$entry.Name;Path=$entry.Path;Hash=$entry.Hash;Size=$entry.Size;Ticks=$entry.Ticks;RelativePath=$entry.RelativePath}
  $desired[$entry.Name]=[Collections.Generic.Dictionary[string,byte[]]]::new()
 }
 # An official update can replace a previous installation with a newly supported
 # clean version. Never reuse that installation's per-resource baselines.
 if(@($state.Installed).Count -and (Test-Path -LiteralPath $receiptFile)){
  $previous=Get-Content -Raw $receiptFile|ConvertFrom-Json
  $changedVersion=@($seed|Where-Object {$s=$_;$o=$previous.Archives|Where-Object Name -eq $s.Name|Select-Object -First 1;$o -and $o.OriginalHash -ne $s.OriginalHash}).Count -gt 0
  if($changedVersion){
   if(@($seed|Where-Object {$targets[$_.Name].Hash -ne $_.OriginalHash}).Count){throw 'Версия РО изменилась: сначала восстанови чистые файлы новой версии в лаунчере'}
   $state|Add-Member NoteProperty NativeAudioMoves @() -Force;$state.Installed=@();$state.Owned=@();$state.LastJournal='';SaveJson $state $statePath
   Write-Host 'Обнаружена новая поддерживаемая чистая версия РО. Старые базы изменений не используются.' -ForegroundColor Yellow
  }
 }
 $originalDir=$null
 if($Mode -eq 'Apply'){Write-Host "PREFLIGHT`tПроверяем версию РО и резервные оригиналы..."}
 if($Mode -in @('Apply','Prepare')){$originalDir=EnsureOriginals $targets $seed $config $data}
 if($Mode -eq 'Apply'){Write-Host "PREFLIGHT`tПроверка пройдена. Начинаем подготовку редукса."}
 if($originalDir){EnableStableHashRoot $originalDir}
 function Want($arc,$p,$bytes,$reason){
  if(IsMajesticOnly $p){return}
  if($null -eq $bytes){throw "Пустой источник $arc/$p"}
  $desired[$arc][$p]=$bytes
  $details.Add([pscustomobject]@{Archive=$arc;Path=$p;Action=$reason;Hash=(BytesHash $bytes)})
 }
 StartPerformanceStage 'SourceComparison'
 Write-Host 'Сравниваю содержимое Miami с чистой GTA побайтово...'
 $sourceHash=FileHash $sourceFile;$cleanHash=FileHash $CleanUpdate
 if($miamiSettings.PostInstallSha256 -and $sourceHash -ne ([string]$miamiSettings.PostInstallSha256).Trim()){throw 'Файлы или настройки Miami изменились во время проверки. Дождись окончания изменений в Miami и повтори запуск.'}
 $fastFiles=FastPreparationFiles $SourceGta $CleanUpdate $MiamiApp $data $originalDir $state
 $fastKey=$null;$fastSourceKey=$null
 try{$fastKey=FastPreparationKey $fastFiles $targets $state $config;$fastSourceKey=FastPreparationKey @($fastFiles|Where-Object {$_ -ne (Join-Path $data 'baselines.json')}) $targets $state $config}catch{$fastKey=$null;Write-Host 'Быстрая проверка зависимостей недоступна: выполняю полную подготовку.'}
 :PreparePlan do {
 $early=ReadFastPrepared $data $fastKey $targets
 if($early){
  $journal=$early.Journal;$jp=$early.Path;$preparedKey=$early.Key;$script:reportLimits=$early.HasGaps
  $entries=[Collections.Generic.List[object]]::new();foreach($entry in $journal.Entries){$entries.Add($entry)}
  $newOwned=[Collections.Generic.List[object]]::new();foreach($owned in $journal.OwnedAfter){$newOwned.Add($owned)}
  $installedAfter=@($journal.InstalledAfter)
  Write-Host 'Готовая сборка и все входные файлы проверены по SHA256: повторная обработка настроек и звуков не нужна.' -ForegroundColor Green
  if($early.HasGaps){Write-Host 'Часть сборки не перенесена: сохраняются ограничения предыдущей проверенной подготовки.' -ForegroundColor Yellow}
  break PreparePlan
 }
 $rows=[Collections.Generic.List[object]]::new()
 $dh=[IO.File]::OpenHandle($sourceFile,'Open','Read','Read');$ch=[IO.File]::OpenHandle($CleanUpdate,'Open','Read','Read')
 $th=[IO.File]::OpenHandle($targets['update.rpf'].Path,'Open','Read','Read');$coh=[IO.File]::OpenHandle($targets['common.rpf'].Path,'Open','Read','Read')
 $overlays=@()
 try{
  $dt=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($dh,'update.rpf');$ct=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($ch,'update.rpf')
  $tt=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($th,'update.rpf');$cot=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($coh,'common.rpf')
  $cachePath=Join-Path $data 'source-delta-cache.json';$cache=$null
  if(Test-Path $cachePath){try{$cache=Get-Content -Raw $cachePath|ConvertFrom-Json}catch{}}
  $deltaCacheDir=Join-Path $data 'SourceDeltaCache'
  $deltaCacheFile=Join-Path $deltaCacheDir ($sourceHash+'-'+$cleanHash+'.json')
  if(( -not $cache -or $cache.SourceHash -ne $sourceHash -or $cache.CleanHash -ne $cleanHash) -and (Test-Path -LiteralPath $deltaCacheFile)){try{$cache=Get-Content -LiteralPath $deltaCacheFile -Raw|ConvertFrom-Json}catch{$cache=$null}}
  if($cache -and $cache.SourceHash -eq $sourceHash -and $cache.CleanHash -eq $cleanHash -and $cache.Policy -in @('1.4','1.5','2.0','2.1') -and $cache.KeepMinimap -eq $config.KeepCustomMinimap){
   Write-Host 'Архив Miami побайтово не изменился с прошлой проверки: использую проверенный список различий.'
   foreach($row in $cache.Rows){$row.Supported=IsSupported $row.Path;$rows.Add($row)}
  }else{
   CompareSourceTree $dh $dt $ch $ct '' $rows
   if($script:unchangedContainers){Write-Host "Неизменённые вложенные архивы проверены целиком: $script:unchangedContainers."}
   $deltaCache=[pscustomobject]@{Policy='2.1';SourceHash=$sourceHash;CleanHash=$cleanHash;KeepMinimap=$config.KeepCustomMinimap;Rows=@($rows.ToArray())}
   SaveJson $deltaCache $cachePath
   try{
    New-Item -ItemType Directory -Force $deltaCacheDir|Out-Null
    SaveJson $deltaCache $deltaCacheFile
    foreach($oldDelta in @(Get-ChildItem -LiteralPath $deltaCacheDir -File -Filter '*.json'|Sort-Object LastWriteTimeUtc -Descending|Select-Object -Skip 8)){RemoveGeneratedItem $oldDelta.FullName $deltaCacheDir}
   }catch{Write-Host 'История сравнений не сохранена; сборка продолжена без неё.' -ForegroundColor Yellow}
  }
  StartPerformanceStage 'SettingsAndAudioPlanning'
  foreach($r in $rows|Where-Object {$_.Supported -and $_.Status -ne 'Removed'}){
   $p=$r.Path;if(IsArmorEntry $p){continue};if($p -match '^(car_logos|miami_nodirt|miamibackpacks)/'){continue};$old=Payload $th $tt $p
   # Native tables live in x64a on RO; Steam promotes some into update.rpf.
   $nativePath=if($p -match '^x64/data/effects/[^/]+\.ymt$'){$p.Substring(4)}elseif($p -eq 'common/data/terraintessellation.xml'){'data/terraintessellation.xml'}else{$null}
   $nativeCopied=$false
   if($nativePath -and $null -ne (ReadPayload $targets['x64a.rpf'].Path 'x64a.rpf' $nativePath)){
    Want 'x64a.rpf' $nativePath (Payload $dh $dt $p) 'Source visual setting through existing native x64a route';$nativeCopied=$true
   }
   if($null -eq $old -and $nativeCopied){continue}
   if($null -eq $old -and $p.StartsWith('common/')){
    $native=Payload $coh $cot $p.Substring(7)
    if($null -ne $native){Want 'common.rpf' $p.Substring(7) (Payload $dh $dt $p) 'Source setting through existing common route';continue}
   }
   if($null -eq $old){$details.Add([pscustomobject]@{Archive='update.rpf';Path=$p;Action='Skipped: no corresponding RO resource';Hash=''});continue}
   $b=Payload $dh $dt $p;Want 'update.rpf' $p $b 'Source delta'
   if($p.StartsWith('common/') -and $null -ne (Payload $coh $cot $p.Substring(7))){Want 'common.rpf' $p.Substring(7) $b 'Common mirror'}
  }
  $effectReport=[Collections.Generic.List[object]]::new();$mainWeaponKeys=@{}
  foreach($r in $rows|Where-Object {$_.Path -match '(?i)(^|/)common/data/ai/[^/]*weapon[^/]*\.meta$' -and $_.Status -ne 'Removed'}){
   $p=$r.Path;if(IsArmorEntry $p){continue};if($p -match '^(car_logos|miami_nodirt|miamibackpacks)/'){continue};$old=Payload $th $tt $p;$donor=Payload $dh $dt $p
   if(-not $donor){continue}
   if(-not $old){
    # RO consolidates weapons instead of keeping Steam DLC patch paths.
    # Merge matching visual records into its existing main tables only.
    $matched=0;$donorKeys=WeaponVisualKeys $donor
    foreach($arc in @('update.rpf','common.rpf')){
     $main=if($arc -eq 'update.rpf'){'common/data/ai/weapons.meta'}else{'data/ai/weapons.meta'}
     $base=if($desired[$arc].ContainsKey($main)){$desired[$arc][$main]}else{ReadPayload $targets[$arc].Path $arc $main}
     if(-not $base){continue}
     if(-not $mainWeaponKeys.ContainsKey($arc)){$mainWeaponKeys[$arc]=WeaponVisualKeys $base}
     $overlap=$false;foreach($key in $donorKeys){if($mainWeaponKeys[$arc].Contains($key)){$overlap=$true;break}}
     if(-not $overlap){continue}
     $merged=MergeWeaponVisuals $donor $base
     if($merged.MatchedRecords -gt 0){Want $arc $main $merged.Bytes 'DLC weapon visual selection retained by record name; gameplay retained';$matched+=$merged.Changes.Count}
    }
    $effectReport.Add([pscustomobject]@{Path=$p;Kind='DlcWeaponVisualFields';Changes=$matched;Status=$(if($matched){'MergedExistingRecords'}else{'NoVisualChangesInExistingRecords'})})
    continue
   }
   if($desired['update.rpf'].ContainsKey($p)){$old=$desired['update.rpf'][$p]}
   $visual=MergeWeaponVisuals $donor $old
   if($visual.MatchedRecords -gt 0){
    Want 'update.rpf' $p $visual.Bytes 'Weapon visual fields only; gameplay retained'
    $effectReport.Add([pscustomobject]@{Path=$p;Kind='WeaponVisualFields';Changes=$visual.Changes})
    if($p.StartsWith('common/') -and $null -ne (Payload $coh $cot $p.Substring(7))){
     $mirrorBase=if($desired['common.rpf'].ContainsKey($p.Substring(7))){$desired['common.rpf'][$p.Substring(7)]}else{Payload $coh $cot $p.Substring(7)}
     $mirror=MergeWeaponVisuals $donor $mirrorBase
     if($mirror.MatchedRecords -gt 0){Want 'common.rpf' $p.Substring(7) $mirror.Bytes 'Weapon visual fields common mirror; gameplay retained'}
    }
   }
  }
  # A custom recipe can disable skid marks without changing the decal IDs in
  # the exported update archive. Adapt this selected visual setting explicitly.
  $recipePath=Join-Path $env:LOCALAPPDATA 'MiamiGraphics\svoy_installed.json'
  StartPerformanceStage 'RecipeAndEffects'
  if(Test-Path -LiteralPath $recipePath){
   $recipeHash=FileHash $recipePath;$recipeState=Get-Content -Raw $recipePath|ConvertFrom-Json
   if($recipeState.ReduxId -eq $miamiSettings.ReduxId -and $recipeState.Recipe){
    $recipe=MatchingReduxRecipe $miamiSettings $recipeState
    $sourceDependencyHashes[$recipePath]=$recipeHash;$script:sourceDependencyFiles+=@($recipePath)
    if(RecipeSettingEnabled $recipe.recipe.settings.'fx.wheel.no_skidmarks'){
     foreach($arc in @('update.rpf','common.rpf')){
      $p=if($arc -eq 'update.rpf'){'common/data/effects/wheelfx.dat'}else{'data/effects/wheelfx.dat'}
      $wheel=if($desired[$arc].ContainsKey($p)){$desired[$arc][$p]}else{ReadPayload $targets[$arc].Path $arc $p}
      if(-not $wheel){throw "Wheel effects table missing: $arc/$p"}
      $adapted=DisableWheelDecals $wheel
      Want $arc $p $adapted.Bytes 'Selected no-skidmarks recipe; only decal IDs disabled'
      $effectReport.Add([pscustomobject]@{Path=$p;Archive=$arc;Kind='WheelDecalIds';Rows=$adapted.Rows})
     }
    }
   }
  }
  if($recipe -and (RecipeSettingEnabled $recipe.recipe.settings.'visual.no_cam_blur')){
   $visualPath='common/data/visualsettings.dat';$visualDonor=Payload $dh $dt $visualPath
   if(-not $visualDonor){$visualDonor=ReadPayload $sourceCommon 'common.rpf' 'data/visualsettings.dat'}
   if(-not $visualDonor){throw 'Не найден файл выбранной настройки Без размытия камеры'}
   $camera=RemoveSelectedCameraBlur $visualDonor
   foreach($arc in 'update.rpf','common.rpf'){
    $vp=if($arc -eq 'update.rpf'){$visualPath}else{'data/visualsettings.dat'}
    if($null -ne (ReadPayload $targets[$arc].Path $arc $vp)){Want $arc $vp $camera.Bytes 'Selected camera blur disabled, including inherited Miami choice'}
   }
   $effectReport.Add([pscustomobject]@{Kind='CameraBlur';Changes=$camera.Changes;RuntimeVerified=$false})
  }
  if($recipe -and $recipe.recipe.settings){
   foreach($variant in @('ptfx','ptfx_hi','ptfx_lo')){
    $path='x64/patch/data/effects/'+$variant+'.rpf/core.ypt'
    $base=if($desired['update.rpf'].ContainsKey($path)){$desired['update.rpf'][$path]}else{Payload $dh $dt $path}
    if(-not $base){throw "Selected particle library missing from source: $path"}
    $suppression=ApplySelectedParticleToggles $base $recipe.recipe.settings (Join-Path $run ('stage-effects-'+$variant)) (Join-Path $data 'ParticleCache')
    if($suppression.AlreadyAbsent){
     Want 'update.rpf' $path $suppression.Bytes 'Selected rules already absent from valid source library; preserve donor bytes'
     $effectReport.Add([pscustomobject]@{Kind='SourceParticleRulesAbsent';Path=$path;AbsentPatterns=$suppression.AbsentPatterns;ProtectedRules=$suppression.ProtectedRules})
    }
    if($suppression.Names.Count){
     Want 'update.rpf' $path $suppression.Bytes 'Explicit selected particle suppression; unselected effect rules verified unchanged'
     $effectReport.Add([pscustomobject]@{Kind='SelectedParticleSuppression';Path=$path;Disabled=$suppression.Names;Patched=$suppression.Patched;Already=$suppression.Already;ProtectedRules=$suppression.ProtectedRules;CacheHit=$suppression.CacheHit})
    }
   }
  }
  SaveJson @($effectReport.ToArray()) (Join-Path $run 'visual-effects.json')
  # Selected UI assets form a dependency bundle, even when a companion texture
  # equals clean Steam GTA. RO can have a different stock companion dictionary.
  $uiDraft=$miamiSettings.CustomizationDraft
  $uiBundles=[Collections.Generic.List[object]]::new()
  if(($uiDraft.Crosshair -and $uiDraft.Crosshair.Kind -and $uiDraft.Crosshair.Kind -ne 'default') -or $desired['update.rpf'].ContainsKey('x64/data/cdimages/scaleform_generic.rpf/hud_reticle.gfx')){
   $uiBundles.Add([pscustomobject]@{Component='Crosshair';Paths=@('x64/data/cdimages/scaleform_generic.rpf/hud_reticle.gfx','x64/data/cdimages/scaleform_generic.rpf/hud_reticle.ytd','x64/data/cdimages/scaleform_generic.rpf/hud.ytd')})
  }
  if($uiDraft.Minimap.Enabled -or $desired['update.rpf'].ContainsKey('x64/patch/data/cdimages/scaleform_minimap.rpf/minimap.gfx')){
   $uiBundles.Add([pscustomobject]@{Component='Minimap and HP/armour artwork';Paths=@('x64/patch/data/cdimages/scaleform_minimap.rpf/minimap.gfx','x64/patch/data/cdimages/scaleform_minimap.rpf/minimap.ytd')})
  }
  $uiReport=[Collections.Generic.List[object]]::new()
  foreach($bundle in $uiBundles){foreach($path in $bundle.Paths){
   $donor=Payload $dh $dt $path;$existing=Payload $th $tt $path
   if($null -eq $donor -or $null -eq $existing){throw "Не найден обязательный ресурс интерфейса $($bundle.Component): $path. Установка неполного оформления отменена."}
   Want 'update.rpf' $path $donor ('Selected UI dependency bundle: '+$bundle.Component)
   $uiReport.Add([pscustomobject]@{Component=$bundle.Component;Path=$path;SourceHash=(BytesHash $donor);BeforeHash=(BytesHash $existing);PlannedHash=(BytesHash $desired['update.rpf'][$path]);SourceBytes=$donor.Length;BeforeMatchesSource=(SameBytes $donor $existing)})
  }}
  SaveJson ([pscustomobject]@{SourceReduxId=$miamiSettings.ReduxId;Crosshair=$uiDraft.Crosshair;Minimap=$uiDraft.Minimap;Resources=@($uiReport.ToArray());RuntimeVerified=$false}) (Join-Path $run 'interface.json')
  # Refresh the already proven alternate timecycle route without copying Steam map geometry.
  $wp='common/data/levels/gta5/weather.xml';$weather=[Text.Encoding]::UTF8.GetString((Payload $dh $dt $wp))
  if(-not $weather){throw 'Source weather.xml is missing'}
  $cycles=[regex]::Matches($weather,'(?i)<TimeCycleFilename>\s*([^<]+)\s*</TimeCycleFilename>')
  if($cycles.Count -lt 10){throw 'Source weather format is unsupported'}
  $alt=$weather
  $cycleReport=[Collections.Generic.List[object]]::new()
  StartPerformanceStage 'WeatherCycles'
  foreach($m in $cycles){
   $uri=$m.Groups[1].Value.Trim();$fn=[IO.Path]::GetFileName($uri.Replace('/','\')).ToLowerInvariant()
   if($fn -notmatch '^w_[a-z0-9_]+\.xml$'){throw "Unsupported cycle path $uri"}
   $srcPath=if($uri -match '(?i)^common:/'){'common/'+$uri.Substring(8)}elseif($uri -match '(?i)^update:/'){$uri.Substring(8)}else{throw "Unsupported weather URI $uri"}
   $bytes=Payload $dh $dt $srcPath
   if(-not $bytes -and $srcPath -match '(?i)^common/' -and (Test-Path -LiteralPath $sourceCommon)){$bytes=ReadPayload $sourceCommon 'common.rpf' $srcPath.Substring(7)}
   if(-not $bytes){throw "Missing source cycle $srcPath"}
   $text=[Text.Encoding]::UTF8.GetString($bytes)
   [xml]$validate=$text;$b=$bytes;$blurFields=@()
   if($recipe -and (RecipeSettingEnabled $recipe.recipe.settings.'visual.no_cam_blur')){$noBlur=RemoveSelectedTimecycleBlur $b;$b=$noBlur.Bytes;$blurFields=$noBlur.Changes}
   $cycleReport.Add([pscustomobject]@{SourcePath=$srcPath;Destination=('common/data/ghotik_sky/'+$fn);SourceHash=(BytesHash $bytes);PlannedHash=(BytesHash $b);WaterModifiedByInstaller=$false;BlurFieldsChanged=$blurFields})
   Want 'update.rpf' ('common/data/ghotik_sky/'+$fn) $b 'Active sky route; exact source water parameters'
   $nativePath='common/data/timecycle/'+$fn
   if($null -ne (Payload $th $tt $nativePath)){Want 'update.rpf' $nativePath $b 'Existing native sky mirror'}
   $alt=$alt.Replace($uri,('update:/common/data/ghotik_sky/'+$fn))
  }
  SaveJson ([pscustomobject]@{Policy='InstalledMiamiTimecycleWithSelectedBlurSuppression';ForcedClearWater=$false;Cycles=@($cycleReport.ToArray())}) (Join-Path $run 'water-policy.json')
  Want 'update.rpf' 'common/data/ghotik_sky/weather.xml' ([Text.Encoding]::UTF8.GetBytes($alt)) 'Weather route'
  Want 'update.rpf' $wp ([Text.Encoding]::UTF8.GetBytes($weather)) 'Weather source'
  Want 'common.rpf' $wp.Substring(7) ([Text.Encoding]::UTF8.GetBytes($weather)) 'Weather common mirror'
  foreach($arc in @('update.rpf','common.rpf')){
   $p=if($arc -eq 'update.rpf'){'common/data/levels/gta5/gta5.meta'}else{'data/levels/gta5/gta5.meta'}
   $text=[Text.Encoding]::UTF8.GetString((ReadPayload $targets[$arc].Path $arc $p))
   $text=[regex]::Replace($text,'(?i)(commoncrc:|common:)/data/levels/gta5/weather\.xml','update:/common/data/ghotik_sky/weather.xml')
   if(-not $text.Contains('update:/common/data/ghotik_sky/weather.xml')){throw 'Unknown gta5.meta weather route'}
   Want $arc $p ([Text.Encoding]::UTF8.GetBytes($text)) 'Preserve world metadata; adapt weather path'
  }
  # Miami minimap placement worked in the earlier RO build. Import only its
  # three layout nodes; retain RO map tiles, masks and custom world geometry.
  $frontPath='common/data/ui/frontend.xml'
  $frontSource=Payload $dh $dt $frontPath
  if(-not $frontSource){$frontSource=ReadPayload $sourceCommon 'common.rpf' 'data/ui/frontend.xml'}
  if(-not $frontSource){throw 'Miami frontend.xml is missing in update.rpf and common.rpf'}
  $layoutProof=@()
  foreach($arc in @('update.rpf','common.rpf')){
   $p=if($arc -eq 'update.rpf'){$frontPath}else{'data/ui/frontend.xml'}
   $old=ReadPayload $targets[$arc].Path $arc $p
   if(-not $old){throw "RO frontend.xml is missing: $arc"}
   $referenceFile=if($originalDir){Join-Path $originalDir $arc}else{FindVerifiedOriginal $data $seed $arc}
   if(-not $referenceFile){$spec=$seed|Where-Object Name -eq $arc;if($targets[$arc].Hash -eq $spec.OriginalHash){$referenceFile=$targets[$arc].Path}}
   if(-not $referenceFile){throw "Нужен проверенный оригинал $arc для безопасной адаптации миникарты."}
   $reference=ReadPayload $referenceFile $arc $p
   $adapted=AdaptMinimapLayout $frontSource $old $reference
   Want $arc $p $adapted.Bytes 'Miami minimap layout with visible RO mask; hidden source elements adapted'
   $layoutProof+=[pscustomobject]@{Archive=$arc;Path=$p;Nodes=$adapted.Nodes;OtherFrontendSettingsPreserved=$true;RuntimeVerified=$false}
  }
  SaveJson $layoutProof (Join-Path $run 'minimap-layout.json')
  foreach($file in @('graphics.ytd','skydome.ytd')){
   $b=Payload $dh $dt ('x64/textures/'+$file)
   if($b){
    Want 'x64a.rpf' ('textures/'+$file) $b 'Native graphics mirror'
    # Mirror only an existing resource. Adding a dictionary to an unrelated
    # procobj archive has no established loading route and can overflow x64g.
    $mirrorPath='levels/gta5/generic/procobj.rpf/graphics.ytd'
    if($file -eq 'graphics.ytd' -and $null -ne (ReadPayload $targets['x64g.rpf'].Path 'x64g.rpf' $mirrorPath)){
     Want 'x64g.rpf' $mirrorPath $b 'Existing native graphics mirror'
    }
   }
  }
  SaveJson ([pscustomobject]@{SelectedId=$miamiSettings.CurrentArmorId;Status='SkippedByUserRequest';Paths=@($rows.ToArray()|Where-Object {IsArmorEntry $_.Path}|ForEach-Object Path);Installed=$false}) (Join-Path $run 'armor.json')
  foreach($spec in @(@('car_logos','miami_cars.rpf','Logos'),@('miami_nodirt','miami_nodirt_mj.rpf','Dirt'),@('miamibackpacks','miamibackpacks.rpf','Backpack'))){
   $p=$spec[0]+'/'+$spec[1];$b=Payload $dh $dt $p
   $note='Source package'
   if($null -eq $b -and $spec[2] -eq 'Backpack' -and (Setting $miamiSettings 'NoBackpackEnabled')){
    $b=[IO.File]::ReadAllBytes((Join-Path $MiamiApp 'additionals\rukzak\miami_rukzak_v2.rpf'));$note='Miami backpack option enabled; standard overlay fallback, RO appearance unconfirmed'
   }
   if($null -eq $b -and $spec[2] -eq 'Logos' -and (Setting $miamiSettings 'CarLogosEnabled')){
    $b=[IO.File]::ReadAllBytes((Join-Path $MiamiApp 'additionals\carlogos\miami_cars.rpf'));$note='Miami logo option enabled; standard overlay fallback'
   }
   if($null -eq $b -and $spec[2] -eq 'Dirt'){
    $b=Payload $th $tt $p;$note='No standalone source dirt package: preserve the existing RO adaptation rather than infer disabled state'
   }
   $details.Add([pscustomobject]@{Archive='update.rpf';Path=$p;Action=$note;Hash=$(if($null -ne $b){BytesHash $b}else{'REMOVE'})})
   $overlays+= [pscustomobject]@{Folder=$spec[0];File=$spec[1];Kind=$spec[2];Path=$p;Bytes=$b}
  }
 }finally{$dh.Dispose();$ch.Dispose();$th.Dispose();$coh.Dispose()}
 # Camera transitions are independent of server download speed.
 StartPerformanceStage 'WaterAndAudio'
 $fast=Setting $miamiSettings 'FastJoinEnabled'
 if($null -eq $fast){$b=ReadPayload $targets['common.rpf'].Path 'common.rpf' 'data/playerswitch.meta'}elseif($fast){$b=[IO.File]::ReadAllBytes((Join-Path $MiamiApp 'additionals\fastjoin\playerswitch.meta'))}else{$b=ReadPayload (Join-Path $SourceGta 'common.rpf') 'common.rpf' 'data/playerswitch.meta'}
 Want 'common.rpf' 'data/playerswitch.meta' $b 'FastJoin source state'
# --- Вода: переносим только если установленная сборка действительно её меняла --
$waterPath='data/levels/gta5/water.xml';$waterInfo=$null
$srcWater=$null
if(Test-Path -LiteralPath $sourceCommon){$srcWater=ArchiveEntryBytes $sourceCommon 'common.rpf' $waterPath}
$roWater=ArchiveEntryBytes $targets['common.rpf'].Path 'common.rpf' $waterPath
$ownedWater=$state.Owned|Where-Object {$_.Archive -eq 'common.rpf' -and $_.Path -eq $waterPath}|Select-Object -First 1
$baseWater=if($ownedWater -and (Test-Path -LiteralPath (Join-Path (BridgeHome) $ownedWater.Baseline))){[IO.File]::ReadAllBytes((Join-Path (BridgeHome) $ownedWater.Baseline))}else{$roWater}
if($srcWater -and $null -ne $baseWater -and -not(SameBytes $srcWater $baseWater)){
 Want 'common.rpf' $waterPath $srcWater 'Water: сборка изменила water.xml'
 $waterInfo=[pscustomobject]@{Status='Transfer';SourceBytes=$srcWater.Length;RoBytes=$(if($roWater){$roWater.Length}else{0})}
}elseif($srcWater -and $roWater){
 $waterInfo=[pscustomobject]@{Status=$(if(SameBytes $srcWater $roWater){'Already'}else{'Deselected'});SourceBytes=$srcWater.Length;RoBytes=$roWater.Length}
}
# --- Installed sound packs: retain RO bank names and require matching IDs. ---
$audioPacks=@()
foreach($audioName in @('RESIDENT.rpf','WEAPONS_PLAYER.rpf')){
 if(@($miamiSettings.CurrentSoundPackFiles) -notcontains $audioName){continue}
 $audioSource=Join-Path $SourceGta ('x64\audio\sfx\'+$audioName)
 if(-not(Test-Path -LiteralPath $audioSource)){throw "Не найден установленный звуковой пакет Miami: $audioName"}
 $audioTarget=if($originalDir){Join-Path $originalDir $audioName}else{FindVerifiedOriginal $data $seed $audioName}
 if(-not $audioTarget){$audioTarget=$targets[$audioName].Path}
 $pack=ReadCompatibleAudioPack $audioSource $audioTarget $audioName
 $script:sourceDependencyFiles=@($script:sourceDependencyFiles)+$pack.SourceFile
 $sourceDependencyHashes[$pack.SourceFile]=$pack.SourceHash
 foreach($kv in $pack.Changes.GetEnumerator()){Want $audioName $kv.Key $kv.Value 'Compatible installed audio pack; exact source samples'}
 $audioPacks+=[pscustomobject]@{Archive=$audioName;SourceHash=$pack.SourceHash;Banks=$pack.Banks;TargetBanks=$pack.TargetBanks;Unsupported=$pack.Unsupported;Compatible=$pack.Changes.Count;StorageCompatible=$pack.StorageCompatible;NativeStorageFits=$pack.NativeStorageFits;MinimumNativeBytes=$pack.MinimumNativeBytes;LimitBytes=$pack.LimitBytes}
}
SaveJson $audioPacks (Join-Path $run 'audio-packs.json')
# --- Колокольчик: AWC-волна в банке РО + REL-маршрут из сборки ------------------
$bellInfo=$null;$bellParts=@();$bellMissing=@()
$relPath='x64/audio/config/sounds.dat54.rel'
$relBytes=if($desired['update.rpf'].ContainsKey($relPath)){$desired['update.rpf'][$relPath]}else{$null}
if(-not $relBytes){$relBytes=ReadPayload $sourceFile 'update.rpf' $relPath}
if($relBytes){try{$bellParts=@([MiamiGraphics.Core.Services.GunSounds.HitSounds]::PatchedParts($relBytes))}catch{throw ('Не удалось проверить маршруты колокольчика в Miami. Перенос остановлен, чтобы не потерять звук. Причина: '+$_.Exception.Message)}}
if($bellParts.Count){
 Want 'update.rpf' $relPath $relBytes 'Installed Miami hitsound routing paired with its collision bank'
 Write-Host ('Колокольчик Miami: '+($bellParts -join ', ')+'. Проверяю маршрут REL и исходные звуковые дорожки.')
 $gain=if($null -ne $config.PSObject.Properties['BellGainDb']){[double]$config.BellGainDb}else{0}
 $bankArchive=if($originalDir){Join-Path $originalDir 'RESIDENT.rpf'}else{FindVerifiedOriginal $data $seed 'RESIDENT.rpf'}
 if(-not $bankArchive){$bankArchive=$targets['RESIDENT.rpf'].Path}
 $baseBank=if($desired['RESIDENT.rpf'].ContainsKey('collision.awc')){$desired['RESIDENT.rpf']['collision.awc']}else{ArchiveEntryBytes $bankArchive 'RESIDENT.rpf' 'collision.awc'}
 $donor=ReadInstalledBellWaves $SourceGta ([string[]]$bellParts) $gain
 $waves=$donor.Waves;$partsInfo=$donor.Info
 $script:sourceDependencyFiles=@($script:sourceDependencyFiles)+$donor.File
 $sourceDependencyHashes[$donor.File]=$donor.Hash
 if($waves.Count -and $baseBank){
  $bell=BuildBellBank $baseBank $waves 'collision.awc'
  $check=VerifyBellBank $baseBank $bell.Bytes ([uint[]]@($waves.Keys)) 'collision.awc'
  # The bank archive must be rebuildable by the packaged writer before promising the transfer.
  $w=ArchiveWritable $targets['RESIDENT.rpf'].Path 'RESIDENT.rpf'
  if(-not $w.Writable){
   $bellInfo=[pscustomobject]@{Status='Unsupported';Parts=$partsInfo;Missing=$bellMissing;Reason="формат архива банка РО не поддерживается движком записи (чтение работает): $($w.Error)";Before=$baseBank.Length;After=$bell.Bytes.Length;Compared=$check.Compared}
   $details.Add([pscustomobject]@{Archive='RESIDENT.rpf';Path='collision.awc';Action='Skipped: archive format not writable';Hash=''})
  }else{
   Want 'RESIDENT.rpf' 'collision.awc' $bell.Bytes ("Bell: "+(($partsInfo|ForEach-Object{$_.Part}) -join ',')+" (${gain} dB, source sample rate)")
   $bellInfo=[pscustomobject]@{Status='Transfer';Parts=$partsInfo;Missing=$bellMissing;Before=$baseBank.Length;After=$bell.Bytes.Length;Replaced=$bell.Report.Replaced.Count;Compared=$check.Compared;Waves=@($check.Waves)}
  }
 }else{
  $bellInfo=[pscustomobject]@{Status='Skipped';Parts=$partsInfo;Missing=$bellMissing;Reason='Нет исходного банка или рендер-волны колокольчика'}
 }
}

 # Relocate whole banks only when both native archives fit; retain explicit ownership
 # across switches and rollback, including banks that had no original destination.
 StartPerformanceStage 'AudioLayoutAndRouting'
 $previousMoves=@($state.NativeAudioMoves|Where-Object {$_})
 foreach($bank in $previousMoves){if($bank -notmatch '^[a-zA-Z0-9_]+\.awc$'){throw 'Invalid saved native audio bank'}}
 # Fit native audio before rebuilding large graphical archives. Compaction only
 # aliases identical encoded chunks and removes padding, without re-encoding.
 $residentOriginal=FindVerifiedOriginal $data $seed 'RESIDENT.rpf'
 if(-not $residentOriginal){
  $residentSpec=$seed|Where-Object Name -eq 'RESIDENT.rpf'
  if($targets['RESIDENT.rpf'].Hash -eq $residentSpec.OriginalHash){$residentOriginal=$targets['RESIDENT.rpf'].Path}
 }
 if(-not $residentOriginal){throw 'Нужен проверенный оригинал RESIDENT.rpf для расчёта места под звуки.'}
 $reserve=0L;$wpPack=$audioPacks|Where-Object Archive -eq 'WEAPONS_PLAYER.rpf'
 if($wpPack -and -not $wpPack.NativeStorageFits){$reserve=[Math]::Max(0L,[long]$wpPack.MinimumNativeBytes-$wpPack.LimitBytes+128KB)}
 $pressure=PlanResidentStorage $residentOriginal $desired['RESIDENT.rpf'] $targets['RESIDENT.rpf'].Size $reserve (Join-Path $data 'NativeAudioCache')
 foreach($change in $pressure.Changes.GetEnumerator()){Want 'RESIDENT.rpf' $change.Key $change.Value 'Native audio layout: every encoded chunk preserved'}
 SaveJson ([pscustomobject]@{Required=$pressure.Required;Limit=$pressure.Limit;Reserved=$pressure.Reserved;Banks=$pressure.Banks;EncodedChunksUnchanged=$true;RuntimeVerified=$false}) (Join-Path $run 'native-audio-compaction.json')
 $layoutPacks=@($audioPacks|Where-Object Archive -ne 'RESIDENT.rpf')
 $rpPack=$audioPacks|Where-Object Archive -eq 'RESIDENT.rpf'
 $layoutPacks+=[pscustomobject]@{Archive='RESIDENT.rpf';MinimumNativeBytes=$pressure.Required;LimitBytes=$pressure.Limit;NativeStorageFits=($pressure.Required -le $pressure.Limit);TargetBanks=$pressure.OriginalBanks;Banks=@($rpPack.Banks)}
 $layout=NativeAudioLayout $layoutPacks $previousMoves
 if($pressure.Required -gt $pressure.Limit -or -not $layout.Ready){throw 'Выбранные звуки не помещаются в нативные архивы РО без изменения качества. Сборка остановлена до перепаковки графики; игра не изменена. См. native-audio-compaction.json и audio-packs.json.'}
 if(@($pressure.Banks|Where-Object Saved -gt 0).Count){Write-Host ('Место под звуки подготовлено без изменения аудио: '+$pressure.Required+' / '+$pressure.Limit+' байт.') -ForegroundColor Green}
 $audioDeleted=@{'RESIDENT.rpf'=[Collections.Generic.HashSet[string]]::new();'WEAPONS_PLAYER.rpf'=[Collections.Generic.HashSet[string]]::new()}
 foreach($bank in $layout.MovedBanks){
  if(-not $desired['WEAPONS_PLAYER.rpf'].ContainsKey($bank)){throw "Missing bank selected for relocation: $bank"}
  Want 'RESIDENT.rpf' $bank $desired['WEAPONS_PLAYER.rpf'][$bank] 'Exact source bank in native resident storage'
  [void]$desired['WEAPONS_PLAYER.rpf'].Remove($bank);[void]$audioDeleted['WEAPONS_PLAYER.rpf'].Add($bank)
 }
 foreach($bank in $previousMoves){
  if(-not $desired['RESIDENT.rpf'].ContainsKey($bank)){[void]$audioDeleted['RESIDENT.rpf'].Add($bank)}
  if($bank -notin $layout.MovedBanks -and -not $desired['WEAPONS_PLAYER.rpf'].ContainsKey($bank)){
   $originalWeapon=FindVerifiedOriginal $data $seed 'WEAPONS_PLAYER.rpf'
   if(-not $originalWeapon){throw 'Verified original weapon archive required to restore relocated banks'}
   $bytes=ReadPayload $originalWeapon 'WEAPONS_PLAYER.rpf' $bank
   if($null -eq $bytes){throw "Original weapon bank missing: $bank"}
   Want 'WEAPONS_PLAYER.rpf' $bank $bytes 'Restore previously relocated bank'
  }
 }
 $routingProof=@()
 if($layout.Active){foreach($relName in 'sounds.dat54.rel','dlc_gtao_sounds.dat54.rel','sp_sounds.dat54.rel'){
  $path='x64/audio/config/'+$relName
  $bytes=if($desired['update.rpf'].ContainsKey($path)){$desired['update.rpf'][$path]}else{ReadPayload $sourceFile 'update.rpf' $path}
  if($null -eq $bytes){throw "Missing source audio routing: $path"}
  $redirect=RedirectAudioContainers $bytes $layout.MovedBanks
  if($redirect.Changed -or $previousMoves.Count){Want 'update.rpf' $path $redirect.Bytes 'Native audio container routing; all other fields verified'}
  $routingProof+=[pscustomobject]@{Path=$path;Changed=$redirect.Changed}
 }}
 if(-not $layout.Ready){foreach($packRow in $audioPacks|Where-Object Archive -eq 'WEAPONS_PLAYER.rpf'){$packRow.StorageCompatible=$false}}
 SaveJson ([pscustomobject]@{Layout=$layout;Previous=$previousMoves;Routing=$routingProof;RuntimeVerified=$false}) (Join-Path $run 'native-audio-layout.json')
 SaveJson $audioPacks (Join-Path $run 'audio-packs.json')

 # Revert files previously managed by this tool when they disappear from source delta.
 foreach($owned in $state.Owned){
  if($audioDeleted.ContainsKey($owned.Archive) -and $audioDeleted[$owned.Archive].Contains($owned.Path)){continue}
  if($desired.ContainsKey($owned.Archive) -and -not $desired[$owned.Archive].ContainsKey($owned.Path)){
   $p=Join-Path (BridgeHome) $owned.Baseline
   if((FileHash $p) -ne $owned.Hash){throw 'Baseline payload checksum mismatch'}
   Want $owned.Archive $owned.Path ([IO.File]::ReadAllBytes($p)) 'Revert deselected source change'
  }
 }
 $audioDeletionChange=[Collections.Generic.HashSet[string]]::new()
 foreach($arc in $audioDeleted.Keys){foreach($path in $audioDeleted[$arc]){if($null -ne (ReadPayload $targets[$arc].Path $arc $path)){[void]$audioDeletionChange.Add($arc)}}}
 $changes=@{};$counts=@()
 foreach($arc in $targets.Keys){
  $d=[Collections.Generic.Dictionary[string,byte[]]]::new()
  $h=[IO.File]::OpenHandle($targets[$arc].Path,'Open','Read','Read')
  try{$t=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($h,$arc);foreach($kv in $desired[$arc].GetEnumerator()){if(-not(SameResourceContent $kv.Key (Payload $h $t $kv.Key) $kv.Value)){$d[$kv.Key]=$kv.Value}}}finally{$h.Dispose()}
  $changes[$arc]=$d;$counts+=[pscustomobject]@{Archive=$arc;Changed=$d.Count;Compared=$desired[$arc].Count}
 }
 if($bellInfo -and $bellInfo.Status -eq 'Transfer' -and -not $changes['RESIDENT.rpf'].ContainsKey('collision.awc')){$bellInfo.Status='Already'}
 $overlayChange=$false
 foreach($o in $overlays){
  $old=ReadPayload $targets['update.rpf'].Path 'update.rpf' $o.Path
  $applied=if($o.Kind -eq 'Backpack'){[MiamiGraphics.Core.Services.BackpacksService]::IsApplied($targets['update.rpf'].Path)}else{$ov=[MiamiGraphics.Core.Services.CarLogosService+Overlay]::new($o.Folder,$o.File);[MiamiGraphics.Core.Services.CarLogosService]::IsOverlayApplied($targets['update.rpf'].Path,$ov)}
  $needOne=if($o.Kind -eq 'Dirt' -and $null -eq $o.Bytes){$false}elseif($null -eq $o.Bytes){$applied}elseif($null -eq $old){$true}else{-not(OverlayContentSame $old $o.Bytes $o.File)}
  if($needOne){$overlayChange=$true}
 }
 SaveJson @($rows.ToArray()) (Join-Path $run 'source-delta.json');SaveJson @($details.ToArray()) (Join-Path $run 'transfer-plan.json');SaveJson $counts (Join-Path $run 'summary.json')
 # Detailed archive counters are retained in summary.json.
 # Overlay details are retained in transfer-plan.json.
 # --- Отчёт по компонентам: что переносится, что уже совпадает, что нет -------
 function ComponentOf($p){
  if($p -match '^(car_logos|miami_nodirt|miamibackpacks)/'){return 'Пакеты: машины, грязь, рюкзаки'}
  if($p -match 'ghotik_sky|^common/data/timecycle/|levels/gta5/weather\.xml|cloudkeyframes|clouds\.xml'){return 'Небо, погода, время суток'}
  if($p -match '\.awc$'){return 'Звуковые банки (AWC)'}
  if($p -match '^x64/audio/config/'){return 'Звук: настройки (REL)'}
  if($p -match 'bloodfx|core\.ypt|entityfx|weaponfx|decals|wheelfx|explosion|vfxvehicleinfo|vfxregioninfo|vfxpedinfo|vfxinteriorinfo|lensartefacts|vfxfogvolumeinfo|firefx|liquidfx|ptxclipregions'){return 'Эффекты и частицы'}
  if($p -match 'hud|minimap|font|reticle|scaleform'){return 'Интерфейс'}
  if($p -match '\.(ytd|gfx)$'){return 'Графические текстуры'}
  if($p -match 'playerswitch'){return 'Быстрый вход'}
  if($p -match 'water\.xml'){return 'Вода'}
  return 'Прочее'
 }
 $byComp=@{}
 function CompSlot($c){
  if(-not $byComp.ContainsKey($c)){$byComp[$c]=[pscustomobject]@{Component=$c;Transfer=0;Already=0;Revert=0;Skipped=0;Unsupported=0}}
  return $byComp[$c]
 }
 foreach($d in @($details.ToArray())){
  $e=CompSlot (ComponentOf $d.Path)
  if($d.Action -like 'Skipped*'){$e.Skipped++}
  elseif($d.Action -eq 'Revert deselected source change'){$e.Revert++}
  elseif($changes[$d.Archive] -and $changes[$d.Archive].ContainsKey($d.Path)){$e.Transfer++}
  else{$e.Already++}
 }
 foreach($r in @($rows.ToArray()|Where-Object {$_.Status -in @('Changed','Added') -and -not $_.Supported -and -not (IsMajesticOnly $_.Path) -and -not (IsArmorEntry $_.Path) -and $_.Path -notmatch '^(car_logos|miami_nodirt|miamibackpacks)/'})){(CompSlot (ComponentOf $r.Path)).Unsupported++}
 $compRows=[Collections.Generic.List[object]]::new()
 foreach($e in $byComp.Values){
  $compState=if($e.Transfer){'Переносится'}elseif($e.Unsupported){'Не поддерживается'}elseif($e.Revert){'Будет отменён'}elseif($e.Skipped){'Пропущено'}else{'Уже совпадает'}
  $compRows.Add([pscustomobject]@{Компонент=$e.Component;Состояние=$compState;Перенос=$e.Transfer;Совпадает=$e.Already;Отмена=$e.Revert;Пропуск=$e.Skipped;НеПоддержано=$e.Unsupported})
 }
 foreach($o in $overlays){
  $old=ReadPayload $targets['update.rpf'].Path 'update.rpf' $o.Path
  $applied=if($o.Kind -eq 'Backpack'){[MiamiGraphics.Core.Services.BackpacksService]::IsApplied($targets['update.rpf'].Path)}else{$ov=[MiamiGraphics.Core.Services.CarLogosService+Overlay]::new($o.Folder,$o.File);[MiamiGraphics.Core.Services.CarLogosService]::IsOverlayApplied($targets['update.rpf'].Path,$ov)}
  $need=if($o.Kind -eq 'Dirt' -and $null -eq $o.Bytes){$false}elseif($null -eq $o.Bytes){$applied}elseif($null -eq $old){$true}else{-not(OverlayContentSame $old $o.Bytes $o.File)}
  $name=@{Logos='Логотипы машин';Dirt='Грязь на машинах';Backpack='Рюкзаки'}[$o.Kind]
  $compRows.Add([pscustomobject]@{Компонент=$name;Состояние=$(if($o.Kind -eq 'Dirt' -and $null -eq $o.Bytes){'Сохранено в РО'}elseif($null -eq $o.Bytes){'Не выбрано'}elseif($need){'Переносится'}else{'Уже совпадает'});Перенос=$(if($need){1}else{0});Совпадает=$(if($null -ne $o.Bytes -and -not $need){1}else{0});Отмена=0;Пропуск=$(if($null -eq $o.Bytes -and $o.Kind -ne 'Dirt'){1}else{0});НеПоддержано=0})
 }
 if($bellInfo){$bst=if($bellInfo.Status -eq 'Transfer'){'Переносится'}elseif($bellInfo.Status -eq 'Already'){'Уже совпадает'}elseif($bellInfo.Status -eq 'Unsupported'){'Не поддерживается'}else{'Пропущено'};$compRows.Add([pscustomobject]@{Компонент='Колокольчик (hitsound)';Состояние=$bst;Перенос=$(if($bellInfo.Status -eq 'Transfer'){1}else{0});Совпадает=$(if($bellInfo.Status -eq 'Already'){1}else{0});Отмена=0;Пропуск=$(if($bellInfo.Status -eq 'Skipped'){1}else{0});НеПоддержано=$(if($bellInfo.Status -eq 'Unsupported'){1}else{0})})}else{$compRows.Add([pscustomobject]@{Компонент='Колокольчик (hitsound)';Состояние='Не выбрано';Перенос=0;Совпадает=0;Отмена=0;Пропуск=1;НеПоддержано=0})}
 $compRows.Add([pscustomobject]@{Компонент='Вода (water.xml)';Состояние=$(if($null -eq $waterInfo){'Не выбрано'}elseif($waterInfo.Status -eq 'Transfer'){'Переносится'}elseif($waterInfo.Status -eq 'Already'){'Уже совпадает'}else{'Не выбрано'});Перенос=$(if($waterInfo -and $waterInfo.Status -eq 'Transfer'){1}else{0});Совпадает=$(if($waterInfo -and $waterInfo.Status -eq 'Already'){1}else{0});Отмена=0;Пропуск=0;НеПоддержано=0})
 $limits=@(
  [pscustomobject]@{Компонент='Собственные объекты карты РО (урны, контейнеры, объекты)';Состояние='Не поддерживается';Перенос=0;Совпадает=0;Отмена=0;Пропуск=0;НеПоддержано=1},
  [pscustomobject]@{Компонент='Коллизии, AI, оружейная механика, тени, броня, арена, трассеры';Состояние='Не поддерживается';Перенос=0;Совпадает=0;Отмена=0;Пропуск=0;НеПоддержано=1}
 )
 # Render a concise per-selection summary after collecting coverage below.
 $script:reportLimits=@($compRows|Where-Object {$_.НеПоддержано -gt 0}).Count + $limits.Count + (@($audioPacks|ForEach-Object {$_.Unsupported}) | Measure-Object -Sum).Sum
 $script:reportSkipped=@($compRows|Where-Object {$_.Состояние -eq 'Пропущено'}).Count
 SaveJson ([pscustomobject]@{CheckedUtc=[datetime]::UtcNow.ToString('o');Components=@($compRows.ToArray());Limits=$limits;AudioPacks=$audioPacks;RuntimeVerified=$false;Bell=$bellInfo;Water=$waterInfo}) (Join-Path $run 'components.json')
 # An installed Miami selection is not evidence that the corresponding effect
 # works on RO. Keep a separate, explicit list for the current build.
 $selection=[Collections.Generic.List[object]]::new()
 function SelectionRow($name,$selected,$status,$evidence){
  $selection.Add([pscustomobject]@{Component=$name;Selected=[bool]$selected;Status=$status;Evidence=$evidence})
 }
 $draft=$miamiSettings.CustomizationDraft
 SelectionRow 'Minimap position' ($draft.Minimap.Enabled) $(if($desired['update.rpf'].ContainsKey('common/data/ui/frontend.xml') -and $desired['common.rpf'].ContainsKey('data/ui/frontend.xml')){'FilesPreparedRuntimeUnverified'}else{'NotPrepared'}) 'Three frontend.xml layout nodes; RO map tiles preserved'
 SelectionRow 'Minimap appearance' ($draft.Minimap.Enabled) $(if($desired['update.rpf'].ContainsKey('x64/patch/data/cdimages/scaleform_minimap.rpf/minimap.gfx')){'FilesPreparedRuntimeUnverified'}else{'NotPrepared'}) 'scaleform_minimap.rpf/minimap.gfx from the installed Miami source'
 SelectionRow 'Tracers' ($draft.Tracers.SourceKind -and $draft.Tracers.SourceKind -ne 'default') $(if($desired['update.rpf'].ContainsKey('x64/patch/data/effects/ptfx.rpf/core.ypt')){'FilesPreparedRuntimeUnverified'}else{'NotPrepared'}) 'x64/patch/data/effects/ptfx.rpf/core.ypt'
 SelectionRow 'Crosshair' ($draft.Crosshair.Kind -and $draft.Crosshair.Kind -ne 'default') $(if($desired['update.rpf'].ContainsKey('x64/data/cdimages/scaleform_generic.rpf/hud_reticle.gfx')){'FilesPreparedRuntimeUnverified'}else{'NotPrepared'}) 'x64/data/cdimages/scaleform_generic.rpf/hud_reticle.gfx'
 SelectionRow 'Blood' ($draft.Bloodfx.Kind -and $draft.Bloodfx.Kind -ne 'default') $(if($desired['update.rpf'].ContainsKey('common/data/effects/bloodfx.dat')){'FilesPreparedRuntimeUnverified'}else{'NotPrepared'}) 'common/data/effects/bloodfx.dat'
 SelectionRow 'Hitsound / CRUCIFIX' ($bellParts.Count -gt 0) $(if($bellInfo -and $bellInfo.Status -in @('Transfer','Already')){'FilesPreparedRuntimeUnverified'}else{'NotPrepared'}) 'sounds.dat54.rel and RESIDENT.rpf/collision.awc'
 SelectionRow 'Weapon sound pack' (@($miamiSettings.CurrentSoundPackFiles|Where-Object {-not [string]::IsNullOrWhiteSpace([string]$_)}).Count -gt 0) (AudioTransferStatus $audioPacks $miamiSettings.CurrentSoundPackFiles) 'audio-packs.json lists every compatible and skipped bank; unknown selected archives require adaptation'
 SelectionRow 'Fast join' ([bool]$draft.FastJoinEnabled) $(if($desired['common.rpf'].ContainsKey('data/playerswitch.meta')){'FilesPreparedRuntimeUnverified'}else{'NotPrepared'}) 'Installed Miami camera transition table'
 SelectionRow 'Car logos' ($draft.CarLogosEnabled) 'FilesPreparedRuntimeUnverified' 'car_logos/miami_cars.rpf overlay'
 # Every selected recipe toggle gets its own coverage entry. File coverage is
 # deliberately distinct from an in-game confirmation.
 $recipeCoverage=[Collections.Generic.List[object]]::new()
 $coverage=@{
  'fx.weaponfx.impacts_off'='weaponfx\.dat$';'fx.decals.blood_mist_off'='decals\.dat$';'fx.decals.cutscene'='decals_cs\.dat$'
  'fx.weap.no_flash'='weapons.meta$';'fx.weap.no_flash_light'='weapons.meta$';'fx.weap.no_shells'='weapons.meta$';'fx.weap.no_muzzle_smoke'='weapons.meta$';'fx.weap.projectile_trails_off'='weapons.meta$'
  'fx.weap.dlc_muzzle_off'='weapons.meta$';'fx.core.muzzle_off'='ptfx(_hi|_lo)?\.rpf/core\.ypt$';'fx.core.shells_off'='ptfx(_hi|_lo)?\.rpf/core\.ypt$';'fx.core.impacts_off'='ptfx(_hi|_lo)?\.rpf/core\.ypt$';'fx.core.water_off'='ptfx(_hi|_lo)?\.rpf/core\.ypt$';'fx.core.models_light'='ptfx(_hi|_lo)?\.rpf/core\.ypt$'
  'fx.core.lens_off'='lensartefacts\.ymt$';'fx.fogvolumes_off'='vfxfogvolumeinfo\.ymt$';'fx.region.debris_off'='vfxregioninfo\.ymt$';'fx.ped.vfx_off'='vfxpedinfo\.ymt$';'fx.interior.smoke_off'='vfxinteriorinfo\.ymt$'
  'fx.entity.ambient_off'='entityfx\.dat$';'fx.entity.destruction_off'='entityfx\.dat$';'fx.wheel.no_skidmarks'='wheelfx\.dat$';'fx.liquidfx.splash_off'='liquidfx\.dat$';'fx.firefx.burn_marks_off'='firefx\.dat$'
  'foliage_wind.calm_trees'='branchbend_.*\.xml$';'opt.grass_lod'='grass(shadow)?lodsettings\.xml$';'opt.fragment_distance'='fragment\.xml$';'opt.terrain_tessellation'='terraintessellation\.xml$'
  'fx.procedural_off'='procedural\.meta$';'visual.no_cam_blur'='visualsettings\.dat$';'visual.particle_shadows'='visualsettings\.dat$';'visual.puddles'='visualsettings\.dat$';'visual.distant_lights'='visualsettings\.dat$';'visual.emissive_night'='visualsettings\.dat$';'visual.no_lens_artefacts'='visualsettings\.dat$'
  'weather.no_wind'='timecycle/|ghotik_sky/';'weather.no_precip_fx'='ptxclipregions\.dat$';'tex.no_torch'='graphics\.ytd$';'tex.no_car_shadow_blob'='graphics\.ytd$';'fx.opt.weapon_icons_small'='hud.*\.(ytd|gfx)$';'brand.pickups'='miami_cars\.rpf';'ui.compress_textures'='script_txds\.rpf/'
  'visual.car_inner_lights'='visualsettings\.dat$';'visual.damage_overlay'='visualsettings\.dat$';'tex.puddles'='graphics\.ytd$'
 }
 $preparedPaths=@(foreach($arc in $desired.Keys){foreach($path in $desired[$arc].Keys){$path}})+@($overlays|Where-Object {$null -ne $_.Bytes}|ForEach-Object Path)
 if($recipe -and $recipe.recipe.settings){
  foreach($setting in $recipe.recipe.settings.PSObject.Properties){
   if(-not (RecipeSettingEnabled $setting.Value)){continue}
   $pattern=$coverage[$setting.Name];$evidence=@();$status='NeedsROAdaptation'
   if($setting.Name -eq 'armor.source'){$status='SkippedByUserRequest'}
   elseif(@($recipeState.Skipped) -contains $setting.Name){$status='SkippedByMiamiSource'}
   elseif($pattern){$evidence=@($preparedPaths|Where-Object {$_ -match $pattern}|Sort-Object -Unique);if($evidence.Count){$status='FilesPreparedRuntimeUnverified'}}
   if(ConfirmedParticleSetting $setting.Name $effectReport){$status='ParticleRulesVerifiedRuntimeUnverified'}
   $recipeCoverage.Add([pscustomobject]@{Setting=$setting.Name;Status=$status;Paths=$evidence})
  }
 }
 $handledPaths=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase);foreach($detail in $details){if($detail.Action -notlike 'Skipped*'){[void]$handledPaths.Add($detail.Path)}}
 $sourceCoverage=@(foreach($row in $rows){
  $path=$row.Path;$handled=$handledPaths.Contains($path)
  if($path.StartsWith('common/')){$handled=$handled -or $desired['common.rpf'].ContainsKey($path.Substring(7))}
  if($path.StartsWith('x64/data/')){$handled=$handled -or $desired['x64a.rpf'].ContainsKey($path.Substring(4))}
  if($path -eq 'common/data/terraintessellation.xml'){$handled=$handled -or $desired['x64a.rpf'].ContainsKey('data/terraintessellation.xml')}
  foreach($overlay in $overlays){if($overlay.Bytes -and $path.StartsWith($overlay.Path+'/')){$handled=$true}}
  $reason=if(IsArmorEntry $path){'IgnoredArmorSkin'}elseif(IsMajesticOnly $path){'IgnoredMajesticOnly'}elseif($handled){'Planned'}elseif($path -match 'common/data/ai/[^/]*weapon[^/]*.meta$'){'Visual records merged where names exist in RO; see visual-effects.json'}elseif($path -match '.(ydr|ydd|ybn|ytyp|ymf)$'){'World/model adaptation required'}elseif($path -eq 'content.xml'){'RO loader metadata retained; source manifest is not interchangeable'}else{'No verified RO route'}
  [pscustomobject]@{Path=$path;SourceStatus=$row.Status;Planned=$handled;Reason=$reason}
 })
 SaveJson $sourceCoverage (Join-Path $run 'source-coverage.json')
 $sourceGapCount=WriteSourceCoverageSummary $sourceCoverage $run
 SaveJson @($recipeCoverage.ToArray()) (Join-Path $run 'recipe-coverage.json')
 $uncovered=@($recipeCoverage|Where-Object Status -notin @('FilesPreparedRuntimeUnverified','ParticleRulesVerifiedRuntimeUnverified','SkippedByUserRequest'))
 WriteSelectionSummary $recipeCoverage $selection $run
 $selectionReport=[pscustomobject]@{MiamiStateHash=$miamiSettingsHash;SourceUpdateHash=$sourceHash;Selections=@($selection.ToArray());RecipeSettings=@($recipeCoverage.ToArray());UnconfirmedSourceResources=$sourceGapCount;FullCompatibilityVerified=$false}
 SaveJson $selectionReport (Join-Path $run 'current-selection.json')
 $previousRecipeState=$null
 if($recipePath -and (Test-Path -LiteralPath ($recipePath+'.prev'))){try{$previousRecipeState=Get-Content -LiteralPath ($recipePath+'.prev') -Raw|ConvertFrom-Json}catch{}}
 $null=WriteReduxComparison $miamiSettings $recipeState $sourceHash $run $data $previousRecipeState
 $gaps=@($selection.ToArray()|Where-Object {$_.Selected -and $_.Status -in @('NeedsROAdaptation','NotPrepared')})
 $script:reportLimits=$gaps.Count+$uncovered.Count+$sourceGapCount
 if($gaps.Count){Write-Host ("В текущей сборке ещё {0} выбранный компонент требует адаптации. Смотри current-selection.json." -f $gaps.Count) -ForegroundColor Yellow}
 Write-Host 'Колокольчик/REL-аудио переносятся, если выбраны в установленной сборке. Совместимые звуковые банки переносятся; пропуски указаны в audio-packs.json. Работа отдельных эффектов проверяется в игре.'
 if($Mode -eq 'Check'){Write-Host "Проверка завершена. Файлы игры не изменены. Отчёт: $run" -ForegroundColor Green;return}
 if($Mode -eq 'Apply'){AssertStopped}
 $receiptHash=if(Test-Path -LiteralPath $receiptFile){FileHash $receiptFile}else{''}
 $dependencies=@($sourceDependencyHashes.Keys|Sort-Object|ForEach-Object {[pscustomobject]@{File=$_;Hash=$sourceDependencyHashes[$_]}})
 $metadata=[pscustomobject]@{SourceFile=$sourceFile;CleanFile=$CleanUpdate;CommonFile=$sourceCommon;MiamiApp=$MiamiApp;Source=$sourceHash;Clean=$cleanHash;Common=$sourceCommonHash;Settings=$miamiSettingsHash;Dependencies=$dependencies;Receipt=$receiptHash;NativeAudioMoves=@($layout.MovedBanks);NativeAudioPrevious=$previousMoves}
 $audioStorageRepair=[Collections.Generic.HashSet[string]]::new()
 $residentNative=$layout.ResidentNative;$weaponsNative=$layout.WeaponsNative
 $audioStorageReport=@(foreach($audioName in @('RESIDENT.rpf','WEAPONS_PLAYER.rpf')){
  $compressed=@(CompressedAudioPaths $targets[$audioName].Path $audioName)
  $selectedCompressed=@($compressed|Where-Object {($audioName -eq 'WEAPONS_PLAYER.rpf' -and $weaponsNative) -or ($audioName -eq 'RESIDENT.rpf' -and ($residentNative -or ($_ -eq 'collision.awc' -and $bellParts.Count -gt 0)))})
  if($selectedCompressed.Count){[void]$audioStorageRepair.Add($audioName);Write-Host "Требуется исправление хранения звуковых банков: $audioName"}
  [pscustomobject]@{Archive=$audioName;CompressedBanks=$compressed;SelectedCompressed=$selectedCompressed;NeedsRepair=($selectedCompressed.Count -gt 0);Policy='Native banks when verified layout fits; exact samples; runtime unverified'}
 })
 SaveJson $audioStorageReport (Join-Path $run 'audio-storage.json')
 StartPerformanceStage 'PreparedCacheAndBaselines'
 $preparedKey=PreparedKey $targets $desired $overlays $state $config $metadata
 $cached=ReadPrepared $data $preparedKey $targets
 if($cached){
  $journal=$cached.Journal;$jp=$cached.Path
  $entries=[Collections.Generic.List[object]]::new();foreach($e in $journal.Entries){$entries.Add($e)}
  $newOwned=[Collections.Generic.List[object]]::new();foreach($e in $journal.OwnedAfter){$newOwned.Add($e)}
  $installedAfter=@($journal.InstalledAfter)
  Write-Host 'Использую готовую проверенную сборку: повторная пересборка и сжатие не нужны.' -ForegroundColor Green
 }else{
 $newOwned=[Collections.Generic.List[object]]::new();$verifiedOriginals=@{}
 $baselineIndexPath=Join-Path $data 'baselines.json'
 $baselineIndex=if(@($state.Installed).Count -and (Test-Path $baselineIndexPath)){@(Get-Content -Raw $baselineIndexPath|ConvertFrom-Json)}else{@()}
 $ownedLookup=@{};foreach($item in @($baselineIndex)+@($state.Owned)){$ownedLookup[$item.Archive+'|'+$item.Path]=$item};$checkedBaselineHashes=@{}
 $baselineDir=Join-Path $data 'BaselinePayloads';New-Item -ItemType Directory -Force $baselineDir|Out-Null
 foreach($arc in $desired.Keys){
 $bh=[IO.File]::OpenHandle($targets[$arc].Path,'Open','Read','Read');$oh=$null
 try{
 $bt=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($bh,$arc)
 $original=Join-Path $originalDir $arc
 if(Test-Path -LiteralPath $original){
  $seedEntry=$seed|Where-Object Name -eq $arc
  if(-not $seedEntry.OriginalHash -or (FileHash $original) -ne $seedEntry.OriginalHash){throw 'Clean RO backup hash mismatch'}
  $oh=[IO.File]::OpenHandle($original,'Open','Read','Read');$ot=[MiamiGraphics.Core.Services.Vegetation.Index.RpfReader]::ReadRoot($oh,$arc)
 }
 foreach($kv in $desired[$arc].GetEnumerator()){
  $oldOwned=$ownedLookup[$arc+'|'+$kv.Key]
  if($oldOwned){$baselinePath=Join-Path (BridgeHome) $oldOwned.Baseline;if(-not $checkedBaselineHashes.ContainsKey($baselinePath)){$checkedBaselineHashes[$baselinePath]=FileHash $baselinePath};if($checkedBaselineHashes[$baselinePath] -ne $oldOwned.Hash){throw 'Registered baseline checksum mismatch'};$newOwned.Add($oldOwned);continue}
  $baseline=Payload $bh $bt $kv.Key
  # On this migrated installation, prefer the verified clean RO backup, if available.
  if($oh){$cleanBytes=Payload $oh $ot $kv.Key;if($null -ne $cleanBytes){$baseline=$cleanBytes}}
  if($null -ne $baseline){$hash=BytesHash $baseline;$rel='Data\BaselinePayloads\'+$hash+'.bin';$p=Join-Path (BridgeHome) $rel;if(-not(Test-Path $p)){[IO.File]::WriteAllBytes($p,$baseline)};if((FileHash $p) -ne $hash){throw 'Stored baseline mismatch'};$newOwned.Add([pscustomobject]@{Archive=$arc;Path=$kv.Key;Baseline=$rel;Hash=$hash})}
 }
 }finally{$bh.Dispose();if($oh){$oh.Dispose()}}
 }
 $index=@{};foreach($r in @($baselineIndex)+@($newOwned.ToArray())){$index[$r.Archive+'|'+$r.Path]=$r};SaveJson @($index.Values) $baselineIndexPath
 ClearPayloadReadCaches
 [GC]::Collect(2,[GCCollectionMode]::Optimized,$false)
 $entries=[Collections.Generic.List[object]]::new();$verification=@()
 foreach($arc in @('x64a.rpf','update.rpf','common.rpf','x64g.rpf','RESIDENT.rpf','WEAPONS_PLAYER.rpf')){
  $originalRecord=$seed|Where-Object Name -eq $arc|Select-Object -First 1
  if(-not $desired[$arc].Count -and $targets[$arc].Hash -eq $originalRecord.OriginalHash -and -not($arc -eq 'update.rpf' -and @($overlays|Where-Object {$null -ne $_.Bytes}).Count) -and -not $audioStorageRepair.Contains($arc) -and -not $audioDeletionChange.Contains($arc)){continue}
  ClearPayloadReadCaches
  $t=$targets[$arc];$after=Join-Path $run $arc;$before=Join-Path $run ('before-'+$arc)
  $originalRecord=$seed|Where-Object Name -eq $arc|Select-Object -First 1
  $sharedBefore=$t.Hash -eq $originalRecord.OriginalHash
  if($sharedBefore){$before=Join-Path $originalDir $arc}else{Copy-Item -LiteralPath $t.Path -Destination $before}
  if((FileHash $before) -ne $t.Hash){throw 'Target changed during backup'}
  $archiveCache=ReadArchiveBuildCache $data $preparedKey $arc $t.Hash $after $t.Size
  if($archiveCache){
   Write-Host "Использую проверенный готовый архив ${arc}: повторная перепаковка не нужна." -ForegroundColor Green
   $verification+=@($archiveCache.Verification)
   $entries.Add([pscustomobject]@{Name=$arc;Target=$t.Path;Before=$before;BeforeShared=$sharedBefore;BeforeHash=$t.Hash;After=$after;AfterHash=$archiveCache.Hash;Ticks=$t.Ticks;RelativePath=$t.RelativePath})
   continue
  }
  StartPerformanceStage ("Build:"+$arc)
  Write-Host "Собираю $arc..."
  $buildSource=FindVerifiedOriginal $data $seed $arc
  if(-not $buildSource){throw "Нужен проверенный оригинал РО: $arc"}
  $buildChanges=@{};foreach($kv in $desired[$arc].GetEnumerator()){$buildChanges[$kv.Key]=$kv.Value}
  BuildArchive $arc $buildSource $after $buildChanges (Join-Path $run ('stage-'+$arc))
  $allowed=$buildChanges;$deleted=[Collections.Generic.HashSet[string]]::new()
  if($audioDeleted.ContainsKey($arc)){foreach($path in $audioDeleted[$arc]){[void]$deleted.Add($path)};RemoveRootAudioBanks $after $arc @($audioDeleted[$arc])}
  if($arc -eq 'update.rpf'){foreach($o in @($overlays|Where-Object {$null -ne $_.Bytes})){
   if($o.Kind -eq 'Backpack'){
    if($null -ne $o.Bytes){$ok=[MiamiGraphics.Core.Services.BackpacksService]::Apply($after,$o.Bytes)}else{$ok=[MiamiGraphics.Core.Services.BackpacksService]::Remove($after)}
   }else{
    $ov=[MiamiGraphics.Core.Services.CarLogosService+Overlay]::new($o.Folder,$o.File)
    if($null -ne $o.Bytes){$ok=[MiamiGraphics.Core.Services.CarLogosService]::ApplyOverlay($after,$o.Bytes,$ov)}else{$ok=[MiamiGraphics.Core.Services.CarLogosService]::RemoveOverlay($after,$ov)}
   }
   if(-not $ok){throw "Overlay operation failed: $($o.Path)"}
   if($null -ne $o.Bytes){$allowed[$o.Path]=$o.Bytes}else{$null=$deleted.Add($o.Path)}
  };$allowed['content.xml']=ReadPayload $after $arc 'content.xml'}
  CompressImportedText $after $arc $allowed
  if($arc -eq 'WEAPONS_PLAYER.rpf' -and $weaponsNative){NormalizeAudioStorage $after $arc}
  if($arc -eq 'RESIDENT.rpf'){
   if($residentNative){NormalizeAudioStorage $after $arc}
   elseif($bellParts.Count){NormalizeAudioStorage $after $arc @('collision.awc')}
  }
  if($arc -eq 'x64a.rpf' -and (Get-Item -LiteralPath $after).Length -gt $t.Size){CompactNativeArchive $after $arc $allowed (Join-Path $run 'native-lossless-verification.json')}
  StartPerformanceStage ("Fit:"+$arc)
  FitArchiveLosslessly $after $arc $t.Size $allowed (Join-Path $run ('lossless-fit-'+$arc))
  SealArchive $after $arc $t.Size
  if($arc -in @('RESIDENT.rpf','WEAPONS_PLAYER.rpf')){
   $unexpected=@(CompressedAudioPaths $after $arc|Where-Object {($arc -eq 'WEAPONS_PLAYER.rpf' -and $weaponsNative) -or ($arc -eq 'RESIDENT.rpf' -and ($residentNative -or ($_ -eq 'collision.awc' -and $bellParts.Count)))})
   if($unexpected.Count){throw "Звуковые банки остались сжатыми после сборки: $arc/$($unexpected -join ',')"}
  }
  StartPerformanceStage ("Verify:"+$arc)
  $archiveVerification=@(VerifyArchive $buildSource $after $arc $allowed $deleted)
  $verification+=$archiveVerification
  $hash=FileHash $after
  SaveArchiveBuildCache $data $preparedKey $arc $t.Hash $after $hash $archiveVerification
  $entries.Add([pscustomobject]@{Name=$arc;Target=$t.Path;Before=$before;BeforeShared=$sharedBefore;BeforeHash=$t.Hash;After=$after;AfterHash=$hash;Ticks=$t.Ticks;RelativePath=$t.RelativePath})
 }
 foreach($dep in $sourceDependencyHashes.Keys){if((FileHash $dep) -ne $sourceDependencyHashes[$dep]){throw 'Звуковой банк Miami изменился во время подготовки.'}}
 if((FileHash $sourceFile) -ne $sourceHash -or (FileHash $CleanUpdate) -ne $cleanHash){throw 'Miami или чистая копия изменились во время подготовки. Повтори запуск.'}
 if($sourceCommonHash -and (FileHash $sourceCommon) -ne $sourceCommonHash){throw 'Исходный common.rpf изменился во время подготовки. Повтори запуск.'}
 if($miamiSettingsHash -and (FileHash $miamiState) -ne $miamiSettingsHash){throw 'Настройки Miami изменились во время подготовки. Повтори запуск.'}
 foreach($t in $targets.Values){if((FileHash $t.Path) -ne $t.Hash){throw 'RO changed during preparation'}}
 SaveJson $verification (Join-Path $run 'verification.json')
 $installedAfter=@(foreach($t in $targets.Values){$e=$entries|Where-Object Name -eq $t.Name|Select-Object -First 1;[pscustomobject]@{Name=$t.Name;Hash=$(if($e){$e.AfterHash}else{$t.Hash})}})
 $journal=[pscustomobject]@{NativeAudioBefore=$previousMoves;NativeAudioAfter=@($layout.MovedBanks);Status='Prepared';Entries=@($entries.ToArray());InstalledBefore=@($state.Installed);OwnedBefore=@($state.Owned);InstalledAfter=$installedAfter;OwnedAfter=@($newOwned.ToArray());SourceHash=$sourceHash;CleanHash=$cleanHash;CreatedUtc=[datetime]::UtcNow.ToString('o')}
 $journal|Add-Member NoteProperty ResetBeforeInstall @($entries|ForEach-Object {$entry=$_;$original=FindVerifiedOriginal $data $seed $entry.Name;if(-not $original){throw "Оригинал для смены редукса не найден: $($entry.Name)"};[pscustomobject]@{Name=$entry.Name;Source=$original;Hash=(FileHash $original)}})
 $priorReceipt=Join-Path $data 'installation.json'
 $journal|Add-Member NoteProperty ReceiptBefore $(if(Test-Path $priorReceipt){Get-Content -Raw $priorReceipt|ConvertFrom-Json}else{$null})
 $journal|Add-Member NoteProperty LastJournalBefore $state.LastJournal
 $receiptAfter=WriteInstallationReceipt ([pscustomobject]@{Installed=$installedAfter}) $targets $originalDir $sourceFile $sourceHash $cleanHash $run $data $true
 $journal|Add-Member NoteProperty ReceiptAfter $receiptAfter
 $jp=Join-Path $run 'transaction.json';SaveJson $journal $jp
 RemoveBuildScratch $run
 }
 }while($false)
 # Even a reused build must still match every source and destination immediately
 # before commit: launchers may update files while the tool is preparing.
 if((FileHash $sourceFile) -ne $sourceHash -or (FileHash $CleanUpdate) -ne $cleanHash){throw 'Исходная GTA изменилась во время проверки'}
 if($sourceCommonHash -and (FileHash $sourceCommon) -ne $sourceCommonHash){throw 'Исходный common.rpf изменился'}
 if($miamiSettingsHash -and (FileHash $miamiState) -ne $miamiSettingsHash){throw 'Настройки Miami изменились'}
 foreach($dep in $sourceDependencyHashes.Keys){if((FileHash $dep) -ne $sourceDependencyHashes[$dep]){throw 'Исходные файлы Miami изменились'}}
 foreach($t in $targets.Values){if((FileHash $t.Path) -ne $t.Hash){throw 'Файлы РО изменились во время проверки'}}
 if($fastKey){$finalFastFiles=FastPreparationFiles $SourceGta $CleanUpdate $MiamiApp $data $originalDir $state;$finalFastKey=FastPreparationKey $finalFastFiles $targets $state $config
  if((FastPreparationKey @($finalFastFiles|Where-Object {$_ -ne (Join-Path $data 'baselines.json')}) $targets $state $config) -ne $fastSourceKey){throw 'Исходники, настройки или движок изменились во время подготовки. Повтори запуск.'}
  if($early -and $finalFastKey -ne $fastKey){throw 'Входные файлы изменились во время быстрой проверки. Повтори запуск.'}
  $fastKey=$finalFastKey
 }
 if($Mode -eq 'Prepare'){
  SaveJson ([pscustomobject]@{Key=$preparedKey;FastKey=$fastKey;HasGaps=[bool]$script:reportLimits;Journal=[IO.Path]::GetRelativePath((BridgeHome),$jp);Hash=(FileHash $jp)}) (Join-Path $data 'prepared.json')
  $lastRunDir=if($state.LastJournal){Split-Path (Join-Path (BridgeHome) $state.LastJournal) -Parent}else{''}
  ClearOldRuns $runs @($run,(Split-Path $jp -Parent),$lastRunDir)
  Write-Host "Готово и проверено, без установки: $(Split-Path $jp -Parent)" -ForegroundColor Green;return
 }
 StartPerformanceStage 'CommitAndReceipt'
 if($entries.Count){CommitJournal $journal $jp;RememberKnownHashes $targets (Join-Path $PSScriptRoot 'targets.json')}
 $state.Owned=@($newOwned.ToArray())
 $state.Installed=$installedAfter
 $state|Add-Member NoteProperty NativeAudioMoves @($journal.NativeAudioAfter|Where-Object {$_}) -Force
 if($entries.Count){$state.LastJournal=[IO.Path]::GetRelativePath((BridgeHome),$jp)}
 SaveJson $state $statePath
 $null=WriteInstallationReceipt $state $targets $originalDir $sourceFile $sourceHash $cleanHash $run $data
 PublishSharedRoState $data $seed
 if($entries.Count){PublishBundle $entries.ToArray() (BridgeHome) $false}
 ClearOldRuns $runs @($run,(Split-Path $jp -Parent),$(if($state.LastJournal){Split-Path (Join-Path (BridgeHome) $state.LastJournal) -Parent}))
 Write-Host $(if($entries.Count){'Перенос завершён. Все изменённые архивы проверены; откат сохранён.'}else{'Поддерживаемые изменения уже совпадают. Архивы игры не переписывались.'}) -ForegroundColor $(if($script:reportLimits){'Yellow'}else{'Green'})
 if($script:reportLimits){Write-Host 'Есть неперенесённые или неподтверждённые части сборки. Полный перенос всех функций Miami не подтверждён; смотри Проверка настроек.txt и Неподтверждённые ресурсы.txt.' -ForegroundColor Yellow}
 Write-Host "Отчёт: $run"
}catch{
 $operationFailed=$true
 Write-Host "ОШИБКА: $($_.Exception.Message)" -ForegroundColor Red
 if($_.InvocationInfo.ScriptName){Write-Host ('Место сбоя: '+[IO.Path]::GetFileName($_.InvocationInfo.ScriptName)+':'+$_.InvocationInfo.ScriptLineNumber)}
 if($run -and (Test-Path -LiteralPath $run)){$errorDetails=[pscustomobject]@{Message=$_.Exception.Message;Stack=$_.ScriptStackTrace;TimeUtc=[datetime]::UtcNow.ToString('o');Engine=$engineInfo;FileLocks=@($script:FileLockReports)};try{SaveJson $errorDetails (Join-Path $run 'error.json')}catch{}}
 exit 1
}finally{
 try{StartPerformanceStage 'Finished';if($run -and (Test-Path -LiteralPath $run)){SaveJson @($script:performanceRows.ToArray()) (Join-Path $run 'performance.json')}}catch{}
 CloseStableHashCache
 $env:TEMP=$previousTemp;$env:TMP=$previousTmp
 if($privateTemp -and (Test-Path -LiteralPath $privateTemp)){try{RemoveGeneratedItem $privateTemp $run}catch{Write-Host 'Временная папка сборки будет удалена при следующей очистке.' -ForegroundColor Yellow}}
 if($transcribing){Stop-Transcript|Out-Null}
 if($operationFailed -and $run -and (Test-Path -LiteralPath $run)){
  try{
   $failedJournal=Join-Path $run 'transaction.json';$retain=$false
   if(Test-Path -LiteralPath $failedJournal){$status=(Get-Content -Raw $failedJournal|ConvertFrom-Json).Status;$retain=$status -in @('Installing','Installed')}
   if(-not $retain){
    RemoveBuildScratch $run
    foreach($f in Get-ChildItem -LiteralPath $run -File){if($f.Name -match '\.rpf(?:\.|$)'){RemoveGeneratedItem $f.FullName $run}}
   }
  }catch{Write-Host 'Временные файлы оставлены: очистка не завершена.' -ForegroundColor Yellow}
 }
 if($lockStream){$lockStream.Dispose()}
 if($installerMutex){try{$installerMutex.ReleaseMutex()}finally{$installerMutex.Dispose()}}
}
