<#
.SYNOPSIS
  vivo X200 Pro (PD2405 / MT6991) 原厂 boot 备份与真机精准重打包辅助工具 (Windows PowerShell 5.1)

.DESCRIPTION
  提供两个安全操作模式（全程仅走 USB ADB，不消耗手机任何流量）：
  1. Backup : 通过 ADB Root 自动识别当前槽位 (_a / _b)，备份原厂 boot 与 init_boot 分区到 stock\backup_<时间戳>\
  2. Repack : 利用手机端或 AnyKernel3 自带的 ARM64 magiskboot，将云编译产出的 AnyKernel3_*.zip (或 Image)
              直接打入你刚刚备份出来的 vivo X200 Pro 原厂 boot.img，在电脑本地生成 100% 匹配本机分区头的 custom_boot.img！

.EXAMPLE
  .\tools\backup_and_flash.ps1 -Action Backup
  .\tools\backup_and_flash.ps1 -Action Repack -AnyKernelZip .\AnyKernel3_X200Pro_6.6.89-android15-2025-06-SUSFS-NoMount-KPM.zip
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Backup', 'Repack')]
    [string]$Action = 'Backup',

    [Parameter(Mandatory = $false)]
    [string]$AnyKernelZip = '',

    [Parameter(Mandatory = $false)]
    [string]$StockBootImg = '',

    [Parameter(Mandatory = $false)]
    [string]$AdbPath = ''
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot

function Resolve-Adb {
    if ($AdbPath -and (Test-Path $AdbPath)) { return $AdbPath }
    $sdkAdb = 'D:\tools\android-sdk\platform-tools\adb.exe'
    if (Test-Path $sdkAdb) { return $sdkAdb }
    $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw '未找到 adb.exe，请确认手机已连接或通过 -AdbPath 指定路径。'
}

$adb = Resolve-Adb
Write-Host "[*] 使用 ADB: $adb" -ForegroundColor Cyan

$state = (& $adb get-state 2>$null)
if ($state -ne 'device') {
    throw '未检测到已开启 USB 调试的手机，请先将 vivo X200 Pro 连接电脑并授权 USB 调试。'
}

$model = (& $adb shell getprop ro.product.model).Trim()
$slot  = (& $adb shell getprop ro.boot.slot_suffix).Trim()
$uname = (& $adb shell uname -r).Trim()
Write-Host "[+] 已连接设备: $model | 当前活动槽位: $slot | 当前内核: $uname" -ForegroundColor Green

