@echo off
setlocal
set OUT=C:\server\cleanboot-recon.txt
> %OUT% echo === AUTOLOGON ===
reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v AutoAdminLogon >> %OUT% 2>nul
reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultUserName >> %OUT% 2>nul
>> %OUT% echo.
>> %OUT% echo === SERVICES (path not under Windows dir) ===
for /f "tokens=2 delims=:" %%a in ('sc query state^= all ^| findstr /b /c:"SERVICE_NAME"') do call :one %%a
>> %OUT% echo.
>> %OUT% echo === RUN KEYS ===
reg query "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" >> %OUT% 2>nul
reg query "HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run" >> %OUT% 2>nul
reg query "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" >> %OUT% 2>nul
>> %OUT% echo.
>> %OUT% echo === NSSM SERVICES CHECK ===
sc query RDLinkConsole >> %OUT% 2>nul | findstr /c:"STATE"
sc query hbbs >> %OUT% 2>nul | findstr /c:"STATE"
sc query hbbr >> %OUT% 2>nul | findstr /c:"STATE"
endlocal
goto :eof

:one
set SVC=%1
set ST=
set BP=
for /f "tokens=3" %%t in ('sc qc %SVC% 2^>nul ^| findstr /c:"START_TYPE"') do set ST=%%t
for /f "tokens=2* delims=: " %%p in ('sc qc %SVC% 2^>nul ^| findstr /c:"BINARY_PATH_NAME"') do set BP=%%q
if "%BP%"=="" goto :eof
echo %BP% | find /i "\Windows\" >nul
if not errorlevel 1 goto :eof
echo %SVC% ^| ST=%ST% ^| %BP% >> C:\server\cleanboot-recon.txt
goto :eof
