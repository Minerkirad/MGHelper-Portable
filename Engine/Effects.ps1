function WeaponVisualKeys([byte[]]$bytes){
 $xml=[xml]::new();$xml.LoadXml([Text.Encoding]::UTF8.GetString($bytes))
 $keys=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 foreach($n in $xml.SelectNodes('//Item[@type="CWeaponInfo" or @type="CAmmoProjectileInfo"]')){$id=$n.SelectSingleNode('Name');if($id){[void]$keys.Add($n.GetAttribute('type')+'|'+$id.InnerText)}}
 return ,$keys
}
# Visual-only adaptation. Weapon damage, recoil, ammo and network flags are never copied.
function MergeWeaponVisuals([byte[]]$source,[byte[]]$target){
 $a=[xml]::new();$a.PreserveWhitespace=$true;$a.LoadXml([Text.Encoding]::UTF8.GetString($source))
 $b=[xml]::new();$b.PreserveWhitespace=$true;$b.LoadXml([Text.Encoding]::UTF8.GetString($target))
 $allowed='^(ShellFx|FlashFx(?:Alt|ChanceSP|ChanceMP|AltChance|Scale|Light[A-Za-z]*)?|MuzzleSmokeFx[A-Za-z]*|TracerFx(?:ChanceSP|ChanceMP)?|GroundDisturbFx[A-Za-z]*|TrailFx(?:UnderWater|FadeInTime|FadeOutTime)?)$'
 $index=@{};foreach($n in $a.SelectNodes('//Item[@type="CWeaponInfo" or @type="CAmmoProjectileInfo"]')){
  $id=$n.SelectSingleNode('Name');if($id){$key=$n.GetAttribute('type')+'|'+$id.InnerText;if($index.ContainsKey($key)){throw "Duplicate source weapon visual record: $key"};$index[$key]=$n}
 }
 $changes=[Collections.Generic.List[object]]::new();$matchedRecords=0
 foreach($n in $b.SelectNodes('//Item[@type="CWeaponInfo" or @type="CAmmoProjectileInfo"]')){
  $id=$n.SelectSingleNode('Name');if(-not $id){continue};$key=$n.GetAttribute('type')+'|'+$id.InnerText;$donor=$index[$key];if(-not $donor){continue};$matchedRecords++
  foreach($field in @($donor.SelectNodes('Fx/* | TrailFx | TrailFxUnderWater | TrailFxFadeInTime | TrailFxFadeOutTime'))){
   if($field.Name -notmatch $allowed){continue}
   $parent=if($field.ParentNode.Name -eq 'Fx'){$n.SelectSingleNode('Fx')}else{$n};if(-not $parent){continue}
   $old=$parent.SelectSingleNode($field.Name);if(-not $old -or $old.OuterXml -eq $field.OuterXml){continue}
   $changes.Add([pscustomobject]@{Record=$key;Field=$field.Name;Before=$old.OuterXml;After=$field.OuterXml})
   $null=$parent.ReplaceChild($b.ImportNode($field,$true),$old)
  }
 }
 if(-not $changes.Count){return [pscustomobject]@{Bytes=$target;Changes=@();MatchedRecords=$matchedRecords}}
 # Removing the allowed visual leaves must leave both documents identical.
 $before=[xml]::new();$before.PreserveWhitespace=$true;$before.LoadXml([Text.Encoding]::UTF8.GetString($target))
 $check=$b.CloneNode($true)
 foreach($doc in @($before,$check)){foreach($n in @($doc.SelectNodes('//Item[@type="CWeaponInfo" or @type="CAmmoProjectileInfo"]/Fx/* | //Item[@type="CWeaponInfo" or @type="CAmmoProjectileInfo"]/*'))){if($n.Name -match $allowed){$null=$n.ParentNode.RemoveChild($n)}}}
 # XmlDocument.CloneNode can normalize <tag></tag> to <tag />. Compare the
 # same empty-element spelling without ignoring any names, values or attributes.
 foreach($doc in @($before,$check)){foreach($n in $doc.SelectNodes('//*')){if($n.ChildNodes.Count -eq 0){$n.IsEmpty=$true}}}
 if($before.OuterXml -cne $check.OuterXml){
  $left=$before.OuterXml;$right=$check.OuterXml;$i=0;while($i -lt [Math]::Min($left.Length,$right.Length) -and $left[$i] -ceq $right[$i]){$i++}
  throw ('Weapon nonvisual comparison failed at '+$i+': before='+$left.Substring($i,[Math]::Min(90,$left.Length-$i))+'; after='+$right.Substring($i,[Math]::Min(90,$right.Length-$i)))
 }
 return [pscustomobject]@{Bytes=$(if($changes.Count){[Text.Encoding]::UTF8.GetBytes($b.OuterXml)}else{$target});Changes=@($changes.ToArray());MatchedRecords=$matchedRecords}
}
function DisableWheelDecals([byte[]]$bytes){
 $text=[Text.Encoding]::UTF8.GetString($bytes);$inside=$false;$rows=0
 $parts=[regex]::Split($text,'(\r?\n)')
 for($i=0;$i -lt $parts.Length;$i++){
  $line=$parts[$i];$body=($line -split '#',2)[0].Trim()
  if($body -eq 'VEHFX_INFO_START'){$inside=$true;continue}
  if($body -eq 'VEHFX_INFO_END'){$inside=$false;continue}
  if(-not $inside -or -not $body){continue}
  $tokens=[regex]::Matches(($line -split '#',2)[0],'\S+')
  if($tokens.Count -lt 8 -or $tokens[0].Value -notmatch '^[A-Z][A-Z0-9_]*$'){throw "Unknown wheel decal row: $body"}
  foreach($j in 5..7){if($tokens[$j].Value -notmatch '^\d+$'){throw 'Unknown wheel decal ID'}}
  if(@(5..7|Where-Object {$tokens[$_].Value -ne '0'}).Count){
   for($j=7;$j -ge 5;$j--){$token=$tokens[$j];$line=$line.Remove($token.Index,$token.Length).Insert($token.Index,'0')};$parts[$i]=$line;$rows++
  }
 }
 if($inside){throw 'Unterminated wheel decal section'}
 return [pscustomobject]@{Bytes=[Text.Encoding]::UTF8.GetBytes(($parts -join ''));Rows=$rows}
}
# Enforce explicit particle toggles on the donor bytes, retaining every
# unselected effect rule. This is separate from weapon metadata fields.
function ConfirmedParticleSetting([string]$key,$report){
 $patterns=@{
  'fx.core.shells_off'='^eject_';'fx.weap.no_shells'='^eject_'
  'fx.core.muzzle_off'='^muz_(?!smoking_barrel)';'fx.weap.no_flash'='^muz_(?!smoking_barrel)'
  'fx.weap.no_muzzle_smoke'='^muz_smoking_barrel'
  'fx.core.impacts_off'='^bul_(?!decal_|sb_|stungun|water)'
  'fx.core.water_off'='^(water_splash_|ped_foot_water(?:_|$)|liquid_splash_water$)'
  'fx.core.lens_off'='^lens_(?:bug_dirt|rain|snow|water(?:_run)?)$'
  'fx.entity.destruction_off'='^ent_dst_'
  'fx.core.world_off'='^(ent_|env_|amb_|disturb|steam|fbi_|mp_|sp_|wind|bird|shark|whale|scr_|ped_|trail_|fpb|ptfx_|_fog_)'
 }
 if(-not $patterns.ContainsKey($key)){return $false}
 $pattern=$patterns[$key];$seen=@{}
 foreach($row in $report){
  if($row.Path -notmatch '^x64/patch/data/effects/ptfx(?:_hi|_lo)?\.rpf/core\.ypt$'){continue}
  $proven=($row.Kind -eq 'SourceParticleRulesAbsent' -and @($row.AbsentPatterns) -contains $pattern) -or ($row.Kind -eq 'SelectedParticleSuppression' -and @($row.Disabled|Where-Object {$_ -match $pattern}).Count -gt 0)
  if($proven){$seen[$row.Path]=$true}
 }
 return ($seen.Count -eq 3)
}
function RecipeSettingEnabled($value){
 if($value -is [bool]){return $value}
 if($null -ne $value -and $value.PSObject.Properties['like']){return ($value.like -is [string] -and -not [string]::IsNullOrWhiteSpace($value.like))}
 return $false
}
function RemoveSelectedTimecycleBlur([byte[]]$bytes){
 $text=[Text.Encoding]::UTF8.GetString($bytes);[xml]$valid=$text
 $fields='postfx_motionblurlength|screen_blur_intensity|blur_vignetting_intensity|environmental_blur_size|dof_blur_far|dof_blur_mid|dof_hq_smallblur|dof_hq_shallowdof|dof_enable_hq'
 $changed=[Collections.Generic.List[string]]::new()
 $text=[regex]::Replace($text,('(?i)<(?<field>'+ $fields +')(?<attrs>\s[^>]*)?>(?<values>[^<]*)</\k<field>\s*>'),[Text.RegularExpressions.MatchEvaluator]{param($m)
  $values=$m.Groups['values'].Value
  if($values -notmatch '^\s*[-+0-9.eE\s]*$'){throw "Неизвестный формат поля размытия $($m.Groups['field'].Value)"}
  $zero=[regex]::Replace($values,'[-+]?(?:\d*\.\d+|\d+)(?:[eE][-+]?\d+)?',{param($n) if([double]::Parse($n.Value,[Globalization.CultureInfo]::InvariantCulture) -eq 0){$n.Value}else{'0'}})
  if($values -eq $zero){return $m.Value}
  $changed.Add($m.Groups['field'].Value)
  '<'+$m.Groups['field'].Value+$m.Groups['attrs'].Value+'>'+$zero+'</'+$m.Groups['field'].Value+'>'
 })
 [xml]$valid=$text
 [pscustomobject]@{Bytes=[Text.Encoding]::UTF8.GetBytes($text);Changes=@($changed.ToArray()|Sort-Object -Unique)}
}
function RemoveSelectedCameraBlur([byte[]]$bytes){
 $text=[Text.Encoding]::UTF8.GetString($bytes);$changes=[Collections.Generic.List[string]]::new()
 $pattern='(?m)^(?<key>cam\.[A-Za-z0-9_.]*blur[A-Za-z0-9_.]*|defaultmotionblur\.(?:enabled|strength)|fpv\.motionblur\.weight[0-9]+|mp\.blur)(?<space>[\t ]+)(?<values>[^\r\n]+)'
 $text=[regex]::Replace($text,$pattern,[Text.RegularExpressions.MatchEvaluator]{param($m)
  $v=[regex]::Replace($m.Groups['values'].Value,'(?<![A-Za-z_])[-+]?(?:\d*\.\d+|\d+)(?:[eE][-+]?\d+)?',{param($n) '0'})
  if($v -ne $m.Groups['values'].Value){$changes.Add($m.Groups['key'].Value)}
  $m.Groups['key'].Value+$m.Groups['space'].Value+$v
 })
 if($text -notmatch '(?m)^defaultmotionblur\.enabled[\t ]+0(?:[\t \r]|$)'){throw 'Неизвестный формат настроек размытия камеры'}
 [pscustomobject]@{Bytes=[Text.Encoding]::UTF8.GetBytes($text);Changes=@($changes.ToArray())}
}
function ApplySelectedParticleToggles([byte[]]$bytes,$settings,[string]$workDir,[string]$cacheDir=""){
 $rules=[ordered]@{
  'fx.core.shells_off'='^eject_';'fx.weap.no_shells'='^eject_'
  'fx.core.muzzle_off'='^muz_(?!smoking_barrel)';'fx.weap.no_flash'='^muz_(?!smoking_barrel)'
  'fx.weap.no_muzzle_smoke'='^muz_smoking_barrel'
  'fx.core.impacts_off'='^bul_(?!decal_|sb_|stungun|water)'
  'fx.core.water_off'='^(water_splash_|ped_foot_water(?:_|$)|liquid_splash_water$)'
  'fx.core.lens_off'='^lens_(?:bug_dirt|rain|snow|water(?:_run)?)$'
  'fx.entity.destruction_off'='^ent_dst_'
  'fx.core.world_off'='^(ent_|env_|amb_|disturb|steam|fbi_|mp_|sp_|wind|bird|shark|whale|scr_|ped_|trail_|fpb|ptfx_|_fog_)'
 }
 $patterns=@(foreach($key in $rules.Keys){if($settings -and $settings.PSObject.Properties[$key] -and (RecipeSettingEnabled $settings.PSObject.Properties[$key].Value)){$rules[$key]}})
 if(-not $patterns.Count){return [pscustomobject]@{Bytes=$bytes;Names=@();Patched=0;Already=0}}
 $asm=[MiamiGraphics.Core.Services.CarLogosService].Assembly
 $cacheFile=$null;$cacheMeta=$null
 if($cacheDir){
  $sourceHash=BytesHash $bytes
  $policyHash=BytesHash ([Text.Encoding]::UTF8.GetBytes((Get-Command ApplySelectedParticleToggles).ScriptBlock.ToString()))
  $libraryHash=FileHash $asm.Location
  $key=BytesHash ([Text.Encoding]::UTF8.GetBytes($sourceHash+'|'+$policyHash+'|'+$libraryHash+'|'+(@($patterns|Sort-Object -Unique) -join ';')))
  $cacheFile=Join-Path $cacheDir ($key+'.gz');$cacheMeta=Join-Path $cacheDir ($key+'.json')
  if((Test-Path -LiteralPath $cacheFile) -and (Test-Path -LiteralPath $cacheMeta)){
   try{
    $meta=Get-Content -LiteralPath $cacheMeta -Raw|ConvertFrom-Json
    if($meta.Key -ne $key -or $meta.SourceHash -ne $sourceHash -or $meta.Bytes -le 0 -or $meta.Bytes -gt 128MB){throw 'Invalid particle cache metadata'}
    $stream=[IO.File]::OpenRead($cacheFile);$zip=[IO.Compression.GZipStream]::new($stream,[IO.Compression.CompressionMode]::Decompress);$buffer=[IO.MemoryStream]::new()
    try{
     $chunk=[byte[]]::new(65536)
     while(($read=$zip.Read($chunk,0,$chunk.Length)) -gt 0){if($buffer.Length+$read -gt $meta.Bytes){throw 'Particle cache exceeds declared size'};$buffer.Write($chunk,0,$read)}
     $cached=$buffer.ToArray()
    }finally{$zip.Dispose();$stream.Dispose();$buffer.Dispose()}
    if($cached.Length -ne $meta.Bytes -or (BytesHash $cached) -ne $meta.Hash){throw 'Particle cache checksum mismatch'}
    return [pscustomobject]@{Bytes=$cached;Names=@($meta.Names);Patched=$meta.Patched;Already=$meta.Already;ProtectedRules=$meta.ProtectedRules;CacheHit=$true}
   }catch{Write-Host 'Кэш частиц повреждён или устарел — пересчитываю этот файл.' -ForegroundColor Yellow}
  }
 }
 $api=$asm.GetType('MiamiGraphics.Core.Services.PtfxEffectCuller',$true)
 $nameApi=$asm.GetType('MiamiGraphics.Core.Services.Fx.FxYptXml',$true).GetMethod('EffectNames')
 $all=$nameApi.Invoke($null,@(,[byte[]]$bytes))
 $wanted=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($pattern in $patterns){foreach($name in $all){if($name -match $pattern){[void]$wanted.Add([string]$name)}}}
 $names=[string[]]@($wanted|Sort-Object)
 if(-not $names.Count){
  # Some Redux libraries physically remove these rules instead of culling them.
  # Validate the donor, preserve its bytes, and report absence separately.
  $valid=[CodeWalker.GameFiles.YptFile]::new();$valid.Load($bytes)
  return [pscustomobject]@{Bytes=$bytes;Names=@();Patched=0;Already=0;AlreadyAbsent=$true;AbsentPatterns=@($patterns);ProtectedRules=@($valid.AllEffects).Count;CacheHit=$false}
 }
 New-Item -ItemType Directory -Force -Path $workDir|Out-Null
 $already=[int]$api.GetMethod('CountCulled').Invoke($null,@([byte[]]$bytes,$names,[string]$workDir))
 if($already -eq $names.Count){return [pscustomobject]@{Bytes=$bytes;Names=$names;Patched=0;Already=$already}}
 $before=[CodeWalker.GameFiles.YptFile]::new();$before.Load($bytes)
 $protected=@{}
 foreach($effect in $before.AllEffects){
  $name=[string]$effect.Name;if($wanted.Contains($name)){continue}
  $sb=[Text.StringBuilder]::new();$effect.WriteXml($sb,0)
  if($protected.ContainsKey($name)){throw "Duplicate particle effect name: $name"}
  $protected[$name]=BytesHash ([Text.Encoding]::UTF8.GetBytes($sb.ToString()))
 }
 $args1=[object[]]@([byte[]]$bytes,$names,[string]$workDir,[int]0,$null)
 $patched=[byte[]]$api.GetMethod('Cull').Invoke($null,$args1)
 if(@($args1[4]).Count){throw ('Missing selected particle rules: '+($args1[4] -join ', '))}
 $after=[CodeWalker.GameFiles.YptFile]::new();$after.Load($patched)
 $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($effect in $after.AllEffects){
  $name=[string]$effect.Name;if($wanted.Contains($name)){continue}
  $sb=[Text.StringBuilder]::new();$effect.WriteXml($sb,0)
  if(-not $protected.ContainsKey($name) -or $protected[$name] -ne (BytesHash ([Text.Encoding]::UTF8.GetBytes($sb.ToString())))){throw "Unselected particle effect changed: $name"}
  [void]$seen.Add($name)
 }
 if($seen.Count -ne $protected.Count){throw 'Unselected particle effects disappeared'}
 $disabled=[int]$api.GetMethod('CountCulled').Invoke($null,@([byte[]]$patched,$names,[string]$workDir))
 if($disabled -ne $names.Count){throw "Particle suppression verification failed: $disabled/$($names.Count)"}
 if($cacheFile){
  $tmp=$cacheFile+'.new-'+[guid]::NewGuid().ToString('N')
  try{
   New-Item -ItemType Directory -Force -Path $cacheDir|Out-Null
   $stream=[IO.File]::Create($tmp);$zip=[IO.Compression.GZipStream]::new($stream,[IO.Compression.CompressionLevel]::Fastest)
   try{$zip.Write($patched,0,$patched.Length)}finally{$zip.Dispose();$stream.Dispose()}
   [IO.File]::Move($tmp,$cacheFile,$true)
   SaveJson ([pscustomobject]@{Key=$key;SourceHash=$sourceHash;Bytes=$patched.Length;Hash=(BytesHash $patched);Names=$names;Patched=[int]$args1[3];Already=$already;ProtectedRules=$protected.Count}) $cacheMeta
  }catch{Write-Host 'Не удалось сохранить кэш частиц. Проверенная сборка продолжится без кэша.' -ForegroundColor Yellow}
  finally{if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -Force}}
 }
 return [pscustomobject]@{Bytes=$patched;Names=$names;Patched=[int]$args1[3];Already=$already;ProtectedRules=$protected.Count;CacheHit=$false}
}
function AdaptMinimapLayout([byte[]]$source,[byte[]]$current,[byte[]]$reference){
 $pattern='<data\b[^>]*\bname="(?:minimap|minimap_mask|minimap_blur)"[^>]*/>'
 $culture=[Globalization.CultureInfo]::InvariantCulture
 function LayoutNodes([byte[]]$bytes){
  $nodes=@{}
  foreach($match in [regex]::Matches([Text.Encoding]::UTF8.GetString($bytes),$pattern)){
   $node=([xml]$match.Value).DocumentElement;$name=$node.GetAttribute('name')
   if($nodes.ContainsKey($name)){throw 'Duplicate minimap layout node'}
   $nodes[$name]=$node
  }
  if($nodes.Count -ne 3){throw 'Minimap layout must contain exactly three nodes'}
  return $nodes
 }
 function LayoutNumber($node,$attribute){return [double]::Parse($node.GetAttribute($attribute),[Globalization.NumberStyles]::Float,$culture)}
 function VisibleLayout($node){
  if($node.GetAttribute('alignX') -notin @('L','C','R') -or $node.GetAttribute('alignY') -notin @('T','C','B')){return $false}
  foreach($attribute in @('posX','posY','sizeX','sizeY')){
   try{$value=LayoutNumber $node $attribute}catch{return $false}
   if([double]::IsNaN($value) -or [double]::IsInfinity($value) -or [Math]::Abs($value) -gt 2){return $false}
   if($attribute.StartsWith('size') -and $value -le 0){return $false}
  }
  return $true
 }
 $donor=LayoutNodes $source;$baseline=LayoutNodes $reference;$existing=LayoutNodes $current
 foreach($node in $baseline.Values){if(-not(VisibleLayout $node)){throw 'Verified RO minimap layout is invalid'}}
 $chosen=@{};$proof=@()
 $mainValid=VisibleLayout $donor['minimap']
 $chosen['minimap']=if($mainValid){$donor['minimap'].CloneNode($true)}else{$baseline['minimap'].CloneNode($true)}
 $anchor=$chosen['minimap'];$refAnchor=$baseline['minimap']
 foreach($name in @('minimap','minimap_mask','minimap_blur')){
  $reason='Source visible layout'
  if($name -eq 'minimap'){
   if(-not(VisibleLayout $donor[$name])){$reason='Restore visible RO anchor; source is hidden or invalid'}
  }elseif($mainValid -and (VisibleLayout $donor[$name])){$chosen[$name]=$donor[$name].CloneNode($true)}else{
   $node=$baseline[$name].CloneNode($true)
   foreach($axis in @('X','Y')){
    $scale=(LayoutNumber $anchor ('size'+$axis))/(LayoutNumber $refAnchor ('size'+$axis))
    $position=(LayoutNumber $anchor ('pos'+$axis))+((LayoutNumber $node ('pos'+$axis))-(LayoutNumber $refAnchor ('pos'+$axis)))*$scale
    $size=(LayoutNumber $node ('size'+$axis))*$scale
    $node.SetAttribute(('pos'+$axis),$position.ToString('0.########',$culture))
    $node.SetAttribute(('size'+$axis),$size.ToString('0.########',$culture))
    $node.SetAttribute(('align'+$axis),$anchor.GetAttribute('align'+$axis))
   }
   $chosen[$name]=$node;$reason='Visible RO element relative to source anchor; offscreen source element excluded'
  }
  if(-not(VisibleLayout $chosen[$name])){throw "Adapted minimap node is invalid: $name"}
  $proof+=[pscustomobject]@{Node=$name;SourceX=$donor[$name].GetAttribute('posX');SourceY=$donor[$name].GetAttribute('posY');FinalX=$chosen[$name].GetAttribute('posX');FinalY=$chosen[$name].GetAttribute('posY');Reason=$reason}
 }
 $before=[Text.Encoding]::UTF8.GetString($current)
 $after=[regex]::Replace($before,$pattern,[Text.RegularExpressions.MatchEvaluator]{param($match) $name=([xml]$match.Value).DocumentElement.GetAttribute('name');return $chosen[$name].OuterXml})
 if([regex]::Replace($before,$pattern,'<LAYOUT/>') -cne [regex]::Replace($after,$pattern,'<LAYOUT/>')){throw 'Minimap adaptation changed unrelated frontend settings'}
 return [pscustomobject]@{Bytes=[Text.Encoding]::UTF8.GetBytes($after);Nodes=$proof;RuntimeVerified=$false}
}
