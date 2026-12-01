@echo off
chcp 936 >nul
echo ===STEP1_KILL_ALL===
taskkill /F /IM rustdesk.exe 2>nul
taskkill /F /IM RDLink.exe 2>nul
ping -n 2 127.0.0.1 >nul
echo ===STEP2_STOP===
sc stop RustDesk
ping -n 3 127.0.0.1 >nul
echo ===STEP3_SWAP_DST===
copy /y C:\Users\ge\agent0440\librustdesk.dll "C:\Program Files\RDLink\librustdesk.dll"
ping -n 2 127.0.0.1 >nul
copy /y C:\Users\ge\agent0440\librustdesk.dll "C:\Program Files\RDLink\librustdesk.dll"
echo ===STEP4_SWAP_SRC===
copy /y C:\Users\ge\agent0440\librustdesk.dll "C:\Program Files\RustDesk\librustdesk.dll"
echo ===STEP5_SIZES===
for %%f in ("C:\Program Files\RDLink\librustdesk.dll") do echo DST %%~zf
for %%f in ("C:\Program Files\RustDesk\librustdesk.dll") do echo SRC %%~zf
echo ===STEP6_START===
sc start RustDesk
ping -n 6 127.0.0.1 >nul
echo ===STEP7_STATE===
sc query RustDesk | find "STATE"
tasklist | findstr /i "RDLink rustdesk"
