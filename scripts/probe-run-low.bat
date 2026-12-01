@echo off
rem Local wrapper: create+run NON-elevated interactive probe on 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /create /tn InjectV3Low /tr \"C:\Users\ge\inject-v3.bat\" /sc once /st 00:00 /it /f"
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /run /tn InjectV3Low"
