@echo off
rem ===========================================================================
rem SizeScoreHook.dll build script for SizeScoreMod.
rem
rem SINGLE SOURCE OF TRUTH FOR THE RELEASE VERSION
rem   SIZESCORE_MOD_VERSION (below) is the only place the version is defined.
rem   It is compiled into the DLL as SIZESCORE_MOD_VERSION=<value> and mirrored
rem   by thunderstore.toml versionNumber, size_math.lua M.VERSION, the newest
rem   CHANGELOG.md release heading and tests/run_tests.py EXPECTED_VERSION.
rem   thunderstore/publish.ps1 rejects a missing marker or any mismatch.
rem
rem HASH CONTRACT (shared with Install-SizeScoreMod.ps1 and publish.ps1)
rem   source_sha256 and build_script_sha256 are SHA-256 over the UTF-8 text after
rem   stripping a leading U+FEFF BOM and folding CRLF/CR to LF; dll_sha256 covers
rem   the raw DLL bytes. The DLL embeds these ASCII markers:
rem     SIZESCORE_MOD_VERSION=<version>
rem     SIZESCORE_SOURCE_SHA256=<source_sha256>
rem     SIZESCORE_BUILD_SCRIPT_SHA256=<build_script_sha256>
rem   and Mod\SizeScoreMod\bin\SizeScoreHook.sha256 records all three hashes
rem   (dll_sha256, source_sha256, build_script_sha256).
rem
rem ATOMIC RELEASE PAIR
rem   cl.exe links into a unique staging directory under native\build. The staged
rem   DLL hash, manifest and embedded markers are validated there; only then are
rem   the DLL and its manifest committed together into Mod\SizeScoreMod\bin. Any
rem   failure after linking but before that commit leaves the previous verified
rem   pair untouched and readable. The commit rolls back from native\build\
rem   previous if either file replace fails.
rem
rem CROSS-SESSION LOCK
rem   Builds and packages serialize on native\build\.sizescore-build.lock: a
rem   helper PowerShell process holds it with FileShare.None and this script
rem   retries for SIZESCORE_LOCK_TIMEOUT_SEC seconds (default 120). Staging only
rem   happens after the lock is held; stale staging directories from a crashed
rem   build are swept at that point, and the lock is released on every exit path.
rem
rem TEST-ONLY FAILURE INJECTION
rem   Setting SIZESCORE_TEST_FAIL_AFTER_LINK=1 exits with code 42 after the
rem   staged pair has been linked and validated, before the commit. It is used by
rem   tests/release_checks.py to prove that an interrupted build leaves the
rem   previous release pair intact. Never set it for a release build.
rem
rem Invoked by users, Install-SizeScoreMod.ps1 and tests. No parameters.
rem ===========================================================================
setlocal EnableExtensions

rem Single source of truth for the release version (finding 33).
set "SIZESCORE_MOD_VERSION=1.1.3"

if not defined SIZESCORE_LOCK_TIMEOUT_SEC set "SIZESCORE_LOCK_TIMEOUT_SEC=120"
if not defined SIZESCORE_LOCK_HOLD_MAX_SEC set "SIZESCORE_LOCK_HOLD_MAX_SEC=900"
set "SIZESCORE_LOCK_TIMEOUT_BAD="
for /f "delims=0123456789" %%A in ("%SIZESCORE_LOCK_TIMEOUT_SEC%") do set "SIZESCORE_LOCK_TIMEOUT_BAD=1"
if defined SIZESCORE_LOCK_TIMEOUT_BAD set "SIZESCORE_LOCK_TIMEOUT_SEC=120"
if "%SIZESCORE_LOCK_TIMEOUT_SEC%"=="" set "SIZESCORE_LOCK_TIMEOUT_SEC=120"

rem ---------------------------------------------------------------------------
rem Locate the MSVC x64 toolchain (PATH, vswhere, then well-known VS dirs).
rem ---------------------------------------------------------------------------
where cl.exe >nul 2>nul
if %errorlevel%==0 goto :tools_ready

set "VCVARS="

set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
if exist "%VSWHERE%" (
    for /f "usebackq delims=" %%I in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do (
        if exist "%%I\VC\Auxiliary\Build\vcvars64.bat" (
            set "VCVARS=%%I\VC\Auxiliary\Build\vcvars64.bat"
        )
    )
)

