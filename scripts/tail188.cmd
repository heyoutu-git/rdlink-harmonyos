@echo off
chcp 936 >nul
echo ===RDLink_CURRENT_TAIL===
type "C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_rCURRENT.log"
echo ===SIZE===
for %%f in ("C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_rCURRENT.log") do echo %%f %%~zf
echo ===CONFIG_ID===
type "C:\Users\ge\AppData\Roaming\RDLink\config\RDLink.toml"
echo ===SVC_LOG===
dir /b C:\Program Files\RustDesk\log 2>nul
