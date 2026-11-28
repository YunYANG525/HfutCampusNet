param(
    [string]$Ssid,
    [string]$ConfigPath,
    [string]$PortalOrigin,
    [string]$OutputPath = (Join-Path (Get-Location).Path 'portal-diagnostics.json')
)

. (Join-Path $PSScriptRoot 'Core.ps1')
. (Join-Path $PSScriptRoot 'Portal.ps1')

function Get-DisplayPath([uri]$Uri) {
    if ($null -eq $Uri) { return }
    if ($Uri.AbsolutePath -match '^/(?:[\p{L}_-]{1,20}/){0,4}(?:[A-Za-z_-]{0,22}[0-9]{0,4}(?:\.[a-zA-Z]{1,6})?)?$') {
        return $Uri.AbsolutePath
    }
    return '/[redacted]'
}

function Get-DisplayOrigin([uri]$Uri) {
    if ($null -eq $Uri) { return }
    if ($Uri.HostNameType -eq 'Dns' -and $Uri.IdnHost -match '(?:[0-9]{7,}|[a-f0-9]{14,})') {
        return '[redacted]'
    }
    return $Uri.GetLeftPart([UriPartial]::Authority)
}

if (-not $ConfigPath) {
    $ConfigPath = Join-Path (Get-InstallRoot) 'settings.json'
    if (-not [IO.File]::Exists($ConfigPath)) { $ConfigPath = Join-Path $PSScriptRoot 'config.example.json' }
}
$config = Get-HfutConfig $ConfigPath
if ($PSBoundParameters.ContainsKey('Ssid')) { $config.Ssid = $Ssid }
$selected = $null
if ($PortalOrigin) {
    $requested = Get-WebUri $PortalOrigin
    $authority = $requested.GetLeftPart([UriPartial]::Authority)
    $selected = $config.Portals | Where-Object { (Get-PortalOrigin $_) -eq $authority }
    if ($null -eq $selected -or $requested.PathAndQuery -ne '/') { throw '请输入配置中已有的认证入口。' }
}
Import-Native
$wifi = [HfutCampus.Wifi]::new($false)
try {
    $context = Get-ConnectionContext $wifi $config
    $summary = [ordered]@{
        utc = [DateTime]::UtcNow.ToString('o'); state = $context.State; configuredSsid = $config.Ssid
        transport = $context['Transport']
        connectedSsids = @(); redirect = $null; portal = $null; forms = @()
        configuredOrigins = @($config.Portals | ForEach-Object { Get-DisplayOrigin ([uri]$_.Origin) })
    }
    try {
        $summary.connectedSsids = @($wifi.Links() | ForEach-Object { $_.Ssid -replace '[\x00-\x1f\x7f]', '' })
    }
    catch { }
    if ($context.State -eq 'Ready') {
        $connection = Get-Connectivity $context $config
        $summary.state = $connection.State
        if ($connection.ContainsKey('Redirect') -and $connection.Redirect) {
            $summary.redirect = @{
                origin = Get-DisplayOrigin $connection.Redirect
                path = Get-DisplayPath $connection.Redirect
            }
        }
        $profile = if ($selected) { $selected } elseif ($connection.ContainsKey('Portal')) { $connection.Portal }
        if ($profile) {
            $origin = [uri]$profile.Origin
            $page = Test-PathUri $origin $profile.PagePath
            if (Confirm-PortalRoute $context $profile.Address) {
                $read = Send-PortalGet $context $config $profile $page ([Net.CookieContainer]::new())
                $summary.portal = @{
                    origin = Get-DisplayOrigin $origin; pagePath = Get-DisplayPath $page
                    state = $read.State
                    status = $(if ($read.State -eq 'Received') { $read.Response.Status })
                    fingerprint = $(if ($read.State -eq 'Received' -and $read.Response.Body) {
                        $read.Response.Body.Contains([string]$profile.PageMarker)
                    })
                    adapter = $null
                    predictedSubmit = $null
                }
                if ($read.State -eq 'Received' -and $read.Response.Status -eq 200) {
                    $summary.forms = @(Get-PortalForms $read.Response.Body | ForEach-Object {
                        $form = $_
                        $action = $null
                        try { $action = Get-WebUri ([uri]::new($read.Uri, $form.Action).AbsoluteUri) } catch { }
                        [ordered]@{
                            method = $(if ($form.Method -in @('GET','POST')) { $form.Method.ToUpperInvariant() } else { 'GET' })
                            origin = Get-DisplayOrigin $action; path = Get-DisplayPath $action
                            fields = @($form.Names | Where-Object {
                                $_ -match '^[A-Za-z_0-9-]{1,40}$' -and $_ -notmatch '([0-9]{7,}|[A-Fa-f0-9]{16,})'
                            } | Select-Object -Unique)
                            visiblePassword = $form.HasPassword
                        }
                    })
                    $redirect = if ($connection.ContainsKey('Redirect')) { $connection.Redirect }
                    $plan = Get-LoginPlan $context $config $profile $redirect
                    $summary.portal.adapter = $plan.State
                    if ($plan.State -eq 'Prepared') {
                        $summary.portal.predictedSubmit = @{
                            origin = Get-DisplayOrigin $plan.Target
                            path = Get-DisplayPath $plan.Target
                            method = $profile.Method
                            fields = @((@($plan.Fields.Keys) + @($profile.UsernameField, $profile.PasswordField)) |
                                Where-Object { $_ -match '^[A-Za-z_0-9-]{1,40}$' -and $_ -notmatch '([0-9]{7,}|[A-Fa-f0-9]{16,})' } |
                                Select-Object -Unique)
                        }
                    }
                }
            }
            else { $summary.portal = @{ origin = Get-DisplayOrigin $origin; state = 'RouteUnavailable' } }
        }
    }
    $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    if ([IO.File]::Exists($target)) { throw '诊断文件已存在。请指定另一个 -OutputPath。' }
    Write-Json $target $summary
    $summary | ConvertTo-Json -Depth 12
    Write-Output "已保存诊断文件 $target"
}
finally { $wifi.Dispose() }