rem The filtered (-requires) query can return nothing even when the toolset IS
rem installed (observed with VS 2026 Community outside %ProgramFiles%). Fall back
rem to an unfiltered vswhere query; the real check is vcvars64.bat existence.
if not defined VCVARS (
    if exist "%VSWHERE%" (
        for /f "usebackq delims=" %%I in (`"%VSWHERE%" -latest -products * -property installationPath`) do (
            if exist "%%I\VC\Auxiliary\Build\vcvars64.bat" (
                set "VCVARS=%%I\VC\Auxiliary\Build\vcvars64.bat"
            )
        )
    )
)

rem Last resort: probe the well-known VS installation directories.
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

:tools_ready
set "SIZESCORE_SOURCE=%~dp0SizeScoreHook.cpp"
set "SIZESCORE_BUILD_SCRIPT=%~f0"
set "SIZESCORE_BUILD_DIR=%~dp0build"
set "SIZESCORE_BIN_DIR=%~dp0..\Mod\SizeScoreMod\bin"
set "SIZESCORE_DLL=%SIZESCORE_BIN_DIR%\SizeScoreHook.dll"
set "SIZESCORE_MANIFEST=%SIZESCORE_BIN_DIR%\SizeScoreHook.sha256"
set "SIZESCORE_PDB=%SIZESCORE_BUILD_DIR%\SizeScoreHook.pdb"
set "SIZESCORE_PREVIOUS_DIR=%SIZESCORE_BUILD_DIR%\previous"
set "SIZESCORE_HAVE_BACKUP=0"
set "SIZESCORE_DLL_COMMITTED=0"
set "SIZESCORE_MANIFEST_COMMITTED=0"
set "SIZESCORE_FAIL_CODE=1"

if not exist "%SIZESCORE_BUILD_DIR%" mkdir "%SIZESCORE_BUILD_DIR%"
if not exist "%SIZESCORE_BIN_DIR%" mkdir "%SIZESCORE_BIN_DIR%"
if not exist "%SIZESCORE_BUILD_DIR%" (
    echo ERROR: could not create native build directory "%SIZESCORE_BUILD_DIR%".
    exit /b 1
)
if not exist "%SIZESCORE_SOURCE%" (
    echo ERROR: native source file not found: "%SIZESCORE_SOURCE%".
    exit /b 1
)
if not exist "%SIZESCORE_BUILD_SCRIPT%" (
    echo ERROR: build script not found: "%SIZESCORE_BUILD_SCRIPT%".
    exit /b 1
)

rem ---------------------------------------------------------------------------
rem Cross-session build/package lock (finding 29). A helper PowerShell process
rem holds native\build\.sizescore-build.lock with FileShare.None; this script
rem waits for its ready flag with a bounded retry. The lock is released on every
rem exit path after it has been acquired.
rem ---------------------------------------------------------------------------
set "SIZESCORE_LOCK_FILE=%SIZESCORE_BUILD_DIR%\.sizescore-build.lock"
set "SIZESCORE_LOCK_TAG=%RANDOM%%RANDOM%%RANDOM%"
set "SIZESCORE_LOCK_READY=%TEMP%\sizescore_lock_%SIZESCORE_LOCK_TAG%.ready"
set "SIZESCORE_LOCK_RELEASE=%TEMP%\sizescore_lock_%SIZESCORE_LOCK_TAG%.release"
set "SIZESCORE_LOCK_FAILED=%TEMP%\sizescore_lock_%SIZESCORE_LOCK_TAG%.failed"
set "SIZESCORE_LOCK_SCRIPT=%SIZESCORE_BUILD_DIR%\lock-holder-%SIZESCORE_LOCK_TAG%.ps1"
set "SIZESCORE_LOCK_STARTED=0"
call :holderwrite
if errorlevel 1 exit /b 1
start "SizeScoreMod build lock" /b "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%SIZESCORE_LOCK_SCRIPT%"
set "SIZESCORE_LOCK_STARTED=1"
set /a SIZESCORE_LOCK_WAITS=%SIZESCORE_LOCK_TIMEOUT_SEC%+20
call :grab_lock
if errorlevel 1 (
    del /q "%SIZESCORE_LOCK_READY%" 2>nul
    del /q "%SIZESCORE_LOCK_RELEASE%" 2>nul
    del /q "%SIZESCORE_LOCK_FAILED%" 2>nul
    del /q "%SIZESCORE_LOCK_SCRIPT%" 2>nul
    echo ERROR: could not acquire the SizeScoreMod build/package lock "%SIZESCORE_LOCK_FILE%"
    echo        within %SIZESCORE_LOCK_TIMEOUT_SEC%s ^(override with SIZESCORE_LOCK_TIMEOUT_SEC^).
    echo        Wait for the other build/package to finish and retry.
    exit /b 1
)

