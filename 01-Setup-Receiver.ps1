#Requires -Version 5.1
<#
.SYNOPSIS
    接收端配置：创建 SMB 共享 + 专用传输账号（解决“用户名或密码不正确”）+ 防火墙 445 + Defender 排除 + NTFS 授权。
.DESCRIPTION
    在两台电脑中“接收文件”的那台上，以管理员身份运行。
    默认流程：
      1) 建目录 D:\TransferIn
      2) 建/更新本地账号 admin（默认密码 1，账号已存在时默认不改密码）
      3) 建共享 TransferIn，只授权给 admin（不再是 Everyone + 来宾）
      4) icacls 给 admin NTFS 完全控制
      5) 防火墙放行 TCP 445、Defender 排除
    为什么不再用 Everyone：Win10/11 客户端默认 EnableInsecureGuestLogons=False，
    来宾/匿名访问 SMB 会被拒（表现就是“找不到路径”或“用户名或密码不正确”）。
    发送端需要带上账号密码（见 05-Connect-Share.ps1）。
.PARAMETER GuestMode
    退回老行为：共享给 Everyone（不走账号）；此时发送端仍会受来宾访问策略限制，仅在已策略放开的环境可用。
.PARAMETER ResetPassword
    账号已存在时强制重置密码为 -SmbPassword。
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\01-Setup-Receiver.ps1
.EXAMPLE
    .\01-Setup-Receiver.ps1 -SharePath 'E:\Inbox' -ShareName 'Inbox' -SmbUser 'fly' -SmbPassword 'MyPass2026!'
.EXAMPLE
    .\01-Setup-Receiver.ps1 -WhatIf    # 只预览要做什么，不改系统
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SharePath = 'D:\TransferIn',
    [string]$ShareName = 'TransferIn',
    [string]$SmbUser = 'admin',
    [string]$SmbPassword = '1',
    [switch]$GuestMode,
    [switch]$ResetPassword,
    [switch]$SkipDefenderExclusion
)

$ErrorActionPreference = 'Stop'

# 管理员检查（-WhatIf 预览时允许非管理员）
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $WhatIfPreference) {
    throw '需要管理员权限：请以管理员身份打开 PowerShell，再执行本脚本。'
}

Write-Host '=== 接收端配置：robocopy 传输 ===' -ForegroundColor Cyan

# 1) 接收目录
if ($PSCmdlet.ShouldProcess($SharePath, '创建接收目录（如不存在）')) {
    if (-not (Test-Path -LiteralPath $SharePath)) {
        New-Item -ItemType Directory -Path $SharePath -Force | Out-Null
        Write-Host "[OK] 已创建目录 $SharePath"
    }
    else {
        Write-Host "[OK] 目录已存在 $SharePath"
    }
}

