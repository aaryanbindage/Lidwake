@echo off
rem Double-click to install LidWake for Windows (no admin needed).
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
if not "%LIDWAKE_UPDATE%"=="1" pause
