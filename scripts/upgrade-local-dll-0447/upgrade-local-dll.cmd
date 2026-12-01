@echo off
chcp 936 >nul
echo === RDLink agent dll upgrade (local, live dir = E:\RustDesk) ===
echo.

echo [1/6] backup old dll (md5 6701fbf8)...
copy /Y "E:\RustDesk\librustdesk.dll" "E:\RustDesk\librustdesk.dll.bak-6701fbf8"

echo [2/6] stop RustDesk service...
net stop RustDesk

echo [3/6] kill remaining rustdesk processes...
taskkill /F /IM rustdesk.exe 2>nul
timeout /t 2 /nobreak >nul

echo [4/6] copy new dll (md5 6bdf0cd0, 45901824 bytes, with 120ms prebuffer)...
copy /Y "%~dp0librustdesk.dll" "E:\RustDesk\librustdesk.dll"

echo [5/6] start service...
net start RustDesk

echo [6/6] start GUI...
start "" "E:\RustDesk\rustdesk.exe"

echo.
echo === verify new dll md5 (expect 6bdf0cd0...) ===
certutil -hashfile "E:\RustDesk\librustdesk.dll" MD5 | findstr /i "6bdf0cd0"
if errorlevel 1 (
  echo *** MD5 MISMATCH - upgrade failed, restoring backup ***
  net stop RustDesk
  copy /Y "E:\RustDesk\librustdesk.dll.bak-6701fbf8" "E:\RustDesk\librustdesk.dll"
  net start RustDesk
  echo backup restored.
) else (
  echo *** UPGRADE OK ***
)
echo.
echo Done. Now reconnect from phone and test mic.
pause
