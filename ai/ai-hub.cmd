@echo off
rem ============================================================
rem Launcher for ai/ai-hub.sh on Windows (lives inside ai/).
rem Runs the bash script inside WSL (Ubuntu) so PowerShell never
rem tries to open the .sh file with an editor.
rem
rem Usage:
rem   ai-hub.cmd                  interactive menu
rem   ai-hub.cmd -i opencode      non-interactive install
rem   ai-hub.cmd --help           show help
rem ============================================================
setlocal DisableDelayedExpansion
cd /d "%~dp0" || exit /b 1
if not exist "%~dp0ai-hub.sh" (
    echo [ERROR] ai\ai-hub.sh not found next to ai-hub.cmd.
    exit /b 1
)
if not exist "%~dp0windows-entry.sh" (
    echo [ERROR] ai\windows-entry.sh not found next to ai-hub.cmd.
    exit /b 1
)
wsl.exe -d Ubuntu --exec bash ./windows-entry.sh %*
exit /b %ERRORLEVEL%
