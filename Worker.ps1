param([switch]$Once, [switch]$Boot)

. (Join-Path $PSScriptRoot 'Core.ps1')
. (Join-Path $PSScriptRoot 'Portal.ps1')
. (Join-Path $PSScriptRoot 'Monitor.ps1')

$root = $PSScriptRoot
$configPath = Join-Path $root 'settings.json'
if ($Boot) {
    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-19') { exit 3 }
    $root = Join-Path $root 'state'
}
$stop = Join-Path $root 'stop.flag'
if (-not [IO.File]::Exists($configPath)) { exit 2 }

$mutex = New-RunMutex
if (-not (Enter-RunMutex $mutex)) {
    $mutex.Dispose()
    if ($Once) { Write-Output '后台正在运行，请使用 Status.ps1 查看状态。' }
    exit 0
}
$state = New-MonitorState
$wifi = $wake = $null
try {
    if ([IO.File]::Exists($stop)) { exit 0 }
    if (-not [IO.File]::Exists((Join-Path ([Environment]::SystemDirectory) 'curl.exe'))) {
        Publish-State $root $state 'UnsupportedRuntime'
        exit 1
    }
    $config = Get-HfutConfig $configPath
    Import-Native
    if ($Boot) {
        $config | Add-Member -NotePropertyName BootMode -NotePropertyValue $true -Force
        try { $credentialTest = Unprotect-Credential $config.Credential $true; $credentialTest.Password.Dispose() }
        catch { Publish-State $root $state 'CredentialRequired'; exit 1 }
    }
    $wake = New-WakeEvent
    $loops = 0
    while (-not [IO.File]::Exists($stop)) {
        if ($null -eq $wifi) {
            try { $wifi = [HfutCampus.Wifi]::new(-not $Once) }
            catch {
                if (-not $Boot) {
                    Publish-State $root $state 'WifiUnavailable'
                    if ($Once) { Write-Output (Get-StatusLabel 'WifiUnavailable'); break }
                    $null = $wake.WaitOne(15000)
                    continue
                }
            }
        }
        $previousCode = $state.LastCode
        $previousKey = $state.Key
        try { $step = Invoke-MonitorStep $wifi $config $state $root }
        catch { $step = New-Step 'WorkerError' 60 }
        $linkRecovered = $step.Code -eq 'Online' -and $previousKey -ne $state.Key
        Publish-State $root $state $step.Code -ForceLog:$linkRecovered
        if ($Boot -and $step.Code -in @('Online', 'OnlineBeforeSubmission', 'OnlineAfterLoginAttempt')) { break }
        if (-not $Once -and $step.Code -in @('Online', 'OnlineBeforeSubmission', 'OnlineAfterLoginAttempt') -and
            ($step.Code -ne 'Online' -or $previousKey -ne $state.Key -or
                $previousCode -notin @('Online', 'OnlineBeforeSubmission', 'OnlineAfterLoginAttempt'))) {
            Start-PortalTabCleanup $config $root
        }
        $loops++
        if ($Once -and ($step.Code -notin @('PortalEvidence','Settling','WaitingForIPv4') -or $loops -ge 4)) {
            Write-Output (Get-StatusLabel $step.Code)
            break
        }
        if ($step.Code -eq 'WifiUnavailable') {
            if ($wifi) { $wifi.Dispose() }
            $wifi = $null
            $null = $wake.WaitOne(15000)
            continue
        }
        if ($null -eq $wifi) {
            $null = $wake.WaitOne(1000 * [Math]::Min(15, [Math]::Max(1, $step.Delay)))
            continue
        }
        $events = [Threading.WaitHandle[]]@($wake, $wifi.Changed)
        $null = [Threading.WaitHandle]::WaitAny($events, 1000 * [Math]::Max(1, $step.Delay))
    }
}
catch {
    Publish-State $root $state 'WorkerError'
    if ($Once) { Write-Output (Get-StatusLabel 'WorkerError') }
    exit 1
}
finally {
    if ($null -ne $wifi) { $wifi.Dispose() }
    if ($null -ne $wake) { $wake.Dispose() }
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
