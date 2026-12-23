# 更新记录

## [1.4.3] - 2026-12-21

### 修复（12-21 11:07–11:34 断网 28 分钟未能自愈）

- `NoGateway` / `PortalDown` 持续 `StuckEscalateSeconds`（默认 60 秒，约 3 轮快照）仍不通时，
  新增升级动作 `Reconnect`：`netsh wlan disconnect` → 1.5 秒 → `netsh wlan connect`，
  再轮询 SSID 最多 20 秒。1.4.1 起这两个状态是空分支，12-21 11:07–11:25 整整 19 分钟没做任何动作。
- `NoIP` 在 `ipconfig /renew` 超时/失败后（fail ≥ 2）下一次直接升级为 `Reconnect`，
  不再被 600 秒 renew 冷却拖住（12-21 11:26:11 renew 超时后一直等到 11:34 才被手动恢复）。
- `Reconnect` 退避 60 → 120 → 300 → 600 秒（封顶 10 分钟），回到 Online 后重置；
  disconnect 后若 Windows 已自动重连则跳过 connect；不 disable/enable 网卡，不 `/release`。
- `Test-NlmOnline` 改用 CLSID `DCB00C01-570F-4A9B-8D69-199FDBA5723B` 创建 NetworkListManager：
  原 `New-Object -ComObject NetworkListManager` 因 ProgID 未注册必抛 80040154，
  导致从 12-14 起每轮都退化成 curl 探测并反复写 `NLM=offline`。
- `[alert]` 文案更新（不再写 "cannot repair"），并把 `PortalDown` 纳入告警状态。
- 新增纯函数 `Get-EscalationAction`（状态 + 失败次数 + 离线时长 → 动作），
  补 10 项离线单测（共 49 项）。

## [1.4.2] - 2026-12-14

### 修复（12-13 夜间到 12-14 早晨连续 12 小时无法联网）

- 进程把 `NetworkInterface` 对象缓存在 `$script:ResolvedIface`。该对象是创建时的快照，
  `GetIPProperties()` 一直返回启动那一刻的地址；DHCP 租约变化后脚本仍用旧 IP 作为
  `wlan_user_ip`，Portal 每次都返回「认证操作非本机终端」，日志里 77 次登录请求全部是同一个旧 IP。
  现在每轮重新调用 `GetAllNetworkInterfaces()`，只缓存接口名。
- 新增 `[net] WLAN address changed a -> b` 日志，地址变化可追溯。
- 「认证操作非本机终端」单独识别为 `WrongTerminal`，并立即用 Portal 页面 `v46ip` 重试一次。


## [1.4.1] - 2026-12-06

### 修复（1.4.0 首次实测暴露的问题）

- 探测不再使用 `www.msftconnecttest.com`：校园网为 NCSI 白名单放行该域名，未认证时同样返回 200，导致脚本误判"在线"后停止修复。改用普通 HTTPS 站点（百度 / 腾讯 / 阿里云）。
- 探测改用 `curl --noproxy "*" -m 4`：硬超时且不受系统代理影响，单轮探测从 24.4 秒降到 4 秒以内。
- `NoGateway` 不再触发 `ipconfig /renew`：校园网关常屏蔽 ICMP，误判会打断正常连接。
- 删除 `/release` 分支；`renew` 只在没有 IP（含 APIPA）时使用，且 10 分钟最多一次。
- 登录前要求连续两次探测失败，避免单次抖动导致重复登录（1.4.0 曾在已在线时重复登录）。
- 新增登录冷却（默认 600 秒）；连续 2 次 `kind=Ok` 但仍无外网时停止自动登录并写 `[alert]`。
- `netsh wlan connect` 增加 60 秒冷却。
- `NlmSuspectUntil` 真正生效：命中后 5 分钟内跳过 NLM，且只记一条日志。
- 登录成功后执行 `ipconfig /flushdns`，清掉认证前产生的 NXDOMAIN 负缓存。

### 新增

- `-NoRepair`：只观测、只写日志，不改任何网络状态。
- `[dns]`、`[dry]` 日志标签。
- 探测失败原因分类 `Dns / Timeout / Refused / Tls / Http / Other` 并写入日志。
- 单元测试扩展到 39 项。
## [1.4.0] - 2026-12-06

