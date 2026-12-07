function SettingLabel([string]$key){
 $labels=@{
 'fx.weaponfx.impacts_off'='Без эффектов попадания по материалам';'fx.decals.blood_mist_off'='Без кровавого тумана';'fx.decals.cutscene'='Следы в катсценах: настройка Miami'
 'veg.no_weeds'='Убрать сорняки и мелкие кусты';'veg.no_potted'='Убрать растения в кадках и папоротники';'veg.no_proc_props'='Убрать процедурный мусор на земле';'opt.no_procobj'='Убрать мелкие кусты, камни и брёвна';'opt.no_rubbish'='Убрать мусорные кучи и навесы';'opt.no_small_props'='Убрать мелкие предметы';'opt.no_distant_cars'='Убрать дальние машины';'opt.interior_clutter'='Убрать товары в магазинах и барах';'opt.grass_lod'='Трава и её тени только рядом';'opt.fragment_distance'='Дальность обломков';'opt.terrain_tessellation'='Тесселяция земли';'ui.compress_textures'='Сжать текстуры меню и сайтов';'brand.pickups'='Аптечка и витрины ювелирки в HD';'fx.opt.weapon_icons_small'='Меньше иконки оружия';'tex.no_car_shadow_blob'='Без тёмного пятна под машинами';'tex.no_torch'='Без луча фонарика'
 'fx.core.shells_off'='Без гильз у всего оружия';'fx.weap.no_shells'='Без гильз';'fx.core.muzzle_off'='Без огня у ствола';'fx.weap.no_flash'='Без вспышки выстрела';'fx.weap.no_flash_light'='Без света вспышки';'fx.weap.no_muzzle_smoke'='Без дыма из ствола';'fx.weap.dlc_muzzle_off'='Без вспышек и гильз у нового оружия';'fx.weap.projectile_trails_off'='Без следа ракет';'fx.core.impacts_off'='Без искр и пыли от пуль';'fx.core.water_off'='Без брызг воды';'fx.core.lens_off'='Без капель и грязи на экране';'fx.entity.destruction_off'='Без эффектов разрушения';'fx.entity.ambient_off'='Без фоновых эффектов мира';'fx.wheel.no_skidmarks'='Без следов шин';'fx.liquidfx.splash_off'='Без брызг луж и грязи';'fx.firefx.burn_marks_off'='Без гари от огня';'fx.procedural_off'='Без пыли и мусора по ветру';'fx.ped.vfx_off'='Без следов и брызг от людей';'fx.interior.smoke_off'='Без дыма и пыли в интерьерах';'fx.fogvolumes_off'='Без тумана в туннелях и помещениях';'fx.region.debris_off'='Лёгкие обломки и мусор';'fx.core.models_light'='Лёгкий фон мира'
 'visual.puddles'='Лужи';'visual.no_cam_blur'='Без размытия камеры';'visual.particle_shadows'='Тени от частиц';'visual.distant_lights'='Высота дальних огней машин';'visual.emissive_night'='Ночное свечение окон и вывесок';'visual.no_lens_artefacts'='Без бликов объектива';'weather.no_wind'='Без ветра';'weather.no_precip_fx'='Без капель, тумана и пыльцы у земли';'foliage_wind.calm_trees'='Деревья почти не качаются'
 }
 $labels['fx.core.world_off']='Без фоновых частиц мира';$labels['fx.core.blood_off']='Меньше крови в эффектах';$labels['visual.car_inner_lights']='Приборка, неон, номер, такси';$labels['visual.damage_overlay']='Красные следы урона по краям экрана';$labels['tex.puddles']='Лужи: рисунок и рябь'
 if($labels.ContainsKey($key)){return $labels[$key]};return $key
}
function WriteSourceCoverageSummary($coverage,$run){
 $gaps=@($coverage|Where-Object {-not $_.Planned -and $_.Reason -notin @('IgnoredMajesticOnly','IgnoredArmorSkin') -and $_.Path -ne 'content.xml'})
 $lines=[Collections.Generic.List[string]]::new()
 $lines.Add('ИСХОДНЫЕ РЕСУРСЫ БЕЗ ПОДТВЕРЖДЁННОГО ПОЛНОГО ПЕРЕНОСА')
 $lines.Add('Эти изменения требуют отдельной проверки. Установка остальных частей не подтверждает их работу.')
 foreach($gap in $gaps){$lines.Add($gap.Path+' — '+$gap.SourceStatus+'; '+$gap.Reason)}
 if(-not $gaps.Count){$lines.Add('Не обнаружены. Это проверка плана переноса, а не работы в игре.')}
 [IO.File]::WriteAllLines((Join-Path $run 'Неподтверждённые ресурсы.txt'),$lines,[Text.UTF8Encoding]::new($true))
 if($gaps.Count){Write-Host ("Исходных ресурсов без подтверждённого полного переноса: $($gaps.Count). Смотри Неподтверждённые ресурсы.txt и source-coverage.json.") -ForegroundColor Yellow}
 return $gaps.Count
}
function WriteSelectionSummary($coverage,$selections,$run){
 $rows=@($coverage|Where-Object {$_.Setting -ne 'armor.source' -and $_.Status -ne 'SkippedByUserRequest'});$particles=@($rows|Where-Object Status -eq 'ParticleRulesVerifiedRuntimeUnverified');$files=@($rows|Where-Object Status -eq 'FilesPreparedRuntimeUnverified');$gaps=@($rows|Where-Object Status -notin @('ParticleRulesVerifiedRuntimeUnverified','FilesPreparedRuntimeUnverified'))
 Write-Host ('Выбранных настроек: '+$rows.Count+'. Правила частиц проверены: '+$particles.Count+'. Файлы подготовлены: '+$files.Count+'. Требуют внимания: '+$gaps.Count+'.') -ForegroundColor Cyan
 foreach($gap in $gaps){$reason=if($gap.Status -eq 'SkippedByMiamiSource'){'пропущено самим Miami'}else{'нужна адаптация под РО'};Write-Host ('  • '+(SettingLabel $gap.Setting)+' — '+$reason) -ForegroundColor Yellow}
 $text=[Collections.Generic.List[string]]::new();$text.Add('ПРОВЕРКА ТЕКУЩЕЙ СБОРКИ');$text.Add('Проверка файлов и правил не подтверждает отображение в игре.');$text.Add('')
 foreach($row in $rows){$status=switch($row.Status){ParticleRulesVerifiedRuntimeUnverified{'правила отключения проверены; нужна проверка в игре'} FilesPreparedRuntimeUnverified{'связанные файлы подготовлены; действие настройки ещё не подтверждено'} SkippedByMiamiSource{'ПРОПУЩЕНО самим Miami'} default{'НЕ ПЕРЕНЕСЕНО: требуется адаптация под РО'}};$text.Add((SettingLabel $row.Setting)+' — '+$status)}
 $text.Add('');$text.Add('Дополнительные компоненты:');$titles=@{'Minimap position'='Положение миникарты';'Minimap appearance'='Оформление миникарты и полосок';'Crosshair'='Прицел';'Tracers'='Трассеры';'Blood'='Кровь';'Hitsound / CRUCIFIX'='Колокольчик';'Weapon sound pack'='Звуки оружия';'Car logos'='Логотипы машин';'Fast join'='Быстрый вход'};foreach($s in $selections|Where-Object Selected){$label=if($titles.ContainsKey($s.Component)){$titles[$s.Component]}else{$s.Component};$description=switch($s.Status){FilesPreparedRuntimeUnverified{'файлы подготовлены, нужна проверка в игре'} ParticleRulesVerifiedRuntimeUnverified{'правила проверены, нужна проверка в игре'} default{'НЕ ПОДТВЕРЖДЕНО: смотри current-selection.json'}};$text.Add($label+' — '+$description)}
 [IO.File]::WriteAllLines((Join-Path $run 'Проверка настроек.txt'),$text,[Text.UTF8Encoding]::new($true))
 $checklist=[Collections.Generic.List[string]]::new()
 $checklist.Add('ЧЕК-ЛИСТ ТЕКУЩЕГО РЕДУКСА')
 $checklist.Add('Только выбранные компоненты и включённые настройки Miami.')
 $checklist.Add('Отметки: + работает, - не работает, ? не проверено.')
 $checklist.Add('Статус переноса каждого пункта — в Проверка настроек.txt.')
 $checklist.Add('')
 $number=0
 foreach($item in @($rows|ForEach-Object {SettingLabel $_.Setting})+@($selections|Where-Object Selected|ForEach-Object {if($titles.ContainsKey($_.Component)){$titles[$_.Component]}else{$_.Component}})){
  $number++;$checklist.Add("$number. [ ] $item")
 }
 [IO.File]::WriteAllLines((Join-Path $run 'Чек-лист текущего редукса.txt'),$checklist,[Text.UTF8Encoding]::new($true))
}
