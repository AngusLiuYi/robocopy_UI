# 交接文档 · 两台 Windows 超高速文件传输工具（TransferAssistant）

> 存档日期：2026-12-29
> 适用对象：接手维护/使用该工具的同事
> 项目目录：`D:\AI\WorkBuddySave\2026-12-28-10-05-11\robocopy-deploy\`
> 详细操作说明与故障速查见同目录 `README.md`，本文档偏「为什么这么做、现在到哪一步、还有哪些坑」。

---

## 1. 一句话现状

两台 Windows（2.5G 网口，网线直连或同一局域网）双向传文件，走 **SMB + robocopy**，零第三方依赖；
主入口 `Start-TransferAssistant.bat` 提供 TCP 助手风格的监听/连接界面，连通后弹出三栏窗口（本机文件浏览器 | 传输详情 | 对方文件浏览器），支持右键与拖拽传输、失败自动重试、断点续传、断网后窗口不关等待重连并续传、关闭/强杀后的自动连接清理。

- 代码状态：截至 2026-12-29 12:41 的最新版 `TransferAssistant.ps1`（2768 行）已包含 `README.md` 变更记录中的全部修复与需求。
- 验证状态：语法检查 + `-SmokeTest` + 单机隔离夹具测试均通过；**真实双机（两台管理员会话）的完整流程、真实拔网线/断网续传、真实强杀守护清理尚未在真机上验收**（见第 8 节）。

---

## 2. 交付物清单

| 文件 | 行数 | 角色 | 备注 |
|---|---:|---|---|
| `Start-TransferAssistant.bat` | 2 | **主入口**（两端双击） | 调 `TransferAssistant.ps1`，脚本内非管理员会自动 UAC 提权重启 |
| `TransferAssistant.ps1` | 2768 | 主程序（全部核心逻辑） | PowerShell 5.1 + WinForms，UTF-8 with BOM |
| `README.md` | 245 | 使用说明 + 故障速查 + 十次变更记录 | 面向现场排查 |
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
   - 中间列表列：文件名 / 方向 / 速率 / 状态。
6. **关闭**：直接关窗口即可，会自动清理共享入口、SMB 映射、凭据并通知对端关窗。

---

## 5. 架构与核心流程（接手必读）

### 5.1 分层

```
Start-TransferAssistant.bat
  └─ TransferAssistant.ps1
       ├─ C# 内嵌：TAProbe（线程池，SMB 大小/心跳探测）          ← 避免 UI 线程同步访问 SMB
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
| 状态 | L224-259 | `$script:*` 全局状态（默认值、窗口表、会话/历史路径） |
| 历史 | `Initialize-History` / `Add-History` / `Remove-HistoryItem` / `New-HistoryCombo` | 5 个下拉框历史，存 `history.json`，每类≤20 条，右侧 `×` 删除 |
| 网络 | `Get-LocalIPv4` / `Resolve-HostToIp` / `Test-TcpPort` | 有线 IP 优先；多 IP 按「同网段且 445 可达 → 任意可达 → 同网段 → 首个」；每次传输/重试重新解析 |
| 部署 | `Initialize-Share`(L532) / `Remove-ShareDeploy` | 建目录、账号、共享、NTFS、防火墙、Defender；每步实时日志+耗时 |
| 连接 | `Connect-Share`(L659) | 清旧连接/凭据 → `cmdkey` → `net use` → 读写探针；内部临时 `EAP=Continue` |
| 握手 | `Write-Handshake` / `Get-MyHandshake` / `Invoke-WatchTick` | 写 `_peer\<host>.json`；监听端 1.2s 轮询发现后回连弹窗；失败 15s 冷却；处理完删文件记签名 |
| 会话 | `Save-Session` / `Disconnect-Peer` / `Send-Bye` / `Test-PeerAlive` / `Invoke-StaleSessionCleanup` / `Start-Watchdog` | 退出清理、心跳、bye、强杀兜底、启动残留清理 |
| 浏览器 | `New-BrowserPane` / `Invoke-Pane*` | 自绘资源管理器（TreeView+ListView+地址栏+返回/上级/刷新） |
| 传输 | `Get-PeerRoot` / `Start-JobProc`(L1262) / `Add-TransferJob` / `Invoke-SendPaths` / `Invoke-PullPaths` / `Invoke-WinTick`(L1537) | 队列、IP 重解析、robocopy 启动、状态机、速率采样、重试/断线重连 |
| 拖拽 | `Invoke-BrowserItemDrag` / `Invoke-MidDragEnter` / `Invoke-MidDragDrop` / `Invoke-DropTransfer` | DataObject 格式 `'TransferAssistantItems'`（JSON `{side,paths}`） |
| 三栏窗 | `Open-PeerWindow`(L1762) / `Invoke-WinClosed` / `Close-PeerByHost` | 窗口构造与关闭清理 |
| 主窗口 | `Invoke-MainListenClickCore` / `Invoke-MainConnectClickCore` / `Invoke-MainClosing` / `New-MainForm` | 监听/连接/关闭，按钮 Busy 防重入 |
| 网络页 | `Show-NetworkDialog` / `Invoke-NetApply` | 静态 IP / DHCP 设置 |
| 自检 | 末尾 `-SmokeTest` / `-UiTest` | 截图、样例传输、拖拽载荷、事件链路 |

