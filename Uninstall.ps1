[CmdletBinding(SupportsShouldProcess)]
param()

. (Join-Path $PSScriptRoot 'Core.ps1')
. (Join-Path $PSScriptRoot 'Task.ps1')
$root = Get-InstallRoot
$name = Get-TaskName
Assert-SafeFolder $root
if (-not $PSCmdlet.ShouldProcess($root, '停止后台、移除自启动和删除本工具凭据及日志')) { return }

$control = New-ControlMutex
if (-not (Enter-RunMutex $control)) { $control.Dispose(); throw '已有安装或卸载正在执行。' }
$mutex = $wake = $null
$locked = $false
try {
    $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if (-not $task -and -not [IO.Directory]::Exists($root)) { Write-Output '工具未安装。'; return }
    if ([IO.Directory]::Exists($root)) {
        $setup = Read-Json (Join-Path $root 'setup.json')
        if ((Get-Value $setup 'Product') -ne 'HfutCampusNet') { throw '安装目录缺少有效标记。' }
        [IO.File]::WriteAllText((Join-Path $root 'stop.flag'), '')
    }
    $wake = New-WakeEvent
    $null = $wake.Set()
    if ($task) { $null = Disable-ScheduledTask -TaskName $name }
    $mutex = New-RunMutex
    $locked = Enter-RunMutex $mutex 50000
    if (-not $locked) { throw '后台尚在退出，请稍后重新运行 Uninstall.ps1。' }
    if ($task) {
        if ((Get-ScheduledTask -TaskName $name).State -eq 'Running') { Stop-ScheduledTask -TaskName $name }
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
    }
    # The windowless launcher waits for the child and may still be exiting.
    for ($i = 0; $i -lt 10; $i++) {
        try { Remove-CampusFiles $root; break }
        catch [IO.IOException] { if ($i -eq 9) { throw }; Start-Sleep -Milliseconds 250 }
    }
    Write-Output '已停止并卸载。'
}
finally {
    if ($locked) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
    if ($null -ne $wake) { $wake.Dispose() }
    $control.ReleaseMutex()
    $control.Dispose()
}
