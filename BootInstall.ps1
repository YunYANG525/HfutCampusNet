[CmdletBinding()]
param([string]$OwnerSid, [switch]$Preview, [switch]$Remove)

. (Join-Path $PSScriptRoot 'Core.ps1')
. (Join-Path $PSScriptRoot 'Task.ps1')

function New-BootAcl($AdminSid, $SystemSid, $ServiceSid, $DesktopSid, [bool]$StatusDirectory) {
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($AdminSid)
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [Security.AccessControl.PropagationFlags]::None
    foreach ($identity in @($AdminSid, $SystemSid)) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity, 'FullControl', $inherit, $propagation, 'Allow'))
    }
    $serviceRights = if ($StatusDirectory) { 'Modify' } else { 'ReadAndExecute' }
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($ServiceSid, $serviceRights, $inherit, $propagation, 'Allow'))
    if ($StatusDirectory) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($DesktopSid, 'ReadAndExecute', $inherit, $propagation, 'Allow'))
    }
    else {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($DesktopSid, 'ExecuteFile, ReadAttributes',
            [Security.AccessControl.InheritanceFlags]::None, $propagation, 'Allow'))
    }
    return $acl
}

function New-BootTaskDefinition([string]$Path) {
    $pwsh = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $worker = Join-Path $Path 'Worker.ps1'
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $worker + '" -Boot'
    $action = New-ScheduledTaskAction -Execute $pwsh -WorkingDirectory $Path -Argument $arguments
    $options = @{
        AllowStartIfOnBatteries = $true; DontStopIfGoingOnBatteries = $true
        StartWhenAvailable = $true; MultipleInstances = 'IgnoreNew'; ExecutionTimeLimit = [timespan]::Zero
        RestartCount = 3; RestartInterval = New-TimeSpan -Minutes 1
    }
    $runAs = New-ScheduledTaskPrincipal -UserId 'LOCALSERVICE' -LogonType ServiceAccount -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet @options
    New-ScheduledTask -Action $action -Trigger $trigger -Principal $runAs -Settings $settings
}

$root = Get-BootRoot
$taskName = 'HfutCampusNet-Boot'
if ($Preview) {
    $definition = New-BootTaskDefinition $root
    return [pscustomobject]@{
        Task = $taskName; Principal = $definition.Principal.UserId; LogonType = [string]$definition.Principal.LogonType
        Trigger = $definition.Triggers[0].CimClass.CimClassName; Directory = $root
    }
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrator approval is required to register the boot task.'
}
if ($identity.User.Value -cne $OwnerSid) { throw 'Elevate as the same Windows user that installed the existing task.' }

$programData = [Environment]::GetFolderPath('CommonApplicationData')
Assert-SafeFolder $programData
Assert-SafeFolder $root
$state = Join-Path $root 'state'
$lockFile = Join-Path $root 'auth.lock'
$files = 'Core.ps1', 'Task.ps1', 'Portal.ps1', 'Native.cs', 'Monitor.ps1', 'Worker.ps1'
$installed = @(Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue)
if ($Remove) {
    if (-not [IO.Directory]::Exists($root)) { return }
    $meta = Read-Json (Join-Path $root 'setup.json')
    if ((Get-Value $meta 'Product') -ne 'HfutCampusNetBoot' -or (Get-Value $meta 'Owner') -ne $OwnerSid) {
        throw 'The startup installation does not match this Windows user.'
    }
    Assert-SafeFolder $state
    if ($installed) {
        Disable-ScheduledTask -TaskName $taskName -TaskPath '\' | Out-Null
        Stop-ScheduledTask -TaskName $taskName -TaskPath '\'
        Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false
    }
    Remove-CampusFiles $state
    foreach ($file in ($files + @('setup.json', 'settings.json', 'auth.lock'))) {
        [IO.File]::Delete((Join-Path $root $file))
    }
    if (-not @([IO.Directory]::EnumerateFileSystemEntries($root)).Count) { [IO.Directory]::Delete($root) }
    return
}

if ($installed -or [IO.Directory]::Exists($root)) { throw 'A startup task or its protected directory already exists.' }
$userRoot = Get-InstallRoot
Assert-SafeFolder $userRoot
$config = Get-HfutConfig (Join-Path $userRoot 'settings.json')
$account = $password = $null
Import-Native
try {
    $account = [HfutCampus.Credentials]::Unprotect($config.Credential.Account)
    $password = [HfutCampus.Credentials]::Unprotect($config.Credential.Password)
    $config.Credential = @{
        Account = [HfutCampus.Credentials]::Protect($account, $true)
        Password = [HfutCampus.Credentials]::Protect($password, $true)
    }
}
finally {
    if ($account) { $account.Dispose() }
    if ($password) { $password.Dispose() }
}

$admins = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$localService = [Security.Principal.SecurityIdentifier]::new('S-1-5-19')
$desktopUser = $identity.User
$rootCreated = $taskCreated = $false
try {
    $rootAcl = New-BootAcl $admins $system $localService $desktopUser $false
    $stateAcl = New-BootAcl $admins $system $localService $desktopUser $true
    $null = [IO.Directory]::CreateDirectory($root, $rootAcl)
    $rootCreated = $true
    $null = [IO.Directory]::CreateDirectory($state, $stateAcl)
    foreach ($file in $files) {
        $source = Get-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Force
        if ($source.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected reparse point in package.' }
        Copy-Item -LiteralPath $source.FullName -Destination $root
    }
    Write-Json (Join-Path $root 'settings.json') $config
    Write-Json (Join-Path $root 'setup.json') @{ Product='HfutCampusNetBoot'; Owner=$OwnerSid }
    [IO.File]::WriteAllText($lockFile, '')
    $fileAcl = Get-Acl -LiteralPath $lockFile
    $fileAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($desktopUser, 'Read', 'Allow'))
    Set-Acl -LiteralPath $lockFile -AclObject $fileAcl

    $definition = New-BootTaskDefinition $root
    Register-ScheduledTask -TaskName $taskName -TaskPath '\' -InputObject $definition | Out-Null
    $taskCreated = $true
    Start-ScheduledTask -TaskName $taskName -TaskPath '\'
}
catch {
    if ($taskCreated) { Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue }
    if ($rootCreated) {
        foreach ($file in ($files + @('setup.json', 'settings.json', 'auth.lock'))) {
            [IO.File]::Delete((Join-Path $root $file))
        }
        Remove-CampusFiles $state
        if (-not @([IO.Directory]::EnumerateFileSystemEntries($root)).Count) { [IO.Directory]::Delete($root) }
    }
    throw
}
