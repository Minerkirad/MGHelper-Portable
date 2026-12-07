$bridgeRoot=if((Split-Path $PSScriptRoot -Leaf) -eq 'Engine'){Split-Path $PSScriptRoot -Parent}else{$PSScriptRoot}
$ErrorActionPreference='Stop'
$launchArguments=@($args)
function SelectPortableEngine($probes,[int]$required){
 return $probes|Where-Object {$_.Architecture -eq 'X64' -and [int]$_.NetMajor -ge $required -and [version]($_.PSVersion -replace '-.*$','') -ge [version]'7.0'}|Sort-Object @{Expression={[int]$_.NetMajor};Descending=$true},@{Expression={[version]($_.PSVersion -replace '-.*$','')};Descending=$true}|Select-Object -First 1
}
function FindPortableEngine([string]$root,[int]$required){
 $candidates=@((Join-Path $root 'runtime\pwsh.exe'))
 $candidates+=@(Get-ChildItem -LiteralPath (Join-Path $root 'runtime') -Directory -ErrorAction SilentlyContinue|Where-Object {$_.Name -match '^PowerShell-7\.'}|ForEach-Object {Join-Path $_.FullName 'pwsh.exe'})
 $candidates+=@(Get-Command pwsh.exe -All -ErrorAction SilentlyContinue|ForEach-Object Source)
 foreach($base in @($env:ProgramW6432,$env:ProgramFiles)){if($base){$candidates+=Join-Path $base 'PowerShell\7\pwsh.exe'}}
 $candidates+=Join-Path $env:LOCALAPPDATA 'Microsoft\PowerShell\7\pwsh.exe'
 $candidates+=Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\native\powershell\pwsh.exe'
 $candidates+=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
 $probes=@()
 foreach($candidate in @($candidates|Where-Object {$_}|Select-Object -Unique)){
  if(-not(Test-Path -LiteralPath $candidate -PathType Leaf)){continue}
  try{
   $raw=& $candidate -NoLogo -NoProfile -NonInteractive -Command '[pscustomobject]@{Architecture=[Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString();NetMajor=[Environment]::Version.Major;PSVersion=$PSVersionTable.PSVersion.ToString()}|ConvertTo-Json -Compress' 2>$null
   if($LASTEXITCODE -ne 0){continue}
   $probe=($raw -join '')|ConvertFrom-Json
   $probe|Add-Member NoteProperty Path $candidate
   $probes+=@($probe)
  }catch{}
 }
 $script:EngineProbes=@($probes)
 return SelectPortableEngine $probes $required
}
function InstallPortablePowerShell([string]$root,[int]$required){
 [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
 $ProgressPreference='SilentlyContinue'
 Write-Host 'Загрузка официального PowerShell 7 x64...'
 $response=Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/PowerShell/PowerShell/releases/latest' -TimeoutSec 60
 $url=$response.BaseResponse.ResponseUri.AbsoluteUri
 if(-not $url -and $response.BaseResponse.RequestMessage){$url=$response.BaseResponse.RequestMessage.RequestUri.AbsoluteUri}
 if($url -notmatch '^https://github\.com/PowerShell/PowerShell/releases/tag/v(7\.\d+\.\d+)$'){throw 'Не удалось определить стабильную версию PowerShell. Повтори позже или установи её с официального сайта.'}
 $version=$Matches[1];$name="PowerShell-$version-win-x64.zip"
 $runtime=Join-Path $root 'runtime';[void][IO.Directory]::CreateDirectory($runtime)
 $destination=Join-Path $runtime "PowerShell-$version"
 if(Test-Path -LiteralPath $destination){throw 'Эта версия уже присутствует, но не подошла проверке. Подробности смотри в журнале; автоматическая замена отключена.'}
 $stage=Join-Path $runtime ('.download-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($stage)
 try{
  $base="https://github.com/PowerShell/PowerShell/releases/download/v$version"
  $hashFile=Join-Path $stage 'hashes.sha256'
  Invoke-WebRequest -UseBasicParsing -Uri "$base/hashes.sha256" -OutFile $hashFile -TimeoutSec 60
  $checks=[IO.File]::ReadAllText($hashFile)
  $expected=$null
  foreach($line in ($checks -split "`n")){if($line -match ('^\s*([A-Fa-f0-9]{64})\s+\*?'+[regex]::Escape($name)+'\s*$')){$expected=$Matches[1];break}}
  if(-not $expected){throw 'В официальном списке отсутствует SHA256 архива. Установка отменена.'}
  $zip=Join-Path $stage $name
  Write-Host "ENV`tPROGRESS`tСкачиваем PowerShell $version x64. Это может занять несколько минут."
  Invoke-WebRequest -UseBasicParsing -Uri "$base/$name" -OutFile $zip -TimeoutSec 600
  if((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected){throw 'Контрольная сумма PowerShell не совпала. Установка отменена.'}
  Write-Host "ENV`tPROGRESS`tАрхив проверен. Распаковываем PowerShell..."
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $unpack=Join-Path $stage 'unpacked';$prefix=[IO.Path]::GetFullPath($unpack)+'\'
  $archive=[IO.Compression.ZipFile]::OpenRead($zip)
  try{foreach($entry in $archive.Entries){if(-not [IO.Path]::GetFullPath((Join-Path $unpack $entry.FullName)).StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){throw 'Небезопасный путь в архиве PowerShell.'}}}finally{$archive.Dispose()}
  [IO.Compression.ZipFile]::ExtractToDirectory($zip,$unpack)
  $exe=Join-Path $unpack 'pwsh.exe';$signature=Get-AuthenticodeSignature -LiteralPath $exe
  if($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation'){throw 'Подпись Microsoft у PowerShell не подтверждена. Установка отменена.'}
  $raw=& $exe -NoProfile -NonInteractive -Command '[pscustomobject]@{Architecture=[Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString();NetMajor=[Environment]::Version.Major;PSVersion=$PSVersionTable.PSVersion.ToString()}|ConvertTo-Json -Compress'
  if($LASTEXITCODE -ne 0 -or -not (SelectPortableEngine @(($raw -join '')|ConvertFrom-Json) $required)){throw 'Скачанная версия PowerShell не соответствует требованиям Miami.'}
  Move-Item -LiteralPath $unpack -Destination $destination -ErrorAction Stop
  Write-Host "PowerShell $version установлен в папку программы. Повторяем проверку."
 }finally{
  $resolved=[IO.Path]::GetFullPath($stage)
  if($resolved.StartsWith([IO.Path]::GetFullPath($runtime)+'\.download-',[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)){Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue}
 }
}
# Dot-sourcing exposes discovery functions for portable-launch tests.
if($MyInvocation.InvocationName -eq '.'){return}
try{
 [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
 $requiredFiles=@('Sync.ps1','Menu.ps1','Core.ps1','Lifecycle.ps1','Audio.ps1','AudioStorage.ps1','Effects.ps1','Storage.ps1','Report.ps1','Selections.ps1','targets.json','majestic-only-paths.json','ReduxBridge.Discovery.dll')
 $requiredFiles+=@('libdeflate.dll','libdeflate-source.json')
 $missing=@($requiredFiles|Where-Object {-not(Test-Path -LiteralPath (Join-Path $PSScriptRoot $_) -PathType Leaf)})
 if($missing.Count){throw ('Архив распакован не полностью. Не найдены файлы: '+($missing -join ', ')+'. Распакуй ZIP целиком в папку программы, сохранив существующую папку Data.')}
 $required=6;$apps=@();$runtimeFound=$false
 for($i=0;$i -lt $launchArguments.Count-1;$i++){if($launchArguments[$i] -ieq '-MiamiApp'){$apps+=@([string]$launchArguments[$i+1]);break}}
 foreach($file in @((Join-Path $PSScriptRoot 'config.json'),(Join-Path $bridgeRoot 'Data\paths.json'))){
  if(Test-Path -LiteralPath $file){try{$p=Get-Content -LiteralPath $file -Raw -Encoding UTF8|ConvertFrom-Json;if($p.MiamiApp){$apps+=@($p.MiamiApp)}}catch{}}
 }
 foreach($base in @($env:ProgramW6432,$env:ProgramFiles)){if($base){$apps+=Join-Path $base 'Miami Graphics\app'}}
 $apps+=Join-Path $env:LOCALAPPDATA 'Programs\Miami Graphics\app'
 foreach($app in $apps){
  $file=Join-Path $app 'Miami Graphics.runtimeconfig.json'
  if(Test-Path -LiteralPath $file){try{$meta=Get-Content -LiteralPath $file -Raw -Encoding UTF8|ConvertFrom-Json;if($meta.runtimeOptions.tfm -match '^net(\d+)\.'){ $required=[Math]::Max(6,[int]$Matches[1]);$runtimeFound=$true;break}}catch{}}
 }
 if($launchArguments -contains '-InstallPowerShell'){
  if(-not $runtimeFound){throw 'Сначала выбери папку приложения Miami Graphics в разделе «Папки».'}
  InstallPortablePowerShell $bridgeRoot $required
  $launchArguments+=@('-CheckEnvironment')
 }
 $engine=FindPortableEngine $bridgeRoot $required
 foreach($probe in @($script:EngineProbes)){Write-Host "Найден PowerShell $($probe.PSVersion), $($probe.Architecture), .NET $($probe.NetMajor): $($probe.Path)"}
 if(($launchArguments -contains '-CheckEnvironment') -and -not $runtimeFound){throw 'Не удалось определить требования Miami. Выбери папку приложения Miami Graphics (app) в разделе «Папки» и повтори проверку.'}
 Write-Host "Требуется PowerShell 7 x64 с .NET $required или новее (по версии Miami)."
 if(-not $engine){
  if($launchArguments -contains '-CheckEnvironment'){Write-Host "ENV`tDOWNLOAD"}
  throw "Нужен более новый PowerShell 7 x64 с .NET $required или новее. Скачай и установи актуальную версию: https://aka.ms/powershell-release?tag=stable . Затем повтори проверку. Portable-версию можно распаковать в папку runtime рядом с программой."
 }
 Write-Host "Будет использован PowerShell $($engine.PSVersion), $($engine.Architecture), .NET $($engine.NetMajor)."
 if($launchArguments -contains '-CheckEnvironment'){Write-Host ("ENV`tOK`tPowerShell $($engine.PSVersion) x64, .NET $($engine.NetMajor). Окружение совместимо с Miami.");exit 0}
 if($launchArguments.Count){& $engine.Path -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Sync.ps1') @launchArguments}
 else{& $engine.Path -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Menu.ps1')}
 exit $LASTEXITCODE
}catch{Write-Host ('ОШИБКА: '+$_.Exception.Message) -ForegroundColor Red;exit 1}
