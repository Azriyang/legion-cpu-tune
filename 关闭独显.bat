@echo off
chcp 65001 >nul
cd /d "%~dp0"
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process powershell -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File','%~dp0gpu-switch.ps1','-Action','off' -Verb RunAs"
    exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -NoExit -File "%~dp0gpu-switch.ps1" -Action off
