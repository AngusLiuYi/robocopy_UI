#Requires -Version 5.1
<#
.SYNOPSIS
    传输助手（TCP 助手风格）：点监听自动部署 SMB 共享并开放，点连接输入对方设备名/账号/密码测试联通，
    连通后弹出三栏窗口：本机文件浏览器 | 传输详情（文件名/方向/速率/状态） | 对方文件浏览器（自绘资源管理器风格）。
    右键本地文件 -> 传输到对方当前目录；右键对方文件 -> 拉取到本地当前目录。
    传输内核仍是 Windows SMB + robocopy（/MT 多线程 + 自动重试 + 日志），不做自定义协议。
    设备名输入时内部自动解析成 IP 传输（每次开始/重试都会重新解析），界面与日志保留设备名。
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\TransferAssistant.ps1
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\TransferAssistant.ps1 -SmokeTest   # 仅渲染自检并截图
#>
param(
    [switch]$SmokeTest,
    [switch]$UiTest
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
[System.Windows.Forms.Application]::EnableVisualStyles()

# ComboBox 的下拉列表是独立子窗口，鼠标点击不会触发 ComboBox 的 MouseDown；
# 用消息过滤器截获下拉列表的 WM_LBUTTONDOWN：点在右侧 ✕ 区域就删除该条历史记录。
if (-not ('TAComboHit' -as [type])) {
    Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System', 'System.Core' -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class TAComboHit {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    public struct COMBOBOXINFO {
        public int cbSize; public RECT rcItem; public RECT rcButton; public int stateButton;
        public IntPtr hwndCombo; public IntPtr hwndItem; public IntPtr hwndList;
    }
    [DllImport("user32.dll")] public static extern bool GetComboBoxInfo(IntPtr hwndCombo, ref COMBOBOXINFO info);
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT r);
    public static IntPtr GetListHwnd(IntPtr combo) {
        COMBOBOXINFO ci = new COMBOBOXINFO();
        ci.cbSize = Marshal.SizeOf(typeof(COMBOBOXINFO));
        if (!GetComboBoxInfo(combo, ref ci)) return IntPtr.Zero;
        return ci.hwndList;
    }
    public static int GetClientWidth(IntPtr h) { RECT r; if (!GetClientRect(h, out r)) return 0; return r.Right - r.Left; }
    public static int HitItem(IntPtr listHwnd, int x, int y) {
        if (listHwnd == IntPtr.Zero) return -1;
        IntPtr lp = (IntPtr)((y << 16) | (x & 0xFFFF));
        IntPtr r = SendMessage(listHwnd, 0x01A9, IntPtr.Zero, lp);
        long v = r.ToInt64();
        if (((v >> 16) & 1) == 1) return -1;
        return (int)(v & 0xFFFF);
    }
}

public class TAComboFilter : IMessageFilter {
    public static Func<IntPtr, int, int, bool> OnDown;
    public bool PreFilterMessage(ref Message m) {
        if (m.Msg == 0x0201) {
            var cb = OnDown;
            if (cb != null) {
                long lp = m.LParam.ToInt64();
                int x = (int)(lp & 0xFFFF);
                int y = (int)((lp >> 16) & 0xFFFF);
                try { if (cb(m.HWnd, x, y)) return true; } catch { }
            }
        }
        return false;
    }
}
'@
}

# 后台探测线程池：所有 SMB/UNC 上的文件大小的查询、心跳文件的检查都放到线程池执行，
# UI 线程只读缓存结果（毫秒级、不阻塞）。之前这些查询直接在 WinForms 定时器里同步跑，
# 传输把 SMB 打满时（大文件写入占用 SMB2 credit / 目录递归枚举）界面会整段卡死。
if (-not ('TAProbe' -as [type])) {
    Add-Type -ReferencedAssemblies 'System', 'System.Core' -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading;

public static class TAProbe {
    class SizeEntry {
        public long Bytes;
        public long AtTicks;      // 采样完成时刻（UTC Ticks）
        public bool HasValue;
        public int Running;       // 1 = 后台正在跑，此时不再重复安排
    }
    class AliveEntry {
        public double AgeSec = -1; // 心跳文件距今秒数；-1 = 没找到心跳文件
        public long AtTicks;
        public bool HasValue;
        public int Running;
    }
    class TcpEntry {
        public bool Alive;
        public long AtTicks;
        public bool HasValue;
        public int Running;
    }
    class ConnEntry {
        public bool Ok;
        public string Message = "";
        public long AtTicks;
        public bool HasValue;
        public int Running;
    }
    static readonly object _lock = new object();
    static readonly Dictionary<string, SizeEntry> _size = new Dictionary<string, SizeEntry>();
    static readonly Dictionary<string, AliveEntry> _alive = new Dictionary<string, AliveEntry>();
    static readonly Dictionary<string, TcpEntry> _tcp = new Dictionary<string, TcpEntry>();
    static readonly Dictionary<string, ConnEntry> _conn = new Dictionary<string, ConnEntry>();

    // 安排一次后台大小探测（文件：FileInfo.Length；目录：递归累加，慢但在后台，不卡界面）
    public static void ProbeSize(string key, string path, bool isDir) {
        SizeEntry e;
        lock (_lock) {
            if (!_size.TryGetValue(key, out e)) { e = new SizeEntry(); _size[key] = e; }
            if (e.Running == 1) return;
            e.Running = 1;
        }
        ThreadPool.QueueUserWorkItem(delegate {
            long bytes = 0;
            try {
                if (isDir) {
                    if (Directory.Exists(path)) {
                        try {
                            foreach (string f in Directory.EnumerateFiles(path, "*", SearchOption.AllDirectories)) {
                                try { FileInfo fi = new FileInfo(f); if (fi.Exists) bytes += fi.Length; } catch { }
                            }
                        } catch { }
                    }
                } else {
                    try { FileInfo fi = new FileInfo(path); if (fi.Exists) bytes = fi.Length; } catch { }
                }
            } catch { }
            lock (_lock) {
                e.Bytes = bytes;
                e.HasValue = true;
                e.AtTicks = DateTime.UtcNow.Ticks;
                e.Running = 0;
            }
        });
    }

    public static bool TryReadSize(string key, out long bytes, out long atTicks, out bool hasValue, out bool running) {
        bytes = 0; atTicks = 0; hasValue = false; running = false;
        lock (_lock) {
            SizeEntry e;
            if (!_size.TryGetValue(key, out e)) return false;
            bytes = e.Bytes; atTicks = e.AtTicks; hasValue = e.HasValue; running = (e.Running == 1);
            return true;
        }
    }

    // 读本地进程（robocopy）的 IO 计数：ReadTransferCount 就是本轮累计读出的字节数。
    // 为什么不用远端文件/目录大小：Windows SMB 客户端的目录/文件信息缓存默认 10 秒
    // （DirectoryCacheLifetime / FileInfoCacheLifetime = 10），每秒去问 \\对端\... 文件大小
    // 拿到的还是 10 秒前的旧值，小文件传完前看不到变化、大文件像卡住；而且递归枚举远端目录还会抢带宽。
    // robocopy 是本地子进程，读它的 IO 计数是本机 API（微秒级），实时、准确、完全不碰 SMB。
    [StructLayout(LayoutKind.Sequential)]
    struct IO_COUNTERS {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessIoCounters(IntPtr h, out IO_COUNTERS c);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    public static bool ReadIo(int pid, out long readBytes, out long writeBytes) {
        readBytes = 0; writeBytes = 0;
        if (pid <= 0) return false;
        IntPtr h = OpenProcess(0x1000, false, pid);   // PROCESS_QUERY_LIMITED_INFORMATION
        if (h == IntPtr.Zero) h = OpenProcess(0x0400, false, pid); // PROCESS_QUERY_INFORMATION
        if (h == IntPtr.Zero) return false;
        try {
            IO_COUNTERS c;
            if (!GetProcessIoCounters(h, out c)) return false;
            readBytes = (long)c.ReadTransferCount;
            writeBytes = (long)c.WriteTransferCount;
            return true;
        } catch { return false; } finally { CloseHandle(h); }
    }

    // 安排一次后台心跳检查：先看 hb-<名字>.json；按 IP 连接时名字可能不是设备名，再到 _peer 目录里找最新的 hb-*.json
    public static void ProbeAlive(string key, string hbFile, string peerDir) {
        AliveEntry e;
        lock (_lock) {
            if (!_alive.TryGetValue(key, out e)) { e = new AliveEntry(); _alive[key] = e; }
            if (e.Running == 1) return;
            e.Running = 1;
        }
        ThreadPool.QueueUserWorkItem(delegate {
            double age = -1;
            DateTime nowUtc = DateTime.UtcNow;
            try {
                FileInfo fi = new FileInfo(hbFile);
                if (fi.Exists) {
                    age = (nowUtc - fi.LastWriteTimeUtc).TotalSeconds;
                } else if (!string.IsNullOrEmpty(peerDir)) {
                    DateTime best = DateTime.MinValue;
                    bool any = false;
                    try {
                        foreach (string f in Directory.EnumerateFiles(peerDir, "hb-*.json")) {
                            try {
                                FileInfo f2 = new FileInfo(f);
                                if (f2.Exists && f2.LastWriteTimeUtc > best) { best = f2.LastWriteTimeUtc; any = true; }
                            } catch { }
                        }
                    } catch { }
                    if (any) age = (nowUtc - best).TotalSeconds;
                }
            } catch { }
            lock (_lock) {
                e.AgeSec = age;
                e.AtTicks = DateTime.UtcNow.Ticks;
                e.HasValue = true;
                e.Running = 0;
            }
        });
    }

    public static bool TryReadAlive(string key, out double ageSec, out long atTicks, out bool hasValue, out bool running) {
        ageSec = -1; atTicks = 0; hasValue = false; running = false;
        lock (_lock) {
            AliveEntry e;
            if (!_alive.TryGetValue(key, out e)) return false;
            ageSec = e.AgeSec; atTicks = e.AtTicks; hasValue = e.HasValue; running = (e.Running == 1);
            return true;
        }
    }

    // 安排一次后台 TCP 445 探活（只测链路/端口，不碰 SMB 会话与共享文件，robocopy 再忙也不影响）
    public static void ProbeTcp(string key, string host, int port, int timeoutMs) {
        TcpEntry e;
        lock (_lock) {
            if (!_tcp.TryGetValue(key, out e)) { e = new TcpEntry(); _tcp[key] = e; }
            if (e.Running == 1) return;
            e.Running = 1;
        }
        ThreadPool.QueueUserWorkItem(delegate {
            bool ok = false;
            try {
                using (TcpClient c = new TcpClient()) {
                    IAsyncResult ar = c.BeginConnect(host, port, null, null);
                    if (ar.AsyncWaitHandle.WaitOne(timeoutMs)) {
                        try { c.EndConnect(ar); ok = c.Connected; } catch { ok = false; }
                    }
                }
            } catch { }
            lock (_lock) {
                e.Alive = ok;
                e.HasValue = true;
                e.AtTicks = DateTime.UtcNow.Ticks;
                e.Running = 0;
            }
        });
    }

    public static bool TryReadTcp(string key, out bool alive, out long atTicks, out bool hasValue, out bool running) {
        alive = false; atTicks = 0L; hasValue = false; running = false;
        lock (_lock) {
            TcpEntry e;
            if (!_tcp.TryGetValue(key, out e)) return false;
            alive = e.Alive; atTicks = e.AtTicks; hasValue = e.HasValue; running = (e.Running == 1);
            return true;
        }
    }

    // 后台重建 SMB 连接（WNetAddConnection2W）：断网恢复后调用，绝不占用 UI 线程
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct NETRESOURCE {
        public int dwScope;
        public int dwType;
        public int dwDisplayType;
        public int dwUsage;
        public string lpLocalName;
        public string lpRemoteName;
        public string lpComment;
        public string lpProvider;
    }
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    static extern int WNetAddConnection2W(ref NETRESOURCE lpNetResource, string lpPassword, string lpUsername, int dwFlags);
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    static extern int WNetCancelConnection2W(string lpName, int dwFlags, bool fForce);

    public static void ConnectShare(string key, string remote, string user, string pwd) {
        ConnEntry e;
        lock (_lock) {
            if (!_conn.TryGetValue(key, out e)) { e = new ConnEntry(); _conn[key] = e; }
            if (e.Running == 1) return;
            e.Running = 1;
            e.HasValue = false;
        }
        ThreadPool.QueueUserWorkItem(delegate {
            bool ok = false;
            string msg = "";
            try {
                try { WNetCancelConnection2W(remote, 0, true); } catch { }
                NETRESOURCE nr = new NETRESOURCE();
                nr.dwType = 1; // RESOURCETYPE_DISK
                nr.lpRemoteName = remote;
                int rc = WNetAddConnection2W(ref nr, pwd, user, 0);
                if (rc == 0) {
                    ok = Directory.Exists(remote);
                    if (!ok) msg = "连接返回成功但共享路径不可访问";
                } else {
                    msg = "WNetAddConnection2 返回 " + rc;
                }
            } catch (Exception ex) { msg = ex.Message; }
            lock (_lock) {
                e.Ok = ok;
                e.Message = msg ?? "";
                e.HasValue = true;
                e.AtTicks = DateTime.UtcNow.Ticks;
                e.Running = 0;
            }
        });
    }

    public static bool TryReadConnect(string key, out bool ok, out long atTicks, out bool hasValue, out bool running, out string message) {
        ok = false; atTicks = 0L; hasValue = false; running = false; message = "";
        lock (_lock) {
            ConnEntry e;
            if (!_conn.TryGetValue(key, out e)) return false;
            ok = e.Ok; atTicks = e.AtTicks; hasValue = e.HasValue; running = (e.Running == 1); message = e.Message ?? "";
            return true;
        }
    }

    // 窗口关闭时清掉该窗口名下所有探测缓存
    public static void ClearPrefix(string prefix) {
        if (string.IsNullOrEmpty(prefix)) return;
        lock (_lock) {
            List<string> ks = new List<string>(_size.Keys);
            foreach (string k in ks) if (k.StartsWith(prefix, StringComparison.Ordinal)) _size.Remove(k);
            ks = new List<string>(_alive.Keys);
            foreach (string k in ks) if (k.StartsWith(prefix, StringComparison.Ordinal)) _alive.Remove(k);
            ks = new List<string>(_tcp.Keys);
            foreach (string k in ks) if (k.StartsWith(prefix, StringComparison.Ordinal)) _tcp.Remove(k);
            ks = new List<string>(_conn.Keys);
            foreach (string k in ks) if (k.StartsWith(prefix, StringComparison.Ordinal)) _conn.Remove(k);
        }
    }
}
'@
}

# UI 层面的兜底：事件里再出异常也写日志，不弹 .NET 那个“未经处理的异常”框
try {
    [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
    [System.Windows.Forms.Application]::add_ThreadException({
        param($s, $e)
        try {
            $ex = $e.Exception
            if (-not $ex) { $ex = $e }
            Add-Log ("UI 未处理异常：" + $ex.Message + " @ " + $ex.StackTrace)
        } catch { }
    })
} catch { }

# ---------------- 全局状态 ----------------
# 注意：PowerShell 事件脚本块只在脚本作用域解析变量，看不到函数局部变量。
# 因此所有事件处理都写成“转发到脚本级函数 + 通过控件 Tag 传状态”，逻辑里不再依赖函数局部变量。
$script:SmokeMode = [bool]$SmokeTest
$script:UiTestMode = [bool]$UiTest

$script:Listening = $false
$script:ShareReady = $false
$script:SharePath = 'D:\'
$script:ShareName = 'TransferIn'
$script:SmbUser = 'admin'
$script:SmbPwd = '1'
$script:Port = 445
$script:UseRestartable = $false     # 断点续传 /Z 开关（界面勾选后同步到这里）
$script:MtThreads = 4               # 目录任务 robocopy /MT 并发线程数（界面下拉选择，默认 4）
$script:PeerWindows = @{}
$script:WatchAttempts = @{}      # 握手回连失败冷却：对端 IP -> 上次尝试时间
$script:HandledHandshakes = @{}  # 已处理过的握手签名，防同一份握手反复弹窗
$script:Peers = @{}              # 已连接对端：ip -> @{ Host; Ip; Share }（退出清理 / 强杀恢复用）
$script:HeartbeatTimer = $null
$script:Cleaning = $false        # 退出清理中标记（防止重复清理）
$script:Busy = $false            # 正在部署/连接中（防重入）
$script:WatchdogStarted = $false
$script:SessionFile = Join-Path $env:APPDATA 'TransferAssistant\session.json'   # 会话状态：异常退出后下次启动据此清理
$script:LogBox = $null
$script:WatchTimer = $null
$script:LogDir = Join-Path $env:TEMP 'TransferAssistant\logs'
$script:LogFile = Join-Path $script:LogDir 'assistant.log'
$script:History = @{ hosts = @(); users = @(); pwds = @() }   # 输入历史（连接对方用过的 IP/名称、账号、密码）
$script:HistoryFile = Join-Path $env:APPDATA 'TransferAssistant\history.json'
$script:HistCombos = New-Object System.Collections.ArrayList  # 绑定到历史的 ComboBox：@{ Combo=..; Kind='hosts'|'users'|'pwds' }
$script:HistFilter = $null
$script:Main = $null                # 主窗口控件上下文
$script:NetDlg = $null              # 网络设置对话框上下文
$script:LastWinCtx = $null          # 最近一次打开的三栏窗口上下文（自检用）

if (-not (Test-Path -LiteralPath $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null }

# ---------------- 小工具 ----------------
function Add-Log {
    param([string]$Msg)
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Msg
    if ($script:LogBox) {
        try { $script:LogBox.AppendText($line + "`r`n") } catch { }
    }
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
}

# ---------------- 输入历史（IP/账号/密码下拉记忆；下拉项右侧 ✕ 点一下删掉该条） ----------------
function Initialize-History {
    $h = @{ hosts = @(); users = @(); pwds = @() }
    try {
        if (Test-Path -LiteralPath $script:HistoryFile) {
            $raw = Get-Content -LiteralPath $script:HistoryFile -Raw -Encoding UTF8
            if ($raw) {
                $j = $raw | ConvertFrom-Json
                foreach ($k in @('hosts', 'users', 'pwds')) {
                    $v = $j.$k
                    if ($null -ne $v) { $h[$k] = @($v | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
                }
            }
        }
    } catch { }
    $script:History = $h
}

function Save-History {
    try {
        $dir = Split-Path -Parent $script:HistoryFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $script:History | ConvertTo-Json | Set-Content -LiteralPath $script:HistoryFile -Encoding UTF8
    } catch { Add-Log ("保存输入历史失败：" + $_.Exception.Message) }
}

function Sync-HistoryCombos {
    param([string]$Kind = '')
    foreach ($hc in $script:HistCombos) {
        if ($Kind -and $hc.Kind -ne $Kind) { continue }
        $c = $hc.Combo
        if (-not $c -or $c.IsDisposed) { continue }
        $txt = $c.Text
        $c.BeginUpdate()
        try {
            $c.Items.Clear()
            foreach ($v in @($script:History[$hc.Kind])) { [void]$c.Items.Add([string]$v) }
        } finally { $c.EndUpdate() }
        $c.Text = $txt
    }
}

function Add-History {
    param([ValidateSet('hosts', 'users', 'pwds')][string]$Kind, [string]$Value)
    $v = ("$Value").Trim()
    if (-not $v) { return }
    $list = New-Object System.Collections.ArrayList
    foreach ($x in @($script:History[$Kind])) { if ([string]$x -ne $v) { [void]$list.Add([string]$x) } }
    $list.Insert(0, $v)
    while ($list.Count -gt 20) { $list.RemoveAt($list.Count - 1) }
    $script:History[$Kind] = @($list)
    Save-History
    Sync-HistoryCombos -Kind $Kind
}

function Remove-HistoryItem {
    param([ValidateSet('hosts', 'users', 'pwds')][string]$Kind, [string]$Value)
    $script:History[$Kind] = @(@($script:History[$Kind]) | Where-Object { [string]$_ -ne $Value })
    Save-History
    foreach ($hc in $script:HistCombos) {
        if ($hc.Kind -ne $Kind) { continue }
        $c = $hc.Combo
        if (-not $c -or $c.IsDisposed) { continue }
        for ($i = $c.Items.Count - 1; $i -ge 0; $i--) {
            if ([string]$c.Items[$i] -eq $Value) { $c.Items.RemoveAt($i) }
        }
    }
}

function Invoke-HistoryDrawItem {
    param($s, $e)
    if ($e.Index -lt 0) { return }
    try {
        if ($e.Index -ge $s.Items.Count) { return }
        $txt = [string]$s.Items[$e.Index]
        $b = $e.Bounds
        $g = $e.Graphics
        $sel = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
        $bg = if ($sel) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.Color]::White }
        $fg = if ($sel) { [System.Drawing.SystemColors]::HighlightText } else { [System.Drawing.Color]::Black }
        $brBg = New-Object System.Drawing.SolidBrush($bg)
        $brFg = New-Object System.Drawing.SolidBrush($fg)
        $brX = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(150, 150, 150))
        try {
            $g.FillRectangle($brBg, $b)
            $sf = New-Object System.Drawing.StringFormat
            $sf.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
            $sf.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
            $rect = New-Object System.Drawing.RectangleF(($b.X + 4), $b.Y, ($b.Width - 26), $b.Height)
            $g.DrawString($txt, $s.Font, $brFg, $rect, $sf)
            $sfx = New-Object System.Drawing.StringFormat
            $sfx.Alignment = [System.Drawing.StringAlignment]::Center
            $sfx.LineAlignment = [System.Drawing.StringAlignment]::Center
            $xrect = New-Object System.Drawing.RectangleF(($b.Right - 22), $b.Y, 18, $b.Height)
            $g.DrawString('×', $s.Font, $brX, $xrect, $sfx)
        } finally {
            $brBg.Dispose(); $brFg.Dispose(); $brX.Dispose()
        }
    } catch { }
}

# 消息过滤器回调：鼠标按在某个历史下拉列表上时，判断是不是点在右侧 ✕ 区域
function Invoke-HistoryListClick {
    param([IntPtr]$Hwnd, [int]$X, [int]$Y)
    try {
        foreach ($hc in $script:HistCombos) {
            $c = $hc.Combo
            if (-not $c -or $c.IsDisposed -or -not $c.IsHandleCreated) { continue }
            $lh = [TAComboHit]::GetListHwnd($c.Handle)
            if ($lh -ne $Hwnd) { continue }
            $w = [TAComboHit]::GetClientWidth($Hwnd)
            if ($w -le 0) { return $false }
            if ($X -ge ($w - 24)) {
                $idx = [TAComboHit]::HitItem($Hwnd, $X, $Y)
                if ($idx -ge 0 -and $idx -lt $c.Items.Count) {
                    $val = [string]$c.Items[$idx]
                    try { Remove-HistoryItem -Kind $hc.Kind -Value $val | Out-Null } catch { }
                    return $true
                }
            }
            return $false
        }
    } catch { }
    return $false
}

function Initialize-HistoryFilter {
    if (-not ('TAComboFilter' -as [type])) { return }
    [TAComboFilter]::OnDown = [Func[IntPtr, int, int, bool]]{ param($h, $x, $y) [bool](Invoke-HistoryListClick -Hwnd $h -X $x -Y $y) }
    $script:HistFilter = New-Object TAComboFilter
    [System.Windows.Forms.Application]::AddMessageFilter($script:HistFilter)
}

function New-HistoryCombo {
    param(
        [ValidateSet('hosts', 'users', 'pwds')][string]$Kind,
        [string]$Default = '',
        [int]$X = 0, [int]$Y = 0, [int]$W = 160, [int]$H = 24
    )
    $c = New-Object System.Windows.Forms.ComboBox
    $c.Location = New-Object System.Drawing.Point($X, $Y)
    $c.Size = New-Object System.Drawing.Size($W, $H)
    $c.DropDownStyle = 'DropDown'
    $c.DrawMode = 'OwnerDrawFixed'
    $c.ItemHeight = 22
    $c.MaxDropDownItems = 12
    $c.IntegralHeight = $false
    foreach ($v in @($script:History[$Kind])) { [void]$c.Items.Add([string]$v) }
    if ($c.Items.Count -gt 0) { $c.Text = [string]$c.Items[0] } elseif ($Default) { $c.Text = $Default }
    $c.Add_DrawItem({ param($s, $e) Invoke-HistoryDrawItem $s $e })
    [void]$script:HistCombos.Add(@{ Combo = $c; Kind = $Kind })
    return $c
}

function Get-LocalIPv4 {
    $ips = @()
    try {
        # 只取网卡 Up 且地址 Preferred 的；有线(802.3)排前面，避免多网卡时先给出 WiFi 地址
        $upIdx = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } | Select-Object -ExpandProperty ifIndex)
        $wiredIdx = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.MediaType -eq '802.3' } | Select-Object -ExpandProperty ifIndex)
        $rows = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object {
                $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and
                ($_.AddressState -eq 'Preferred' -or -not $_.AddressState) -and
                ($upIdx.Count -eq 0 -or $upIdx -contains $_.InterfaceIndex)
            })
        $wired = @($rows | Where-Object { $wiredIdx -contains $_.InterfaceIndex } | ForEach-Object { $_.IPAddress })
        $others = @($rows | Where-Object { $wiredIdx -notcontains $_.InterfaceIndex } | ForEach-Object { $_.IPAddress })
        $ips = @($wired + $others | Select-Object -Unique)
    } catch { }
    if ($ips.Count -eq 0) {
        try {
            $ips = @([System.Net.Dns]::GetHostAddresses($env:COMPUTERNAME) |
                Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
                ForEach-Object { $_.IPAddressToString })
        } catch { }
    }
    return $ips
}

