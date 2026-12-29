#Requires -Version 5.1
<#
.SYNOPSIS
    Robocopy 传输助手（WinForms 图形界面）。
.DESCRIPTION
    零依赖：只用 Windows 自带的 PowerShell + WinForms + robocopy，不需要安装任何东西。
    双击同目录的 Start-RobocopyGUI.bat 即可打开。
    页签 1「文件传输」：选源目录/目标目录、线程数、重试、续传开关，实时看日志与退出码解释，可停止。
    页签 2「接收端共享设置」：一键调用 01-Setup-Receiver.ps1（会弹 UAC 提权）。
#>
param(
    [switch]$SmokeTest,
    [string]$SmokeSrc,
    [string]$SmokeDst
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------- 状态变量 ----------------
$script:proc = $null
$script:logFile = $null
$script:logPos = [long]0
$script:sw = $null
$script:stoppedByUser = $false

$script:codeText = @{
    0 = @('OK', '没有文件需要复制（源和目标已一致，或全部被跳过）', 'Green')
    1 = @('OK', '成功复制了文件', 'Green')
    2 = @('OK', '没有新文件，目标端存在源端没有的文件（未删除）', 'Green')
    3 = @('OK', '成功复制，目标端存在额外文件（未删除）', 'Green')
    4 = @('注意', '存在不匹配的文件/目录，详见日志', 'DarkOrange')
    5 = @('注意', '复制了部分文件，且存在不匹配项，详见日志', 'DarkOrange')
    6 = @('注意', '目标存在额外文件且有不匹配项，详见日志', 'DarkOrange')
    7 = @('注意', '复制完成，但存在额外文件和不匹配项，详见日志', 'DarkOrange')
}

# ---------------- 工具函数 ----------------
function Quote-Path([string]$p) {
    $p = $p.Trim()
    if ($p.Length -gt 3) { $p = $p.TrimEnd('\', '/') }
    return '"' + $p + '"'
}

function Get-LogDir {
    $d = Join-Path $env:TEMP 'robocopy-transfer'
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    return $d
}

# ---------------- 主窗体 ----------------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Robocopy 传输助手'
$form.ClientSize = New-Object System.Drawing.Size(880, 720)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.MinimumSize = New-Object System.Drawing.Size(900, 760)
$form.MaximizeBox = $false

$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$form.Controls.Add($tabs)

$tabTransfer = New-Object System.Windows.Forms.TabPage
$tabTransfer.Text = '文件传输'
$tabs.TabPages.Add($tabTransfer)

$tabSetup = New-Object System.Windows.Forms.TabPage
$tabSetup.Text = '接收端共享设置'
$tabs.TabPages.Add($tabSetup)

# ================= 页签 1：文件传输 =================
$lblSrc = New-Object System.Windows.Forms.Label
$lblSrc.Text = '源目录：'
$lblSrc.Location = New-Object System.Drawing.Point(16, 24)
$lblSrc.AutoSize = $true
$tabTransfer.Controls.Add($lblSrc)

$txtSrc = New-Object System.Windows.Forms.TextBox
$txtSrc.Location = New-Object System.Drawing.Point(90, 20)
$txtSrc.Size = New-Object System.Drawing.Size(640, 26)
$tabTransfer.Controls.Add($txtSrc)

$btnSrc = New-Object System.Windows.Forms.Button
$btnSrc.Text = '浏览...'
$btnSrc.Location = New-Object System.Drawing.Point(740, 18)
$btnSrc.Size = New-Object System.Drawing.Size(90, 28)
$tabTransfer.Controls.Add($btnSrc)

$lblDst = New-Object System.Windows.Forms.Label
$lblDst.Text = '目标目录：'
$lblDst.Location = New-Object System.Drawing.Point(16, 62)
$lblDst.AutoSize = $true
$tabTransfer.Controls.Add($lblDst)

$txtDst = New-Object System.Windows.Forms.TextBox
$txtDst.Location = New-Object System.Drawing.Point(90, 58)
$txtDst.Size = New-Object System.Drawing.Size(640, 26)
$tabTransfer.Controls.Add($txtDst)

$btnDst = New-Object System.Windows.Forms.Button
$btnDst.Text = '浏览...'
$btnDst.Location = New-Object System.Drawing.Point(740, 56)
$btnDst.Size = New-Object System.Drawing.Size(90, 28)
$tabTransfer.Controls.Add($btnDst)

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = '支持直接粘贴 UNC 路径，如 \\192.168.10.2\TransferIn\data；推（本地→共享）或拉（共享→本地）都可以。'
$lblHint.Location = New-Object System.Drawing.Point(90, 90)
$lblHint.AutoSize = $true
$lblHint.ForeColor = [System.Drawing.Color]::DimGray
$tabTransfer.Controls.Add($lblHint)

$grpOpt = New-Object System.Windows.Forms.GroupBox
$grpOpt.Text = '传输参数'
$grpOpt.Location = New-Object System.Drawing.Point(16, 118)
$grpOpt.Size = New-Object System.Drawing.Size(840, 108)
$tabTransfer.Controls.Add($grpOpt)

$lblMt = New-Object System.Windows.Forms.Label
$lblMt.Text = '并发线程 /MT：'
$lblMt.Location = New-Object System.Drawing.Point(16, 30)
$lblMt.AutoSize = $true
$grpOpt.Controls.Add($lblMt)

$numThreads = New-Object System.Windows.Forms.NumericUpDown
$numThreads.Location = New-Object System.Drawing.Point(115, 27)
$numThreads.Size = New-Object System.Drawing.Size(70, 26)
$numThreads.Minimum = 1
$numThreads.Maximum = 128
$numThreads.Value = 32
$grpOpt.Controls.Add($numThreads)

$lblR = New-Object System.Windows.Forms.Label
$lblR.Text = '重试次数 /R：'
$lblR.Location = New-Object System.Drawing.Point(215, 30)
$lblR.AutoSize = $true
$grpOpt.Controls.Add($lblR)

$numRetries = New-Object System.Windows.Forms.NumericUpDown
$numRetries.Location = New-Object System.Drawing.Point(305, 27)
$numRetries.Size = New-Object System.Drawing.Size(70, 26)
$numRetries.Minimum = 0
$numRetries.Maximum = 1000
$numRetries.Value = 5
$grpOpt.Controls.Add($numRetries)

$lblW = New-Object System.Windows.Forms.Label
$lblW.Text = '重试间隔秒 /W：'
$lblW.Location = New-Object System.Drawing.Point(405, 30)
$lblW.AutoSize = $true
$grpOpt.Controls.Add($lblW)

$numWait = New-Object System.Windows.Forms.NumericUpDown
$numWait.Location = New-Object System.Drawing.Point(515, 27)
$numWait.Size = New-Object System.Drawing.Size(70, 26)
$numWait.Minimum = 0
$numWait.Maximum = 600
$numWait.Value = 3
$grpOpt.Controls.Add($numWait)

$chkRestart = New-Object System.Windows.Forms.CheckBox
$chkRestart.Text = '断点续传 /Z（大文件用，大量小文件别勾）'
$chkRestart.Location = New-Object System.Drawing.Point(16, 66)
$chkRestart.AutoSize = $true
$grpOpt.Controls.Add($chkRestart)

$chkUnbuf = New-Object System.Windows.Forms.CheckBox
$chkUnbuf.Text = '无缓冲 /J（大文件用）'
$chkUnbuf.Location = New-Object System.Drawing.Point(360, 66)
$chkUnbuf.AutoSize = $true
$grpOpt.Controls.Add($chkUnbuf)

$chkMirror = New-Object System.Windows.Forms.CheckBox
$chkMirror.Text = '镜像 /MIR（会删除目标端多余文件）'
$chkMirror.Location = New-Object System.Drawing.Point(560, 66)
$chkMirror.AutoSize = $true
$chkMirror.ForeColor = [System.Drawing.Color]::Firebrick
$grpOpt.Controls.Add($chkMirror)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '开始传输'
$btnStart.Location = New-Object System.Drawing.Point(16, 240)
$btnStart.Size = New-Object System.Drawing.Size(130, 36)
$btnStart.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
$btnStart.ForeColor = [System.Drawing.Color]::White
$btnStart.FlatStyle = 'Flat'
$tabTransfer.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止'
$btnStop.Location = New-Object System.Drawing.Point(156, 240)
$btnStop.Size = New-Object System.Drawing.Size(100, 36)
$btnStop.Enabled = $false
$tabTransfer.Controls.Add($btnStop)

$btnOpenLog = New-Object System.Windows.Forms.Button
$btnOpenLog.Text = '打开日志目录'
$btnOpenLog.Location = New-Object System.Drawing.Point(266, 240)
$btnOpenLog.Size = New-Object System.Drawing.Size(130, 36)
$tabTransfer.Controls.Add($btnOpenLog)

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = '清空显示'
$btnClear.Location = New-Object System.Drawing.Point(406, 240)
$btnClear.Size = New-Object System.Drawing.Size(100, 36)
$tabTransfer.Controls.Add($btnClear)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = '就绪'
$lblStatus.Location = New-Object System.Drawing.Point(16, 292)
$lblStatus.AutoSize = $true
$lblStatus.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
$lblStatus.ForeColor = [System.Drawing.Color]::DimGray
$tabTransfer.Controls.Add($lblStatus)

$lblElapsed = New-Object System.Windows.Forms.Label
$lblElapsed.Text = '已用 00:00'
$lblElapsed.Location = New-Object System.Drawing.Point(760, 294)
$lblElapsed.AutoSize = $true
$tabTransfer.Controls.Add($lblElapsed)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Location = New-Object System.Drawing.Point(16, 322)
$progress.Size = New-Object System.Drawing.Size(840, 16)
$progress.Style = 'Continuous'
$progress.Visible = $false
$tabTransfer.Controls.Add($progress)

$rtb = New-Object System.Windows.Forms.RichTextBox
$rtb.Location = New-Object System.Drawing.Point(16, 348)
$rtb.Size = New-Object System.Drawing.Size(840, 340)
$rtb.Anchor = 'Top,Left,Right,Bottom'
$rtb.ReadOnly = $true
$rtb.BackColor = [System.Drawing.Color]::White
$rtb.Font = New-Object System.Drawing.Font('Consolas', 9)
$rtb.WordWrap = $false
$rtb.DetectUrls = $false
$tabTransfer.Controls.Add($rtb)

# ================= 页签 2：接收端共享设置 =================
$lblSP = New-Object System.Windows.Forms.Label
$lblSP.Text = '共享目录：'
$lblSP.Location = New-Object System.Drawing.Point(16, 24)
$lblSP.AutoSize = $true
$tabSetup.Controls.Add($lblSP)

$txtSharePath = New-Object System.Windows.Forms.TextBox
$txtSharePath.Text = 'D:\TransferIn'
$txtSharePath.Location = New-Object System.Drawing.Point(100, 20)
$txtSharePath.Size = New-Object System.Drawing.Size(640, 26)
$tabSetup.Controls.Add($txtSharePath)

$btnShareBrowse = New-Object System.Windows.Forms.Button
$btnShareBrowse.Text = '浏览...'
$btnShareBrowse.Location = New-Object System.Drawing.Point(750, 18)
$btnShareBrowse.Size = New-Object System.Drawing.Size(90, 28)
$tabSetup.Controls.Add($btnShareBrowse)

$lblSN = New-Object System.Windows.Forms.Label
$lblSN.Text = '共享名：'
$lblSN.Location = New-Object System.Drawing.Point(16, 62)
$lblSN.AutoSize = $true
$tabSetup.Controls.Add($lblSN)

$txtShareName = New-Object System.Windows.Forms.TextBox
$txtShareName.Text = 'TransferIn'
$txtShareName.Location = New-Object System.Drawing.Point(100, 58)
$txtShareName.Size = New-Object System.Drawing.Size(200, 26)
$tabSetup.Controls.Add($txtShareName)

$lblSmbUser = New-Object System.Windows.Forms.Label
$lblSmbUser.Text = '传输账号：'
$lblSmbUser.Location = New-Object System.Drawing.Point(320, 62)
$lblSmbUser.AutoSize = $true
$tabSetup.Controls.Add($lblSmbUser)

$txtSmbUser = New-Object System.Windows.Forms.TextBox
$txtSmbUser.Text = 'admin'
$txtSmbUser.Location = New-Object System.Drawing.Point(400, 58)
$txtSmbUser.Size = New-Object System.Drawing.Size(120, 26)
$tabSetup.Controls.Add($txtSmbUser)

$lblSmbPwd = New-Object System.Windows.Forms.Label
$lblSmbPwd.Text = '密码：'
$lblSmbPwd.Location = New-Object System.Drawing.Point(536, 62)
$lblSmbPwd.AutoSize = $true
$tabSetup.Controls.Add($lblSmbPwd)

$txtSmbPwd = New-Object System.Windows.Forms.TextBox
$txtSmbPwd.Text = '1'
$txtSmbPwd.Location = New-Object System.Drawing.Point(590, 58)
$txtSmbPwd.Size = New-Object System.Drawing.Size(160, 26)
$tabSetup.Controls.Add($txtSmbPwd)

$btnSetup = New-Object System.Windows.Forms.Button
$btnSetup.Text = '一键配置共享（需管理员）'
$btnSetup.Location = New-Object System.Drawing.Point(16, 104)
$btnSetup.Size = New-Object System.Drawing.Size(220, 36)
$btnSetup.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
$btnSetup.ForeColor = [System.Drawing.Color]::White
$btnSetup.FlatStyle = 'Flat'
$tabSetup.Controls.Add($btnSetup)

$lblSetupInfo = New-Object System.Windows.Forms.Label
$lblSetupInfo.Text = "会在本机执行 01-Setup-Receiver.ps1：创建共享目录、建/更新本地传输账号、建立 SMB 共享（仅授权给该账号）、icacls 授 NTFS 权限、防火墙放行 TCP 445、Defender 排除。`r`n完成后把「IP + 账号 + 密码」给发送端：发送端先跑 05-Connect-Share.ps1 存凭据，再填 \\<本机IP>\共享名\子目录。`r`n不要用 Everyone/来宾：Win10/11 默认拒绝 SMB 来宾登录，表现就是 用户名或密码不正确。"
$lblSetupInfo.Location = New-Object System.Drawing.Point(16, 152)
$lblSetupInfo.Size = New-Object System.Drawing.Size(820, 44)
$tabSetup.Controls.Add($lblSetupInfo)

$lblIp = New-Object System.Windows.Forms.Label
$lblIp.Text = '本机 IPv4（点击刷新）：'
$lblIp.Location = New-Object System.Drawing.Point(16, 210)
$lblIp.AutoSize = $true
$tabSetup.Controls.Add($lblIp)

$btnRefreshIp = New-Object System.Windows.Forms.Button
$btnRefreshIp.Text = '刷新'
$btnRefreshIp.Location = New-Object System.Drawing.Point(750, 204)
$btnRefreshIp.Size = New-Object System.Drawing.Size(90, 28)
$tabSetup.Controls.Add($btnRefreshIp)

$txtIpInfo = New-Object System.Windows.Forms.TextBox
$txtIpInfo.Location = New-Object System.Drawing.Point(16, 240)
$txtIpInfo.Size = New-Object System.Drawing.Size(824, 160)
$txtIpInfo.Multiline = $true
$txtIpInfo.ReadOnly = $true
$txtIpInfo.ScrollBars = 'Vertical'
$txtIpInfo.BackColor = [System.Drawing.Color]::White
$tabSetup.Controls.Add($txtIpInfo)

# ---------------- 事件处理 ----------------
$btnSrc.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择源目录'
    $dlg.ShowNewFolderButton = $false
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtSrc.Text = $dlg.SelectedPath }
    $dlg.Dispose()
})

