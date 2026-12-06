# Configuration observations are separate from installation receipts. They do
# not prove that the selected effects have been transferred or tested in game.
function MatchingReduxRecipe($state,$recipeState){
 if(-not $state.ReduxId -or $state.ReduxId -ne $recipeState.ReduxId -or -not $recipeState.Recipe){return $null}
 $parsed=$recipeState.Recipe|ConvertFrom-Json
 if($null -eq $parsed.recipe.settings){return $null}
 return $parsed
}
function StableSelectionValue($value){
 if($null -eq $value){return 'null'}
 if($value -is [string] -or $value -is [ValueType]){return ConvertTo-Json -InputObject $value -Compress}
 if($value -is [Collections.IDictionary]){
  $pairs=@(foreach($key in @($value.Keys|Sort-Object)){(ConvertTo-Json -InputObject ([string]$key) -Compress)+':'+(StableSelectionValue $value[$key])})
  return '{'+($pairs -join ',')+'}'
 }
 if($value -is [Collections.IEnumerable]){return '['+(@(foreach($item in $value){StableSelectionValue $item}) -join ',')+']'}
 $pairs=@(foreach($p in @($value.PSObject.Properties|Sort-Object Name)){(ConvertTo-Json -InputObject $p.Name -Compress)+':'+(StableSelectionValue $p.Value)})
 return '{'+($pairs -join ',')+'}'
}
function NewReduxProfile($state,$recipeState,[string]$sourceHash){
 if($null -eq $state){$state=[pscustomobject]@{ReduxId='';CustomizationDraft=$null}}
 $recipe=MatchingReduxRecipe $state $recipeState
 $settings=@(if($recipe){foreach($p in $recipe.recipe.settings.PSObject.Properties|Sort-Object Name){
  $kind=if($p.Value -is [bool]){if($p.Value){'Enabled'}else{'Disabled'}}elseif($null -ne $p.Value -and $p.Value.PSObject.Properties['like'] -and $p.Value.like -is [string] -and -not [string]::IsNullOrWhiteSpace($p.Value.like)){'Inherited'}else{'Value'}
  [pscustomobject]@{Key=$p.Name;Kind=$kind;Enabled=$(if($kind -in @('Enabled','Disabled','Inherited')){RecipeSettingEnabled $p.Value}else{$null});SourceSkipped=(@($recipeState.Skipped) -contains $p.Name);Value=$p.Value}
 }})
 $draft=@(if($null -ne $state.CustomizationDraft){foreach($p in $state.CustomizationDraft.PSObject.Properties|Where-Object Name -ne 'ReduxId'|Sort-Object Name){
  $value=if($p.Name -in @('OtherTweaks','NoTracerCategories')){@($p.Value|Sort-Object -Unique)}else{$p.Value}
  [pscustomobject]@{Key=('CustomizationDraft.'+$p.Name);Value=$value}
 }})
 $sound=@(foreach($name in 'CurrentSoundPackId','CurrentSoundPackName','CurrentSoundPackKind','CurrentSoundPackFiles','CurrentArmorId','CurrentArmorKind'){
  if($state.PSObject.Properties[$name]){$v=if($name -eq 'CurrentSoundPackFiles'){@($state.$name|Sort-Object -Unique)}else{$state.$name};[pscustomobject]@{Key=$name;Value=$v}}
 })
 $choices=@(if($recipe){foreach($p in $recipe.recipe.PSObject.Properties|Where-Object Name -NotIn @('settings','meta','updated')|Sort-Object Name){[pscustomobject]@{Key=('Recipe.'+$p.Name);Value=$p.Value}}})
 $profile=[pscustomobject]@{Schema=2;ReduxId=$state.ReduxId;Name=$(if($recipe){$recipeState.Name}else{$state.ReduxId});VersionId=$state.VersionId;SourceHash=$sourceHash;RecipeAvailable=($null -ne $recipe);DraftAvailable=($null -ne $state.CustomizationDraft);Settings=$settings;RecipeChoices=$choices;Customization=@($draft)+@($sound);RuntimeVerified=$false}
 $id=BytesHash ([Text.Encoding]::UTF8.GetBytes((StableSelectionValue $profile)))
 $profile|Add-Member NoteProperty Id $id
 return $profile
}
function CompareReduxProfiles($before,$after){
 $rows=[Collections.Generic.List[object]]::new()
 foreach($section in 'Settings','RecipeChoices','Customization'){
  $a=@{};$b=@{};foreach($p in @($before.$section)){if($null -ne $p -and $p.Key){$a[$p.Key]=$p}};foreach($p in @($after.$section)){if($null -ne $p -and $p.Key){$b[$p.Key]=$p}}
  foreach($key in @(@($a.Keys)+@($b.Keys)|Sort-Object -Unique)){
   $known=if($section -ne 'Customization'){$before.RecipeAvailable -and $after.RecipeAvailable}else{$a.ContainsKey($key) -and $b.ContainsKey($key)}
   $left=if($a.ContainsKey($key)){StableSelectionValue $a[$key].Value}else{'<not selected>'}
   $right=if($b.ContainsKey($key)){StableSelectionValue $b[$key].Value}else{'<not selected>'}
   $skipA=[bool]($a.ContainsKey($key) -and $a[$key].SourceSkipped);$skipB=[bool]($b.ContainsKey($key) -and $b[$key].SourceSkipped)
   $status=if(-not $known){'Unknown'}elseif($left -ceq $right -and $skipA -eq $skipB){'Same'}else{'Changed'}
   $rows.Add([pscustomobject]@{Section=$section;Key=$key;Before=$left;After=$right;Status=$status;BeforeSourceSkipped=$skipA;AfterSourceSkipped=$skipB;BeforeEnabled=$(if($section -eq 'Settings' -and $known){if($a.ContainsKey($key)){$a[$key].Enabled}else{$false}}else{$null});AfterEnabled=$(if($section -eq 'Settings' -and $known){if($b.ContainsKey($key)){$b[$key].Enabled}else{$false}}else{$null})})
  }
 }
 return [pscustomobject]@{BeforeReduxId=$before.ReduxId;BeforeName=$before.Name;AfterReduxId=$after.ReduxId;AfterName=$after.Name;Rows=@($rows.ToArray());RuntimeVerified=$false}
}
function SelectionValueLabel([string]$value){
 switch($value){'true'{return 'включено'}'false'{return 'выключено'}'<not selected>'{return 'не выбрано'}'null'{return 'не указано'}}
 try{$v=$value|ConvertFrom-Json;if($v.like -is [string]){return 'как у '+$v.like}}catch{}
 return $value
}
function WriteReduxComparison($state,$recipeState,[string]$sourceHash,[string]$run,[string]$data,$previousRecipeState=$null){
 $profile=NewReduxProfile $state $recipeState $sourceHash
 $folder=Join-Path $data 'ReduxProfiles';New-Item -ItemType Directory -Force $folder|Out-Null
 $last=Join-Path $data 'last-redux-profile.json';$previous=$null
 if(Test-Path -LiteralPath $last){try{$candidate=Get-Content -LiteralPath $last -Raw|ConvertFrom-Json;if($candidate.Schema -eq 2){$previous=$candidate}}catch{Write-Host 'Предыдущее сравнение настроек повреждено; текущий профиль будет сохранён заново.' -ForegroundColor Yellow}}
 $different=Join-Path $data 'previous-redux-profile.json'
 if($previous.Id -eq $profile.Id -and (Test-Path -LiteralPath $different)){try{$candidate=Get-Content -LiteralPath $different -Raw|ConvertFrom-Json;if($candidate.Schema -eq 2 -and $candidate.Id -ne $profile.Id){$previous=$candidate}}catch{}}
 if(-not $previous -and $previousRecipeState.ReduxId -and $previousRecipeState.ReduxId -ne $profile.ReduxId){
  $previous=NewReduxProfile ([pscustomobject]@{ReduxId=$previousRecipeState.ReduxId}) $previousRecipeState ''
  if(-not $previous.RecipeAvailable){$previous=$null}
  elseif(-not(Test-Path -LiteralPath (Join-Path $folder ($previous.Id+'.json')))){SaveJson $previous (Join-Path $folder ($previous.Id+'.json'))}
 }
 SaveJson $profile (Join-Path $run 'redux-profile.json')
 $saved=Join-Path $folder ($profile.Id+'.json');if(-not(Test-Path -LiteralPath $saved)){SaveJson $profile $saved}
 $text=[Collections.Generic.List[string]]::new();$text.Add('СРАВНЕНИЕ ВЫБОРА НАСТРОЕК РЕДУКСОВ');$text.Add('Это сравнение выбора Miami, а не подтверждение переноса или работы в игре.')
 $text.Add('Текущий: '+$profile.Name+' ['+$profile.ReduxId+']')
 $text.Add('Включено или унаследовано: '+@($profile.Settings|Where-Object Enabled -eq $true).Count)
 $text.Add('Явно выключено: '+@($profile.Settings|Where-Object Kind -eq 'Disabled').Count)
 if(-not $profile.RecipeAvailable){$text.Add('Рецепт текущего редукса недоступен или принадлежит другой сборке. Его переключатели не считаются известными.')}
 if($previous){
  $diff=CompareReduxProfiles $previous $profile;SaveJson $diff (Join-Path $run 'redux-settings-diff.json')
  $text.Add('Предыдущий набор настроек: '+$previous.Name+' ['+$previous.ReduxId+']');$text.Add('')
  if(-not $previous.DraftAvailable){$text.Add('Для предыдущей сборки сохранён только рецепт. Её оформление и звук не считаются известными.')}
  foreach($row in $diff.Rows|Where-Object Status -ne 'Same'){
   if($row.Section -eq 'Customization' -and $row.Status -eq 'Unknown'){continue}
   $label=if($row.Section -eq 'Settings'){SettingLabel $row.Key}else{$row.Key}
   $prefix=if($row.Status -eq 'Unknown'){'Недостаточно данных'}else{'Изменено'}
   $text.Add($prefix+': '+$label+' | '+(SelectionValueLabel $row.Before)+' -> '+(SelectionValueLabel $row.After))
   if($row.AfterSourceSkipped){$text.Add('  Выбрано в рецепте, но пропущено установленным Miami.')}
  }
  if(-not @($diff.Rows|Where-Object Status -ne 'Same').Count){$text.Add('Изменений выбора не обнаружено.')}
 }else{$text.Add('Предыдущего профиля на этом компьютере ещё нет. Сравнение появится после следующей проверки или смены редукса.')}
 [IO.File]::WriteAllLines((Join-Path $run 'Сравнение редуксов.txt'),$text,[Text.UTF8Encoding]::new($true))
 if($previous -and $previous.Id -ne $profile.Id){SaveJson $previous $different}
 SaveJson $profile $last
 return $profile
}
