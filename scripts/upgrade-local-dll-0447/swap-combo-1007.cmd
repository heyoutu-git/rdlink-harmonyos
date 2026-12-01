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

set LOG=D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\scripts\upgrade-local-dll-0447\swap-combo-1007-result.txt
set NEW=D:\WorkBuddy\RemoteConnection\agent-combo-1007\librustdesk.dll

(
echo === swap-combo-1007 run at %date% %time% ===
echo.

echo [1/7] backup current dll
copy /Y "E:\RustDesk\librustdesk.dll" "E:\RustDesk\librustdesk.dll.bak-combo-1007"
echo.

echo [2/7] stop service and processes
net stop RustDesk
taskkill /F /IM rustdesk.exe 2>nul
timeout /t 2 /nobreak >nul
echo done
echo.

echo [3/7] copy new dll (combo-msg build)
copy /Y "%NEW%" "E:\RustDesk\librustdesk.dll"
echo.

echo [4/7] enable combo-msg flag file
if not exist "C:\ProgramData\rdlink" mkdir "C:\ProgramData\rdlink"
type nul > "C:\ProgramData\rdlink\combo-msg.on"
dir "C:\ProgramData\rdlink\combo-msg.on" | findstr "combo-msg"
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
dir "E:\RustDesk\librustdesk.dll" | findstr "librustdesk"
echo.
echo === swap-combo-1007 done ===
) > "%LOG%" 2>&1
exit /b
