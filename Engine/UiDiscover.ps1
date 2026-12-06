param([switch]$Quick)
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
try{
# Load this bundled managed module from bytes so a downloaded ZIP's zone mark
# does not break .NET Framework LoadFrom. No Windows policy or file mark changes.
[void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'ReduxBridge.Discovery.dll')))
$bridgeRoot=if((Split-Path $PSScriptRoot -Leaf) -eq 'Engine'){Split-Path $PSScriptRoot -Parent}else{$PSScriptRoot}
$paths=$null
try{$paths=Get-Content -LiteralPath (Join-Path $bridgeRoot 'Data\paths.json') -Raw -Encoding UTF8|ConvertFrom-Json}catch{}
$targets=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'targets.json') -Raw -Encoding UTF8|ConvertFrom-Json
$probe=[string]$targets[0].RelativePath
$known=[ReduxBridgeDiscovery.Finder]::Known($probe)
$fields=@('SourceGta','RussiaOnline','MiamiApp')
$children=@('update\update.rpf',$probe,'MiamiGraphics.Core.dll')
$lists=@(@($known.Sources),@($known.Targets),@($known.Miami))
$found=@('','','')
function ResolveSearchCandidate([string]$value,[int]$index){
 if([string]::IsNullOrWhiteSpace($value)){return $null}
 $value=[Environment]::ExpandEnvironmentVariables($value.Trim().Trim('"'))
 if(Test-Path -LiteralPath $value -PathType Leaf){$value=Split-Path $value -Parent}
 if($index -eq 0 -and (Split-Path $value -Leaf) -ieq 'update' -and (Test-Path -LiteralPath (Join-Path $value 'update.rpf') -PathType Leaf)){$value=Split-Path $value -Parent}
 if($index -eq 2 -and -not(Test-Path -LiteralPath (Join-Path $value 'MiamiGraphics.Core.dll') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $value 'app\MiamiGraphics.Core.dll') -PathType Leaf)){$value=Join-Path $value 'app'}
 return $value
}
for($i=0;$i -lt 3;$i++){
 foreach($candidate in @($paths.($fields[$i]))+@($lists[$i])){
  try{$candidate=ResolveSearchCandidate $candidate $i;if($candidate -and (Test-Path -LiteralPath (Join-Path $candidate $children[$i]) -PathType Leaf)){$found[$i]=$candidate;break}}catch{continue}
 }
 if($found[$i]){[Console]::WriteLine(('PATH'+[char]9+$fields[$i]+[char]9+$found[$i]))}
}
if(-not $Quick){
 $needed=0;for($i=0;$i -lt 3;$i++){if(-not $found[$i]){$needed=$needed -bor (1 -shl $i)}}
 if($needed){
  [Console]::WriteLine('SCAN')
  $progress=[Action[string]]{param($message) if($message.StartsWith('PATH'+[char]9)){[Console]::WriteLine($message)}else{[Console]::WriteLine(('PROGRESS'+[char]9+$message))}}
  $scan=[ReduxBridgeDiscovery.Finder]::ScanNeeded([ReduxBridgeDiscovery.Finder]::LocalRoots(),$probe,$needed,$true,[Threading.CancellationToken]::None,$progress)
  $lists=@(@($scan.Sources),@($scan.Targets),@($scan.Miami))
  for($i=0;$i -lt 3;$i++){if(-not $found[$i] -and $lists[$i].Count){[Console]::WriteLine(('PATH'+[char]9+$fields[$i]+[char]9+[string]$lists[$i][0]))}}
 }
}

}catch{[Console]::WriteLine(('ERROR'+[char]9+$_.Exception.Message));exit 1}
