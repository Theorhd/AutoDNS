@echo off
chcp 65001 >nul
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall.ps1" %*
set EXIT_CODE=%ERRORLEVEL%
if "%~1"=="" pause
exit /b %EXIT_CODE%
