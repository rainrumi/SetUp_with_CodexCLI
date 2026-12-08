param(
    [switch]$DryRun,
    [switch]$Force,
    [switch]$NoElevate,
    [switch]$SkipChromeTabs,
    [switch]$SkipAppLaunches,
    [switch]$DeferChatGPTInstall,
    [string]$InstallRoot = "C:\Tools",
    [string]$SoftwareIds = "",
    [string]$LaunchAppIds = "",
    [string]$BrowserTabIds = "",
    [ValidateSet("Desktop", "Web", "None")][string]$ChatGPTMode = "Desktop",
    [switch]$GuiOutput,
    [ValidatePattern('^[a-f0-9]{32}$')][string]$ElevationRunId
)

$ErrorActionPreference = "Stop"
if ($GuiOutput) {
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
}

$Script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script:BaseDir = Split-Path -Parent $Script:AppDir
$Script:ResourceDir = Join-Path $Script:BaseDir "resource"
$Script:ConfigPath = Join-Path $Script:AppDir "config\software.json"
$Script:LogDir = Join-Path $Script:AppDir "logs"
$Script:MainLog = Join-Path $Script:LogDir "install.log"
$Script:ElevationErrorPath = if ($ElevationRunId) {
    Join-Path $Script:LogDir "setup-errors-$ElevationRunId.txt"
}
$Script:Results = New-Object System.Collections.Generic.List[object]
$Script:GitInstallJob = $null
$Script:SelectedSoftwareIds = @()
$Script:SelectedLaunchAppIds = @()
$Script:SelectedBrowserTabIds = @()
# WinGet reports these HRESULTs as signed Int32 process exit codes.
$Script:WingetAlreadyInstalledExitCodes = @(
    0x8A15002B # No applicable update for the installed package
    0x8A150061 # Package already installed
    0x8A15010D # Another version already installed
    0x8A15010E # A higher version already installed
)

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR", "DRYRUN")][string]$Level = "INFO"
    )

    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    try {
        if (-not (Test-Path -LiteralPath $Script:LogDir)) {
            New-Item -ItemType Directory -Path $Script:LogDir -Force | Out-Null
        }
        Add-Content -LiteralPath $Script:MainLog -Value $line -Encoding UTF8
    }
    catch {
        $_.Exception.Data["SetupErrorCode"] = "SU004"
        throw
    }
    Write-Host $line
}

function Stop-Setup {
    param([string]$Code, [string]$Message)

    $exception = [InvalidOperationException]::new($Message)
    $exception.Data["SetupErrorCode"] = $Code
    throw $exception
}

