#Requires -Version 5.1
<#
.SYNOPSIS
    robocopy 传输封装：多线程 + 自动重试 + 可选断点续传 + 日志 + 退出码解释。
.DESCRIPTION
    针对 2.5G 网口 / 大量零碎文件场景：
      * 默认 /MT 并发、/R 重试、/W 等待、/E 增量复制（只增不删目标文件）
      * 默认不加 /Z：可重启模式对大量小文件有额外开销；传大文件或怕中途断可加 -Restartable
      * 失败后重跑同一条命令：已完成的文件按时间戳+大小自动跳过，只重试失败项（文件级续传）
.PARAMETER Source
    源目录：本地路径（如 D:\data）或 UNC 共享路径（如 \\192.168.10.2\TransferIn\data）。
.PARAMETER Destination
    目标目录：本地路径或 UNC 共享路径。
.PARAMETER Threads
    /MT:n 并发线程数，1-128，默认 32（小文件多可试 48/64，实测为准）。
.PARAMETER Retries
    /R:n 单个文件失败重试次数，默认 5。注意 robocopy 默认值是一百万次，必须显式指定。
.PARAMETER RetryWait
    /W:n 重试间隔秒数，默认 3。
.PARAMETER Restartable
    加 /Z 可重启模式（断点续传）。适合较大的单个文件；大量小文件不开。
.PARAMETER Unbuffered
    加 /J 无缓冲 I/O。适合超大文件（几 GB 以上），小文件不开。
.PARAMETER Mirror
    加 /MIR 镜像模式：目标端会删除源端没有的文件！确认目标目录无误再用。
.EXAMPLE
    .\03-Transfer.ps1 -Source '\\192.168.10.2\TransferIn\data' -Destination 'D:\data'
.EXAMPLE
    .\03-Transfer.ps1 -Source 'D:\data' -Destination '\\192.168.10.2\TransferIn\data' -Threads 48
.EXAMPLE
    .\03-Transfer.ps1 -Source '\\192.168.10.2\TransferIn\big.iso' -Destination 'D:\inbox\big.iso' -Restartable -Unbuffered -Threads 4
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Source,

    [Parameter(Mandatory = $true)]
    [string]$Destination,

    [ValidateRange(1, 128)]
    [int]$Threads = 32,

    [ValidateRange(0, 1000)]
    [int]$Retries = 5,

    [ValidateRange(0, 600)]
    [int]$RetryWait = 3,

    [switch]$Restartable,
    [switch]$Unbuffered,
    [switch]$Mirror,

    [string]$LogDir = (Join-Path $env:TEMP 'robocopy-transfer')
)

$ErrorActionPreference = 'Stop'

function Remove-TrailingSlash([string]$p) {
    $p = $p.Trim()
    if ($p.Length -gt 3) { $p = $p.TrimEnd('\', '/') }
    return $p
}

$src = Remove-TrailingSlash $Source
$dst = Remove-TrailingSlash $Destination

if ($src -eq $dst) { throw '源和目标是同一个路径。' }

# 目标是 UNC 时先探共享根可达性，避免 robocopy 干等
if ($dst.StartsWith('\\')) {
    $seg = $dst.TrimStart('\').Split('\')
    if ($seg.Count -ge 2) {
        $shareRoot = '\\' + $seg[0] + '\' + $seg[1]
        if (-not (Test-Path -LiteralPath $shareRoot)) {
            Write-Host "[FAIL] 访问不到 $shareRoot" -ForegroundColor Red
            Write-Host '       检查顺序：网线链路 -> 双方 IP 是否同网段 -> 接收端是否跑过 01-Setup-Receiver.ps1 -> 防火墙 445 是否放行。' -ForegroundColor Yellow
            exit 16
        }
    }
}

if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$logFile = Join-Path $LogDir ('robocopy_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))

$roboArgs = @($src, $dst)
if ($Mirror) { $roboArgs += '/MIR' } else { $roboArgs += '/E' }
$roboArgs += "/MT:$Threads"
$roboArgs += "/R:$Retries"
$roboArgs += "/W:$RetryWait"
$roboArgs += '/COPY:DAT', '/DCOPY:DAT', '/NP', '/TEE'
if ($Restartable) { $roboArgs += '/Z' }
if ($Unbuffered) { $roboArgs += '/J' }
$roboArgs += "/LOG:$logFile"

$modeText = if ($Mirror) { '镜像 /MIR（目标端多余文件会被删除）' } else { '增量 /E（只增不删，目标多余文件保留）' }
$zText = if ($Restartable) { '/Z 开（可重启模式）' } else { '/Z 关（小文件默认）' }

Write-Host '=== robocopy 传输 ===' -ForegroundColor Cyan
Write-Host "源      : $src"
Write-Host "目标    : $dst"
Write-Host "模式    : $modeText"
Write-Host "并发    : /MT:$Threads | 重试: /R:$Retries /W:$RetryWait 秒 | 续传: $zText"
if ($Unbuffered) { Write-Host '大文件  : /J 无缓冲 I/O 已开' }
Write-Host "日志    : $logFile"
Write-Host ''

$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
& robocopy @roboArgs
$code = $LASTEXITCODE
$sw.Stop()
$ErrorActionPreference = $prevEap

$elapsed = $sw.Elapsed
$elapsedText = if ($elapsed.TotalHours -ge 1) { '{0:hh\:mm\:ss}' -f $elapsed } else { '{0:mm\:ss}' -f $elapsed }

Write-Host ''
Write-Host ("耗时: {0} | robocopy 退出码: {1}" -f $elapsedText, $code)

switch ($code) {
    0 { Write-Host '[OK] 没有文件需要复制（源和目标已一致，或全部被跳过）' -ForegroundColor Green }
    1 { Write-Host '[OK] 成功复制了文件' -ForegroundColor Green }
    2 { Write-Host '[OK] 没有复制新文件，但目标端存在源端没有的文件（未删除）' -ForegroundColor Green }
    3 { Write-Host '[OK] 成功复制，且目标端存在额外文件（未删除）' -ForegroundColor Green }
    4 { Write-Host '[WARN] 存在不匹配的文件/目录，请查看日志' -ForegroundColor Yellow }
    5 { Write-Host '[WARN] 复制了部分文件，且存在不匹配项，请查看日志' -ForegroundColor Yellow }
    6 { Write-Host '[WARN] 目标存在额外文件且有不匹配项，请查看日志' -ForegroundColor Yellow }
    7 { Write-Host '[WARN] 复制完成，但存在额外文件和不匹配项，请查看日志' -ForegroundColor Yellow }
    default {
        Write-Host '[FAIL] 至少有一个文件复制失败（或 robocopy 未能执行）。' -ForegroundColor Red
        Write-Host '       常见原因：文件被占用 / 无权限 / 磁盘满 / 网络中断。' -ForegroundColor Yellow
        Write-Host '       处理：直接重跑同一条命令，已完成文件会自动跳过、只重试失败项。' -ForegroundColor Yellow
        Write-Host "       查失败明细: Select-String -Path '$logFile' -Pattern 'ERROR|错误|失败'" -ForegroundColor Yellow
    }
}

if ($code -ge 8) { exit $code }
exit $code
