@echo off
chcp 936 >nul
set BASE=C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk
echo ===LOGS===
dir /b /s /od "%BASE%\log\*.log" 2>nul
echo ===REJECTED_ANY===
findstr /s /c:"Rejected" "%BASE%\log\*.log" 2>nul
echo ===MISMATCH_ANY===
findstr /s /c:"executable mismatch" "%BASE%\log\*.log" 2>nul
echo ===LATEST_TAIL===
for /f "delims=" %%a in ('dir /b /s /od "%BASE%\log\*.log" 2^>nul') do set LATEST=%%a
echo FILE: %LATEST%
type "%LATEST%" 2>nul
