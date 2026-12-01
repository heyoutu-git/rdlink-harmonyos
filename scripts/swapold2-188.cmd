@echo off
chcp 936 >nul
echo ===STEP1_KILL_ALL===
taskkill /F /IM rustdesk.exe
taskkill /F /IM RDLink.exe
echo ===STEP2_STOP===
sc stop RustDesk
ping -n 3 127.0.0.1 >nul
echo ===STEP3_LIST_PROC===
tasklist | findstr /i "rustdesk RDLink"
echo ===STEP4_SWAP_A===
copy /y C:\Users\ge\oldlib\librustdesk.old.dll "C:\Program Files\RustDesk\librustdesk.dll"
ping -n 2 127.0.0.1 >nul
echo ===STEP5_SWAP_B===
copy /y C:\Users\ge\oldlib\librustdesk.old.dll "C:\Program Files\RDLink\librustdesk.dll"
ping -n 2 127.0.0.1 >nul
echo ===STEP6_RETRY_B===
copy /y C:\Users\ge\oldlib\librustdesk.old.dll "C:\Program Files\RDLink\librustdesk.dll"
echo ===STEP7_SIZES===
for %%f in ("C:\Program Files\RustDesk\librustdesk.dll") do echo RD %%~zf
for %%f in ("C:\Program Files\RDLink\librustdesk.dll") do echo DST %%~zf
echo ===STEP8_START===
sc start RustDesk
ping -n 8 127.0.0.1 >nul
echo ===SVC_STATE===
sc query RustDesk | find "STATE"
echo ===PROC===
tasklist | findstr /i "rustdesk RDLink"
echo ===STEP9_LOG===
dir /b /od C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_r*.log
