# 交接文档 · 两台 Windows 超高速文件传输工具（TransferAssistant）

> 存档日期：2026-12-29
> 适用对象：接手维护/使用该工具的同事
> 项目目录：`D:\Angus\GitHub\robocopy-deploy\robocopy_UI\`（2026-12-29 17:10 由 `D:\AI\WorkBuddySave\2026-12-28-10-05-11\robocopy-deploy\` 迁移至此，后续在此目录维护）
> 详细操作说明与故障速查见同目录 `README.md`，本文档偏「为什么这么做、现在到哪一步、还有哪些坑」。

---

## 1. 一句话现状

两台 Windows（2.5G 网口，网线直连或同一局域网）双向传文件，走 **SMB + robocopy**，零第三方依赖；
主入口 `Start-TransferAssistant.bat` 提供 TCP 助手风格的监听/连接界面，连通后弹出三栏窗口（本机文件浏览器 | 传输详情 | 对方文件浏览器），支持右键与拖拽传输、传输任务右键停止/继续/取消、进度与剩余大小显示、失败自动重试、断点续传、`/MT` 并发数可调、断网后窗口不关等待重连并续传、关闭/强杀后的自动连接清理。

- 代码状态：截至 2026-12-30 15:42 的最新版 `TransferAssistant.ps1`（3241 行）已包含 `README.md` 变更记录（至第十三次）的全部修复与需求。
- 验证状态：语法检查 + `-SmokeTest` + 单机隔离夹具测试均通过；**真实双机（两台管理员会话）的完整流程、真实拔网线/断网续传、真实强杀守护清理、第十一次修复的双机实景、第十二/十三次的真实大目录进度与并发效果均尚未验收**（见第 8 节）。

---

## 2. 交付物清单

| 文件 | 行数 | 角色 | 备注 |
|---|---:|---|---|
| `Start-TransferAssistant.bat` | 2 | **主入口**（两端双击） | 调 `TransferAssistant.ps1`，脚本内非管理员会自动 UAC 提权重启 |
| `TransferAssistant.ps1` | 3241 | 主程序（全部核心逻辑） | PowerShell 5.1 + WinForms，UTF-8 with BOM |
| `README.md` | 280 | 使用说明 + 故障速查 + 十三次变更记录 | 面向现场排查 |
| `HANDOVER.md` | — | 本文档（交接存档） | 面向接手人 |
| `Start-RobocopyGUI.bat` / `RobocopyGUI.ps1` | 2 / 605 | 旧版图形界面（备用） | 单机填源/目标跑 robocopy + 一键配共享 |
| `01-Setup-Receiver.ps1` | 166 | 命令行版接收端部署 | 独立默认值仍是 `D:\TransferIn`（见第 7 节差异） |
| `02-Set-StaticIP.ps1` | 73 | 网线直连设静态 IP / `-Reset` 恢复 DHCP | 主程序内已有等价的「网络设置」对话框 |
| `03-Transfer.ps1` | 142 | 命令行版 robocopy 封装 | `/MT:32 /R:5 /W:3` + 日志 + 退出码翻译 + 可选 `/Z /J /MIR` |
| `04-Benchmark.ps1` | 94 | Copy-Item vs robocopy 对比测试 | 需约 2 倍源体积临时空间 |
| `05-Connect-Share.ps1` | 86 | 命令行版存凭据（cmdkey + net use + 读写验证） | `-Clear` 清除 |

> 所有 `.ps1` 均为 UTF-8 with BOM（PS 5.1 读中文不乱码）；运行方式统一为
> `powershell -ExecutionPolicy Bypass -File .\xxx.ps1`。

---

## 3. 默认参数（代码里的真值）

| 项 | 默认值 | 位置 |
|---|---|---|
| 共享目录 | `D:\`（整盘共享） | `$script:SharePath`、主窗口输入框 |
| 共享名 | `TransferIn` | `$script:ShareName`（网络路径 `\\IP\TransferIn` 的入口名，不是文件夹名） |
| 传输账号 / 密码 | `admin` / `1` | `$script:SmbUser` / `$script:SmbPwd`，界面可改；**仅建议可信局域网/网线直连** |
| 端口 | `445` | `$script:Port` |
| 断点续传 `/Z` | 默认不勾 | 勾选后目录任务不再加 `/MT`（`/Z` 与 `/MT` 组合未实测） |
| 失败自动重试 | `3` 次（0 可关） | 间隔 2s → 4s → 8s，每次重试前重新解析对端 IP |
| robocopy 参数 | `/R:3 /W:2 /NP /NDL /NJH /NJS /LOG:<时间戳>.log` | 目录加 `/E` + `/MT:16`；单文件未勾 `/Z` 加 `/J`；重试中的单文件自动加 `/Z` |
| 对端名称 | 界面保留设备名，底层一律用 IP | 解析顺序：`GetHostAddresses` → `Resolve-DnsName` → ping 兜底 |

---

## 4. 两端使用流程（现场只需记这些）

1. **两台都双击** `Start-TransferAssistant.bat`（自动弹 UAC）。
2. **接收端**：填共享目录（默认 `D:\`）、共享名、账号、密码 → 「开始监听」。
   - 自动完成：建目录 → 建/同步本地账号 → 建共享（只授权 `计算机名\admin`）→ NTFS 授权 → `netsh` 放行 TCP 445。
   - 整盘根不做 Defender 排除（避免整盘失防），NTFS 只加根目录不继承授权。
3. **发送端**：在「连接对方」填 **对方设备名或 IP**、端口 445、账号、密码 → 「连接」。
   - 先测 TCP 445 → `cmdkey` + `net use` 验证 → 读写探针 → 成功后本机也自动部署对称共享并写握手文件。
4. 对端发现握手后自动回连并弹出它那一侧的三栏窗口。
5. **三栏窗口操作**：
   - 左侧（本机）选中 → 拖到中间 = 推送到**右侧窗格当前目录**；右键「▶ 传输到对方当前目录」等效。
   - 右侧（对方）选中 → 拖到中间 = 拉取到**左侧窗格当前目录**；右键「◀ 拉取到本地当前目录」等效。
   - 中间列表列：文件名 / 方向 / 速率 / 进度·剩余 / 状态；中间顶部有「并发」下拉（目录 `/MT`，默认 4）和「断点续传(/Z)」勾选。
   - 中间传输区右键任务：停止（保留任务可继续）、继续传输、取消并从列表移除记录；已结束任务只有「从列表移除记录」。
6. **关闭**：直接关窗口即可，会自动清理共享入口、SMB 映射、凭据并通知对端关窗。

---

## 5. 架构与核心流程（接手必读）

### 5.1 分层

```
Start-TransferAssistant.bat
  └─ TransferAssistant.ps1
       ├─ C# 内嵌：TAProbe（线程池：TCP 445 探活、SMB 大小/心跳探测、后台重建 SMB 连接）  ← 避免 UI 线程同步访问 SMB
       ├─ C# 内嵌：TAComboFilter / TAComboHit（下拉历史 × 删除）
       ├─ UI 层（WinForms）：New-MainForm / Open-PeerWindow / Show-NetworkDialog / New-BrowserPane
       ├─ 业务层（全部脚本级函数，显式传上下文 $W / $script:Main / $Pane）
       └─ 内核：SMB 共享 + robocopy.exe 子进程
