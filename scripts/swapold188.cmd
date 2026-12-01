@echo off
chcp 936 >nul
echo ===STEP1_KILL===
taskkill /F /IM rustdesk.exe
echo ===STEP2_STOP===
sc stop RustDesk
ping -n 3 127.0.0.1 >nul
echo ===STEP3_SWAP===
copy /y C:\Users\ge\oldlib\librustdesk.old.dll "C:\Program Files\RustDesk\librustdesk.dll"
copy /y C:\Users\ge\oldlib\librustdesk.old.dll "C:\Program Files\RDLink\librustdesk.dll"
echo ===STEP4_START===
sc start RustDesk
ping -n 6 127.0.0.1 >nul
echo ===SVC_STATE===
sc query RustDesk | find "STATE"
echo ===PROC===
tasklist /fi "imagename eq rustdesk.exe" | find "rustdesk"
echo ===GUI_LOG_TAIL===
ping -n 6 127.0.0.1 >nul
type "C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_rCURRENT.log"
