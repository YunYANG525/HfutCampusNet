function New-MonitorState {
    @{
        Key = ''; LinkReadyAt = [datetime]::MinValue
        SeenOnline = $false; LastCode = ''; LastWrite = [datetime]::MinValue
        PortalOrigin = ''; LastPortalOrigin = ''; Transport = ''
    }
}

function New-Step([string]$Code, [int]$Delay) { @{ Code = $Code; Delay = $Delay } }

function Invoke-MonitorStep($Wifi, $Config, $State, [string]$Root, [datetime]$Now = [datetime]::UtcNow) {
    $stopPath = Join-Path $Root 'stop.flag'
    $context = Get-ConnectionContext $Wifi $Config
    $State.Transport = [string]$context['Transport']
    if ($context.State -ne 'Ready') {
        $State.Key = ''
        $State.SeenOnline = $false
        $State.PortalOrigin = ''
        $delay = if ($context.State -eq 'WaitingForIPv4') { 1 } else { 45 }
        return New-Step $context.State $delay
    }
    if ($context.Key -ne $State.Key) {
        $State.Key = $context.Key
        $State.PortalOrigin = ''
        $State.LinkReadyAt = $Now
    }
    $initialCheck = ($Now - $State.LinkReadyAt).TotalSeconds -lt 15
    $probeRetry = if ($initialCheck) { 1 } else { 60 }
    $portalRetry = if ($initialCheck) { 2 } else { 90 }

    $context.StopPath = $stopPath
    $connectivity = Get-Connectivity $context $Config -Quick:$initialCheck
    if ($connectivity.State -ne 'PortalEvidence') {
        $previousOrigin = $State.PortalOrigin
        $State.PortalOrigin = ''
        if ($connectivity.State -eq 'Online') {
            $State.SeenOnline = $true
            if ($previousOrigin) { [IO.File]::Delete((Get-RetryPath $Root $previousOrigin)) }
            return New-Step 'Online' $Config.Probe.OnlineIntervalSeconds
        }
        return New-Step $connectivity.State $probeRetry
    }
    $portal = $connectivity.Portal
    $origin = Get-PortalOrigin $portal
    $State.PortalOrigin = $origin

    if (([uri]$origin).Scheme -eq 'http' -and -not (Get-Value $Config 'AllowHttp' $false)) {
        return New-Step 'HttpConsentRequired' 90
    }
    $saved = Get-Value $Config 'Credential'
    if ($null -eq $saved) { return New-Step 'CredentialRequired' 90 }
    $guardPath = Get-RetryPath $Root $origin
    $guard = Read-Json $guardPath
    $legacyPath = Join-Path $Root 'retry.json'
    if ($Config.Portals.Count -eq 1 -and [IO.File]::Exists($legacyPath)) {
        if ($null -eq $guard) {
            [IO.File]::Move($legacyPath, $guardPath)
            $guard = Read-Json $guardPath
        }
        else { [IO.File]::Delete($legacyPath) }
    }
    $retryAt = [datetime]::MinValue
    if ($guard) {
        $retryAt = [datetime]::Parse([string]$guard.NextUtc, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind)
    }
    if ($Now -lt $retryAt) {
        return New-Step $guard.Code ([int][math]::Min(150, [math]::Ceiling(($retryAt - $Now).TotalSeconds)))
    }

    $code = if ($State.SeenOnline) { 'SessionExpired' } else { 'NeedsLogin' }
    Publish-State $Root $State $code
    $context.QuickPortal = $initialCheck
    $plan = Get-LoginPlan $context $Config $portal $connectivity.Redirect
    if ($plan.State -eq 'LoginClosed') { return New-Step 'LoginClosed' 180 }
    if ($plan.State -ne 'Prepared') { return New-Step $plan.State $portalRetry }
    $lease = $null
    $leasePath = Join-Path (Get-BootRoot) 'auth.lock'
    if ([IO.File]::Exists($leasePath)) {
        try {
            $lease = [IO.File]::Open($leasePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        }
        catch [IO.IOException] { return New-Step 'Settling' 1 }
        catch [UnauthorizedAccessException] { return New-Step 'RouteUnavailable' $portalRetry }
    }
    try {
        Invoke-PortalAuthentication $Wifi $Config $State $Root $Now $context $plan $saved $guard $guardPath $initialCheck $probeRetry $portalRetry
    }
    finally { if ($lease) { $lease.Dispose() } }
}

function Invoke-PortalAuthentication($Wifi, $Config, $State, $Root, $Now, $context, $plan,
    $saved, $guard, $guardPath, $initialCheck, $probeRetry, $portalRetry) {
    $stopPath = Join-Path $Root 'stop.flag'
    $portal = $plan.Portal
    $origin = Get-PortalOrigin $portal
    if ([IO.File]::Exists($stopPath)) { return New-Step 'Paused' 1 }
    $current = Get-ConnectionContext $Wifi $Config
    if ($current.State -ne 'Ready' -or $current.Key -ne $context.Key) { return New-Step 'Settling' 1 }
    $current.StopPath = $stopPath
    $beforeSubmit = Get-Connectivity $current $Config -Quick:$initialCheck
    if ($beforeSubmit.State -eq 'Online') {
        $State.SeenOnline = $true
        $State.PortalOrigin = ''
        [IO.File]::Delete($guardPath)
        return New-Step 'OnlineBeforeSubmission' $Config.Probe.OnlineIntervalSeconds
    }
    if ($beforeSubmit.State -ne 'PortalEvidence') {
        return New-Step $beforeSubmit.State $probeRetry
    }
    if ((Get-PortalOrigin $beforeSubmit.Portal) -ne $origin) {
        return New-Step 'PortalEvidence' 1
    }
    $current = Get-ConnectionContext $Wifi $Config
    if ($current.State -ne 'Ready' -or $current.Key -ne $context.Key) { return New-Step 'Settling' 1 }
    if (-not (Confirm-PortalRoute $current $portal.Address)) { return New-Step 'RouteUnavailable' $portalRetry }
    if ([IO.File]::Exists($stopPath)) { return New-Step 'Paused' 1 }
    $current.StopPath = $stopPath

    try { $credential = Unprotect-Credential $saved (Get-Value $Config 'BootMode' $false) }
    catch { return New-Step 'CredentialRequired' 90 }
    $attempt = [int](Get-Value $guard 'Attempts' 0) + 1
    $delay = [int][Math]::Min(1800, 30 * [Math]::Pow(2, [Math]::Min($attempt - 1, 6)))
    if ($attempt -ge 3) { $delay = 1800 }
    $retry = @{ Attempts = $attempt; NextUtc = $Now.AddSeconds($delay).ToString('o'); Code = 'Backoff' }
    try {
        Write-Json $guardPath $retry
        Publish-State $Root $State 'LoginSubmitting'
        $result = Submit-Login $current $Config $plan $credential
    }
    finally { $credential.Password.Dispose() }

    if ($result -eq 'Submitted' -or $result -eq 'LoginTimeout') {
        $responseCode = if ($result -eq 'Submitted') { 'LoginResponseReceived' } else { 'LoginTimeout' }
        Publish-State $Root $State $responseCode
        $checkContext = Get-ConnectionContext $Wifi $Config
        if (-not [IO.File]::Exists($stopPath) -and
            $checkContext.State -eq 'Ready' -and $checkContext.Key -eq $context.Key) {
            $checkContext.StopPath = $stopPath
            $verified = Get-Connectivity $checkContext $Config -Quick
            if ($verified.State -eq 'Online') {
                $State.SeenOnline = $true
                [IO.File]::Delete($guardPath)
                return New-Step 'OnlineAfterLoginAttempt' $Config.Probe.OnlineIntervalSeconds
            }
        }
        if ($result -eq 'Submitted') { $result = 'LoginNotVerified' }
    }
    if ($result -eq 'LoginRejected') { $delay = 1800 }
    $retry.NextUtc = $Now.AddSeconds($delay).ToString('o')
    $retry.Code = $result
    Write-Json $guardPath $retry
    # Give a portal that just responded one more reachability check without resubmitting credentials.
    if ($result -eq 'LoginNotVerified') { return New-Step $result 1 }
    return New-Step $result ([Math]::Min(150, $delay))
}
