@echo off
chcp 936 >nul
echo === files ===
dir /b /a-d "C:\Program Files\RDLink\RDLink.exe" 2>&1
dir /b /a-d "C:\Program Files\RustDesk\librustdesk.dll" 2>&1
echo.
echo === sizes ===
for %%F in ("C:\Program Files\RDLink\RDLink.exe") do echo DST_RDLINK_SIZE=%%~zF
for %%F in ("C:\Program Files\RustDesk\librustdesk.dll") do echo SVC_DLL_SIZE=%%~zF
for %%F in ("C:\Program Files\RDLink\librustdesk.dll") do echo DST_DLL_SIZE=%%~zF
echo.
echo === service ===
sc query RustDesk | findstr /i "STATE"
echo.
echo === registry ===
reg query HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink /v InstallLocation
reg query HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink /v BuildDate
reg query HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink /v DisplayIcon
echo.
echo === processes ===
tasklist /fi "imagename eq rustdesk.exe" /fo list
echo VERIFY_DONE
