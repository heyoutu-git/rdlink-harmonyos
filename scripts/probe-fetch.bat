@echo off
rem Local wrapper: fetch probe log from 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "cmd /c type C:\Users\ge\cursor-probe.txt"
