# NJUPT-net-KeepAlive

当前版本：**1.4.3**

南京邮电大学（NJUPT）校园网 **后台保活 + 断网自动重连** 的轻量 PowerShell 方案。

面向的场景：Windows 常开、需要远程控制、每天晚上校园网会断、第二天早上恢复后需要重新认证。
脚本在后台静默运行，检测到没网就自动完成 Drcom Portal 认证。

> 只针对 NJUPT 的 Drcom 认证和 `NJUPT-CMCC` / `NJUPT-CHINANET` / `NJUPT` 三个 SSID。
> 其他学校请改 `PortalIP`、`SSID` 和认证参数。

## 特性

- **零额外依赖**：只用 Windows 自带的 PowerShell 5.1、`curl.exe` 和 `netsh`
- **占用小**：一个 PowerShell 进程常驻，内存约 30–50 MB
- **后台静默**：计划任务开机 / 登录自动启动，隐藏窗口
- **以系统联网状态为准**：直接用 Windows 自己的联网判定，不再按网卡类型猜
- **NAT 感知**：优先用网卡 IP，认证失败时回退到 Portal 页面里的 `v46ip`
- **断网自愈**：只在链路异常时才动手；正常时 60–120 秒零请求轮询
- **分层退避**：按故障类型分别退避（10–120 秒），不再一律等 5 分钟
- **夜间静默**：识别 23:30–06:00 的禁止上网时段，直接睡到 06:00，不做无效请求
- **单实例保护**：同一时间只允许一个保活进程运行，避免两个任务互相顶号
- **日志可查**：记录出口地址、HTTP 状态、`curl` 退出码和 Portal 响应，账号密码会被隐藏

## 实测范围

已在南邮校园网实测通过：

- 无线 + `NJUPT-CMCC`（`@cmcc`）

1.4.x 只按无线网卡工作（`WlanIface` / 802.11 接口），没有单独的“有线认证”分支。

以下按 Drcom 通用规则实现，但**未在真实账号上验证**：

- `@telecom`（电信）、`@unicom`（联通）、空后缀（通用）

如果你的运营商账号格式不同，改 `config.ps1` 的 `AccountSuffix` 即可，不需要动代码。

## 适用 / 不适用

适用：

- Windows 10/11，常开机器
- 校园网是 Drcom Web Portal 认证
- 无线（`WlanIface` 指定的网卡）需要自动重新认证
- 希望远程桌面、远程控制软件在断网后能自动恢复

不适用：

- 需要图形验证码 / 短信验证 / App 扫码的认证
- 802.1X 客户端认证
- Linux / macOS

## 工作原理

```
每轮只做一次快照，再由快照决定一个动作：

  ├─ 系统是否已联网（Network List Manager，零请求）
  │    └─ 是 → 什么都不做，60–120 秒后再看
  ├─ 无线网卡状态 / SSID / 信号（netsh，仅在网卡 Up 时读）
  ├─ IPv4 与网关（.NET NetworkInterface，不走 WMI）
  ├─ 网关 ICMP ≤ 1 秒
  ├─ Portal 10.10.244.11:802 TCP ≤ 1 秒
  └─ 任一层失败即短路，不再继续往下测

判定结果与动作：

  Online            已经在网，不动
  PortalClosed      23:30–06:00，睡到 06:00 前后
  LinkDown / 换网   netsh connect（60 秒内最多一次）
  NoIP              先 ipconfig /renew（10 分钟内最多一次）；仍无 IP 则升级为重连
  NoGateway         先观察 60 秒（多轮快照），仍不通则「断开 → 重连 WiFi」
  PortalDown        先观察 60 秒，仍不通则「断开 → 重连 WiFi」
  NeedsLogin        连续两次探测都失败，才抓 Portal 配置并登录
```

