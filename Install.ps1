param(
    [string]$Ssid,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.example.json'),
    [switch]$AllowHttp,
    [switch]$Preview,
    [switch]$NoStart
)

. (Join-Path $PSScriptRoot 'Core.ps1')
. (Join-Path $PSScriptRoot 'Task.ps1')
$root = Get-InstallRoot
$name = Get-TaskName
$task = New-CampusTask $root
$config = Get-HfutConfig $ConfigPath
if ($PSBoundParameters.ContainsKey('Ssid')) {
    if ([string]::IsNullOrWhiteSpace($Ssid) -or [Text.Encoding]::UTF8.GetByteCount($Ssid) -gt 32 -or
        $Ssid -match '[\x00-\x1f\x7f]') { throw 'SSID 必须是有效的 Wi-Fi 名称。' }
    $config.Ssid = $Ssid
}
$origins = @($config.Portals | ForEach-Object { Get-PortalOrigin $_ })
$isHttp = @($config.Portals | Where-Object { ([uri]$_.Origin).Scheme -eq 'http' }).Count -gt 0
if ($Preview) {
    [pscustomobject]@{
        InstallRoot = $root; Ssid = $config.Ssid; Origin = $origins -join ', '; Http = $isHttp
        Action = $task.Actions[0].Execute; Trigger = $task.Triggers[0].CimClass.CimClassName
        LogonType = $task.Principal.LogonType; ExecutionTimeLimit = $task.Settings.ExecutionTimeLimit
        RestartCount = $task.Settings.RestartCount; MultipleInstances = $task.Settings.MultipleInstances
    }
    return
}
if ($isHttp) {
    Write-Warning '该门户使用 HTTP。学号和可被截获、重放的认证数据会经过未加密连接。'
    if (-not $AllowHttp) { throw '确认接受传输风险后，加 -AllowHttp 重新运行安装。' }
}
if (-not [IO.File]::Exists((Join-Path ([Environment]::SystemDirectory) 'curl.exe'))) { throw '当前 Windows 缺少系统 curl.exe。' }
$control = New-ControlMutex
$locked = Enter-RunMutex $control
if (-not $locked) { $control.Dispose(); throw '已有安装或卸载正在执行。' }
$stage = $null
$moved = $false
$registered = $false
try {
    Assert-SafeFolder $root
    if ((Test-Path -LiteralPath $root) -or (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)) {
        throw '发现已有安装。更换配置或密码时，请先运行 Uninstall.ps1。'
    }
    Import-Native
    $account = Read-Host '校园网账号' -AsSecureString
    $password = $null
    try {
        $password = Read-Host '校园网密码' -AsSecureString
        if ($account.Length -eq 0 -or $password.Length -eq 0) { throw '账号和密码不能为空。' }
        $config | Add-Member -NotePropertyName AllowHttp -NotePropertyValue ([bool]$AllowHttp) -Force
        $config | Add-Member -NotePropertyName Credential -NotePropertyValue @{
            Account = [HfutCampus.Credentials]::Protect($account)
            Password = [HfutCampus.Credentials]::Protect($password)
        } -Force
    }
    finally {
        $account.Dispose()
        if ($null -ne $password) { $password.Dispose() }
    }
    $stage = $root + '-stage-' + [guid]::NewGuid().ToString('N')
    $null = [IO.Directory]::CreateDirectory($stage)
    foreach ($item in Get-PackageFiles) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $item) -Destination $stage }
    Write-Json (Join-Path $stage 'settings.json') $config
    Write-Json (Join-Path $stage 'setup.json') @{ Product = 'HfutCampusNet'; Version = 1 }
    $launcher = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Launcher.cs') -Raw
    Add-Type -TypeDefinition $launcher -OutputAssembly (Join-Path $stage 'Launcher.exe') -OutputType WindowsApplication
    [IO.Directory]::Move($stage, $root)
    $moved = $true
    $null = Register-ScheduledTask -TaskName $name -InputObject $task -ErrorAction Stop
    $registered = $true
    if (-not $NoStart) {
        try { Start-ScheduledTask -TaskName $name -ErrorAction Stop }
        catch { Write-Warning '开机自启已注册。立即启动失败，请运行 Start.ps1 或重新登录 Windows。' }
    }
    Write-Output '安装已完成。使用 Status.ps1 查看认证状态。'
}
catch {
    if ($moved -and -not $registered) { Remove-CampusFiles $root }
    throw
}
finally {
    if ($stage -and [IO.Directory]::Exists($stage)) { Remove-CampusFiles $stage }
    $control.ReleaseMutex()
    $control.Dispose()
}