function Get-BestLocalIP {
    param([string]$PeerIp)
    $ips = @(Get-LocalIPv4)
    if ($PeerIp -and $PeerIp -match '^(\d+)\.(\d+)\.(\d+)\.\d+$') {
        $pfx = '{0}.{1}.{2}.' -f $Matches[1], $Matches[2], $Matches[3]
        foreach ($ip in $ips) { if ($ip.StartsWith($pfx)) { return $ip } }
    }
    if ($ips.Count -gt 0) { return $ips[0] }
    return $null
}

function Resolve-PeerName {
    param([string]$Server)
    try {
        $h = [System.Net.Dns]::GetHostEntry($Server).HostName
        if ($h) { return ($h.Split('.')[0]) }
    } catch { }
    return $Server
}

# 本机 IPv4 明细（含网卡介质/速率）：用来判断某个对端 IP 在本机走的是有线还是 WiFi
function Get-LocalIPv4Info {
    $res = @()
    try {
        $ad = @{}
        foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) { $ad[[int]$a.ifIndex] = $a }
        foreach ($r in @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
            $ip = [string]$r.IPAddress
            if (-not $ip -or $ip -like '127.*' -or $ip -like '169.254.*') { continue }
            if ($r.AddressState -and [string]$r.AddressState -ne 'Preferred') { continue }
            $a = $ad[[int]$r.InterfaceIndex]
            if ($a -and $a.Status -ne 'Up') { continue }
            $res += [pscustomobject]@{
                IP        = $ip
                Prefix    = [int]$r.PrefixLength
                IfIndex   = [int]$r.InterfaceIndex
                Alias     = if ($r.InterfaceAlias) { [string]$r.InterfaceAlias } elseif ($a) { [string]$a.Name } else { '' }
                Media     = if ($a) { [string]$a.MediaType } else { '' }
                LinkSpeed = if ($a) { [string]$a.LinkSpeed } else { '' }
                Wired     = [bool]($a -and $a.MediaType -eq '802.3')
            }
        }
    } catch { }
    return $res
}