rem The lock is held: remove stale staging directories from an interrupted build
rem (no other build/package can own them now), then create this build's unique
rem staging directory on the destination volume.
call :sweep_stage
set "SIZESCORE_STAGE=%SIZESCORE_BUILD_DIR%\stage_%RANDOM%%RANDOM%%RANDOM%"
if exist "%SIZESCORE_STAGE%" rmdir /s /q "%SIZESCORE_STAGE%" 2>nul
mkdir "%SIZESCORE_STAGE%"
if not exist "%SIZESCORE_STAGE%" (
    echo ERROR: could not create staging directory "%SIZESCORE_STAGE%".
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)
set "SIZESCORE_STAGE_DLL=%SIZESCORE_STAGE%\SizeScoreHook.dll"
set "SIZESCORE_STAGE_MANIFEST=%SIZESCORE_STAGE%\SizeScoreHook.sha256"

rem ---------------------------------------------------------------------------
rem Freshness hashes (hash contract above). Both hashes are computed in ONE
rem PowerShell invocation and validated as ^[0-9a-f]{64}$ before they reach the
rem compiler or the manifest; paths travel through environment variables.
rem ---------------------------------------------------------------------------
set "SIZESCORE_HASH_FILE=%TEMP%\sizescore_build_hashes_%RANDOM%%RANDOM%.txt"
del /q "%SIZESCORE_HASH_FILE%" 2>nul
powershell.exe -NoProfile -Command "$ErrorActionPreference='Stop'; $norm = { param($p) $t = [IO.File]::ReadAllText($p); if ($t.Length -gt 0 -and $t[0] -eq [char]0xFEFF) { $t = $t.Substring(1) }; $t = $t -replace '\r\n?', [string][char]10; $bytes = [Text.Encoding]::UTF8.GetBytes($t); $sha = [Security.Cryptography.SHA256]::Create(); ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() }; $s = (& $norm $env:SIZESCORE_SOURCE); $b = (& $norm $env:SIZESCORE_BUILD_SCRIPT); if ($s -notmatch '^[0-9a-f]{64}$' -or $b -notmatch '^[0-9a-f]{64}$') { exit 2 }; $lines = @(('source_sha256=' + $s), ('build_script_sha256=' + $b)); [IO.File]::WriteAllText($env:SIZESCORE_HASH_FILE, (($lines -join [string][char]10) + [string][char]10), (New-Object System.Text.UTF8Encoding($false)))"
if not "%errorlevel%"=="0" (
    del /q "%SIZESCORE_HASH_FILE%" 2>nul
    echo ERROR: could not hash native\SizeScoreHook.cpp and native\build.bat.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)
set "SOURCE_SHA256="
set "SCRIPT_SHA256="
for /f "usebackq tokens=1,* delims==" %%K in ("%SIZESCORE_HASH_FILE%") do (
    if /i "%%K"=="source_sha256" set "SOURCE_SHA256=%%L"
    if /i "%%K"=="build_script_sha256" set "SCRIPT_SHA256=%%L"
)
del /q "%SIZESCORE_HASH_FILE%" 2>nul
call :hashcheck "%SOURCE_SHA256%"
if errorlevel 1 (
    echo ERROR: unexpected SHA-256 for native\SizeScoreHook.cpp.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)
call :hashcheck "%SCRIPT_SHA256%"
if errorlevel 1 (
    echo ERROR: unexpected SHA-256 for native\build.bat.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)

