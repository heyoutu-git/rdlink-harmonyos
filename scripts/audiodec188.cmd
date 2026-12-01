@echo off
rem 188 播放侧音频诊断：skip 记录 / 会话路径 / 服务进程
echo ===A_SKIP_LOGS===
findstr /s /c:"skip " "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log\*.log" 2>nul | findstr /v /c:"openssh" | more +0
echo ===B_RDLOG_SKIP===
findstr /c:"skip" "C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_rCURRENT.log" 2>nul | more +0
echo ===C_HBBS_TONIGHT===
findstr /c:"relay" C:\server\rustdesk-server\logs\hbbs.log 2>nul | more +0
echo ===D_HBBR_TAIL===
powershell -NoProfile -Command "Get-Content C:\server\rustdesk-server\logs\hbbr.log -Tail 12"
echo ===E_RECENT_SESSION===
findstr /c:"306503597" C:\server\rustdesk-server\logs\hbbs.log 2>nul | more +0
echo ===F_DONE===
