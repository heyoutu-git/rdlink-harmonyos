@echo off
chcp 936 >nul
echo ===STEP1_KILL===
taskkill /F /IM rustdesk.exe 2>nul
taskkill /F /IM RDLink.exe 2>nul
echo ===STEP2_STOP===
sc stop RustDesk
ping -n 3 127.0.0.1 >nul
echo ===STEP3_MIGRATE===
sc config RustDesk binPath= "\"C:\Program Files\RDLink\RDLink.exe\" --service"
echo ===STEP4_VERIFY_CFG===
sc qc RustDesk | findstr /i "BINARY_PATH_NAME"
echo ===STEP5_START===
sc start RustDesk
ping -n 6 127.0.0.1 >nul
echo ===STEP6_STATE===
sc query RustDesk | find "STATE"
echo ===STEP7_PROC===
tasklist | findstr /i "rustdesk RDLink"
echo ===STEP8_DIR_CHECK===
for %%f in ("C:\Program Files\RDLink\RDLink.exe") do echo EXE %%~zf
for %%f in ("C:\Program Files\RDLink\librustdesk.dll") do echo DLL %%~zf
