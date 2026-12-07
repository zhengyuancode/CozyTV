@echo off
title 重启 FlyTV 控制台
cd /d "%~dp0"
echo 正在结束旧的 FlyTV 进程...
taskkill /F /IM TVBox.exe >nul 2>nul
taskkill /F /IM java.exe >nul 2>nul
taskkill /F /IM javaw.exe >nul 2>nul
echo.
echo 正在重新启动控制台（浏览器会自动打开）...
start "" "%~dp0jre\bin\javaw.exe" -Dfile.encoding=UTF-8 -cp "%~dp0control\flytv-control.jar;%~dp0libs\*" FlyControl
echo 完成！若浏览器没弹出，双击桌面「FlyTV 影视」。
timeout /t 3 >nul
exit /b 0
