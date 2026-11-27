@echo off
rem away-mode: keep this PC awake and reachable while nobody is at it (on | off | status)
rem Runs away-mode.ps1 from this same folder; see the README.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0away-mode.ps1" %*
exit /b %errorlevel%