### 5.3 传输任务状态机（`Invoke-WinTick`，400ms 定时器）

- 状态：`等待` → `传输中` → `完成 / 完成(无变化) / 失败(退出码 N) / 等待重试 / 启动失败`。
- 失败判定：robocopy 退出码 `≥8` 为失败，`<8` 成功（0=无变化，1=已复制，2/3=目标有额外文件）。
- 普通失败：`Retry++`，等待 2s/4s/8s 后重排，显示 `重试 n/m`；次数用尽标红失败。
- 网络断开（对端心跳超时）：
  - 窗口**不关闭**，标题变「连接中断，等待网络恢复…」；正在传的标 `网络中断`，排队的标 `等待重连`。
  - 断线期间新任务不启动；断线失败走 `NetRetry`，**无次数上限**。
  - 断线超过 45 秒 robocopy 仍不退出 → 结束该进程（`KilledForOffline`，按退出码 16 处理）。
  - 心跳恢复 → 自动 `Connect-Share` 重建 SMB 会话 → 等待任务立刻续跑；文件任务自动加 `/Z`。
  - 只有收到对方 **bye**（对方主动关窗/退出）才关窗断开。
- 速率：`TAProbe` 后台采样目标字节数（文件 1s / 目录 1.5s，上次未返回不重复排队），UI 只读快照；刚启动用「大小÷已用时间」兜底；完成后主日志写「用时 X 秒，平均 Y MB/s（日志路径）」。

### 5.4 握手与心跳文件（都在对方共享根的 `_peer\` 下）

| 文件 | 写入方 | 频率/时机 | 读取方 | 超时/处理 |
|---|---|---|---|---|
| `<host>.json` | 连接成功方 | 连接/重连时 | 监听端 `Invoke-WatchTick`(1.2s) | 发现即回连弹窗，处理完删除并记签名；失败 15s 冷却 |
| `hb-<host>.json` | 每台运行中的程序 | 2.5s | 对端 | 超过 20s 无更新判离线（进入断线重连，不关窗） |
| `bye-<host>.json` | 关窗/退出方 | 关闭时 | 对端 | 收到即关对应窗口并断连清凭据 |

> 心跳判断依赖两台机器时间大致同步（Windows 默认联网校时，通常误差远小于 20s）。

### 5.5 退出清理矩阵