$btnDst.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择目标目录'
    $dlg.ShowNewFolderButton = $true
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtDst.Text = $dlg.SelectedPath }
    $dlg.Dispose()
})

$btnShareBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择要共享出去的目录'
    $dlg.ShowNewFolderButton = $true
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtSharePath.Text = $dlg.SelectedPath }
    $dlg.Dispose()
})

$btnClear.Add_Click({ $rtb.Clear() })

$btnOpenLog.Add_Click({
    $d = Get-LogDir
    Start-Process explorer.exe -ArgumentList ('"' + $d + '"')
})

function Update-LogView {
    if (-not $script:logFile) { return }
    if (-not (Test-Path -LiteralPath $script:logFile)) { return }
    try {
        $fs = [System.IO.File]::Open($script:logFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -gt $script:logPos) {
                [void]$fs.Seek($script:logPos, [System.IO.SeekOrigin]::Begin)
                $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::Default)
                $chunk = $sr.ReadToEnd()
                $script:logPos = $fs.Position
                if ($chunk.Length -gt 0) {
                    $rtb.AppendText($chunk)
                    $lines = $rtb.Lines
                    if ($lines.Count -gt 900) {
                        $rtb.Text = ($lines[($lines.Count - 400)..($lines.Count - 1)] -join "`r`n") + "`r`n"
                    }
                    $rtb.SelectionStart = $rtb.TextLength
                    $rtb.ScrollToCaret()
                }
            }
        }
        finally { $fs.Close() }
    }
    catch { }
}

