@echo off
rem Local wrapper: fetch NtUserSendInput probe log from 188
ssh -o BatchMode=yes ge@192.168.124.188 "type C:\Users\ge\ntu-probe.txt"
