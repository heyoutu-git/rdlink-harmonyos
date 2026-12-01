@echo off
chcp 936 >nul
REM Remote (188) variant of fix-install-status.cmd.
REM Source dir is hard-coded to C:\Program Files\RustDesk (0.4.40 agent build),
REM destination (the one is_installed() checks) is C:\Program Files\RDLink
REM where the registry Uninstall\RDLink\InstallLocation already points to.
set "SRC=C:\Program Files\RustDesk"
set "DST=C:\Program Files\RDLink"
set "KEY=HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink"

echo SRC=%SRC%
echo DST=%DST%
echo.

if not exist "%SRC%\rustdesk.exe" (
  echo [ERROR] source rustdesk.exe not found
  goto :end
)

if not exist "%DST%" mkdir "%DST%"

REM --- 1) sync whole dir ---
xcopy /Y /E /H /C /I /K /R "%SRC%\*" "%DST%\" >nul 2>&1
echo [1] xcopy done

REM --- 2) the critical copy: rustdesk.exe -> RDLink.exe ---
if exist "%DST%\rustdesk.exe" copy /Y "%DST%\rustdesk.exe" "%DST%\RDLink.exe" >nul
if not exist "%DST%\RDLink.exe" (
  echo [ERROR] RDLink.exe not created
  goto :end
)
echo [2] RDLink.exe ok

REM --- 3) registry ---
reg add "%KEY%" /f /v InstallLocation  /t REG_SZ /d "%DST%" >nul
reg add "%KEY%" /f /v DisplayName     /t REG_SZ /d "RDLink" >nul
reg add "%KEY%" /f /v DisplayIcon     /t REG_SZ /d "%DST%\RDLink.exe" >nul
reg add "%KEY%" /f /v DisplayVersion  /t REG_SZ /d "1.4.9" >nul
reg add "%KEY%" /f /v Version         /t REG_SZ /d "1.4.9" >nul
reg add "%KEY%" /f /v Publisher       /t REG_SZ /d "RDLink" >nul
reg add "%KEY%" /f /v BuildDate       /t REG_SZ /d "2026-12-31 00:00" >nul
reg add "%KEY%" /f /v UninstallString /t REG_SZ /d "\"%DST%\RDLink.exe\" --uninstall" >nul
reg add "%KEY%" /f /v WindowsInstaller /t REG_DWORD /d 0 >nul
echo [3] registry done

reg query "%KEY%" /v InstallLocation
reg query "%DST%\RDLink.exe"
echo DONE - close and reopen the RDLink window.
timeout /t 3 >nul
:end
