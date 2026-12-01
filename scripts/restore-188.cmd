@echo off
chcp 936 >nul
REM Restore 188 controlled-agent files after C:\Program Files\RustDesk was emptied.
REM pkg dir = rdlink-pkg (official/fork 1.4.9Ì××° uploaded from E:\RustDesk)
REM new dll = agent0440\librustdesk.dll (0.4.40 GNU build, md5 23f7fbd6)
set "SVC=C:\Program Files\RustDesk"
set "DST=C:\Program Files\RDLink"
set "PKG=C:\Users\ge\rdlink-pkg"
set "NEW=C:\Users\ge\agent0440\librustdesk.dll"
set "KEY=HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink"

echo === step 0: probe env ===
if not exist "%PKG%" echo [ERROR] PKG missing
if not exist "%NEW%" echo [ERROR] NEW dll missing
if not exist "%SVC%" echo [WARN] SVC dir missing
echo.

echo === step 1: stop service + kill processes ===
taskkill /F /IM rustdesk.exe >nul 2>&1
echo taskkill errorlevel=%errorlevel%
sc stop RustDesk >nul 2>&1
echo scstop errorlevel=%errorlevel%
timeout /t 2 >nul
echo.

echo === step 2: refill service dir ===
if not exist "%SVC%" mkdir "%SVC%"
xcopy /Y /E /H /C /I /K /R "%PKG%\*" "%SVC%\" 
echo xcopy svc errorlevel=%errorlevel%
echo.

echo === step 3: install new 0.4.40 dll ===
copy /Y "%NEW%" "%SVC%\librustdesk.dll"
echo copy dll errorlevel=%errorlevel%
echo.

echo === step 4: build RDLink install dir (what is_installed checks) ===
if not exist "%DST%" mkdir "%DST%"
xcopy /Y /E /H /C /I /K /R "%SVC%\*" "%DST%\" 
echo xcopy dst errorlevel=%errorlevel%
del /Q "%DST%\RDLink.exe" >nul 2>&1
copy /Y "%SVC%\rustdesk.exe" "%DST%\RDLink.exe"
echo copy RDLink.exe errorlevel=%errorlevel%
echo.

echo === step 5: registry ===
reg add %KEY% /f /v InstallLocation  /t REG_SZ /d "%DST%" >nul
reg add %KEY% /f /v DisplayName     /t REG_SZ /d "RDLink" >nul
reg add %KEY% /f /v DisplayIcon     /t REG_SZ /d "%DST%\RDLink.exe" >nul
reg add %KEY% /f /v DisplayVersion  /t REG_SZ /d "1.4.9" >nul
reg add %KEY% /f /v Version         /t REG_SZ /d "1.4.9" >nul
reg add %KEY% /f /v Publisher       /t REG_SZ /d "RDLink" >nul
reg add %KEY% /f /v BuildDate       /t REG_SZ /d "2026-12-31 00:00" >nul
reg add %KEY% /f /v UninstallString /t REG_SZ /d "\"%DST%\RDLink.exe\" --uninstall" >nul
reg add %KEY% /f /v WindowsInstaller /t REG_DWORD /d 0 >nul
echo reg written
echo.

echo === step 6: start service ===
sc start RustDesk >nul 2>&1
echo scstart errorlevel=%errorlevel%
timeout /t 2 >nul
sc query RustDesk | findstr /i STATE
echo.

echo === step 7: verify ===
dir /b %DST%\RDLink.exe
dir /b %SVC%\librustdesk.dll
reg query %KEY% /v InstallLocation
reg query %KEY% /v BuildDate
echo.
echo RESTORE_DONE
timeout /t 3 >nul
