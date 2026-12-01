@echo off
chcp 936 >nul
echo ===STEP1_KILL_GUI===
taskkill /F /IM rustdesk.exe
echo ===STEP2_STOP_SVC===
sc stop RustDesk
ping -n 3 127.0.0.1 >nul
echo ===STEP3_START_SVC===
sc start RustDesk
ping -n 4 127.0.0.1 >nul
echo ===SVC_STATE===
sc query RustDesk
echo ===PROC_AFTER===
tasklist /fi "imagename eq rustdesk.exe"
echo ===SVC_LOG_NOW===
type "C:\Users\ge\AppData\Roaming\RDLink\log\install\rustdesk_rCURRENT.log"
echo ===WAIT_TAIL_GUILOG===
ping -n 8 127.0.0.1 >nul
type "C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_rCURRENT.log"