function Test-IpInSubnet {
    param([string]$Ip, [string]$NetIp, [int]$Prefix)
    try {
        $a = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
        $b = [System.Net.IPAddress]::Parse($NetIp).GetAddressBytes()
        if ($a.Length -ne 4 -or $b.Length -ne 4 -or $Prefix -le 0) { return $false }
        if ($Prefix -gt 32) { $Prefix = 32 }
        $full = [int][Math]::Floor($Prefix / 8)
        for ($i = 0; $i -lt $full; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
        $rem = $Prefix % 8
        if ($rem -gt 0) {
            $mask = (0xFF -shl (8 - $rem)) -band 0xFF
            if (($a[$full] -band $mask) -ne ($b[$full] -band $mask)) { return $false }
        }
        return $true
    } catch { return $false }
}

# 日志用：把对端 IP 翻译成「本机走哪块网卡（有线/WiFi、速率）」，一眼看出当前是网线直连还是 WiFi
function Get-RouteText {
    param([string]$RemoteIp)
    if (-not $RemoteIp) { return '' }
    try {
        $hit = $null
        foreach ($x in @(Get-LocalIPv4Info)) {
            if (Test-IpInSubnet -Ip $RemoteIp -NetIp $x.IP -Prefix $x.Prefix) {
                if (-not $hit -or ($x.Wired -and -not $hit.Wired)) { $hit = $x }
            }
        }
        if ($hit) {
            $kind = if ($hit.Wired) { '有线' } else { 'WiFi' }
            $nm = if ($hit.Alias) { $hit.Alias } else { $hit.Media }
            $sp = if ($hit.LinkSpeed) { ' ' + $hit.LinkSpeed } else { '' }
            return ("{0}（本机 {1} {2}{3}）" -f $RemoteIp, $kind, $nm, $sp)
        }
    } catch { }
    return $RemoteIp
}

# 设备名 -> IPv4：界面/日志里保留设备名，底层 UNC 和 TCP 一律用解析出的 IP
# 同一台机常同时有 WiFi 和网线直连两个 IP，主机名的解析结果会来回变（路由器 DNS 给 WiFi 地址，
# mDNS/LLMNR 给直连地址）。所以这里把所有已知 IP 合并成候选，按「TCP 445 可达 + 是否本机有线同网段」打分：
# 有线同网段可达 > 其他同网段可达 > 其他可达；同分时优先保持当前 IP（PreferIp），不跟着解析结果乱跳。
function Resolve-HostToIp {
    param([string]$Name, [int]$TimeoutMs = 2500, [string[]]$ExtraIps = @(), [string]$PreferIp = '')
    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    $n = $Name.Trim().TrimStart('\').TrimEnd('\')
    if ($n -match '^\d{1,3}(\.\d{1,3}){3}$') { return $n }
    $raw = New-Object System.Collections.ArrayList
    foreach ($x in @($ExtraIps)) {
        $s = [string]$x
        if ($s -match '^\d{1,3}(\.\d{1,3}){3}$') { [void]$raw.Add($s) }
    }
    try {
        foreach ($x in @([System.Net.Dns]::GetHostAddresses($n))) {
            if ($x.AddressFamily -eq 'InterNetwork') { [void]$raw.Add($x.IPAddressToString) }
        }
    } catch { }
    try {
        foreach ($x in @(Resolve-DnsName -Name $n -Type A -ErrorAction Stop)) {
            if ($x.IPAddress) { [void]$raw.Add([string]$x.IPAddress) }
        }
    } catch { }
    # 单独再查一次 LLMNR/mDNS：路由器的 DNS 往往只登记了 WiFi 地址，而网线直连那头只能靠链路本地解析拿到；
    # 不单独查的话，GetHostAddresses 有时只返回先到的 DNS 应答，候选里就缺了直连 IP
    try {
        foreach ($x in @(Resolve-DnsName -Name $n -Type A -LlmnrNetbiosOnly -ErrorAction Stop)) {
            if ($x.IPAddress) { [void]$raw.Add([string]$x.IPAddress) }
        }
    } catch { }
    $cand = @($raw | Where-Object { $_ -and $_ -notlike '127.*' -and $_ -notlike '169.254.*' } | Select-Object -Unique)
    if ($cand.Count -eq 0) {
        try {
            $ping = New-Object System.Net.NetworkInformation.Ping
            $reply = $ping.Send($n, $TimeoutMs)
            if ($reply -and $reply.Status -eq 'Success' -and $reply.Address) { $cand = @($reply.Address.IPAddressToString) }
            $ping.Dispose()
        } catch { }
    }
    if ($cand.Count -eq 0) { return $null }
    if ($cand.Count -eq 1) { return $cand[0] }

    $locals = @(Get-LocalIPv4Info)
    $best = $null; $bestScore = -100000
    foreach ($ip in $cand) {
        $reach = $false
        try { $reach = Test-TcpPort -Server $ip -Port 445 -TimeoutMs 600 } catch { }
        $wired = $false; $same = $false
        foreach ($l in $locals) {
            if (Test-IpInSubnet -Ip $ip -NetIp $l.IP -Prefix $l.Prefix) {
                $same = $true
                if ($l.Wired) { $wired = $true }
            }
        }
        if ($reach) { $score = if ($wired) { 5 } elseif ($same) { 4 } else { 2 } }
        else { $score = if ($wired) { 1 } elseif ($same) { 0 } else { -1 } }
        if ($PreferIp -and $ip -eq $PreferIp) { $score += 0.5 }
        if ($score -gt $bestScore) { $best = $ip; $bestScore = $score }
    }
    if ($best) { return $best }
    return $cand[0]
}

function Test-TcpPort {
    param([string]$Server, [int]$Port = 445, [int]$TimeoutMs = 1500)
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect($Server, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($ar)
        return $true
    } catch { return $false }
    finally { if ($client) { $client.Dispose() } }
}

# ---------------- 接收端自动部署（建账号 + 共享 + NTFS + 445 + Defender） ----------------
function Initialize-Share {
    param([string]$Path, [string]$Share, [string]$User, [string]$Pwd)
    $msgs = New-Object System.Collections.Generic.List[string]
    $ok = $true
    if ($Path -match '^[A-Za-z]:$') { $Path = $Path + '\' }
    $isDriveRoot = ($Path -match '^[A-Za-z]:\\?$')

    # 每一步立刻写日志并 DoEvents，界面不会假死；慢步骤会标出耗时，便于定位
    $step = {
        param([string]$m, [double]$sec = 0)
        $line = if ($sec -ge 0.5) { '{0}（耗时 {1:N1}s）' -f $m, $sec } else { $m }
        $msgs.Add($line) | Out-Null
        Add-Log $line
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $sw.Restart()
    try {
        if (-not (Test-Path -LiteralPath $Path)) {
            New-Item -ItemType Directory -Path $Path -Force | Out-Null
            & $step "[OK] 建目录 $Path" $sw.Elapsed.TotalSeconds
        } else { & $step "[OK] 目录已存在 $Path" $sw.Elapsed.TotalSeconds }
    } catch { $ok = $false; & $step "[失败] 建目录: $($_.Exception.Message)" $sw.Elapsed.TotalSeconds }

    $sw.Restart()
    try {
        $u = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
        $sec = ConvertTo-SecureString $Pwd -AsPlainText -Force
        if (-not $u) {
            New-LocalUser -Name $User -Password $sec -FullName 'SMB File Transfer' `
                -Description 'LAN file transfer account (TransferAssistant)' -PasswordNeverExpires -AccountNeverExpires | Out-Null
            & $step "[OK] 建本地账号 $User" $sw.Elapsed.TotalSeconds
        } else {
            Set-LocalUser -Name $User -Password $sec -PasswordNeverExpires $true
            & $step "[警告] 本地账号 $User 原本就存在（可能是本机原有账号），密码已被同步为界面里填的密码" $sw.Elapsed.TotalSeconds
        }
    } catch { $ok = $false; & $step "[失败] 建账号: $($_.Exception.Message)" $sw.Elapsed.TotalSeconds }

    $sw.Restart()
    try {
        $acl = "${User}:(OI)(CI)F"
        if ($isDriveRoot) {
            # 整盘根不能加可继承 ACE：Windows 会把继承权限自动传播到整盘所有文件，D 盘东西多时会卡 40 秒以上。
            # 这里改为：先在根 ACL 里查有没有该账号；没有就只给根目录一条「不继承」的完全控制（瞬时完成），
            # 子目录沿用原有的继承权限（通常已给 Authenticated Users 修改权限，admin 作为本地账号天然可用）。
            $aclText = (@(& icacls.exe $Path 2>$null) -join "`n")
            if ($aclText -match ('\\' + [regex]::Escape($User) + ':')) {
                & $step "[OK] 整盘根已有账号 $User 的 NTFS 授权，跳过 icacls（避免整盘重新传播权限卡顿）" $sw.Elapsed.TotalSeconds
            } else {
                & icacls.exe $Path /grant "${User}:(F)" | Out-Null
                if ($LASTEXITCODE -eq 0) { & $step "[OK] 整盘根已授权 ${User}:(F)（只加在根目录、不递归传播，子目录沿用原有继承权限）" $sw.Elapsed.TotalSeconds }
                else { & $step "[警告] icacls 返回 $LASTEXITCODE" $sw.Elapsed.TotalSeconds }
            }
        } else {
            & icacls.exe $Path /grant $acl /T | Out-Null
            if ($LASTEXITCODE -eq 0) { & $step "[OK] NTFS 授权 $acl" $sw.Elapsed.TotalSeconds }
            else { & $step "[警告] icacls 返回 $LASTEXITCODE" $sw.Elapsed.TotalSeconds }
        }
    } catch { & $step "[警告] NTFS 授权异常: $($_.Exception.Message)" $sw.Elapsed.TotalSeconds }

    $sw.Restart()
    try {
        $ex = Get-SmbShare -Name $Share -ErrorAction SilentlyContinue
        $acct = "$env:COMPUTERNAME\$User"
        if ($ex) {
            if (([string]$ex.Path).TrimEnd('\') -ieq $Path.TrimEnd('\')) {
                & $step "[OK] 共享已存在: \\$env:COMPUTERNAME\$Share -> $Path" $sw.Elapsed.TotalSeconds
                try { Grant-SmbShareAccess -Name $Share -AccountName $acct -AccessRight Full -Force -ErrorAction Stop | Out-Null } catch { }
            } else {
                # 同名共享但指向别处（例如旧版默认 D:\TransferIn，现在改成整盘 D:\）：按当前设置重建
                Remove-SmbShare -Name $Share -Force -Confirm:$false -ErrorAction Stop
                New-SmbShare -Name $Share -Path $Path -FullAccess $acct | Out-Null
                & $step "[OK] 同名共享 $Share 原指向 $($ex.Path)，已按本机当前设置重建为 -> $Path（仅授权 $acct）" $sw.Elapsed.TotalSeconds
            }
        } else {
            New-SmbShare -Name $Share -Path $Path -FullAccess $acct | Out-Null
            & $step "[OK] 建共享: \\$env:COMPUTERNAME\$Share -> $Path （仅授权 $acct）" $sw.Elapsed.TotalSeconds
        }
    } catch { $ok = $false; & $step "[失败] 建共享: $($_.Exception.Message)" $sw.Elapsed.TotalSeconds }

    # 防火墙用 netsh 查/加：比 Get-NetFirewallRule（NetSecurity 模块首次加载常要 2~10 秒）快一个数量级
    $sw.Restart()
    try {
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & netsh.exe advfirewall firewall show rule name="Robocopy-SMB445-Inbound" | Out-Null
            $fwExists = ($LASTEXITCODE -eq 0)
            if ($fwExists) {
                & $step '[OK] 防火墙规则已存在' $sw.Elapsed.TotalSeconds
            } else {
                & netsh.exe advfirewall firewall add rule name="Robocopy-SMB445-Inbound" dir=in action=allow protocol=TCP localport=445 profile=any | Out-Null
                if ($LASTEXITCODE -eq 0) { & $step '[OK] 防火墙放行 TCP 445' $sw.Elapsed.TotalSeconds }
                else { & $step "[警告] 防火墙规则添加返回 $LASTEXITCODE" $sw.Elapsed.TotalSeconds }
            }
        } finally { $ErrorActionPreference = $oldEap }
    } catch { & $step "[警告] 防火墙规则: $($_.Exception.Message)" $sw.Elapsed.TotalSeconds }

    $sw.Restart()
    try {
        if (Get-Command Add-MpPreference -ErrorAction SilentlyContinue) {
            if ($isDriveRoot) {
                & $step '[跳过] 共享目录是整盘根，不做 Defender 排除（避免整盘失去实时防护）' $sw.Elapsed.TotalSeconds
            } else {
                Add-MpPreference -ExclusionPath $Path -ErrorAction Stop
                & $step "[OK] Defender 排除 $Path" $sw.Elapsed.TotalSeconds
            }
        }
    } catch { }

    return [pscustomobject]@{ Ok = $ok; Messages = $msgs.ToArray() }
}

function Remove-ShareDeploy {
    param([string]$Share)
    $msgs = @()
    try {
        if (Get-SmbShare -Name $Share -ErrorAction SilentlyContinue) {
            Remove-SmbShare -Name $Share -Confirm:$false -Force
            $msgs += "[OK] 已删除共享 $Share（账号保留）"
        } else { $msgs += "[OK] 共享 $Share 不存在，无需删除" }
    } catch { $msgs += "[失败] 删共享: $($_.Exception.Message)" }
    return $msgs
}

# ---------------- 发送端：凭据 + 连通测试 ----------------
function Connect-Share {
    param([string]$Server, [string]$Share, [string]$ServerName, [string]$User, [string]$Pwd)
    if (-not $ServerName) { $ServerName = $Server }
    $fullUser = "$ServerName\$User"
    # 全局 ErrorActionPreference=Stop 时，PS5.1 对原生命令（net/cmdkey）重定向 stderr 会把
    # “找不到网络连接。”这类正常的提示当成终止错误抛出，所以这里临时放宽，靠 $LASTEXITCODE 判断成败
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & net.exe use "\\$Server\$Share" /delete /y 2>$null | Out-Null
        & cmdkey.exe /delete:$Server 2>$null | Out-Null

        $lastMsg = ''
        $cands = @($fullUser, $User) | Select-Object -Unique
        foreach ($cu in $cands) {
            & cmdkey.exe /add:$Server /user:$cu /pass:$Pwd | Out-Null
            $out = & net.exe use "\\$Server\$Share" $Pwd /user:$cu /persistent:no 2>&1
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath "\\$Server\$Share")) {
                $fullUser = $cu
                $lastMsg = ''
                break
            }
            $lastMsg = ($out | Out-String).Trim()
            # 2>&1 会把 stderr 变成 ErrorRecord（带“所在位置/ CategoryInfo”等排版垃圾），只留有用的话
            $parts = @()
            foreach ($o in @($out)) {
                if ($o -is [System.Management.Automation.ErrorRecord]) {
                    $m = (($o.Exception.Message -split "`r?`n")[0]) -replace '^net\.exe\s*:\s*', ''
                    if ($m -and $m.Trim()) { $parts += $m.Trim() }
                } elseif ("$o".Trim()) { $parts += "$o".Trim() }
            }
            if ($parts.Count -gt 0) { $lastMsg = ($parts | Select-Object -Unique) -join ' ' }
        }
        if ($lastMsg) {
            return [pscustomobject]@{ Ok = $false; Message = $lastMsg; FullUser = $fullUser }
        }
        $probe = "\\$Server\$Share\_probe_$env:COMPUTERNAME.tmp"
        try {
            Set-Content -LiteralPath $probe -Value 'ok' -ErrorAction Stop
            try { [System.IO.File]::Delete($probe) } catch { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
        } catch {
            return [pscustomobject]@{ Ok = $false; Message = "共享可读但不可写: $($_.Exception.Message)"; FullUser = $fullUser }
        }
        return [pscustomobject]@{ Ok = $true; Message = '凭据/读写验证通过'; FullUser = $fullUser }
    } finally {
        $ErrorActionPreference = $oldEap
    }
}

# ---------------- 握手（双方互知 IP / 共享名 / 账号） ----------------
function Write-Handshake {
    param([string]$Dir, [hashtable]$Info, [string]$FileName = '')
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    if (-not $FileName) { $FileName = "{0}.json" -f $Info.host }
    $file = Join-Path $Dir $FileName
    $Info | ConvertTo-Json | Set-Content -LiteralPath $file -Encoding UTF8
}

function Get-MyHandshake {
    param([string]$PeerIp)
    $ip = Get-BestLocalIP -PeerIp $PeerIp
    if (-not $ip) { $ip = [System.Net.Dns]::GetHostAddresses($env:COMPUTERNAME)[0].IPAddressToString }
    return @{
        host  = $env:COMPUTERNAME
        ip    = $ip
        share = $script:ShareName
        user  = $script:SmbUser
        pass  = $script:SmbPwd
        time  = (Get-Date).ToString('s')
    }
}

# ---------------- 会话状态 / 连接释放 / 异常退出恢复 ----------------
function Save-Session {
    if ($script:SmokeMode) { return }
    try {
        $peers = @()
        foreach ($ip in @($script:Peers.Keys)) {
            $p = $script:Peers[$ip]
            $peers += @{ host = [string]$p.Host; ip = [string]$p.Ip; share = [string]$p.Share }
        }
        $obj = @{
            pid       = $PID
            computer  = $env:COMPUTERNAME
            listening = [bool]($script:Listening -or $script:ShareReady)
            shareName = [string]$script:ShareName
            sharePath = [string]$script:SharePath
            peers     = $peers
            time      = (Get-Date).ToString('s')
        }
        $dir = Split-Path -Parent $script:SessionFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        ($obj | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $script:SessionFile -Encoding UTF8
    } catch { }
    # 第一次真正“有东西要清理”（监听/连接）时才拉起守护进程，空闲时不占资源
    if (-not $script:WatchdogStarted) { Start-Watchdog }
}

function Disconnect-Peer {
    param([string]$Ip, [string]$Share = 'TransferIn')
    if (-not $Ip -or $Ip -match '^127\.') { return }
    if (-not $Share) { $Share = 'TransferIn' }
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        try { & net.exe use "\\$Ip\$Share" /delete /y 2>$null | Out-Null } catch { }
        try { & cmdkey.exe /delete:$Ip 2>$null | Out-Null } catch { }
    } finally { $ErrorActionPreference = $oldEap }
}

# 通知对方“我退出了”：写 bye-<本机名>.json 并删掉自己的握手/心跳；对方轮询看到会自动关窗并断开
function Send-Bye {
    param([string]$Ip, [string]$Share)
    if (-not $Ip -or $Ip -match '^127\.' -or -not $Share) { return }
    if (-not (Test-TcpPort -Server $Ip -Port 445 -TimeoutMs 400)) { return }
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        try {
            $dir = "\\$Ip\$Share\_peer"
            if (-not (Test-Path -LiteralPath $dir)) { return }
            $myIp = Get-BestLocalIP -PeerIp $Ip
            $info = @{ type = 'bye'; host = $env:COMPUTERNAME; ip = [string]$myIp; time = (Get-Date).ToString('s') }
            $f = Join-Path $dir ("bye-{0}.json" -f $env:COMPUTERNAME)
            Set-Content -LiteralPath $f -Value ($info | ConvertTo-Json -Compress) -Encoding UTF8 -ErrorAction Stop
            foreach ($n in @(("{0}.json" -f $env:COMPUTERNAME), ("hb-{0}.json" -f $env:COMPUTERNAME))) {
                try { [System.IO.File]::Delete((Join-Path $dir $n)) } catch { }
            }
        } catch { }
    } finally { $ErrorActionPreference = $oldEap }
}

# 清理共享目录下的 _peer 协作文件（默认清全部 json；异常恢复时只清与本机相关的也行，统一清掉最干净）
function Remove-LocalPeerFiles {
    param([string]$Path = '')
    $base = if ($Path) { $Path } else { $script:SharePath }
    if (-not $base) { return }
    $pd = Join-Path $base '_peer'
    if (-not (Test-Path -LiteralPath $pd)) { return }
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $pd -Filter '*.json' -ErrorAction SilentlyContinue)) {
            try { [System.IO.File]::Delete($f.FullName) } catch { }
        }
        if (@(Get-ChildItem -LiteralPath $pd -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            Remove-Item -LiteralPath $pd -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

# 心跳：监听/共享就绪时每 2.5 秒更新 _peer\hb-<本机名>.json；对方窗口据此判断本机是否还活着（覆盖被强杀场景）
function Initialize-HeartbeatTimer {
    $script:HeartbeatTimer = New-Object System.Windows.Forms.Timer
    $script:HeartbeatTimer.Interval = 2500
    $script:HeartbeatTimer.Add_Tick({ param($s, $e) Invoke-HeartbeatTick })
}

function Invoke-HeartbeatTick {
    if (-not $script:ShareReady -or -not $script:SharePath) { return }
    try {
        $dir = Join-Path $script:SharePath '_peer'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $file = Join-Path $dir ("hb-{0}.json" -f $env:COMPUTERNAME)
        $info = @{ type = 'hb'; host = $env:COMPUTERNAME; time = (Get-Date).ToString('s') }
        ($info | ConvertTo-Json -Compress) | Set-Content -LiteralPath $file -Encoding UTF8
    } catch { }
}

# 非阻塞探活：以 TCP 445 为准（后台线程池，1.2s 超时）。链路通就算在线；
# SMB 被 robocopy 打满 / 心跳文件读不动 都不再误判成「网络中断」。
# 断线判定：连续 10 秒没有一次成功的 TCP 445 探测 → 离线；恢复需一次成功探测。
function Test-PeerAlive {
    param($W)
    $ip = [string]$W.Peer.Ip
    if (-not $ip -or $ip -match '^127\.' -or $W.Peer.Smoke) { return $true }
    $now = Get-Date
    if (-not $W.StartedAt) { $W.StartedAt = $now }
    if (-not $W.LastNetOk) { $W.LastNetOk = $W.StartedAt }
    $tk = 'tcp|' + [string]$W.Key + '|' + $ip
    try { [TAProbe]::ProbeTcp($tk, $ip, 445, 1200) } catch { }
    [bool]$tAlive = $false
    [long]$tAt = 0L
    [bool]$tHas = $false
    [bool]$tRun = $false
    try { [void][TAProbe]::TryReadTcp($tk, [ref]$tAlive, [ref]$tAt, [ref]$tHas, [ref]$tRun) } catch { }
    if ($tHas) {
        $tExtra = ([DateTime]::UtcNow.Ticks - $tAt) / 10000000.0
        if ($tExtra -lt 0) { $tExtra = 0 }
        if ($tAlive -and $tExtra -lt 6) {
            $W.LastNetOk = $now
            return $true
        }
    }
    # 探测还没回来 / 偶发抖动：从上一次成功起给 10 秒宽限
    if (($now - $W.LastNetOk).TotalSeconds -lt 10) { return $true }
    return $false
}

# 上次被强杀（任务管理器结束进程等）来不及清理：本次启动时按 session.json 把残留连接/共享/握手文件清掉
function Invoke-StaleSessionCleanup {
    if (-not (Test-Path -LiteralPath $script:SessionFile)) { return }
    $s = $null
    try { $s = Get-Content -LiteralPath $script:SessionFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    if ($s -and $s.pid -and ([string]$s.computer -eq $env:COMPUTERNAME)) {
        $alive = $false
        try { $alive = [bool](Get-Process -Id ([int]$s.pid) -ErrorAction SilentlyContinue) } catch { }
        if ($alive) { return }   # 上一实例其实还在跑，别动它
    }
    if (-not $s) {
        try { Remove-Item -LiteralPath $script:SessionFile -Force -ErrorAction SilentlyContinue } catch { }
        return
    }
    Add-Log '检测到上次异常退出（被强杀）留下的会话状态，正在自动清理旧连接与监听...'
    foreach ($p in @($s.peers)) {
        if (-not $p -or -not $p.ip) { continue }
        try { Send-Bye -Ip ([string]$p.ip) -Share ([string]$p.share) } catch { }
        Disconnect-Peer -Ip ([string]$p.ip) -Share ([string]$p.share)
        Add-Log "已清理残留连接：$($p.host)（$($p.ip)）"
    }
    if ($s.listening -and $s.sharePath) { try { Remove-LocalPeerFiles -Path ([string]$s.sharePath) } catch { } }
    if ($s.listening -and $s.shareName) {
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $ex = $null
            try { $ex = Get-SmbShare -Name ([string]$s.shareName) -ErrorAction SilentlyContinue } catch { }
            if ($ex) {
                try {
                    Remove-SmbShare -Name ([string]$s.shareName) -Force -Confirm:$false -ErrorAction Stop
                    Add-Log "已删除上次残留的共享入口 $($s.shareName)（账号保留）"
                } catch { }
            }
        } finally { $ErrorActionPreference = $oldEap }
    }
    try { Remove-Item -LiteralPath $script:SessionFile -Force -ErrorAction SilentlyContinue } catch { }
    Add-Log '残留清理完成'
}

# 守护进程：主程序被强杀（来不及执行任何清理代码）后，由它兜底删共享、断连接、清凭据、通知对端
function Start-Watchdog {
    if ($script:SmokeMode -or $script:WatchdogStarted) { return }
    $script:WatchdogStarted = $true
    try {
        $wd = @'
$ErrorActionPreference = 'Continue'
$MainPid = __PID__
$SessionFile = '__SESSION__'
try { Wait-Process -Id $MainPid -ErrorAction SilentlyContinue } catch { }
Start-Sleep -Milliseconds 900
if (-not (Test-Path -LiteralPath $SessionFile)) { exit 0 }
$s = $null
try { $s = Get-Content -LiteralPath $SessionFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($s) {
  foreach ($p in @($s.peers)) {
    if ($p -and $p.ip) {
      try { & net.exe use ("\\" + $p.ip + "\" + $p.share) /delete /y 2>$null | Out-Null } catch { }
      try { & cmdkey.exe ("/delete:" + $p.ip) 2>$null | Out-Null } catch { }
      try {
        $dir = "\\" + $p.ip + "\" + $p.share + "\_peer"
        if (Test-Path -LiteralPath $dir) {
          $info = @{ type = 'bye'; host = $env:COMPUTERNAME; ip = ''; time = (Get-Date).ToString('s') } | ConvertTo-Json -Compress
          Set-Content -LiteralPath (Join-Path $dir ("bye-" + $env:COMPUTERNAME + ".json")) -Value $info -Encoding UTF8 -ErrorAction SilentlyContinue
          [System.IO.File]::Delete((Join-Path $dir ($env:COMPUTERNAME + ".json")))
          [System.IO.File]::Delete((Join-Path $dir ("hb-" + $env:COMPUTERNAME + ".json")))
        }
      } catch { }
    }
  }
  if ($s.listening -and $s.shareName) {
    try { & net.exe share $s.shareName /delete /y 2>$null | Out-Null } catch { }
    if ($s.sharePath) {
      try {
        $pd = Join-Path $s.sharePath '_peer'
        if (Test-Path -LiteralPath $pd) {
          foreach ($f in @(Get-ChildItem -LiteralPath $pd -Filter *.json -ErrorAction SilentlyContinue)) { try { [System.IO.File]::Delete($f.FullName) } catch { } }
          if (@(Get-ChildItem -LiteralPath $pd -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $pd -Force -ErrorAction SilentlyContinue }
        }
      } catch { }
    }
  }
}
Remove-Item -LiteralPath $SessionFile -Force -ErrorAction SilentlyContinue
exit 0
'@
        $wd = $wd.Replace('__PID__', [string]$PID).Replace('__SESSION__', ($script:SessionFile -replace "'", "''"))
        $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wd))
        Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-EncodedCommand', $b64) | Out-Null
    } catch { }
}

# ---------------- 文件浏览器面板（自绘资源管理器风格） ----------------
function Format-Size {
    param($Bytes)
    if ($null -eq $Bytes) { return '' }
    $b = [double]$Bytes
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N1} KB' -f ($b / 1KB)) }
    return ('{0} B' -f [int]$b)
}

# 进度文字：百分比 + 剩余大小（大小未知时只显示 -）
function Format-ProgressText {
    param($DoneBytes, $TotalBytes)
    if ($null -eq $TotalBytes -or [long]$TotalBytes -le 0) { return '-' }
    [long]$d = 0L
    if ($null -ne $DoneBytes) { $d = [long]$DoneBytes }
    if ($d -lt 0) { $d = 0L }
    if ($d -gt [long]$TotalBytes) { $d = [long]$TotalBytes }
    $pct = [int][Math]::Floor(($d * 100.0) / [double]$TotalBytes)
    if ($pct -gt 100) { $pct = 100 }
    $rem = [long]$TotalBytes - $d
    if ($rem -le 0) { return '100%' }
    return ('{0}% · 剩 {1}' -f $pct, (Format-Size $rem))
}

# 面板状态都放在 $Pane 这个 hashtable 里（Panel/Tree/List/Combo/Menu/State/...），
# 事件脚本块只负责把 $s.Tag（就是 $Pane）传给下面的脚本级函数。
function Invoke-PaneNavigate {
    param($Pane, [string]$Path, [switch]$NoHistory)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        if ($Pane.State.Root) { $Path = $Pane.State.Root } else { $Path = $env:USERPROFILE }
    }
    $Path = $Path.Trim()
    $st = $Pane.State
    $lv = $Pane.List
    $st.SuppressNav = $true
    $begun = $false
    try {
        if (-not [System.IO.Directory]::Exists($Path)) {
            Add-Log "打不开目录（不存在）：$Path"
            return
        }
        if (-not $NoHistory -and $st.Current -and $st.Current -ne $Path) { $st.History.Push($st.Current) }
        $lv.BeginUpdate()
        $begun = $true
        $lv.Items.Clear()
        $di = New-Object System.IO.DirectoryInfo($Path)
        foreach ($sub in $di.GetDirectories()) {
            $it = New-Object System.Windows.Forms.ListViewItem($sub.Name)
            [void]$it.SubItems.Add($sub.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
            [void]$it.SubItems.Add('文件夹')
            [void]$it.SubItems.Add('')
            $it.Tag = $sub.FullName
            [void]$lv.Items.Add($it)
        }
        foreach ($f in $di.GetFiles()) {
            $it = New-Object System.Windows.Forms.ListViewItem($f.Name)
            [void]$it.SubItems.Add($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
            [void]$it.SubItems.Add($f.Extension)
            [void]$it.SubItems.Add((Format-Size $f.Length))
            $it.Tag = $f.FullName
            [void]$lv.Items.Add($it)
        }
        $st.Current = $Path
        $Pane.Combo.Text = $Path
    }
    catch {
        if (-not $script:SmokeMode) {
            [System.Windows.Forms.MessageBox]::Show("打不开：$Path`r`n$($_.Exception.Message)", '提示') | Out-Null
        }
    }
    finally {
        if ($begun) { $lv.EndUpdate() }
        $st.SuppressNav = $false
    }
}

function Invoke-PaneBack {
    param($Pane)
    $st = $Pane.State
    if ($st.History.Count -gt 0) {
        $p = $st.History.Pop()
        Invoke-PaneNavigate $Pane $p -NoHistory
    }
}

function Invoke-PaneUp {
    param($Pane)
    $cur = $Pane.State.Current
    if (-not $cur) { return }
    $par = [System.IO.Path]::GetDirectoryName($cur)
    if ([string]::IsNullOrEmpty($par)) { return }
    # UNC 共享根（\\ip\share）不再往上
    if ($par -match '^\\\\[^\\]+$') { return }
    Invoke-PaneNavigate $Pane $par
}

function Invoke-PaneRefresh {
    param($Pane)
    if ($Pane.State.Current) { Invoke-PaneNavigate $Pane $Pane.State.Current -NoHistory }
}

function Invoke-PaneActivate {
    param($Pane)
    $it = $Pane.List.FocusedItem
    if ($it -and $it.Tag -and [System.IO.Directory]::Exists([string]$it.Tag)) {
        Invoke-PaneNavigate $Pane ([string]$it.Tag)
    }
}

function Invoke-PaneMouseDown {
    param($Pane, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
        $lv = $Pane.List
        $hit = $lv.HitTest($e.X, $e.Y)
        if ($hit -and $hit.Item -and -not $hit.Item.Selected) {
            $lv.SelectedItems.Clear()
            $hit.Item.Selected = $true
        }
    }
}

function Invoke-PaneKeyDown {
    param($Pane, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
        Invoke-PaneNavigate $Pane $Pane.Combo.Text
        $e.SuppressKeyPress = $true
    }
}

function Invoke-PaneTreeBeforeExpand {
    param($e)
    $node = $e.Node
    if ($node.Nodes.Count -eq 1 -and [string]$node.Nodes[0].Text -eq '...') {
        $node.Nodes.Clear()
        $p = [string]$node.Tag
        if (-not $p) { return }
        try {
            foreach ($d in [System.IO.Directory]::GetDirectories($p)) {
                $cn = New-Object System.Windows.Forms.TreeNode
                $nm = [System.IO.Path]::GetFileName($d)
                if (-not $nm) { $nm = $d }
                $cn.Text = $nm
                $cn.Tag = $d
                try { if ([System.IO.Directory]::GetDirectories($d).Length -gt 0) { [void]$cn.Nodes.Add('...') } } catch { }
                [void]$node.Nodes.Add($cn)
            }
        } catch { }
    }
}

function Invoke-PaneTreeAfterSelect {
    param($Pane, $e)
    if ($Pane.State.SuppressNav) { return }
    $p = [string]$e.Node.Tag
    if ($p -and $p -ne $Pane.State.Current) { Invoke-PaneNavigate $Pane $p }
}

function New-BrowserPane {
    param(
        [string]$RootPath = '',      # '' = 本机（盘符树 + 默认打开用户目录）；UNC 路径 = 对方共享根
        [string]$PaneTitle = '文件',
        [ValidateSet('local', 'remote')][string]$Side = 'local'
    )

    $state = @{
        Current = ''
        History = New-Object System.Collections.Generic.Stack[string]
        Root = $RootPath
        SuppressNav = $false
    }

    $panel = New-Object System.Windows.Forms.Panel
    $panel.Dock = 'Fill'
    $panel.Padding = New-Object System.Windows.Forms.Padding(4, 4, 4, 4)

    $top = New-Object System.Windows.Forms.Panel
    $top.Dock = 'Top'
    $top.Height = 34
    $top.BackColor = [System.Drawing.Color]::FromArgb(245, 246, 250)

    $btnBack = New-Object System.Windows.Forms.Button
    $btnBack.Text = '←'
    $btnBack.Location = New-Object System.Drawing.Point(2, 3)
    $btnBack.Size = New-Object System.Drawing.Size(30, 27)
    $btnBack.FlatStyle = 'Flat'
    $top.Controls.Add($btnBack)

    $btnUp = New-Object System.Windows.Forms.Button
    $btnUp.Text = '↑'
    $btnUp.Location = New-Object System.Drawing.Point(34, 3)
    $btnUp.Size = New-Object System.Drawing.Size(30, 27)
    $btnUp.FlatStyle = 'Flat'
    $top.Controls.Add($btnUp)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = '刷新'
    $btnRefresh.Location = New-Object System.Drawing.Point(66, 3)
    $btnRefresh.Size = New-Object System.Drawing.Size(52, 27)
    $btnRefresh.FlatStyle = 'Flat'
    $top.Controls.Add($btnRefresh)

    $cbo = New-Object System.Windows.Forms.ComboBox
    $cbo.Location = New-Object System.Drawing.Point(122, 5)
    $cbo.Size = New-Object System.Drawing.Size(400, 24)
    $cbo.Anchor = 'Left,Right,Top'
    $cbo.DropDownStyle = 'DropDown'
    $top.Controls.Add($cbo)

    $tv = New-Object System.Windows.Forms.TreeView
    $tv.Dock = 'Left'
    $tv.Width = 170
    $tv.HideSelection = $false
    $tv.ShowLines = $true
    $tv.ShowPlusMinus = $true
    $tv.ShowRootLines = $true

    $lv = New-Object System.Windows.Forms.ListView
    $lv.Dock = 'Fill'
    $lv.View = 'Details'
    $lv.FullRowSelect = $true
    $lv.MultiSelect = $true
    $lv.HideSelection = $false
    $lv.GridLines = $true
    [void]$lv.Columns.Add('名称', 210)
    [void]$lv.Columns.Add('修改日期', 132)
    [void]$lv.Columns.Add('类型', 62)
    [void]$lv.Columns.Add('大小', 78, [System.Windows.Forms.HorizontalAlignment]::Right)

    $panel.Controls.Add($lv)
    $panel.Controls.Add($tv)
    $panel.Controls.Add($top)

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $lv.ContextMenuStrip = $menu

    $pane = @{
        Panel = $panel; Tree = $tv; List = $lv; Combo = $cbo; Menu = $menu
        State = $state; Title = $PaneTitle; Side = $Side
        BtnBack = $btnBack; BtnUp = $btnUp; BtnRefresh = $btnRefresh
    }

    # 把面板上下文挂到每个带事件的控件上，事件里用 $s.Tag 取回
    $btnBack.Tag = $pane
    $btnUp.Tag = $pane
    $btnRefresh.Tag = $pane
    $cbo.Tag = $pane
    $tv.Tag = $pane
    $lv.Tag = $pane

    $btnBack.Add_Click({ param($s, $e) Invoke-PaneBack $s.Tag })
    $btnUp.Add_Click({ param($s, $e) Invoke-PaneUp $s.Tag })
    $btnRefresh.Add_Click({ param($s, $e) Invoke-PaneRefresh $s.Tag })
    $lv.Add_ItemActivate({ param($s, $e) Invoke-PaneActivate $s.Tag })
    $lv.Add_MouseDown({ param($s, $e) Invoke-PaneMouseDown $s.Tag $e })
    $lv.Add_ItemDrag({ param($s, $e) Invoke-BrowserItemDrag $s.Tag $e })
    $cbo.Add_KeyDown({ param($s, $e) Invoke-PaneKeyDown $s.Tag $e })
    $tv.Add_BeforeExpand({ param($s, $e) Invoke-PaneTreeBeforeExpand $e })
    $tv.Add_AfterSelect({ param($s, $e) Invoke-PaneTreeAfterSelect $s.Tag $e })

    # 初始化树
    if ([string]::IsNullOrEmpty($RootPath)) {
        try {
            foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
                if (-not $d.IsReady) { continue }
                $label = ''
                try { $label = $d.VolumeLabel } catch { }
                $tn = New-Object System.Windows.Forms.TreeNode
                if ($label) { $tn.Text = '{0} ({1})' -f $label, $d.Name } else { $tn.Text = '本地磁盘 ({0})' -f $d.Name }
                $tn.Tag = $d.RootDirectory.FullName
                try { if ([System.IO.Directory]::GetDirectories($d.RootDirectory.FullName).Length -gt 0) { [void]$tn.Nodes.Add('...') } } catch { }
                [void]$tv.Nodes.Add($tn)
            }
        } catch { }
        Invoke-PaneNavigate $pane $env:USERPROFILE
    } else {
        $tn = New-Object System.Windows.Forms.TreeNode
        $tn.Text = $RootPath
        $tn.Tag = $RootPath
        try { if ([System.IO.Directory]::GetDirectories($RootPath).Length -gt 0) { [void]$tn.Nodes.Add('...') } } catch { }
        [void]$tv.Nodes.Add($tn)
        $tv.ExpandAll()
        Invoke-PaneNavigate $pane $RootPath
    }

    return $pane
}

# ---------------- 三栏窗口的队列 / 传输逻辑（全部脚本级函数，显式传 $W 上下文） ----------------
# 解析对端当前 IP；发现 IP 变了就按新 IP 重连凭据并把右侧浏览器切过去
function Get-PeerRoot {
    param($W)
    $peer = $W.Peer
    if ($peer.Smoke) { return $peer.Smoke }
    $known = @()
    try { if ($peer.KnownIps) { $known = @($peer.KnownIps | ForEach-Object { [string]$_ }) } } catch { }
    if ($peer.Ip) { $known += [string]$peer.Ip }
    $newIp = $null
    try { $newIp = Resolve-HostToIp -Name $peer.Name -ExtraIps $known -PreferIp ([string]$peer.Ip) } catch { }
    if (-not $newIp) { $newIp = $peer.Ip }
    if ($newIp -and $newIp -ne $peer.Ip) {
        $oldIp = $peer.Ip
        $peer.Ip = $newIp
        # 记住用过的 IP 作为后续候选：同一台机常同时有 WiFi 和网线直连 IP，名字解析结果会来回变，
        # 有了候选列表才能每次都稳定挑出「有线同网段且 445 可达」的那个
        try {
            if (-not $peer.KnownIps) { $peer.KnownIps = New-Object System.Collections.ArrayList }
            if (-not $peer.KnownIps.Contains($newIp)) { [void]$peer.KnownIps.Add($newIp) }
        } catch { }
        Add-Log ("对端 {0} 解析到新 IP：{1} → {2}，正在按新 IP 重新连接..." -f $peer.Name, (Get-RouteText -RemoteIp $oldIp), (Get-RouteText -RemoteIp $newIp))
        # 正在跑的任务，目标路径在启动那一刻就固定了，不会中途换 IP：明确提示，避免以为它已经切到新地址了
        $runningJob = $null
        try { foreach ($xj in $W.Jobs) { if ($xj.Status -eq '传输中') { $runningJob = $xj; break } } } catch { }
        if ($runningJob) {
            Add-Log ("注意：正在传输的「{0}」仍经旧地址 {1} 传输（启动时已固定路径），新地址从下一个任务或重试开始生效" -f $runningJob.Name, $oldIp)
        }
        if ($peer.User) {
            try {
                # 重连放后台线程，避免 SMB 卡住时冻结界面
                $ck = 'conn|' + [string]$W.Key
                [TAProbe]::ConnectShare($ck, ("\\$newIp\$($peer.Share)"), ("$($peer.Name)\$($peer.User)"), [string]$peer.Pwd)
                $W.ConnKey = $ck
                $W.ConnCheckedAt = $null
                Add-Log "已按新 IP 提交后台重连 $($peer.Name)（$newIp）"
            } catch { Add-Log "按新 IP 重连异常：$($_.Exception.Message)" }
        }
        try {
            $rp = $W.Rp
            $oldRoot = "\\$oldIp\$($peer.Share)"
            $newRoot = "\\$newIp\$($peer.Share)"
            $cur = [string]$rp.State.Current
            $rel = ''
            if ($cur -and $cur.StartsWith($oldRoot, [System.StringComparison]::OrdinalIgnoreCase)) { $rel = $cur.Substring($oldRoot.Length) }
            $rp.Tree.Nodes.Clear()
            $tn = New-Object System.Windows.Forms.TreeNode
            $tn.Text = $newRoot
            $tn.Tag = $newRoot
            try { if ([System.IO.Directory]::GetDirectories($newRoot).Length -gt 0) { [void]$tn.Nodes.Add('...') } } catch { }
            [void]$rp.Tree.Nodes.Add($tn)
            $rp.State.Root = $newRoot
            Invoke-PaneNavigate $rp ($newRoot + $rel)
        } catch { Add-Log "刷新对方浏览器失败：$($_.Exception.Message)" }
    }
    try {
        if ($peer.Ip) {
            if (-not $peer.KnownIps) { $peer.KnownIps = New-Object System.Collections.ArrayList }
            if (-not $peer.KnownIps.Contains([string]$peer.Ip)) { [void]$peer.KnownIps.Add([string]$peer.Ip) }
        }
    } catch { }
    return "\\$($peer.Ip)\$($peer.Share)"
}

function Start-JobProc {
    param($W, $j)
    # 每次开始 / 重试都在这里重新解析一次对端 IP（界面显示仍是设备名，底层一律用 IP）
    $root = Get-PeerRoot $W
    # 注意：这里不再同步 Directory.Exists / Connect-Share 检查共享根——SMB 繁忙时这类调用会把 UI 线程卡死几十秒。
    # 断网恢复后的 SMB 重建放在后台线程（TAProbe.ConnectShare）；连不上时 robocopy 自己会失败并按重试/断线逻辑处理。
    if ($j.Kind -eq 'push') {
        $srcParent = $j.LocalParent
        $dstDir = if ($j.RelDst) { Join-Path $root $j.RelDst } else { $root }
    } else {
        $srcParent = if ($j.RelSrcDir) { Join-Path $root $j.RelSrcDir } else { $root }
        $dstDir = $j.LocalDir
    }
    # robocopy 的第 3 个位置参数是「文件筛选器」而不是要复制的文件夹：
    # 目录任务必须把文件夹本身当源目录、目标写成 目标目录\文件夹名，
    # 否则会把目录名当文件名去筛，只建出空的子目录、里面的文件一个都不复制。
    $srcPath = $srcParent
    $dstPath = $dstDir
    $nameArg = $j.Name
    if ($j.IsDir) {
        $srcPath = Join-Path $srcParent $j.Name
        $dstPath = Join-Path $dstDir $j.Name
        $nameArg = ''
    }
    $log = Join-Path $script:LogDir ('robocopy_{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
    $argList = @(('"' + $srcPath + '"'), ('"' + $dstPath + '"'))
    if ($nameArg) { $argList += ('"' + $nameArg + '"') }
    $argList += @('/R:3', '/W:2', '/NP', '/NDL', '/NJH', '/NJS', ('/LOG:"{0}"' -f $log))
    $useZ = [bool]$script:UseRestartable
    # 单个任务重试时（网络断了再恢复 / 失败重试）：文件任务自动加 /Z，从断点接着传，不用从头重拷
    $autoZ = (-not $useZ) -and (-not $j.IsDir) -and (([int]$j.Retry -gt 0) -or ([int]$j.NetRetry -gt 0) -or [bool]$j.ResumeZ)
    if ($j.IsDir) {
        $argList += '/E'
        if (-not ($useZ -or $autoZ)) {
            $mt = 4
            try { $mt = [int]$script:MtThreads } catch { }
            if ($mt -lt 1) { $mt = 1 }
            if ($mt -gt 1) { $argList += ('/MT:{0}' -f $mt) }
        }
    } elseif (-not ($useZ -or $autoZ)) {
        # 单文件大文件：robocopy 自带说明推荐 /J（未缓冲 I/O），减少双重缓冲开销
        $argList += '/J'
    }
    if ($useZ -or $autoZ) { $argList += '/Z' }
    $j.Log = $log
    $j.Start = Get-Date
    $j.KilledForOffline = $false
    $j.RateTarget = Join-Path $dstDir $j.Name
    # 每次开始 / 重试都换一个新的探测键，并重置本轮的 IO 采样：
    # 继续/重试时以上一次已完成的进度为基准（BaseDoneBytes），本轮 robocopy 的读计数从 0 重新累计
    $j.Uid = [guid]::NewGuid().ToString('N')
    $base = 0L
    if ($null -ne $j.DoneBytes) { $base = [long]$j.DoneBytes }
    if ($j.Size -and $base -gt [long]$j.Size) { $base = [long]$j.Size }
    $j.BaseDoneBytes = $base
    $j.DoneBytes = $base
    $j.IoLastRead = 0L
    $j.IoLastAtTicks = 0L
    $j.RateReady = $false
    $j.RateNow = 0
    $j.NextProbeAt = $null
    $j.StopRequested = $false
    # 每次开始都记一行实际走的对端 IP 和本机网卡（有线/WiFi），排查时一眼看出任务走的是哪条路
    if (-not $W.Peer.Smoke) {
        try { Add-Log ("{0}：开始传输，经 {1}" -f $j.Name, (Get-RouteText -RemoteIp ([string]$W.Peer.Ip))) } catch { }
    }
    try {
        $j.Proc = Start-Process robocopy.exe -ArgumentList $argList -WindowStyle Hidden -PassThru -ErrorAction Stop
        $j.Status = '传输中'
        $j.Row.SubItems[2].Text = '-'
        if ($j.Size -and $j.Size -gt 0) {
            $j.Row.SubItems[3].Text = Format-ProgressText ([long]$j.BaseDoneBytes) $j.Size
        } else {
            $j.Row.SubItems[3].Text = '-'
        }
        $j.Row.SubItems[4].Text = '传输中'
        $j.Row.ForeColor = [System.Drawing.Color]::FromArgb(0, 90, 170)
    } catch {
        $j.Status = '启动失败'
        $j.Row.SubItems[4].Text = '启动失败'
        $j.Row.ForeColor = [System.Drawing.Color]::Firebrick
        $j.Start = $null
    }
}

function Add-TransferJob {
    param(
        $W,
        [ValidateSet('push', 'pull')][string]$Kind,
        [string]$LocalPath = '',      # push：本地文件/文件夹完整路径
        [string]$RemotePath = '',     # pull：对方文件/文件夹完整路径（当前 IP）
        [string]$RelDst = '',         # push：对方共享根下的目标子目录（相对，可空）
        [string]$LocalDir = ''        # pull：本地目标目录
    )
    $name = ''
    $isDir = $false
    $size = $null
    $localParent = ''
    $relSrcDir = ''
    $jobUid = [guid]::NewGuid().ToString('N')
    $sizeKey = ''
    $sizePath = ''
    $sizeIsDir = $false
    if ($Kind -eq 'push') {
        $p = $LocalPath.TrimEnd('\')
        $name = [System.IO.Path]::GetFileName($p)
        $localParent = [System.IO.Path]::GetDirectoryName($p)
        $isDir = [System.IO.Directory]::Exists($p)
        if ($isDir) {
            # 目录大小交给后台线程算（大目录递归枚举可能要几秒，不在 UI 线程做）
            $sizeKey = 'size|' + [string]$W.Key + '|sz|' + $jobUid
            $sizePath = $p; $sizeIsDir = $true
        } else {
            try { $size = (New-Object System.IO.FileInfo($p)).Length } catch { $size = $null }
        }
    } else {
        $root = Get-PeerRoot $W
        $full = $RemotePath.TrimEnd('\')
        if ($full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $full.Substring($root.Length).Trim('\')
        } else { $rel = [System.IO.Path]::GetFileName($full) }
        $name = [System.IO.Path]::GetFileName($rel)
        $d = [System.IO.Path]::GetDirectoryName($rel)
        if ($d) { $relSrcDir = $d }
        $isDir = [System.IO.Directory]::Exists($full)
        # 对方路径的大小放后台算（SMB 元数据查询，传输把带宽/连接打满时会拖住 UI）
        $sizeKey = 'size|' + [string]$W.Key + '|sz|' + $jobUid
        $sizePath = $full; $sizeIsDir = $isDir
    }
    if (-not $name) { $name = $LocalPath }

    $dirText = if ($Kind -eq 'push') { '→ 发送' } else { '← 接收' }
    $it = New-Object System.Windows.Forms.ListViewItem($name)
    [void]$it.SubItems.Add($dirText)
    [void]$it.SubItems.Add('-')
    [void]$it.SubItems.Add('-')
    [void]$it.SubItems.Add('等待')
    [void]$W.LvT.Items.Add($it)
    $W.LvT.EnsureVisible($W.LvT.Items.Count - 1)

    $maxRetry = 3
    try { $maxRetry = [int]$W.NudRetry.Value } catch { }
    $job = [pscustomobject]@{
        Kind = $Kind; Name = $name; IsDir = $isDir; Size = $size; Row = $it
        LocalParent = $localParent; LocalDir = $LocalDir; RelSrcDir = $relSrcDir; RelDst = $RelDst
        Proc = $null; Log = $null; Start = $null; Status = '等待'; Exit = $null
        Retry = 0; MaxRetry = $maxRetry; NextStart = $null
        NetRetry = 0; KilledForOffline = $false
        RateTarget = ''; RateNow = 0; RateReady = $false
        Uid = $jobUid; SizeKey = $sizeKey
        BaseDoneBytes = 0L; IoLastRead = 0L; IoLastAtTicks = 0L; NextProbeAt = $null
        DoneBytes = $null; ResumeZ = $false; StopRequested = $false
    }
    [void]$W.Jobs.Add($job)
    if ($sizeKey) {
        try { [TAProbe]::ProbeSize($sizeKey, $sizePath, $sizeIsDir) } catch { }
    }
}

# 发送/拉取的核心（右键菜单与拖拽共用）：Paths 是文件/文件夹完整路径列表
function Invoke-SendPaths {
    param($W, [string[]]$Paths)
    try {
        if (-not $Paths -or $Paths.Count -eq 0) { return }
        $root = Get-PeerRoot $W
        $target = $W.Rp.State.Current
        if (-not $target) {
            [System.Windows.Forms.MessageBox]::Show('右侧对方浏览器还没打开目录，请先点开对方要接收的目录。', '提示') | Out-Null
            return
        }
        $rel = ''
        if ($target.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { $rel = $target.Substring($root.Length).Trim('\') }
        foreach ($p in $Paths) { Add-TransferJob -W $W -Kind 'push' -LocalPath $p -RelDst $rel }
    } catch {
        Add-Log "发送任务出错：$($_.Exception.Message)"
    }
}

function Invoke-PullPaths {
    param($W, [string[]]$Paths)
    try {
        if (-not $Paths -or $Paths.Count -eq 0) { return }
        $target = $W.Lp.State.Current
        if (-not $target) {
            [System.Windows.Forms.MessageBox]::Show('左侧本地浏览器还没打开目录。', '提示') | Out-Null
            return
        }
        $root = Get-PeerRoot $W
        $marker = '\' + $W.Peer.Share
        foreach ($p0 in $Paths) {
            $p = $p0
            $idx = $p.IndexOf($marker, [System.StringComparison]::OrdinalIgnoreCase)
            if ($idx -ge 0) { $p = $root + $p.Substring($idx + $marker.Length) }
            Add-TransferJob -W $W -Kind 'pull' -RemotePath $p -LocalDir $target
        }
    } catch {
        Add-Log "拉取任务出错：$($_.Exception.Message)"
    }
}

function Invoke-WinSend {
    param($W)
    $sel = @($W.Lp.List.SelectedItems | ForEach-Object { [string]$_.Tag })
    if ($sel.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('请先在左侧选一个或多个文件/文件夹。', '提示') | Out-Null
        return
    }
    Invoke-SendPaths $W $sel
}

function Invoke-WinPull {
    param($W)
    $sel = @($W.Rp.List.SelectedItems | ForEach-Object { [string]$_.Tag })
    if ($sel.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('请先在右侧选一个或多个文件/文件夹。', '提示') | Out-Null
        return
    }
    Invoke-PullPaths $W $sel
}

# ---------------- 拖拽：左右浏览器选中项 → 中间传输区 ----------------
# 左侧(本机)拖到中间 = 推送到对方当前目录；右侧(对方)拖到中间 = 拉取到本地当前目录
function Invoke-BrowserItemDrag {
    param($Pane, $e)
    try {
        $paths = @($Pane.List.SelectedItems | ForEach-Object { [string]$_.Tag } | Where-Object { $_ })
        if ($paths.Count -eq 0) { return }
        $payload = @{ side = [string]$Pane.Side; paths = $paths } | ConvertTo-Json -Compress
        $do = New-Object System.Windows.Forms.DataObject
        $do.SetData('TransferAssistantItems', $payload)
        [void]$Pane.List.DoDragDrop($do, [System.Windows.Forms.DragDropEffects]::Copy)
    } catch { Add-Log ("拖拽发起失败：" + $_.Exception.Message) }
}

function Invoke-MidDragEnter {
    param($W, $e)
    try {
        if ($e.Data -and $e.Data.GetDataPresent('TransferAssistantItems')) {
            $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy
        } else {
            $e.Effect = [System.Windows.Forms.DragDropEffects]::None
        }
    } catch { }
}

function Invoke-DropTransfer {
    param($W, [string]$Side, [string[]]$Paths)
    $list = @($Paths | Where-Object { $_ })
    if ($list.Count -eq 0) { return }
    if ($Side -eq 'local') { Invoke-SendPaths $W $list } else { Invoke-PullPaths $W $list }
}

function Invoke-MidDragDrop {
    param($W, $e)
    try {
        if (-not $e.Data.GetDataPresent('TransferAssistantItems')) { return }
        $raw = [string]$e.Data.GetData('TransferAssistantItems')
        if (-not $raw) { return }
        $p = $raw | ConvertFrom-Json
        Invoke-DropTransfer -W $W -Side ([string]$p.side) -Paths @($p.paths | ForEach-Object { [string]$_ })
    } catch { Add-Log ("拖拽传输出错：" + $_.Exception.Message) }
}

function Invoke-WinClearJobs {
    param($W)
    $running = $false
    foreach ($j in $W.Jobs) { if ($j.Status -eq '传输中') { $running = $true } }
    if ($running) {
        [System.Windows.Forms.MessageBox]::Show('还有文件正在传输，传完再清空。', '提示') | Out-Null
        return
    }
    while ($W.Jobs.Count -gt 0) {
        $j = $W.Jobs[$W.Jobs.Count - 1]
        $W.LvT.Items.Remove($j.Row)
        $W.Jobs.RemoveAt($W.Jobs.Count - 1)
    }
}

# ---------- 传输区任务右键菜单（停止 / 继续 / 取消） ----------
function Invoke-JobListMouseDown {
    param($W, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }
    $hit = $W.LvT.HitTest($e.Location)
    $W.MenuJob = $null
    if ($hit -and $hit.Item) {
        $W.LvT.SelectedItems.Clear()
        $hit.Item.Selected = $true
        foreach ($j in $W.Jobs) { if ($j.Row -eq $hit.Item) { $W.MenuJob = $j; break } }
    }
}

function Invoke-JobMenuOpening {
    param($W, $e)
    try {
        $j = $W.MenuJob
        if (-not $j -or -not $W.Jobs.Contains($j)) { $e.Cancel = $true; return }
        $st = [string]$j.Status
        $activeSt = ($st -eq '等待' -or $st -eq '传输中' -or $st -eq '等待重试')
        $W.MiJobStop.Enabled = $activeSt
        $W.MiJobResume.Enabled = ($st -eq '已停止')
        $W.MiJobCancel.Enabled = $true
        if ($activeSt -or $st -eq '已停止') { $W.MiJobCancel.Text = '取消传输并从列表移除' }
        else { $W.MiJobCancel.Text = '从列表移除记录' }
    } catch { $e.Cancel = $true }
}

function Invoke-WinStopJob {
    param($W)
    $j = $W.MenuJob
    if (-not $j -or -not $W.Jobs.Contains($j)) { return }
    $st = [string]$j.Status
    if ($st -ne '等待' -and $st -ne '传输中' -and $st -ne '等待重试') { return }
    if ($j.Proc) {
        # 停止前最后读一次本机 IO 计数，把进度更新到停止瞬间（继续时以它为续传基准）
        try {
            $rpid = [int]$j.Proc.Id
            [long]$r = 0L; [long]$w = 0L
            if ([TAProbe]::ReadIo($rpid, [ref]$r, [ref]$w)) {
                $done = [long]$j.BaseDoneBytes + $r
                if ($j.Size -and $done -gt [long]$j.Size) { $done = [long]$j.Size }
                $j.DoneBytes = $done
                if ($j.Size -and $j.Size -gt 0) { $j.Row.SubItems[3].Text = Format-ProgressText $done $j.Size }
            }
        } catch { }
        $j.StopRequested = $true
        try { $j.Proc.Kill() } catch { }
        try { $j.Proc.Dispose() } catch { }
        $j.Proc = $null
    }
    $j.Status = '已停止'
    $j.NextStart = $null
    $j.Row.SubItems[2].Text = '-'
    $j.Row.SubItems[4].Text = '已停止'
    $j.Row.ForeColor = [System.Drawing.Color]::DimGray
    Add-Log ("{0}：已手动停止（右键该任务可「继续」）" -f $j.Name)
}

function Invoke-WinResumeJob {
    param($W)
    $j = $W.MenuJob
    if (-not $j -or -not $W.Jobs.Contains($j)) { return }
    if ([string]$j.Status -ne '已停止') { return }
    $j.Retry = 0
    $j.NetRetry = 0
    $j.ResumeZ = (-not [bool]$j.IsDir)     # 单文件继续时自动用 /Z 从断点接着传；目录用 /E 自动跳过已完成文件
    $j.NextStart = $null
    $j.Status = '等待'
    $j.Row.SubItems[2].Text = '-'
    $j.Row.SubItems[4].Text = '等待'
    $j.Row.ForeColor = [System.Drawing.Color]::Black
    Add-Log ("{0}：继续传输{1}" -f $j.Name, $(if ($j.ResumeZ) { '（单文件从断点续传）' } else { '' }))
}

function Invoke-WinCancelJob {
    param($W)
    $j = $W.MenuJob
    if (-not $j -or -not $W.Jobs.Contains($j)) { return }
    $was = [string]$j.Status
    if ($j.Proc) {
        $j.StopRequested = $true
        try { $j.Proc.Kill() } catch { }
        try { $j.Proc.Dispose() } catch { }
        $j.Proc = $null
    }
    $W.Jobs.Remove($j)
    try { $W.LvT.Items.Remove($j.Row) } catch { }
    $W.MenuJob = $null
    if ($was -eq '传输中' -or $was -eq '等待' -or $was -eq '等待重试' -or $was -eq '已停止') {
        Add-Log ("{0}：已取消并从队列移除" -f $j.Name)
    }
}

function Invoke-WinTick {
    param($W)
    try {
        $jobs = $W.Jobs
        $nowT = Get-Date
        # 每 3 秒用后台 TCP 445 探活一次（非 SMB 心跳文件）：断网时不关窗，进入「断线重连」状态，
        # 保持窗口和队列不动，网络恢复后自动续传未完成任务
        if (-not $W.AliveNextCheck -or $nowT -ge $W.AliveNextCheck) {
            $W.AliveNextCheck = $nowT.AddSeconds(3)
            if (-not (Test-PeerAlive -W $W)) {
                if (-not $W.Offline) {
                    $W.Offline = $true
                    $W.OfflineSince = $nowT
                    Add-Log ("与 {0} 的网络连接中断（TCP 445 连续 10 秒不通）：窗口保持不关，每 3 秒自动重探，网络恢复后接着传未完成的任务…" -f $W.Peer.Name)
                    try { $W.Form.Text = "传输助手 - 已连接 $($W.Peer.Name)（连接中断，等待网络恢复…）" } catch { }
                    foreach ($jj in $jobs) {
                        if ($jj.Status -eq '传输中') { $jj.Row.SubItems[4].Text = '网络中断' }
                        elseif ($jj.Status -eq '等待重试') { $jj.Row.SubItems[4].Text = '等待重连' }
                    }
                }
            } elseif ($W.Offline) {
                $W.Offline = $false
                $W.OfflineSince = $null
                Add-Log ("已重新连上 {0}，正在恢复连接并继续传输…" -f $W.Peer.Name)
                try { $W.Form.Text = "传输助手 - 已连接 $($W.Peer.Name)" } catch { }
                # 断网后 SMB 会话/凭据映射通常会失效：重建动作放后台线程（TAProbe.ConnectShare），绝不阻塞 UI
                $peer = $W.Peer
                if ($peer.User -and -not $peer.Smoke) {
                    try {
                        $ck = 'conn|' + [string]$W.Key
                        [TAProbe]::ConnectShare($ck, ("\\$($peer.Ip)\$($peer.Share)"), ("$($peer.Name)\$($peer.User)"), [string]$peer.Pwd)
                        $W.ConnKey = $ck
                        $W.ConnCheckedAt = $null
                    } catch { Add-Log "提交后台重建 SMB 连接异常：$($_.Exception.Message)" }
                }
                # 给后台重连一点时间，2 秒后再恢复等待中的任务；同时把断线期间改掉的界面状态恢复
                foreach ($jj in $jobs) {
                    if ($jj.Status -eq '传输中') {
                        $jj.Row.SubItems[4].Text = '传输中'
                        $jj.Row.ForeColor = [System.Drawing.Color]::FromArgb(0, 90, 170)
                    } elseif ($jj.Status -eq '等待重试') {
                        $jj.NextStart = $nowT.AddSeconds(2)
                    } elseif ($jj.Status -eq '等待') {
                        $jj.Row.SubItems[4].Text = '等待'
                        $jj.Row.ForeColor = [System.Drawing.Color]::Black
                    }
                }
            }
        }
        # 后台重建 SMB 连接的结果：完成后日志记一行（成功/失败），轮询本身不阻塞
        if ($W.ConnKey) {
            if (-not $W.ConnCheckedAt -or $nowT -ge $W.ConnCheckedAt) {
                $W.ConnCheckedAt = $nowT.AddSeconds(1)
                [bool]$cOk = $false; [long]$cAt = 0L; [bool]$cHas = $false; [bool]$cRun = $false; [string]$cMsg = ''
                try { [void][TAProbe]::TryReadConnect([string]$W.ConnKey, [ref]$cOk, [ref]$cAt, [ref]$cHas, [ref]$cRun, [ref]$cMsg) } catch { }
                if ($cHas -and -not $cRun) {
                    if ($cOk) { Add-Log "已在后台重新建立与 $($W.Peer.Name)（$($W.Peer.Ip)）的 SMB 连接" }
                    else { Add-Log "后台重建 SMB 连接失败：$cMsg（传输重试时会继续尝试）" }
                    $W.ConnKey = $null
                }
            }
        }
        $active = $null
        foreach ($j in $jobs) { if ($j.Status -eq '传输中' -or $j.Status -eq '等待重试') { $active = $j; break } }

        if ($active) {
            # 目录/远端文件的总大小是后台算的，算完就补上（不阻塞）
            if ($null -eq $active.Size -and $active.SizeKey) {
                [long]$szB = 0L; [long]$szAt = 0L; [bool]$szHas = $false; [bool]$szRun = $false
                [void][TAProbe]::TryReadSize([string]$active.SizeKey, [ref]$szB, [ref]$szAt, [ref]$szHas, [ref]$szRun)
                if ($szHas) { $active.Size = $szB }
            }
            if ($active.Status -eq '等待重试') {
                # 断线期间不空跑 robocopy，等网络恢复（上面的分支会把 NextStart 设成立刻）
                if ($W.Offline) {
                    if ($active.Row.SubItems[4].Text -ne '等待重连') { $active.Row.SubItems[4].Text = '等待重连' }
                    return
                }
                if (-not $active.NextStart -or $nowT -ge $active.NextStart) { Start-JobProc $W $active }
                return
            }
            # 断网期间 robocopy 可能卡在 SMB 请求上很久不退出：断线超过 45 秒就结束它，等网络恢复后自动重试
            if ($W.Offline -and $active.Proc -and -not $active.Proc.HasExited -and $W.OfflineSince -and ($nowT - $W.OfflineSince).TotalSeconds -ge 45) {
                Add-Log ("{0}：网络中断已超过 45 秒，结束当前 robocopy，网络恢复后自动重试" -f $active.Name)
                $active.KilledForOffline = $true
                try { $active.Proc.Kill() } catch { }
                return
            }
            if ($active.Proc -and $active.Proc.HasExited) {
                $code = 0
                try { $code = $active.Proc.ExitCode } catch { }
                if ($active.KilledForOffline) { $code = 16 }
                try { $active.Proc.Dispose() } catch { }
                $active.Proc = $null
                $isNetFail = [bool]$W.Offline
                if ($code -ge 8 -and ($isNetFail -or $active.Retry -lt $active.MaxRetry)) {
                    if ($isNetFail) {
                        # 网络原因：不计入 MaxRetry 上限，一直等到网络恢复再继续（恢复后立刻 Start-JobProc）
                        $active.NetRetry = [int]$active.NetRetry + 1
                        $active.Status = '等待重试'
                        $active.NextStart = $nowT.AddSeconds(3)
                        $active.Row.SubItems[2].Text = '-'
                        $active.Row.SubItems[4].Text = '等待重连'
                        $active.Row.ForeColor = [System.Drawing.Color]::DarkOrange
                        Add-Log ("{0} 因网络中断失败(退出码 {1})，等网络恢复后自动继续（已断线 {2} 次）" -f $active.Name, $code, $active.NetRetry)
                    } else {
                        $active.Retry++
                        $waitSec = [int][Math]::Pow(2, $active.Retry)   # 2s, 4s, 8s
                        $active.Status = '等待重试'
                        $active.NextStart = (Get-Date).AddSeconds($waitSec)
                        $active.Row.SubItems[2].Text = '-'
                        $active.Row.SubItems[4].Text = ('重试 {0}/{1}' -f $active.Retry, $active.MaxRetry)
                        $active.Row.ForeColor = [System.Drawing.Color]::DarkOrange
                        Add-Log ("{0} 失败(退出码 {1})，{2} 秒后第 {3}/{4} 次重试（重试前重新解析对端 IP）" -f $active.Name, $code, $waitSec, $active.Retry, $active.MaxRetry)
                    }
                } else {
                    $el = ($nowT - $active.Start).TotalSeconds
                    if ($el -lt 0.05) { $el = 0.05 }
                    $rate = '-'
                    # 本轮平均 = 本轮实际传输的字节 ÷ 本轮用时（续传/继续时不再拿整个文件大小去除，避免虚高）
                    $moved = 0.0
                    if ($active.Size -and $active.Size -gt 0) {
                        $base = 0L
                        if ($null -ne $active.BaseDoneBytes) { $base = [long]$active.BaseDoneBytes }
                        $moved = [double]([long]$active.Size - $base)
                        if ($moved -le 0) { $moved = [double]$active.Size }
                    } elseif ($active.DoneBytes -and [long]$active.DoneBytes -gt 0) {
                        $moved = [double]$active.DoneBytes
                    }
                    if ($moved -gt 0) { $rate = '{0:N1} MB/s' -f (($moved / 1MB) / $el) }
                    elseif ($active.RateNow -gt 0) { $rate = '{0:N1} MB/s' -f ($active.RateNow / 1MB) }
                    $st = '完成'
                    if ($code -eq 0) { $st = '完成(无变化)' }
                    elseif ($code -ge 8) { $st = "失败(退出码 $code)" }
                    $active.Status = $st
                    $active.Exit = $code
                    $active.Row.SubItems[2].Text = $rate
                    if ($code -lt 8) { $active.Row.SubItems[3].Text = '100%' }
                    $active.Row.SubItems[4].Text = $st
                    if ($code -lt 8) { $active.Row.ForeColor = [System.Drawing.Color]::FromArgb(0, 110, 60) }
                    else { $active.Row.ForeColor = [System.Drawing.Color]::Firebrick }
                    if ($code -ge 8) { Add-Log ("{0} 重试 {1} 次后仍失败(退出码 {2})，日志：{3}" -f $active.Name, $active.Retry, $code, $active.Log) }
                    else { Add-Log ("{0} 完成：用时 {1:N1} 秒，平均 {2}（日志：{3}）" -f $active.Name, $el, $rate, $active.Log) }
                }
            } else {
                # 速率 / 进度：直接读本机 robocopy 子进程的 IO 计数（ReadTransferCount = 本轮累计读出的字节），
                # 每 400ms 采样一次，增量算实时速率，已读字节 + 上次基准算进度/剩余。
                # 不再每秒/每 5 秒去问远端目标文件/目录大小：Windows SMB 客户端的目录/文件信息缓存默认 10 秒
                # （DirectoryCacheLifetime / FileInfoCacheLifetime = 10），问出来的大小 10 秒才变一次，
                # 小文件传完都看不到刷新、大文件像卡住；目录递归枚举还会抢 robocopy 的带宽。
                # 本机 IO 计数是内核 API（微秒级），实时准确，不碰 SMB，也不卡界面。
                if (-not $W.Offline -and $active.Proc) {
                    if (-not $active.NextProbeAt -or $nowT -ge $active.NextProbeAt) {
                        $active.NextProbeAt = $nowT.AddMilliseconds(150)
                        $rpid = 0
                        try { $rpid = [int]$active.Proc.Id } catch { }
                        [long]$ioRead = 0L; [long]$ioWrite = 0L
                        [bool]$ioOk = $false
                        if ($rpid -gt 0) {
                            try { $ioOk = [TAProbe]::ReadIo($rpid, [ref]$ioRead, [ref]$ioWrite) } catch { }
                        }
                        if ($ioOk) {
                            $ut = [DateTime]::UtcNow.Ticks
                            if ([long]$active.IoLastAtTicks -gt 0) {
                                $dt = ($ut - [long]$active.IoLastAtTicks) / 10000000.0
                                $delta = $ioRead - [long]$active.IoLastRead
                                if ($delta -lt 0) { $delta = 0L }
                                if ($dt -gt 0.02) {
                                    $active.RateNow = $delta / $dt
                                    $active.RateReady = $true
                                }
                            } else {
                                # 第一个采样点：用「本轮已读字节 ÷ 启动至今」先给初始速率，小文件也能马上刷新
                                $el0 = ($nowT - $active.Start).TotalSeconds
                                if ($el0 -lt 0.05) { $el0 = 0.05 }
                                if ($ioRead -gt 0) {
                                    $active.RateNow = $ioRead / $el0
                                    $active.RateReady = $true
                                }
                            }
                            $active.IoLastRead = $ioRead
                            $active.IoLastAtTicks = $ut
                            $done = [long]$active.BaseDoneBytes + $ioRead
                            if ($active.Size -and $done -gt [long]$active.Size) { $done = [long]$active.Size }
                            $active.DoneBytes = $done
                        }
                    }
                }
                if ($active.RateReady) {
                    $active.Row.SubItems[2].Text = '{0:N1} MB/s' -f ($active.RateNow / 1MB)
                } else {
                    $active.Row.SubItems[2].Text = '-'
                }
                if ($active.Size -and $active.Size -gt 0) {
                    $done = if ($null -ne $active.DoneBytes) { [long]$active.DoneBytes } else { 0L }
                    $active.Row.SubItems[3].Text = Format-ProgressText $done $active.Size
                }
                return
            }
        }

        if ($W.Offline) {
            # 断线中：排队的新任务先不启动，只把界面状态标出来
            foreach ($j in $jobs) {
                if ($j.Status -eq '等待') { $j.Row.SubItems[4].Text = '等待重连' }
            }
            return
        }
        foreach ($j in $jobs) {
            if ($j.Status -eq '等待') { Start-JobProc $W $j; break }
        }
    } catch {
        Add-Log "队列调度异常：$($_.Exception.Message)"
    }
}

function Invoke-WinClosed {
    param($W)
    try { $W.Timer.Stop() } catch { }
    foreach ($j in $W.Jobs) {
        if ($j.Proc) { try { $j.Proc.Kill() } catch { } }
    }
    try { $W.Timer.Dispose() } catch { }
    try { [TAProbe]::ClearPrefix('alive|' + [string]$W.Key) } catch { }
    try { [TAProbe]::ClearPrefix('size|' + [string]$W.Key + '|') } catch { }
    try { [TAProbe]::ClearPrefix('tcp|' + [string]$W.Key) } catch { }
    try { [TAProbe]::ClearPrefix('conn|' + [string]$W.Key) } catch { }
    foreach ($k in @($script:PeerWindows.Keys)) {
        if ($k -eq $W.Key -or $script:PeerWindows[$k] -eq $W.Form) { $script:PeerWindows.Remove($k) | Out-Null }
    }
    if ($script:Cleaning) { return }
    $ip = [string]$W.Peer.Ip
    if (-not $ip -or $ip -match '^127\.' -or $W.Peer.Smoke) { return }
    # 同一个对端还有别的窗口开着就不动连接
    foreach ($f in @($script:PeerWindows.Values)) {
        try {
            if ($f -and -not $f.IsDisposed -and $f.Tag -and ([string]$f.Tag.Peer.Ip -eq $ip)) { return }
        } catch { }
    }
    $share = [string]$W.Peer.Share
    $hostName = [string]$W.Peer.Name
    # 关闭三栏窗口 = 结束这次连接：通知对方关窗，断开本机 SMB 映射、清掉保存的凭据
    if (-not $W.SkipBye) { try { Send-Bye -Ip $ip -Share $share } catch { } }
    Disconnect-Peer -Ip $ip -Share $share
    if ($script:Peers.ContainsKey($ip)) { $script:Peers.Remove($ip) | Out-Null }
    Add-Log "已关闭与 $hostName（$ip）的传输窗口，已断开 SMB 连接并清除凭据"
    Save-Session
}

# 收到对方 bye（对方关窗/退出）或心跳超时：按主机名/IP 找到对应三栏窗口关掉，并断开本机到它的连接
function Close-PeerByHost {
    param([string]$HostName = '', [string]$Ip = '', [string]$Why = '')
    $targets = @()
    foreach ($k in @($script:PeerWindows.Keys)) {
        $f = $script:PeerWindows[$k]
        if (-not $f) { continue }
        $w = $null
        try { $w = $f.Tag } catch { }
        if (-not $w) { continue }
        $hit = $false
        if ($HostName -and ([string]$w.Peer.Name -ieq $HostName)) { $hit = $true }
        if ($Ip -and ([string]$w.Peer.Ip -eq $Ip)) { $hit = $true }
        if ($hit -and ($targets -notcontains $f)) { $targets += $f }
    }
    foreach ($f in $targets) {
        try {
            $w = $f.Tag
            if ($w) { $w.SkipBye = $true }
            Add-Log ("{0}，正在关闭与 {1} 的传输窗口" -f $Why, $HostName)
            $f.Close()
        } catch { }
    }
    if ($Ip) {
        $share = 'TransferIn'
        if ($script:Peers.ContainsKey($Ip)) { $share = [string]$script:Peers[$Ip].Share }
        Disconnect-Peer -Ip $Ip -Share $share
        if ($script:Peers.ContainsKey($Ip)) {
            $script:Peers.Remove($Ip) | Out-Null
            Save-Session
        }
    }
}

# ---------------- 三栏窗口：本地浏览器 | 传输详情 | 对方浏览器 ----------------
function Open-PeerWindow {
    param(
        [string]$PeerHost = 'DEMO',
        [string]$PeerIp = '',
        [string]$PeerShare = '',
        [string]$Key = '',
        [string]$SmokeRemote = '',
        [string]$PeerUser = '',
        [string]$PeerPwd = '',
        [string]$SmokeJobSrc = ''
    )
    if (-not $Key) { $Key = $PeerIp }

    if ($script:PeerWindows.ContainsKey($Key)) {
        $existing = $script:PeerWindows[$Key]
        try { if ($existing -and -not $existing.IsDisposed) { $existing.Activate(); return $existing } } catch { }
    }

    $remoteRoot = if ($SmokeRemote) { $SmokeRemote } else { "\\$PeerIp\$PeerShare" }

    # 对端状态：Name 是界面上的设备名，Ip 是底层实际使用的地址（每次开始/重试传输时重新解析）
    # KnownIps 保存这台机出现过的 IP（通常是 WiFi + 网线直连），供解析时一起打分，避免解析结果来回跳
    $peer = @{
        Name = $PeerHost; Ip = $PeerIp; Share = $PeerShare
        User = $PeerUser; Pwd = $PeerPwd; Smoke = $SmokeRemote
        KnownIps = (New-Object System.Collections.ArrayList)
    }
    try { if ($PeerIp) { [void]$peer.KnownIps.Add([string]$PeerIp) } } catch { }

    $f = New-Object System.Windows.Forms.Form
    $f.Text = "传输助手 - 已连接 $PeerHost"
    $f.Size = New-Object System.Drawing.Size(1420, 820)
    $f.StartPosition = 'CenterScreen'
    $f.MinimumSize = New-Object System.Drawing.Size(1220, 600)
    $f.BackColor = [System.Drawing.Color]::White

    $grid = New-Object System.Windows.Forms.TableLayoutPanel
    $grid.Dock = 'Fill'
    $grid.ColumnCount = 3
    $grid.RowCount = 1
    $pct = [System.Windows.Forms.SizeType]::Percent
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle($pct, 30)))
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle($pct, 40)))
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle($pct, 30)))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle($pct, 100)))

    $lp = New-BrowserPane -RootPath '' -PaneTitle '本机' -Side 'local'
    $rp = New-BrowserPane -RootPath $remoteRoot -PaneTitle '对方' -Side 'remote'

    # ---------- 中间传输详情面板 ----------
    $mid = New-Object System.Windows.Forms.Panel
    $mid.Dock = 'Fill'
    $mid.AllowDrop = $true

    $lvT = New-Object System.Windows.Forms.ListView
    $lvT.Dock = 'Fill'
    $lvT.View = 'Details'
    $lvT.FullRowSelect = $true
    $lvT.GridLines = $true
    $lvT.HideSelection = $false
    $lvT.AllowDrop = $true
    [void]$lvT.Columns.Add('文件名', 130)
    [void]$lvT.Columns.Add('方向', 48)
    [void]$lvT.Columns.Add('速率', 92)
    [void]$lvT.Columns.Add('进度 / 剩余', 128)
    [void]$lvT.Columns.Add('状态', 84)
    $mid.Controls.Add($lvT)

    $midTop = New-Object System.Windows.Forms.Panel
    $midTop.Dock = 'Top'
    $midTop.Height = 36
    $midTop.BackColor = [System.Drawing.Color]::FromArgb(245, 246, 250)
    $lblMid = New-Object System.Windows.Forms.Label
    $lblMid.Text = '传输详情'
    $lblMid.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    $lblMid.Location = New-Object System.Drawing.Point(8, 8)
    $lblMid.AutoSize = $true
    $midTop.Controls.Add($lblMid)

    $btnClearJobs = New-Object System.Windows.Forms.Button
    $btnClearJobs.Text = '清空'
    $btnClearJobs.Location = New-Object System.Drawing.Point(74, 5)
    $btnClearJobs.Size = New-Object System.Drawing.Size(52, 26)
    $btnClearJobs.FlatStyle = 'Flat'
    $midTop.Controls.Add($btnClearJobs)

    $chkRestart = New-Object System.Windows.Forms.CheckBox
    $chkRestart.Text = '断点续传(/Z)'
    $chkRestart.Location = New-Object System.Drawing.Point(132, 8)
    $chkRestart.AutoSize = $true
    $chkRestart.ForeColor = [System.Drawing.Color]::DimGray
    $midTop.Controls.Add($chkRestart)

    $lblRetry = New-Object System.Windows.Forms.Label
    $lblRetry.Text = '失败自动重试'
    $lblRetry.Location = New-Object System.Drawing.Point(240, 9)
    $lblRetry.AutoSize = $true
    $lblRetry.ForeColor = [System.Drawing.Color]::DimGray
    $midTop.Controls.Add($lblRetry)

    $nudRetry = New-Object System.Windows.Forms.NumericUpDown
    $nudRetry.Minimum = 0
    $nudRetry.Maximum = 5
    $nudRetry.Value = 3
    $nudRetry.Location = New-Object System.Drawing.Point(326, 6)
    $nudRetry.Size = New-Object System.Drawing.Size(40, 24)
    $midTop.Controls.Add($nudRetry)

    # 目录任务并发线程数：机械盘/大文件多时调小（甚至 1 条流），大量小文件时可调大
    $lblMt = New-Object System.Windows.Forms.Label
    $lblMt.Text = '并发'
    $lblMt.Location = New-Object System.Drawing.Point(374, 9)
    $lblMt.AutoSize = $true
    $lblMt.ForeColor = [System.Drawing.Color]::DimGray
    $midTop.Controls.Add($lblMt)

    $cboMt = New-Object System.Windows.Forms.ComboBox
    $cboMt.DropDownStyle = 'DropDownList'
    $cboMt.Location = New-Object System.Drawing.Point(406, 6)
    $cboMt.Size = New-Object System.Drawing.Size(56, 24)
    [void]$cboMt.Items.AddRange(@('1', '2', '4', '8', '16'))
    $cboMt.SelectedItem = '4'
    $midTop.Controls.Add($cboMt)
    $mid.Controls.Add($midTop)

    $midBottom = New-Object System.Windows.Forms.Panel
    $midBottom.Dock = 'Bottom'
    $midBottom.Height = 26
    $lblTip = New-Object System.Windows.Forms.Label
    $lblTip.Text = '拖到中间/右键传输；传输区右键任务：停止、继续、取消'
    $lblTip.Location = New-Object System.Drawing.Point(6, 4)
    $lblTip.AutoSize = $true
    $lblTip.ForeColor = [System.Drawing.Color]::DimGray
    $midBottom.Controls.Add($lblTip)
    $mid.Controls.Add($midBottom)

    $grid.Controls.Add($lp.Panel, 0, 0)
    $grid.Controls.Add($mid, 1, 0)
    $grid.Controls.Add($rp.Panel, 2, 0)

    # ---------- 右键菜单 ----------
    $miSend = New-Object System.Windows.Forms.ToolStripMenuItem
    $miSend.Text = '▶ 传输到对方当前目录'
    [void]$lp.Menu.Items.Add($miSend)

    $miPull = New-Object System.Windows.Forms.ToolStripMenuItem
    $miPull.Text = '◀ 拉取到本地当前目录'
    [void]$rp.Menu.Items.Add($miPull)

    # 传输区任务右键菜单（停止 / 继续 / 取消）
    $menuJobs = New-Object System.Windows.Forms.ContextMenuStrip
    $miJobStop = New-Object System.Windows.Forms.ToolStripMenuItem
    $miJobStop.Text = '停止（暂停，可继续）'
    $miJobResume = New-Object System.Windows.Forms.ToolStripMenuItem
    $miJobResume.Text = '继续传输'
    $miJobCancel = New-Object System.Windows.Forms.ToolStripMenuItem
    $miJobCancel.Text = '取消传输并从列表移除'
    [void]$menuJobs.Items.AddRange(@($miJobStop, $miJobResume, $miJobCancel))
    $lvT.ContextMenuStrip = $menuJobs

    # ---------- 队列泵 ----------
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 400

    # ---------- 窗口上下文：所有带事件的控件都拿它当 Tag ----------
    $W = @{
        Form = $f; Key = $Key; Peer = $peer; Lp = $lp; Rp = $rp; Mid = $mid
        LvT = $lvT; Jobs = (New-Object System.Collections.ArrayList)
        Timer = $timer; NudRetry = $nudRetry; ChkRestart = $chkRestart; CboMt = $cboMt
        BtnClearJobs = $btnClearJobs; MiSend = $miSend; MiPull = $miPull
        MenuJobs = $menuJobs; MiJobStop = $miJobStop; MiJobResume = $miJobResume; MiJobCancel = $miJobCancel
        MenuJob = $null
    }
    $f.Tag = $W
    $timer.Tag = $W
    $btnClearJobs.Tag = $W
    $miSend.Tag = $W
    $miPull.Tag = $W
    $lvT.Tag = $W
    $mid.Tag = $W
    $cboMt.Tag = $W
    $menuJobs.Tag = $W
    $miJobStop.Tag = $W
    $miJobResume.Tag = $W
    $miJobCancel.Tag = $W

    # 事件脚本块只做转发：$s.Tag 就是 $W
    $chkRestart.Add_CheckedChanged({ param($s, $e) $script:UseRestartable = [bool]$s.Checked })
    $cboMt.Add_SelectedIndexChanged({ param($s, $e) if ($null -ne $s.SelectedItem) { try { $script:MtThreads = [int]$s.SelectedItem } catch { } } })
    $btnClearJobs.Add_Click({ param($s, $e) Invoke-WinClearJobs $s.Tag })
    $miSend.Add_Click({ param($s, $e) Invoke-WinSend $s.Tag })
    $miPull.Add_Click({ param($s, $e) Invoke-WinPull $s.Tag })
    $timer.Add_Tick({ param($s, $e) Invoke-WinTick $s.Tag })
    $f.Add_FormClosed({ param($s, $e) Invoke-WinClosed $s.Tag })
    $lvT.Add_MouseDown({ param($s, $e) Invoke-JobListMouseDown $s.Tag $e })
    $menuJobs.Add_Opening({ param($s, $e) Invoke-JobMenuOpening $s.Tag $e })
    $miJobStop.Add_Click({ param($s, $e) Invoke-WinStopJob $s.Tag })
    $miJobResume.Add_Click({ param($s, $e) Invoke-WinResumeJob $s.Tag })
    $miJobCancel.Add_Click({ param($s, $e) Invoke-WinCancelJob $s.Tag })

    # 中间传输区接收拖拽
    $lvT.Add_DragEnter({ param($s, $e) Invoke-MidDragEnter $s.Tag $e })
    $lvT.Add_DragOver({ param($s, $e) Invoke-MidDragEnter $s.Tag $e })
    $lvT.Add_DragDrop({ param($s, $e) Invoke-MidDragDrop $s.Tag $e })
    $mid.Add_DragEnter({ param($s, $e) Invoke-MidDragEnter $s.Tag $e })
    $mid.Add_DragOver({ param($s, $e) Invoke-MidDragEnter $s.Tag $e })
    $mid.Add_DragDrop({ param($s, $e) Invoke-MidDragDrop $s.Tag $e })

    $f.Controls.Add($grid)
    $script:PeerWindows[$Key] = $f
    $script:LastWinCtx = $W
    $timer.Start()

    if ($script:SmokeMode) {
        $f.Show()
        [System.Windows.Forms.Application]::DoEvents()
        if ($SmokeJobSrc) {
            $waitJobs = {
                $deadline = (Get-Date).AddSeconds(25)
                while ((Get-Date) -lt $deadline) {
                    [System.Windows.Forms.Application]::DoEvents()
                    $busy = $false
                    foreach ($j in $W.Jobs) { if ($j.Status -eq '等待' -or $j.Status -eq '传输中' -or $j.Status -eq '等待重试') { $busy = $true } }
                    if (-not $busy) { break }
                    Start-Sleep -Milliseconds 120
                }
            }
            Add-TransferJob -W $W -Kind 'push' -LocalPath $SmokeJobSrc -RelDst ''
            & $waitJobs
            $nFirst = $W.Jobs.Count
            # 模拟拖拽到中间传输区：走和 DragDrop 一样的载荷解析路径（side=local → 推送到对方当前目录）
            $payload = (@{ side = 'local'; paths = @($SmokeJobSrc) } | ConvertTo-Json -Compress)
            $pp = $payload | ConvertFrom-Json
            Invoke-DropTransfer -W $W -Side ([string]$pp.side) -Paths @($pp.paths | ForEach-Object { [string]$_ })
            & $waitJobs
            $lines = @(('DROP_JOBS={0}->{1}' -f $nFirst, $W.Jobs.Count))
            foreach ($j in $W.Jobs) { $lines += ('JOB={0}|{1}|{2}|retry={3}/{4}' -f $j.Name, $j.Status, $j.Row.SubItems[2].Text, $j.Retry, $j.MaxRetry) }
            try { Set-Content -LiteralPath (Join-Path $PSScriptRoot '_smoke_job.txt') -Value $lines -Encoding UTF8 } catch { }
        }
        Start-Sleep -Milliseconds 600
        $bmp = New-Object System.Drawing.Bitmap($f.Width, $f.Height)
        $f.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $f.Width, $f.Height)))
        $bmp.Save((Join-Path $PSScriptRoot '_g_preview_peer.png'), [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Write-Host ('SMOKE_PEER_LIST=' + $W.Lp.List.Items.Count + '/' + $W.Rp.List.Items.Count)
    } else {
        $f.Show()
    }
    return $f
}

# ---------------- 网络设置（网线直连静态 IP / 恢复 DHCP） ----------------
function Invoke-NetRefreshList {
    $N = $script:NetDlg
    $N.CboAd.Items.Clear()
    $list = @()
    try { $list = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -ne 'Disabled' } | Sort-Object Name) } catch { }
    $N.Adapters = $list
    foreach ($a in $list) {
        [void]$N.CboAd.Items.Add(('{0}  -  {1}  [{2} / {3}]' -f $a.Name, $a.InterfaceDescription, $a.Status, $a.LinkSpeed))
    }
    if ($N.CboAd.Items.Count -gt 0) { $N.CboAd.SelectedIndex = 0 }
}

