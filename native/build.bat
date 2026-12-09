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
set "SIZESCORE_BUILD_SCRIPT=%~f0"
set "SIZESCORE_BUILD_DIR=%~dp0build"
if not exist "%SIZESCORE_BUILD_DIR%" mkdir "%SIZESCORE_BUILD_DIR%"

rem Freshness hashes (L4): source hash keeps the historical CRLF->LF normalization
rem so tests/run_tests.py keeps matching; build-script hash makes flag/toolset
rem changes visible to the installer and to stats.txt.
set "SOURCE_SHA256="
set "SCRIPT_SHA256="
for /f "usebackq tokens=1,2" %%A in (`powershell.exe -NoProfile -Command "$norm = { param($p) $t = [IO.File]::ReadAllText($p) -replace '\r\n?', [string][char]10; [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($t))).Replace('-','').ToLowerInvariant() }; '{0} {1}' -f (& $norm $env:SIZESCORE_SOURCE), (& $norm $env:SIZESCORE_BUILD_SCRIPT)"`) do (
    set "SOURCE_SHA256=%%A"
    set "SCRIPT_SHA256=%%B"
)
if not defined SOURCE_SHA256 (
    echo ERROR: Could not hash SizeScoreHook.cpp.
    exit /b 1
)
if not defined SCRIPT_SHA256 (
    echo ERROR: Could not hash native\build.bat.
    exit /b 1
)
if not exist "%~dp0..\Mod\SizeScoreMod\bin" mkdir "%~dp0..\Mod\SizeScoreMod\bin"

rem /Zi + /DEBUG + /PDB emit a PDB for crash analysis; /guard:cf enables Control
rem Flow Guard in the image; /Brepro asks for reproducible PE output. NOTE:
rem with /DEBUG the linker still writes a per-link PDB signature into the debug
rem directory, so byte-identical rebuilds are only verified for builds without
rem /DEBUG (the freshness identity comes from the source/script SHA-256 hashes,
rem which are always deterministic). /W4 stays warning-clean; /WX is
rem intentionally not enabled so a newer toolset cannot break release builds.
cl.exe /nologo /O2 /W4 /MD /LD /EHsc /Zi /guard:cf /Brepro ^
    /Fd:"%SIZESCORE_BUILD_DIR%\SizeScoreHook.pdb" ^
    /DSIZESCORE_SOURCE_SHA256=\"%SOURCE_SHA256%\" ^
    /DSIZESCORE_BUILD_SCRIPT_SHA256=\"%SCRIPT_SHA256%\" ^
    "%SIZESCORE_SOURCE%" ^
    /Fo:"%SIZESCORE_BUILD_DIR%\SizeScoreHook.obj" ^
    /Fe:"%~dp0..\Mod\SizeScoreMod\bin\SizeScoreHook.dll" ^
    version.lib ^
    /link /DEBUG /PDB:"%SIZESCORE_BUILD_DIR%\SizeScoreHook.pdb" /Guard:CF /Brepro ^
    /IMPLIB:"%SIZESCORE_BUILD_DIR%\SizeScoreHook.lib"
set ERR=%errorlevel%
del /q "%SIZESCORE_BUILD_DIR%\SizeScoreHook.obj" "%SIZESCORE_BUILD_DIR%\SizeScoreHook.lib" "%SIZESCORE_BUILD_DIR%\SizeScoreHook.exp" 2>nul
if not "%ERR%"=="0" exit /b %ERR%

set "SIZESCORE_DLL=%~dp0..\Mod\SizeScoreMod\bin\SizeScoreHook.dll"
set "SIZESCORE_MANIFEST=%~dp0..\Mod\SizeScoreMod\bin\SizeScoreHook.sha256"
powershell.exe -NoProfile -Command "$dllBytes = [IO.File]::ReadAllBytes($env:SIZESCORE_DLL); $dllHash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($dllBytes)).Replace('-', '').ToLowerInvariant(); $content = \"dll_sha256=$dllHash`nsource_sha256=$env:SOURCE_SHA256`nbuild_script_sha256=$env:SCRIPT_SHA256`n\"; [IO.File]::WriteAllText($env:SIZESCORE_MANIFEST, $content, (New-Object System.Text.UTF8Encoding($false)))"
exit /b %errorlevel%
