@echo off
chcp 65001 >nul
title Smart TV Remote - Samsung / Toshiba / Haier
cd /d "%~dp0"
echo Starting Smart TV Remote Server...
start "" "http://localhost:3000"
node server.js
pause
