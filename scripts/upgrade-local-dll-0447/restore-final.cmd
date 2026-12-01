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

set LOG=D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\scripts\upgrade-local-dll-0447\restore-final-result.txt
set USR=C:\Users\ABC\AppData\Roaming\RDLink\config
set SVC=C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\config
set SRC=C:\Users\ABC\AppData\Roaming\RustDesk\config

(
echo === restore-final run at %date% %time% ===
echo.

echo [1/6] stop service and processes
net stop RustDesk
taskkill /F /IM rustdesk.exe 2>nul
timeout /t 2 /nobreak >nul
echo done
echo.

echo [2/6] ensure dirs
if not exist "%USR%" mkdir "%USR%"
if not exist "%SVC%" mkdir "%SVC%"
if exist "%SVC%" echo   SVC dir OK
if exist "%USR%" echo   USR dir OK
echo.

echo [3/6] copy identity files to USR (renamed RDLink*)
copy /Y "%SRC%\RustDesk.toml" "%USR%\RDLink.toml" && echo   RDLink.toml OK || echo   RDLink.toml FAIL
copy /Y "%SRC%\RustDesk2.toml" "%USR%\RDLink2.toml" && echo   RDLink2.toml OK || echo   RDLink2.toml FAIL
copy /Y "%SRC%\RustDesk_local.toml" "%USR%\RDLink_local.toml" && echo   local OK
copy /Y "%SRC%\RustDesk_hwcodec.toml" "%USR%\RDLink_hwcodec.toml" && echo   hwcodec OK
echo.

echo [4/6] copy identity files to SVC (renamed RDLink*)
copy /Y "%SRC%\RustDesk.toml" "%SVC%\RDLink.toml" && echo   RDLink.toml OK || echo   RDLink.toml FAIL
copy /Y "%SRC%\RustDesk2.toml" "%SVC%\RDLink2.toml" && echo   RDLink2.toml OK || echo   RDLink2.toml FAIL
copy /Y "%SRC%\RustDesk_local.toml" "%SVC%\RDLink_local.toml" && echo   local OK
copy /Y "%SRC%\RustDesk_hwcodec.toml" "%SVC%\RDLink_hwcodec.toml" && echo   hwcodec OK
echo.

echo [5/6] start service and GUI
net start RustDesk
start "" "E:\RustDesk\rustdesk.exe"
echo done
echo.

echo [6/6] verify: first 3 lines of SVC RDLink.toml (password must NOT be empty)
type "%SVC%\RDLink.toml" 2>nul | findstr /N "^" | findstr "^[1-3]:"
echo.
echo --- dir listing SVC ---
dir /b "%SVC%" 2>nul
echo.
echo --- dir listing USR ---
dir /b "%USR%" 2>nul
echo.
echo === restore-final finished %date% %time% ===
) > "%LOG%" 2>&1

endlocal
exit /b
