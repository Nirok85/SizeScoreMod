@echo off
call "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat"
if errorlevel 1 exit /b 1
if not exist "%~dp0..\Mod\SizeScoreMod\bin" mkdir "%~dp0..\Mod\SizeScoreMod\bin"
cl.exe /nologo /O2 /W4 /MD /LD /EHsc "%~dp0SizeScoreHook.cpp" /Fo:"%~dp0SizeScoreHook.obj" /Fe:"%~dp0..\Mod\SizeScoreMod\bin\SizeScoreHook.dll" /link /IMPLIB:"%~dp0SizeScoreHook.lib"
set ERR=%errorlevel%
del /q "%~dp0SizeScoreHook.obj" "%~dp0SizeScoreHook.lib" "%~dp0SizeScoreHook.exp" 2>nul
exit /b %ERR%
