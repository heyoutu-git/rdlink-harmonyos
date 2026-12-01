@echo off
rem dump service registry Start + ImagePath from 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "reg query HKLM\SYSTEM\CurrentControlSet\Services /v Start /s"
