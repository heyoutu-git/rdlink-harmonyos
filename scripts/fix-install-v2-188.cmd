@echo off
chcp 936 >nul
REM v2: same goal as fix-install-188.cmd but robust:
REM  - probe the SOURCE dir first and report what is really there
REM  - copy the real exe (RustDesk.exe or rustdesk.exe) to RDLink.exe
REM  - verify by dir, not by silent error level
set "SRC=C:\Program Files\RustDesk"
set "DST=C:\Program Files\RDLink"
set "KEY=HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink"

echo === SRC dir listing ===
dir /b %SRC%
echo === end listing ===
echo.

set "SRCEXE="
if exist %SRC%\RustDesk.exe set "SRCEXE=RustDesk.exe"
if exist %SRC%\rustdesk.exe set "SRCEXE=rustdesk.exe"

if "%SRCEXE%"=="" (
  echo [ERROR] no exe found in %SRC%
  goto :end
)
echo found source exe: %SRCEXE%
echo.

if not exist "%DST%" mkdir "%DST%"
if errorlevel 1 echo [WARN] mkdir may have failed

echo --- xcopy whole dir ---
xcopy /Y /E /H /C /I /K /R "%SRC%\*" "%DST%\" 
echo xcopy errorlevel=%errorlevel%
echo.

echo --- copy exe to RDLink.exe ---
copy /Y "%SRC%\%SRCEXE%" "%DST%\RDLink.exe"
echo copy errorlevel=%errorlevel%
echo.

echo === DST dir listing ===
dir /b %DST%
echo === end listing ===
echo.

reg add %KEY% /f /v InstallLocation  /t REG_SZ /d "%DST%" >nul
reg add %KEY% /f /v DisplayName     /t REG_SZ /d "RDLink" >nul
reg add %KEY% /f /v DisplayIcon     /t REG_SZ /d "%DST%\RDLink.exe" >nul
reg add %KEY% /f /v DisplayVersion  /t REG_SZ /d "1.4.9" >nul
reg add %KEY% /f /v Version         /t REG_SZ /d "1.4.9" >nul
reg add %KEY% /f /v Publisher       /t REG_SZ /d "RDLink" >nul
reg add %KEY% /f /v BuildDate       /t REG_SZ /d "2026-12-31 00:00" >nul
reg add %KEY% /f /v UninstallString /t REG_SZ /d "\"%DST%\RDLink.exe\" --uninstall" >nul
reg add %KEY% /f /v WindowsInstaller /t REG_DWORD /d 0 >nul
echo [reg] written
reg query %KEY% /v InstallLocation
echo.
echo DONE - close and reopen the RDLink window (service NOT touched).
timeout /t 3 >nul
:end
