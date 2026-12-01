@echo off
rem Local wrapper: run remote recon batch on 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "cmd /c C:\server\cleanboot-recon.cmd"
echo FETCH_START
ssh -o BatchMode=yes ge@192.168.124.188 "cmd /c type C:\server\cleanboot-recon.txt"
