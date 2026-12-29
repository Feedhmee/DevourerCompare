@echo off
title Devourer Compare automatic update
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0AutoUpdate.ps1"
echo.
pause
