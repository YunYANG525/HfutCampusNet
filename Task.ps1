function New-CampusTask([string]$Root) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $action = New-ScheduledTaskAction -Execute (Join-Path $Root 'Launcher.exe') -WorkingDirectory $Root
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity.Name
    $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Limited
    $settingsArgs = @{
        AllowStartIfOnBatteries = $true; DontStopIfGoingOnBatteries = $true; StartWhenAvailable = $true
        ExecutionTimeLimit = [timespan]::Zero; MultipleInstances = 'IgnoreNew'; RestartCount = 3
        RestartInterval = New-TimeSpan -Minutes 1
    }
    $settings = New-ScheduledTaskSettingsSet @settingsArgs
    New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings
}

function Get-PackageFiles {
    'Core.ps1', 'Native.cs', 'PortalTab.cs', 'Portal.ps1', 'Monitor.ps1', 'Worker.ps1', 'Task.ps1', 'Status.ps1',
    'Start.ps1', 'Uninstall.ps1', 'Diagnose.ps1', 'BootInstall.ps1', 'config.example.json', 'README.md'
}

function Assert-SafeFolder([string]$Directory) {
    if ((Test-Path -LiteralPath $Directory) -and
        ((Get-Item -LiteralPath $Directory -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'UnexpectedReparsePoint'
    }
}

function Remove-CampusFiles([string]$Root) {
    Assert-SafeFolder $Root
    if (-not [IO.Directory]::Exists($Root)) { return }
    $files = @(Get-PackageFiles) + @('settings.json','Launcher.exe','status.json','retry.json','events.log','portal-tab-status.log',
        'events.previous.log')
    foreach ($file in [IO.Directory]::EnumerateFiles($Root)) {
        $name = [IO.Path]::GetFileName($file)
        if ($name -in $files -or $name -match '^(settings|status|retry)\.json\.[0-9a-f]{32}\.tmp$' -or
            $name -match '^retry-[A-Fa-f0-9]{64}\.json(?:\.[0-9a-f]{32}\.tmp)?$') {
            [IO.File]::Delete($file)
        }
    }
    [IO.File]::Delete((Join-Path $Root 'stop.flag'))
    [IO.File]::Delete((Join-Path $Root 'setup.json'))
    if (@([IO.Directory]::EnumerateFileSystemEntries($Root)).Count -eq 0) {
        [IO.Directory]::Delete($Root)
    }
}