rem ---------------------------------------------------------------------------
rem Compile into the staging directory. /PDBALTPATH:%_PDB% keeps the maintainer
rem path out of the image; /INCREMENTAL:NO keeps the .ilk away; the PDB stays in
rem native\build (it is not part of the release pair).
rem ---------------------------------------------------------------------------
del /q "%SIZESCORE_PDB%" 2>nul
cl.exe /nologo /O2 /W4 /MD /LD /EHsc /Zi /guard:cf /Brepro ^
    /Fd:"%SIZESCORE_PDB%" ^
    /DSIZESCORE_MOD_VERSION=\"%SIZESCORE_MOD_VERSION%\" ^
    /DSIZESCORE_SOURCE_SHA256=\"%SOURCE_SHA256%\" ^
    /DSIZESCORE_BUILD_SCRIPT_SHA256=\"%SCRIPT_SHA256%\" ^
    "%SIZESCORE_SOURCE%" ^
    /Fo:"%SIZESCORE_STAGE%\SizeScoreHook.obj" ^
    /Fe:"%SIZESCORE_STAGE_DLL%" ^
    version.lib ^
    /link /DEBUG /INCREMENTAL:NO /PDB:"%SIZESCORE_PDB%" /PDBALTPATH:%%_PDB%% /Guard:CF /Brepro ^
    /IMPLIB:"%SIZESCORE_STAGE%\SizeScoreHook.lib"
if errorlevel 1 (
    echo ERROR: cl.exe failed to compile/link the staged SizeScoreHook.dll.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)
del /q "%SIZESCORE_STAGE%\SizeScoreHook.obj" "%SIZESCORE_STAGE%\SizeScoreHook.lib" "%SIZESCORE_STAGE%\SizeScoreHook.exp" 2>nul
if not exist "%SIZESCORE_STAGE_DLL%" (
    echo ERROR: the linker reported success but "%SIZESCORE_STAGE_DLL%" is missing.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)

rem ---------------------------------------------------------------------------
rem Validate the staged pair: hash the DLL bytes, require all three embedded
rem ASCII markers, then write and re-read the staged manifest.
rem ---------------------------------------------------------------------------
powershell.exe -NoProfile -Command "$ErrorActionPreference='Stop'; $dll = $env:SIZESCORE_STAGE_DLL; $src = $env:SOURCE_SHA256; $scr = $env:SCRIPT_SHA256; $ver = $env:SIZESCORE_MOD_VERSION; if ($src -notmatch '^[0-9a-f]{64}$' -or $scr -notmatch '^[0-9a-f]{64}$') { [Console]::Error.WriteLine('invalid staged hash token'); exit 2 }; $bytes = [IO.File]::ReadAllBytes($dll); $sha = [Security.Cryptography.SHA256]::Create(); $dllHash = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant(); $ascii = [Text.Encoding]::ASCII.GetString($bytes); $missing = @(); foreach ($needle in @(('SIZESCORE_MOD_VERSION=' + $ver), ('SIZESCORE_SOURCE_SHA256=' + $src), ('SIZESCORE_BUILD_SCRIPT_SHA256=' + $scr))) { if (-not $ascii.Contains($needle)) { $missing += $needle } }; if ($missing.Count -gt 0) { [Console]::Error.WriteLine('staged DLL is missing embedded marker(s): ' + ($missing -join ', ')); exit 3 }; $lines = @(('dll_sha256=' + $dllHash), ('source_sha256=' + $src), ('build_script_sha256=' + $scr)); [IO.File]::WriteAllText($env:SIZESCORE_STAGE_MANIFEST, (($lines -join [string][char]10) + [string][char]10), (New-Object System.Text.UTF8Encoding($false))); $back = [IO.File]::ReadAllText($env:SIZESCORE_STAGE_MANIFEST); if (-not $back.Contains('dll_sha256=' + $dllHash) -or -not $back.Contains('source_sha256=' + $src) -or -not $back.Contains('build_script_sha256=' + $scr)) { [Console]::Error.WriteLine('staged manifest round-trip verification failed'); exit 4 }; exit 0"
if errorlevel 3 (
    echo ERROR: the freshly linked DLL does not embed the expected release markers.
    echo        Expected SIZESCORE_MOD_VERSION / SIZESCORE_SOURCE_SHA256 /
    echo        SIZESCORE_BUILD_SCRIPT_SHA256 to be compiled in by cl.exe.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)
if not "%errorlevel%"=="0" (
    echo ERROR: could not validate and hash the staged DLL/manifest pair.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)

rem ---------------------------------------------------------------------------
rem Test-only failure injection (finding 23 acceptance). The staged pair is
rem linked and validated at this point; the committed release pair is untouched.
rem ---------------------------------------------------------------------------
if not "%SIZESCORE_TEST_FAIL_AFTER_LINK%"=="1" goto :preserve
set "SIZESCORE_FAIL_CODE=42"
call :injectmsg
goto :buildfail

