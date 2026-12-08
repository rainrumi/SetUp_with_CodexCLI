$ErrorActionPreference = "Stop"
$projectDir = Split-Path -Parent $PSScriptRoot
$targetDir = Join-Path $env:LOCALAPPDATA "Programs\Python\Python314"
$targetPython = Join-Path $targetDir "python.exe"
$windowsApps = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps"

function Test-GuiPython {
    param([string]$Path)

    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            & $Path -B -c 'import sys, tkinter; tkinter.Tcl(); sys.exit(0 if sys.version_info >= (3, 7) else 1)' 2>$null | Out-Null
            return ($LASTEXITCODE -eq 0)
        }
    }
    catch {
        # A broken installation should not prevent trying the next one.
    }
    return $false
}

function Find-GuiPython {
    $candidates = @($targetPython)
    foreach ($command in (Get-Command python.exe -CommandType Application -All -ErrorAction SilentlyContinue)) {
        # Windows includes an alias that can open the Store on a PC without Python.
        if ((Split-Path -Parent $command.Source) -ne $windowsApps) {
            $candidates += $command.Source
        }
    }

    foreach ($registryRoot in @("HKCU:\Software\Python", "HKLM:\Software\Python", "HKLM:\Software\WOW6432Node\Python")) {
        foreach ($key in (Get-Item -Path "$registryRoot\*\*\InstallPath" -ErrorAction SilentlyContinue)) {
            $registeredExe = $key.GetValue("ExecutablePath")
            $registeredDir = $key.GetValue("")
            if ($registeredExe) {
                $candidates += $registeredExe
            }
            elseif ($registeredDir) {
                $candidates += Join-Path $registeredDir "python.exe"
            }
        }
    }

    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (Test-GuiPython $candidate) {
            return $candidate
        }
    }
}

try {
    $pythonExe = Find-GuiPython

    if ($pythonExe) {
        Set-Location -LiteralPath $projectDir
        $guiScript = Join-Path $projectDir "app\setup_gui.py"
        if (-not (Test-Path -LiteralPath $guiScript -PathType Leaf)) {
            throw "GUI script was not found: $guiScript"
        }
        $resourceDir = Join-Path $projectDir "resource"
        [IO.Directory]::CreateDirectory($resourceDir) | Out-Null

        $pythonw = Join-Path (Split-Path -Parent $pythonExe) "pythonw.exe"
        if ($args.Count -eq 0 -and (Test-Path -LiteralPath $pythonw -PathType Leaf)) {
            Start-Process -FilePath $pythonw -ArgumentList ('"{0}"' -f $guiScript) -WorkingDirectory $projectDir
            exit 0
        }

        & $pythonExe $guiScript @args
        exit $LASTEXITCODE
    }

    Write-Host "GUI の起動に必要な Python 3 (tkinter 付き) が見つかりません。"
    Write-Host "  1. Python を導入する"
    Write-Host "  2. 簡易版のツールセットアップを実行する"
    do {
        $selection = ([string](Read-Host "1 または 2 を入力 (Enter で終了)")).Trim()
    } until ($selection -in @("1", "2", ""))

    if ($selection -eq "2") {
        Set-Location -LiteralPath $projectDir
        & "$PSHOME\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File .\app\install_all.ps1 -Force
        exit $LASTEXITCODE
    }
    if ($selection -eq "") {
        exit 0
    }

    if ($env:PROCESSOR_ARCHITECTURE -ne "AMD64" -and $env:PROCESSOR_ARCHITEW6432 -ne "AMD64") {
        throw "Automatic Python installation requires Windows x64."
    }

    $version = "3.14.10"
    $installerName = "python-$version-amd64.exe"
    $installerUrl = "https://www.python.org/ftp/python/$version/$installerName"
    # SHA-256 from https://www.python.org/downloads/release/python-31410/
    $expectedHash = "92480239264744fe0386a1bd8275786fefa126e3129e56a68e22b52c73329965"
    $logDir = Join-Path $PSScriptRoot "logs"
    [IO.Directory]::CreateDirectory($logDir) | Out-Null
    $logPath = Join-Path $logDir "python-install-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$PID.log"

    $tempDir = Join-Path ([IO.Path]::GetTempPath()) "setup-python-$([guid]::NewGuid())"
    [IO.Directory]::CreateDirectory($tempDir) | Out-Null
    $installerPath = Join-Path $tempDir $installerName
    try {
        Write-Host "Downloading Python $version (x64) from python.org..."
        $ProgressPreference = "SilentlyContinue"
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $installerUrl -UseBasicParsing -TimeoutSec 120 -OutFile $installerPath
        if ((Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash -ne $expectedHash) {
            throw "The Python installer SHA-256 does not match the official release."
        }

        Write-Host "Installing Python and tkinter for the current Windows user..."
        $installerArgs = @(
            "/quiet", "/norestart", "/log", ('"{0}"' -f $logPath),
            "InstallAllUsers=0", ('TargetDir="{0}"' -f $targetDir),
            "PrependPath=1", "Include_tcltk=1", "Include_launcher=0", "Include_test=0"
        )
        $process = Start-Process -FilePath $installerPath -ArgumentList $installerArgs -WorkingDirectory $tempDir -Wait -PassThru
        if ($process.ExitCode -eq 3010) {
            Write-Host "Python installation requires a Windows restart. Log: $logPath"
            exit 3010
        }
        if ($process.ExitCode -ne 0) {
            throw "Python installer exited with code $($process.ExitCode). Log: $logPath"
        }
        if (-not (Find-GuiPython)) {
            throw "Python with tkinter could not be verified after installation. Log: $logPath"
        }
    }
    finally {
        Remove-Item -LiteralPath $installerPath -ErrorAction SilentlyContinue
        if (-not (Get-ChildItem -LiteralPath $tempDir -Force -ErrorAction SilentlyContinue)) {
            [IO.Directory]::Delete($tempDir)
        }
    }

    Write-Host ""
    Write-Host "Python と tkinter のインストールが完了しました。"
    Write-Host "GUI を開くには、もう一度 LAUNCH_GUI.bat をクリックしてください。"
    Write-Host "任意のキーを押すと終了します。"
    & $env:ComSpec /d /c "pause >nul"
    exit 0
}
catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
