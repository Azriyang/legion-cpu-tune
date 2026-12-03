@echo off
chcp 65001 >nul
cd /d "%~dp0"
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process powershell -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File','%~dp0tune.ps1','-Mode','apply','-Preset','pd','-FanPreset','standard','-Force' -Verb RunAs"
    exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -NoExit -File "%~dp0tune.ps1" -Mode apply -Preset pd -FanPreset standard
