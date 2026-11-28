Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

function Import-Native {
    if (-not ('HfutCampus.Wifi' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'Native.cs') -ReferencedAssemblies @('System.dll','System.Core.dll','System.Security.dll') -ErrorAction Stop
    }
}

function Import-PortalTab {
    if ('HfutCampus.PortalTab' -as [type]) { return }
    $references = foreach ($name in 'UIAutomationClient', 'UIAutomationTypes', 'WindowsBase') {
        $assembly = [Reflection.Assembly]::LoadWithPartialName($name)
        if ($null -eq $assembly) { throw 'Windows UI Automation is unavailable.' }
        $assembly.Location
    }
    Add-Type -Path (Join-Path $PSScriptRoot 'PortalTab.cs') -ReferencedAssemblies (@('System.dll', 'System.Core.dll') + $references)
}

function Start-PortalTabCleanup($Config, [string]$Root) {
    $pages = foreach ($portal in $Config.Portals) {
        $origin = [uri]$portal.Origin
        $origin.AbsoluteUri
        (Test-PathUri $origin $portal.PagePath).AbsoluteUri
        if ($portal.Adapter -eq 'DrComLegacy') { ([uri]::new($origin, '/a30.htm')).AbsoluteUri }
    }
    $pages = @($pages) + @('http://www.msftconnecttest.com/redirect')
    try {
        Import-PortalTab
        [HfutCampus.PortalTab]::QueueClose([string[]]$pages, (Join-Path $Root 'portal-tab-status.log'))
    }
    catch { }
}

function Get-InstallRoot { Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'HfutCampusNet' }
function Get-BootRoot { Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'HfutCampusNetBoot' }
function Get-TaskName { 'HfutCampusNet-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
function Get-ObjectName([string]$Suffix) { 'Global\' + (Get-TaskName) + '-' + $Suffix }
function New-RunMutex { [Threading.Mutex]::new($false, (Get-ObjectName 'Worker')) }
function New-ControlMutex { [Threading.Mutex]::new($false, (Get-ObjectName 'Setup')) }
function New-WakeEvent {
    [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset, (Get-ObjectName 'Wake'))
}
function Enter-RunMutex($Mutex, [int]$Milliseconds = 0) {
    try { $Mutex.WaitOne($Milliseconds) }
    catch [Threading.AbandonedMutexException] { $true }
}

function Read-Json([string]$Path) {
    if ([IO.File]::Exists($Path)) {
        ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path))
    }
}

function Write-Json([string]$Path, $Value) {
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Value -Depth 20), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    }
    finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Get-Value($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-WebUri([string]$Text) {
    $uri = $null
    if (-not [uri]::TryCreate($Text, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin @('http', 'https') -or $uri.UserInfo -or $uri.Fragment -or
        $uri.HostNameType -notin @([UriHostNameType]::IPv4, [UriHostNameType]::Dns)) {
        throw 'InvalidWebUri'
    }
    return $uri
}

function Test-PathUri([uri]$Origin, [string]$Path) {
    if (-not $Path.StartsWith('/') -or $Path.StartsWith('//') -or $Path.Contains('\')) { throw 'InvalidPortalPath' }
    $uri = Get-WebUri ([uri]::new($Origin, $Path).AbsoluteUri)
    if ($uri.GetLeftPart([UriPartial]::Authority) -ne $Origin.GetLeftPart([UriPartial]::Authority)) {
        throw 'OriginChanged'
    }
    return $uri
}

function Get-HfutConfig([string]$Path) {
    $config = Read-Json $Path
    if ($null -eq $config -or (Get-Value $config 'Version') -ne 1 -or
        [string]::IsNullOrWhiteSpace([string](Get-Value $config 'Ssid')) -or
        [Text.Encoding]::UTF8.GetByteCount($config.Ssid) -gt 32 -or $config.Ssid -match '[\x00-\x1f\x7f]') { throw 'InvalidConfigOrSsid' }

    $probe = Get-WebUri $config.Probe.Url
    $verify = Get-WebUri $config.Probe.VerifyUrl
    if ($probe.Scheme -ne 'http' -or $verify.Scheme -ne 'https' -or $probe.Query -or $verify.Query -or
        [int]$config.Probe.TimeoutSeconds -notin (2..15) -or [int]$config.Probe.OnlineIntervalSeconds -notin (60..600) -or
        [int]$config.Probe.VerifyStatus -notin @(200,204)) {
        throw 'InvalidProbeConfig'
    }
    $legacy = Get-Value $config 'Portal'
    $profiles = @(Get-Value $config 'Portals' @())
    if ($null -ne $legacy -and $profiles.Count -eq 0) {
        $profiles = @($legacy)
        $config | Add-Member -NotePropertyName Portals -NotePropertyValue $profiles -Force
    }
    if ($profiles.Count -eq 0) { throw 'MissingPortalProfiles' }
    foreach ($gateway in @(Get-Value $config 'EthernetGateways' @())) {
        $address = $null
        if ($gateway -isnot [string] -or -not [Net.IPAddress]::TryParse($gateway, [ref]$address) -or
            $address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
            $address.ToString() -cne $gateway -or $gateway -match '^(0\.|127\.|169\.254\.)') {
            throw 'InvalidEthernetGateway'
        }
    }
    $authorities = @{}
    foreach ($profile in $profiles) {
        Assert-PortalConfig $profile
        $authority = Get-PortalOrigin $profile
        if ($authorities.ContainsKey($authority)) { throw 'DuplicatePortalOrigin' }
        $authorities[$authority] = $true
    }
    return $config
}

function Get-PortalOrigin($Portal) {
    ([uri]$Portal.Origin).GetLeftPart([UriPartial]::Authority)
}

function Get-RetryPath([string]$Root, [string]$Origin) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $key = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($Origin))).Replace('-', '') }
    finally { $hash.Dispose() }
    Join-Path $Root "retry-$key.json"
}

