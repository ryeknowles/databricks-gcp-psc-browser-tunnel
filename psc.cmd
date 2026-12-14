@echo off
rem Windows: runs windows\psc.ps1 without changing the PowerShell execution policy.
rem   psc setup, psc, psc stop, psc status, psc check, psc shortcut, psc remove, psc help
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0windows\psc.ps1" %*
set PSC_RC=%ERRORLEVEL%
rem Double-clicked: keep the window open when something failed, so the message can be read.
if "%~1"=="" if not "%PSC_RC%"=="0" pause
exit /b %PSC_RC%
