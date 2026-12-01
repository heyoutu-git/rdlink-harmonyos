@echo off
rem Local wrapper: create+run interactive NtUserSendInput probe task on 188
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /create /tn NtuProbe /tr \"C:\Users\ge\ntu-probe.bat\" /sc once /st 00:00 /it /rl HIGHEST /f"
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /run /tn NtuProbe"
