@echo off
setlocal enabledelayedexpansion

where cl.exe >nul 2>nul
if %errorlevel%==0 goto :compile

set "VCVARS="

set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
if exist "%VSWHERE%" (
    for /f "usebackq delims=" %%I in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do (
        if exist "%%I\VC\Auxiliary\Build\vcvars64.bat" (
            set "VCVARS=%%I\VC\Auxiliary\Build\vcvars64.bat"
        )
    )
)

if not defined VCVARS (
    for %%R in ("%ProgramFiles%" "%ProgramFiles(x86)%") do (
        for %%V in (18 2026 2022 2019) do (
            for %%E in (Community Professional Enterprise BuildTools) do (
                if not defined VCVARS (
                    if exist "%%~R\Microsoft Visual Studio\%%V\%%E\VC\Auxiliary\Build\vcvars64.bat" (
                        set "VCVARS=%%~R\Microsoft Visual Studio\%%V\%%E\VC\Auxiliary\Build\vcvars64.bat"
                    )
                )
            )
        )
    )
)

if not defined VCVARS (
    echo ERROR: Visual Studio C++ x64 build tools ^(vcvars64.bat / cl.exe^) not found.
    echo Install Visual Studio 2019/2022/2026 Build Tools with "Desktop development with C++",
    echo or run this script from an x64 Native Tools Command Prompt.
    exit /b 1
)

call "%VCVARS%"
if errorlevel 1 exit /b 1

:compile
set "SIZESCORE_SOURCE=%~dp0SizeScoreHook.cpp"
set "SOURCE_SHA256="
for /f %%H in ('powershell.exe -NoProfile -Command "$source = [IO.File]::ReadAllText($env:SIZESCORE_SOURCE) -replace '\r\n?', [string][char]10; $bytes = [Text.Encoding]::UTF8.GetBytes($source); [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()"') do set "SOURCE_SHA256=%%H"
if not defined SOURCE_SHA256 (
    echo ERROR: Could not hash SizeScoreHook.cpp.
    exit /b 1
)
if not exist "%~dp0..\Mod\SizeScoreMod\bin" mkdir "%~dp0..\Mod\SizeScoreMod\bin"
cl.exe /nologo /O2 /W4 /MD /LD /EHsc /DSIZESCORE_SOURCE_SHA256=\"%SOURCE_SHA256%\" "%SIZESCORE_SOURCE%" /Fo:"%~dp0SizeScoreHook.obj" /Fe:"%~dp0..\Mod\SizeScoreMod\bin\SizeScoreHook.dll" version.lib /link /IMPLIB:"%~dp0SizeScoreHook.lib"
set ERR=%errorlevel%
del /q "%~dp0SizeScoreHook.obj" "%~dp0SizeScoreHook.lib" "%~dp0SizeScoreHook.exp" 2>nul
if not "%ERR%"=="0" exit /b %ERR%

set "SIZESCORE_DLL=%~dp0..\Mod\SizeScoreMod\bin\SizeScoreHook.dll"
set "SIZESCORE_MANIFEST=%~dp0..\Mod\SizeScoreMod\bin\SizeScoreHook.sha256"
powershell.exe -NoProfile -Command "$dllBytes = [IO.File]::ReadAllBytes($env:SIZESCORE_DLL); $dllHash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($dllBytes)).Replace('-', '').ToLowerInvariant(); $content = \"dll_sha256=$dllHash`nsource_sha256=%SOURCE_SHA256%`n\"; [IO.File]::WriteAllText($env:SIZESCORE_MANIFEST, $content, (New-Object System.Text.UTF8Encoding($false)))"
exit /b %errorlevel%
