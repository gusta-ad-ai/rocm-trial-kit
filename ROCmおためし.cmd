@echo off
chcp 65001 >nul <nul
if not exist "%~dp0rocm-kit.ps1" (
  echo ZIPを展開してから、展開したフォルダの中で実行してください
  pause
  exit /b 1
)
if "%~1"=="" (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rocm-kit.ps1"
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rocm-kit.ps1" -Model "%~1"
)
pause