:preserve
rem Preserve the previous verified pair so that a failed commit can roll back and
rem the old release remains readable/valid.
call :prevpair
if errorlevel 2 (
    echo ERROR: could not copy the previous verified release pair to "%SIZESCORE_PREVIOUS_DIR%".
    echo        Close any application holding Mod\SizeScoreMod\bin files and retry.
    set "SIZESCORE_FAIL_CODE=1"
    goto :buildfail
)

rem ---------------------------------------------------------------------------
rem Commit both files together (rename on the same volume), then verify the
rem committed pair. Any failure rolls the previous pair back.
rem ---------------------------------------------------------------------------
move /y "%SIZESCORE_STAGE_DLL%" "%SIZESCORE_DLL%" >nul 2>&1
if errorlevel 1 goto :commitfail
set "SIZESCORE_DLL_COMMITTED=1"
move /y "%SIZESCORE_STAGE_MANIFEST%" "%SIZESCORE_MANIFEST%" >nul 2>&1
if errorlevel 1 goto :commitfail
set "SIZESCORE_MANIFEST_COMMITTED=1"
call :verifypair
if errorlevel 1 goto :commitfail

call :cleanstage
call :unlock
echo.
echo SizeScoreHook.dll built and committed atomically:
echo   DLL:      "%SIZESCORE_DLL%"
echo   manifest: "%SIZESCORE_MANIFEST%"
echo   source_sha256:       %SOURCE_SHA256%
echo   build_script_sha256: %SCRIPT_SHA256%
if "%SIZESCORE_HAVE_BACKUP%"=="1" echo   previous verified pair preserved in "%SIZESCORE_PREVIOUS_DIR%"
exit /b 0

:commitfail
echo ERROR: could not commit the staged release pair to "%SIZESCORE_BIN_DIR%".
if not "%SIZESCORE_HAVE_BACKUP%"=="1" (
    rem First build (no previous pair): remove any partially committed file so
    rem no mixed DLL/manifest pair survives the failure.
    if "%SIZESCORE_MANIFEST_COMMITTED%"=="1" del /q "%SIZESCORE_MANIFEST%" 2>nul
    if "%SIZESCORE_DLL_COMMITTED%"=="1" del /q "%SIZESCORE_DLL%" 2>nul
) else (
    copy /y "%SIZESCORE_PREVIOUS_DIR%\SizeScoreHook.dll" "%SIZESCORE_DLL%" >nul 2>&1
    copy /y "%SIZESCORE_PREVIOUS_DIR%\SizeScoreHook.sha256" "%SIZESCORE_MANIFEST%" >nul 2>&1
    echo Restored the previous verified release pair "%SIZESCORE_BIN_DIR%".
    echo The rollback copy remains in "%SIZESCORE_PREVIOUS_DIR%".
)
set "SIZESCORE_FAIL_CODE=1"
goto :buildfail

rem ===========================================================================
rem Subroutines
rem ===========================================================================

rem Waits (bounded) until the helper process holds the cross-session lock.
rem Returns 0 when the lock is held and 1 on timeout/failure.
:grab_lock
if exist "%SIZESCORE_LOCK_FAILED%" goto :grabfail
if exist "%SIZESCORE_LOCK_READY%" exit /b 0
if %SIZESCORE_LOCK_WAITS% LEQ 0 goto :grabfail
set /a SIZESCORE_LOCK_WAITS-=1
ping -n 2 127.0.0.1 >nul
goto :grab_lock
:grabfail
set "SIZESCORE_LOCK_STARTED=0"
if exist "%SIZESCORE_LOCK_FAILED%" (
    echo        lock helper reported:
    type "%SIZESCORE_LOCK_FAILED%"
)
exit /b 1

:sweep_stage
for /d %%D in ("%SIZESCORE_BUILD_DIR%\stage_*") do rmdir /s /q "%%~fD" 2>nul
exit /b 0

