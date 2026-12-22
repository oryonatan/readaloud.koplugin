@echo off
rem Voice server for Read Aloud on Windows: double-click this file.
rem "run.bat test" measures how fast this computer speaks.
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run.ps1" %*
pause