`NoGateway` / `PortalDown` / `NoIP` 的「重连」= `netsh wlan disconnect` →
1.5 秒 → `netsh wlan connect`，只用于「关联还在、但 AP 后面没有任何响应」的卡死状态
（HTTPS 探测、Portal TCP、网关 ICMP 全部失败并持续 `StuckEscalateSeconds`）。
重连自带退避 60 → 120 → 300 → 600 秒（封顶 10 分钟），回到 Online 后重置；
不 disable/enable 网卡、不 `/release`。每次重连写 `[wifi] R3 ...` 日志。

Portal 页面（`a79.htm` / `a59.js` / `loadConfig`）的结果会缓存 30 分钟，
只有缓存过期或认证失败时才会重新抓取；链路不通时根本不会去抓。

几个和 NJUPT 相关的关键点：

| 现象 | 原因 | 本项目的处理 |
|---|---|---|
| 未认证时域名解析失败 | DNS 被 Portal 阻断 | 认证地址用 IP `10.10.244.11` |
| `Invoke-WebRequest` 报“基础连接已关闭” | 服务器要求 TLS 重协商，.NET schannel 不支持 | 认证请求改用 `curl.exe` |
| 报“认证操作非本机终端” | 有线经路由器 NAT，本机私网 IP 与服务器看到的 IP 不一致 | 从 `a79.htm` 的 `v46ip` 取真实 IP |
| HTTPS 用 IP 访问证书不匹配 | 证书绑定域名 | `curl -k` 跳过校验 |

## 快速开始

### 1. 安装

右键 `install.bat` → **以管理员身份运行**，按提示：

1. 选择校园网：`1` = CMCC，`2` = CHINANET，`3` = NJUPT
2. 输入学号
3. 输入密码
4. 自动生成 `config.ps1`、注册计划任务、后台启动

看到 `Done. Keepalive is running in background.` 即成功。

### 2. 验证

在项目目录运行：

```powershell
Get-Content .\keepalive.log -Tail 30
```

断网状态下应看到：

```
06:00:31 [portal] request ip=10.163.159.4 js=4.5.1 suffix="@cmcc" method=1 cached=True
06:00:33 [portal] result http=200 curl=0
06:00:34 [portal] login kind=Ok online=True dur=2s
06:00:34 [dns] flushdns exit=0 dur=133ms
06:00:49 [state] NeedsLogin -> Online
```

也可以手动跑单次调试：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\portal.ps1 -Once -DebugMode
```

注意：`-Once` 在**在线状态**下会直接退出，只有断网/未认证时才会触发认证。

也可以双击 `test-once.bat`。它会先暂停，请你在 Portal 注销后按任意键，
然后只执行一次认证并显示最近日志。

只检查 Portal 地址和客户端 IP，不提交登录：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\portal.ps1 -ProbeOnly
```

