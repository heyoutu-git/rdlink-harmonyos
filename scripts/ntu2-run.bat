@echo off
rem Local wrapper: create+run NtU2 probe task on 188
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /create /tn NtuProbe2 /tr \"C:\Users\ge\ntu2-probe.bat\" /sc once /st 00:00 /it /rl HIGHEST /f"
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /run /tn NtuProbe2"
