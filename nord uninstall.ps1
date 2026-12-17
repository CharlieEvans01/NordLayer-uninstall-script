PS C:\Users\CharlieEvans> # Relaunch in 64-bit PowerShell if Intune starts the script in a 32-bit host
if ($env:PROCESSOR_ARCHITEW6432 -eq "AMD64") {
    $SysNativePS = Join-Path $env:WINDIR "SysNative\WindowsPowerShell\v1.0\powershell.exe"
    $ScriptPath  = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Definition }
    if ((Test-Path $SysNativePS) -and (Test-Path $ScriptPath)) {
        & $SysNativePS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $ScriptPath
        exit $LASTEXITCODE
    }
}

# Store logs in the IME Logs folder so Intune "Collect diagnostics" captures them automatically
$LogDir = Join-Path $env:ProgramData "Microsoft\IntuneManagementExtension\Logs"
if (-not (Test-Path $LogDir)) {
    $LogDir = Join-Path $env:ProgramData "NordLayerUninstall"
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}
$LogFile = Join-Path $LogDir "NordLayer_Uninstall.log"

function Write-Log {
    param (
        [string]$Message,
        [string]$Level = "INFO"
    )
    $Stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $Line  = "[$Stamp] [$Level] $Message"
    Add-Content -Path $LogFile -Value $Line -Encoding UTF8 -ErrorAction SilentlyContinue
    Write-Output $Line
}

function Get-NordLayerInstalls {
    $RegPaths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "Registry::HKEY_USERS\S-1-5-21-*\Software\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )

    $Found = foreach ($Path in $RegPaths) {
        Get-ItemProperty -Path $Path -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -like "NordLayer*" }
    }
    return @($Found)
}

function Invoke-MsiUninstall {
    param ([string]$ProductCode)

    $CleanGuid    = $ProductCode.Trim('{}')
    $MsiLog       = Join-Path $LogDir "NordLayer_MSI_$CleanGuid.log"
    $MsiArgs      = "/x `"$ProductCode`" /qn /norestart /l*v `"$MsiLog`""
    $SuccessCodes = @(0, 1605, 1641, 3010)
    $MaxAttempts  = 3

    for ($Attempt = 1; $Attempt -le $MaxAttempts; $Attempt++) {
        Write-Log "Running msiexec uninstall for $ProductCode (Attempt $Attempt of $MaxAttempts)..."
        $Proc = Start-Process -FilePath "msiexec.exe" -ArgumentList $MsiArgs -Wait -PassThru -NoNewWindow

        if ($Proc.ExitCode -in $SuccessCodes) {
            Write-Log "MSI uninstall succeeded for $ProductCode with exit code $($Proc.ExitCode)."
            return $true
        }

        if ($Proc.ExitCode -eq 1618 -and $Attempt -lt $MaxAttempts) {
            Write-Log "Another MSI operation is active (exit code 1618). Waiting 30 seconds before retry..." "WARN"
            Start-Sleep -Seconds 30
        } else {
            Write-Log "MSI uninstall failed for $ProductCode with exit code $($Proc.ExitCode). Check $MsiLog." "ERROR"
            return $false
        }
    }
    return $false
}

Write-Log "Starting NordLayer silent uninstall check."

$Installs = Get-NordLayerInstalls
if ($Installs.Count -eq 0) {
    Write-Log "NordLayer is not installed on this device. Exiting cleanly."
    exit 0
}

Write-Log "Detected $($Installs.Count) NordLayer registry entry/entries."

# Close the NordLayer GUI client to prevent file-in-use prompts, leaving NordLayer.Service
# active so the MSI uninstaller cleanly removes virtual network adapters and firewall filters
Get-Process -Name "NordLayer" -ErrorAction SilentlyContinue |
    Stop-Process -Force -ErrorAction SilentlyContinue

$GuidPattern    = '\{[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}'
$ProcessedGuids = @{}

# Pass 1: Uninstall via MSI Product Code
foreach ($App in $Installs) {
    $Guid = $null
    if ($App.PSChildName -match $GuidPattern) {
        $Guid = $Matches[0]
    } elseif ($App.UninstallString -match $GuidPattern) {
        $Guid = $Matches[0]
    }

    if ($Guid) {
        $Key = $Guid.ToUpper()
        if (-not $ProcessedGuids.ContainsKey($Key)) {
            $ProcessedGuids[$Key] = $true
            Write-Log "Found $($App.DisplayName) ($($App.DisplayVersion)) with ProductCode $Guid."
            [void](Invoke-MsiUninstall -ProductCode $Guid)
        }
    }
}

# Pass 2: Handle any remaining non-MSI EXE bootstrapper entries
$Remaining = Get-NordLayerInstalls
foreach ($App in $Remaining) {
    if (($App.PSChildName -match $GuidPattern) -or ($App.WindowsInstaller -eq 1)) {
        continue
    }

    $RawCmd   = if ($App.QuietUninstallString) { $App.QuietUninstallString.Trim() } elseif ($App.UninstallString) { $App.UninstallString.Trim() } else { $null }
    if (-not $RawCmd) { continue }

    $ExePath  = $null
    $BaseArgs = ""
    if ($RawCmd -match '^"([^"]+)"\s*(.*)$') {
        $ExePath  = $Matches[1]
        $BaseArgs = $Matches[2]
    } elseif ($RawCmd -match '^(.+?\.exe)\s*(.*)$') {
        $ExePath  = $Matches[1]
        $BaseArgs = $Matches[2]
    }

    if ($ExePath -and (Test-Path $ExePath)) {
        if ($App.QuietUninstallString) {
            $FinalArgs = $BaseArgs
        } elseif ($BaseArgs -match '//') {
            # Advanced Installer bootstrapper syntax: bootstrapper flags before //, MSI flags after //
            $FinalArgs = ($BaseArgs -replace '//', '/exenoui // /qn /norestart').Trim()
        } else {
            $FinalArgs = "$BaseArgs /exenoui /qn /norestart".Trim()
        }

        Write-Log "Running EXE uninstaller: `"$ExePath`" $FinalArgs"
        $ExeProc = Start-Process -FilePath $ExePath -ArgumentList $FinalArgs -Wait -PassThru -NoNewWindow
        Write-Log "EXE uninstaller finished with exit code $($ExeProc.ExitCode)."
    }
}

# Clean up any leftover per-user auto-launch Run entries
$UserRunKeys = "Registry::HKEY_USERS\S-1-5-21-*\Software\Microsoft\Windows\CurrentVersion\Run"
Get-Item -Path $UserRunKeys -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.GetValueNames() -contains "NordLayer") {
        Remove-ItemProperty -Path $_.PSPath -Name "NordLayer" -Force -ErrorAction SilentlyContinue
        Write-Log "Removed leftover NordLayer startup value from $($_.Name)."
    }
}

# Final verification
Start-Sleep -Seconds 3
$PostCheck = Get-NordLayerInstalls
if ($PostCheck.Count -eq 0) {
    Write-Log "Verification passed: NordLayer has been completely removed."
    exit 0
} else {
    $Leftovers = ($PostCheck | ForEach-Object { "$($_.DisplayName) [$($_.PSChildName)]" }) -join "; "
    Write-Log "Verification failed: Remaining entries detected: $Leftovers" "ERROR"
    exit 1
}