| 场景 | 行为 |
|---|---|
| 正常关主窗口 | 停计时器 → 关所有三栏窗口（结束 robocopy）→ 对每个对端 `net use /delete` + `cmdkey /delete` → 删本机 `_peer` 文件 → 删共享入口 `TransferIn`（本地账号保留）→ 写 bye 通知对端 → 删 `session.json` |
| 只关某个三栏窗口 | 等同结束与那一台的连接：通知对端关窗、断 SMB、清凭据；主窗口监听不受影响 |
| 被强杀/崩溃 | 隐藏守护进程检测主进程消失 → 按 `session.json` 兜底清理；对端心跳超时/bye 兜底；下次启动 `Invoke-StaleSessionCleanup` 再清残留 |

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
| 9 | `SplitContainer` 导致进程静默退出 | 弃用，改固定 TreeView(170) + ListView(Fill) 与 TableLayoutPanel(34/32/34) |
| 10 | `ColumnStyles.Add` 返回值污染函数返回值 | 所有 `.Add()` 必须 `[void]` 或 `| Out-Null`，否则调用方拿不到窗口对象 |
| 11 | 监听端刷屏「握手轮询异常」 | 加了 15s 回连冷却 + 已处理握手签名 + 处理完删握手文件（关窗后不被旧握手反复弹窗） |
| 12 | 同名共享指向旧目录 | 自动按当前设置重建共享（如旧 `D:\TransferIn` → 新 `D:\`） |
| 13 | 双网卡选错 IP | 有线优先；解析多 IP 时优先同网段且 445 可达 |
| 14 | 单文件大文件性能 | 未勾 `/Z` 时加 `/J`（未缓冲 I/O） |

**已知不一致（待确认是否修）**：独立脚本 `01-Setup-Receiver.ps1` 默认 `-SharePath 'D:\TransferIn'`，而主程序界面默认 `D:\`（整盘）。两条入口各自独立，主入口不受影响；若只用 01 部署会得到文件夹共享而非整盘共享。

---

## 8. 验证状态（哪些能确定、哪些不能）

**已验证（单机，非管理员/管理员混合）：**
- 4 个改过的 `.ps1` 语法检查通过；`-SmokeTest` 返回 rc=0（主窗口/三栏窗口/网络页截屏、256KB 样例传输、拖拽载荷 `DROP_JOBS=1->2`）。
- 临时副本隔离测试通过：`TAProbe` 探测与缓存、历史下拉 `×` 删除与落盘、拖拽载荷走 `Invoke-DropTransfer`、离线状态机（离线不启动/不空跑、恢复续传、窗口不关）、会话保存与残留清理、守护脚本语法、目录复制对照（旧写法 files=0，新写法 files=2）、`/Z` 同步、清空队列、右键推/拉。
- `ROG_001` 上实测过：`net use \\192.168.10.1\TransferIn /user:OMEN-FLY\admin 1` 成功、445 通、`Connect-Share` 重连 Ok。

**未在真机双机验收（不能确定）：**
- 两台管理员会话完整流程（建账号/共享/握手互开窗口/bye/心跳跨机）。
- 真实拔网线/断网 45s 以上后恢复的续传效果、`/Z` 字节级续传。
- 真实强杀进程后守护进程与对端心跳的清理。
- 真实鼠标拖拽（仅测了载荷转发，未测真实 OLE 拖放）。
- 整盘根跳过授权后的实际耗时（单机逻辑已测，双机未计）。
- **传输速度慢（100+MB 传几十秒）根因未确认**：怀疑 `/Z` 被勾、链路只协商到 100Mbps/1Gbps 或大量重传、接收端 Defender 实时扫描、机械盘或走 WiFi；需现场数据（完成日志「平均 MB/s」、速率列、是否勾 `/Z`、两端 `Get-NetAdapter | ft Name,Status,LinkSpeed,MediaType`）再判断。

---

## 9. 后续待办 / 接手建议

1. **双机验收**：两台同时覆盖最新 `TransferAssistant.ps1`（旧版会出各类已修 bug），跑一遍完整流程 + 断网续传 + 强杀清理，把实测结果补进 README「变更记录」。
2. **速度定位**：按第 8 节收集数据后再决定优化方向（链路协商、Defender、`/MT` 线程数、打包大目录等）。
3. **若 01 脚本还会被单独使用**：统一它的默认 `-SharePath` 与主程序一致（`D:\` 或改回文件夹共享），目前不一致。
4. **测试入口**：改代码后先跑
   `powershell -ExecutionPolicy Bypass -File .\TransferAssistant.ps1 -SmokeTest`
   （会生成本目录 `_g_preview_*.png` 和 `%TEMP%\TransferAssistant` 下样例，验证完可删）。
5. 现场排查先看 `README.md` 的「故障速查」表（已覆盖全部已修问题与处理方式）。

---

## 10. 变更历史索引（详情见 `README.md`「变更记录」）

> 编号沿用 `README.md` 的写法（最新在最上）；细节、验证方式以 README 为准。

| 次序 | 日期 | 要点 |
|---|---|---|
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

*本文档基于 2026-12-29 12:41 的代码与记忆日志整理；代码有变更时请同步更新本文件与 `README.md`。*