function Invoke-NetShowCur {
    $N = $script:NetDlg
    if ($N.CboAd.SelectedIndex -lt 0 -or $N.CboAd.SelectedIndex -ge $N.Adapters.Count) { $N.LblCur.Text = '当前配置：无可用网卡'; return }
    $name = $N.Adapters[$N.CboAd.SelectedIndex].Name
    $dhcp = ''
    try { $dhcp = [string](Get-NetIPInterface -InterfaceAlias $name -AddressFamily IPv4 -ErrorAction Stop).Dhcp } catch { }
    $ips = @()
    try {
        $ips = @(Get-NetIPAddress -InterfaceAlias $name -AddressFamily IPv4 -ErrorAction Stop |
            ForEach-Object { '{0}/{1}' -f $_.IPAddress, $_.PrefixLength })
    } catch { }
    $mode = '未知'
    if ($dhcp -eq 'Enabled') { $mode = '自动获取(DHCP)' }
    elseif ($dhcp -eq 'Disabled') { $mode = '手动静态' }
    $txtIps = '(无)'
    if ($ips.Count -gt 0) { $txtIps = ($ips -join ', ') }
    $N.LblCur.Text = '当前配置：{0}    IP：{1}' -f $mode, $txtIps
    if ($dhcp -eq 'Enabled') { $N.RbDhcp.Checked = $true } elseif ($dhcp -eq 'Disabled') { $N.RbStatic.Checked = $true }
    if ($N.RbStatic.Checked -and $ips.Count -gt 0) {
        $parts = $ips[0].Split('/')
        $N.TxtIp.Text = $parts[0]
        if ($parts.Length -gt 1) { $N.TxtPrefix.Text = $parts[1] }
    }
}