:prevpair
set "SIZESCORE_HAVE_BACKUP=0"
if not exist "%SIZESCORE_DLL%" if not exist "%SIZESCORE_MANIFEST%" exit /b 0
call :verifypair
if errorlevel 1 (
    echo WARNING: the files in "%SIZESCORE_BIN_DIR%" are not a verified DLL+manifest pair;
    echo          the build will replace them without a rollback copy.
    exit /b 0
)
if not exist "%SIZESCORE_PREVIOUS_DIR%" mkdir "%SIZESCORE_PREVIOUS_DIR%"
if not exist "%SIZESCORE_PREVIOUS_DIR%" exit /b 2
copy /y "%SIZESCORE_DLL%" "%SIZESCORE_PREVIOUS_DIR%\SizeScoreHook.dll" >nul 2>&1
if errorlevel 1 exit /b 2
copy /y "%SIZESCORE_MANIFEST%" "%SIZESCORE_PREVIOUS_DIR%\SizeScoreHook.sha256" >nul 2>&1
if errorlevel 1 exit /b 2
set "SIZESCORE_HAVE_BACKUP=1"
exit /b 0

rem Verifies that Mod\SizeScoreMod\bin holds an internally consistent release
rem pair: manifest fields are 64-hex, the manifest dll_sha256 matches the DLL
rem bytes, and the DLL embeds source/build-script markers equal to the manifest
rem values (this works for both the new pair and a restored older pair).
:verifypair
powershell.exe -NoProfile -Command "$ErrorActionPreference='Stop'; $dll = $env:SIZESCORE_DLL; $man = $env:SIZESCORE_MANIFEST; if (-not (Test-Path -LiteralPath $dll) -or -not (Test-Path -LiteralPath $man)) { exit 2 }; $kv = @{}; foreach ($line in (Get-Content -LiteralPath $man)) { $t = $line.Trim(); if ($t -match '^([^=]+)=(.+)$') { $kv[$matches[1].Trim()] = $matches[2].Trim().ToLowerInvariant() } }; foreach ($key in @('dll_sha256', 'source_sha256', 'build_script_sha256')) { if (-not $kv.ContainsKey($key) -or $kv[$key] -notmatch '^[0-9a-f]{64}$') { exit 3 } }; $bytes = [IO.File]::ReadAllBytes($dll); $sha = [Security.Cryptography.SHA256]::Create(); $actual = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant(); if ($actual -ne $kv['dll_sha256']) { exit 4 }; $ascii = [Text.Encoding]::ASCII.GetString($bytes); if (-not $ascii.Contains('SIZESCORE_SOURCE_SHA256=' + $kv['source_sha256'])) { exit 5 }; if (-not $ascii.Contains('SIZESCORE_BUILD_SCRIPT_SHA256=' + $kv['build_script_sha256'])) { exit 6 }; if (-not $ascii.Contains('SIZESCORE_MOD_VERSION=')) { exit 7 }; exit 0"
if errorlevel 1 (
    echo WARNING: DLL+manifest pair verification failed in "%SIZESCORE_BIN_DIR%".
    exit /b 1
)
exit /b 0

:cleanstage
if not defined SIZESCORE_STAGE exit /b 0
if exist "%SIZESCORE_STAGE%" rmdir /s /q "%SIZESCORE_STAGE%" 2>nul
set "SIZESCORE_STAGE="
exit /b 0