function Assert-PortalConfig($Portal) {
    $origin = Get-WebUri $portal.Origin
    if ($origin.PathAndQuery -ne '/' -or $portal.Adapter -notin @('DrComLegacy', 'ConfiguredForm')) { throw 'InvalidPortalConfig' }
    $pin = $null
    if (-not [Net.IPAddress]::TryParse($portal.Address, [ref]$pin) -or
        $pin.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $pin.ToString() -ne $portal.Address -or
        ($origin.HostNameType -eq [UriHostNameType]::IPv4 -and $origin.Host -ne $portal.Address)) {
        throw 'InvalidPortalAddress'
    }
    $bytes = $pin.GetAddressBytes()
    if ($bytes[0] -in @(0, 127, 169) -or $bytes[0] -ge 224 -or
        ($bytes[0] -eq 198 -and $bytes[1] -in @(18, 19))) { throw 'InvalidPortalAddress' }
    if ($origin.Scheme -eq 'http' -and
        -not ($bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -in (16..31)) -or
            ($bytes[0] -eq 192 -and $bytes[1] -eq 168))) { throw 'HttpPortalMustUsePrivateAddress' }
    foreach ($path in @($portal.PagePath, (Get-Value $portal 'ScriptPath'), (Get-Value $portal 'LoginPath'))) {
        if ($path) { $null = Test-PathUri $origin $path }
    }
    if (-not $portal.PagePath -or -not $portal.PageMarker -or
        ($portal.Adapter -eq 'DrComLegacy' -and -not $portal.ScriptPath)) { throw 'InvalidPortalFingerprint' }
    if ($portal.Method -cnotin @('GET','POST') -or $portal.Encoding -cnotin @('Form','Json') -or
        ($portal.Method -eq 'GET' -and $portal.Encoding -eq 'Json') -or
        ($portal.Adapter -eq 'DrComLegacy' -and ($portal.Method -ne 'POST' -or $portal.Encoding -ne 'Form')) -or
        ($origin.Scheme -eq 'http' -and $portal.Method -eq 'GET')) { throw 'InvalidLoginMethod' }
    if ($portal.UsernameField -notmatch '^[A-Za-z_0-9.\[\]-]{1,80}$' -or
        $portal.PasswordField -notmatch '^[A-Za-z_0-9.\[\]-]{1,80}$' -or
        $portal.UsernameField -eq $portal.PasswordField) { throw 'InvalidCredentialFields' }
    foreach ($hostName in @((Get-Value $portal 'RedirectAliases'))) {
        if ($hostName -and ([string]$hostName -notmatch '^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$')) { throw 'InvalidRedirectAlias' }
    }
}

