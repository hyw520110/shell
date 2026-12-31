@echo off
chcp 65001 >nul
setlocal DisableDelayedExpansion
rem giter.cmd lives in git\ ; switch to the repo root so giter.sh targets the repo.
cd /d "%~dp0.." || exit /b 1
set "GITER_SH=%~dp0giter.sh"
if not exist "%GITER_SH%" (
  echo [giter] giter.sh not found: "%GITER_SH%"
  exit /b 1
)
rem Self-contained Git Bash lookup (sh.cmd retired).
set "BASH_EXE="
if defined GIT_BASH if exist "%GIT_BASH%" set "BASH_EXE=%GIT_BASH%"
if not defined BASH_EXE if exist "C:\Program Files\Git\bin\bash.exe" set "BASH_EXE=C:\Program Files\Git\bin\bash.exe"
if not defined BASH_EXE if exist "%LOCALAPPDATA%\Programs\Git\bin\bash.exe" set "BASH_EXE=%LOCALAPPDATA%\Programs\Git\bin\bash.exe"
if not defined BASH_EXE for /d %%d in ("%LOCALAPPDATA%\UGit\app-*") do (
  if exist "%%d\resources\app\git\bin\bash.exe" set "BASH_EXE=%%d\resources\app\git\bin\bash.exe"
)
if not defined BASH_EXE (
  echo [giter] Git Bash not found. Set GIT_BASH to bash.exe path.
  exit /b 1
)
rem Avoid CALL argument re-expansion; forward script and args once.
"%BASH_EXE%" -- "%GITER_SH%" %*
exit /b %ERRORLEVEL%
