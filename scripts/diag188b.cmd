@echo off
chcp 936 >nul
echo ===INSTALL_SVC_LOG===
type "C:\Users\ge\AppData\Roaming\RDLink\log\install\rustdesk_rCURRENT.log"
echo ===APP_SVC_LOG===
type "C:\Users\ge\AppData\Roaming\RDLink\log\RustDesk_rCURRENT.log"
echo ===SVC_QUERY===
sc query RustDesk
echo ===PROC===
tasklist /fi "imagename eq rustdesk.exe"
echo ===PIPE===
type "C:\Users\ge\AppData\Roaming\RDLink\log\rustdesk_rCURRENT.log"
