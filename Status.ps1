param([ValidateRange(0,100)][int]$Tail = 10)

. (Join-Path $PSScriptRoot 'Core.ps1')
$root = Get-InstallRoot
$task = Get-ScheduledTask -TaskName (Get-TaskName) -ErrorAction SilentlyContinue
$state = Read-Json (Join-Path $root 'status.json')
$origin = Get-Value $state 'portalOrigin' ''
$guard = if ($origin) { Read-Json (Get-RetryPath $root $origin) }
         else { Read-Json (Join-Path $root 'retry.json') }
[pscustomobject]@{
    Task = $(if ($task) { [string]$task.State } else { '未安装' })
    '状态' = $(if ($state) { Get-StatusLabel $state.state } else { '暂无记录' })
    '认证入口' = $origin
    '连接方式' = $(switch (Get-Value $state 'transport') { 'WiFi' { 'Wi‑Fi' } 'Ethernet' { '有线' } })
    '记录时间' = $(if ($state) { [datetime]::Parse([string]$state.utc).ToLocalTime() })
    '下次可提交时间' = $(if ($guard) { [datetime]::Parse([string]$guard.NextUtc).ToLocalTime() })
    '配置目录' = $root
}
$log = Join-Path $root 'events.log'
if ($Tail -gt 0 -and [IO.File]::Exists($log)) { Get-Content -LiteralPath $log -Tail $Tail }
