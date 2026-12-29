#Requires -Version 5.1
<#
.SYNOPSIS
    对比 Copy-Item（近似资源管理器的串行复制方式）与 robocopy /MT 在本机的耗时差距。
.DESCRIPTION
    会在 -Scratch 下生成两份完整副本，占用约 2 倍源目录体积，请确保目标盘空间足够。
    测完不会自动删除副本，确认后手动删除 $Scratch 即可。
    注意：这个对比测的是“软件层并发/开销量”的差异；受杀毒、磁盘、链路影响，绝对数字每次都会浮动。
.EXAMPLE
    .\04-Benchmark.ps1 -Source 'D:\testdata'
.EXAMPLE
    .\04-Benchmark.ps1 -Source '\\192.168.10.2\TransferIn\data' -Threads 32
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Source,

    [string]$Scratch = (Join-Path $env:TEMP 'robocopy-bench'),

    [ValidateRange(1, 128)]
    [int]$Threads = 32
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # 关进度条，否则 Copy-Item 会被界面刷新拖慢

if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
    throw "源目录不存在：$Source"
}
$resolvedSrc = (Resolve-Path -LiteralPath $Source).Path
$srcLeaf = Split-Path -Leaf $resolvedSrc

Write-Host '统计源目录文件数/体积...' -ForegroundColor Cyan
$stat = Get-ChildItem -LiteralPath $resolvedSrc -Recurse -File -Force |
    Measure-Object -Property Length -Sum
$fileCount = [int]$stat.Count
$totalBytes = [double]$stat.Sum
if ($fileCount -eq 0) { throw "源目录里没有文件：$resolvedSrc" }
Write-Host ("文件数: {0:N0} | 总体积: {1:N2} MB" -f $fileCount, ($totalBytes / 1MB))
Write-Host ''

New-Item -ItemType Directory -Path $Scratch -Force | Out-Null
$freeBytes = (Get-PSDrive -Name ($Scratch.Substring(0, 1))).Free
if ($freeBytes -and $freeBytes -lt ($totalBytes * 2.2)) {
    Write-Warning ("目标盘剩余空间 {0:N1} GB，可能不够 2 份副本（约 {1:N1} GB），请换 -Scratch 到更大的盘。" -f ($freeBytes / 1GB), ($totalBytes * 2 / 1GB))
}

# --- A: Copy-Item（近似资源管理器串行复制） ---
$destA = Join-Path $Scratch 'copy-item'
if (Test-Path -LiteralPath $destA) { Remove-Item -LiteralPath $destA -Recurse -Force }
New-Item -ItemType Directory -Path $destA -Force | Out-Null

Write-Host '[A] Copy-Item（串行）...' -ForegroundColor Cyan
$swA = [System.Diagnostics.Stopwatch]::StartNew()
Copy-Item -LiteralPath $resolvedSrc -Destination $destA -Recurse -Force
$swA.Stop()
$copiedA = (Get-ChildItem -LiteralPath $destA -Recurse -File -Force | Measure-Object).Count
Write-Host ("    耗时 {0:N2} s | {1:N1} MB/s | 目标文件数 {2:N0}" -f $swA.Elapsed.TotalSeconds, ($totalBytes / 1MB / $swA.Elapsed.TotalSeconds), $copiedA)

# --- B: robocopy /MT ---
$destB = Join-Path $Scratch 'robocopy'
if (Test-Path -LiteralPath $destB) { Remove-Item -LiteralPath $destB -Recurse -Force }
New-Item -ItemType Directory -Path $destB -Force | Out-Null

Write-Host "[B] robocopy /MT:$Threads ..." -ForegroundColor Cyan
$swB = [System.Diagnostics.Stopwatch]::StartNew()
& robocopy $resolvedSrc $destB /E "/MT:$Threads" /R:0 /W:0 /COPY:DAT /DCOPY:DAT /NP /NFL /NDL /NJH /NJS | Out-Null
$codeB = $LASTEXITCODE
$swB.Stop()
$copiedB = (Get-ChildItem -LiteralPath $destB -Recurse -File -Force | Measure-Object).Count
Write-Host ("    耗时 {0:N2} s | {1:N1} MB/s | 目标文件数 {2:N0} | 退出码 {3}" -f $swB.Elapsed.TotalSeconds, ($totalBytes / 1MB / $swB.Elapsed.TotalSeconds), $copiedB, $codeB)
if ($codeB -ge 8) { Write-Warning "robocopy 有失败项（退出码 $codeB），结果仅供参考。" }

# --- 对比 ---
Write-Host ''
Write-Host '=== 对比（同一源目录、同一目标位置）===' -ForegroundColor Cyan
@(
    [pscustomobject]@{
        方式   = 'Copy-Item（串行）'
        耗时秒 = [math]::Round($swA.Elapsed.TotalSeconds, 2)
        吞吐MBps = [math]::Round($totalBytes / 1MB / $swA.Elapsed.TotalSeconds, 1)
    }
    [pscustomobject]@{
        方式   = "robocopy /MT:$Threads"
        耗时秒 = [math]::Round($swB.Elapsed.TotalSeconds, 2)
        吞吐MBps = [math]::Round($totalBytes / 1MB / $swB.Elapsed.TotalSeconds, 1)
    }
) | Format-Table -AutoSize
if ($swB.Elapsed.TotalSeconds -gt 0) {
    Write-Host ("robocopy 加速比: {0:N2}x" -f ($swA.Elapsed.TotalSeconds / $swB.Elapsed.TotalSeconds))
}
Write-Host ''
Write-Host "副本留在: $Scratch （确认无用后手动删除）" -ForegroundColor Yellow
