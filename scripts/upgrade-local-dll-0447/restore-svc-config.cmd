@echo off
chcp 936 >nul
echo === Restore RustDesk service (SYSTEM) config from user config ===
echo.

echo [1/4] stop service and processes...
net stop RustDesk
taskkill /F /IM rustdesk.exe 2>nul
timeout /t 2 /nobreak >nul

set DST=C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk\config
echo [2/4] ensure dir: %DST%
if not exist "%DST%" mkdir "%DST%"

echo [3/4] copy config files (RustDesk.toml has permanent password)...
xcopy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk.toml" "%DST%\"^
 && echo   RustDesk.toml OK
xcopy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk2.toml" "%DST%\"^
 && echo   RustDesk2.toml OK
xcopy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk_local.toml" "%DST%\"^
 && echo   RustDesk_local.toml OK
xcopy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk_hwcodec.toml" "%DST%\"^
 && echo   RustDesk_hwcodec.toml OK

echo [4/4] start service and GUI...
net start RustDesk
start "" "E:\RustDesk\rustdesk.exe"

echo.
echo === files in service config dir now ===
dir /b "%DST%"
echo.
echo Done. Wait ~15s then reconnect from phone (permanent password works again).
pause
