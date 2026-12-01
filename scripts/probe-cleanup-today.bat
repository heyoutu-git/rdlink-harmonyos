@echo off
rem Local wrapper: clean today's probe scheduled tasks and logs on 188
ssh -o BatchMode=yes ge@192.168.124.188 "schtasks /delete /tn InjectV3 /f & schtasks /delete /tn NtuProbe /f & schtasks /delete /tn NtuProbe2 /f & del /q C:\Users\ge\cursor-probe.txt C:\Users\ge\ntu-probe.txt C:\Users\ge\ntu2-probe.ps1 C:\Users\ge\ntu2-probe.bat C:\Users\ge\ntu-probe.ps1 C:\Users\ge\ntu-probe.bat C:\server\librustdesk.dll.new"
