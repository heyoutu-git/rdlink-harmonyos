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

set LOG=D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\scripts\upgrade-local-dll-0447\swap-keys-1007-result.txt
set NEW=D:\WorkBuddy\RemoteConnection\agent-keys-1007\librustdesk.dll

(
echo === swap-keys-1007 run at %date% %time% ===
echo.

echo [1/6] backup current dll
copy /Y "E:\RustDesk\librustdesk.dll" "E:\RustDesk\librustdesk.dll.bak-keys-1007"
echo.

echo [2/6] stop service and processes
net stop RustDesk
taskkill /F /IM rustdesk.exe 2>nul
timeout /t 2 /nobreak >nul
echo done
echo.

echo [3/6] copy new dll (win32msg key path build, 45913088 bytes)
copy /Y "%NEW%" "E:\RustDesk\librustdesk.dll"
echo.

echo [4/6] start service
net start RustDesk
echo.

echo [5/6] start GUI
start "" "E:\RustDesk\rustdesk.exe"
timeout /t 2 /nobreak >nul
echo.

echo [6/6] verify
certutil -hashfile "E:\RustDesk\librustdesk.dll" MD5 | findstr /v "certutil"
dir "E:\RustDesk\librustdesk.dll" | findstr "librustdesk"
echo.
echo === swap-keys-1007 done ===
) > "%LOG%" 2>&1
exit /b
