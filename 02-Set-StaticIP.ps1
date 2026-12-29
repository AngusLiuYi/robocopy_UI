#Requires -Version 5.1
<#
.SYNOPSIS
    给指定网卡设置静态 IPv4（网线直连、无路由器时用），或恢复 DHCP。
.DESCRIPTION
    只在“两台电脑网线直连、没有 DHCP”时使用。不设置默认网关，不会影响本机通过 Wi-Fi 等其他网卡上网。
    两端各执行一次，IP 取同一网段的不同地址，例如：
        发送端: .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -IPAddress 192.168.10.1
        接收端: .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -IPAddress 192.168.10.2
    用完恢复自动获取:
        .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -Reset
.EXAMPLE
    Get-NetAdapter     # 先确认网卡的精确 Name，例如“以太网”“以太网 2”
.EXAMPLE
    .\02-Set-StaticIP.ps1 -InterfaceAlias '以太网' -IPAddress 192.168.10.1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$InterfaceAlias,

    [string]$IPAddress,

    [ValidateRange(8, 30)]
    [int]$PrefixLength = 24,

    [switch]$Reset
)

$ErrorActionPreference = 'Stop'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $WhatIfPreference) {
    throw '需要管理员权限：请以管理员身份打开 PowerShell，再执行本脚本。'
}

$adapter = Get-NetAdapter -Name $InterfaceAlias -ErrorAction SilentlyContinue
if (-not $adapter) {
    throw "找不到网卡 '$InterfaceAlias'。请先运行 Get-NetAdapter 查看精确名称。"
}
Write-Host ("网卡: {0} | 状态: {1} | 当前速率: {2}" -f $adapter.Name, $adapter.Status, $adapter.LinkSpeed)
if ($adapter.Status -ne 'Up') {
    Write-Warning '该网卡当前未连接（Status 不是 Up）：先插好网线，否则设置后也看不到链路速率。'
}

if ($Reset) {
    if ($PSCmdlet.ShouldProcess($InterfaceAlias, '恢复为 DHCP 自动获取')) {
        Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceAlias $InterfaceAlias -Dhcp Enabled -ErrorAction Stop
        Write-Host '[OK] 已恢复自动获取 IP（DHCP）。'
    }
    return
}

if (-not $IPAddress) {
    throw '必须提供 -IPAddress，或者用 -Reset 恢复 DHCP。'
}
$parts = $IPAddress.Split('.')
if ($parts.Count -ne 4 -or ($parts | Where-Object { $_ -notmatch '^\d{1,3}$' -or [int]$_ -gt 255 })) {
    throw "IP 地址格式不对：$IPAddress"
}

if ($PSCmdlet.ShouldProcess("$InterfaceAlias -> $IPAddress/$PrefixLength", '设置静态 IPv4（不设默认网关）')) {
    Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
    Set-NetIPInterface -InterfaceAlias $InterfaceAlias -Dhcp Disabled -ErrorAction Stop
    New-NetIPAddress -InterfaceAlias $InterfaceAlias -IPAddress $IPAddress -PrefixLength $PrefixLength -ErrorAction Stop | Out-Null
    Write-Host "[OK] 已设置 $InterfaceAlias = $IPAddress/$PrefixLength（未设网关，仅同网段互通）"
    Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 |
        Format-Table InterfaceAlias, IPAddress, PrefixLength -AutoSize | Out-Host
}
