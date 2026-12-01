@echo off
chcp 936 >nul
setlocal

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

set LOG=D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\scripts\upgrade-local-dll-0447\diag-swap-result.txt
set LIVE=E:\RustDesk\librustdesk.dll
set BAKNEW=E:\RustDesk\librustdesk.dll.bak-before-diag
set DIAG=E:\dev-tools\src\rustdesk\target\x86_64-pc-windows-gnu\release\librustdesk.dll

echo === diag swap run at %date% %time% === > "%LOG%"

echo [1/5] stop service and processes >> "%LOG%"
net stop RustDesk >> "%LOG%" 2>&1
taskkill /F /IM rustdesk.exe >> "%LOG%" 2>&1
timeout /t 2 /nobreak >nul

echo [2/5] backup current dll + ensure diag dir >> "%LOG%"
if not exist "%BAKNEW%" copy /Y "%LIVE%" "%BAKNEW%" >> "%LOG%" 2>&1
if not exist "C:\ProgramData\rdlink" mkdir "C:\ProgramData\rdlink" >> "%LOG%" 2>&1

echo [3/5] copy diag dll >> "%LOG%"
copy /Y "%DIAG%" "%LIVE%" >> "%LOG%" 2>&1
if errorlevel 1 (
  echo COPY FAILED, abort. >> "%LOG%"
  goto FIN
)

echo [4/5] start service and GUI >> "%LOG%"
net start RustDesk >> "%LOG%" 2>&1
start "" "E:\RustDesk\rustdesk.exe"

echo [5/5] verify >> "%LOG%"
for %%F in ("%LIVE%") do echo live dll size now: %%~zF >> "%LOG%"
certutil -hashfile "%LIVE%" MD5 >> "%LOG%" 2>&1

:FIN
echo === diag swap finished %date% %time% === >> "%LOG%"
endlocal
echo.
echo === diag swap finished, result written to diag-swap-result.txt ===
pause
exit /b
