@echo off
title Kooma AI Chat - Server
cd /d "%~dp0"
curl.exe -s -o nul -m 2 http://localhost:8765/
if %errorlevel%==0 (
  echo.
  echo   Server Kooma AI Chat SUDAH menyala di http://localhost:8765
  echo   Untuk menyalakan ulang: jalankan Matikan_Server_Chat.bat dulu, lalu file ini lagi.
  echo.
  pause
  exit /b
)
echo.
echo   Menyalakan server Kooma AI Chat...
echo   Biarkan jendela ini terbuka. Menutup jendela ini = mematikan server.
echo.
pwsh -NoProfile -File "%~dp0server.ps1" -Port 8765
echo.
echo   Server berhenti.
pause
