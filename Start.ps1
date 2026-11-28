param([switch]$Once)

. (Join-Path $PSScriptRoot 'Core.ps1')
$root = Get-InstallRoot
$file = Join-Path $root 'Worker.ps1'
if (-not [IO.File]::Exists($file)) { throw '请先运行 Install.ps1。' }
if ([IO.File]::Exists((Join-Path $root 'stop.flag'))) { throw '卸载尚未完成，请重新运行 Uninstall.ps1。' }
if ($Once) {
    $shell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file -Once
    exit $LASTEXITCODE
}
$task = Get-ScheduledTask -TaskName (Get-TaskName)
if ($task.State -eq 'Running') {
    $wake = New-WakeEvent
    try { $null = $wake.Set() }
    finally { $wake.Dispose() }
}
else { Start-ScheduledTask -TaskName (Get-TaskName) }
Write-Output '已请求后台检查。使用 Status.ps1 查看进度。'
