@echo off
setlocal EnableDelayedExpansion
title VOD Stream Launcher
set "StartVid="
set /p "StartVid=Start with which video (partial name, or press Enter for first): "

if "!StartVid!"=="" (
    start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0stream_vods.ps1" -StartHidden
) else (
    set "StartVid=!StartVid:"=!"
    start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0stream_vods.ps1" -StartHidden -StartVideo "!StartVid!"
)
endlocal
