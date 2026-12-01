@echo off
chcp 936 >nul
setlocal

rem ---- self elevate: if not admin, relaunch via UAC ----
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

set LOG=D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\scripts\upgrade-local-dll-0447\swap-interception-1007-result.txt
set NEW=D:\WorkBuddy\RemoteConnection\agent-interception-1007\librustdesk.dll
set ICEPT=D:\WorkBuddy\RemoteConnection\interception-probe\Interception\library\x64\interception.dll

(
echo === swap-interception-1007 run at %date% %time% ===
echo.
echo [1/7] verify staged files exist
if not exist "%NEW%" (
  echo ERROR: staged librustdesk.dll missing: %NEW%
  goto :done
)
if not exist "%ICEPT%" (
  echo ERROR: interception-x64.dll missing: %ICEPT%
  goto :done
)
dir "%NEW%" | findstr "librustdesk"
echo.
echo [2/7] backup current dll
copy /Y "E:\RustDesk\librustdesk.dll" "E:\RustDesk\librustdesk.dll.bak-preInterception"
echo.
echo [3/7] stop service and processes
net stop RustDesk
taskkill /F /IM rustdesk.exe 2>nul
timeout /t 2 /nobreak >nul
echo done
echo.
echo [4/7] copy new librustdesk.dll + interception-x64.dll
copy /Y "%NEW%" "E:\RustDesk\librustdesk.dll"
copy /Y "%ICEPT%" "E:\RustDesk\interception-x64.dll"
echo.
echo [5/7] start service
net start RustDesk
echo.
echo [6/7] start GUI
start "" "E:\RustDesk\rustdesk.exe"
timeout /t 2 /nobreak >nul
echo.
echo [7/7] verify
certutil -hashfile "E:\RustDesk\librustdesk.dll" MD5 | findstr /v "certutil"
certutil -hashfile "E:\RustDesk\interception-x64.dll" MD5 | findstr /v "certutil"
dir "E:\RustDesk\librustdesk.dll" "E:\RustDesk\interception-x64.dll" | findstr "librustdesk interception"
:done
echo.
echo === swap-interception-1007 done ===
) > "%LOG%" 2>&1
exit /b