$btnStart.Add_Click({
    $src = $txtSrc.Text.Trim()
    $dst = $txtDst.Text.Trim()
    if (-not $src -or -not $dst) {
        [System.Windows.Forms.MessageBox]::Show('请先填写源目录和目标目录。', '提示') | Out-Null
        return
    }
    if ($src -eq $dst) {
        [System.Windows.Forms.MessageBox]::Show('源和目标是同一个路径。', '提示') | Out-Null
        return
    }
    if (-not (Test-Path -LiteralPath $src)) {
        [System.Windows.Forms.MessageBox]::Show("源目录不存在或访问不到：`r`n$src", '提示') | Out-Null
        return
    }
    if ($dst.StartsWith('\\')) {
        $seg = $dst.TrimStart('\').Split('\')
        if ($seg.Count -ge 2) {
            $shareRoot = '\\' + $seg[0] + '\' + $seg[1]
            if (-not (Test-Path -LiteralPath $shareRoot)) {
                [System.Windows.Forms.MessageBox]::Show("访问不到共享 $shareRoot`r`n检查：网线/IP 是否同网段、接收端共享是否建好、防火墙 445。", '无法访问') | Out-Null
                return
            }
        }
    }
    if ($chkMirror.Checked) {
        $r = [System.Windows.Forms.MessageBox]::Show('镜像模式 /MIR 会删除目标端“源目录里没有”的文件。确认继续？', '确认', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }

    $logDir = Get-LogDir
    $logFile = Join-Path $logDir ('gui_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))

    $a = @((Quote-Path $src), (Quote-Path $dst))
    if ($chkMirror.Checked) { $a += '/MIR' } else { $a += '/E' }
    $a += ('/MT:' + [int]$numThreads.Value)
    $a += ('/R:' + [int]$numRetries.Value)
    $a += ('/W:' + [int]$numWait.Value)
    $a += '/COPY:DAT', '/DCOPY:DAT', '/NP'
    if ($chkRestart.Checked) { $a += '/Z' }
    if ($chkUnbuf.Checked) { $a += '/J' }
    $a += ('/LOG:"' + $logFile + '"')

    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'robocopy.exe'
        $psi.Arguments = ($a -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $script:proc = [System.Diagnostics.Process]::Start($psi)
    }
    catch {
        [System.Windows.Forms.MessageBox]::Show("启动 robocopy 失败：$($_.Exception.Message)", '错误') | Out-Null
        return
    }

    $script:logFile = $logFile
    $script:logPos = [long]0
    $script:stoppedByUser = $false
    $script:sw = [System.Diagnostics.Stopwatch]::StartNew()
    $rtb.Clear()
    $rtb.AppendText('命令: robocopy ' + ($a -join ' ') + "`r`n`r`n")
    $lblStatus.Text = '传输中...'
    $lblStatus.ForeColor = [System.Drawing.Color]::RoyalBlue
    $progress.Style = 'Marquee'
    $progress.MarqueeAnimationSpeed = 30
    $progress.Visible = $true
    $btnStart.Enabled = $false
    $btnStop.Enabled = $true
    $timer.Start()
})

$btnStop.Add_Click({
    if ($script:proc -and -not $script:proc.HasExited) {
        $script:stoppedByUser = $true
        try { $script:proc.Kill() } catch { }
        $lblStatus.Text = '正在停止...'
    }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 300
$timer.Add_Tick({
    Update-LogView
    if ($script:sw) { $lblElapsed.Text = '已用 ' + ('{0:mm\:ss}' -f $script:sw.Elapsed) }
    if ($script:proc -and $script:proc.HasExited) {
        $timer.Stop()
        if ($script:sw) { $script:sw.Stop() }
        Start-Sleep -Milliseconds 150
        Update-LogView
        $code = $script:proc.ExitCode
        $progress.MarqueeAnimationSpeed = 0
        $progress.Visible = $false
        $btnStart.Enabled = $true
        $btnStop.Enabled = $false
        if ($script:stoppedByUser) {
            $lblStatus.Text = '已停止：重新点“开始传输”会跳过已完成文件，只续未完成/失败项。'
            $lblStatus.ForeColor = [System.Drawing.Color]::DarkOrange
        }
        elseif ($script:codeText.ContainsKey($code)) {
            $info = $script:codeText[$code]
            $lblStatus.Text = "[$($info[0])] $($info[1])"
            $lblStatus.ForeColor = [System.Drawing.Color]::FromName($info[2])
        }
        else {
            $lblStatus.Text = "[失败] robocopy 退出码 $code：有文件复制失败，重跑同一任务只会重试失败项，详见日志。"
            $lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
        }
        $script:proc = $null
    }
})

# 页签 2 事件
function Show-IpInfo {
    $lines = @()
    try {
        $lines = Get-NetIPAddress -AddressFamily IPv4 |
            Where-Object { $_.IPAddress -notlike '127.*' } |
            ForEach-Object { '{0,-16} {1}' -f $_.IPAddress, $_.InterfaceAlias }
    }
    catch {
        $lines = @("读取 IP 失败: $($_.Exception.Message)")
    }
    $txtIpInfo.Text = ($lines -join "`r`n")
}
Show-IpInfo

$btnRefreshIp.Add_Click({ Show-IpInfo })

$btnSetup.Add_Click({
    $sp = $txtSharePath.Text.Trim()
    if (-not $sp) {
        [System.Windows.Forms.MessageBox]::Show('请先填写共享目录。', '提示') | Out-Null
        return
    }
    $sn = $txtShareName.Text.Trim()
    if (-not $sn) { $sn = 'TransferIn' }
    $su = $txtSmbUser.Text.Trim()
    if (-not $su) { $su = 'admin' }
    $sp2 = $txtSmbPwd.Text
    if (-not $sp2) { $sp2 = '1' }
    $setupScript = Join-Path $PSScriptRoot '01-Setup-Receiver.ps1'
    if (-not (Test-Path -LiteralPath $setupScript)) {
        [System.Windows.Forms.MessageBox]::Show("找不到 $setupScript", '错误') | Out-Null
        return
    }
    $argLine = '-NoProfile -NoExit -ExecutionPolicy Bypass -File "{0}" -SharePath "{1}" -ShareName "{2}" -SmbUser "{3}" -SmbPassword "{4}"' -f $setupScript, $sp, $sn, $su, $sp2
    try {
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argLine
    }
    catch {
        [System.Windows.Forms.MessageBox]::Show("未获得管理员权限或启动失败：$($_.Exception.Message)", '错误') | Out-Null
    }
})

# ---------------- 运行 ----------------
if ($SmokeTest) {
    $script:smokeWatch = New-Object System.Windows.Forms.Timer
    $script:smokeWatch.Interval = 400
    $script:smokeWatch.Add_Tick({
        if ($btnStart.Enabled -and -not $script:proc) {
            $script:smokeWatch.Stop()
            try {
                $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
                $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
                $out = Join-Path $PSScriptRoot '_gui_preview.png'
                $bmp.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
            }
            catch { Write-Output "CAPTURE_FAIL: $($_.Exception.Message)" }
            try {
                $tail = ($rtb.Lines | Select-Object -Last 8) -join "`n"
                Set-Content -LiteralPath (Join-Path $PSScriptRoot '_gui_smoke.txt') -Value @(
                    'STATUS=' + $lblStatus.Text
                    'LOGLINES=' + $rtb.Lines.Count
                    'ELAPSED=' + $lblElapsed.Text
                    'TAIL=' + $tail
                ) -Encoding UTF8
            }
            catch { }
            Write-Output ('SMOKE_STATUS=' + $lblStatus.Text)
            Write-Output ('SMOKE_LOGLINES=' + $rtb.Lines.Count)
            $form.Close()
        }
    })
    $script:smokeTimer = New-Object System.Windows.Forms.Timer
    $script:smokeTimer.Interval = 700
    $script:smokeTimer.Add_Tick({
        $script:smokeTimer.Stop()
        if ($SmokeSrc -and $SmokeDst) {
            $txtSrc.Text = $SmokeSrc
            $txtDst.Text = $SmokeDst
            $btnStart.PerformClick()
            $script:smokeWatch.Start()
        }
        else {
            try {
                $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
                $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
                $out = Join-Path $PSScriptRoot '_gui_preview.png'
                $bmp.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
            }
            catch { Write-Output "CAPTURE_FAIL: $($_.Exception.Message)" }
            $form.Close()
        }
    })
    $script:smokeTimer.Start()
    [void]$form.ShowDialog()
    Write-Output 'SMOKE_OK'
}
else {
    [void]$form.ShowDialog()
}