function Invoke-NetApply {
    $N = $script:NetDlg
    if ($N.CboAd.SelectedIndex -lt 0 -or $N.CboAd.SelectedIndex -ge $N.Adapters.Count) { return }
    $name = $N.Adapters[$N.CboAd.SelectedIndex].Name
    try {
        if ($N.RbDhcp.Checked) {
            Get-NetIPAddress -InterfaceAlias $name -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
            Get-NetRoute -InterfaceAlias $name -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
            Set-NetIPInterface -InterfaceAlias $name -AddressFamily IPv4 -Dhcp Enabled -ErrorAction Stop
            & ipconfig.exe /renew $name | Out-Null
            Add-Log "网络设置：$name 已切回自动获取(DHCP)"
            $N.LblMsg.Text = '已切回 DHCP，几秒后点「刷新」看新 IP。'
        } else {
            $ip = $N.TxtIp.Text.Trim()
            $pfx = 24
            if (-not [int]::TryParse($N.TxtPrefix.Text.Trim(), [ref]$pfx)) { $pfx = 24 }
            $gw = $N.TxtGw.Text.Trim()
            if (-not ($ip -match '^\d{1,3}(\.\d{1,3}){3}$')) {
                [System.Windows.Forms.MessageBox]::Show('静态 IP 格式不对，例如 192.168.10.1', '提示') | Out-Null
                return
            }
            Get-NetIPAddress -InterfaceAlias $name -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
            Get-NetRoute -InterfaceAlias $name -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
            if ($gw) {
                New-NetIPAddress -InterfaceAlias $name -AddressFamily IPv4 -IPAddress $ip -PrefixLength $pfx -DefaultGateway $gw -ErrorAction Stop | Out-Null
            } else {
                New-NetIPAddress -InterfaceAlias $name -AddressFamily IPv4 -IPAddress $ip -PrefixLength $pfx -ErrorAction Stop | Out-Null
            }
            $gwTxt = ''
            if ($gw) { $gwTxt = "，网关 $gw" }
            Add-Log "网络设置：$name 已设为静态 $ip/$pfx$gwTxt"
            $N.LblMsg.Text = "已设为 $ip/$pfx$gwTxt。"
        }
    } catch {
        $N.LblMsg.Text = "失败：$($_.Exception.Message)"
        Add-Log "网络设置失败（$name）：$($_.Exception.Message)"
    }
    Invoke-NetShowCur
}