function Write-SetupFailure {
    param([System.Management.Automation.ErrorRecord]$Failure)

    $code = $Failure.Exception.Data["SetupErrorCode"]
    if (-not $code) { $code = "SU999" }
    $step = $Failure.Exception.Data["SetupStep"]
    $message = $Failure.Exception.Message
    if ($step) { $message = "{0}: {1}" -f $step, $message }
    $entry = "[SETUP-ERROR] $code $($message -replace '[\r\n]+', ' ')"
    Write-Host $entry

    # A RunAs child has its own console. Keep its report separate from install.log.
    if ($Script:ElevationErrorPath) {
        Add-Content -LiteralPath $Script:ElevationErrorPath -Value $entry -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    try {
        Write-Log "[$code] $message" "ERROR"
    }
    catch {
        Write-Host "Could not write install.log: $($_.Exception.Message)"
    }
}

function Add-Result {
    param(
        [string]$Name,
        [string]$Status,
        [string]$Message
    )

    $Script:Results.Add([pscustomobject]@{
        Name = $Name
        Status = $Status
        Message = $Message
    }) | Out-Null
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Resolve-IdList {
    param(
        [string]$RawValue,
        [string[]]$DefaultIds
    )

    if ([string]::IsNullOrWhiteSpace($RawValue)) {
        return @($DefaultIds)
    }

    if ($RawValue.Trim().ToUpperInvariant() -eq "NONE") {
        return @()
    }

    return @(
        $RawValue.Split(",") |
            ForEach-Object { $_.Trim().ToLowerInvariant() } |
            Where-Object { $_ -ne "" }
    )
}

function Initialize-Selections {
    $config = Get-ConfiguredSoftware
    $defaultSoftware = @($config.software | Where-Object { $_.defaultSelected -eq $true } | ForEach-Object { $_.id })
    if ($defaultSoftware.Count -eq 0) {
        $defaultSoftware = @("7zip", "godot", "node", "git", "sourcetree", "vscode", "codex", "chatgpt")
    }

    $defaultLaunchApps = @($config.software | Where-Object { $_.defaultLaunch -eq $true } | ForEach-Object { $_.id })
    if ($defaultLaunchApps.Count -eq 0) {
        $defaultLaunchApps = @("godot", "sourcetree", "vscode", "chatgpt")
    }

    $defaultBrowserTabs = @()
    if ($config.browserTabs) {
        $defaultBrowserTabs = @($config.browserTabs | Where-Object { $_.defaultSelected -eq $true } | ForEach-Object { $_.id })
    }
    if ($defaultBrowserTabs.Count -eq 0) {
        $defaultBrowserTabs = @("github", "teams", "discord")
    }

    $Script:SelectedSoftwareIds = Resolve-IdList -RawValue $SoftwareIds -DefaultIds $defaultSoftware
    $Script:SelectedLaunchAppIds = Resolve-IdList -RawValue $LaunchAppIds -DefaultIds $defaultLaunchApps
    $Script:SelectedBrowserTabIds = Resolve-IdList -RawValue $BrowserTabIds -DefaultIds $defaultBrowserTabs
}

function Test-SoftwareSelected {
    param([Parameter(Mandatory = $true)][string]$Id)
    return $Script:SelectedSoftwareIds -contains $Id.ToLowerInvariant()
}

function Test-LaunchSelected {
    param([Parameter(Mandatory = $true)][string]$Id)
    return $Script:SelectedLaunchAppIds -contains $Id.ToLowerInvariant()
}

function Test-NeedsElevation {
    $adminIds = @("7zip", "godot", "node", "git", "sourcetree", "unity", "steam")
    foreach ($id in $adminIds) {
        if (Test-SoftwareSelected -Id $id) {
            return $true
        }
    }
    return $false
}

function Restart-AsAdminIfNeeded {
    if ($DryRun) {
        Write-Log "DryRun mode: continuing without administrator rights."
        return
    }

    if (-not (Test-NeedsElevation)) {
        Write-Log "No administrator-only software selected. Skipping elevation."
        return
    }

    if (Test-IsAdmin) {
        Write-Log "Running with administrator rights."
        return
    }

    if ($NoElevate) {
        Write-Log "Not running as administrator. -NoElevate was specified, so elevation is skipped." "WARN"
        return
    }

    $childRunId = [guid]::NewGuid().ToString("N")
    $childErrorPath = Join-Path $Script:LogDir "setup-errors-$childRunId.txt"
    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        "`"$PSCommandPath`""
    )
    $arguments += @("-ElevationRunId", $childRunId)
    if ($Force) { $arguments += "-Force" }
    if ($InstallRoot) {
        $arguments += "-InstallRoot"
        $arguments += "`"$InstallRoot`""
    }
    if (-not [string]::IsNullOrWhiteSpace($SoftwareIds)) {
        $arguments += "-SoftwareIds"
        $arguments += "`"$SoftwareIds`""
    }
    if (-not [string]::IsNullOrWhiteSpace($LaunchAppIds)) {
        $arguments += "-LaunchAppIds"
        $arguments += "`"$LaunchAppIds`""
    }
    if (-not [string]::IsNullOrWhiteSpace($BrowserTabIds)) {
        $arguments += "-BrowserTabIds"
        $arguments += "`"$BrowserTabIds`""
    }
    $arguments += "-ChatGPTMode"
    $arguments += $ChatGPTMode
    $arguments += "-SkipChromeTabs"
    $arguments += "-SkipAppLaunches"
    $arguments += "-DeferChatGPTInstall"

    Write-Log "Restarting as administrator."
    try {
        $process = Start-Process -FilePath "powershell.exe" -ArgumentList $arguments -Verb RunAs -PassThru
        # Retain a process handle so Windows PowerShell can read its exit code after exit.
        $null = $process.Handle
        # Wait for setup itself; an installer may leave a descendant process running.
        $process.WaitForExit()
        $childErrors = if (Test-Path -LiteralPath $childErrorPath -PathType Leaf) {
            Get-Content -LiteralPath $childErrorPath -Encoding UTF8
        }
    }
    finally {
        Remove-Item -LiteralPath $childErrorPath -ErrorAction SilentlyContinue
    }
    foreach ($childError in $childErrors) {
        Write-Host $childError
    }
    Write-Log "Administrator setup process exit code: $($process.ExitCode)"

    if ($childErrors) { exit 1 }
    if ($process.ExitCode -ne 0) {
        if ($null -eq $process.ExitCode) {
            Stop-Setup "SU007" "Administrator setup did not provide an exit code."
        }
        Stop-Setup "SU007" "Administrator setup exited with code $($process.ExitCode)."
    }

    Write-Log "Administrator setup completed. Continuing in the original user process."
    Complete-Setup
    Show-Summary
    if ($Script:Results.Status -contains "Failed") { exit 1 }
    exit 0
}

function Test-CommandExists {
    param([Parameter(Mandatory = $true)][string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Get-CommandVersion {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [string[]]$Arguments = @("--version")
    )

    try {
        $output = & $Command @Arguments 2>&1
        return ($output | Select-Object -First 1 | Out-String).Trim()
    }
    catch {
        return $null
    }
}

function Get-FileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-ConfiguredSoftware {
    try {
        return Get-Content -Raw -Encoding UTF8 -LiteralPath $Script:ConfigPath | ConvertFrom-Json
    }
    catch {
        $_.Exception.Data["SetupErrorCode"] = "SU003"
        throw
    }
}

function Get-SoftwareItem {
    param([Parameter(Mandatory = $true)][string]$Id)
    $config = Get-ConfiguredSoftware
    $item = $config.software | Where-Object { $_.id -eq $Id } | Select-Object -First 1
    if (-not $item) {
        Stop-Setup "SU003" "software.json item was not found: $Id"
    }
    return $item
}

function Resolve-ResourceFile {
    param([Parameter(Mandatory = $true)][string]$FileName)
    return Join-Path $Script:ResourceDir $FileName
}

function Get-NaturalVersionSortKey {
    param([Parameter(Mandatory = $true)][string]$Text)
    return [regex]::Replace($Text.ToLowerInvariant(), '\d+', {
        param($m)
        $m.Value.PadLeft(10, '0')
    })
}

function Find-LocalInstaller {
    param([Parameter(Mandatory = $true)]$Item)

    if (-not (Test-Path -LiteralPath $Script:ResourceDir)) {
        return $null
    }

    $candidates = @()
    if ($Item.fileName) {
        $candidates += $Item.fileName
    }
    if ($Item.alternateFileNames) {
        $candidates += @($Item.alternateFileNames)
    }

    foreach ($fileName in $candidates) {
        $path = Resolve-ResourceFile -FileName $fileName
        if (Test-Path -LiteralPath $path) {
            return $path
        }
    }

    if ($Item.filePattern) {
        $matches = @(Get-ChildItem -LiteralPath $Script:ResourceDir -Filter $Item.filePattern -File -ErrorAction SilentlyContinue)
        if ($matches.Count -gt 0) {
            $best = $matches |
                Sort-Object -Property @{ Expression = { Get-NaturalVersionSortKey -Text $_.Name }; Descending = $true }, @{ Expression = { $_.LastWriteTimeUtc }; Descending = $true } |
                Select-Object -First 1
            return $best.FullName
        }
    }

    return $null
}

function Get-GodotInstallPath {
    param([string]$ChildPath)

    try {
        return Join-Path $InstallRoot $ChildPath
    }
    catch {
        $_.Exception.Data["SetupErrorCode"] = "SU005"
        throw
    }
}

function Find-InstalledGodotInRoot {
    $godotDir = Get-GodotInstallPath "Godot"
    if (Test-Path -LiteralPath $godotDir) {
        $matches = @(Get-ChildItem -LiteralPath $godotDir -Filter "Godot_v*_win64.exe" -File -ErrorAction SilentlyContinue)
        if ($matches.Count -gt 0) {
            $best = $matches |
                Sort-Object -Property @{ Expression = { Get-NaturalVersionSortKey -Text $_.Name }; Descending = $true }, @{ Expression = { $_.LastWriteTimeUtc }; Descending = $true } |
                Select-Object -First 1
            return $best.FullName
        }
    }
    return $null
}

function Test-SoftwareItemInstalled {
    param([Parameter(Mandatory = $true)]$Item)

    switch ($Item.id) {
        "godot" {
            $inRoot = Find-InstalledGodotInRoot
            if ($inRoot) {
                return $inRoot
            }
            if ($Item.destinationRelativePath) {
                $configuredPath = Get-GodotInstallPath $Item.destinationRelativePath
                if (Test-Path -LiteralPath $configuredPath) {
                    return $configuredPath
                }
            }
            return Test-AnyPath -Paths $Item.detectPaths
        }
        "node" {
            if ((Test-CommandExists -Name "node.exe") -and (Test-CommandExists -Name "npm.cmd")) {
                return "node.exe and npm.cmd"
            }
            return $null
        }
        "git" {
            $installed = Test-AnyPath -Paths $Item.detectPaths
            if ($installed) {
                return $installed
            }

            $gitCommand = Get-Command "git.exe" -ErrorAction SilentlyContinue
            if ($gitCommand) {
                return $gitCommand.Source
            }
            return $null
        }
        "vscode" {
            $installed = Test-AnyPath -Paths $Item.detectPaths
            if ($installed) {
                return $installed
            }

            $codeCommand = Get-Command "code.cmd" -ErrorAction SilentlyContinue
            if ($codeCommand) {
                return $codeCommand.Source
            }
            return $null
        }
        "codex" {
            if (Test-CommandExists -Name "codex.cmd") {
                return "codex.cmd"
            }
            if (Test-CommandExists -Name "codex") {
                return "codex"
            }
            return $null
        }
        default {
            return Test-AnyPath -Paths $Item.detectPaths
        }
    }
}

function Assert-RequiredFiles {
    $config = Get-ConfiguredSoftware
    foreach ($item in $config.software) {
        if (-not (Test-SoftwareSelected -Id $item.id)) {
            continue
        }

        $isRequired = $false
        if ($null -ne $item.resourceRequired) {
            $isRequired = [bool]$item.resourceRequired
        }
        elseif ($item.fileName) {
            $isRequired = $true
        }

        if (-not $isRequired -or -not $item.fileName) {
            continue
        }

        $installed = Test-SoftwareItemInstalled -Item $item
        if ($installed) {
            Write-Log "Required file check skipped for $($item.name); already installed: $installed"
            continue
        }

        $path = Find-LocalInstaller -Item $item
        if (-not $path) {
            $expectedDesc = if ($item.filePattern) { $item.filePattern } else { $item.fileName }
            Stop-Setup "SU101" "Required file was not found in resource\: $expectedDesc"
        }

        $matchedName = Split-Path -Leaf $path
        $sha = Get-FileSha256 -Path $path
        Write-Log "Required file found: resource\$matchedName SHA256=$sha"

        $isExactRecommended = $item.fileName -and ($matchedName.ToLowerInvariant() -eq $item.fileName.ToLowerInvariant())
        if ($isExactRecommended -and $item.expectedSha256 -and $item.expectedSha256.Trim().Length -gt 0) {
            if ($sha.ToUpperInvariant() -ne $item.expectedSha256.ToUpperInvariant()) {
                Stop-Setup "SU102" "SHA256 mismatch: resource\$matchedName"
            }
            Write-Log "SHA256 verified: resource\$matchedName"
        }
        elseif (-not $isExactRecommended) {
            Write-Log "Using version-matched file: resource\$matchedName (recommended: $($item.fileName)). SHA256 logged."
        }
    }
}

function Invoke-ExternalProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$ArgumentList,
        [int[]]$SuccessExitCodes = @(0)
    )

    Write-Log "Executable: $FilePath"
    Write-Log "Arguments: $($ArgumentList -join ' ')"

    if ($DryRun) {
        Write-Log "DryRun: Start-Process will not be called." "DRYRUN"
        return 0
    }

    $process = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -Wait -PassThru
    Write-Log "Exit code: $($process.ExitCode)"

    if ($SuccessExitCodes -notcontains $process.ExitCode) {
        throw "External process failed: $FilePath ExitCode=$($process.ExitCode)"
    }

    if ($process.ExitCode -eq 3010) {
        Write-Log "Success with reboot required." "WARN"
    }
    elseif ($process.ExitCode -eq 1641) {
        Write-Log "Success; the installer has initiated a reboot." "WARN"
    }

    return $process.ExitCode
}

function Test-AnyPath {
    param([string[]]$Paths)
    if (-not $Paths) {
        return $null
    }
    foreach ($path in $Paths) {
        $expanded = [Environment]::ExpandEnvironmentVariables($path)
        if (Test-Path -LiteralPath $expanded) {
            return $expanded
        }
    }
    return $null
}

function Get-GoogleChromePath {
    $chromeCommand = Get-Command "chrome.exe" -ErrorAction SilentlyContinue
    if ($chromeCommand) {
        return $chromeCommand.Source
    }

    $chromePaths = @(
        "%ProgramFiles%\Google\Chrome\Application\chrome.exe",
        "%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe",
        "%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe"
    )

    return Test-AnyPath -Paths $chromePaths
}

function Get-GodotPath {
    $inRoot = Find-InstalledGodotInRoot
    if ($inRoot) {
        return $inRoot
    }

    $item = Get-SoftwareItem -Id "godot"
    $configuredPath = Get-GodotInstallPath $item.destinationRelativePath
    if (Test-Path -LiteralPath $configuredPath) {
        return $configuredPath
    }

    return Test-AnyPath -Paths $item.detectPaths
}

function Get-SourcetreePath {
    $item = Get-SoftwareItem -Id "sourcetree"
    return Test-AnyPath -Paths $item.detectPaths
}

function Get-VSCodePath {
    $item = Get-SoftwareItem -Id "vscode"
    $installed = Test-AnyPath -Paths $item.detectPaths
    if ($installed) {
        return $installed
    }

    $codeCommand = Get-Command "code.cmd" -ErrorAction SilentlyContinue
    if ($codeCommand) {
        return $codeCommand.Source
    }

    return $null
}

function Get-AntigravityPath {
    $item = Get-SoftwareItem -Id "antigravity"
    return Test-AnyPath -Paths $item.detectPaths
}

function Get-UnityHubPath {
    $item = Get-SoftwareItem -Id "unity"
    return Test-AnyPath -Paths $item.detectPaths
}

function Get-SteamPath {
    $item = Get-SoftwareItem -Id "steam"
    return Test-AnyPath -Paths $item.detectPaths
}

function Install-7Zip {
    $name = "7-Zip"
    $item = Get-SoftwareItem -Id "7zip"
    $installed = Test-AnyPath -Paths $item.detectPaths

    if ($installed) {
        Write-Log "$name is already installed. Skipping: $installed"
        Add-Result $name "Skipped" "Installed: $installed"
        return
    }

    $installer = Find-LocalInstaller -Item $item
    if (-not $installer) {
        Stop-Setup "SU101" "$name installer was not found in resource\"
    }
    if ($DryRun) {
        Write-Log "DryRun: 7-Zip installer will not be called: $installer" "DRYRUN"
        Add-Result $name "DryRun" "Would install from $installer"
        return
    }

    Invoke-ExternalProcess -FilePath $installer -ArgumentList @("/S")
    Add-Result $name "Installed" "Installer executed"
}

function Install-Godot {
    $name = "Godot"
    $item = Get-SoftwareItem -Id "godot"
    $existing = Find-InstalledGodotInRoot
    if ($existing) {
        Write-Log "$name is already placed. Skipping: $existing"
        Add-Result $name "Skipped" "Exists: $existing"
        return
    }

    $source = Find-LocalInstaller -Item $item
    if (-not $source) {
        Stop-Setup "SU101" "Godot executable was not found in resource\"
    }
    $destination = Join-Path (Get-GodotInstallPath "Godot") (Split-Path -Leaf $source)

    if (Test-Path -LiteralPath $destination) {
        Write-Log "$name is already placed. Skipping: $destination"
        Add-Result $name "Skipped" "Exists: $destination"
        return
    }

    Write-Log "Godot source: $source"
    Write-Log "Godot destination: $destination"

    if ($DryRun) {
        Write-Log "DryRun: Godot copy will not be performed." "DRYRUN"
        Add-Result $name "DryRun" "Would copy to $destination"
        return
    }

    $destinationDir = Split-Path -Parent $destination
    New-Item -ItemType Directory -Path $destinationDir -Force | Out-Null
    Copy-Item -LiteralPath $source -Destination $destination -Force
    Add-Result $name "Installed" "Copied to $destination"
}

function Install-Node {
    $name = "Node.js"
    $item = Get-SoftwareItem -Id "node"
    $nodeExists = Test-CommandExists -Name "node.exe"
    $npmExists = Test-CommandExists -Name "npm.cmd"

    if ($nodeExists -and $npmExists) {
        $nodeVersion = Get-CommandVersion -Command "node.exe" -Arguments @("-v")
        $npmVersion = Get-CommandVersion -Command "npm.cmd" -Arguments @("-v")
        Write-Log "$name is already installed. Skipping: node=$nodeVersion npm=$npmVersion"
        if ($nodeVersion -and ($nodeVersion -notmatch "^v26\.")) {
            Write-Log "Node.js is not v26.x. Existing Node.js will not be removed or replaced." "WARN"
        }
        Add-Result $name "Skipped" "node=$nodeVersion npm=$npmVersion"
        return
    }

    $msi = Find-LocalInstaller -Item $item
    if (-not $msi) {
        Stop-Setup "SU101" "$name MSI was not found in resource\"
    }
    $nodeLog = Join-Path $Script:LogDir "node-install.log"
    if ($DryRun) {
        Write-Log "DryRun: Node.js MSI will not be called: $msi" "DRYRUN"
        Add-Result $name "DryRun" "Would install from $msi"
        return
    }

    Invoke-ExternalProcess -FilePath "msiexec.exe" -ArgumentList @(
        "/i",
        "`"$msi`"",
        "/qn",
        "/norestart",
        "/L*v",
        "`"$nodeLog`""
    ) -SuccessExitCodes @(0, 1641, 3010)

    $env:Path = "C:\Program Files\nodejs;$env:APPDATA\npm;$env:Path"
    Write-Log "Node.js PATH candidates were added to the current session."
    Write-Log "node version: $(Get-CommandVersion -Command 'node.exe' -Arguments @('-v'))"
    Write-Log "npm version: $(Get-CommandVersion -Command 'npm.cmd' -Arguments @('-v'))"
    Add-Result $name "Installed" "MSI executed"
}

function Start-GitInstallJob {
    $name = "Git for Windows"
    $item = Get-SoftwareItem -Id "git"
    $installer = Find-LocalInstaller -Item $item
    $gitLog = Join-Path $Script:LogDir "git-install.log"

    Write-Log "Starting $name install in a separate background job."

    $job = Start-Job -Name "Install-GitForWindows" -ArgumentList @(
        $name,
        $installer,
        [string[]]$item.detectPaths,
        $gitLog,
        $Script:MainLog,
        [bool]$DryRun
    ) -ScriptBlock {
        param(
            [string]$Name,
            [string]$Installer,
            [string[]]$DetectPaths,
            [string]$GitLog,
            [string]$MainLog,
            [bool]$DryRunMode
        )

        function Write-JobLog {
            param(
                [Parameter(Mandatory = $true)][string]$Message,
                [ValidateSet("INFO", "WARN", "ERROR", "DRYRUN")][string]$Level = "INFO"
            )
            $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
            Add-Content -LiteralPath $MainLog -Value $line -Encoding UTF8
            Write-Output $line
        }

        function Test-AnyJobPath {
            param([string[]]$Paths)
            foreach ($path in $Paths) {
                $expanded = [Environment]::ExpandEnvironmentVariables($path)
                if (Test-Path -LiteralPath $expanded) {
                    return $expanded
                }
            }
            return $null
        }

        try {
            $installed = Test-AnyJobPath -Paths $DetectPaths
            if (-not $installed) {
                $gitCommand = Get-Command "git.exe" -ErrorAction SilentlyContinue
                if ($gitCommand) {
                    $installed = $gitCommand.Source
                }
            }

            if ($installed) {
                Write-JobLog "$Name is already installed. Skipping: $installed"
                return [pscustomobject]@{ Name = $Name; Status = "Skipped"; Message = "Installed: $installed" }
            }

            if (-not $Installer -or -not (Test-Path -LiteralPath $Installer)) {
                throw "$Name installer was not found in resource\"
            }

            $arguments = @(
                "/VERYSILENT",
                "/NORESTART",
                "/NOCANCEL",
                "/SP-",
                "/LOG=`"$GitLog`""
            )
            Write-JobLog "Executable: $Installer"
            Write-JobLog "Arguments: $($arguments -join ' ')"

            if ($DryRunMode) {
                Write-JobLog "DryRun: Git installer will not be called." "DRYRUN"
                return [pscustomobject]@{ Name = $Name; Status = "DryRun"; Message = "Would install from $Installer" }
            }

            $process = Start-Process -FilePath $Installer -ArgumentList $arguments -Wait -PassThru
            Write-JobLog "Exit code: $($process.ExitCode)"
            if (@(0, 3010) -notcontains $process.ExitCode) {
                throw "Git installer failed: ExitCode=$($process.ExitCode)"
            }

            if ($process.ExitCode -eq 3010) {
                Write-JobLog "Success with reboot required." "WARN"
            }

            return [pscustomobject]@{ Name = $Name; Status = "Installed"; Message = "Installer executed" }
        }
        catch {
            Write-JobLog "Error: $($_.Exception.Message)" "ERROR"
            return [pscustomobject]@{ Name = $Name; Status = "Failed"; Message = $_.Exception.Message }
        }
    }

    return $job
}

