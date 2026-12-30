# robocopy 两台 Windows 直连传输 · 部署包

> 交接/存档文档见同目录 [`HANDOVER.md`](HANDOVER.md)（架构分层、函数地图、设计决策、验证状态、回滚、待办）。

适用：两台 Windows（2.5G 网口，网线直连或同一局域网），大量零碎文件，要求自动重试 + 断点续传。
核心：SMB + robocopy（系统自带，无需安装任何第三方工具）。

## 主入口：传输助手（`Start-TransferAssistant.bat`，TCP 助手风格）

**两台都双击 `Start-TransferAssistant.bat`**（会自动弹 UAC 提权，因为要建本地账号/共享/防火墙规则）。

1. **接收端**：填共享目录（默认整个 `D:\`）、共享名、账号、密码 → 点「开始监听」。
   - 「账号/密码」= **对方连你这台时用的凭据**：会用它在本机建/同步一个本地 Windows 账号，并把共享只授权给它（不是白填的）。
   - 「共享名」= 网络路径 `\\本机IP\共享名` 那一段的入口名（不是文件夹名，默认沿用 `TransferIn`，路径里的 `D:\` 才是实际目录）。
   - 自动完成：建目录 + 建/同步本地账号 + 共享（只授权该账号）+ icacls 授 NTFS + 放行 TCP 445；整盘根时跳过 Defender 排除（避免整盘失去防护）、NTFS 靠继承不递归改写。
   - 同名共享若指向旧目录（如旧版 `D:\TransferIn`），会按当前设置自动重建；日志里会打印对方的填法（IP / 账号 / 密码 / 端口，多网卡时逐个列）。
2. **发送端**：在「连接对方」里填 **对方计算机名（或 IP）**、端口 445、账号、密码 → 点「连接」。
   - 这四个输入框中的 **对方名称/IP、账号、密码都是带下拉的历史输入框**：连接成功自动记入历史（存 `%APPDATA%\TransferAssistant\history.json`，最多 20 条/类），下拉列表每行右侧有 `×`，点一下删掉该条历史。
   - 填设备名时内部会自动解析成 IP（`GetHostAddresses` → `Resolve-DnsName` → ping 兜底），**界面和日志保留设备名，底层 TCP 与 UNC 一律按 IP 传输**；解析到多个 IP 时优先同网段且 445 可达的；解析不到会直接提示，不会瞎连。
   - 先测 TCP 445，再 `cmdkey + net use` 带凭据验证并做读写探针；失败会提示具体原因（凭据错/共享名不对/端口不通）。
3. **连接成功**自动做两件事：
   - 本机也自动开放共享（用「本机监听」组的目录/共享名/账号/密码），**两端对称**；
   - 把本机握手文件写进对方共享的 `_peer\<计算机名>.json`，对方发现后自动回连并弹出它那一侧的传输窗口；回连失败 15 秒冷却重试，处理过的握手文件会删掉（关窗后不会被旧握手反复弹出）。
4. **三栏窗口**（本机文件浏览器 | 传输详情 | 对方文件浏览器）：
   - **拖拽**：左侧（本机）选中文件/文件夹拖到中间传输区 = 推送到**右侧窗格当前目录**；右侧（对方）选中项拖到中间 = 拉取到**左侧窗格当前目录**；
   - 左侧双击进目录，右键「▶ 传输到对方当前目录」= 推送到右侧当前目录；
   - 右侧是对方共享的目录树，右键「◀ 拉取到本地当前目录」= 反向拉取；
   - 中间列表逐行显示 文件名 / 方向 / 速率 / 进度·剩余 / 状态：
     - **速率**：每 400ms（与界面刷新同频）读一次本机 robocopy 子进程的 IO 计数（`ReadTransferCount` = 本轮累计读出的字节），用相邻两次采样的增量算实时速率；单文件、目录（含 `/MT` 多线程）同一套逻辑，0.4~0.8 秒内就会刷新。**不再通过 SMB 问远端目标文件/目录大小**——Windows SMB 客户端有元数据缓存（默认 10 秒），问出来也是旧值，小文件传完前不刷新、大文件像卡住，递归枚举远端目录还会抢带宽。完成后主日志记一行「用时 X 秒，平均 Y MB/s（robocopy 日志路径）」，平均按本轮实际传输量算（停止后继续/重试只算这一轮）。
     - **进度 / 剩余**：每 400ms 更新一次（本轮已读字节 + 继续/重试前的进度基准 ÷ 任务总大小）；完成后显示 `100%`。目录任务总大小在开始传输时后台统计一次，进度按 robocopy 读出的字节算（不是目标目录已落盘字节），停止后继续/重试会从上次进度接着算。
     - **传输区右键任务**：`停止（暂停，可继续）` / `继续传输` / `取消传输并从列表移除`。停止会结束该任务的 robocopy、保留任务行；继续后单文件自动用 `/Z` 从断点续传，目录用 `/E` 自动跳过已完成文件；取消会结束 robocopy 并移除该行（不影响其他任务，调度器接着跑下一个）。已结束的任务右键只有「从列表移除记录」。
     - **并发** 下拉：目录任务的 robocopy `/MT` 线程数，默认 **4**（可选 1/2/4/8/16）。大目录里有两个以上 GB 级文件、而接收端是机械盘或写入会掉速时，建议调到 1 或 2（1 Gbps 网线单流就能跑满）；大量零碎小文件时可调回 8/16。
     - **断点续传(/Z)** 复选框：默认不勾。勾上时目录任务不再加 `/MT`（`/Z` 与 `/MT` 的组合我没实测，保守处理），只传大文件时建议勾——**注意 `/Z` 本身会明显降速**，平时对比速度请先取消勾选。
     - **失败自动重试** 数字框（默认 3，0 可关）：robocopy 退出码 ≥8 时自动重新排队，等待 2s → 4s → 8s，行状态显示 `重试 1/3`；**每次重试前都会重新解析一次对端 IP**，IP 变了会自动按新 IP 重连并把右侧浏览器切过去。
   - 传输内核：`robocopy <父目录> <目标目录> <名称> /R:3 /W:2 [/E /MT:4 | /J | /Z] /NP /NDL /NJH /NJS /LOG:...`（目录任务 `/MT:N` 来自「并发」下拉，N=1 时不加 `/MT`；单文件未勾 `/Z` 时加 `/J` 未缓冲 I/O）；每次开始/重试都重新解析 IP；日志在 `%TEMP%\TransferAssistant\logs\`。
5. **主窗口「网络设置（直连静态IP）...」**：列出本机网卡与当前 IP/DHCP 状态，可一键设静态 IP（含前缀长度、可选网关）或切回自动获取(DHCP)，等价于旧的 `02-Set-StaticIP.ps1`。改完 IP 网络会闪断一下属正常。

**要点 / 限制**

- Wi-Fi 局域网、网线直连都支持（传输走 SMB/TCP 445，与物理链路无关）；防火墙规则是 `Profile Any`，直连被识别为“公用网络”也能通。
- 共享目录默认是整盘 `D:\`（共享名 `TransferIn`），等于把 D 盘开放给用该传输账号登录的对方；只建议网线直连/可信局域网。D 盘上原有的 `D` 共享、`C$`/`D$`/`ADMIN$` 等管理共享本程序不碰。
- 拖拽/右键传输的目标都是「右键/拖拽方向对应的那个窗格当前目录」：左侧拖 → 右侧当前目录；右侧拖 → 左侧当前目录。
- 浏览器是自绘的资源管理器风格（TreeView + ListView + 地址栏 + 返回/上级/刷新），支持拖到中间传输区和右键菜单两种方式。
- 「停止监听」只删共享，账号/防火墙规则保留（回滚见下面「回滚」一节）。
- 需要两端都是管理员会话（启动器已自动提权）。

## 文件清单

| 文件 | 在哪台跑 | 作用 |
|---|---|---|
| `Start-TransferAssistant.bat` | 两端（双击，自动提权） | **主入口**：TCP 助手风格主窗口 + 三栏传输窗口 |
| `TransferAssistant.ps1` | — | 主程序（监听自部署、连接验证、握手互开窗口、自绘浏览器、传输队列） |
| `Start-RobocopyGUI.bat` | 任意一台（双击） | 旧的图形界面「Robocopy 传输助手」（保留备用） |
| `RobocopyGUI.ps1` | — | 图形界面本体（PowerShell + WinForms，零依赖） |
| `01-Setup-Receiver.ps1` | 接收端（管理员） | 建目录 + 专用传输账号 `admin`（默认密码 `1`） + 共享 `TransferIn` + NTFS 授权 + 防火墙 445 + Defender 排除 |
| `02-Set-StaticIP.ps1` | 两端（管理员，可选） | 网线直连无路由时设静态 IP；`-Reset` 恢复 DHCP |
| `03-Transfer.ps1` | 发送端（或任一能访问双方路径的机器） | robocopy 封装：多线程 + 重试 + 日志 + 退出码解释 |
| `04-Benchmark.ps1` | 任意一台 | 实测 Copy-Item vs robocopy 的差距（可选） |
| `05-Connect-Share.ps1` | 发送端 | 保存接收端凭据（cmdkey + net use）并验证共享可读可写 |

## 图形界面（不想敲命令就用这个）

双击 `Start-RobocopyGUI.bat`：

- **「文件传输」页签**：填/选源目录、目标目录（支持 UNC 路径），设线程数、重试次数、间隔，勾选 /Z、/J、/MIR；点「开始传输」后下方实时滚动 robocopy 日志，状态栏用中文解释退出码并显示已用时间；可「停止」（重跑即续传）、「打开日志目录」、「清空显示」。
- **「接收端共享设置」页签**：填共享目录、共享名、传输账号/密码，点「一键配置共享」会弹 UAC 提权调用 `01-Setup-Receiver.ps1`（建账号 + 共享 + NTFS 授权 + 445 + Defender 排除）；下面实时列出本机 IPv4。发送端拿到「IP + 账号 + 密码」后先跑 `05-Connect-Share.ps1` 存凭据。

> 所有 `.ps1` 是 UTF-8 with BOM，PowerShell 5.1 可直接读中文。
> Windows 默认执行策略可能拦 .ps1，统一用 `powershell -ExecutionPolicy Bypass -File .\xxx.ps1` 运行。

## 部署步骤

### 0. 链路准备（两台都做）

```powershell
Get-NetAdapter | ft Name, Status, LinkSpeed     # 有线网卡那行 Status=Up、LinkSpeed 应显示 2.5 Gbps
```

- 没协商到 2.5Gbps：网卡高级属性里把“速度与双工”固定为 2.5 Gbps，关掉“节能以太网 / 绿色以太网”。
- 网线至少 Cat5e（短距），Cat6 更稳。

### 1. 接收端：建共享（管理员 PowerShell）

```powershell
cd robocopy-deploy
powershell -ExecutionPolicy Bypass -File .\01-Setup-Receiver.ps1
# 自定义目录/共享名：
# powershell -ExecutionPolicy Bypass -File .\01-Setup-Receiver.ps1 -SharePath 'E:\Inbox' -ShareName 'Inbox'
# 先预览不改系统：加 -WhatIf
```

脚本最后会打印本机 IPv4，记下来（假设是 `192.168.10.2`），并打印账号 `admin` / 默认密码 `1`。

> 账号已存在时脚本**不会改密码**（避免发送端已存凭据失效）；忘了密码加 `-ResetPassword`。

### 1.5 发送端：先存凭据（解决“找不到对方 / 用户名或密码不正确”）

Win10/11 默认 **禁止 SMB 来宾登录**（客户端 `EnableInsecureGuestLogons = False`），所以 `Everyone` 共享 + 匿名访问必然失败，表现就是“找不到路径”或“用户名或密码不正确”。本方案改用**专用本地账号**：

```powershell
powershell -ExecutionPolicy Bypass -File .\05-Connect-Share.ps1 -Server 192.168.10.2 -ServerName OMEN-FLY -UserName admin -Password '1'
```

它依次做：清旧连接/旧凭据 → `cmdkey /add` 存凭据 → `net use` 连接 → 读/写各验证一次。看到「共享可读」「共享可写」就通了。等价手写命令：

```powershell
cmdkey /add:192.168.10.2 /user:OMEN-FLY\admin /pass:1
```

（`/user:` 前面必须是**接收端的计算机名**，不是 IP。）

### 2. 直连没有路由器时才需要：设静态 IP（两端各一次，管理员）

```powershell
powershell -ExecutionPolicy Bypass -File .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -IPAddress 192.168.10.2   # 接收端
powershell -ExecutionPolicy Bypass -File .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -IPAddress 192.168.10.1   # 发送端
```

不设默认网关，只打通同网段，不影响原来靠 Wi-Fi 上网。若两端能拿到同网段 DHCP 地址则跳过这步。

### 3. 发送端：传输

```powershell
# 方式 A：发送端把本地目录“推”到接收端共享
powershell -ExecutionPolicy Bypass -File .\03-Transfer.ps1 -Source 'D:\data' -Destination '\\192.168.10.2\TransferIn\data'