function Get-WifiContext($Wifi, $Config) {
    if ($null -eq $Wifi) { return @{ State = 'WifiUnavailable' } }
    try { $links = @($Wifi.Links()) }
    catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 5) {
            return @{ State = 'WifiPermissionRequired' }
        }
        return @{ State = 'WifiUnavailable' }
    }
    if ($links.Count -eq 0) { return @{ State = 'WifiDisconnected' } }
    $matches = @($links | Where-Object { $_.Ssid -ceq $Config.Ssid })
    if ($matches.Count -eq 0) { return @{ State = 'OtherWifi' } }
    if ($matches.Count -gt 1) { return @{ State = 'WifiAmbiguous' } }
    $link = $matches[0]
    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        $adapterId = [guid]::Empty
        if (-not [guid]::TryParse($adapter.Id, [ref]$adapterId) -or $adapterId -ne $link.Id) { continue }
        $connection = Get-AdapterIPv4Context $adapter
        if (-not $connection) { break }
        $connection.Transport = 'WiFi'
        $connection.Key += "|$($link.Bssid)|$($Wifi.LinkRevision)"
        return $connection
    }
    return @{ State = 'WaitingForIPv4' }
}

function Get-AdapterIPv4Context($Adapter) {
    if ($Adapter.OperationalStatus -ne 'Up') { return }
    $properties = $Adapter.GetIPProperties()
    $addresses = @($properties.UnicastAddresses | Where-Object {
        $_.Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and
        $_.DuplicateAddressDetectionState -eq 'Preferred' -and
        $_.Address.ToString() -notmatch '^(0\.|127\.|169\.254\.)'
    })
    $gateways = @($properties.GatewayAddresses | Where-Object {
        $_.Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and $_.Address.ToString() -ne '0.0.0.0'
    })
    if ($addresses.Count -ne 1 -or $gateways.Count -eq 0) { return }
    $source = $addresses[0].Address.ToString()
    $gateway = $gateways[0].Address.ToString()
    return @{
        State = 'Ready'; Source = $source; Index = $properties.GetIPv4Properties().Index
        Gateway = $gateway; Key = "$($Adapter.Id)|$source|$gateway"
    }
}

function Get-EthernetContext([string[]]$Gateways) {
    $physicalIds = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object {
        $_.Status -eq 'Up' -and $_.MediaType -eq '802.3'
    } | ForEach-Object { [guid]$_.InterfaceGuid })
    if ($physicalIds.Count -eq 0) { return }

    $links = @(foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        $adapterId = [guid]::Empty
        if (-not [guid]::TryParse($adapter.Id, [ref]$adapterId) -or
            $adapterId -notin $physicalIds) { continue }
        $connection = Get-AdapterIPv4Context $adapter
        if ($connection -and $connection.Gateway -cin $Gateways) {
            $connection.Transport = 'Ethernet'
            $connection
        }
    })
    if ($links.Count -eq 1) { return $links[0] }
}

function Get-ConnectionContext($Wifi, $Config) {
    $wireless = Get-WifiContext $Wifi $Config
    if ($wireless.State -eq 'Ready') { return $wireless }
    if ((Get-Value $Config 'BootMode' $false) -and
        $wireless.State -in @('WifiPermissionRequired','WifiUnavailable')) {
        try {
            $profileLink = Get-BootWifiProfileContext $Config.Ssid
            if ($profileLink) { return $profileLink }
        }
        catch { }
    }
    $gateways = @(Get-Value $Config 'EthernetGateways' @())
    if ($gateways.Count) {
        try {
            $wired = Get-EthernetContext $gateways
            if ($wired) { return $wired }
        }
        catch { }
    }
    return $wireless
}

function Get-BootWifiProfileContext([string]$Ssid) {
    $profiles = @(Get-NetConnectionProfile -ErrorAction Stop | Where-Object { $_.Name -ceq $Ssid })
    if ($profiles.Count -ne 1) { return }
    $index = $profiles[0].InterfaceIndex
    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($adapter.NetworkInterfaceType -ne 'Wireless80211') { continue }
        $connection = Get-AdapterIPv4Context $adapter
        if ($connection -and $connection.Index -eq $index) {
            $connection.Transport = 'WiFi'
            return $connection
        }
    }
}