:holderwrite
> "%SIZESCORE_LOCK_SCRIPT%" echo $ErrorActionPreference = 'Stop'
>>"%SIZESCORE_LOCK_SCRIPT%" echo $lockFile = $env:SIZESCORE_LOCK_FILE
>>"%SIZESCORE_LOCK_SCRIPT%" echo $ready = $env:SIZESCORE_LOCK_READY
>>"%SIZESCORE_LOCK_SCRIPT%" echo $release = $env:SIZESCORE_LOCK_RELEASE
>>"%SIZESCORE_LOCK_SCRIPT%" echo $failed = $env:SIZESCORE_LOCK_FAILED
>>"%SIZESCORE_LOCK_SCRIPT%" echo $timeout = [int]$env:SIZESCORE_LOCK_TIMEOUT_SEC
>>"%SIZESCORE_LOCK_SCRIPT%" echo $holdMax = [int]$env:SIZESCORE_LOCK_HOLD_MAX_SEC
>>"%SIZESCORE_LOCK_SCRIPT%" echo try {
>>"%SIZESCORE_LOCK_SCRIPT%" echo     $deadline = (Get-Date).AddSeconds($timeout)
>>"%SIZESCORE_LOCK_SCRIPT%" echo     $fs = $null
>>"%SIZESCORE_LOCK_SCRIPT%" echo     while ($null -eq $fs) {
>>"%SIZESCORE_LOCK_SCRIPT%" echo         try { $fs = [IO.File]::Open($lockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
>>"%SIZESCORE_LOCK_SCRIPT%" echo         catch { if ((Get-Date) -gt $deadline) { [IO.File]::WriteAllText($failed, 'lock busy'); exit 3 }; Start-Sleep -Milliseconds 150 }
>>"%SIZESCORE_LOCK_SCRIPT%" echo     }
>>"%SIZESCORE_LOCK_SCRIPT%" echo     try {
>>"%SIZESCORE_LOCK_SCRIPT%" echo         [IO.File]::WriteAllText($ready, [string]$PID)
>>"%SIZESCORE_LOCK_SCRIPT%" echo         $holdDeadline = (Get-Date).AddSeconds($holdMax)
>>"%SIZESCORE_LOCK_SCRIPT%" echo         while (-not (Test-Path -LiteralPath $release)) {
>>"%SIZESCORE_LOCK_SCRIPT%" echo             if ((Get-Date) -gt $holdDeadline) { break }
>>"%SIZESCORE_LOCK_SCRIPT%" echo             Start-Sleep -Milliseconds 150
>>"%SIZESCORE_LOCK_SCRIPT%" echo         }
>>"%SIZESCORE_LOCK_SCRIPT%" echo     } finally {
>>"%SIZESCORE_LOCK_SCRIPT%" echo         $fs.Dispose()
>>"%SIZESCORE_LOCK_SCRIPT%" echo     }
>>"%SIZESCORE_LOCK_SCRIPT%" echo     Remove-Item -LiteralPath $ready -Force -ErrorAction SilentlyContinue
>>"%SIZESCORE_LOCK_SCRIPT%" echo     Remove-Item -LiteralPath $release -Force -ErrorAction SilentlyContinue
>>"%SIZESCORE_LOCK_SCRIPT%" echo     exit 0
>>"%SIZESCORE_LOCK_SCRIPT%" echo } catch {
>>"%SIZESCORE_LOCK_SCRIPT%" echo     try { [IO.File]::WriteAllText($failed, ('lock helper error: ' + $_.Exception.Message)) } catch {}
>>"%SIZESCORE_LOCK_SCRIPT%" echo     exit 4
>>"%SIZESCORE_LOCK_SCRIPT%" echo }
if not exist "%SIZESCORE_LOCK_SCRIPT%" (
    echo ERROR: could not write the build-lock helper script "%SIZESCORE_LOCK_SCRIPT%".
    exit /b 1
)
exit /b 0

rem Messages for the failure path (kept separate so the injected test hook can
rem use the same exit path without duplicating cleanup code).
:injectmsg
echo TEST-ONLY: SIZESCORE_TEST_FAIL_AFTER_LINK=1 - injected failure after link, before commit.
exit /b 0

:buildfail
call :cleanstage
call :unlock
if "%SIZESCORE_FAIL_CODE%"=="42" (
    echo TEST-ONLY: interrupted build after link; the previous release pair was not touched.
) else (
    echo ERROR: SizeScoreMod native build failed ^(exit code %SIZESCORE_FAIL_CODE%^).
)
exit /b %SIZESCORE_FAIL_CODE%

:unlock
if not "%SIZESCORE_LOCK_STARTED%"=="1" exit /b 0
set "SIZESCORE_LOCK_STARTED=0"
> "%SIZESCORE_LOCK_RELEASE%" echo.
rem Give the holder process (150 ms poll) up to ~10 s to see the release flag
rem and close its FileShare.None handle.
for /l %%D in (1,1,10) do if exist "%SIZESCORE_LOCK_READY%" ping -n 2 127.0.0.1 >nul
if not exist "%SIZESCORE_LOCK_READY%" del /q "%SIZESCORE_LOCK_RELEASE%" 2>nul
if not exist "%SIZESCORE_LOCK_READY%" del /q "%SIZESCORE_LOCK_FILE%" 2>nul
del /q "%SIZESCORE_LOCK_SCRIPT%" 2>nul
exit /b 0

:hashcheck
set "SHA=%~1"
if "%SHA:~64%"=="" if not "%SHA:~63%"=="" exit /b 0
exit /b 1