function Show-NetworkDialog {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '网络设置 · 网线直连 / 静态 IP'
    $dlg.Size = New-Object System.Drawing.Size(620, 430)
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $lblTip = New-Object System.Windows.Forms.Label
    $lblTip.Text = "网线直连（中间没有路由器）时，两端各设一个同网段静态 IP，例如 192.168.10.1 和 192.168.10.2，前缀长度 24（即 255.255.255.0）。网关留空即可，不影响 WiFi 上网。"
    $lblTip.Location = New-Object System.Drawing.Point(14, 12)
    $lblTip.Size = New-Object System.Drawing.Size(580, 42)
    $dlg.Controls.Add($lblTip)

    $lblAd = New-Object System.Windows.Forms.Label
    $lblAd.Text = '网卡：'
    $lblAd.Location = New-Object System.Drawing.Point(14, 64)
    $lblAd.AutoSize = $true
    $dlg.Controls.Add($lblAd)

    $cboAd = New-Object System.Windows.Forms.ComboBox
    $cboAd.DropDownStyle = 'DropDownList'
    $cboAd.Location = New-Object System.Drawing.Point(70, 60)
    $cboAd.Size = New-Object System.Drawing.Size(524, 24)
    $dlg.Controls.Add($cboAd)

    $lblCur = New-Object System.Windows.Forms.Label
    $lblCur.Text = '当前配置：-'
    $lblCur.Location = New-Object System.Drawing.Point(14, 98)
    $lblCur.Size = New-Object System.Drawing.Size(580, 40)
    $dlg.Controls.Add($lblCur)

    $rbDhcp = New-Object System.Windows.Forms.RadioButton
    $rbDhcp.Text = '自动获取 IP（DHCP，接路由器 / 普通局域网用这个）'
    $rbDhcp.Location = New-Object System.Drawing.Point(14, 146)
    $rbDhcp.AutoSize = $true
    $rbDhcp.Checked = $true
    $dlg.Controls.Add($rbDhcp)

    $rbStatic = New-Object System.Windows.Forms.RadioButton
    $rbStatic.Text = '手动指定 IP（网线直连用这个）'
    $rbStatic.Location = New-Object System.Drawing.Point(360, 146)
    $rbStatic.AutoSize = $true
    $dlg.Controls.Add($rbStatic)

    $lblIp = New-Object System.Windows.Forms.Label
    $lblIp.Text = 'IP 地址：'
    $lblIp.Location = New-Object System.Drawing.Point(14, 190)
    $lblIp.AutoSize = $true
    $dlg.Controls.Add($lblIp)

    $txtIp = New-Object System.Windows.Forms.TextBox
    $txtIp.Text = '192.168.10.1'
    $txtIp.Location = New-Object System.Drawing.Point(86, 186)
    $txtIp.Size = New-Object System.Drawing.Size(150, 24)
    $dlg.Controls.Add($txtIp)

    $lblPfx = New-Object System.Windows.Forms.Label
    $lblPfx.Text = '前缀长度：'
    $lblPfx.Location = New-Object System.Drawing.Point(258, 190)
    $lblPfx.AutoSize = $true
    $dlg.Controls.Add($lblPfx)

    $txtPrefix = New-Object System.Windows.Forms.TextBox
    $txtPrefix.Text = '24'
    $txtPrefix.Location = New-Object System.Drawing.Point(334, 186)
    $txtPrefix.Size = New-Object System.Drawing.Size(50, 24)
    $dlg.Controls.Add($txtPrefix)

    $lblGw = New-Object System.Windows.Forms.Label
    $lblGw.Text = '网关(可空)：'
    $lblGw.Location = New-Object System.Drawing.Point(406, 190)
    $lblGw.AutoSize = $true
    $dlg.Controls.Add($lblGw)

    $txtGw = New-Object System.Windows.Forms.TextBox
    $txtGw.Location = New-Object System.Drawing.Point(496, 186)
    $txtGw.Size = New-Object System.Drawing.Size(98, 24)
    $dlg.Controls.Add($txtGw)

    $lblMsg = New-Object System.Windows.Forms.Label
    $lblMsg.Text = '提示：改 IP 瞬间网络会断一下，属于正常。'
    $lblMsg.Location = New-Object System.Drawing.Point(14, 232)
    $lblMsg.Size = New-Object System.Drawing.Size(580, 40)
    $lblMsg.ForeColor = [System.Drawing.Color]::DimGray
    $dlg.Controls.Add($lblMsg)

    $btnApply = New-Object System.Windows.Forms.Button
    $btnApply.Text = '应用'
    $btnApply.Location = New-Object System.Drawing.Point(14, 290)
    $btnApply.Size = New-Object System.Drawing.Size(110, 34)
    $btnApply.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
    $btnApply.ForeColor = [System.Drawing.Color]::White
    $btnApply.FlatStyle = 'Flat'
    $dlg.Controls.Add($btnApply)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = '刷新'
    $btnRefresh.Location = New-Object System.Drawing.Point(134, 290)
    $btnRefresh.Size = New-Object System.Drawing.Size(80, 34)
    $btnRefresh.FlatStyle = 'Flat'
    $dlg.Controls.Add($btnRefresh)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = '关闭'
    $btnClose.Location = New-Object System.Drawing.Point(494, 290)
    $btnClose.Size = New-Object System.Drawing.Size(100, 34)
    $btnClose.FlatStyle = 'Flat'
    $dlg.Controls.Add($btnClose)

    $N = @{
        Dlg = $dlg; CboAd = $cboAd; LblCur = $lblCur; RbDhcp = $rbDhcp; RbStatic = $rbStatic
        TxtIp = $txtIp; TxtPrefix = $txtPrefix; TxtGw = $txtGw; LblMsg = $lblMsg
        BtnRefresh = $btnRefresh; BtnApply = $btnApply; Adapters = @()
    }
    $dlg.Tag = $N
    $script:NetDlg = $N

    # 事件只做转发（脚本作用域里用 $script:NetDlg 取上下文）
    $btnRefresh.Add_Click({ param($s, $e) Invoke-NetRefreshList; Invoke-NetShowCur })
    $cboAd.Add_SelectedIndexChanged({ param($s, $e) Invoke-NetShowCur })
    $btnClose.Add_Click({ param($s, $e) $script:NetDlg.Dlg.Close() })
    $btnApply.Add_Click({ param($s, $e) Invoke-NetApply })

    Invoke-NetRefreshList
    Invoke-NetShowCur
    if ($script:SmokeMode) {
        $dlg.Show()
        [System.Windows.Forms.Application]::DoEvents()
        if ($script:UiTestMode) {
            $btnRefresh.PerformClick()
            [System.Windows.Forms.Application]::DoEvents()
            Write-Output ('UITEST_NET_CUR=' + $lblCur.Text)
        }
        Start-Sleep -Milliseconds 300
        try {
            $bmp = New-Object System.Drawing.Bitmap($dlg.Width, $dlg.Height)
            $dlg.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $dlg.Width, $dlg.Height)))
            $bmp.Save((Join-Path $PSScriptRoot '_g_preview_net.png'), [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        } catch { }
        $dlg.Close()
    } else {
        [void]$dlg.ShowDialog()
    }
}