### 变更

- 主循环重写为"一次快照 → 一个动作"：探测合并、逐层短路，单轮最坏耗时从约 105 秒降到约 12 秒。
- 联网判定改用 Windows Network List Manager（零请求）；NLM 与实测不一致时自动降级并信任实测。
- 链路状态读取改用 .NET `NetworkInterface`，不再依赖 WMI/CIM。
- 无线状态改为解析 `netsh wlan show interfaces`（只依赖不翻译的 `SSID`/`BSSID` 键）。
- Portal 页面配置缓存 30 分钟；链路不通时不再抓取页面。
- 所有 `curl` 调用加 `--connect-timeout 3`，死链路 3 秒失败而不是 15 秒。
- `ipconfig /renew` 等外部命令改为带超时的进程调用，不会卡住主循环。
- 失败退避按状态分层（10/15/20/30/60/120 秒），不再一律封顶 5 分钟。
- 识别"目前不在上网时段"后直接睡到 06:00（含 0–60 秒抖动）。
- 登录后改为 2 秒 × 10 次轮询确认在线，取代固定等待 5 秒。
- 新增唤醒检测：睡眠/休眠恢复后立即重测，不再等退避。
- 日志改为标签化 + 状态变化才详细记录，并支持 2MB 轮转、保留 3 份。
- 有线/无线不再区分：只要系统有外网就视为在线。

### 新增

- `[alert]` 告警：链路持续 10 分钟不可用时明确写出"驱动/AP 侧问题，脚本无法自愈"。
- `[metric]` 统计行：记录每次断网的时长与原因。
- `tests/selftest.ps1`：31 项离线单元测试，覆盖状态解析、返回码分类、退避与时间窗解析。
- 配置项新增 11 个可选键（超时、轮询、缓存、日志），旧 `config.ps1` 无需修改即可运行。

### 修复

- 已关联但拿不到 IP 时永远不重连（旧版只看连接配置文件是否存在）。
- `netsh` 输出被丢弃，连不上时日志里没有任何原因。
- 登录成功但 5 秒内未放行会被误判为失败并退避（12 天内出现 11 次）。
- 夜间对 Portal 发送大量无效请求（13 天 606 次）。
- 每轮重复探测外网 2–3 次。
- 插了没有出口的网线时会一直死等有线，从不尝试无线。

## [1.3.0] - 2026-11-24

### 修复

- 从 Portal 的 `page/loadConfig` 读取权威账号后缀和登录方式。
- 自动读取 Portal 当前 `jsVersion`，并补齐新版认证请求所需字段。
- 使用无 BOM 临时配置向 curl 传递敏感参数，兼容 Windows PowerShell 5.1。
- 连续出现 3 次配置类认证错误后停止重试，避免触发 Portal 风控。
- 增加配置完整性检查、临时文件清理和 Portal 配置读取失败兜底。
- 单次测试失败时不再错误显示“稍后重试”。

### 新增

- 新增 `test-once.bat`，可双击执行一次认证测试并显示最近日志。
- 日志启动项记录脚本版本。

### 变更

- 安装时密码输入改为明文回显，符合个人使用场景。
- README 更新当前认证流程、调试入口和 GitHub Releases 升级说明。

## [1.1.0] - 2026-11-11

### 修复

- 将校园网 Portal 认证端口从已失效的 804 更新为 802。
- 按当前 Portal 接口更新认证参数，兼容 `jsVersion=4.1.3`。
- 记录 HTTP 状态码、curl 退出码和 Portal 返回内容，便于以后定位问题。

### 新增

- 增加单实例锁，避免多个保活进程同时登录、互相顶号。
- 增加 `-ProbeOnly` 只读连通性检测。
- 增加 `-ForceLogin` 单次登录调试模式。
- 安装时自动停用旧的 `NJUPT-Portal-KeepAlive` 任务。
- 登录失败后采用渐进退避，最长等待 5 分钟。

### 安全

- 登录参数通过标准输入传递给 curl，避免密码出现在进程命令行。
- 日志会隐藏账号和密码。

## [1.0.0] - 2026-11-02

### 新增

- 初始版本：断网检测、WiFi 切换、Portal 自动登录和后台计划任务。
