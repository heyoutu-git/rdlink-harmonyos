@echo off
chcp 936 >nul
echo ===SYS_LOG_DIR===
dir /b "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log" 2>nul
echo ===SYS_INSTALL_LOG===
dir /b "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log\install" 2>nul
echo ===REJECTED===
findstr /s /c:"Rejected" /c:"executable mismatch" "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log\*.log" 2>nul
echo ===SYS_CURRENT_TAIL===
for /f %%a in ('dir /b /od "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log\*.log" 2^>nul') do set LATEST=%%a
type "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log\%LATEST%" 2>nul
