@echo off
setlocal
chcp 65001 >nul
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Engine\Bootstrap.ps1" %*
set "SYNC_EXIT=%ERRORLEVEL%"
if not "%SYNC_EXIT%"=="0" (
 echo.
 echo Операция не завершена. Причина указана выше.
 pause
 exit /b %SYNC_EXIT%
)
if not "%~1"=="" pause
exit /b %SYNC_EXIT%