# 方式 B：发送端从接收端共享“拉”到本地
powershell -ExecutionPolicy Bypass -File .\03-Transfer.ps1 -Source '\\192.168.10.2\TransferIn\data' -Destination 'D:\data'
```

常用参数：

| 参数 | 默认 | 说明 |
|---|---|---|
| `-Threads` | 32 | `/MT`，小文件可试 48 / 64，以实测为准 |
| `-Retries` / `-RetryWait` | 5 / 3 | 单文件失败重试 5 次、间隔 3 秒（robocopy 默认是重试一百万次，必须显式设） |
| `-Restartable` | 关 | 加 `/Z` 可重启模式；**大量小文件别开**，个别大文件失败时单独跑再加 |
| `-Unbuffered` | 关 | 加 `/J` 无缓冲 I/O；只对几 GB 以上的单个大文件有意义 |
| `-Mirror` | 关 | 加 `/MIR` 镜像模式，**会删除目标端多余文件**，慎用 |
| `-LogDir` | `%TEMP%\robocopy-transfer` | 每次运行生成一份带时间戳的完整日志 |

行为说明：

- 默认 `/E` 增量：目标端已有且一致的跳过，只传新增/变化，不删目标多余文件。
- 传输中断后，**直接重跑同一条命令**：已完成文件自动跳过，只重试失败项（文件级续传）。
- 退出码 < 8 为成功（0=无需复制，1=已复制，2/3=目标有额外文件但未删，4-7 有需注意项），≥8 为有文件失败，脚本会翻译成人话并指着日志去查。
- 大量小文件建议先用 03 试跑；如果文件数上万且平均很小，先 `7z a -mx0` 无压缩打包成单文件再传可能更快（见上一轮结论）。

### 4. 可选：实测差距

```powershell
powershell -ExecutionPolicy Bypass -File .\04-Benchmark.ps1 -Source 'D:\testdata' -Threads 32
```

会在 `%TEMP%\robocopy-bench` 生成两份副本（需 ~2 倍源体积空间），输出各自耗时、MB/s、加速比。测完手动删该目录。

## 关闭 / 强制退出时的连接清理

- **正常关闭主窗口**：自动停掉握手轮询和心跳计时器 → 关掉所有三栏窗口（顺带结束还在跑的 robocopy）→ 断开到所有对端的 SMB 映射（`net use /delete`）并清掉 `cmdkey` 里保存的凭据 → 删除本机共享目录下的 `_peer` 协作文件 → **删除共享入口 `TransferIn`（本地账号保留）停止监听** → 删掉 `%APPDATA%\TransferAssistant\session.json`；同时往对端共享写 `bye-<本机名>.json`，对端看到会自动关窗并断开它那边的连接。
- **只关某一个三栏窗口**：等于结束与那一台对端的连接，同样会通知对端关窗、断开 SMB 映射并清凭据；主窗口监听不受影响。
- **被强杀（任务管理器结束进程 / 崩溃）**：主程序来不及清理，靠两层兜底：
  1. 程序有动作（监听/连接成功）后会拉起一个隐藏的守护 PowerShell 进程等待主进程退出；主进程一消失，它按 `session.json` 删共享入口、断连接、清凭据、删本地 `_peer` 文件、给对方写 bye。若整棵进程树一起被杀掉，则由第 2 层兜底；
  2. 对端收到 bye 会关窗并断开；对端程序无 bye 失联时，窗口每 3 秒在后台做一次 TCP 445 探活（**不读 SMB 共享、不依赖心跳文件**），连续 10 秒不通才进入「连接中断，等待网络恢复…」状态（**不关窗**），网络恢复后自动续传；下次启动本程序时也会按残留的 `session.json` 把旧的共享/连接/凭据/握手文件清掉。
- 探活只看 TCP 445 是否可达，不依赖两台机器的时间同步；心跳文件 `_peer\hb-<主机名>.json` 仍每 2.5 秒写入，只用于兼容与排查。

## 回滚

```powershell
# 接收端：删共享、删传输账号、删防火墙规则、移除 Defender 排除
Remove-SmbShare -Name TransferIn -Confirm:$false
Remove-LocalUser -Name admin   # 仅当 admin 是本方案新建的账号时才删；原本就有的账号不要删
Remove-NetFirewallRule -DisplayName 'Robocopy-SMB445-Inbound'
Remove-MpPreference -ExclusionPath 'D:\TransferIn'   # 仅当之前单独共享过该文件夹并做过排除时