if ($Action -eq 'Backup') {
    $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
    $outDir = Join-Path $RepoRoot "stock\backup_$ts"
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null

    $bootPart = "/dev/block/by-name/boot$slot"
    $initBootPart = "/dev/block/by-name/init_boot$slot"

    Write-Host "[*] 正在通过 Root (su) 导出原厂 $bootPart 与 $initBootPart ..." -ForegroundColor Yellow
    & $adb shell "su -c 'dd if=$bootPart of=/sdcard/Download/x200pro_stock_boot$slot.img bs=4096 && dd if=$initBootPart of=/sdcard/Download/x200pro_stock_init_boot$slot.img bs=4096'"
    if ($LASTEXITCODE -ne 0) { throw '手机端 su 导出分区失败，请检查 SukiSU Nova 是否已对 Shell (com.android.shell) 授予 Root 权限。' }

    $localBoot = Join-Path $outDir "stock_boot$slot.img"
    $localInitBoot = Join-Path $outDir "stock_init_boot$slot.img"
    & $adb pull "/sdcard/Download/x200pro_stock_boot$slot.img" $localBoot
    & $adb pull "/sdcard/Download/x200pro_stock_init_boot$slot.img" $localInitBoot
    & $adb shell "rm -f /sdcard/Download/x200pro_stock_boot$slot.img /sdcard/Download/x200pro_stock_init_boot$slot.img"

    $bootHash = (Get-FileHash -Algorithm SHA256 $localBoot).Hash.ToLower()
    $initHash = (Get-FileHash -Algorithm SHA256 $localInitBoot).Hash.ToLower()

    @(
        "Device      : $model"
        "Slot        : $slot"
        "Kernel      : $uname"
        "Backup Time : $ts"
        "boot$slot SHA256      : $bootHash"
        "init_boot$slot SHA256 : $initHash"
    ) | Set-Content -Path (Join-Path $outDir 'BACKUP_INFO.txt') -Encoding UTF8

    Copy-Item $localBoot (Join-Path $RepoRoot 'stock\boot.img') -Force

    Write-Host "[+] 原厂备份完成！" -ForegroundColor Green
    Write-Host "    备份目录   : $outDir"
    Write-Host "    boot$slot  : $localBoot (SHA256: $bootHash)"
    Write-Host "    救砖命令   : fastboot flash boot `"$localBoot`""
}
elseif ($Action -eq 'Repack') {
    if (-not $AnyKernelZip -or -not (Test-Path $AnyKernelZip)) {
        throw '请通过 -AnyKernelZip 指定从 GitHub Actions 下载的 AnyKernel3_*.zip 路径。'
    }
    if (-not $StockBootImg) {
        $defaultStock = Join-Path $RepoRoot 'stock\boot.img'
        if (Test-Path $defaultStock) {
            $StockBootImg = $defaultStock
        } else {
            throw '未找到原厂 boot.img，请先执行 .\tools\backup_and_flash.ps1 -Action Backup 进行备份！'
        }
    }

    $tmpExtract = Join-Path $env:TEMP ("ak3_repack_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmpExtract | Out-Null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory((Resolve-Path $AnyKernelZip).Path, $tmpExtract)

        $imgFile = Join-Path $tmpExtract 'Image'
        $ak3Mb   = Join-Path $tmpExtract 'tools\magiskboot'
        if (-not (Test-Path $imgFile)) { throw 'AnyKernel3 压缩包内未找到 Image 文件！' }
        if (-not (Test-Path $ak3Mb))   { throw 'AnyKernel3 压缩包内未找到 tools\magiskboot！' }

        Write-Host "[*] 正在推送原厂 boot.img 与新内核 Image 到手机 /data/local/tmp/ak3_repack 进行精准重打包..." -ForegroundColor Yellow
        & $adb shell "rm -rf /data/local/tmp/ak3_repack && mkdir -p /data/local/tmp/ak3_repack"
        & $adb push $StockBootImg '/data/local/tmp/ak3_repack/boot.img'
        & $adb push $imgFile      '/data/local/tmp/ak3_repack/Image'
        & $adb push $ak3Mb        '/data/local/tmp/ak3_repack/magiskboot'

        & $adb shell "cd /data/local/tmp/ak3_repack && chmod 755 magiskboot && ./magiskboot unpack boot.img && cp -f Image kernel && ./magiskboot repack boot.img new-boot.img"
        if ($LASTEXITCODE -ne 0) { throw 'magiskboot 重打包失败！' }

        $outBoot = Join-Path $RepoRoot ("custom_boot_X200Pro_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + ".img")
        & $adb pull '/data/local/tmp/ak3_repack/new-boot.img' $outBoot
        & $adb shell "rm -rf /data/local/tmp/ak3_repack"

        $newHash = (Get-FileHash -Algorithm SHA256 $outBoot).Hash.ToLower()
        Write-Host "[+] 本机原厂基底 custom_boot.img 重打包成功！" -ForegroundColor Green
        Write-Host "    输出文件 : $outBoot"
        Write-Host "    SHA256   : $newHash"
        Write-Host "    刷入命令 : adb reboot bootloader ; fastboot flash boot `"$outBoot`" ; fastboot reboot"
    }
    finally {
        Remove-Item -Recurse -Force $tmpExtract -ErrorAction SilentlyContinue
    }
}
