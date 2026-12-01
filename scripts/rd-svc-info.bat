@echo off
rem Local wrapper: query RustDesk agent install info on 188
ssh -o BatchMode=yes ge@192.168.124.188 "sc qc RustDesk"