在线状态下强制执行一次登录测试，仅在明确需要调试时使用：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\portal.ps1 -Once -ForceLogin -DebugMode
```

### 3. 卸载

右键 `uninstall.bat` → 以管理员身份运行。

## 配置项

`config.ps1` 由安装向导自动生成，也可以手动改：

| 键 | 说明 | 示例 |
|---|---|---|
| `Username` | 学号 | `your-student-id` |
| `Password` | 密码 | `your-password` |
| `AccountSuffix` | Portal 页面显示的运营商后缀 | `@cmcc` |
| `SSID` | 校园 WiFi 名称 | `NJUPT-CMCC` |
| `WlanIface` | 无线网卡名 | `WLAN` |
| `PortalHost` | 认证页域名（保留字段，install.ps1 会写入；脚本实际用 `PortalIP` 拼 URL，不读取此项） | `p.njupt.edu.cn` |
| `PortalIP` | 认证服务器 IP（**关键**） | `10.10.244.11` |
| `PortalPort` | eportal 端口 | `802` |

以下键**全部可选**，不写就使用默认值：

| 键 | 默认 | 说明 |
|---|---|---|
| `LoginConnectTimeout` | `3` | 登录请求的连接超时（秒） |
| `LoginMaxTime` | `8` | 登录请求总超时（秒） |
| `LoginWaitSeconds` | `20` | 登录后等待联网的时长（秒） |
| `PageMaxTime` | `6` | 抓取 Portal 页面配置的超时（秒） |
| `PortalCacheMinutes` | `30` | Portal 页面配置缓存时长（分钟） |
| `IdleSeconds` | `60` | 在线时的轮询间隔（秒） |
| `IdleStableSeconds` | `120` | 连续 10 次在线后的轮询间隔（秒） |
| `LinkDownAlertMinutes` | `10` | 链路持续异常多久后写告警日志（分钟） |
| `ProbeTimeoutSeconds` | `4` | 单个探测目标的超时（秒） |
| `LoginCooldownSeconds` | `600` | 两次 Portal 登录之间的最小间隔（秒） |
| `ConnectCooldownSeconds` | `60` | 两次 `netsh wlan connect` 的最小间隔（秒） |
| `RenewCooldownSeconds` | `600` | 两次 `ipconfig /renew` 的最小间隔（秒） |
| `StuckEscalateSeconds` | `60` | `NoGateway` / `PortalDown` 持续多久后才断开重连 Wi-Fi（秒） |
| `LogMaxBytes` | `2097152` | 日志轮转阈值（字节） |
| `LogKeep` | `3` | 保留的历史日志份数 |

`PortalIP` 可以通过在线时执行 `Resolve-DnsName p.njupt.edu.cn -Type A` 获取。

从旧版本升级时，除了更新 `portal.ps1`，还要把已有 `config.ps1` 中的
`PortalPort` 从 `804` 改为 `802`。安装向导生成的配置已经使用新端口。

请只保留一个保活任务。旧任务名 `NJUPT-Portal-KeepAlive` 与新任务
`NJUPT-net-KeepAlive` 不应同时启用；新版脚本另有单实例锁作为第二层保护。

脚本会从 Portal 的 `page/loadConfig` 接口读取当前账号后缀、登录方式和终端参数。
服务器信息可用时以服务器配置为准，本地 `AccountSuffix` 作为读取失败时的兜底。

## 链路状态与日志

日志每行以标签开头。`[state]` 只在状态变化时出现，`[loop]` 每轮一行：

```
18:23:11 [state] Online -> LinkDown ssid="NJUPT-CMCC" sig=- ip=- gw=-
18:23:11 [wifi] R1 connect exit=0 timeout=False dur=8421ms out="request completed"
18:23:19 [wifi] R1 result ssid="" signal= ok=False
18:23:19 [loop] retry in 10s state=LinkDown fail=1 down=8s
18:40:02 [alert] wifi not usable for 10m (state=LinkDown fails=17); still retrying with backoff (auto reconnect included), see README
11:07:00 [state] Online -> NoGateway ssid="NJUPT-CMCC" sig= ip=10.163.159.4 gw=10.163.255.254 portal=False dur=7774ms
11:09:05 [wifi] no gateway for a while, escalating to reconnect
11:09:05 [wifi] R3 disconnect exit=0 dur=71ms
11:09:08 [wifi] R3 connect exit=0 timeout=False dur=95ms out="..."
11:09:10 [wifi] R3 result ssid="NJUPT-CMCC" ok=True attempt=1
06:00:05 [state] PortalClosed -> NoIP ip=169.254.11.7
06:00:09 [wifi] R2 renew exit=0 timeout=False dur=3210ms
06:00:12 [portal] login kind=Ok online=True dur=1.9s
06:00:12 [metric] down_duration=6h30m cause=PortalClosed
```

| 标签 | 含义 |
|---|---|
| `[state]` | 链路状态发生变化 |
| `[net]` | 联网判定相关（例如 NLM 与实测结果不一致） |
| `[wifi]` | 无线连接 / 续租动作，含 `netsh` 原始输出与耗时 |
| `[portal]` | Portal 请求与返回 |
| `[loop]` | 本轮结束，下一轮的等待时间 |
| `[auth]` | 账号 / 密码类配置错误 |
| `[alert]` | 持续异常（脚本仍在退避重试，含自动重连） |
| `[metric]` | 断网时长与原因的统计行 |
| `[dns]` | 登录成功后的 `ipconfig /flushdns` |
| `[dry]` | `-NoRepair` 模式下"本来会做什么" |

出现 `[alert]` 时基本可以判定不是账号问题，而是网卡驱动或 AP 侧问题。
脚本此时会每隔 60 → 120 → 300 → 600 秒尝试一次「断开 → 重连 Wi-Fi」；
如果这样仍恢复不了，先看 `netsh wlan show interfaces` 里的信号强度，
再考虑更新无线网卡驱动。脚本**不会**自动禁用 / 启用网卡，也不会重启 WLAN 服务。

排查时可以先跑只读模式，脚本只写日志、不改任何网络状态：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\portal.ps1 -ConfigPath .\config.ps1 -Once -NoRepair -DebugMode
```

