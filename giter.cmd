@echo off
chcp 65001 >nul
setlocal DisableDelayedExpansion
cd /d "%~dp0" || exit /b 1
rem Avoid CALL argument re-expansion.
"%~dp0sh.cmd" "%~dp0git\giter.sh" %*
