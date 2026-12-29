#Requires -Version 5.1
<#
.SYNOPSIS
    发送端：保存接收端 SMB 凭据并验证共享可读写（解决“找不到对方”/“用户名或密码不正确”）。
.DESCRIPTION
    Windows 默认禁止 SMB 来宾访问（客户端 EnableInsecureGuestLogons=False），
    所以必须带上接收端的账号密码。本脚本做三件事：
      1) cmdkey 保存凭据（后面直接访问 \\IP\共享名 不再弹框）
      2) net use 建立连接并验证共享可访问
      3) 写一个测试文件再删掉，确认写权限 OK
.EXAMPLE
    .\05-Connect-Share.ps1 -Server 192.168.51.106 -ServerName OMEN-FLY -UserName admin -Password '1'
.EXAMPLE
    .\05-Connect-Share.ps1 -Server 192.168.51.106 -ServerName OMEN-FLY -UserName admin -Password 'xxx' -Clear   # 清除已保存凭据
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Server,
    [string]$ShareName = 'TransferIn',
    [string]$ServerName,
    [string]$UserName = 'admin',
    [string]$Password = '1',
    [switch]$Clear
)

$ErrorActionPreference = 'Stop'
if (-not $ServerName) { $ServerName = $Server }
$fullUser = "$ServerName\$UserName"

if ($Clear) {
    & cmdkey.exe /delete:$Server | Out-Null
    & net.exe use "\\$Server\$ShareName" /delete /y 2>$null | Out-Null
    Write-Host "[OK] 已清除 $Server 的凭据和连接"
    return
}

Write-Host "=== 连接 $Server\$ShareName （身份 $fullUser）===" -ForegroundColor Cyan

# 0) 先清掉可能存在的旧连接/旧凭据，避免沿用错误身份
& net.exe use "\\$Server\$ShareName" /delete /y 2>$null | Out-Null
& cmdkey.exe /delete:$Server 2>$null | Out-Null

# 1) 保存凭据
& cmdkey.exe /add:$Server /user:$fullUser /pass:$Password | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Warning "cmdkey 保存凭据返回 $LASTEXITCODE" }
else { Write-Host "[OK] 凭据已保存（cmdkey: $Server -> $fullUser）" }

# 2) 建立连接（显式带身份，不等系统自动尝试）
$out = & net.exe use "\\$Server\$ShareName" $Password /user:$fullUser /persistent:yes 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Host "[失败] net use 返回 $LASTEXITCODE" -ForegroundColor Red
    $out | ForEach-Object { Write-Host "  $_" }
    Write-Host ''
    Write-Host '对应排查：' -ForegroundColor Yellow
    Write-Host '  1326 / 用户名或密码不正确 -> 接收端账号密码不对，或接收端没建账号（先跑 01-Setup-Receiver.ps1）'
    Write-Host '  5    / 拒绝访问             -> 共享权限或 NTFS 权限没给这个账号'
    Write-Host '  53   / 找不到网络路径       -> 接收端没建这个共享，或 445 被防火墙拦'
    exit 1
}
Write-Host "[OK] 已连接 \\$Server\$ShareName"

# 3) 读 + 写 验证
$root = "\\$Server\$ShareName"
try {
    $null = Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop | Select-Object -First 1
    Write-Host '[OK] 共享可读'
}
catch {
    Write-Host "[失败] 共享不可读：$($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
$probe = Join-Path $root ('_write_test_{0}.tmp' -f (Get-Date -Format 'HHmmss'))
try {
    Set-Content -LiteralPath $probe -Value 'ok' -ErrorAction Stop
    Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    Write-Host '[OK] 共享可写'
}
catch {
    Write-Host "[失败] 共享不可写（共享权限或 NTFS 权限）：$($_.Exception.Message)" -ForegroundColor Red
    exit 3
}

Write-Host ''
Write-Host '现在可以直接用了：' -ForegroundColor Cyan
Write-Host "  .\03-Transfer.ps1 -Source 'D:\data' -Destination '\\$Server\$ShareName\data'"
Write-Host '（也可以直接在 Robocopy 传输助手 GUI 里填这个目标路径）'