## 常见问题

**Q：认证返回“认证操作非本机终端”**
有线经过路由器 NAT 时，`wlan_user_ip` 必须填服务器看到的 IP。
脚本已自动从 `a79.htm` 的 `v46ip` 读取；如果该页面取不到，会退回本机 IP，可能失败。

**Q：日志里 `result:0`，msg 是密码错误**
检查 `config.ps1` 里的学号、密码、`AccountSuffix`。
可以先用浏览器登录 `https://p.njupt.edu.cn/a79.htm` 验证账号密码。

**Q：日志里出现“认证出现异常”**
先运行 `-ProbeOnly`，比较本地 `AccountSuffix` 与服务器 `server suffix`。
脚本会优先使用服务器返回值；如果页面配置无法读取，再检查本地配置。
同一个配置类认证错误连续出现 3 次后，脚本会停止，避免触发 Portal 限制。

**Q：连上 WiFi 但流量还是走有线**
宿舍路由器有电但外网断了时，Windows 可能仍优先走有线。
可以把有线网卡 metric 调高，或临时禁用有线。

**Q：日志提示 802 端口连接失败**
先确认电脑仍连接 `NJUPT-CMCC` 等校园网，再运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\portal.ps1 -ProbeOnly
```

认证服务器地址或端口可能再次调整，应以浏览器登录包中的请求地址为准。

**Q：会不会违反学校规定**
自动登录等同于代替你本人操作登录页。请只用于自己的账号，并遵守学校网络管理规定。

**Q：密码安全吗**
密码只保存在本地 `config.ps1`，已在 `.gitignore` 中排除。
认证参数通过无 BOM 的临时配置文件交给 `curl`，不会出现在进程命令行中；
临时文件在请求结束后删除，日志也会隐藏账号和密码。

## 目录结构

```
NJUPT-net-KeepAlive/
├── portal.ps1            # 主逻辑：快照、链路修复、Portal 认证
├── config.example.ps1    # 配置模板（含全部可选键）
├── install.ps1           # 交互式安装 + 注册计划任务
├── install.bat           # 管理员一键安装
├── test-once.bat         # 双击执行一次测试
├── uninstall.bat         # 卸载计划任务
├── tests/
│   └── selftest.ps1      # 离线单元测试（不联网）
├── keepalive.log         # 运行日志（自动轮转，已 gitignore）
├── portal.cache.json     # Portal 页面配置缓存（已 gitignore）
├── README.md
├── LICENSE
└── .gitignore
```

## 免责声明

本项目仅供学习与个人自用。使用者应自行承担以下风险：

- 自动化登录可能被视为违反学校网络使用规定
- Portal 接口变更导致脚本失效
- 账号因频繁失败重试被临时锁定

作者不对因使用本项目产生的任何后果负责。

## License

MIT
