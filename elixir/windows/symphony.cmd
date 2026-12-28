@echo off
setlocal
for %%I in ("%~dp0..") do set "SYMPHONY_HOME=%%~fI"
set "PATH=C:\Program Files\Git\bin;C:\Program Files\Git\usr\bin;%PATH%"
for %%I in (escript.exe) do set "ESCRIPT=%%~$PATH:I"
if not defined ESCRIPT (
    echo Erlang/OTP is required. Add its bin directory to PATH and restart your terminal. 1>&2
    exit /b 1
)
set "ERL_FLAGS=+S 4:4 +SDcpu 2 +SDio 2"
"%ESCRIPT%" "%SYMPHONY_HOME%\bin\symphony" %*
exit /b %ERRORLEVEL%
