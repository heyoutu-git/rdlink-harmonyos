@echo off
chcp 936 >nul
set "SVC=C:\Program Files\RustDesk"
set "DST=C:\Program Files\RDLink"
set "PKG=C:\Users\ge\rdlink-pkg"

echo === J: write-permission test on DST ===
copy /Y "%PKG%\meta.toml" "%DST%\_wtest.toml" 2>&1
echo copytest errorlevel=%errorlevel%
if exist "%DST%\_wtest.toml" (echo WRITE_OK) else (echo WRITE_FAIL)
del /Q "%DST%\_wtest.toml" >nul 2>&1
echo.

echo === K: xcopy SVC -> DST ===
xcopy /Y /E /H /C /I /K /R "%SVC%\*" "%DST%\" 2>&1
echo xcopy_dst errorlevel=%errorlevel%
echo.

echo === L: RDLink.exe creation ===
if exist "%DST%\RDLink.exe" del /Q "%DST%\RDLink.exe"
copy /Y "%SVC%\rustdesk.exe" "%DST%\RDLink.exe" 2>&1
echo copy_rdlink errorlevel=%errorlevel%
echo.

echo === M: recheck ===
if exist "%DST%\RDLink.exe" (echo DST_RDLINK_YES) else (echo DST_RDLINK_NO)
if exist "%DST%\librustdesk.dll" (echo DST_DLL_YES) else (echo DST_DLL_NO)
dir /b /a-d "%DST%" 2>&1
echo === end M ===

reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink /f /v InstallLocation /t REG_SZ /d "%DST%" >nul
reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink /f /v BuildDate /t REG_SZ /d "2026-12-31 00:00" >nul
reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink /f /v DisplayIcon /t REG_SZ /d "%DST%\RDLink.exe" >nul
echo REG_DONE
echo FINALIZE_DONE
