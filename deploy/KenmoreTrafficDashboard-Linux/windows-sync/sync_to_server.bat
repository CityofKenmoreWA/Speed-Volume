@echo off
setlocal EnableExtensions
REM ===========================================================================
REM  Upload new / changed traffic studies to the Linux server.
REM
REM  Runs on a WINDOWS PC that can see the study share. Sends only the files the
REM  dashboard reads (raw data, notes, report workbook, site photo, map) and only
REM  what changed since the last run, so after the first upload it takes seconds.
REM  The server notices the new files by itself and updates its study list.
REM
REM  Double-click to run once, or schedule it (see SERVER_GUIDE.md, step 7).
REM  Settings: this block, plus the "open" line in sync_to_server.txt.
REM ===========================================================================

REM ####################  EDIT HERE  ##########################################
REM The study folder on the share (the one holding the <year> folders). The UNC
REM path works without a mapped drive, which matters for a scheduled task.
set "LOCAL=\\cok-fs1\departments\Public Works\Engineering\TRAFFIC\Traffic Studies\Speed and Volume Studies"

REM The same folder on the server - must match data_dir in config.yaml.
set "REMOTE=/srv/kenmore/Speed and Volume Studies"
REM ##########################################################################

set "HERE=%~dp0"
set "HISTORY=%HERE%sync_history.log"

REM Find WinSCP's command-line program.
set "WINSCP="
for %%P in ("%LOCALAPPDATA%\Programs\WinSCP\WinSCP.com" "%ProgramFiles(x86)%\WinSCP\WinSCP.com" "%ProgramFiles%\WinSCP\WinSCP.com") do (
  if not defined WINSCP if exist "%%~P" set "WINSCP=%%~P"
)
if not defined WINSCP for %%X in (WinSCP.com) do set "WINSCP=%%~$PATH:X"
if not defined WINSCP (
  echo WinSCP is not installed. Get it from https://winscp.net and run this again.
  echo %date% %time%  FAILED - WinSCP not found>> "%HISTORY%"
  exit /b 1
)

REM Refuse to run if the share is not reachable. The upload also removes files
REM from the server that are gone from the share (so a study moved into
REM _Compromised Studies does not show up twice), and an unreachable share must
REM never look like "everything was deleted".
dir /b /ad "%LOCAL%" 2>nul | findstr /r "^[0-9][0-9][0-9][0-9]$" >nul
if errorlevel 1 (
  echo The study folder is not reachable or has no year folders:
  echo   %LOCAL%
  echo %date% %time%  FAILED - study folder not reachable>> "%HISTORY%"
  exit /b 1
)

echo Uploading changes to the server...
"%WINSCP%" /ini=nul /log="%HERE%sync_last_run.log" /script="%HERE%sync_to_server.txt" /parameter // "%LOCAL%" "%REMOTE%"
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" (
  echo Done.
  echo %date% %time%  ok>> "%HISTORY%"
) else (
  echo FAILED - see sync_last_run.log
  echo %date% %time%  FAILED exit %RC% - see sync_last_run.log>> "%HISTORY%"
)
exit /b %RC%
