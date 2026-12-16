@echo off
rem win-shell.cmd [bash arguments]
rem
rem The only supported way to enter the rust-mos-sync build shell on Windows.
rem Loads the 64-bit MSVC environment of the newest Visual Studio 2022 (or
rem Build Tools) that has the C++ x64 tools (vswhere + vcvars64.bat), then
rem starts Git for Windows' bash as a login shell in the repository root.
rem The scripts/ pipeline (fetch, apply, build-llvm, build-sdk, build-rust,
rem test, dist) runs unchanged from there; scripts/lib.sh refuses to run on
rem Windows when cl.exe is not on PATH.
rem
rem   scripts\win-shell.cmd                       interactive shell (bash --login -i)
rem   scripts\win-shell.cmd -c "scripts/test.sh"  run one command and exit
rem
rem Any arguments replace the default "-i" and are passed to bash as they are.
setlocal

set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
if not exist "%VSWHERE%" (
    echo error: vswhere.exe not found; install Visual Studio 2022 Build Tools with "Desktop development with C++" 1>&2
    exit /b 1
)
set "VSINSTALL="
for /f "usebackq delims=" %%i in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "VSINSTALL=%%i"
if not defined VSINSTALL (
    echo error: no Visual Studio installation with the x64 C++ tools found 1>&2
    exit /b 1
)
if not exist "%VSINSTALL%\VC\Auxiliary\Build\vcvars64.bat" (
    echo error: "%VSINSTALL%\VC\Auxiliary\Build\vcvars64.bat" missing 1>&2
    exit /b 1
)
rem vcvarsall.bat itself looks for vswhere.exe on PATH.
set "PATH=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer;%PATH%"
call "%VSINSTALL%\VC\Auxiliary\Build\vcvars64.bat" >nul || exit /b 1

set "GITBASH=%ProgramFiles%\Git\bin\bash.exe"
if not exist "%GITBASH%" (
    echo error: "%GITBASH%" not found; install Git for Windows 1>&2
    exit /b 1
)

rem Start in the repository root and keep it (no cd to $HOME by the profile).
cd /d "%~dp0.."
set CHERE_INVOKING=1
if "%~1"=="" (
    "%GITBASH%" --login -i
) else (
    "%GITBASH%" --login %*
)
exit /b %ERRORLEVEL%
