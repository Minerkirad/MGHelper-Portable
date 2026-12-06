$bridgeRoot=if((Split-Path $PSScriptRoot -Leaf) -eq 'Engine'){Split-Path $PSScriptRoot -Parent}else{$PSScriptRoot}
$ErrorActionPreference='Stop'
$launchArguments=@($args)
function SelectPortableEngine($probes,[int]$required){
 return $probes|Where-Object {$_.Architecture -eq 'X64' -and [int]$_.NetMajor -ge $required -and [version]($_.PSVersion -replace '-.*$','') -ge [version]'7.0'}|Sort-Object @{Expression={[int]$_.NetMajor};Descending=$true},@{Expression={[version]($_.PSVersion -replace '-.*$','')};Descending=$true}|Select-Object -First 1
}
function FindPortableEngine([string]$root,[int]$required){
 $candidates=@((Join-Path $root 'runtime\pwsh.exe'))
 $candidates+=@(Get-Command pwsh.exe -All -ErrorAction SilentlyContinue|ForEach-Object Source)
 foreach($base in @($env:ProgramW6432,$env:ProgramFiles)){if($base){$candidates+=Join-Path $base 'PowerShell\7\pwsh.exe'}}
 $candidates+=Join-Path $env:LOCALAPPDATA 'Microsoft\PowerShell\7\pwsh.exe'
 $candidates+=Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\native\powershell\pwsh.exe'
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
 return SelectPortableEngine $probes $required
}
# Dot-sourcing exposes discovery functions for portable-launch tests.
if($MyInvocation.InvocationName -eq '.'){return}
try{
 [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
 $requiredFiles=@('Sync.ps1','Menu.ps1','Core.ps1','Lifecycle.ps1','Audio.ps1','AudioStorage.ps1','Effects.ps1','Storage.ps1','Report.ps1','Selections.ps1','targets.json','majestic-only-paths.json','ReduxBridge.Discovery.dll')
 $missing=@($requiredFiles|Where-Object {-not(Test-Path -LiteralPath (Join-Path $PSScriptRoot $_) -PathType Leaf)})
 if($missing.Count){throw ('Архив распакован не полностью. Не найдены файлы: '+($missing -join ', ')+'. Распакуй ZIP целиком в папку программы, сохранив существующую папку Data.')}
 $required=6;$apps=@()
 for($i=0;$i -lt $launchArguments.Count-1;$i++){if($launchArguments[$i] -ieq '-MiamiApp'){$apps+=@([string]$launchArguments[$i+1]);break}}
 foreach($file in @((Join-Path $PSScriptRoot 'config.json'),(Join-Path $bridgeRoot 'Data\paths.json'))){
  if(Test-Path -LiteralPath $file){try{$p=Get-Content -LiteralPath $file -Raw -Encoding UTF8|ConvertFrom-Json;if($p.MiamiApp){$apps+=@($p.MiamiApp)}}catch{}}
 }
 foreach($base in @($env:ProgramW6432,$env:ProgramFiles)){if($base){$apps+=Join-Path $base 'Miami Graphics\app'}}
 $apps+=Join-Path $env:LOCALAPPDATA 'Programs\Miami Graphics\app'
 foreach($app in $apps){
  $file=Join-Path $app 'Miami Graphics.runtimeconfig.json'
  if(Test-Path -LiteralPath $file){try{$meta=Get-Content -LiteralPath $file -Raw -Encoding UTF8|ConvertFrom-Json;if($meta.runtimeOptions.tfm -match '^net(\d+)\.'){ $required=[Math]::Max(6,[int]$Matches[1]);break}}catch{}}
 }
 $engine=FindPortableEngine $bridgeRoot $required
 if(-not $engine){throw "Не найден совместимый PowerShell 7 x64 с .NET $required или новее. Установи актуальный PowerShell 7 x64: https://aka.ms/powershell-release?tag=stable . Также можно распаковать portable-версию в папку runtime рядом с батником."}
 if($launchArguments.Count){& $engine.Path -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Sync.ps1') @launchArguments}
 else{& $engine.Path -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Menu.ps1')}
 exit $LASTEXITCODE
}catch{Write-Host ('ОШИБКА: '+$_.Exception.Message) -ForegroundColor Red;exit 1}
