@echo off
setlocal enabledelayedexpansion

net session >nul 2>&1
if %errorLevel% neq 0 (
    exit /b 1
)

set "TEMP_DIR=%~dp0installers_temp"
if not exist "%TEMP_DIR%" mkdir "%TEMP_DIR%"

"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -Command "Invoke-WebRequest -Uri 'https://aka.ms/vs/18/Stable/vs_community.exe' -OutFile '%TEMP_DIR%\vs_community.exe'"
if %errorLevel% neq 0 goto :ERROR_EXIT

"%TEMP_DIR%\vs_community.exe" --quiet --wait --norestart --add Microsoft.VisualStudio.Workload.NativeDesktop --add Microsoft.VisualStudio.Component.VC.ATL --add Microsoft.VisualStudio.Component.Windows11SDK.26100 --add Microsoft.VisualStudio.Component.VC.Llvm.Clang --add Microsoft.VisualStudio.Component.VC.Llvm.ClangToolset --add Microsoft.VisualStudio.Component.VC.14.44.17.14.x86.x64 --add Microsoft.VisualStudio.Component.VC.14.44.17.14.ATL --includeRecommended
if %errorLevel% neq 0 if %errorLevel% neq 3010 (
    goto :ERROR_EXIT
)

if exist "C:\gstreamer" goto :SKIP_GST
if exist "C:\Program Files\GStreamer" goto :SKIP_GST

"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -Command "Invoke-WebRequest -Uri 'https://gstreamer.freedesktop.org/data/pkg/windows/1.24.13/mingw/gstreamer-1.0-mingw-x86_64-1.24.13.msi' -OutFile '%TEMP_DIR%\gstreamer.msi'"
if %errorLevel% neq 0 goto :ERROR_EXIT

msiexec /i "%TEMP_DIR%\gstreamer.msi" /qn /norestart ADDLOCAL=ALL
if %errorLevel% neq 0 (
    goto :ERROR_EXIT
)

:SKIP_GST
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -Command "$gDirs = Get-ChildItem -Path 'C:\gstreamer', 'C:\Program Files\GStreamer' -Recurse -Directory -Filter 'bin' -ErrorAction SilentlyContinue | Where-Object { (Test-Path \"$($_.FullName)\gstreamer-1.0-0.dll\") -or (Test-Path \"$($_.FullName)\libgstreamer-1.0-0.dll\") }; if ($gDirs) { $gPath = $gDirs[0].FullName; $old = [Environment]::GetEnvironmentVariable('Path', 'Machine'); if ($old -notlike \"*$gPath*\") { [Environment]::SetEnvironmentVariable('Path', \"$old;$gPath\", 'Machine') } }"

"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -Command "Invoke-WebRequest -Uri 'https://ndi.link/NDIRedistV6' -OutFile '%TEMP_DIR%\NDIRedist.exe'"
if %errorLevel% neq 0 goto :ERROR_EXIT

"%TEMP_DIR%\NDIRedist.exe" /SILENT /NORESTART
if %errorLevel% neq 0 (
    goto :ERROR_EXIT
)

where pwsh >nul 2>&1
if %errorLevel% neq 0 (
    winget install --id Microsoft.PowerShell -e --silent --accept-package-agreements --accept-source-agreements
)

winget install --id mesonbuild.meson -e --silent --accept-package-agreements --accept-source-agreements
winget upgrade --id mesonbuild.meson -e --silent --accept-package-agreements --accept-source-agreements

rmdir /s /q "%TEMP_DIR%"
exit /b 0

:ERROR_EXIT
pause
exit /b 1