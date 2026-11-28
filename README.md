# 合肥工业大学宣城校区 Windows 校园网自动认证

适用于 Windows 11。默认配置匹配本机实测的 `hfut-wlan`，Windows 用户登录后由任务计划程序启动隐藏后台。工具通过 WLAN 连接通知、恢复事件和低频定时检查发现认证需求，以 HTTPS 请求确认联网。依赖 Windows PowerShell 5.1、系统自带的 `curl.exe`、.NET Framework 和任务计划程序。

## 安装与卸载

1. 解压整个项目。在 Windows Wi-Fi 设置中给校园网勾选「自动连接」。学校 SSID 如果不同，替换下面的 `hfut-wlan`。
2. 在项目目录打开 PowerShell。可先预览任务定义。预览只读取配置和构造任务对象。

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -Preview
   ```

3. **校园门户实测使用 HTTP。** 学号和认证数据会经过未加密连接。页面的 MD5 密码转换无法防止监听和重放。接受这个风险后再执行下面的命令。在本机控制台输入账号和密码，输入会遮蔽。Windows DPAPI 将两者分别加密到当前用户的本地配置。命令里的执行策略只作用于这次 PowerShell 进程。

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -Ssid "hfut-wlan" -AllowHttp
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Status.ps1
   ```

4. 需要手动触发一次检查时运行以下命令。后台正在运行时，第一条会唤醒已有进程。使用 `-Once` 可在后台停止时从前台执行一轮检查，仍遵循同一套认证条件和退避窗口。安装时可用 `-NoStart` 跳过本次自动启动，任务会在下次 Windows 登录时启动。

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Start.ps1
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Start.ps1 -Once
   ```

5. 卸载会停止后台并移除计划任务、安装副本、DPAPI 加密凭据和运行日志。更换密码或登录配置时，先卸载，再重新安装。源代码和你单独保存的诊断文件可以自行保留。

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Uninstall.ps1
   ```