function Wait-GitInstallJob {
    param([System.Management.Automation.Job]$Job)

    if (-not $Job) {
        return
    }

    Write-Log "Waiting for Git for Windows background install job."
    $jobOutput = Wait-Job -Job $Job | Receive-Job
    Remove-Job -Job $Job -Force

    $result = $jobOutput | Where-Object { $_.PSObject.Properties.Name -contains "Status" } | Select-Object -Last 1
    if (-not $result) {
        throw "Git for Windows background job did not return a result."
    }

    Add-Result $result.Name $result.Status $result.Message

    if ($result.Status -eq "Failed") {
        throw "Git for Windows install failed: $($result.Message)"
    }

    if ($result.Status -ne "DryRun") {
        $env:Path = "C:\Program Files\Git\cmd;C:\Program Files\Git\bin;$env:Path"
        Write-Log "Git PATH candidates were added to the current session."
        if (Test-CommandExists -Name "git.exe") {
            Write-Log "git version: $(Get-CommandVersion -Command 'git.exe' -Arguments @('--version'))"
        }
        else {
            Write-Log "git.exe is not available in the current session yet." "WARN"
        }
    }
}

function Install-SourcetreeEnterprise {
    $name = "Sourcetree Enterprise"
    $item = Get-SoftwareItem -Id "sourcetree"

    $installed = Test-AnyPath -Paths $item.detectPaths

    if ($installed) {
        Write-Log "$name is already installed. Skipping: $installed"
        Add-Result $name "Skipped" "Installed: $installed"
        return
    }

    $msi = Find-LocalInstaller -Item $item
    if (-not $msi) {
        Stop-Setup "SU101" "$name MSI was not found in resource\"
    }
    if ((Split-Path -Leaf $msi) -notmatch '^SourcetreeEnterpriseSetup_.*\.msi$') {
        throw "Sourcetree Enterprise must use a SourcetreeEnterpriseSetup MSI."
    }
    $sourcetreeLog = Join-Path $Script:LogDir "sourcetree-install.log"
    if ($DryRun) {
        Write-Log "DryRun: Sourcetree Enterprise MSI will not be called: $msi" "DRYRUN"
        Add-Result $name "DryRun" "Would install from $msi with ACCEPTEULA=1"
        return
    }

    Invoke-ExternalProcess -FilePath "msiexec.exe" -ArgumentList @(
        "/i",
        "`"$msi`"",
        "ACCEPTEULA=1",
        "/qn",
        "/norestart",
        "/L*v",
        "`"$sourcetreeLog`""
    ) -SuccessExitCodes @(0, 1641, 3010)
    Add-Result $name "Installed" "MSI executed with ACCEPTEULA=1"
}

