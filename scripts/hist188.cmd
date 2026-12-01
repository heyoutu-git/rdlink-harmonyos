@echo off
chcp 936 >nul
echo ===HIST_IPC_ERR===
findstr /c:"ipc connection closed" C:\Users\ge\AppData\Roaming\RDLink\log\rustdesk_r*.log 2>nul | find /c "ipc connection closed"
echo ===HIST_FILES===
dir /b C:\Users\ge\AppData\Roaming\RDLink\log\rustdesk_r*.log
echo ===HIST_SAMPLE===
findstr /c:"ipc connection closed" C:\Users\ge\AppData\Roaming\RDLink\log\rustdesk_r2026-09-2*.log 2>nul | head /n 3
echo ===HIST_REGISTER===
findstr /c:"register" /c:"Register" C:\Users\ge\AppData\Roaming\RDLink\log\rustdesk_r2026-09-2*.log 2>nul | head /n 5
echo ===HIST_ANY_ERR===
findstr /c:"ERROR" C:\Users\ge\AppData\Roaming\RDLink\log\rustdesk_r2026-09-2*.log 2>nul | head /n 8
