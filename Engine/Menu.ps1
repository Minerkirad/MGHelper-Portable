$ErrorActionPreference='Stop'
$engine=Join-Path $PSHOME 'pwsh.exe'
# Classic conhost pauses writes while QuickEdit selection is active. Prevent
# accidental mouse selection from suspending long archive builds.
if(-not [Console]::IsInputRedirected){try{
 if(-not ('MiamiRoConsoleMode' -as [type])){Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class MiamiRoConsoleMode {
 [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int id);
 [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr handle,out uint mode);
 [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr handle,uint mode);
 public static void DisableQuickEdit(){var h=GetStdHandle(-10);if(GetConsoleMode(h,out uint m))SetConsoleMode(h,(m|0x80u)&~0x40u);}
}
'@}
 [MiamiRoConsoleMode]::DisableQuickEdit()
}catch{}}
:menu while($true){
 Write-Host ''
 Write-Host 'MIAMI → РОССИЯ ОНЛАЙН' -ForegroundColor Cyan
 Write-Host '1. Установить / сменить редукс из Miami'

 Write-Host '2. Убрать редукс — вернуть чистую РО'
 Write-Host '3. Собрать и проверить без установки'
 Write-Host '0. Выход'
 $choice=Read-Host 'Пункт';$mode=$null
 switch($choice){
  '0' {return}
  '1' {$mode='Apply'}

  '2' {$mode='Originals'}
  '3' {$mode='Prepare'}
  default {if([Console]::IsInputRedirected -and [string]::IsNullOrWhiteSpace($choice)){return};Write-Host 'Выбери пункт из меню.' -ForegroundColor Yellow;continue menu}
 }
 & $engine -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Sync.ps1') -Mode $mode
 $result=$LASTEXITCODE
 if($result -ne 0){Write-Host 'Операция не подтверждена. Причина выше, отчёт сохранён в Data\Runs.' -ForegroundColor Yellow}
 $null=Read-Host 'Enter — меню'
}