# 发送端：清除保存的凭据与连接
powershell -ExecutionPolicy Bypass -File .\05-Connect-Share.ps1 -Server 192.168.10.2 -Clear

# 静态 IP 恢复自动获取（两端）
powershell -ExecutionPolicy Bypass -File .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -Reset
```

## 故障速查

| 现象 | 原因 | 处理 |
|---|---|---|
| 提示“找不到对方/找不到路径”，但 ping 通、445 通 | 接收端没有这个共享名，或来宾被拒 | 接收端 `Get-SmbShare` 确认共享存在；发送端用 `05-Connect-Share.ps1` 带凭据连 |
| “用户名或密码不正确” | 发送端没带凭据（用来宾/本机账号），或密码不对 | 接收端跑 `01-Setup-Receiver.ps1` 建账号；发送端跑 `05-Connect-Share.ps1` |
| 拒绝访问（错误 5） | 共享权限或 NTFS 没给到这个账号 | `Grant-SmbShareAccess -Name TransferIn -AccountName '接收端名\admin' -AccessRight Full -Force`；`icacls D:\ /grant "admin:(OI)(CI)F"` |
| 监听端日志每 1~2 秒刷「发现 xxx 握手，正在回连... / 握手轮询异常：找不到网络连接。」 | 监听端跑的还是旧版 `TransferAssistant.ps1`（`Connect-Share` 里 `net use /delete` 的 stderr 被人当成异常抛出） | **两台都**覆盖成新版同一个 `TransferAssistant.ps1` 再重启；新版已把握手回连失败改为 15 秒冷却重试、处理完的握手文件会删掉（关窗后不会再被旧握手弹出来） |
| 点连接后日志停在「正在验证凭据并读写测试...」→「连接出错：找不到网络连接。」 | 旧版 bug：`net use \\IP\共享 /delete` 在没有旧连接时会往 stderr 打「找不到网络连接」，而脚本全局 `ErrorActionPreference=Stop` 把重定向的 stderr 当成终止异常，清理旧连接这一步就挂了 | 用新版 `TransferAssistant.ps1` 覆盖；已修（`Connect-Share` 内部临时放宽为 Continue，靠 `$LASTEXITCODE` 判断） |
| 按计算机名时好时坏 | LLMNR/mDNS 解析不稳 | 传输助手已自动把设备名解析为 IP 并在每次传输/重试时重新解析；旧的命令行脚本仍建议直接写 IP |
| 本机同时有 WiFi 和网线直连，日志里「对方在我这台填」只给了 WiFi 的 IP | 旧版只取第一个 IP，其实两个地址都在监听 | 已修：有线 IP 排前，多 IP 时逐个打印填法；连接时若设备名解析出多个 IP，优先挑同网段且 445 可达的那个 |
| 网卡上出现 `169.254.x.x` 的残留地址 | 之前自动获取/DHCP 失败留下的 APIPA，和静态 IP 并存 | 管理员 PowerShell：`Remove-NetIPAddress -InterfaceAlias '以太网' -IPAddress 169.254.x.x -Confirm:$false` |
| 点连接后「自动部署本机共享」卡 40 多秒、界面假死 | 旧版对整盘根执行 `icacls D:\ /grant admin:(OI)(CI)F`，Windows 会把可继承 ACE 自动传播到整盘所有文件；且部署消息要等函数结束才统一输出，日志看起来停在上一行 | 用新版 `TransferAssistant.ps1`：整盘根已有该账号授权就跳过，没有只加根目录不继承的 `(F)`（瞬时完成）；防火墙改用 `netsh`；每步实时输出并带耗时、期间按钮禁用+忙碌光标，不再假死 |
| 关掉程序/强杀后共享和 SMB 连接还在 | 旧版没有退出清理 | 新版正常关闭会删共享入口、断 SMB 映射、清 cmdkey 凭据、通知对端关窗；强杀由守护进程写 bye、下次启动残留清理兜底 |
| 传输过程中界面卡死、长时间无响应（大文件/大目录更明显） | 旧版在 WinForms 定时器（400ms）里同步做 SMB 网络查询：每秒查一次目标字节数（目录就是每秒钟把对方目录整个递归枚举一遍）、每 3 秒查一次对端心跳，SMB 被 robocopy 打满时这些同步请求把 UI 线程拖住 | 新版把所有 SMB 查询（速率采样、心跳检查、目录/远端文件大小统计）放到 `TAProbe` 线程池里执行，界面只读缓存结果，不再阻塞；用新版覆盖两端 |
| 传输大文件时网络断了，传输窗口直接消失 | 旧版把「对端心跳超时」当成对方退出，直接关窗并断连 | 新版探活超时（现为后台 TCP 445 连续 10 秒不通）**不再关窗**：改成「连接中断」状态（标题栏提示、任务显示「网络中断 / 等待重连」），每 3 秒自动探测；网络恢复后自动重建 SMB 连接并续传，断线不计入「失败重试」次数上限。只有对方**主动关闭程序**（收到 bye 通知）才会关窗 |
| 传输中两端几乎同时报「连接中断（对方退出或网络断开）」，但正在传的速率还在变化，过一会界面直接假死 | 旧版探活靠读 SMB 共享里的心跳文件；robocopy 把 SMB 打满时 `FileInfo` 读取/目录枚举被拖慢超过 20 秒，被误判成断网（其实 robocopy 还在传）；随后「恢复在线」分支又在 UI 线程里同步 `Connect-Share`（`net use`/`cmdkey`），SMB 卡住时把界面冻死，心跳也随之停写，两边互相误判 | 用新版 `TransferAssistant.ps1`：① 探活改走 `TAProbe.ProbeTcp` 后台 TCP 445 探测（不碰 SMB 会话，连续 10 秒探测不到才判离线）；② 后台重连 `TAProbe.ConnectShare`（`WNetAddConnection2W`，不占 UI 线程），`Start-JobProc` 不再同步 `Directory.Exists`/`Connect-Share`；③ 目录任务不再每秒递归枚举目标目录算速率（改用总大小÷耗时均值），单文件仍每秒探测；④ 断线恢复后界面行状态复位为「传输中 / 等待 / 待重试」 |
| 大文件速度很慢（如一百多 MB 要几十秒） | 需现场确认，常见原因：①勾了「断点续传(/Z)」（会明显降速）；②网线/网口只协商到 100Mbps 或链路有大量重传；③接收端 Defender 实时扫描（整盘共享不做排除）；④曾连过 WiFi 地址，之后 SMB 一直复用该 WiFi 会话（见下一行） | 先看完成日志里的「用时 X 秒，平均 Y MB/s」、传输时「速率」列、以及任务开始日志里的「经 192.168.x.x（本机 有线 以太网 1 Gbps / WiFi WLAN）」。若显示 WiFi 或曾出现过 `192.168.51.x`，看下一行；否则确认没勾 `/Z`，两端 `Get-NetAdapter | ft Name,LinkSpeed,Status` 看有线是否 1Gbps/2.5Gbps |
| 开始能到 100+ MB/s，中途突然掉到 10 MB/s 以下；日志出现「对端解析到新 IP：192.168.10.1 → 192.168.51.106」；之后日志又显示切回 192.168.10.1，速度仍上不去（大目录任务 3~5 MB/s） | ① 设备名同时有 WiFi（`192.168.51.x`）和网线直连（`192.168.10.x`）两个 IP：路由器 DNS 只登记 WiFi 地址，网线那头只能靠 LLMNR/mDNS 拿到，主机名解析结果会在两个 IP 间来回变，旧版偶尔只拿到 WiFi 地址就把 SMB 建到了 WiFi；② **Windows SMB 客户端会复用同一台服务器已有的 SMB 会话/通道**：本机实测，已有到 `192.168.51.106` 的会话时，向 `\\192.168.10.1\TransferIn` 写 8MB，以太网发送 0MB、WLAN 发送 10.1MB。所以一旦连过 WiFi，只改 UNC 里的 IP 不会把流量切回网线（日志里的「已在后台重新建立 … 192.168.10.1 的 SMB 连接」不代表正在跑的任务走了网线） | 用新版 `TransferAssistant.ps1` 覆盖两端并重启：① 候选地址合并「当前 IP + 用过的 IP + DNS + 专用 LLMNR/mDNS 查询」，按「本机有线同网段且 445 可达」优先打分，同分保持当前 IP；② 每个任务开始会记「经 192.168.10.1（本机 有线 以太网 1 Gbps）」或「经 192.168.51.106（本机 WiFi WLAN …）」；③ 换 IP 时若还有任务在跑，日志会提示它仍走旧地址。**已经连过 WiFi 的现场**：停掉当前任务 → 完全关闭程序（让 SMB 会话断开，必要时确认 `Get-NetTCPConnection -RemotePort 445` 没有到 `192.168.51.x` 的连接）→ 重启程序，日志确认任务开始走「有线 以太网」后再传 |
| 拖入/传输文件夹后，对方只多了空文件夹和子目录，里面的文件一个没过来 | robocopy 第 3 个位置参数是「文件筛选器」不是文件夹名；旧代码把文件夹名当第 3 个参数传，等于让它「只复制叫这个名字的文件」 | 新版 `Start-JobProc` 已修：目录任务把文件夹本身作为源、目标写成 `目标目录\文件夹名`，不再传第 3 个参数；用新版覆盖两端 |
| 速率列不刷新：小文件传到快完才跳一下，大文件速率像卡住，进度也不动 | 第十二次改成每秒/每 5 秒通过 SMB 查远端目标文件/目录大小，但 Windows SMB 客户端有元数据缓存（本机实测 `DirectoryCacheLifetime=10`、`FileInfoCacheLifetime=10` 秒），轮询拿到的还是 10 秒前的旧值：小文件 3~10 秒就传完，期间看不到变化；大文件每 10 秒才跳一格。目录任务递归枚举远端目录还会额外占用带宽 | 新版（第十三次）不再通过 SMB 查目标大小：改为读本机 robocopy 进程的 IO 计数 `ReadTransferCount`（`TAProbe.ReadIo`，本机 API，微秒级），每 400ms 采样一次，单文件/目录（含 `/MT`）都实时刷新。用新版覆盖两端并重启即可 |
| 目录任务的速率列一开始虚高（甚至上千 MB/s）然后一路往下掉，下一个任务又开始很高 | 旧版目录任务没有实时采样，速率列显示「总大小 ÷ 已用时间」的**累计平均**：刚开始已用时间极小所以虚高，之后必然逐渐衰减到最终平均（完成日志里的 38.1 MB/s 就是最终平均，不是瞬时速降）。第二个任务重新计时，又会从虚高开始 | 新版（第十三次）改为读本机 robocopy 进程 IO 计数，每 400ms 更新实时速率和进度/剩余；实际整体平均看完成日志和「用时」。若大目录（含多个 GB 级文件）平均仍很低，把「并发」从默认 4 调到 1/2 再对比，并检查接收端磁盘活动（详见下一行） |
| 目录任务（11 GiB 含 4G+8G 两个大文件）平均只有 38 MB/s，而单文件/小目录能到 110 MB/s | 目录任务原来固定 `/MT:16` 多流并发写接收端同一块盘；接收端若是机械盘/SMR 或写入缓存小的盘，多流并发会导致寻道/缓存争用掉速；短任务还在缓存窗口内速度正常。**未在 OMEN-FLY 上确认磁盘类型**（WMI 查询被安全策略拦截），属最可能原因 | 新版把 `/MT` 做成「并发」下拉（默认 4，可 1/2/4/8/16）；先试 `并发=1` 再传同一大目录对比。接收端可查 `Get-PhysicalDisk | ft FriendlyName,MediaType,BusType,Size`、传输时看任务管理器的磁盘写入/活动时间确认瓶颈 |
| 点「开始监听」弹“应用程序的组件中发生了未经处理的异常 / 不能对Null值表达式调用方法” | 旧版 UI 层 bug：PowerShell 事件脚本块看不到函数局部变量（已修复） | 用本目录最新的 `TransferAssistant.ps1` 覆盖旧文件再启动即可 |

## 自检（可选）

```powershell
# 渲染自检：主窗口 / 三栏窗口 / 网络设置各截一张图到本目录，并跑一个 256KB 样例传输
powershell -ExecutionPolicy Bypass -File .\TransferAssistant.ps1 -SmokeTest

