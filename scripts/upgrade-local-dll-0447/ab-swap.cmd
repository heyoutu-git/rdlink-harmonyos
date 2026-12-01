@echo off
chcp 936 >nul
setlocal

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

set LOG=D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\scripts\upgrade-local-dll-0447\ab-swap-result.txt
set LIVE=E:\RustDesk\librustdesk.dll
set OLD=E:\RustDesk\librustdesk.dll.bak-6701fbf8
set NEW=D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\scripts\upgrade-local-dll-0447\librustdesk.dll
set CUR=UNKNOWN

echo === AB swap run at %date% %time% === > "%LOG%"
for %%F in ("%LIVE%") do echo live dll size: %%~zF >> "%LOG%"
for %%F in ("%LIVE%") do if %%~zF==45901824 set CUR=NEW
for %%F in ("%LIVE%") do if %%~zF==36167024 set CUR=OLD
echo current is: %CUR% >> "%LOG%"

if "%CUR%"=="NEW" goto SWAPOLD
if "%CUR%"=="OLD" goto SWAPNEW
echo cannot detect dll size, abort. >> "%LOG%"
goto FIN

:SWAPOLD
echo [A-test] switching to OLD dll (6701fbf8, no priming)... >> "%LOG%"
net stop RustDesk >> "%LOG%" 2>&1
taskkill /F /IM rustdesk.exe >> "%LOG%" 2>&1
timeout /t 2 /nobreak >nul
copy /Y "%OLD%" "%LIVE%" >> "%LOG%" 2>&1
net start RustDesk >> "%LOG%" 2>&1
start "" "E:\RustDesk\rustdesk.exe"
echo now running OLD dll. >> "%LOG%"
goto SIZECHECK

:SWAPNEW
echo [B-test] switching to NEW dll (6bdf0cd0, with priming)... >> "%LOG%"
net stop RustDesk >> "%LOG%" 2>&1
taskkill /F /IM rustdesk.exe >> "%LOG%" 2>&1
timeout /t 2 /nobreak >nul
copy /Y "%NEW%" "%LIVE%" >> "%LOG%" 2>&1
net start RustDesk >> "%LOG%" 2>&1
start "" "E:\RustDesk\rustdesk.exe"
echo now running NEW dll. >> "%LOG%"
goto SIZECHECK

:SIZECHECK
for %%F in ("%LIVE%") do echo live dll size now: %%~zF >> "%LOG%"

:FIN
echo === AB swap finished %date% %time% === >> "%LOG%"
endlocal
echo.
echo === AB swap finished, result written to ab-swap-result.txt ===
pause
exit /b
