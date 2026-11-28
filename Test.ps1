param([string]$WorkDirectory = [IO.Path]::GetTempPath())

. (Join-Path $PSScriptRoot 'Core.ps1')
. (Join-Path $PSScriptRoot 'Portal.ps1')
. (Join-Path $PSScriptRoot 'Monitor.ps1')
. (Join-Path $PSScriptRoot 'Task.ps1')

function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ($Expected -cne $Actual) { throw "$Message (expected $Expected, actual $Actual)" }
}
function Test-Scripts {
    foreach ($file in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1') {
        $tokens = $null
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        if ($errors.Count) { throw ($file.Name + ': ' + $errors[0].Message) }
    }
}

Test-Scripts
Import-Native
Import-PortalTab
$portalTabs = [string[]]@('http://172.18.3.3/', 'http://172.18.3.3/0.htm')
Assert-Equal $true ([HfutCampus.PortalTab]::Matches('172.18.3.3/0.htm', $portalTabs)) 'Chromium address with omitted scheme'
Assert-Equal $false ([HfutCampus.PortalTab]::Matches('http://172.18.3.3/index.htm', $portalTabs)) 'Unknown portal path is preserved'
Assert-Equal $false ([HfutCampus.PortalTab]::Matches('http://172.18.3.3.example.org/', $portalTabs)) 'Lookalike host is preserved'
Assert-Equal $false ([HfutCampus.PortalTab]::Matches('http://account@172.18.3.3/0.htm', $portalTabs)) 'URL containing user information is preserved'
$root = Join-Path $WorkDirectory ('HfutCampusNet-test-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($root)
$listener = $null
try {
    $example = Join-Path $PSScriptRoot 'config.example.json'
    $config = Get-HfutConfig $example
    Assert-Equal 'hfut-wlan' $config.Ssid 'Profile SSID'
    Assert-Equal 0 $config.EthernetGateways.Count 'Campus Ethernet is opt-in'
    & {
        $requests = [Collections.Generic.List[string]]::new()
        $timeouts = [Collections.Generic.List[int]]::new()
        function Send-Web($Context, [uri]$Uri, [int]$Timeout) {
            $requests.Add($Uri.Host)
            $timeouts.Add($Timeout)
            if ($Uri.Host -eq 'www.msftconnecttest.com') { return $httpFixture }
            if ($Uri.Host -eq 'www.example.com') { return $ordinaryFixture }
            if ($Uri.Host -eq 'connectivitycheck.platform.hicloud.com') { return $fastFixture }
            return @{ ExitCode = 0; Status = 200; Body = 'User-agent: *' }
        }
        $httpFixture = @{ ExitCode = 0; Status = 200; Body = 'Microsoft Connect Test' }
        $fastFixture = @{ ExitCode = 0; Status = 204; Body = '' }
        Assert-Equal 'Online' (Get-Connectivity @{} $config).State 'Fast TLS probe verifies normal connectivity'
        Assert-Equal 2 $requests.Count 'The slow fallback is skipped after a valid 204'
        $requests.Clear()
        $fastFixture = @{ ExitCode = 28; Status = 0; Body = '' }
        Assert-Equal 'Online' (Get-Connectivity @{} $config).State 'Normal HTTPS verification remains available'
        Assert-Equal 'www.microsoft.com' $requests[2] 'Fallback runs when the fast probe times out'
        $requests.Clear()
        $httpFixture = @{ ExitCode = 0; Status = 302; Body = ''; Location = 'http://172.18.3.3/' }
        Assert-Equal 'PortalEvidence' (Get-Connectivity @{} $config).State 'Portal redirect takes precedence'
        Assert-Equal 1 $requests.Count 'No fast TLS probe during confirmed captive state'
        $requests.Clear()
        $timeouts.Clear()
        $httpFixture = @{ ExitCode = 28; Status = 0; Body = '' }
        Assert-Equal 'Online' (Get-Connectivity @{} $config -Quick).State 'Short HTTP timeout still allows HTTPS verification'
        Assert-Equal 1 $timeouts[0] 'Wake HTTP probe has a one-second timeout'
        Assert-Equal 2 $timeouts[1] 'Wake HTTPS fallback has a two-second timeout'

        $ethernet = @{ Transport = 'Ethernet' }
        $requests.Clear()
        $httpFixture = @{ ExitCode = 0; Status = 200; Body = 'Microsoft Connect Test' }
        $ordinaryFixture = @{ ExitCode = 0; Status = 302; Body = ''; Location = 'http://172.18.3.3/0.htm' }
        $wireRedirect = Get-Connectivity $ethernet $config -Quick
        Assert-Equal 'PortalEvidence' $wireRedirect.State 'Successful system probe does not hide Ethernet portal redirect'
        Assert-Equal '172.18.3.3' $wireRedirect.Portal.Address 'Ethernet redirect selects the configured portal'
        Assert-Equal 2 $requests.Count 'A known Ethernet redirect needs no public HTTPS check'
        $ordinaryFixture = @{ ExitCode = 0; Status = 302; Body = ''; Location = 'http://172.20.1.1/sign-in' }
        Assert-Equal 'Online' (Get-Connectivity $ethernet $config -Quick).State 'A different Ethernet portal cannot trigger authentication'
        $ordinaryFixture = @{ ExitCode = 0; Status = 200; Body = 'ordinary page' }
        Assert-Equal 'Online' (Get-Connectivity $ethernet $config -Quick).State 'Authenticated Ethernet can verify public HTTPS'
    }
    $library = $config.Portals[0]
    $classrooms = $config.Portals[1]
    Assert-Equal '172.18.3.3' (Find-PortalProfile $config ([uri]'http://172.18.3.3/') '').Address 'Library redirect'
    Assert-Equal '172.18.2.2' (Find-PortalProfile $config ([uri]'http://172.18.2.2/0.htm') '').Address 'Classroom redirect'
    Assert-Equal 0 @(Find-PortalProfile $config ([uri]'http://172.18.9.9/') $library.PageMarker).Count 'Unknown redirect is never a valid origin'
    Assert-Equal 2 @(Find-PortalProfile $config $null $library.PageMarker).Count 'Shared Dr.COM marker does not identify one origin'
    $legacy = [pscustomobject]@{ Version = 1; Ssid = $config.Ssid; Probe = $config.Probe; Portal = $library }
    $legacyPath = Join-Path $root 'legacy-config.json'
    Write-Json $legacyPath $legacy
    Assert-Equal '172.18.3.3' (Get-HfutConfig $legacyPath).Portals[0].Address 'Legacy single-portal configuration'
    $digest = Convert-DrComPassword 'test-password' '2' '12345678'
    Assert-Equal '4c7de6608e9618767a0c7f502cc08eea123456782' $digest 'Legacy desktop digest'

    $launcher = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Launcher.cs') -Raw
    $launcherPath = Join-Path $root 'Launcher.exe'
    Add-Type -TypeDefinition $launcher -OutputAssembly $launcherPath -OutputType WindowsApplication
    $exe = [IO.File]::ReadAllBytes($launcherPath)
    $peOffset = [BitConverter]::ToInt32($exe, 60)
    Assert-Equal 2 ([BitConverter]::ToUInt16($exe, ($peOffset + 24 + 68))) 'Windowless Windows PE subsystem'
    $testChild = 'exit 42'
    [IO.File]::WriteAllText((Join-Path $root 'Worker.ps1'), $testChild)
    $process = Start-Process -FilePath $launcherPath -PassThru -Wait
    Assert-Equal 42 $process.ExitCode 'Windowless launcher uses sibling worker and returns its exit code'
    $task = New-CampusTask $root
    Assert-Equal 'PT0S' $task.Settings.ExecutionTimeLimit 'Unbounded scheduled task'
    Assert-Equal 'MSFT_TaskLogonTrigger' $task.Triggers[0].CimClass.CimClassName 'User logon trigger'
    Assert-Equal 'Interactive' $task.Principal.LogonType 'Interactive token'
    Assert-Equal 'IgnoreNew' $task.Settings.MultipleInstances 'Scheduler single instance'
    Assert-Equal 3 $task.Settings.RestartCount 'Scheduler restart count'
    Assert-Equal $false $task.Settings.DisallowStartIfOnBatteries 'Can start on battery'
    $preview = & (Join-Path $PSScriptRoot 'Install.ps1') -Preview
    Assert-Equal $true $preview.Http 'Preview shows HTTP consent requirement'
    $null = & (Join-Path $PSScriptRoot 'Uninstall.ps1') -WhatIf
    @( & (Join-Path $PSScriptRoot 'Status.ps1') -Tail 0 ) | Out-Null

    foreach ($file in 'Worker.ps1', 'Core.ps1', 'Native.cs', 'Portal.ps1', 'Monitor.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $root -Force
    }
    # Give the test copy its own named objects when the installed worker is already running.
    $fixtureCore = Join-Path $root 'Core.ps1'
    $fixtureNamespace = 'HfutCampusNet-test-' + [guid]::NewGuid().ToString('N')
    $namespaceOverride = 'function Get-ObjectName([string]$Suffix) {{ ''{0}-'' + $Suffix }}' -f $fixtureNamespace
    [IO.File]::AppendAllText($fixtureCore, [Environment]::NewLine + $namespaceOverride)
    $offlineProfile = Get-HfutConfig $example
    $offlineProfile.Ssid = 'Test-' + [guid]::NewGuid().ToString('N').Substring(0,20)
    $offlineProfile.EthernetGateways = @()
    Write-Json (Join-Path $root 'settings.json') $offlineProfile
    $shell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    & $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Worker.ps1') -Once | Out-Null
    $offlineStatus = Read-Json (Join-Path $root 'status.json')
    Assert-Equal $true ($offlineStatus.state -in @('OtherWifi','WifiDisconnected','WifiPermissionRequired','WifiUnavailable')) 'Real worker gates on SSID'
    [IO.File]::Delete((Join-Path $root 'events.log'))

    # Simulated requests use an ephemeral loopback listener for the real curl transport.
    $serverCode = @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
public sealed class CampusTestServer : IDisposable
{
    private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    private readonly Thread thread;
    public string Request;
    public int Port { get { return ((IPEndPoint)listener.LocalEndpoint).Port; } }
    public CampusTestServer() {
        listener.Start();
        thread = new Thread(Serve);
        thread.IsBackground = true;
        thread.Start();
    }
    private void Serve() {
        try {
            while (true) {
                using (var client = listener.AcceptTcpClient())
                using (var stream = client.GetStream())
                using (var reader = new StreamReader(stream, Encoding.UTF8)) {
                    client.ReceiveTimeout = 5000;
                    string first = reader.ReadLine();
                    if (first == null) continue;
                    var head = new StringBuilder(first).Append('\n');
                    string line;
                    int length = 0;
                    while (!String.IsNullOrEmpty(line = reader.ReadLine())) {
                        head.Append(line).Append('\n');
                        if (line.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase))
                            length = int.Parse(line.Substring(15).Trim());
                    }
                    var data = new char[length];
                    if (length > 0) reader.ReadBlock(data, 0, data.Length);
                    Request = head.Append(data).ToString();
                    if (first.Contains("/timeout")) { Thread.Sleep(2600); continue; }
                    string status = first.Contains("/page") ? "302 Found" : "200 OK";
                    string extra = first.Contains("/page") ? "Location: /login\r\nSet-Cookie: sid=fixture; Path=/\r\n" : "";
                    byte[] reply = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\n" + extra +
                        "Content-Length: 2\r\nConnection: close\r\n\r\nOK");
                    stream.Write(reply, 0, reply.Length);
                }
            }
        }
        catch (SocketException) { }
        catch (IOException) { }
        catch (ObjectDisposedException) { }
    }
    public void Dispose() { listener.Stop(); thread.Join(3200); }
}
'@
    Add-Type -TypeDefinition $serverCode
    $listener = [CampusTestServer]::new()
    $localOrigin = "http://127.0.0.1:$($listener.Port)"
    $cookies = [Net.CookieContainer]::new()
    $response = [HfutCampus.Http]::Send('127.0.0.1', [uri]"$localOrigin/page", 'GET', $null, $null, $null, 2, $cookies)
    Assert-Equal 302 $response.Status 'Curl returns redirect without following'
    Assert-Equal '/login' $response.Location 'Location header'
    Assert-Equal $true ($listener.Request.StartsWith('GET /page HTTP/1.1')) 'Plain probe wire method'
    $response = [HfutCampus.Http]::Send('127.0.0.1', [uri]"$localOrigin/login", 'POST', 'a=x%26y&empty=',
        'application/x-www-form-urlencoded', $null, 2, $cookies)
    Assert-Equal 200 $response.Status 'Curl POST'
    Assert-Equal 'OK' $response.Body 'Response body'
    Assert-Equal $true ($listener.Request.Contains('Cookie: sid=fixture')) 'Cookie round trip'
    Assert-Equal $true ($listener.Request.EndsWith('a=x%26y&empty=')) 'Wire form body'
    $response = [HfutCampus.Http]::Send('127.0.0.1', [uri]"$localOrigin/timeout", 'GET', $null, $null, $null, 2, $null)
    Assert-Equal 28 $response.ExitCode 'Request timeout'
    $listener.Dispose()
    $listener = $null

    # Copy actual page structure into a static fixture with fictitious data.
    function Confirm-PortalRoute { return $true }
    function Send-Web($Context, [uri]$Uri, $Timeout, $Method = 'GET', $Body, $ContentType, $Pin, $Cookies) {
        if ($Method -eq 'POST') {
            $script:fakeBody = $Body
            return @{ Status = $script:submitStatus; ExitCode = $script:submitExit; Body = '' }
        }
        if ($Uri.AbsolutePath -eq '/0.htm') {
            return @{ Status = 200; ExitCode = 0; Body = $script:fixturePage }
        }
        return @{ Status = 200; ExitCode = 0; Body = $script:fixtureScript }
    }
    $fixturePage = @'