# 连「开始监听」按钮也点一遍（只验证事件链路；非管理员会停在“部署失败”，属预期）
powershell -ExecutionPolicy Bypass -File .\TransferAssistant.ps1 -SmokeTest -UiTest
```

## 变更记录

- 2026-12-30（第十三次）：
  - **修「速率列不刷新、小文件传完才跳、大文件像卡住」**：根因是第十二次通过 SMB 查远端目标文件/目录大小，而 Windows SMB 客户端的元数据缓存默认 10 秒（本机 `Get-SmbClientConfiguration` 实测 `DirectoryCacheLifetime=10`、`FileInfoCacheLifetime=10`；`FileNotFoundCacheLifetime=5`），每秒轮询读到的都是最多 10 秒前的旧值；小文件（12.7 MB/3.6s、25.2 MB/4.0s）传完前看不到变化，大文件每 10 秒才跳一次。目录任务每 5 秒递归枚举远端目录还额外占 SMB 带宽。
  - **改为读本机 robocopy 进程 IO 计数**：`TAProbe` 新增 `ReadIo(pid, out read, out write)`（`OpenProcess` + `GetProcessIoCounters`，读取 `ReadTransferCount`）。`Invoke-WinTick` 对单文件/目录统一在 400ms 定时器里采样：相邻两次采样的读字节增量 ÷ 时间 = 实时速率；`DoneBytes = BaseDoneBytes + 本轮读字节` 算进度/剩余（`Format-ProgressText`）。首个采样点用「本轮读字节 ÷ 启动至今」给初始速率，小文件 0.4~0.8 秒就能看到数字。
  - **停止/继续、重试的续传基准**：`Start-JobProc` 把停止/失败前的 `DoneBytes` 记为 `BaseDoneBytes`，本轮 robocopy 读计数从 0 起算；`Invoke-WinStopJob` 在结束进程前先读一次 IO 计数把进度更新到停止瞬间；完成时的平均速率按「本轮传输字节 ÷ 本轮用时」算；成功后进度一律置 `100%`（大小未知也一样）。
  - **不再每秒/每 5 秒访问远端元数据**：`Invoke-WinTick` 里去掉单文件 `RateTarget` 探测与目录 `ProbeSize(..., true)` 实时探测（任务开始时统计总大小的那次后台探测保留）；`RateTarget` 字段不再参与采样。
  - 验证：语法 OK、`-SmokeTest` rc=0；`/MT:4` robocopy 实测 `ReadIo` 随复制进度增长（4x512MB：t0 705MB → t1 1517MB → t2 2048MB 完成）；隔离夹具（本地目录充当对端）：① 单文件任务用慢速 robocopy（`/J /IPG:50`）跑真实 Tick，每 0.4 秒采样，速率持续变化（32.5→15.4→16.8→17.4…MB/s），进度 `14% → 22% → … → 54%` 连续刷新；② 中途停止后 `DoneBytes=56.6MB（54% · 剩 46.0 MB）`；继续后 `BaseDoneBytes=56625806`，进度从 54% 接续，完成后 100%、平均按本轮剩余量算（109.1 MB/s）；③ 目录任务 `/MT:4`（4x1GB，本地复制）通过 Tick 采样：进度 22% → 46% → 74% → 86% → 97% → 100%，实时速率随读计数变化。**真实双机（SMB 链路、接收端磁盘）复测待现场确认**；本机 SMB 元数据缓存参数只是本轮修复的根因佐证，之前双机不刷新现象来自用户反馈。
- 2026-12-29（第十二次）：
  - **目录任务 `/MT` 改为可配置**：界面「并发」下拉（1/2/4/8/16，默认 4，写入 `$script:MtThreads`），`Start-JobProc` 不再固定 `/MT:16`；选 1 时不加 `/MT`。背景：Halcon24.11 目录（11.22 GiB，含 3.97 GB + 7.94 GB 两个大压缩包）平均 38.1 MB/s，而 15.4 秒的 Halcon 12.0 目录（1.64 GiB、只有一个大文件）109.3 MB/s、单文件 TIA Portal 111.5 MB/s（1 Gbps 有线理论上限约 119 MiB/s，本机源盘 NVMe 实测读 2.3 GB/s），怀疑 `/MT:16` 多流并发写接收端磁盘导致掉速（未确认接收端盘型）。
  - **修正速率显示 + 新增进度/剩余**：旧版目录任务的速率列是「总大小÷已用时间」累计均值，启动瞬间虚高然后单调下降（用户看到的 1000→38），新任务又重新虚高。现在：单文件每秒探目标文件大小（实时速率 + `%` + 剩余）；目录每 5 秒探目标目录已写入总字节（两次采样增量算实时速率，未凑够两点显示 `-`；进度 `%` + 剩余大小，每 5 秒更新一次）。新增 `Format-ProgressText`；任务行改为 5 列：文件名 / 方向 / 速率 / 进度·剩余 / 状态（三栏比例 30/40/30，列宽调整，最低窗口宽 1220）。
  - **传输区右键菜单**：`停止（暂停，可继续）` / `继续传输` / `取消传输并从列表移除`。新增 `Invoke-JobListMouseDown`、`Invoke-JobMenuOpening`、`Invoke-WinStopJob`、`Invoke-WinResumeJob`、`Invoke-WinCancelJob`；停止=结束 robocopy 并置「已停止」（保留行、可继续）；继续后单文件自动 `/Z` 断点续传（`ResumeZ`），目录 `/E` 跳过已完成文件；取消=结束并移除行，调度器继续跑下一个。已结束的任务右键只提供移除记录。
  - 验证：语法 OK、`-SmokeTest` rc=0（`DROP_JOBS=1->2`、截图中 5 列与「并发 4」下拉显示正常）；隔离夹具（本地目录充当对端）验证：目录任务真实命令行带 `/MT:8`（`并发=1` 时无 `/MT`）；等待任务停止→已停止、继续→等待（目录 `resumeZ=False`）、菜单 Enabled 状态正确；取消后行与任务同步移除；停止运行中任务后状态保持已停止且不再自动重试；模拟目录任务写 2MB/0.5s，5 秒后进度显示 `20% · 剩 80.0 MB`、速率 `3.9 MB/s`。**真实双机（11 GB 大目录 + 接收端磁盘）未复测，接收端磁盘类型/写入瓶颈未确认**。
- 2026-12-29（第十一次）：
  - **修「中途切到 WiFi、切回直连后仍慢」**：现场日志显示 17:44:41 设备名解析成 `192.168.51.106`（WiFi），17:47:50 又解析回 `192.168.10.1`，但之后 Halcon 任务（Halcon24.11 文件夹内 3 个文件共约 11.1 GiB / 12.0 GB，另含「安装教程」子目录）实测仍在走 WLAN：逐秒采样 robocopy 读写 4.70/4.59/3.75/3.15 MB/s，WLAN 发送 4.84/4.69/3.88/3.32 MB/s，以太网发送 0.00 MB/s；另有 8MB 写入 `\\192.168.10.1\TransferIn` 的对照：以太网 0MB、WLAN 10.1MB（Windows SMB 客户端复用了到同一台机的 WiFi 会话）。同时确认 17:43:53 的「汇川更新库文件」（14 个文件 98.6MB / 25.2s）和 17:44:18 的「工业通讯测试」（90 个文件 32.1MB / 11.8s）已在变慢，早于 17:44:41 的 WiFi 切换。
  - **解析改为稳定优先有线**：`Resolve-HostToIp` 新增 `-ExtraIps` / `-PreferIp`，候选合并当前 IP、窗口生命周期内用过的 IP（`peer.KnownIps`）、`GetHostAddresses`、`Resolve-DnsName` 以及单独的 `Resolve-DnsName -LlmnrNetbiosOnly`（后者专门拿网线直连那头的链路本地名字，避免路由器 DNS 只给 WiFi 地址）；对每个候选测 TCP 445 并打分：「本机有线同网段可达 5 > 本机其他同网段可达 4 > 仅可达 2 > 有线同网段不可达 1」，`PreferIp` 同分 +0.5，保证优先网线直连且不随解析结果乱跳。
  - **路径可见性**：新增 `Get-LocalIPv4Info`（本机每个 IPv4 的网卡名/介质/速率/是否 802.3 有线）、`Test-IpInSubnet`（按前缀长度判断同网段）、`Get-RouteText`（把对端 IP 翻成「本机 有线 以太网 1 Gbps」/「本机 WiFi WLAN …」）。连接的「名称解析」日志、IP 切换日志、`Start-JobProc` 的每个任务开始日志都带路径说明；IP 切换时若还有「传输中」任务，日志明确提示「正在传输的 xxx 仍经旧地址传输（启动时已固定路径），新地址从下一个任务或重试开始生效」。
  - `Open-PeerWindow` 的 peer 增加 `KnownIps`；`Get-PeerRoot` 调用解析时传入 `KnownIps` 与当前 IP，并在切换/正常返回时记入 `KnownIps`。
  - 验证：语法 OK、`-SmokeTest` rc=0；隔离测试（抽取脚本里的真实函数执行）：`Test-IpInSubnet`（/24、/25 正反例）、`Get-RouteText`（`192.168.10.1`→「本机 有线 以太网 1 Gbps」、`192.168.51.106`→「本机 WiFi WLAN …」、未知地址原样返回）、`Resolve-HostToIp`（默认解析到 `192.168.10.1`；即使 `PreferIp=192.168.51.106` 仍选有线 `192.168.10.1`，耗时约 0.1~0.4s）、`Get-PeerRoot`（`peer.Ip=51.106` 切到 `10.1` 并输出路径日志与「运行中任务仍走旧地址」提示，第二次调用保持 `10.1` 不跳）。**双机实景未复测**。
- 2026-12-29（第十次）：
  - **修「传输中两端同时误报连接中断、速率还在变、过会界面假死」**：旧版 `Test-PeerAlive` 在后台读 SMB 共享里的心跳文件 `_peer\hb-*.json`，robocopy 把 SMB 打满时读取被拖慢，旧逻辑按「上次结果 + 经过时间」累加超过 20 秒即判离线；其实传输还在正常跑所以速率列继续变化。随后网络恢复分支又在 UI 线程同步调 `Connect-Share`（`net use`/`cmdkey`），SMB 卡住时界面直接假死，心跳计时器也停掉，对端于是也超时 → 两边互相误判。
  - **探活改为后台 TCP 445**：`TAProbe` 新增 `ProbeTcp/TryReadTcp`（线程池 + 1.2s 超时）；`Test-PeerAlive` 以 TCP 445 为准，连续 10 秒没有一次成功探测才判离线，SMB 忙/心跳文件读不动不再影响在线判定。
  - **后台重建 SMB 连接**：`TAProbe` 新增 `ConnectShare/TryReadConnect`（`WNetAddConnection2W`，线程池执行）；断网恢复和「解析到新 IP」都不再在 UI 线程调 `Connect-Share`。`Start-JobProc` 移除同步 `Directory.Exists` + `Connect-Share` 预检查（它也在 400ms UI 定时器里跑），恢复后等待任务延后 2 秒再启动，给后台重连留时间。
  - **目录任务不再实时递归探测目标大小**：旧版每 1.5 秒递归枚举一次对方目录算速率，大量零碎文件时把 SMB 打满、拖慢传输；现在只有单个文件每秒探测一次（一次 `FileInfo`），目录任务速率改用「总大小 ÷ 已用时间」均值兜底；断线期间停止探测。
  - 断线恢复时把状态行复位（传输中→「传输中」、排队→「等待」、待重试→2 秒后重启），避免恢复后还显示「网络中断/等待重连」。
  - 验证：语法 OK、`-SmokeTest` rc=0；TAProbe 隔离测试（TCP 445 可通/拒绝/超时非阻塞、后台 `ConnectShare` 坏共享返回错误不阻塞调用方、`ClearPrefix` 清理）；`Test-PeerAlive` 隔离测试（在线/宽限/超时离线/恢复）；临时夹具验证离线时排队任务不启动、离线 >45s 结束卡住的 robocopy、恢复后状态复位与 2 秒重启。整段真实双机断网续传仍需现场验收。
- 2026-12-29（第九次）：
  - **修「传输中网络断开，传输窗口直接退出」**：旧版 `Invoke-WinTick` 每 3 秒查对端心跳，超时就 `$W.Form.Close()` 关窗断连。改为**不关窗、进入断线重连状态**：记录 `Offline / OfflineSince`，窗口标题加「（连接中断，等待网络恢复…）」，任务状态显示「网络中断 / 等待重连」；心跳每 3 秒继续后台探测，恢复后自动 `Connect-Share` 重建 SMB 会话并把等待中的任务立刻续上。
  - **网络失败不计入重试上限**：退出码 ≥8 且当时处于断线状态 → 进入网络重试（`NetRetry` 计数、无上限），状态「等待重连」，断线期间不空跑 robocopy；恢复后立刻继续。非断线的失败仍按「失败自动重试」次数（默认 3）走。
  - 断线超过 45 秒 robocopy 仍不退出（卡在 SMB 请求上）→ 结束该 robocopy（标记 `KilledForOffline`），等恢复后重试；`Start-JobProc` 开跑前先确认共享根可访问，不可访问先重连凭据，仍不行就挂回「等待重连」3 秒后再试（不算失败）。
  - 单个**文件**任务在重试时（`Retry>0` 或 `NetRetry>0`）自动加 `/Z`，网络恢复后从断点接着传，不用从头重拷；目录任务仍靠 robocopy 跳过已完成文件。
  - 验证：语法 OK、`-SmokeTest` rc=0；临时副本隔离测试（本地目录充当对端）：离线时新任务/待重试任务都不启动且行显示「等待重连」、恢复后自动完成、窗口保持不关闭。
- 2026-12-29（第八次）：
  - **修「拖文件夹只传目录、不传文件」**：`Start-JobProc` 原来把 `文件夹名` 当成 robocopy 的第 3 个位置参数；该位置是**文件筛选器**，于是 robocopy 只复制「名字等于文件夹名」的文件，结果只建出目录树、文件全被筛掉。改为：目录任务源 = `父目录\文件夹名`、目标 = `目标目录\文件夹名`，不再传第 3 个参数（文件任务保持 `父目录 目标目录 文件名`）。push / pull（含重试）共用这段逻辑，一并修复。
  - 验证：用同一份目录结构实测对照——旧写法 `exit=0 files=0 dirs=2`（空目录），新写法 `exit=1 files=2`（a.txt、sub\b.txt 都在）；单文件形式回归正常；语法 OK、`-SmokeTest` rc=0。
- 2026-12-29（第七次）：
  - **修传输时界面卡死**：`Invoke-WinTick`（400ms 定时器）里原来同步查对端：每秒 `Get-PathBytes` 查目标路径字节数（目录是递归枚举，且走 SMB）、每 3 秒 `Test-PeerAlive` 查对端心跳（含 `Get-ChildItem` 对方 `_peer` 目录），传输把 SMB 打满时 UI 线程整段被拖住。新增 `TAProbe`（C# 线程池）：`ProbeSize/ProbeAlive` 只排队不等待，`TryReadSize/TryReadAlive` 读缓存快照，调用耗时实测 <2ms（对不可达 UNC 也是 ~1ms 返回）；`Invoke-WinTick` 的速率计算改为基于快照时间戳的增量（文件 1s / 目录 1.5s 一次，上次没回来不重复排队）；`Add-TransferJob` 里目录/远端路径的大小统计也放后台，不再在拖入时递归枚举；关窗时 `ClearPrefix` 清缓存。
  - 单文件且未勾 `/Z` 时 robocopy 加 `/J`（未缓冲 I/O，robocopy 自带说明推荐大文件用）。
  - 任务完成时主日志增加一行「用时 X 秒，平均 Y MB/s（日志：…）」，方便定位速度问题。
  - 验证：语法 OK、`-SmokeTest` rc=0（拖拽模拟与 256KB 样例传输正常）、临时副本隔离测试 TAProbe（文件/目录/心跳新鲜/名字不匹配回落扫目录/无文件/陈旧/重复排队/前缀清理/不可达地址不阻塞）全部符合预期。
- 2026-12-29（第六次）：
  - **修部署卡顿 40 秒 + 界面假死**：根因是整盘根 `icacls D:\ /grant admin:(OI)(CI)F` 触发 Windows 把继承权限自动传播到整个 D 盘；改为根 ACL 里已有该账号授权就直接跳过，没有则只给根目录加不继承的 `(F)`（不递归传播）。同时 `Initialize-Share` 每步实时 `Add-Log` + `DoEvents` 并标出慢步骤耗时（≥0.5s 显示耗时），防火墙检查/添加从 `Get-NetFirewallRule`/`New-NetFirewallRule` 换成 `netsh advfirewall`（免去 NetSecurity 模块首次加载）；监听/连接期间禁用按钮 + 忙碌光标 + `$script:Busy` 防重入。
  - **关闭/强制退出自动释放**：正常关闭主窗口（`FormClosing` → `Invoke-MainClosing`）停计时器、关三栏窗口并结束 robocopy、对所有对端 `net use /delete` + `cmdkey /delete`、删本机 `_peer` 文件、删除共享入口 `TransferIn`（账号保留）、写 `bye-<本机名>.json` 通知对端、删 `session.json`；关闭某个三栏窗口也会断该对端连接并通知对端。新增心跳 `_peer\hb-<主机名>.json`（每 2.5s，对端超 20s 判定离线自动关窗断开）、`bye-*.json` 处理（`Close-PeerByHost`）、`session.json` 会话状态 + 启动残留清理 `Invoke-StaleSessionCleanup`、隐藏守护进程 `Start-Watchdog`（首次监听/连接成功后启动，主进程被强杀后兜底清理）。
  - 自检：语法 OK、`-SmokeTest` rc=0（`DROP_JOBS=1->2` 正常）、内嵌守护脚本语法 OK、隔离测试了会话保存与异常退出清理逻辑（`_peer` 文件与 `session.json` 均被清理）。
- 2026-12-29（第五次）：
  - 输入历史：主窗口「连接对方」的名称/IP、账号、密码和「本机监听」的账号、密码改为下拉历史框（连接成功/监听成功自动记录到 `%APPDATA%\TransferAssistant\history.json`，每类最多 20 条）；下拉项自绘，右侧 `×` 用消息过滤器拦截点击，点一下删除该条；启动时自动带出最近一条。
  - 默认共享目录从 `D:\TransferIn` 改为整盘 `D:\`（共享名仍 `TransferIn`）；同名共享指向旧目录时自动重建；整盘根跳过 Defender 排除、NTFS 不递归 `/T`。
  - 主窗口分组标题/气泡提示补充说明：监听端账号密码 = 对方连入凭据；共享名 = 网络路径入口名。
  - 三栏窗口支持拖拽：左右文件列表选中的文件/文件夹可直接拖到中间传输区（左侧拖 = 推送到对方当前目录，右侧拖 = 拉取到本地当前目录），同时保留右键菜单；`Invoke-WinSend/Pull` 拆出 `Invoke-SendPaths/Invoke-PullPaths` 共用。
  - 自检新增模拟拖拽载荷走 `Invoke-DropTransfer` 的验证（`DROP_JOBS=1->2`），另用临时副本自动化验证历史下拉的 ✕ 删除/点选/落盘。
- 2026-12-29（第四次）：`Invoke-WatchTick` 回连失败加 15 秒冷却（同一对端 15 秒内只试一次，不再每 tick 刷屏），去掉「失败就永久标记该对端」的做法；处理完/已开窗的握手文件直接删除并记签名，避免关掉三栏窗口后被旧握手文件反复重新弹出。
- 2026-12-29（第三次）：修复 `Connect-Share` 在 `ErrorActionPreference=Stop` 下 `net use /delete` 无旧连接时 stderr 被当成终止异常导致「连接出错：找不到网络连接。」的 bug；`net use` 失败信息去掉 PowerShell 排版垃圾只留「发生系统错误 N。 xxx」；写删探针改用 .NET `File.Delete`。
- 2026-12-29（第二次）：`Get-LocalIPv4` 只取网卡 Up 且 Preferred 的地址、有线(802.3)排前；监听成功后多 IP 时逐个打印「填法」；`Resolve-HostToIp` 解析出多个 IP 时，按「同网段且 445 可达 → 任意 445 可达 → 同网段 → 首个」选一个，避免双网卡时误选 WiFi 地址。
- 2026-12-29：默认账号/密码改为 `admin` / `1`（`TransferAssistant.ps1` 的脚本默认值 + 界面「本机监听」「连接对方」输入框、`01-Setup-Receiver.ps1`、`05-Connect-Share.ps1`、`RobocopyGUI.ps1` 同步改）。
- 2026-12-29：重写 UI 层事件架构（事件只做转发，逻辑全在脚本级函数 + 控件 `Tag` 传上下文）。修复「开始监听」空引用异常，同时修掉同源的右键传输/拉取、分栏返回/上级/刷新、`/Z` 开关、失败重试调度、清空队列、网络设置页按钮失灵；修复 `Open-PeerWindow` 返回值被 `ColumnStyles.Add` 污染导致拿不到窗口对象的问题；修复 `Get-LocalIPv4` 只返回 1 个 IP 时 `$ips[0]` 取成首字符的问题。

## 注意

- 共享只授权给专用账号 `admin`（不再用 `Everyone`），默认密码是脚本里写的 `1`，**建议改成自己的**：`-SmbPassword '你的密码'`，或直接在界面里改。仍只建议用于网线直连/可信局域网。
- ⚠️ 若本机**原本就存在**名为 `admin` 的本地账号，点「开始监听」会把它当成传输账号并**把密码重置成界面里填的值**（默认 `1`），日志里会打一行「[警告] 本地账号 admin 原本就存在…」。本机已有 `admin` 账号又不想被改密码的话，把界面账号换成别的（如 `transfer`）。
- 防火墙规则放行的是 TCP 445 的任意配置文件（直连网络常被识别成“公用网络”，只放行“专用”会连不上）。
- Win11 24H2 默认启用 SMB 签名，会有一点性能开销，不建议关。
- 杀毒实时扫描是小文件场景的大头开销，所以 01 脚本里顺手做了 Defender 排除（`-SkipDefenderExclusion` 可跳过）。
- 同一台机同时接着 WiFi 和网线直连时，**不要让程序连到 WiFi 那个 IP**（哪怕它能通）：Windows 的 SMB 客户端对同一台服务器有会话/通道复用，一旦建立了到这台机的 WiFi SMB 会话，之后即使 UNC 写的是直连 IP，数据也可能继续走 WiFi，直到关闭程序断开所有句柄。新版解析已固定优先有线直连，并会在每个任务开始日志里写明「经 x.x.x.x（本机 有线/ WiFi）」。
