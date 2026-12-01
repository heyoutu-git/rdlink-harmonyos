@echo off
rem Local wrapper: create+run interactive probe task on 188 (2026-10-03 cleanboot round1)
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /create /tn InjectV3 /tr \"C:\Users\ge\inject-v3.bat\" /sc once /st 00:00 /it /rl HIGHEST /f"
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /run /tn InjectV3"
