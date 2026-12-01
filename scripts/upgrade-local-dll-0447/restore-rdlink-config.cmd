@echo off
chcp 936 >nul
echo === Migrate RustDesk config identity to RDLink config (dll 6bdf0cd0 reads RDLink dir) ===
echo.

echo [1/5] stop service and processes...
net stop RustDesk
taskkill /F /IM rustdesk.exe 2>nul
timeout /t 2 /nobreak >nul

echo [2/5] user-side: C:\Users\ABC\AppData\Roaming\RDLink\config
set USR=C:\Users\ABC\AppData\Roaming\RDLink\config
if not exist "%USR%" mkdir "%USR%"
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk.toml" "%USR%\RDLink.toml"^
 && echo   RDLink.toml (identity+password) OK
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk2.toml" "%USR%\RDLink2.toml"^
 && echo   RDLink2.toml (servers+key) OK
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk_local.toml" "%USR%\RDLink_local.toml"^
 && echo   RDLink_local.toml OK
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk_hwcodec.toml" "%USR%\RDLink_hwcodec.toml"^
 && echo   RDLink_hwcodec.toml OK

echo [3/5] service-side (SYSTEM): systemprofile\AppData\Roaming\RDLink\config
set SVC=C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\config
if not exist "%SVC%" mkdir "%SVC%"
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk.toml" "%SVC%\RDLink.toml"^
 && echo   RDLink.toml OK
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk2.toml" "%SVC%\RDLink2.toml"^
 && echo   RDLink2.toml OK
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk_local.toml" "%SVC%\RDLink_local.toml"^
 && echo   RDLink_local.toml OK
copy /Y "C:\Users\ABC\AppData\Roaming\RustDesk\config\RustDesk_hwcodec.toml" "%SVC%\RDLink_hwcodec.toml"^
 && echo   RDLink_hwcodec.toml OK

echo [4/5] start service and GUI...
net start RustDesk
start "" "E:\RustDesk\rustdesk.exe"

echo [5/5] verify service-side files:
dir /b "%SVC%"
echo.
echo Done. Check GUI: permanent password back, server fields filled.
echo Then reconnect from phone (ID 306503597, permanent password).
pause
