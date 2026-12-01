@echo off
chcp 936 >nul
set LOGDIR=C:\Users\ge\AppData\Roaming\RDLink\log
echo ===ALL_FILES===
dir /b /od "%LOGDIR%\RDLink_r*.log"
echo ===LATEST===
for /f "delims=" %%a in ('dir /b /od "%LOGDIR%\RDLink_r2026-*.log"') do set LATEST=%%a
echo FILE: %LATEST%
type "%LOGDIR%\%LATEST%"