```

**UI 架构铁律**：PowerShell 事件脚本块只按脚本作用域解析变量，看不到定义它的函数局部变量。
所以所有事件 handler 只做 `param($s,$e) 函数 $s.Tag` 转发，上下文统一挂在控件 `.Tag`
（`$script:Main`、`$W`、`$Pane`、`$script:NetDlg`）。**新增界面功能也必须这么写**，否则必现空引用。

### 5.2 关键函数地图（`TransferAssistant.ps1`）

| 区块 | 函数 | 职责 |
|---|---|---|
| 状态 | L224-260 | `$script:*` 全局状态（默认值、窗口表、会话/历史路径） |
| 历史 | `Initialize-History` / `Add-History` / `Remove-HistoryItem` / `New-HistoryCombo` | 5 个下拉框历史，存 `history.json`，每类≤20 条，右侧 `×` 删除 |
| 网络 | `Get-LocalIPv4` / `Get-LocalIPv4Info`(L591) / `Test-IpInSubnet`(L616) / `Get-RouteText`(L635) / `Resolve-HostToIp`(L659) / `Test-TcpPort` | 有线 IP 优先；解析合并当前/历史 IP、DNS、LLMNR/mDNS 候选，按「本机有线同网段且 445 可达 5 > 其他同网段可达 4 > 仅可达 2 > 有线不可达 1」打分，同分保持当前 IP；`Get-RouteText` 把对端 IP 翻成「本机 有线 以太网 x / WiFi WLAN x」用于日志 |
| 部署 | `Initialize-Share`(L733) / `Remove-ShareDeploy` | 建目录、账号、共享、NTFS、防火墙、Defender；每步实时日志+耗时 |
| 连接 | `Connect-Share`(L860) | 清旧连接/凭据 → `cmdkey` → `net use` → 读写探针；内部临时 `EAP=Continue` |
| 握手 | `Write-Handshake` / `Get-MyHandshake` / `Invoke-WatchTick` | 写 `_peer\<host>.json`；监听端 1.2s 轮询发现后回连弹窗；失败 15s 冷却；处理完删文件记签名 |
| 探活 | `Test-PeerAlive`(L1063) + `TAProbe.ProbeTcp` / `TryReadTcp` | 后台 TCP 445 探活（1.2s 超时），连续 10s 无成功探测才判离线；不再依赖 SMB 心跳文件 |
| 会话 | `Save-Session` / `Disconnect-Peer` / `Send-Bye` / `Invoke-StaleSessionCleanup` / `Start-Watchdog` | 退出清理、bye、强杀兜底、启动残留清理 |
| 浏览器 | `New-BrowserPane`(L1341) / `Invoke-Pane*` | 自绘资源管理器（TreeView+ListView+地址栏+返回/上级/刷新） |
| 传输 | `Get-PeerRoot`(L1473) / `Start-JobProc`(L1535) / `Add-TransferJob`(L1620) / `Invoke-SendPaths` / `Invoke-PullPaths` / `Invoke-WinTick`(L1907) | 队列、IP 重解析（带 `KnownIps`/`PreferIp`，换 IP 时写路径日志并提示运行中任务仍走旧地址）、robocopy 启动（目录 `/MT:N` 取「并发」下拉默认 4；开始日志带实际路径与本机网卡）、状态机、速率/进度采样（读本机 robocopy 进程 IO 计数）、重试/断线重连；后台重连 `TAProbe.ConnectShare` |
| 任务操作 | `Invoke-WinStopJob`(L1841) / `Invoke-WinResumeJob`(L1872) / `Invoke-WinCancelJob`(L1888) / `Invoke-JobListMouseDown`(L1814) / `Invoke-JobMenuOpening`(L1826) | 传输区右键菜单：停止（保留行可继续）、继续（单文件 `ResumeZ`→`/Z`）、取消（结束并移除行） |
| IO 采样 | `TAProbe.ReadIo`（C# L183） | `OpenProcess` + `GetProcessIoCounters` 读本机 robocopy 的 `ReadTransferCount`（本轮累计读字节），微秒级、不碰 SMB；`Invoke-WinTick` 每 400ms 采样一次 |
| 进度格式 | `Format-ProgressText`(L1194) | `%` + 剩余大小；大小未知返回 `-` |
| 拖拽 | `Invoke-BrowserItemDrag` / `Invoke-MidDragEnter` / `Invoke-MidDragDrop` / `Invoke-DropTransfer` | DataObject 格式 `'TransferAssistantItems'`（JSON `{side,paths}`） |
| 三栏窗 | `Open-PeerWindow`(L2191) / `Invoke-WinClosed` / `Close-PeerByHost` | 窗口构造与关闭清理；peer 带 `KnownIps` 记录用过的 IP |
| 主窗口 | `Invoke-MainListenClickCore` / `Invoke-MainConnectClickCore` / `Invoke-MainClosing` / `New-MainForm` | 监听/连接/关闭，按钮 Busy 防重入；连接日志的「名称解析」带 `Get-RouteText` |
| 网络页 | `Show-NetworkDialog`(L2524) / `Invoke-NetApply` | 静态 IP / DHCP 设置 |
| 自检 | 末尾 `-SmokeTest` / `-UiTest` | 截图、样例传输、拖拽载荷、事件链路 |

### 5.3 传输任务状态机（`Invoke-WinTick`，400ms 定时器）

- 状态：`等待` → `传输中` → `完成 / 完成(无变化) / 失败(退出码 N) / 等待重试 / 已停止 / 启动失败`；`已停止` 可右键继续回 `等待`，取消则直接从列表移除。
- 失败判定：robocopy 退出码 `≥8` 为失败，`<8` 成功（0=无变化，1=已复制，2/3=目标有额外文件）。
- 普通失败：`Retry++`，等待 2s/4s/8s 后重排，显示 `重试 n/m`；次数用尽标红失败。
- 网络断开（后台 TCP 445 探活连续 10 秒失败）：
  - 窗口**不关闭**，标题变「连接中断，等待网络恢复…」；正在传的标 `网络中断`，排队的标 `等待重连`。
  - 断线期间新任务不启动；断线失败走 `NetRetry`，**无次数上限**。
  - 断线超过 45 秒 robocopy 仍不退出 → 结束该进程（`KilledForOffline`，按退出码 16 处理）。
  - 探活恢复（一次成功 TCP 445）→ 先在日志记「已重新连上」，后台线程 `TAProbe.ConnectShare`（`WNetAddConnection2W`）重建 SMB 会话（不占 UI 线程）→ 等待重试任务延后 2 秒启动；文件任务自动加 `/Z`；界面行状态复位。
  - 只有收到对方 **bye**（对方主动关窗/退出）才关窗断开。
- 速率/进度：`Invoke-WinTick` 每 400ms 读一次本机 robocopy 进程的 IO 计数（`TAProbe.ReadIo` → `ReadTransferCount`，本机 API 不碰 SMB），相邻两次采样的读字节增量 ÷ 时间 = 实时速率；`DoneBytes = BaseDoneBytes + 本轮读字节` → `Format-ProgressText` 显示 `% · 剩 X`。单文件与目录（含 `/MT` 多线程）同一套逻辑；首采样用「读字节 ÷ 启动至今」给初始速率，小文件 0.4~0.8 秒即刷新。停止/重试时 `Start-JobProc` 以之前的 `DoneBytes` 作为新 `BaseDoneBytes`（本轮读计数从 0 起算，续传进度不倒退）；`Invoke-WinStopJob` 结束进程前先读一次 IO 把进度更新到停止瞬间。完成时主日志写「用时 X 秒，平均 Y MB/s（日志路径）」，平均按本轮传输量算；成功时进度置 `100%`。任务行 5 列：文件名 / 方向 / 速率 / 进度·剩余 / 状态。
- 为什么不用远端大小：Windows SMB 客户端默认 `DirectoryCacheLifetime=10`、`FileInfoCacheLifetime=10` 秒（本机 `Get-SmbClientConfiguration` 实测），通过 `\\对端\...` 每秒读文件/目录大小拿到的是最多 10 秒前的缓存值，小文件传完前不刷新、大文件像卡住；目录递归枚举还抢带宽。本机进程 IO 计数实时且零 SMB 开销。
- 手动操作：传输区右键任务 → `停止（暂停，可继续）`（kill robocopy、置 `已停止`、保留行）/ `继续传输`（回 `等待`，单文件 `ResumeZ=True` 下次 `/Z` 续传，目录 `/E` 跳过同名已完成文件）/ `取消传输并从列表移除`（kill + 从 Jobs 和列表移除）；已结束任务右键只有「从列表移除记录」。停止/取消后调度器自动继续下一个等待任务。
- **UI 线程铁律**：`Invoke-WinTick` / `Start-JobProc` / 定时器回调里禁止任何同步网络调用（`Directory.Exists`、`Get-ChildItem` UNC、`Connect-Share`、`net use`、DNS 解析）。所有探测/重连走 `TAProbe` 线程池；恢复逻辑只读缓存快照。

### 5.4 握手与心跳文件（都在对方共享根的 `_peer\` 下）

| 文件 | 写入方 | 频率/时机 | 读取方 | 超时/处理 |
|---|---|---|---|---|
| `<host>.json` | 连接成功方 | 连接/重连时 | 监听端 `Invoke-WatchTick`(1.2s) | 发现即回连弹窗，处理完删除并记签名；失败 15s 冷却 |
| `hb-<host>.json` | 每台运行中的程序 | 2.5s | 仅供排查/兼容 | **不再用于在线判定**（旧版读它超 20s 误判断网；现探活走 TCP 445） |
| `bye-<host>.json` | 关窗/退出方（含守护进程） | 关闭时 | 对端 `Invoke-WatchTick` | 收到即关对应窗口并断连清凭据 |

> 在线/离线只由后台 TCP 445 探活决定，不依赖两台机器时间同步。

### 5.5 退出清理矩阵

| 场景 | 行为 |
|---|---|
| 正常关主窗口 | 停计时器 → 关所有三栏窗口（结束 robocopy）→ 对每个对端 `net use /delete` + `cmdkey /delete` → 删本机 `_peer` 文件 → 删共享入口 `TransferIn`（本地账号保留）→ 写 bye 通知对端 → 删 `session.json` |
| 只关某个三栏窗口 | 等同结束与那一台的连接：通知对端关窗、断 SMB、清凭据；主窗口监听不受影响 |
| 被强杀/崩溃 | 隐藏守护进程检测主进程消失 → 按 `session.json` 兜底清理并给对方写 bye；对端收到 bye 关窗断连；若整棵进程树被杀，对端收不到 bye（TCP 探活仍通，窗口保持，可手动关闭），被杀那台下次启动时 `Invoke-StaleSessionCleanup` 按残留 `session.json` 清残留 |

### 5.6 存储位置

| 路径 | 内容 |
|---|---|
| `%APPDATA%\TransferAssistant\history.json` | 名称/IP、账号、密码历史（各≤20，最新在前） |
| `%APPDATA%\TransferAssistant\session.json` | 当前会话（共享/连接/凭据/对端），用于强杀恢复与残留清理 |
| `%TEMP%\TransferAssistant\logs\assistant.log` | 主日志 |
| `%TEMP%\TransferAssistant\logs\robocopy_<时间戳>.log` | 每次 robocopy 任务的完整日志 |

---

## 6. 对系统做的改动 & 回滚

**改动清单（监听端/连接成功自动部署时）：**

1. 本地账号 `admin`（密码为界面填的值 `1`，永不过期）——⚠️ 若本机原本已有 `admin` 账号，**密码会被同步覆盖**，日志会打 `[警告]`。
2. SMB 共享 `TransferIn` → `D:\`，FullAccess 只授给 `计算机名\admin`。
3. NTFS：非整盘根 `icacls <路径> /grant admin:(OI)(CI)F /T`；整盘根只在根 ACL 无该账号时加不继承的 `(F)`（避免整盘权限传播卡 40s+）。
4. 防火墙规则 `Robocopy-SMB445-Inbound`：入站 TCP 445，`profile=any`。
5. Defender 排除：仅非整盘根路径添加；整盘根跳过。
6. 连接端：`cmdkey` 存凭据 + `net use` 映射；程序内有隐藏守护 PowerShell 进程。

**回滚命令（管理员 PowerShell）：**

```powershell
Remove-SmbShare -Name TransferIn -Confirm:$false
Remove-LocalUser -Name admin            # 仅当 admin 是本方案新建时；原本就有则不要删
Remove-NetFirewallRule -DisplayName 'Robocopy-SMB445-Inbound'
Remove-MpPreference -ExclusionPath '<之前单独排除的路径>'   # 整盘共享不会加过
powershell -ExecutionPolicy Bypass -File .\05-Connect-Share.ps1 -Server <对方IP> -Clear
powershell -ExecutionPolicy Bypass -File .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -Reset
```

**安全边界**：整盘共享 = 把 `D:\` 开放给用该账号登录的对方；默认密码 `1` 很弱，只在网线直连/可信局域网用，建议改界面密码或 `-SmbPassword`。程序不碰 `C$`/`D$`/`ADMIN$` 等管理共享。

---

## 7. 关键设计决策与踩坑记录（别再踩）

| # | 问题/决策 | 结论 |
|---|---|---|
| 1 | 为什么不用来宾/Everyone 共享 | Win10/11 默认 `EnableInsecureGuestLogons=False`，来宾必失败；改用本地专用账号 + `cmdkey/net use` |
| 2 | PowerShell 事件 handler 引用局部变量全为 `$null` | 事件只转发到脚本级函数，上下文放 `.Tag`；UI 层已整体按此重写 |
| 3 | `net use /delete` 报「找不到网络连接」把连接搞挂 | 全局 `EAP=Stop` 下原生命令 stderr 重定向会抛终止异常；`Connect-Share` 局部 `EAP=Continue` + `$LASTEXITCODE` 判断 |
| 4 | 连接后卡 42 秒、界面假死 | `icacls D:\ /grant admin:(OI)(CI)F` 触发整盘继承传播；改根 ACL 检查 + 不继承授权；防火墙改 `netsh`；每步实时日志 + DoEvents + Busy 防重入 |
| 5 | 传输中 UI 多次卡死 | 定时器在 UI 线程同步做 SMB 查询；所有 SMB 探测移入 `TAProbe` 线程池，UI 只读缓存 |
| 6 | 拖文件夹只传目录不传文件 | robocopy 第 3 个位置参数是**文件筛选器**不是文件夹；目录任务改为「源=父目录\文件夹名，目标=目标目录\文件夹名」，不传第 3 参数 |
| 7 | 断网导致传输窗口直接退出 | 心跳超时不再关窗，进入断线重连；网络失败不耗重试次数；恢复自动重连续传；仅 bye 才关窗 |
| 8 | `/Z` 与 `/MT` 能否并用 | 未实测，保守不并用；勾 `/Z` 时目录任务去掉 `/MT`。`/Z` 本身明显降速 |
| 9 | `SplitContainer` 导致进程静默退出 | 弃用，改固定 TreeView(170) + ListView(Fill) 与 TableLayoutPanel(30/40/30) |
| 10 | `ColumnStyles.Add` 返回值污染函数返回值 | 所有 `.Add()` 必须 `[void]` 或 `| Out-Null`，否则调用方拿不到窗口对象 |
| 11 | 监听端刷屏「握手轮询异常」 | 加了 15s 回连冷却 + 已处理握手签名 + 处理完删握手文件（关窗后不被旧握手反复弹窗） |
| 12 | 同名共享指向旧目录 | 自动按当前设置重建共享（如旧 `D:\TransferIn` → 新 `D:\`） |
| 13 | 双网卡选错 IP | 有线优先；解析多 IP 时优先同网段且 445 可达 |
| 14 | 单文件大文件性能 | 未勾 `/Z` 时加 `/J`（未缓冲 I/O） |
| 15 | 双机同时误报「连接中断」，速率还在变，随后界面假死 | 旧版靠 SMB 心跳文件探活（SMB 被 robocopy 打满时读取超 20s 误判断网），恢复分支又在 UI 线程同步 `Connect-Share` 冻住界面；现改为后台 TCP 445 探活（连续 10s 失败才离线）+ 后台 `WNetAddConnection2` 重连 + 移除 `Start-JobProc` 同步可达性检查 + 目录任务不做实时递归大小探测 |
| 16 | 目录速率「从上千掉到几十」看起来像持续降速 | 旧版目录速率列是累计均值 `总大小÷已用时间`，起点必然虚高、随时间衰减；第十二次曾改为每 5 秒查远端目标目录字节，但受 SMB 元数据缓存（10s）影响几乎不刷新；第十三次改为读本机 robocopy 进程 IO 计数（每 400ms），并新增进度/剩余列；`/MT` 从固定 16 改为下拉（默认 4），大量大文件时可降为 1/2 |
| 17 | 速率列不刷新：小文件传完才跳一下、大文件像卡住 | 通过 SMB 轮询远端 `FileInfo.Length`/目录枚举受 Windows SMB 客户端元数据缓存（`DirectoryCacheLifetime`/`FileInfoCacheLifetime` 默认 10s）影响，读到的是旧值；现改读本机 robocopy 子进程 `GetProcessIoCounters` 的 `ReadTransferCount`（`ProbeSize` 仅用于任务开始时统计总大小），`Invoke-WinTick` 每 400ms 采样一次 |

**已知不一致（待确认是否修）**：独立脚本 `01-Setup-Receiver.ps1` 默认 `-SharePath 'D:\TransferIn'`，而主程序界面默认 `D:\`（整盘）。两条入口各自独立，主入口不受影响；若只用 01 部署会得到文件夹共享而非整盘共享。

---

## 8. 验证状态（哪些能确定、哪些不能）

**已验证（单机，非管理员/管理员混合）：**
- 语法检查通过；`-SmokeTest` 返回 rc=0（主窗口/三栏窗口/网络页截屏、256KB 样例传输、拖拽载荷 `DROP_JOBS=1->2`）。
- 第十次修复的隔离测试（2026-12-29 17:2x）：
  - `TAProbe.ProbeTcp`：调用 4ms 返回不阻塞；本机 445 探活 true；关闭端口/不可达 IP 在超时后返回 false；`ClearPrefix` 清缓存生效。
  - `TAProbe.ConnectShare`：调用 2ms 返回不阻塞；后台对不存在的共享返回 `WNetAddConnection2 返回 1272`（来宾被拒）并在约 6s 内结束，不冻结调用线程。
  - `Test-PeerAlive`：在线 true 并刷新 `LastNetOk`；不可达 10s 宽限内 true、过期后 false；切回可达 IP 后 1.5s 内恢复 true。
  - `Invoke-WinTick` 临时夹具：离线时排队任务不启动且行显「等待重连」；离线 >45s 结束卡住的进程（`KilledForOffline=True`）；恢复后 `Offline=False`、行状态复位为「传输中/等待」、待重试任务 2 秒后重启。
- 第十一次修复的隔离测试与现场实测（2026-12-29 18:2x）：
  - 现场实测（ROG_001，运行中的旧版 GUI 与 robocopy PID 28152）：4 个 5 秒窗口内 robocopy 写入 4.70/4.59/3.75/3.15 MB/s，对应 WLAN 发送 4.84/4.69/3.88/3.32 MB/s，以太网发送始终 0.00 MB/s；向 `\\192.168.10.1\TransferIn` 写 8MB 的对照里以太网发送 0MB、WLAN 发送 10.1MB（已有 WiFi SMB 会话时，写直连 IP 的 UNC 仍走 WLAN）。
  - `Test-IpInSubnet`：/24、/25 正反例通过；`Get-RouteText`：`192.168.10.1` →「本机 有线 以太网 1 Gbps」、`192.168.51.106` →「本机 WiFi WLAN …」、`8.8.8.8` 原样返回。
  - `Resolve-HostToIp`：默认解析到 10.1（尽管 `nslookup OMEN-FLY` 经路由器 DNS 返回 51.106）；传入 `PreferIp=51.106` 仍选 10.1（0.1~0.4s）。`Get-PeerRoot`：`peer.Ip=51.106` 时切到 10.1，日志包含路径说明与「正在传输的 xxx 仍经旧地址 … 传输」提示；第二次调用保持 10.1 不跳。
- 第十二次修复的隔离夹具测试（2026-12-29 19:0x，本地目录充当对端）：
  - 语法 OK、`-SmokeTest` rc=0（5 列 + 「并发 4」下拉 + 底部右键提示截图正常；`DROP_JOBS=1->2`）。
  - `Format-ProgressText`：0/50%/超总量/null 总大小分别输出 `0% · 剩 …`、`50% · 剩 …`、`100%`、`-`。
  - 任务右键：等待任务菜单 `stop=True resume=False cancel=True`；停止后 `已停止`；已停止时菜单 `stop=False resume=True`；继续后回 `等待`。取消已结束任务：`Jobs` 与 `ListView` 行同步减少 1。
  - 目录任务命令行：`并发=8` 时抓取运行中的 robocopy 命令行含 `/MT:8`；`并发=1` 的日志/命令行无 `/MT`（注：`/NJH` 时日志里没有选项行，命令行是用进程命令行核对的）。
  - 停止运行中的任务：状态保持 `已停止`、`Proc=None`，之后再跑 Tick 不会被当作失败重试。
  - 模拟目录任务（假 robocopy 进程 + 每 0.5s 往目标目录写 2MB）：首 5 秒速率 `-`、进度 `0% · 剩 100.0 MB`；第 5 秒后速率 `3.9 MB/s`、进度 `20% · 剩 80.0 MB`；真实本地 2GB 目录复制完成后进度 `100%`。
- 第十三次修复的隔离测试（2026-12-30 15:3x，本地目录充当对端）：
  - 语法 OK、`-SmokeTest` rc=0（`DROP_JOBS=1->2`）。
  - 根因佐证：`Get-SmbClientConfiguration` 本机 `DirectoryCacheLifetime=10`、`FileInfoCacheLifetime=10`、`FileNotFoundCacheLifetime=5`。
  - `ReadIo` 对 `/MT:4` robocopy（4x512MB 本地复制）随进度增长：`read=705MB → 1517MB → 2048MB`（完成），`ok=True`。
  - 单文件任务 Tick 夹具（慢速 robocopy `/J /IPG:50`，100MB）：每 0.4s 行刷新，速率 `32.5 → 15.4 → 16.8 → 17.4 → 14.7 … MB/s`，进度 `14% → 22% → 28% → … → 54%`；停止后 `DoneBytes=56,625,806（54% · 剩 46.0 MB）`；继续后 `BaseDoneBytes=56,625,806`、进度从 54% 接续，完成后状态 `完成`、进度 `100%`、平均 109.1 MB/s（按本轮剩余字节算）。
  - 目录任务 Tick 夹具（`/MT:4`，4x1GB 本地复制）：进度 `22% → 46% → 74% → 86% → 97% → 100%`，实时速率随 IO 计数刷新（本地 844~3109 MB/s 区间），完成状态正常。
  - 说明：该夹具用 `Start-Process robocopy /E /MT:4 /IPG:50` 时发现 robocopy 立即退出（`/MT` 与 `/IPG` 不能同时用，读计数 0），因此目录测试改用不带 `/IPG` 的 4x1GB 校验，与产品代码无关。
- 更早的隔离测试（仍有效）：历史下拉 `×` 删除与落盘、会话保存与残留清理、守护脚本语法、目录复制对照（旧写法 files=0，新写法 files=2）、`/Z` 同步、清空队列、右键推/拉。
- `ROG_001` 上实测过：`net use \\192.168.10.1\TransferIn /user:OMEN-FLY\admin 1` 成功、445 通、`Connect-Share` 重连 Ok。

**未在真机双机验收（不能确定）：**
- 第十次修复后的真实双机大文件/大目录传输（TCP 探活不再误报、界面不再假死）。
- `TAProbe.ConnectShare`（`WNetAddConnection2W`）在真实断网恢复后对 `\\OMEN-FLY\TransferIn` 用 `OMEN-FLY\admin` 重连是否成功（只在本机对不存在共享验证了调用链路与错误返回）。
- 真实拔网线/断网 45s 以上后恢复的续传效果、`/Z` 字节级续传。
- 真实强杀进程后守护进程与 bye 的清理。
- 真实鼠标拖拽（仅测了载荷转发，未测真实 OLE 拖放）。
- 整盘根跳过授权后的实际耗时（单机逻辑已测，双机未计）。
- 第十一次修复后的双机实景：两台换新版并重启后，确认每个任务开始日志显示「经 192.168.10.1（本机 有线 以太网 1 Gbps）」且速度恢复 100 MB/s 量级。
- **第十三/十二次修复的真实双机效果未验收**：改为读本机 robocopy IO 计数后，真实 SMB 传输时单文件/目录的速率与进度刷新、右键停止/继续的进度衔接是否正常；「并发=1/2/4」对 Halcon24.11 这类 11 GiB 多文件目录的实际速度差异；**接收端（OMEN-FLY）磁盘类型与写入瓶颈仍未确认**（远程 WMI 查询被安全策略拦截；本机源盘 ROG_001 为 NVMe，实测读 2.3 GB/s，不是源端瓶颈）。
- **第十一次事件（17:43-17:48 速度从 111 MB/s 掉到 3~5 MB/s）已定位的部分**：17:44:41 设备名解析切到 WiFi IP 后，SMB 流量被 WiFi 会话接管（实测数据见上），17:47:50「切回 10.1」只重建了连接/刷新面板，运行中的 robocopy 与后续对 `\\192.168.10.1` 的访问仍走 WLAN。**不能确定的部分**：17:43:53 的「汇川更新库文件」（14 个文件 98.6MB，25.2s，3.9 MB/s）与 17:44:18 的「工业通讯测试」（90 个文件 32.1MB，11.8s，2.8 MB/s）变慢早于 17:44:41 的 WiFi 切换；当时是否已有其它途径建立的 WiFi SMB 会话、或直连链路短暂抖动/接收端繁忙，System / NetworkProfile / SmbClient 事件日志均无记录，无法确认。另外，本次测到的「直连写入也慢」其实是测试本身被 WiFi 会话接管，不能作为「接收端磁盘/直连链路变慢」的证据。

---

## 9. 后续待办 / 接手建议

1. **双机验收**：两台同时用 `D:\Angus\GitHub\robocopy-deploy\robocopy_UI\TransferAssistant.ps1` 覆盖旧文件并重启（旧版会出各类已修 bug），跑一遍完整流程 + 大目录传输 + 断网续传 + 强杀清理，**重点复测第十三次的速率/进度刷新（小文件应 0.4~0.8 秒内出现数字、大文件持续变化）与停止/继续**，把实测结果补进 README「变更记录」。
2. **速度定位**：先看任务开始日志的「经 x.x.x.x（本机 有线/ WiFi）」确认走的网线；本次事件已确认「WiFi 会话复用」是切回直连后仍慢的原因，但 17:43:53 的初始变慢仍未确认（见第 8 节）。
3. **切回直连的限制**：当前代码只能保证「优先有线、不乱切」；若直连真的断了而临时走了 WiFi，恢复后 SMB 客户端可能继续复用 WiFi 会话，彻底切回需要停任务并关闭程序（断开句柄）再重启，程序内没有强制关闭内核 SMB 会话的接口。
4. **若 01 脚本还会被单独使用**：统一它的默认 `-SharePath` 与主程序一致（`D:\` 或改回文件夹共享），目前不一致。
5. **测试入口**：改代码后先跑
   `powershell -ExecutionPolicy Bypass -File .\TransferAssistant.ps1 -SmokeTest`
   （会生成本目录 `_g_preview_*.png` 和 `%TEMP%\TransferAssistant` 下样例，验证完可删）。
6. 现场排查先看 `README.md` 的「故障速查」表（已覆盖全部已修问题与处理方式）。

---

## 10. 变更历史索引（详情见 `README.md`「变更记录」）

> 编号沿用 `README.md` 的写法（最新在最上）；细节、验证方式以 README 为准。

| 次序 | 日期 | 要点 |
|---|---|---|
| 第十三次 | 2026-12-30 15:42 | **修速率/进度不刷新**：不再通过 SMB 查远端文件/目录大小（客户端元数据缓存默认 10s，读到旧值），改为 `TAProbe.ReadIo` 读本机 robocopy `ReadTransferCount`，每 400ms 采样；停止/继续用 `BaseDoneBytes` 续接进度，完成平均按本轮字节算 |
| 第十二次 | 2026-12-29 19:0x | **`/MT` 可调（默认 4）+ 真实速率采样 + 进度/剩余列 + 任务右键停止/继续/取消**；目录每 5s 采样目标目录字节，单文件每秒探测；旧版目录速率是累计均值导致「1000→38」假象 |
| 第十一次 | 2026-12-29 18:35 | **修「切到 WiFi、切回直连仍慢」**：解析合并当前/历史 IP + DNS + 专用 LLMNR/mDNS，按「有线同网段可达」优先打分并保持当前 IP；连接/切换/任务开始日志带「本机 有线/ WiFi + 网卡 + 速率」；实测发现 Windows SMB 会话复用导致写直连 IP 的 UNC 仍走 WLAN |
| 第十次 | 2026-12-29 17:20 | **修双机同时误判断网 + 界面假死**：后台 TCP 445 探活（连续 10s 才离线）、后台 `WNetAddConnection2` 重连、移除 `Start-JobProc` 同步网络检查、目录不做实时递归大小探测、恢复后行状态复位 |
| 第九次 | 2026-12-29 12:40 | **断网不关窗**：改断线重连状态机、网络失败不计重试上限、45s 杀卡死 robocopy、恢复续传、文件重试自动 `/Z` |
| 第八次 | 2026-12-29 12:35 | 修「拖文件夹只传目录不传文件」：robocopy 第 3 参数是文件筛选器，改目录任务的源/目标写法 |
| 第七次 | 2026-12-29 11:40 | 修「传输中界面卡死多次」：新增 `TAProbe` 线程池，SMB 探测全部后台化；单文件加 `/J`；完成日志记「用时/平均 MB/s」 |
| 第六次 | 2026-12-29 11:30 | 修「部署卡 42 秒假死」（根 ACL 跳过 + 不继承授权 + netsh）；退出/强杀清理（session/守护/心跳/bye/残留清理） |
| 第五次 | 2026-12-29 11:0x | 5 个下拉历史框 + `×` 删除；默认改整盘 `D:\`；分组说明；拖拽传输 |
| 第四次 | 2026-12-29 10:42 | 握手回连 15s 冷却 + 已处理签名 + 删握手文件防重复弹窗 |
| 第三次 | 2026-12-29 10:35 | 修 `Connect-Share` 在 `EAP=Stop` 下 `net use /delete` 误抛异常导致「找不到网络连接」 |
| 第二次 | 2026-12-29 10:25 | 有线 IP 优先、多 IP 逐个打印填法、解析多 IP 时的选择策略 |
| （无序号） | 2026-12-29 10:10 | 默认账号/密码统一为 `admin` / `1`（主程序 + 01/05/GUI + README 同步） |
| （无序号） | 2026-12-29 09:5x | UI 层事件架构重写，修「开始监听」空引用异常及同源一系列按钮失灵 |
| 初版 | 2026-12-28 | 命令行部署包 + RobocopyGUI；TransferAssistant 初版（监听/连接/三栏窗口/握手）；设备名解析 IP、`/Z`、失败重试、网络设置 |

---

*本文档基于 2026-12-30 15:42 的代码与记忆日志整理（项目已迁移至 `D:\Angus\GitHub\robocopy-deploy\robocopy_UI\`）；代码有变更时请同步更新本文件与 `README.md`。*