function Confirm-PortalRoute($Context, [string]$Destination) {
    try {
        $local = Get-NetIPInterface -AddressFamily IPv4 -ConnectionState Connected -ErrorAction Stop
        if (@($local | Where-Object { $_.WeakHostSend -eq 'Enabled' -or $_.WeakHostReceive -eq 'Enabled' }).Count) { return $false }
        $route = @(Find-NetRoute -LocalIPAddress $Context.Source -RemoteIPAddress $Destination -ErrorAction Stop |
            Where-Object { $_.CimClass.CimClassName -eq 'MSFT_NetRoute' })
        return ($route.Count -eq 1 -and $route[0].InterfaceIndex -eq $Context.Index)
    }
    catch { return $false }
}

function Send-Web($Context, [uri]$Uri, [int]$Timeout, [string]$Method = 'GET',
    [AllowNull()]$Body = $null, [AllowNull()]$ContentType = $null, [AllowNull()]$Pin = $null, $Cookies = $null) {
    if ($Context.ContainsKey('StopPath') -and [IO.File]::Exists($Context.StopPath)) {
        return [HfutCampus.HttpResult]@{ ExitCode = 42 }
    }
    [HfutCampus.Http]::Send($Context.Source, $Uri, $Method, $Body, $ContentType, $Pin, $Timeout, $Cookies)
}

function Get-RedirectUri([uri]$Base, $Response) {
    if ($Response.Status -notin @(301,302,303,307,308) -or -not $Response.Location) { return }
    try { Get-WebUri ([uri]::new($Base, $Response.Location).AbsoluteUri) }
    catch { return }
}

function Find-PortalProfile($Config, [uri]$Redirect, [string]$Body) {
    if ($null -ne $Redirect) {
        $authority = $Redirect.GetLeftPart([UriPartial]::Authority)
        $direct = @($Config.Portals | Where-Object { (Get-PortalOrigin $_) -eq $authority })
        if ($direct.Count) { return $direct }
        if ($Redirect.Scheme -eq 'http' -and $Redirect.Port -eq 80) {
            # Aliases count only as evidence. Requests stay on the configured origin.
            return $Config.Portals | Where-Object { $Redirect.IdnHost -in @(Get-Value $_ 'RedirectAliases') }
        }
    }
    elseif ($Body) {
        return $Config.Portals | Where-Object { $Body.Contains([string]$_.PageMarker) }
    }
}

function Get-Connectivity($Context, $Config, [switch]$Quick) {
    $probe = $Config.Probe
    $httpTimeout = if ($Quick) { 1 } else { $probe.TimeoutSeconds }
    $httpsTimeout = if ($Quick) { 2 } else { $probe.TimeoutSeconds }
    $uri = [uri]$probe.Url
    $http = Send-Web $Context $uri $httpTimeout
    $redirect = Get-RedirectUri $uri $http
    $wired = $Context['Transport'] -eq 'Ethernet'
    $body = if (-not $wired -and $http.ExitCode -eq 0 -and $http.Status -eq 200) { $http.Body }
    $candidates = @(Find-PortalProfile $Config $redirect $body)
    if ($wired -and $candidates.Count -eq 0) {
        # Connectivity-test hosts may be allowed before Ethernet authentication.
        $ordinary = [uri]'http://www.example.com/'
        $ordinaryResponse = Send-Web $Context $ordinary $httpTimeout
        $ordinaryRedirect = Get-RedirectUri $ordinary $ordinaryResponse
        $candidates = @(Find-PortalProfile $Config $ordinaryRedirect '')
        if ($candidates.Count -or ($ordinaryRedirect -and $ordinaryRedirect.Host -ne $ordinary.Host)) {
            $redirect = $ordinaryRedirect
        }
    }
    if ($candidates.Count -eq 1) {
        return @{ State = 'PortalEvidence'; Redirect = $redirect; Portal = $candidates[0] }
    }
    $plainOk = $http.ExitCode -eq 0 -and $http.Status -eq 200 -and
        $http.Body -and $http.Body.Trim() -ceq [string]$probe.ExpectedBody
    if ($plainOk -and -not $redirect -and $probe.Url -eq 'http://www.msftconnecttest.com/connecttest.txt' -and
        $probe.VerifyUrl -eq 'https://www.microsoft.com/robots.txt') {
        # Require the normal NCSI response before using the faster regional HTTPS endpoint.
        $fast = Send-Web $Context ([uri]'https://connectivitycheck.platform.hicloud.com/generate_204') 1
        if ($fast.ExitCode -eq 0 -and $fast.Status -eq 204 -and -not $fast.Body) {
            return @{ State = 'Online' }
        }
    }
    $secure = Send-Web $Context ([uri]$probe.VerifyUrl) $httpsTimeout
    $verifyBody = [string](Get-Value $probe 'VerifyContains' '')
    if ($secure.ExitCode -eq 0 -and $secure.Status -eq [int]$probe.VerifyStatus -and
        (-not $verifyBody -or ($secure.Body -and $secure.Body.Contains($verifyBody)))) {
        return @{ State = 'Online' }
    }
    if ($candidates.Count -gt 1) { return @{ State = 'AmbiguousPortal'; Redirect = $redirect } }
    if ($null -ne $redirect) { return @{ State = 'UnknownPortal'; Redirect = $redirect } }
    if ($plainOk) { return @{ State = 'OnlineUnverified' } }
    return @{ State = 'ConnectivityUnknown' }
}

