@echo off
rem 188 播放侧取证：skip / 音频线程日志
echo ===A_SKIP_LOGS===
findstr /s /i /c:"skip " "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log\*.log" 2>nul | more +0
echo ===B_SKIP_USER===
findstr /i /c:"skip " "C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_rCURRENT.log" 2>nul | more +0
echo ===C_AUDIO_USER===
findstr /i /c:"audio" "C:\Users\ge\AppData\Roaming\RDLink\log\RDLink_rCURRENT.log" 2>nul | more +0
echo ===D_SYS_LOGS===
dir /b /od "C:\Windows\System32\config\systemprofile\AppData\Roaming\RDLink\log" 2>nul | more +0
echo ===E_DONE===
