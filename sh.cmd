@echo off
setlocal DisableDelayedExpansion
if "%~1"=="" (
  echo Usage: sh.cmd ^<script.sh^> [args...]
  exit /b 1
)
set "SCRIPT=%~f1"
if not exist "%SCRIPT%" (
  echo [sh] script not found: "%SCRIPT%"
  exit /b 1
)
set "BASH_EXE="
if defined GIT_BASH if exist "%GIT_BASH%" set "BASH_EXE=%GIT_BASH%"
if not defined BASH_EXE (
  for /d %%d in ("%LOCALAPPDATA%\UGit\app-*") do (
    if exist "%%d\resources\app\git\bin\bash.exe" set "BASH_EXE=%%d\resources\app\git\bin\bash.exe"
  )
)
if not defined BASH_EXE if exist "C:\Program Files\Git\bin\bash.exe" set "BASH_EXE=C:\Program Files\Git\bin\bash.exe"
if not defined BASH_EXE if exist "%LOCALAPPDATA%\Programs\Git\bin\bash.exe" set "BASH_EXE=%LOCALAPPDATA%\Programs\Git\bin\bash.exe"
if not defined BASH_EXE (
  echo [sh] Git Bash not found. Set GIT_BASH to bash.exe path.
  exit /b 1
)
rem SHIFT does not affect %*. Forward the script and all arguments once.
"%BASH_EXE%" -- %*
exit /b %ERRORLEVEL%
