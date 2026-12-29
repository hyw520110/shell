@echo off
chcp 65001 >nul
cd /d "%~dp0"
call "%~dp0sh.cmd" "%~dp0git\giter.sh" %*
exit /b %ERRORLEVEL%