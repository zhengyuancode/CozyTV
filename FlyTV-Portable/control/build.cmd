@echo off
setlocal enabledelayedexpansion
title Build FlyTV Control

rem ============================================================
rem  One-shot build: stop old console -> javac -> jar -> restart.
rem  Requires JDK 17+ (the bundled JRE 17 has no javac).
rem  Set JDK_HOME to override. Only handles console port 9988;
rem  if the console moved to 9989+, stop that process manually.
rem  ASCII-only on purpose: cmd.exe mangles UTF-8 Chinese lines.
rem ============================================================

for %%I in ("%~dp0.") do set "HERE=%%~fI"
for %%I in ("%~dp0..") do set "ROOT=%%~fI"
set "OUT=%HERE%\build"
set "SRC=%HERE%\src\FlyControl.java"
set "JAROUT=%HERE%\flytv-control.jar"

rem ---------- 1. locate JDK ----------
set "JAVAC="
if defined JDK_HOME if exist "%JDK_HOME%\bin\javac.exe" set "JAVAC=%JDK_HOME%\bin\javac.exe"
if not defined JAVAC (
  for %%D in ("C:\Program Files\Java\jdk-23" "C:\Program Files\Java\jdk-22" "C:\Program Files\Java\jdk-21" "C:\Program Files\Java\jdk-17" "C:\Program Files\Eclipse Adoptium\jdk-17" "C:\Program Files\Microsoft\jdk-17") do (
    if not defined JAVAC if exist "%%~D\bin\javac.exe" set "JAVAC=%%~D\bin\javac.exe"
  )
)
if not defined JAVAC (
  for /f "delims=" %%J in ('where javac 2^>nul') do if not defined JAVAC set "JAVAC=%%J"
)
if not defined JAVAC (
  echo [ERROR] JDK not found. Install JDK 17+ or set JDK_HOME to the JDK root.
  echo         Example: set JDK_HOME=C:\Program Files\Java\jdk-23
  exit /b 1
)
for %%I in ("%JAVAC%") do set "JAREXE=%%~dpIjar.exe"
echo JDK: %JAVAC%

rem ---------- 2. stop old console (a running JVM locks the jar) ----------
set "STOPPED="
curl -s -m 1 "http://127.0.0.1:9988/api/ping" | findstr /c:"flytv-control" >nul
if not errorlevel 1 (
  for /f "tokens=5" %%P in ('netstat -ano -p TCP ^| findstr /r /c:"127.0.0.1:9988 .*LISTENING"') do (
    taskkill /PID %%P /F >nul 2>nul
    set "STOPPED=1"
  )
)
if defined STOPPED echo Stopped old console (engine on 9978 untouched).
if not exist "%OUT%" mkdir "%OUT%"

rem ---------- 3. compile ----------
echo Compiling: %SRC%
"%JAVAC%" --release 17 -encoding UTF-8 -cp "%ROOT%\libs\*" -d "%OUT%" "%SRC%"
if errorlevel 1 (
  echo [ERROR] Compile failed. The existing jar was not replaced.
  exit /b 1
)

rem ---------- 4. package ----------
"%JAREXE%" cfe "%JAROUT%" FlyControl -C "%OUT%" .
if errorlevel 1 (
  echo [ERROR] Packaging failed. If access was denied, the console is still
  echo         running on another port; stop it and retry.
  exit /b 1
)
echo Built: %JAROUT%

rem ---------- 5. restart (same command as the launcher script) ----------
start "" "%ROOT%\jre\bin\javaw.exe" -Dfile.encoding=UTF-8 -cp "%JAROUT%;%ROOT%\libs\*" FlyControl
echo Done. Console: http://127.0.0.1:9988/  (check the address bar if the port shifted)
exit /b 0
