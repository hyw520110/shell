@echo off
rem ============================================================
rem Launcher for ai/ai-hub.sh on Windows.
rem Runs the bash script inside WSL (Ubuntu) so PowerShell never
rem tries to open the .sh file with an editor.
rem
rem Usage:
rem   ai-hub.cmd                  interactive menu
rem   ai-hub.cmd -i opencode      non-interactive install
rem   ai-hub.cmd --help           show help
rem ============================================================
setlocal
cd /d "%~dp0"
if not exist "ai\ai-hub.sh" (
    echo [ERROR] ai\ai-hub.sh not found. Run this from the repo root.
    exit /b 1
)
wsl.exe -d Ubuntu -- bash -lc "export PATH=\"$HOME/.local/node/bin:$HOME/.local/bin:$PATH\"; exec bash ./ai/ai-hub.sh %*"
exit /b %ERRORLEVEL%
