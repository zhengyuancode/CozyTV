@echo off
title FlyTV 控制台
cd /d "%~dp0"

rem ============================================================
rem  统一启动入口：控制台会自行拉起引擎并打开浏览器页面。
rem  不要再单独启动 flytv-engine.jar，否则只有原版界面、没有控制台。
rem ============================================================
start "" "%~dp0jre\bin\javaw.exe" -Dfile.encoding=UTF-8 -cp "%~dp0control\flytv-control.jar;%~dp0libs\*" FlyControl
exit /b 0