# 2) 专用传输账号（非 GuestMode 时）
$accountFull = $null
if (-not $GuestMode) {
    $existingUser = Get-LocalUser -Name $SmbUser -ErrorAction SilentlyContinue
    if (-not $existingUser) {
        if ($PSCmdlet.ShouldProcess($SmbUser, '创建本地传输账号')) {
            $sec = ConvertTo-SecureString $SmbPassword -AsPlainText -Force
            New-LocalUser -Name $SmbUser -Password $sec -FullName 'SMB File Transfer' `
                -Description 'LAN file transfer account (robocopy)' -PasswordNeverExpires -AccountNeverExpires | Out-Null
            Write-Host "[OK] 已创建本地账号 $SmbUser"
        }
    }
    elseif ($ResetPassword) {
        if ($PSCmdlet.ShouldProcess($SmbUser, '重置本地账号密码')) {
            $sec = ConvertTo-SecureString $SmbPassword -AsPlainText -Force
            Set-LocalUser -Name $SmbUser -Password $sec -PasswordNeverExpires $true
            Write-Host "[OK] 已重置账号 $SmbUser 的密码"
        }
    }
    else {
        Write-Host "[OK] 账号已存在：$SmbUser（密码未改动，忘了可加 -ResetPassword）"
    }

    # NTFS 授权（共享权限之外，文件系统 ACL 也要放行）
    if ($PSCmdlet.ShouldProcess($SharePath, "NTFS 授权 ${SmbUser}:(OI)(CI)F")) {
        $acl = "${SmbUser}:(OI)(CI)F"
        & icacls.exe $SharePath /grant $acl /T | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Host "[OK] 已授权 NTFS：$acl" }
        else { Write-Warning "icacls 授权返回 $LASTEXITCODE，目标端写入可能仍被拒" }
    }
    $accountFull = "$env:COMPUTERNAME\$SmbUser"
}

# 3) SMB 共享
$existing = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
if ($existing) {
    if ($existing.Path -ne $SharePath) {
        Write-Warning "已存在同名共享 '$ShareName'，但路径是 $($existing.Path)，不是 $SharePath。不覆盖，请换 -ShareName 或先手动处理。"
    }
    else {
        Write-Host "[OK] 共享已存在：\\$env:COMPUTERNAME\$ShareName -> $SharePath"
        if ($accountFull) {
            if ($PSCmdlet.ShouldProcess($ShareName, "补充共享权限：$accountFull 完全控制")) {
                try { Grant-SmbShareAccess -Name $ShareName -AccountName $accountFull -AccessRight Full -Force -ErrorAction Stop | Out-Null }
                catch { Write-Warning "共享权限补充失败：$($_.Exception.Message)" }
            }
        }
    }
}
else {
    $grantTo = if ($accountFull) { $accountFull } else { 'Everyone' }
    if ($PSCmdlet.ShouldProcess("$ShareName -> $SharePath", "创建 SMB 共享（$grantTo 完全控制）")) {
        New-SmbShare -Name $ShareName -Path $SharePath -FullAccess $grantTo | Out-Null
        Write-Host "[OK] 已创建共享：\\$env:COMPUTERNAME\$ShareName -> $SharePath（授权：$grantTo）"
    }
}

# 4) 防火墙放行 TCP 445
$ruleName = 'Robocopy-SMB445-Inbound'
if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
    if ($PSCmdlet.ShouldProcess('Windows 防火墙', '新增入站规则：放行 TCP 445')) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort 445 -Action Allow -Profile Any | Out-Null
        Write-Host '[OK] 防火墙已放行 TCP 445（所有配置文件）'
    }
}
else {
    Write-Host "[OK] 防火墙规则已存在：$ruleName"
}

# 5) Defender 排除（小文件场景收益大）
if (-not $SkipDefenderExclusion) {
    if (Get-Command Add-MpPreference -ErrorAction SilentlyContinue) {
        if ($PSCmdlet.ShouldProcess($SharePath, '添加到 Defender 排除目录')) {
            try {
                Add-MpPreference -ExclusionPath $SharePath -ErrorAction Stop
                Write-Host "[OK] 已加入 Defender 排除：$SharePath"
            }
            catch {
                Write-Warning "Defender 排除添加失败（不影响传输，可在 Windows 安全中心手动添加）：$($_.Exception.Message)"
            }
        }
    }
    else {
        Write-Host '[SKIP] 本机没有 Defender（Add-MpPreference 不可用），跳过排除'
    }
}

# 6) 汇总信息
Write-Host ''
Write-Host '--- 本机信息 ---' -ForegroundColor Cyan
Write-Host "计算机名: $env:COMPUTERNAME"
Write-Host "共享路径: \\$env:COMPUTERNAME\$ShareName"
Write-Host '本机 IPv4（对方用下面任一 IP 访问共享）:'
Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -notlike '127.*' } |
    ForEach-Object { Write-Host ("  {0,-16} {1}" -f $_.IPAddress, $_.InterfaceAlias) }

Write-Host ''
Write-Host '下一步（在发送端执行）:' -ForegroundColor Cyan
if ($accountFull) {
    Write-Host "  1) 先存凭据（只需一次）: .\05-Connect-Share.ps1 -Server <本机IP> -ServerName $env:COMPUTERNAME -UserName $SmbUser -Password '$SmbPassword'"
    Write-Host "     等价的 cmdkey 写法: cmdkey /add:<本机IP> /user:$env:COMPUTERNAME\$SmbUser /pass:$SmbPassword"
}
else {
    Write-Host '  [来宾模式] 发送端若报“用户名或密码不正确”，需先把接收端/发送端来宾策略放开，或改用账号模式（去掉 -GuestMode）'
}
Write-Host "  2) 传输: .\03-Transfer.ps1 -Source 'D:\data' -Destination '\\<本机IP>\$ShareName\data'"