# ---------------- 主窗口逻辑（脚本级函数，上下文在 $script:Main） ----------------
function Invoke-MainBrowseShare {
    $M = $script:Main
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择要共享出去的目录'
    $dlg.ShowNewFolderButton = $true
    if ($dlg.ShowDialog() -eq 'OK') { $M.TxtSharePath.Text = $dlg.SelectedPath }
    $dlg.Dispose()
}

function Invoke-MainListenClick {
    if ($script:Busy) { return }
    $M = $script:Main
    $script:Busy = $true
    $oldCursor = [System.Windows.Forms.Cursor]::Current
    $oldListen = $true; $oldConnect = $true
    try {
        try { [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::WaitCursor } catch { }
        if ($M) {
            $oldListen = $M.BtnListen.Enabled; $oldConnect = $M.BtnConnect.Enabled
            $M.BtnListen.Enabled = $false; $M.BtnConnect.Enabled = $false
        }
        Invoke-MainListenClickCore
    } finally {
        $script:Busy = $false
        try {
            if ($M) { $M.BtnListen.Enabled = $oldListen; $M.BtnConnect.Enabled = $oldConnect }
            [System.Windows.Forms.Cursor]::Current = $oldCursor
        } catch { }
    }
}

function Invoke-MainListenClickCore {
    $M = $script:Main
    try {
        if ($script:Listening) {
            $r = [System.Windows.Forms.MessageBox]::Show("停止监听会删除共享 $($script:ShareName)（账号保留）。继续？", '确认', 'YesNo', 'Question')
            if ($r -ne 'Yes') { return }
            if ($script:WatchTimer) { $script:WatchTimer.Stop() }
            foreach ($msg in (Remove-ShareDeploy -Share $script:ShareName)) { Add-Log $msg }
            try { Remove-LocalPeerFiles } catch { }
            $script:Listening = $false
            $script:ShareReady = $false
            $M.BtnListen.Text = '开始监听'
            $M.LblListenState.Text = '未监听'
            $M.LblListenState.ForeColor = [System.Drawing.Color]::DimGray
            Save-Session
            return
        }

        $script:SharePath = $M.TxtSharePath.Text.Trim()
        $script:ShareName = $M.TxtShareName.Text.Trim()
        $script:SmbUser = $M.TxtUser.Text.Trim()
        $script:SmbPwd = $M.TxtPwd.Text
        if (-not $script:SharePath -or -not $script:ShareName -or -not $script:SmbUser -or -not $script:SmbPwd) {
            [System.Windows.Forms.MessageBox]::Show('共享目录 / 共享名 / 账号 / 密码 都要填。', '提示') | Out-Null
            return
        }
        Add-Log "开始部署本机共享：$($script:SharePath) -> \\$env:COMPUTERNAME\$($script:ShareName)（账号 $($script:SmbUser)）"
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        # Initialize-Share 内部每步实时写日志（不再等函数结束才一起输出）
        $res = Initialize-Share -Path $script:SharePath -Share $script:ShareName -User $script:SmbUser -Pwd $script:SmbPwd
        if (-not $res.Ok) {
            Add-Log '部署失败，监听未开启（看上面哪一步失败）'
            $M.LblListenState.Text = '部署失败'
            $M.LblListenState.ForeColor = [System.Drawing.Color]::Firebrick
            return
        }
        $script:Listening = $true
        $script:ShareReady = $true
        $ips = @(Get-LocalIPv4)
        $firstIp = if ($ips.Count -gt 0) { [string]$ips[0] } else { '(未识别到本机IP)' }
        $M.BtnListen.Text = '停止监听'
        $M.LblListenState.Text = "监听中：\\$firstIp\$($script:ShareName)  账号 $($script:SmbUser)  端口 $($script:Port)"
        $M.LblListenState.ForeColor = [System.Drawing.Color]::FromArgb(0, 130, 60)
        Add-Log ("监听已开启。本机 IP：" + ($ips -join ', '))
        if ($ips.Count -le 1) {
            Add-Log "对方在我这台填：IP=$firstIp  账号=$($script:SmbUser)  密码=$($script:SmbPwd)  端口=$($script:Port)"
        } else {
            Add-Log "本机有 $($ips.Count) 个 IP（有线排前），对方填哪个通就用哪个："
            foreach ($ip in $ips) {
                Add-Log "  填法：IP=$ip  账号=$($script:SmbUser)  密码=$($script:SmbPwd)  端口=$($script:Port)"
            }
        }
        if ($script:WatchTimer) { $script:WatchTimer.Start() }
        if ($script:HeartbeatTimer) { try { $script:HeartbeatTimer.Start() } catch { } }
        Add-History -Kind 'users' -Value $script:SmbUser
        Add-History -Kind 'pwds' -Value $script:SmbPwd
        Save-Session
    } catch {
        Add-Log ("开始监听出错：" + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show("操作出错：`r`n$($_.Exception.Message)", '错误') | Out-Null
    }
}

function Invoke-MainConnectClick {
    if ($script:Busy) { return }
    $M = $script:Main
    $script:Busy = $true
    $oldCursor = [System.Windows.Forms.Cursor]::Current
    $oldListen = $true; $oldConnect = $true
    try {
        try { [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::WaitCursor } catch { }
        if ($M) {
            $oldListen = $M.BtnListen.Enabled; $oldConnect = $M.BtnConnect.Enabled
            $M.BtnListen.Enabled = $false; $M.BtnConnect.Enabled = $false
        }
        Invoke-MainConnectClickCore
    } finally {
        $script:Busy = $false
        try {
            if ($M) { $M.BtnListen.Enabled = $oldListen; $M.BtnConnect.Enabled = $oldConnect }
            [System.Windows.Forms.Cursor]::Current = $oldCursor
        } catch { }
    }
}

function Invoke-MainConnectClickCore {
    $M = $script:Main
    try {
        $peerInput = $M.TxtPeerHost.Text.Trim()
        if (-not $peerInput) { [System.Windows.Forms.MessageBox]::Show('先填对方计算机名或 IP。', '提示') | Out-Null; return }
        $peerUser = $M.TxtPeerUser.Text.Trim()
        $peerPwd = $M.TxtPeerPwd.Text
        $port = 445
        [void][int]::TryParse($M.TxtPort.Text.Trim(), [ref]$port)

        # 设备名 -> IP：界面/日志保留设备名，底层 TCP 和 UNC 一律用解析出的 IP
        $peerIp = Resolve-HostToIp -Name $peerInput
        if (-not $peerIp) {
            Add-Log "解析不到「$peerInput」的 IP：既不是 IP，也没查到对应地址（检查是否同一网段 / 可先用 IP 试）"
            [System.Windows.Forms.MessageBox]::Show("解析不到 $peerInput 的 IP。`r`n可以填对方 IP，或确认两台在同一网段、对方主机名可被解析。", '连接失败') | Out-Null
            return
        }
        $isIpInput = ($peerInput -match '^\d{1,3}(\.\d{1,3}){3}$')
        if ($peerIp -ne $peerInput) { Add-Log "名称解析：$peerInput → $(Get-RouteText -RemoteIp $peerIp)（底层统一用 IP 传输）" }

        Add-Log "正在测试 $peerInput（$peerIp）连通性（TCP $port）..."
        if (-not (Test-TcpPort -Server $peerIp -Port $port -TimeoutMs 2000)) {
            Add-Log "TCP $port 不通：对方没点「开始监听」、没放行 445，或网络不通"
            [System.Windows.Forms.MessageBox]::Show("连不上 $peerInput（$peerIp）的 $port 端口。`r`n请确认对方已点「开始监听」。", '连接失败') | Out-Null
            return
        }
        Add-Log "TCP $port 通过，正在用账号 $peerUser 验证凭据并读写测试..."

        $serverName = if ($isIpInput) { Resolve-PeerName -Server $peerIp } else { $peerInput }
        $shareTried = $M.TxtShareName.Text.Trim()
        if (-not $shareTried) { $shareTried = 'TransferIn' }
        $r = Connect-Share -Server $peerIp -Share $shareTried -ServerName $serverName -User $peerUser -Pwd $peerPwd
        if (-not $r.Ok) {
            Add-Log "连接失败（$($r.FullUser)）：$($r.Message)"
            [System.Windows.Forms.MessageBox]::Show("凭据或共享验证失败：`r`n$($r.Message)`r`n`r`n常见原因：对方全限定账号应为「$serverName\$peerUser」；密码不一致；或对方共享名不是 $shareTried。", '连接失败') | Out-Null
            return
        }
        Add-Log "已连上 $serverName（$peerIp）\\$shareTried（身份 $($r.FullUser)）"
        Add-History -Kind 'hosts' -Value $peerInput
        Add-History -Kind 'users' -Value $peerUser
        Add-History -Kind 'pwds' -Value $peerPwd
        $script:Peers[$peerIp] = @{ Host = $serverName; Ip = $peerIp; Share = $shareTried }

        # 本机也自动开放，双方才能互传/互开三栏
        if (-not $script:ShareReady) {
            $script:SharePath = $M.TxtSharePath.Text.Trim()
            $script:ShareName = $M.TxtShareName.Text.Trim()
            $script:SmbUser = $M.TxtUser.Text.Trim()
            $script:SmbPwd = $M.TxtPwd.Text
            if ($script:SharePath -and $script:ShareName -and $script:SmbUser -and $script:SmbPwd) {
                Add-Log '自动部署本机共享（让对方也能连进来）...'
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                # 每步实时输出（含耗时），界面不会假死
                $res = Initialize-Share -Path $script:SharePath -Share $script:ShareName -User $script:SmbUser -Pwd $script:SmbPwd
                if ($res.Ok) {
                    $script:Listening = $true
                    $script:ShareReady = $true
                    $M.BtnListen.Text = '停止监听'
                    $ips = @(Get-LocalIPv4)
                    $firstIp = if ($ips.Count -gt 0) { [string]$ips[0] } else { '(未识别到本机IP)' }
                    $M.LblListenState.Text = "监听中：\\$firstIp\$($script:ShareName)  账号 $($script:SmbUser)  端口 $($script:Port)"
                    $M.LblListenState.ForeColor = [System.Drawing.Color]::FromArgb(0, 130, 60)
                    if ($script:HeartbeatTimer) { try { $script:HeartbeatTimer.Start() } catch { } }
                }
            }
        }

        # 把本机握手写给对方（对方据此回连并弹出它那一侧的三栏）
        try {
            if ($script:ShareReady) {
                $my = Get-MyHandshake -PeerIp $peerIp
                Write-Handshake -Dir "\\$peerIp\$shareTried\_peer" -Info $my
                Add-Log "已把本机握手写入对方共享（对方将自动弹出传输窗口）"
            }
        } catch { Add-Log "写握手失败（不影响本次传输）：$($_.Exception.Message)" }

        $key = $serverName
        $win = Open-PeerWindow -PeerHost $serverName -PeerIp $peerIp -PeerShare $shareTried -Key $key -PeerUser $peerUser -PeerPwd $peerPwd
        if ($win) {
            try { $win.Activate() } catch { }
            # 同一个窗口登记到 IP 别名下，避免监听端握手轮询重复弹一个
            if ($peerIp -ne $key) { $script:PeerWindows[$peerIp] = $win }
        }
        if ($script:WatchTimer) { $script:WatchTimer.Start() }
        Save-Session
    } catch {
        Add-Log ("连接出错：" + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show("连接过程出错：`r`n$($_.Exception.Message)", '错误') | Out-Null
    }
}

# 主窗口关闭：释放全部连接/凭据，停止监听（删共享入口），清掉握手/心跳文件，通知对端关窗
function Invoke-MainClosing {
    if ($script:SmokeMode) { return }
    if ($script:Cleaning) { return }
    $script:Cleaning = $true
    try { if ($script:WatchTimer) { $script:WatchTimer.Stop() } } catch { }
    try { if ($script:HeartbeatTimer) { $script:HeartbeatTimer.Stop() } } catch { }

    # 先关三栏窗口（此时 Cleaning=true，Invoke-WinClosed 只收尾窗口，不重复断连）
    foreach ($k in @($script:PeerWindows.Keys)) {
        $f = $script:PeerWindows[$k]
        if ($f) { try { if (-not $f.IsDisposed) { $f.Close() } } catch { } }
    }
    $script:PeerWindows.Clear()

    # 断开到所有对端的 SMB 映射，清除 cmdkey 里保存的凭据，并通知对方关窗
    foreach ($ip in @($script:Peers.Keys)) {
        $p = $script:Peers[$ip]
        try { Send-Bye -Ip $ip -Share ([string]$p.Share) } catch { }
        Disconnect-Peer -Ip $ip -Share ([string]$p.Share)
    }
    $script:Peers.Clear()

    # 清掉本机共享目录里的握手/心跳/告别文件
    try { Remove-LocalPeerFiles } catch { }

    # 停止监听：删除共享入口（本地账号保留）
    $removedShare = $false
    if (($script:ShareReady -or $script:Listening) -and $script:ShareName) {
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $ex = $null
            try { $ex = Get-SmbShare -Name $script:ShareName -ErrorAction SilentlyContinue } catch { }
            if ($ex) {
                try { Remove-SmbShare -Name $script:ShareName -Confirm:$false -Force -ErrorAction Stop; $removedShare = $true } catch { }
            }
        } finally { $ErrorActionPreference = $oldEap }
        $script:Listening = $false
        $script:ShareReady = $false
    }
    try { Remove-Item -LiteralPath $script:SessionFile -Force -ErrorAction SilentlyContinue } catch { }
    Add-Log ("程序关闭：已断开全部 SMB 连接、清除凭据" + $(if ($removedShare) { "，已删除共享入口 $($script:ShareName) 停止监听" } else { '，已停止监听' }))
}

# ---------------- 主窗口（TCP 助手风格） ----------------
function New-MainForm {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = '传输助手 · 局域网 SMB'
    $form.Size = New-Object System.Drawing.Size(880, 660)
    $form.StartPosition = 'CenterScreen'
    $form.MinimumSize = New-Object System.Drawing.Size(820, 560)
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    # --- 本机监听 ---
    $gbListen = New-Object System.Windows.Forms.GroupBox
    $gbListen.Text = '本机监听（接收端）— 下面的账号/密码是对方连你这台时用的凭据'
    $gbListen.Location = New-Object System.Drawing.Point(12, 10)
    $gbListen.Size = New-Object System.Drawing.Size(840, 158)

    $lblSP = New-Object System.Windows.Forms.Label
    $lblSP.Text = '共享目录：'; $lblSP.Location = New-Object System.Drawing.Point(14, 26); $lblSP.AutoSize = $true
    $gbListen.Controls.Add($lblSP)

    $txtSharePath = New-Object System.Windows.Forms.TextBox
    $txtSharePath.Text = 'D:\'; $txtSharePath.Location = New-Object System.Drawing.Point(90, 22); $txtSharePath.Size = New-Object System.Drawing.Size(560, 24)
    $gbListen.Controls.Add($txtSharePath)

    $btnBrowseShare = New-Object System.Windows.Forms.Button
    $btnBrowseShare.Text = '浏览...'; $btnBrowseShare.Location = New-Object System.Drawing.Point(662, 20); $btnBrowseShare.Size = New-Object System.Drawing.Size(74, 28)
    $gbListen.Controls.Add($btnBrowseShare)

    $lblSN = New-Object System.Windows.Forms.Label
    $lblSN.Text = '共享名：'; $lblSN.Location = New-Object System.Drawing.Point(14, 60); $lblSN.AutoSize = $true
    $gbListen.Controls.Add($lblSN)

    $txtShareName = New-Object System.Windows.Forms.TextBox
    $txtShareName.Text = 'TransferIn'; $txtShareName.Location = New-Object System.Drawing.Point(90, 56); $txtShareName.Size = New-Object System.Drawing.Size(170, 24)
    $gbListen.Controls.Add($txtShareName)

    $lblUser = New-Object System.Windows.Forms.Label
    $lblUser.Text = '账号：'; $lblUser.Location = New-Object System.Drawing.Point(300, 60); $lblUser.AutoSize = $true
    $gbListen.Controls.Add($lblUser)

    $txtUser = New-HistoryCombo -Kind 'users' -Default 'admin' -X 350 -Y 56 -W 120 -H 24
    $gbListen.Controls.Add($txtUser)

    $lblPwd = New-Object System.Windows.Forms.Label
    $lblPwd.Text = '密码：'; $lblPwd.Location = New-Object System.Drawing.Point(500, 60); $lblPwd.AutoSize = $true
    $gbListen.Controls.Add($lblPwd)

    $txtPwd = New-HistoryCombo -Kind 'pwds' -Default '1' -X 550 -Y 56 -W 170 -H 24
    $gbListen.Controls.Add($txtPwd)

    $btnListen = New-Object System.Windows.Forms.Button
    $btnListen.Text = '开始监听'
    $btnListen.Location = New-Object System.Drawing.Point(14, 96)
    $btnListen.Size = New-Object System.Drawing.Size(130, 34)
    $btnListen.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
    $btnListen.ForeColor = [System.Drawing.Color]::White
    $btnListen.FlatStyle = 'Flat'
    $gbListen.Controls.Add($btnListen)

    $lblListenState = New-Object System.Windows.Forms.Label
    $lblListenState.Text = '未监听'
    $lblListenState.Location = New-Object System.Drawing.Point(160, 102)
    $lblListenState.AutoSize = $true
    $lblListenState.ForeColor = [System.Drawing.Color]::DimGray
    $gbListen.Controls.Add($lblListenState)

    $form.Controls.Add($gbListen)

    # --- 连接对方 ---
    $gbConn = New-Object System.Windows.Forms.GroupBox
    $gbConn.Text = '连接对方（发送端）'
    $gbConn.Location = New-Object System.Drawing.Point(12, 178)
    $gbConn.Size = New-Object System.Drawing.Size(840, 112)

    $lblHost = New-Object System.Windows.Forms.Label
    $lblHost.Text = '对方名称/IP：'; $lblHost.Location = New-Object System.Drawing.Point(14, 30); $lblHost.AutoSize = $true
    $gbConn.Controls.Add($lblHost)

    $txtPeerHost = New-HistoryCombo -Kind 'hosts' -Default '' -X 110 -Y 26 -W 220 -H 24
    $gbConn.Controls.Add($txtPeerHost)

    $lblPort = New-Object System.Windows.Forms.Label
    $lblPort.Text = '端口：'; $lblPort.Location = New-Object System.Drawing.Point(350, 30); $lblPort.AutoSize = $true
    $gbConn.Controls.Add($lblPort)

    $txtPort = New-Object System.Windows.Forms.TextBox
    $txtPort.Text = '445'; $txtPort.Location = New-Object System.Drawing.Point(400, 26); $txtPort.Size = New-Object System.Drawing.Size(64, 24)
    $gbConn.Controls.Add($txtPort)

    $lblPU = New-Object System.Windows.Forms.Label
    $lblPU.Text = '账号：'; $lblPU.Location = New-Object System.Drawing.Point(488, 30); $lblPU.AutoSize = $true
    $gbConn.Controls.Add($lblPU)

    $txtPeerUser = New-HistoryCombo -Kind 'users' -Default 'admin' -X 538 -Y 26 -W 120 -H 24
    $gbConn.Controls.Add($txtPeerUser)

    $lblPP = New-Object System.Windows.Forms.Label
    $lblPP.Text = '密码：'; $lblPP.Location = New-Object System.Drawing.Point(14, 64); $lblPP.AutoSize = $true
    $gbConn.Controls.Add($lblPP)

    $txtPeerPwd = New-HistoryCombo -Kind 'pwds' -Default '1' -X 110 -Y 60 -W 220 -H 24
    $gbConn.Controls.Add($txtPeerPwd)

    $btnConnect = New-Object System.Windows.Forms.Button
    $btnConnect.Text = '连接'
    $btnConnect.Location = New-Object System.Drawing.Point(680, 26)
    $btnConnect.Size = New-Object System.Drawing.Size(140, 60)
    $btnConnect.BackColor = [System.Drawing.Color]::FromArgb(0, 153, 100)
    $btnConnect.ForeColor = [System.Drawing.Color]::White
    $btnConnect.FlatStyle = 'Flat'
    $gbConn.Controls.Add($btnConnect)

    $form.Controls.Add($gbConn)

    $lblLog = New-Object System.Windows.Forms.Label
    $lblLog.Text = '运行日志'
    $lblLog.Location = New-Object System.Drawing.Point(14, 298)
    $lblLog.AutoSize = $true
    $form.Controls.Add($lblLog)

    $btnNet = New-Object System.Windows.Forms.Button
    $btnNet.Text = '网络设置（直连静态IP）...'
    $btnNet.Location = New-Object System.Drawing.Point(690, 292)
    $btnNet.Size = New-Object System.Drawing.Size(162, 26)
    $btnNet.Anchor = 'Top,Right'
    $btnNet.FlatStyle = 'Flat'
    $form.Controls.Add($btnNet)

    $rtb = New-Object System.Windows.Forms.TextBox
    $rtb.Multiline = $true
    $rtb.ReadOnly = $true
    $rtb.ScrollBars = 'Vertical'
    $rtb.Location = New-Object System.Drawing.Point(12, 322)
    $rtb.Size = New-Object System.Drawing.Size(840, 290)
    $rtb.Anchor = 'Top,Bottom,Left,Right'
    $rtb.BackColor = [System.Drawing.Color]::White
    $rtb.Font = New-Object System.Drawing.Font('Consolas', 9)
    $form.Controls.Add($rtb)

    $script:LogBox = $rtb

    # 提示气泡：把“监听端账号密码是干嘛的/共享名是什么”说清楚
    $script:Tip = New-Object System.Windows.Forms.ToolTip
    $script:Tip.AutomaticDelay = 300
    $script:Tip.SetToolTip($txtSharePath, '本方案通过下面的共享名把这台机器上的这个目录开放给对方；默认整个 D 盘（D:\）')
    $script:Tip.SetToolTip($txtShareName, '网络路径里那一段：\\本机IP\共享名（如 \\192.168.10.1\TransferIn）。它是共享入口名，不是文件夹名，默认仍叫 TransferIn')
    $script:Tip.SetToolTip($txtUser, '对方连你这台时用的账号：开始监听会在本机创建/同步这个本地 Windows 账号，并把共享授权给它')
    $script:Tip.SetToolTip($txtPwd, '对方连你这台时用的密码（同步到本机这个传输账号）')
    $script:Tip.SetToolTip($txtPeerHost, '对方计算机名或 IP；下拉是连过的历史，点条目右侧 × 删除该条')
    $script:Tip.SetToolTip($txtPeerUser, '对方机器上的传输账号；下拉是历史，点 × 删除')
    $script:Tip.SetToolTip($txtPeerPwd, '对方账号的密码；下拉是历史，点 × 删除')

    # 主窗口上下文 + 事件转发
    $M = @{
        Form = $form
        TxtSharePath = $txtSharePath; TxtShareName = $txtShareName; TxtUser = $txtUser; TxtPwd = $txtPwd
        BtnListen = $btnListen; LblListenState = $lblListenState
        TxtPeerHost = $txtPeerHost; TxtPort = $txtPort; TxtPeerUser = $txtPeerUser; TxtPeerPwd = $txtPeerPwd
        BtnConnect = $btnConnect; BtnBrowseShare = $btnBrowseShare; BtnNet = $btnNet; LogBox = $rtb
    }
    $form.Tag = $M
    $script:Main = $M

    $btnBrowseShare.Add_Click({ param($s, $e) Invoke-MainBrowseShare })
    $btnNet.Add_Click({ param($s, $e) Show-NetworkDialog })
    $btnListen.Add_Click({ param($s, $e) Invoke-MainListenClick })
    $btnConnect.Add_Click({ param($s, $e) Invoke-MainConnectClick })
    $form.Add_FormClosing({ param($s, $e) Invoke-MainClosing })

    return $form
}

# ---------------- 握手轮询（监听端发现对方连入后弹三栏） ----------------
function Invoke-WatchTick {
    if (-not $script:ShareReady) { return }
    try {
        $peerDir = Join-Path $script:SharePath '_peer'
        if (-not (Test-Path -LiteralPath $peerDir)) { return }
        $files = @(Get-ChildItem -LiteralPath $peerDir -Filter *.json -ErrorAction SilentlyContinue)
        $now = Get-Date
        foreach ($f in $files) {
            if ($f.Name -like 'hb-*') { continue }
            if ($f.Name -like 'bye-*.json') {
                # 对方关闭程序/断开连接的通知：关掉对应三栏窗口并断开本机到它的连接
                $b = $null
                try { $b = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
                try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } catch { }
                if ($b -and [string]$b.host -and ([string]$b.host -ne $env:COMPUTERNAME)) {
                    $bIp = [string]$b.ip
                    try {
                        Close-PeerByHost -HostName ([string]$b.host) -Ip $bIp -Why ("对方 {0} 已关闭/退出" -f $b.host)
                    } catch { Add-Log "处理对方退出通知出错：$($_.Exception.Message)" }
                }
                continue
            }
            try { $j = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
            if (-not $j -or -not $j.ip) { continue }
            if ([string]$j.host -eq $env:COMPUTERNAME) { continue }
            $key = [string]$j.ip
            $sig = "$($j.host)|$($j.ip)|$($j.time)"
            if ($script:HandledHandshakes.ContainsKey($sig)) { continue }
            if ($script:PeerWindows.ContainsKey($key)) {
                # 窗口已经开着（或本机刚主动连过对方）：这份握手不用再处理，删掉防关窗后又弹出来
                $script:HandledHandshakes[$sig] = $true
                try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } catch { }
                continue
            }
            # 同一对端失败后冷却 15 秒再试，避免每个 tick 都刷屏
            if ($script:WatchAttempts.ContainsKey($key) -and ($now - $script:WatchAttempts[$key]).TotalSeconds -lt 15) { continue }
            $script:WatchAttempts[$key] = $now
            Add-Log "发现 $($j.host)（$($j.ip)）握手，正在回连..."
            try {
                $r = Connect-Share -Server $j.ip -Share $j.share -ServerName $j.host -User $j.user -Pwd $j.pass
                if (-not $r.Ok) {
                    Add-Log "回连 $($j.host) 失败：$($r.Message)（15 秒后自动再试）"
                    continue
                }
                $script:Peers[[string]$j.ip] = @{ Host = [string]$j.host; Ip = [string]$j.ip; Share = [string]$j.share }
                $null = Open-PeerWindow -PeerHost $j.host -PeerIp $j.ip -PeerShare $j.share -Key $key -PeerUser $j.user -PeerPwd $j.pass
                Add-Log "已与 $($j.host) 建立双向传输窗口"
                $script:HandledHandshakes[$sig] = $true
                $script:WatchAttempts.Remove($key)
                try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } catch { }
                try {
                    $my = Get-MyHandshake -PeerIp $j.ip
                    Write-Handshake -Dir "\\$($j.ip)\$($j.share)\_peer" -Info $my
                } catch { }
                Save-Session
            } catch {
                Add-Log "回连 $($j.host) 出错：$($_.Exception.Message)（15 秒后自动再试）"
            }
        }
    } catch {
        Add-Log "握手轮询异常：$($_.Exception.Message)"
    }
}

function Initialize-WatchTimer {
    $script:WatchTimer = New-Object System.Windows.Forms.Timer
    $script:WatchTimer.Interval = 1200
    $script:WatchTimer.Add_Tick({ param($s, $e) Invoke-WatchTick })
}

# ---------------- 启动 ----------------
$isAdmin = $false
try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }

if (-not $isAdmin -and -not $script:SmokeMode) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $PSCommandPath + '"'))
    exit
}

