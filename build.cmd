@echo off
REM ──────────────────────────────────────────────────────────────────────────
REM  build.cmd — one-shot Release|x64 build of usbip-win2 with the EWDK.
REM
REM  Why this exists: a plain `msbuild usbip_win2.slnx` from a vanilla shell
REM  fails because (a) the EWDK isn't installed (so msbuild's auto-detect
REM  for `<WindowsTargetPlatformVersion>10.0</WindowsTargetPlatformVersion>`
REM  can't find a registry-backed SDK), and (b) packages.config NuGet deps
REM  need an explicit restore. This script handles both.
REM
REM  Prereqs (one-time):
REM    - EWDK ISO mounted (defaults to E:\). Override with `set EWDK=F:\` etc.
REM    - nuget.exe present in the repo root (download from nuget.org once).
REM    - vcpkg submodule initialized + bootstrapped (`bootstrap.bat`).
REM
REM  Usage:
REM    build.cmd                    -- Release|x64 (default)
REM    build.cmd Debug              -- Debug|x64
REM    build.cmd Release ARM64      -- Release|ARM64
REM ──────────────────────────────────────────────────────────────────────────

setlocal
set CONFIG=%~1
if "%CONFIG%"=="" set CONFIG=Release
set PLATFORM=%~2
if "%PLATFORM%"=="" set PLATFORM=x64

if "%EWDK%"=="" set EWDK=E:\
if not exist "%EWDK%LaunchBuildEnv.cmd" (
    echo ERROR: EWDK not found at %EWDK%. Mount the ISO and/or set EWDK=^<drive^>
    exit /b 1
)

set REPO=%~dp0
if "%REPO:~-1%"=="\" set REPO=%REPO:~0,-1%

echo === [1/3] Activating EWDK env from %EWDK% ===
call "%EWDK%BuildEnv\SetupBuildEnv.cmd" >nul 2>&1
if errorlevel 1 (
    echo ERROR: SetupBuildEnv.cmd failed. Is the ISO still mounted at %EWDK%?
    exit /b 1
)

echo === [2/3] Restoring NuGet packages ===
if not exist "%REPO%\nuget.exe" (
    echo ERROR: nuget.exe missing at %REPO%\nuget.exe.
    echo        Download from https://dist.nuget.org/win-x86-commandline/latest/nuget.exe
    exit /b 1
)
"%REPO%\nuget.exe" restore "%REPO%\usbip_win2.slnx" -PackagesDirectory "%REPO%\packages" -NonInteractive -Verbosity quiet
if errorlevel 1 (
    echo ERROR: nuget restore failed.
    exit /b 1
)

echo === [3/3] Building %CONFIG%^|%PLATFORM% ===
REM `WindowsTargetPlatformVersion=10.0.28000.0` is the explicit-version override
REM that lets EWDK builds skip msbuild's registry-based SDK auto-detect.
msbuild "%REPO%\usbip_win2.slnx" -m -p:Configuration=%CONFIG% -p:Platform=%PLATFORM% -p:WindowsTargetPlatformVersion=10.0.28000.0 -nologo -v:minimal
if errorlevel 1 (
    echo.
    echo BUILD FAILED.
    exit /b 1
)

echo.
echo === Build OK · output in %REPO%\%PLATFORM%\%CONFIG% ===
endlocal
