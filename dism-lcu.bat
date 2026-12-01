@echo off
dism /online /remove-package /packagename:Package_for_RollupFix~31bf3856ad364e35~amd64~~26100.9457.1.0 /quiet /norestart > C:\Users\ge\dism-lcu.log 2>&1
echo DISM_EXIT=%ERRORLEVEL% >> C:\Users\ge\dism-lcu.log