Initialize-History
Initialize-HistoryFilter
Initialize-WatchTimer
Initialize-HeartbeatTimer
$mainForm = New-MainForm

if (-not $script:SmokeMode) {
    # 上次被强杀残留的共享/连接/凭据：启动时自动清掉（正常退出不会留 session.json）
    try { Invoke-StaleSessionCleanup } catch { }
    try { if ($script:HeartbeatTimer) { $script:HeartbeatTimer.Start() } } catch { }
}

if ($script:SmokeMode) {
    Add-Log '冒烟测试开始'
    $mainForm.Show()
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 500
    $bmp = New-Object System.Drawing.Bitmap($mainForm.Width, $mainForm.Height)
    $mainForm.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $mainForm.Width, $mainForm.Height)))
    $bmp.Save((Join-Path $PSScriptRoot '_g_preview_main.png'), [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Write-Output 'SMOKE_MAIN_OK'

    try {
        $demo = Join-Path $env:TEMP 'TransferAssistant\demo'
        if (-not (Test-Path -LiteralPath $demo)) {
            New-Item -ItemType Directory -Path $demo -Force | Out-Null
            1..5 | ForEach-Object { Set-Content -LiteralPath (Join-Path $demo ("sample{0}.txt" -f $_)) -Value ('demo ' + $_) -Encoding UTF8 }
            New-Item -ItemType Directory -Path (Join-Path $demo '子目录A') -Force | Out-Null
        }
        $sj = Join-Path $env:TEMP 'TransferAssistant\smoke_job.bin'
        $buf = New-Object byte[] (256 * 1024)
        (New-Object Random 7).NextBytes($buf)
        [System.IO.File]::WriteAllBytes($sj, $buf)
        $pwin = Open-PeerWindow -PeerHost 'DEMO' -PeerIp '127.0.0.1' -PeerShare 'TransferIn' -Key 'smoke' -SmokeRemote $demo -SmokeJobSrc $sj
        [System.Windows.Forms.Application]::DoEvents()
        Write-Output 'SMOKE_PEER_OK'
        try { $pwin.Close() } catch { }
        Show-NetworkDialog
        Write-Output 'SMOKE_NET_OK'

        if ($script:UiTestMode) {
            # 逐项点击事件，验证“事件 -> 脚本级函数 -> 界面”整条链路（$UiTest 仅自测用）
            $demoM = $script:Main
            $demoM.BtnListen.PerformClick()
            [System.Windows.Forms.Application]::DoEvents()
            Write-Output ('UITEST_LISTEN_STATE=' + $demoM.LblListenState.Text)
            Write-Output ('UITEST_LISTEN_BTN=' + $demoM.BtnListen.Text)
            Write-Output ('UITEST_LOGTAIL=' + (($script:LogBox.Text -split "`r`n" | Where-Object { $_ } | Select-Object -Last 3) -join ' / '))
        }
        $mainForm.Close()
        Write-Output 'SMOKE_DONE'
        exit 0
    }
    catch {
        Write-Output ('SMOKE_CAUGHT: ' + $_.Exception.Message)
        Write-Output ('SMOKE_AT: ' + $_.ScriptStackTrace)
        exit 9
    }
}

[void]$mainForm.ShowDialog()