<!--Dr.COMWebLoginID_0.htm--><script src="a41.js"></script>
<form name="form1" method="post" action="" onsubmit="return ee()">
<input name=DDDDD type=text><input name=upass type=password><input name=0MKKey type=submit>
</form>
<form method="post" action="" name="f0"><input type=hidden name=DDDDD value=0>
<input name="upass" type=hidden value=0><input name="R2" type=hidden value=0>
<input name="0MKKey" type=hidden value="123456"><input name=v6ip type=hidden value=""></form>
'@
    $fixtureScript = @'
ps=1;pid='2';calg='12345678';
tmpchar=pid+form1.upass.value+calg; f0.upass.value=calcMD5(tmpchar)+calg+pid;
'@
    $plan = Get-LoginPlan @{ Source = '127.0.0.1'; Index = 1 } $config $library $null
    Assert-Equal 'Prepared' $plan.State 'Legacy profile fingerprint and form action'
    Assert-Equal 'http://172.18.3.3/0.htm' $plan.Target.AbsoluteUri 'Same page form action'
    Assert-Equal '1' $plan.Fields['R2'] 'MD5 flag'
    $classroomPlan = Get-LoginPlan @{} $config $classrooms ([uri]'http://172.18.2.2/')
    Assert-Equal 'http://172.18.2.2/0.htm' $classroomPlan.Target.AbsoluteUri 'Classroom submission stays on its origin'
    $openPage = $fixturePage
    foreach ($closedPage in @(
        ($openPage -replace '(?s)<form name="form1".*?</form>', '<div>该时段禁用</div>'),
        $openPage.Replace('name=upass type=password', 'name=upass type=password disabled'),
        $openPage.Replace('name=DDDDD type=text', 'name=DDDDD type=text readonly="readonly"'),
        $openPage.Replace('name=0MKKey type=submit', 'name=0MKKey type=submit aria-disabled="true"'),
        $openPage.Replace('<form name="form1"', '<form hidden name="form1"'),
        ($openPage + '<p>该时段<span>禁用</span></p>')
    )) {
        $fixturePage = $closedPage
        Assert-Equal 'LoginClosed' (Get-LoginPlan @{} $config $library $null).State 'Closed browser form blocks the hidden form'
    }
    $fixturePage = $openPage
    $accountSecure = [Security.SecureString]::new()
    foreach ($character in 'student-fixture'.ToCharArray()) { $accountSecure.AppendChar($character) }
    $passwordSecure = [Security.SecureString]::new()
    foreach ($character in 'test-password'.ToCharArray()) { $passwordSecure.AppendChar($character) }
    $saved = @{
        Account = [HfutCampus.Credentials]::Protect($accountSecure)
        Password = [HfutCampus.Credentials]::Protect($passwordSecure)
    }
    $accountSecure.Dispose()
    $passwordSecure.Dispose()
    $credential = Unprotect-Credential ([pscustomobject]$saved)
    try {
        Assert-Equal 'student-fixture' $credential.UserName 'DPAPI account round trip'
        Assert-Equal 'test-password' $credential.GetNetworkCredential().Password 'DPAPI password round trip'
        $submitStatus = 200
        $submitExit = 0
        $send = Submit-Login @{} $config $plan $credential
        Assert-Equal 'Submitted' $send 'HTTP 200 remains unverified'
        Assert-Equal $true ($fakeBody.Contains('DDDDD=student-fixture')) 'Account form encoding'
        Assert-Equal $true ($fakeBody.Contains('upass=' + $digest)) 'Legacy transformed wire password'
        Assert-Equal $false ($fakeBody.Contains('test-password')) 'Raw legacy password absent from request body'
        Assert-Equal $false ($plan.Fields.Contains('upass')) 'Plan releases credentials'
        $submitStatus = 403
        Assert-Equal 'LoginRejected' (Submit-Login @{} $config $plan $credential) 'HTTP rejection'
        $submitExit = 28
        Assert-Equal 'LoginTimeout' (Submit-Login @{} $config $plan $credential) 'HTTP timeout'
    }
    finally { $credential.Password.Dispose() }

    $fixturePage = $fixturePage.Replace('action=""', 'action="http://example.invalid/login"')
    Assert-Equal 'ProfileMismatch' (Get-LoginPlan @{} $config $library $null).State 'Cross-origin credential submission blocked'

    $generic = Get-HfutConfig $example
    $custom = $generic.Portals[0]
    $custom.Adapter = 'ConfiguredForm'
    $custom.LoginPath = '/login?lang=zh'
    $custom | Add-Member NoteProperty Fields ([pscustomobject]@{ carrier = 'fixture' })
    $custom | Add-Member NoteProperty HiddenFields ([pscustomobject]@{ formValue = '0MKKey' })
    $custom | Add-Member NoteProperty RedirectQueryFields ([pscustomobject]@{ valueFromRedirect = 'stage' })
    $source = [uri]'http://172.18.3.3/?stage=a%2Bb'
    $genericPlan = Get-LoginPlan @{} $generic $custom $source
    Assert-Equal 'Prepared' $genericPlan.State 'Generic form mapping'
    Assert-Equal 'a+b' $genericPlan.Fields['valueFromRedirect'] 'Redirect query decoded'
    Assert-Equal '123456' $genericPlan.Fields['formValue'] 'Hidden field copied'
    Assert-Equal 'fixture' $genericPlan.Fields['carrier'] 'Operator option applied'
    Assert-Equal 'ProfileMismatch' (Get-LoginPlan @{} $generic $custom ([uri]'http://172.18.3.3/?stage=x&stage=y')).State 'Ambiguous query is rejected'

    # Run monitoring state transitions with simulated links and a captive portal.
    function Get-WifiContext { return $script:link }
    function Get-EthernetContext { return $script:wiredLink }
    function Get-Connectivity {
        $script:probeCount++
        return @{ State = $script:networkState; Redirect = [uri]$script:activeProfile.Origin; Portal = $script:activeProfile }
    }
    function Get-LoginPlan($Context, $Config, $Portal, $Redirect) {
        if ($script:manualLoginDuringSetup) { $script:networkState = 'Online' }
        return @{ State = $script:planState; Portal = $Portal }
    }
    function Submit-Login($Context, $Config, $Plan, $Credential) {
        $script:loginCount++
        $script:submitOrigin = $Plan.Portal.Origin
        $script:submitLink = $Context.Key
        if ($script:allowThrough) { $script:networkState = 'Online' }
        return $script:loginResult
    }
    $config | Add-Member NoteProperty AllowHttp $true
    $config | Add-Member NoteProperty Credential ([pscustomobject]$saved)
    $state = New-MonitorState
    $t0 = [datetime]::new(2026, 11, 23, 4, 0, 0, [DateTimeKind]::Utc)
    $link = @{ State = 'OtherWifi' }
    $wiredLink = $null
    $probeCount = $loginCount = 0
    $manualLoginDuringSetup = $false
    $networkState = 'PortalEvidence'
    $activeProfile = $library
    $planState = 'Prepared'
    $loginResult = 'Submitted'
    $allowThrough = $true
    Assert-Equal 'OtherWifi' (Invoke-MonitorStep $null $config $state $root $t0).Code 'Home Wi-Fi ignored'
    Assert-Equal 0 $probeCount 'Zero probes away from campus'
    $link = @{ State = 'WaitingForIPv4' }
    $dhcp = Invoke-MonitorStep $null $config $state $root $t0
    Assert-Equal 'WaitingForIPv4' $dhcp.Code 'Wait for DHCP'
    Assert-Equal 1 $dhcp.Delay 'Recheck DHCP promptly'
    Assert-Equal 0 $loginCount 'No submission before DHCP'
    $link = @{ State = 'Ready'; Key = 'wifi-1' }
    $networkState = 'ConnectivityUnknown'
    $earlyProbe = Invoke-MonitorStep $null $config $state $root $t0
    Assert-Equal 'ConnectivityUnknown' $earlyProbe.Code 'First probe starts as soon as Wi-Fi has an IP and gateway'
    Assert-Equal 1 $earlyProbe.Delay 'Retry a transient wake-up probe promptly'
    $networkState = 'PortalEvidence'
    Assert-Equal 'OnlineAfterLoginAttempt' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(2)).Code 'Verified on the first step with a usable portal'
    Assert-Equal 1 $loginCount 'Single submission'
    $networkState = 'ConnectivityUnknown'
    Assert-Equal 'ConnectivityUnknown' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(20)).Code 'Timeout is not captive evidence'
    $networkState = 'PortalEvidence'
    $planState = 'PortalUnavailable'
    Assert-Equal 'PortalUnavailable' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(30)).Code 'Portal outage'
    Assert-Equal 1 $loginCount 'Portal outage never submits credentials'
    $planState = 'LoginClosed'
    $closed = Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(40)
    Assert-Equal 'LoginClosed' $closed.Code 'A disabled login page is distinguished from an outage'
    Assert-Equal 180 $closed.Delay 'A disabled login page is rechecked in three minutes'
    Assert-Equal 1 $loginCount 'A disabled login page does not submit credentials'
    Assert-Equal $false ([IO.File]::Exists((Get-RetryPath $root (Get-PortalOrigin $library)))) 'A disabled login page does not create a retry cooldown'
    $planState = 'Prepared'
    $allowThrough = $false
    $loginResult = 'LoginRejected'
    Assert-Equal 'LoginRejected' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(60)).Code 'Rejected result'
    $link = @{ State = 'WifiDisconnected' }
    Assert-Equal 'WifiDisconnected' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(65)).Code 'Disconnected'
    $link = @{ State = 'Ready'; Key = 'wifi-2' }
    Assert-Equal 'LoginRejected' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(70)).Code 'Backoff survives reconnect'
    Assert-Equal 2 $loginCount 'No retry during cooldown'
    $activeProfile = $classrooms
    $allowThrough = $true
    $loginResult = 'Submitted'
    Assert-Equal 'OnlineAfterLoginAttempt' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(81)).Code 'Classroom login despite library retry cooldown'
    Assert-Equal 'http://172.18.2.2' $submitOrigin 'Only the selected origin receives the submission'
    $activeProfile = $library
    $networkState = 'PortalEvidence'
    $allowThrough = $false
    Assert-Equal 'LoginRejected' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(90)).Code 'Library cooldown survives classroom login'
    $loginResult = 'LoginTimeout'
    Assert-Equal 'LoginTimeout' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(1861)).Code 'Slow portal timeout'
    $loginResult = 'Submitted'
    $unverified = Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(1922)
    Assert-Equal 'LoginNotVerified' $unverified.Code '200 alone is insufficient'
    Assert-Equal 1 $unverified.Delay 'Check the connection soon after the portal responds'
    $attemptsBeforeCheck = $loginCount
    Assert-Equal 'LoginNotVerified' (Invoke-MonitorStep $null $config $state $root $t0.AddSeconds(1923)).Code 'The reachability check respects retry backoff'
    Assert-Equal $attemptsBeforeCheck $loginCount 'Reachability recheck does not resubmit credentials'
    $log = [IO.File]::ReadAllText((Join-Path $root 'events.log'))
    Assert-Equal $true ($log.Contains('SessionExpired')) 'Session expiry is recorded'
    Assert-Equal $true ($log -match '(?m)LoginSubmitting\r?\n.* LoginResponseReceived\r?\n') 'Request and response are logged separately'
    Assert-Equal $false ($log.Contains('student-fixture') -or $log.Contains('test-password')) 'No credentials in event log'

    foreach ($beijingTime in '2026-11-22T23:30:00+08:00', '2026-11-28T00:30:00+08:00') {
        $at = ([datetimeoffset]::Parse($beijingTime)).UtcDateTime
        $state = New-MonitorState
        $link = @{ State = 'Ready'; Key = 'wifi' }
        $activeProfile = $classrooms
        $networkState = 'PortalEvidence'
        $planState = 'LoginClosed'
        $loginCount = 0
        $closed = Invoke-MonitorStep $null $config $state $root $at
        Assert-Equal 'LoginClosed' $closed.Code 'Closed portal determines whether to wait'
        Assert-Equal 0 $loginCount 'No submission to a closed portal'
        $planState = 'Prepared'
        $allowThrough = $true
        $loginResult = 'Submitted'
        Assert-Equal 'OnlineAfterLoginAttempt' (Invoke-MonitorStep $null $config $state $root $at.AddSeconds($closed.Delay)).Code 'Open portal is eligible for login at night'
        Assert-Equal 1 $loginCount 'One verified submission after reopening'
    }
    $state = New-MonitorState
    $activeProfile = $classrooms
    $networkState = 'PortalEvidence'
    $planState = 'Prepared'
    $manualLoginDuringSetup = $true
    $loginCount = 0
    Assert-Equal 'OnlineBeforeSubmission' (Invoke-MonitorStep $null $config $state $root $t0).Code 'Manual login completed during preparation'
    Assert-Equal 0 $loginCount 'No credential submission after another client authenticates'
    Assert-Equal $false ([IO.File]::Exists((Get-RetryPath $root (Get-PortalOrigin $classrooms)))) 'No retry cooldown for an abandoned submission'

    $state = New-MonitorState
    $link = @{ State = 'WifiDisconnected' }
    $config.EthernetGateways = @('192.0.2.1')
    $wiredLink = @{ State = 'Ready'; Key = 'ethernet-test'; Transport = 'Ethernet' }
    $networkState = 'PortalEvidence'
    $manualLoginDuringSetup = $false
    Assert-Equal 'OnlineAfterLoginAttempt' (Invoke-MonitorStep $null $config $state $root $t0).Code 'Ethernet authenticates with Wi-Fi disconnected'
    Assert-Equal 'ethernet-test' $submitLink 'Ethernet login reuses the selected wired link'
    Assert-Equal 'Ethernet' $state.Transport 'Reported transport reflects the successful link'
    $link = @{ State = 'Ready'; Key = 'wifi-test'; Transport = 'WiFi' }
    Assert-Equal 'wifi-test' (Get-ConnectionContext $null $config).Key 'Connected campus Wi-Fi retains priority'
    $link = @{ State = 'WifiDisconnected' }
    $config.EthernetGateways = @()
    Assert-Equal 'WifiDisconnected' (Get-ConnectionContext $null $config).State 'Existing Wi-Fi-only settings do not enable Ethernet'

    $named = [Threading.Mutex]::new($false, ($fixtureNamespace + '-MutexTest'))
    Assert-Equal $true (Enter-RunMutex $named) 'Worker mutex can be acquired'
    $named.ReleaseMutex()
    $named.Dispose()
}
finally {
    if ($null -ne $listener) { $listener.Dispose() }
    foreach ($file in [IO.Directory]::EnumerateFiles($root)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($root)
}
Write-Output 'PASS: PS 5.1 parser, C# compilation, windowless launch, task definition, DPAPI, HTTP transport, login and network transitions.'
