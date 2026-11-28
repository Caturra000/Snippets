@echo off
chcp 65001 >nul
setlocal

set "PS1=%~dp0SSIM-Downscale-JPG.ps1"

if not exist "%PS1%" (
    echo [错误] 找不到 SSIM-Downscale-JPG.ps1
    pause
    exit /b 1
)

if "%~1"=="" (
    echo.
    echo  把 .jpg 文件 ^(可多选^) 或整个文件夹拖到本文件上即可。
    echo.
    pause
    exit /b 1
)

rem 优先使用 PowerShell 7，没有就退回 Windows PowerShell
where pwsh.exe >nul 2>&1
if %ERRORLEVEL%==0 (
    pwsh.exe -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%PS1%" %*
) else (
    powershell.exe -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%PS1%" %*
)

echo.
pause
endlocal