function Get-StatusLabel([string]$Code) {
    $labels = @{
        WifiDisconnected = 'Wi-Fi 未连接'; OtherWifi = '已连接其他 Wi-Fi'; WifiUnavailable = '无线网卡或 WLAN 服务不可用'
        WifiPermissionRequired = 'Windows 需要允许桌面应用访问位置'; WifiAmbiguous = '多个网卡连接同名 Wi-Fi'
        WaitingForIPv4 = '等待校园 Wi-Fi 的 IPv4 地址和默认网关'; Settling = '等待校园网络稳定'
        PortalEvidence = '检测到 Portal，稍后复检'; NeedsLogin = '校园网需要认证'; SessionExpired = '已联网的校园会话失效'
        PortalUnavailable = '认证服务器暂时不可用'; UnknownPortal = '发现未配置的 Portal'; ConnectivityUnknown = '外网状态未确定'
        AmbiguousPortal = '门户页面同时匹配多个入口，等待可区分的重定向'
        OnlineUnverified = 'HTTP 探测通过，HTTPS 尚未确认'; Online = '已通过 HTTPS 确认联网'
        RouteUnavailable = '校园 WLAN 到门户的路由未确认'; ProfileMismatch = '当前页面与认证适配器不匹配'
        CredentialRequired = '需要保存校园网凭据'; HttpConsentRequired = '需要在安装时确认 HTTP 风险'
        LoginRejected = '认证请求被拒绝'; LoginNotVerified = '已提交认证，尚未确认联网'; LoginTimeout = '认证请求超时'
        Backoff = '认证请求退避中'; Paused = '后台已停止'; WorkerError = '后台程序遇到错误'
        LoginClosed = '门户当前关闭登录，等待开放'
        LoginSubmitting = '后台开始尝试提交认证'
        LoginResponseReceived = '后台收到认证请求的 HTTP 响应'
        OnlineBeforeSubmission = '后台提交前已确认联网'
        OnlineAfterLoginAttempt = '后台尝试认证后确认联网'
        UnsupportedRuntime = '当前系统缺少 Windows curl 或其他运行组件'
    }
    if ($labels.ContainsKey($Code)) { return $labels[$Code] }
    return $Code
}

function Publish-State([string]$Root, $State, [string]$Code, [switch]$ForceLog) {
    $now = [DateTime]::UtcNow
    $changed = $ForceLog -or $State.LastCode -ne $Code
    if (-not $changed -and $State.LastPortalOrigin -eq $State.PortalOrigin -and
        ($now - $State.LastWrite).TotalSeconds -lt 300) { return }
    Write-Json (Join-Path $Root 'status.json') ([ordered]@{
        state = $Code; utc = $now.ToString('o'); pid = $PID; portalOrigin = $State.PortalOrigin; transport = $State.Transport
    })
    $State.LastWrite = $now
    if ($changed) {
        $path = Join-Path $Root 'events.log'
        if ([IO.File]::Exists($path) -and [IO.FileInfo]::new($path).Length -gt 131072) {
            $old = Join-Path $Root 'events.previous.log'
            if ([IO.File]::Exists($old)) { [IO.File]::Delete($old) }
            [IO.File]::Move($path, $old)
        }
        [IO.File]::AppendAllText($path, "$($now.ToString('o')) $Code" + [Environment]::NewLine)
    }
    $State.LastCode = $Code
    $State.LastPortalOrigin = $State.PortalOrigin
}