function Install-VSCode {
    $name = "Visual Studio Code"
    $item = Get-SoftwareItem -Id "vscode"
    $installed = Test-AnyPath -Paths $item.detectPaths

    if (-not $installed -and (Test-CommandExists -Name "code.cmd")) {
        $installed = "code.cmd"
    }

    if ($installed) {
        Write-Log "$name is already installed. Skipping: $installed"
        Add-Result $name "Skipped" "Installed: $installed"
        return
    }

    $installer = Find-LocalInstaller -Item $item
    if (-not $installer) {
        Stop-Setup "SU101" "$name installer was not found in resource\"
    }
    $vscodeLog = Join-Path $Script:LogDir "vscode-install.log"
    if ($DryRun) {
        Write-Log "DryRun: Visual Studio Code installer will not be called: $installer" "DRYRUN"
        Add-Result $name "DryRun" "Would install from $installer"
        return
    }

    Invoke-ExternalProcess -FilePath $installer -ArgumentList @(
        "/VERYSILENT",
        "/NORESTART",
        "/MERGETASKS=!runcode,addcontextmenufiles,addcontextmenufolders,addtopath",
        "/LOG=`"$vscodeLog`""
    )
    Add-Result $name "Installed" "Installer executed"
}

function Install-WingetOrLocalApp {
    param(
        [Parameter(Mandatory = $true)][string]$Id
    )

    $item = Get-SoftwareItem -Id $Id
    $name = $item.name
    $installed = Test-AnyPath -Paths $item.detectPaths

    if ($installed) {
        Write-Log "$name is already installed. Skipping: $installed"
        Add-Result $name "Skipped" "Installed: $installed"
        return
    }

    $localInstaller = Find-LocalInstaller -Item $item
    if ($localInstaller) {
        $silentArgs = @("/S")
        if ($item.silentArgs -and $item.silentArgs.Count -gt 0) {
            $silentArgs = @($item.silentArgs)
        }

        if ($DryRun) {
            Write-Log "DryRun: $name local installer will not be called: $localInstaller ($($silentArgs -join ' '))" "DRYRUN"
            Add-Result $name "DryRun" "Would install from local file $localInstaller"
            return
        }

        Invoke-ExternalProcess -FilePath $localInstaller -ArgumentList $silentArgs -SuccessExitCodes @(0, 3010)
        Add-Result $name "Installed" "Installed from local file $localInstaller"
        return
    }

    if (-not $item.wingetId) {
        Stop-Setup "SU101" "$name installer was not found in resource\ and no wingetId is configured."
    }

    $arguments = @(
        "install", "--id", $item.wingetId, "--exact",
        "--accept-package-agreements", "--accept-source-agreements",
        "--silent", "--disable-interactivity"
    )
    if ($DryRun) {
        Write-Log "DryRun: winget.exe $($arguments -join ' ')" "DRYRUN"
        Add-Result $name "DryRun" "Would download and install via winget ($($item.wingetId))"
        return
    }

    $winget = Get-Command "winget.exe" -ErrorAction SilentlyContinue
    if (-not $winget) {
        Stop-Setup "SU204" "$name requires winget.exe (or a local installer in resource\). Install App Installer from Microsoft Store or download from $($item.downloadUrl)."
    }

    try {
        $exitCode = Invoke-ExternalProcess -FilePath $winget.Source -ArgumentList $arguments -SuccessExitCodes (@(0, 3010) + $Script:WingetAlreadyInstalledExitCodes)
    }
    catch {
        if ($_.Exception.Data["SetupErrorCode"]) { throw }
        Stop-Setup "SU205" "$name installation via winget failed. You can also download manually from $($item.downloadUrl). $($_.Exception.Message)"
    }

    if ($Script:WingetAlreadyInstalledExitCodes -contains $exitCode) {
        Write-Log "$name is already installed according to winget. Skipping: $($item.wingetId)"
        Add-Result $name "Skipped" "Already installed via winget detection ($($item.wingetId))"
        return
    }

    Add-Result $name "Installed" "Installed via winget ($($item.wingetId))"
}

function Set-UserExecutionPolicy {
    $name = "PowerShell ExecutionPolicy"
    $currentPolicy = Get-ExecutionPolicy -Scope CurrentUser

    if ($currentPolicy -eq "RemoteSigned") {
        Write-Log "ExecutionPolicy is already configured. Skipping: $currentPolicy"
        Add-Result $name "Skipped" "CurrentUser=$currentPolicy"
        return
    }

    Write-Log "Setting ExecutionPolicy CurrentUser to RemoteSigned. Current value: $currentPolicy"
    if ($DryRun) {
        Write-Log "DryRun: Set-ExecutionPolicy will not be called." "DRYRUN"
        Add-Result $name "DryRun" "Would set RemoteSigned"
        return
    }

    try {
        Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force
        $newPolicy = Get-ExecutionPolicy -Scope CurrentUser
        Write-Log "ExecutionPolicy after change: $newPolicy"
        Add-Result $name "Configured" "CurrentUser=$newPolicy"
    }
    catch {
        $newPolicy = Get-ExecutionPolicy -Scope CurrentUser
        if ($newPolicy -eq "RemoteSigned") {
            Write-Log "ExecutionPolicy was updated to RemoteSigned, but the effective policy is overridden by a higher-precedence scope. Continuing." "WARN"
            Add-Result $name "Configured" "CurrentUser=$newPolicy; effective policy overridden"
            return
        }

        Write-Log "ExecutionPolicy could not be changed. Continuing because this setup was launched with -ExecutionPolicy Bypass." "WARN"
        Write-Log "ExecutionPolicy error: $($_.Exception.Message)" "WARN"
        Add-Result $name "Skipped" "ExecutionPolicy change blocked"
    }
}

function Install-CodexCli {
    $name = "OpenAI Codex CLI"

    if ((Test-CommandExists -Name "codex.cmd") -or (Test-CommandExists -Name "codex")) {
        $version = Get-CommandVersion -Command "codex" -Arguments @("--version")
        Write-Log "$name is already installed. Skipping: $version"
        Add-Result $name "Skipped" $version
        return
    }

    $env:Path = "C:\Program Files\nodejs;$env:APPDATA\npm;$env:Path"

    $nodeAvailable = Test-CommandExists -Name "node.exe"
    $npmAvailable = Test-CommandExists -Name "npm.cmd"

    if ($DryRun -and (-not $nodeAvailable -or -not $npmAvailable)) {
        Write-Log "DryRun: node.exe or npm.cmd is not currently available. Planned Codex npm command will still be shown." "WARN"
    }
    elseif (-not $nodeAvailable) {
        Stop-Setup "SU206" "Codex CLI precheck failed: node.exe was not found."
    }
    elseif (-not $npmAvailable) {
        Stop-Setup "SU206" "Codex CLI precheck failed: npm.cmd was not found."
    }

    $codexLog = Join-Path $Script:LogDir "codex-install.log"
    $installCommand = 'npm i -g @openai/codex@latest 1>> "' + $codexLog + '" 2>>&1'
    if ($DryRun) {
        Write-Log "DryRun: Codex CLI npm install will not be called." "DRYRUN"
        Write-Log "DryRun command: $installCommand" "DRYRUN"
        Add-Result $name "DryRun" "Would run npm i -g @openai/codex@latest"
        return
    }

    Invoke-SetupStep $name "SU207" {
        try {
            Invoke-ExternalProcess -FilePath "cmd.exe" -ArgumentList @("/c", $installCommand)
        }
        catch {
            if ($_.Exception.Data["SetupErrorCode"]) { throw }
            Write-Log "Codex CLI install failed. Retrying once with optional dependencies." "WARN"
            $retryCommand = 'npm i -g @openai/codex@latest --include=optional 1>> "' + $codexLog + '" 2>>&1'
            Invoke-ExternalProcess -FilePath "cmd.exe" -ArgumentList @("/c", $retryCommand)
        }
    }

    $versionCommand = 'codex --version 1>> "' + $codexLog + '" 2>>&1'
    Invoke-SetupStep $name "SU208" {
        Invoke-ExternalProcess -FilePath "cmd.exe" -ArgumentList @("/c", $versionCommand)
    }
    $version = Get-CommandVersion -Command "codex" -Arguments @("--version")
    Write-Log "codex version: $version"
    Add-Result $name "Installed" $version
}

function Get-ChatGPTPackage {
    $item = Get-SoftwareItem -Id "chatgpt"
    return Get-AppxPackage -Name $item.packageName -ErrorAction Stop | Select-Object -First 1
}

function Install-ChatGPTDesktop {
    $item = Get-SoftwareItem -Id "chatgpt"
    $name = "ChatGPT Desktop"
    $installed = Get-ChatGPTPackage
    if ($installed) {
        Write-Log "$name is already installed. Skipping: $($installed.PackageFullName)"
        Add-Result $name "Skipped" $installed.PackageFullName
        return
    }

    $arguments = @(
        "install", "--id", $item.storeId, "--exact", "--source", "msstore",
        "--accept-package-agreements", "--accept-source-agreements", "--silent",
        "--disable-interactivity"
    )
    if ($DryRun) {
        Write-Log "DryRun: winget.exe $($arguments -join ' ')" "DRYRUN"
        Add-Result $name "DryRun" "Would download and install from Microsoft Store"
        return
    }

    $winget = Get-Command "winget.exe" -ErrorAction SilentlyContinue
    if (-not $winget) {
        Stop-Setup "SU204" "ChatGPT Desktop requires winget.exe. Install or update App Installer from Microsoft Store, then run setup again."
    }

    try {
        $exitCode = Invoke-ExternalProcess -FilePath $winget.Source -ArgumentList $arguments -SuccessExitCodes (@(0, 3010) + $Script:WingetAlreadyInstalledExitCodes)
    }
    catch {
        if ($_.Exception.Data["SetupErrorCode"]) { throw }
        Stop-Setup "SU205" "ChatGPT Desktop installation failed. Check your network, Microsoft Store access, and winget diagnostic logs. $($_.Exception.Message)"
    }
    $installed = Get-ChatGPTPackage
    if (-not $installed) {
        throw "ChatGPT Desktop was not registered for the current user after winget completed. Check Microsoft Store and run setup again."
    }
    if ($Script:WingetAlreadyInstalledExitCodes -contains $exitCode) {
        Write-Log "$name is already registered for the current user. Skipping: $($installed.PackageFullName)"
        Add-Result $name "Skipped" $installed.PackageFullName
        return
    }

    Add-Result $name "Installed" "Downloaded and installed from Microsoft Store"
}

function Open-ChatGPTDesktop {
    $name = "ChatGPT Desktop launch"
    if ($DryRun) {
        Write-Log "DryRun: ChatGPT Desktop will be opened after installation." "DRYRUN"
        Add-Result $name "DryRun" "Would open ChatGPT Desktop"
        return
    }

    $package = Get-ChatGPTPackage
    if (-not $package) {
        throw "ChatGPT Desktop launch failed: app is not installed for the current user."
    }
    $manifest = Get-AppxPackageManifest -Package $package.PackageFullName -ErrorAction Stop
    $application = $manifest.Package.Applications.Application | Select-Object -First 1
    if (-not $application.Id) {
        throw "ChatGPT Desktop launch failed: application ID was not found in the package manifest."
    }
    $target = "shell:AppsFolder\$($package.PackageFamilyName)!$($application.Id)"
    Write-Log "ChatGPT Desktop launch target: $target"
    Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList $target -WindowStyle Normal
    Add-Result $name "LaunchRequested" $target
}

function Start-DesktopApplication {
    param([string]$FilePath, [string]$Arguments)

    $workingDirectory = Split-Path -Parent $FilePath
    if (Test-IsAdmin) {
        try {
            $shell = New-Object -ComObject Shell.Application
            $shell.ShellExecute($FilePath, $Arguments, $workingDirectory, "open", 1)
            return
        }
        catch {
            Write-Log "Windows Shell launch failed for ${FilePath}: $($_.Exception.Message). Trying Start-Process." "WARN"
        }
    }

    $options = @{
        FilePath = $FilePath
        WorkingDirectory = $workingDirectory
        WindowStyle = "Normal"
    }
    if ($Arguments) { $options.ArgumentList = $Arguments }
    Start-Process @options
}

function Invoke-SetupStep {
    param([string]$Name, [string]$ErrorCode, [scriptblock]$Action, [switch]$ContinueOnError)

    try {
        & $Action
    }
    catch {
        $data = $_.Exception.Data
        if (-not $data["SetupErrorCode"]) { $data["SetupErrorCode"] = $ErrorCode }
        if (-not $data["SetupStep"]) { $data["SetupStep"] = $Name }
        if (-not $ContinueOnError) { throw }

        Write-SetupFailure $_
        Add-Result $Name "Failed" $_.Exception.Message
    }
}

function Open-InstalledApps {
    $allTargets = @(
        [pscustomobject]@{ Id = "godot"; Name = "Godot"; Path = Get-GodotPath },
        [pscustomobject]@{ Id = "sourcetree"; Name = "Sourcetree Enterprise"; Path = Get-SourcetreePath },
        [pscustomobject]@{ Id = "vscode"; Name = "Visual Studio Code"; Path = Get-VSCodePath },
        [pscustomobject]@{ Id = "antigravity"; Name = "Google Antigravity"; Path = Get-AntigravityPath },
        [pscustomobject]@{ Id = "unity"; Name = "Unity Hub"; Path = Get-UnityHubPath },
        [pscustomobject]@{ Id = "steam"; Name = "Steam"; Path = Get-SteamPath }
    )

    foreach ($target in $allTargets) {
        if (-not (Test-LaunchSelected -Id $target.Id)) {
            continue
        }

        $resultName = "$($target.Name) launch"

        if (-not $target.Path) {
            Write-Log "$($target.Name) executable was not found. App was not opened." "WARN"
            Add-Result $resultName "Skipped" "Executable not found"
            continue
        }

        Write-Log "$($target.Name) executable: $($target.Path)"

        if ($DryRun) {
            Write-Log "DryRun: $($target.Name) will not be opened." "DRYRUN"
            Add-Result $resultName "DryRun" "Would open $($target.Path)"
            continue
        }

        Invoke-SetupStep $resultName "SU301" {
            Start-DesktopApplication -FilePath $target.Path
            Add-Result $resultName "LaunchRequested" $target.Path
        } -ContinueOnError
    }
}

function Open-ChromeTabs {
    $name = "Google Chrome tabs"
    $config = Get-ConfiguredSoftware
    $urls = New-Object System.Collections.Generic.List[string]

    if ($config.browserTabs) {
        foreach ($tab in $config.browserTabs) {
            if ($Script:SelectedBrowserTabIds -contains $tab.id.ToLowerInvariant()) {
                $urls.Add($tab.url) | Out-Null
            }
        }
    }
    else {
        foreach ($fallbackUrl in @(
            "https://github.co.jp/",
            "https://www.microsoft.com/ja-jp/microsoft-teams/log-in",
            "https://discord.com/"
        )) {
            $urls.Add($fallbackUrl) | Out-Null
        }
    }

    if ((Test-SoftwareSelected -Id "chatgpt") -and ($ChatGPTMode -eq "Web")) {
        $chatgptItem = Get-SoftwareItem -Id "chatgpt"
        $webUrl = if ($chatgptItem.webUrl) { $chatgptItem.webUrl } else { "https://chatgpt.com/" }
        if (-not $urls.Contains($webUrl)) {
            $urls.Add($webUrl) | Out-Null
        }
    }

    if ($urls.Count -eq 0) {
        Write-Log "No browser tabs selected. Skipping browser launch."
        Add-Result $name "Skipped" "No browser tabs selected"
        return
    }

    $chromePath = Get-GoogleChromePath
    Write-Log "Browser URLs: $($urls -join ', ')"

    if (-not $chromePath) {
        if ((Test-SoftwareSelected -Id "chatgpt") -and ($ChatGPTMode -eq "Web")) {
            Write-Log "Google Chrome was not found. Opening URLs with the default browser." "WARN"
            if ($DryRun) {
                Write-Log "DryRun: Default browser URLs will not be opened." "DRYRUN"
                Add-Result $name "DryRun" "Would open $($urls.Count) URLs in default browser"
                return
            }
            foreach ($u in $urls) {
                Start-Process $u
            }
            Add-Result $name "LaunchRequested" "$($urls.Count) URLs in default browser"
            return
        }

        Write-Log "Google Chrome was not found. Browser tabs were not opened." "WARN"
        Add-Result $name "Skipped" "Chrome not found"
        return
    }

    Write-Log "Google Chrome path: $chromePath"
    $chromeArguments = @("--new-window", "--start-maximized") + @($urls)
    $chromeArgumentString = $chromeArguments -join " "
    Write-Log "Chrome arguments: $chromeArgumentString"

    if ($DryRun) {
        Write-Log "DryRun: Chrome tabs will not be opened." "DRYRUN"
        Add-Result $name "DryRun" "Would open $($urls.Count) tabs in a new Chrome window"
        return
    }

    Start-DesktopApplication -FilePath $chromePath -Arguments $chromeArgumentString
    Add-Result $name "LaunchRequested" "$($urls.Count) tabs in a new Chrome window"
}

function Complete-Setup {
    Write-Log "Finishing setup in session $([Diagnostics.Process]::GetCurrentProcess().SessionId), interactive: $([Environment]::UserInteractive), administrator: $(Test-IsAdmin). SkipAppLaunches: $SkipAppLaunches SkipChromeTabs: $SkipChromeTabs ChatGPTMode: $ChatGPTMode"

    if ($DeferChatGPTInstall) {
        if ((Test-SoftwareSelected -Id "chatgpt") -and ($ChatGPTMode -eq "Desktop")) {
            Write-Log "ChatGPT Desktop installation is deferred to the original user process."
            Add-Result "ChatGPT Desktop" "Deferred" "Original user process will install the app"
        }
        if (Test-SoftwareSelected -Id "antigravity") {
            Write-Log "Google Antigravity installation is deferred to the original user process."
            Add-Result "Google Antigravity (x64/Win)" "Deferred" "Original user process will install the app"
        }
    }
    else {
        if (Test-SoftwareSelected -Id "antigravity") {
            Invoke-SetupStep "Google Antigravity installation" "SU201" { Install-WingetOrLocalApp -Id "antigravity" } -ContinueOnError
        }

        if (Test-SoftwareSelected -Id "chatgpt") {
            if ($ChatGPTMode -eq "Desktop") {
                Invoke-SetupStep "ChatGPT Desktop installation" "SU209" { Install-ChatGPTDesktop } -ContinueOnError
            }
            elseif ($ChatGPTMode -eq "Web") {
                Write-Log "ChatGPT Web mode selected. Desktop app installation skipped; Web version will be opened in browser."
                Add-Result "ChatGPT" "Skipped" "Web mode selected (https://chatgpt.com/)"
            }
            else {
                Write-Log "ChatGPTMode is None. Skipping ChatGPT."
                Add-Result "ChatGPT" "Skipped" "Mode=None"
            }
        }
    }

    if (-not $SkipAppLaunches) {
        Invoke-SetupStep "Installed apps launch" "SU301" { Open-InstalledApps } -ContinueOnError
        if ((Test-SoftwareSelected -Id "chatgpt") -and ($ChatGPTMode -eq "Desktop") -and (Test-LaunchSelected -Id "chatgpt")) {
            if (-not ($Script:Results | Where-Object { $_.Name -eq "ChatGPT Desktop installation" -and $_.Status -eq "Failed" })) {
                Invoke-SetupStep "ChatGPT Desktop launch" "SU301" { Open-ChatGPTDesktop } -ContinueOnError
            }
        }
    }

    if (-not $SkipChromeTabs) {
        Invoke-SetupStep "Google Chrome tabs" "SU302" { Open-ChromeTabs } -ContinueOnError
    }
}

function Show-Summary {
    Write-Log "Setup results:"
    foreach ($result in $Script:Results) {
        Write-Log ("- {0}: {1} ({2})" -f $result.Name, $result.Status, $result.Message)
    }
}

function Initialize-Log {
    New-Item -ItemType Directory -Path $Script:LogDir -Force | Out-Null
    "==== install_all.ps1 start: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ====" | Set-Content -LiteralPath $Script:MainLog -Encoding UTF8
    try {
        $osInfo = (Get-CimInstance Win32_OperatingSystem).Caption
    }
    catch {
        $osInfo = [Environment]::OSVersion.VersionString
    }

    Write-Log "User: $([Environment]::UserName)"
    Write-Log "Administrator: $(Test-IsAdmin)"
    Write-Log "Base directory: $Script:BaseDir"
    Write-Log "Resource directory: $Script:ResourceDir"
    Write-Log "OS: $osInfo"
    Write-Log "PowerShell: $($PSVersionTable.PSVersion)"
    Write-Log "DryRun: $DryRun Force: $Force NoElevate: $NoElevate SkipChromeTabs: $SkipChromeTabs SkipAppLaunches: $SkipAppLaunches InstallRoot: $InstallRoot"
    Write-Log "SelectedSoftware: $($Script:SelectedSoftwareIds -join ', ')"
    Write-Log "SelectedLaunchApps: $($Script:SelectedLaunchAppIds -join ', ')"
    Write-Log "SelectedBrowserTabs: $($Script:SelectedBrowserTabIds -join ', ')"
    Write-Log "ChatGPTMode: $ChatGPTMode"
    if ($Force) {
        Write-Log "-Force was specified. Existing software is still skipped when detected."
    }
}

try {
    if ([string]::IsNullOrWhiteSpace($InstallRoot)) {
        $InstallRoot = "C:\Tools"
    }
    $InstallRoot = $InstallRoot.Trim()
    if ($InstallRoot -match '["\r\n]') {
        Stop-Setup "SU005" "Invalid InstallRoot path: contains disallowed characters."
    }
    if ($InstallRoot.Length -gt 3) {
        $InstallRoot = $InstallRoot.TrimEnd('\', '/')
    }

    Set-Location -LiteralPath $Script:BaseDir
    Invoke-SetupStep "Software configuration" "SU003" { Initialize-Selections }
    Invoke-SetupStep "Log initialization" "SU004" { Initialize-Log }
    Invoke-SetupStep "Administrator setup" "SU006" { Restart-AsAdminIfNeeded }
    Invoke-SetupStep "Local installer checks" "SU103" { Assert-RequiredFiles }

    if (Test-SoftwareSelected -Id "git") {
        $Script:GitInstallJob = Invoke-SetupStep "Git for Windows job" "SU203" { Start-GitInstallJob }
    }
    if (Test-SoftwareSelected -Id "7zip") {
        Invoke-SetupStep "7-Zip installation" "SU201" { Install-7Zip }
    }
    if (Test-SoftwareSelected -Id "godot") {
        Invoke-SetupStep "Godot placement" "SU202" { Install-Godot }
    }
    if (Test-SoftwareSelected -Id "node") {
        Invoke-SetupStep "Node.js installation" "SU201" { Install-Node }
    }
    if (Test-SoftwareSelected -Id "codex") {
        Invoke-SetupStep "Codex CLI installation" "SU207" { Install-CodexCli }
    }
    if ((Test-SoftwareSelected -Id "node") -or (Test-SoftwareSelected -Id "codex")) {
        Set-UserExecutionPolicy
    }
    if ($Script:GitInstallJob) {
        Invoke-SetupStep "Git for Windows installation" "SU203" { Wait-GitInstallJob -Job $Script:GitInstallJob }
        $Script:GitInstallJob = $null
    }
    if (Test-SoftwareSelected -Id "sourcetree") {
        Invoke-SetupStep "Sourcetree Enterprise installation" "SU201" { Install-SourcetreeEnterprise }
    }
    if (Test-SoftwareSelected -Id "vscode") {
        Invoke-SetupStep "Visual Studio Code installation" "SU201" { Install-VSCode }
    }
    if (Test-SoftwareSelected -Id "unity") {
        Invoke-SetupStep "Unity Hub installation" "SU201" { Install-WingetOrLocalApp -Id "unity" }
    }
    if (Test-SoftwareSelected -Id "steam") {
        Invoke-SetupStep "Steam installation" "SU201" { Install-WingetOrLocalApp -Id "steam" }
    }

    Complete-Setup
    Show-Summary
    if ($Script:Results.Status -contains "Failed") { exit 1 }
    Write-Log "Completed at: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    exit 0
}
catch {
    $setupFailure = $_
    Write-SetupFailure $setupFailure
    if ($Script:GitInstallJob -and $Script:GitInstallJob.State -in @("Running", "NotStarted")) {
        try {
            Write-Log "Waiting for Git for Windows background install job before exiting after an error." "WARN"
            Invoke-SetupStep "Git for Windows installation" "SU203" { Wait-GitInstallJob -Job $Script:GitInstallJob }
            $Script:GitInstallJob = $null
        }
        catch {
            Write-SetupFailure $_
        }
    }
    try {
        Write-Log "Details: $($setupFailure | Out-String)" "ERROR"
        Show-Summary
    }
    catch {
        Write-Host "Could not finish the setup log: $($_.Exception.Message)"
    }
    exit 1
}