安装目录为 `%LOCALAPPDATA%\HfutCampusNet`。如果 Windows 11 报告 WLAN 位置权限受限，检查「设置 → 隐私和安全性 → 位置」中的位置服务和桌面应用访问权限。任务以当前 Windows 用户的交互令牌运行。单位设备如果有组策略阻止 PowerShell 或任务注册，需要按设备管理策略处理。 [微软 WLAN API 位置权限](https://learn.microsoft.com/en-us/windows/win32/nativewifi/wi-fi-access-location-changes) · [任务计划程序交互令牌](https://learn.microsoft.com/en-us/windows/win32/api/taskschd/nf-taskschd-iprincipal-get_logontype)

## 校园网入口和参考资料

默认配置包含两个入口。按校区常见的入口分布，图书馆、宿舍等区域使用 `172.18.3.3`，敬亭、新安学堂等区域使用 `172.18.2.2`。两处 Wi-Fi 同名时，后台仍按当前网络返回的重定向选择对应入口。安装时录入同一套账号密码即可。

- **本机只读实测。** 无线网卡连在 `hfut-wlan` 时，Microsoft 的 HTTP 探测返回 302 并跳向 `http://172.18.3.3/`。两个入口的桌面 `/0.htm` 和 `/a41.js` 均可读取，解析出的登录方法均为 POST，提交目标各自是本入口的 `/0.htm`。敬亭、新安学堂现场的实际重定向及两处真实账号认证待实测。
- **历史资料。** 宣城校区 2012 年通知列出 `172.18.3.3`。学校另有公告提到 `192.168.4.1`，本项目采用本机 WLAN 的观察结果。 [宣城校区认证通知](https://xc.hfut.edu.cn/04/80/c1955a1152/page.htm) · [学校新认证页面公告](https://it.hfut.edu.cn/info/1026/2698.htm)
- **参考项目。** `demo133/campusnet` 更适合多校、多 Portal 的场景，Windows 图形版支持凭据管理器。所审查的 Dr.COM 模块展示了较新的 `/drcom/login` 和 ePortal 路线，未找到这次观测到的桌面脚本转换流程。另一个项目 README 示例将含账号密码的完整 URL 放入 INI。这里采用 Windows 原生后台和单独的宣城适配器。 [campusnet 文档](https://github.com/demo133/campusnet) · [campusnet Dr.COM 源码](https://github.com/demo133/campusnet/blob/main/campusnet/providers/drcom.py) · [hfut-network-auto-login 配置说明](https://github.com/SocialYjj/hfut-network-auto-login)

## 诊断及适配

连接校园 Wi‑Fi 或校园有线网后运行以下命令。输出包含连接方式、已连接的 SSID、门户地址、重定向路径、表单方法和字段名称。诊断只读取页面和脚本，报告省略查询值、Cookie、Token、字段值、本机 IPv4 和 MAC。报告里的预测提交来自页面分析。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Diagnose.ps1 -Ssid "hfut-wlan" -OutputPath .\portal-diagnostics.json
```

可加 `-PortalOrigin http://172.18.2.2` 手动检查配置中的第二个入口。报告中的 `redirect` 始终记录本机实际收到的重定向，`portal` 记录本次读取的入口。

如果页面变更或需要核对实际请求，在 Edge 按 F12 打开「网络」，打开「保留日志」，在正确的校园门户手动登录一次。点击出现的登录请求，手抄 **来源、路径、方法、Content-Type、查询或表单字段名、运营商字段名，以及页面上是否有动态参数**。仅分享这些结构信息。完整 URL、Payload、Cookie、Token、密码、学号、带参请求截图和 HAR 文件可能含凭据。

### 配置入口

| 设置 | 作用 |
| --- | --- |
| `Ssid` | 指定匹配的 Wi-Fi 名称，区分大小写 |
| `Portals` | 每个入口独立配置，包含认证来源 `Origin` 和固定 IPv4 `Address`。域名的 HTTPS 证书仍按域名正常验证 |
| `PagePath` / `PageMarker` / `FormName` | 登录页路径、识别标记、表单名称 |
| `ScriptPath` | 宣城桌面 Dr.COM 脚本校验。适配器逐次读取页面脚本和隐藏字段 |
| `LoginPath` / `Method` / `Encoding` | 提交路径、请求方法、编码。空路径采用表单 action。通用适配器支持表单或 JSON POST，也支持 HTTPS GET |
| `Fields` | 已核实的固定非敏感字段，例如运营商值 |
| `HiddenFields` / `RedirectQueryFields` | 提交字段到隐藏字段或同源重定向的查询字段名的映射 |
| `UseRedirectPage` / `FollowLoginRedirects` | 可选同源行为。启用后可用重定向地址初始化，或在提交后的 301/302/303 执行同源 GET |
| `RejectionMarker` | 可选的已验证拒绝标记。外网验证仍是成功判据 |
| `Probe` | HTTP Portal 检测和 HTTPS 验证地址、期望内容和间隔 |

可复制 `config.example.json` 并通过 `-ConfigPath` 使用。普通表单把 `Adapter` 设为 `ConfiguredForm`。如果新版 Portal 需要动态签名、验证码或额外交互，按新协议修改 `Portal.ps1`。通过配置打开 HTTP 时，工具只允许提交给已配置的私有 IPv4 来源。

### 状态和重试

联网后仍可能收到 Windows 延迟打开的认证标签页。后台会在接下来的约 16 秒内检查匹配的 Chrome 或 Edge 标签页，并把最近一次查找结果写到 `portal-tab-status.log`。

Dr.COM 的登录页还能打开时，后台会检查页面是否显示「该时段禁用」，以及学号、密码和提交控件是否可用。门户关闭登录时，后台每三分钟重新读取页面，等输入界面开放后再认证。

后台提交前会再检查一次联网状态。如果浏览器已完成认证，状态显示「后台提交前已确认联网」。后台发起认证和收到门户响应会分别记录。日志中的「后台尝试认证后确认联网」表示联网是在后台尝试之后测得的。

唤醒或重连后，首次探测使用 1 秒的 HTTP 超时和 2 秒的 HTTPS 回退超时。临时探测失败后隔 1 秒再查。门户同意接收提交但当次联网验证尚未通过时，后台隔 1 秒再检查网络，仍按原有退避控制提交凭据的频率。

默认的 Microsoft HTTP 探测返回预期内容时，后台优先用华为的 HTTPS 联网探测进行确认。该请求只检查是否收到空的 HTTP 204 响应，超时或响应不匹配时回退到原来的 Microsoft HTTPS 验证。

校园 Wi-Fi 优先。有线认证默认关闭。需要时，把本人所在校园网络的默认网关加入 EthernetGateways，再安装或更新配置。

网卡有 IPv4 地址和默认网关后立即探测。有线网会额外检查一个普通 HTTP 网址，遇到配置中的门户重定向才尝试认证。识别门户后读取登录页，提交前确认连接和入口仍相同，再用同一网卡发出认证请求并通过 HTTPS 确认外网。默认联网时每 150 秒检查一次，连接变化和恢复事件可提前触发。两处门户独立退避。登录失败经过 30 秒、60 秒和后续 30 分钟冷却，明确拒绝直接进入 30 分钟冷却。 [微软 NCSI 官方说明](https://learn.microsoft.com/en-us/windows-server/networking/ncsi/ncsi-overview)

外网验证通过后，后台会尝试关闭 Chrome 或 Edge 中当前选中且地址匹配配置的门户标签页。识别使用 Windows UI Automation，按门户的协议、服务器和页面路径核对。 [微软 UI Automation 文档](https://learn.microsoft.com/en-us/dotnet/framework/ui-automation/invoke-a-control-using-ui-automation)

## 验证

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "try { & '.\Test.ps1'; [Environment]::Exit(0) } catch { throw }"
```

自动测试覆盖 PowerShell 5.1 语法、C# 编译、无控制台窗口的启动器、任务定义、DPAPI、本地 HTTP 重定向和 Cookie、登录成功与拒绝、超时、独立退避、重连以及同 SSID 跨入口切换。计划任务预览和卸载预览可独立运行。**待实测**包括任务实际注册与注销、两处真实账号提交后 HTTPS 联网、Windows 重新登录后的自动启动、不同设备的休眠恢复。


## 许可证

[MIT](LICENSE)。这是由个人维护的非官方校园网工具。
