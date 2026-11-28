@echo off
setlocal EnableExtensions
rem Experimental low-memory profile for AMD GPUs with 16 GiB system RAM.
rem Uses Series S 720p rendering upscaled to a 1920x1080 picture, a 30 FPS cap,
rem and conservative pipeline recording. Frame generation is deliberately OFF:
rem this fork's current FSR3 implementation requires active DLSS upscaling.

set "VICTORY_GAME_DIR=C:\Users\irax\Desktop\GTA6.Xbox.v1.0.2.1-CYBERLEEK"
if not exist "%VICTORY_GAME_DIR%\game_scarlett_master.exe" (
  echo Set VICTORY_GAME_DIR to the folder containing your own game_scarlett_master.exe.
  echo Current value: "%VICTORY_GAME_DIR%"
  pause
  exit /b 2
)

set "exe=%VICTORY_GAME_DIR%\game_scarlett_master.exe"
set "script=%~dp0scripts\play-foxhound.ps1"
if not exist "%script%" (
  echo Missing launcher: "%script%"
  pause
  exit /b 2
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%script%" -Exe "%exe%" -Build release -SeriesS -Res 4k -Dlss off -Fps 30 -NoFrameGenReady -LowMemory16GB
set "result=%errorlevel%"
echo.
if not "%result%"=="0" echo VIctory exited with code %result%.
pause
exit /b %result%
