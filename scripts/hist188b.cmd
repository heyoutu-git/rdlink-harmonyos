@echo off
chcp 936 >nul
echo ===OLD_IPC_COUNT===
findstr /c:"ipc connection closed" C:\Users\ge\AppData\Roaming\RustDesk\log\rustdesk_r*.log 2>nul | find /c "ipc connection closed"
echo ===OLD_ANY_ERROR===
findstr /c:"ERROR" C:\Users\ge\AppData\Roaming\RustDesk\log\rustdesk_r*.log 2>nul | find /c "ERROR"
echo ===OLD_ERROR_SAMPLE===
for /f "tokens=*" %%a in ('findstr /c:"ERROR" C:\Users\ge\AppData\Roaming\RustDesk\log\rustdesk_r2026-09-27*.log 2>nul') do echo %%a
echo ===OLD_LAST_LINES_0927===
findstr /c:"register" /c:"Register" /c:"ready" /c:"Ready" C:\Users\ge\AppData\Roaming\RustDesk\log\rustdesk_r2026-09-2*.log 2>nul
echo ===OLD_LOG_FILES===
dir /b C:\Users\ge\AppData\Roaming\RustDesk\log\rustdesk_r*.log
