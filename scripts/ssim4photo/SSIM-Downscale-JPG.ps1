<#
================================================================================
  SSIM-Downscale-JPG.ps1
  手机 / 相机 JPG 按百分比 SSIM 降采样（mpv + SSimDownscaler.glsl）

  目录结构
    SSIM-Downscale-JPG.ps1
    SSIM-Downscale.cmd              <- 拖拽入口
    mpv.exe
    magick.exe                      <- 也可放 PATH 里
    exiftool.exe                    <- 强烈建议放这里
    shaders\SSimDownscaler.glsl
    scripts\auto_screenshot.lua
================================================================================
#>

[CmdletBinding()]
param(
    # 拖进来的文件 / 文件夹（Position=0 不能省，否则第一个路径会去绑定 -Percent）
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Paths,

    # ── 可选覆盖项（命令行用）────────────────────
    [double]$Percent,
    [string]$OutDir,
    [int]$Concurrency,
    [ValidateSet('MPV', 'Magick')]
    [string]$Engine,

    # ── 内部使用：子进程工作模式 ─────────────────
    [switch]$WorkerMode,
    [string]$WorkerInput,
    [string]$WorkerOutput
)

$ErrorActionPreference = 'Continue'

# 子进程模式：固定 UTF-8 输出，父进程按 UTF-8 读，避免中文文件名在控制台里变乱码
if ($WorkerMode) {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
}

# ══════════════════════════════════════════════════════════════════
#  用户配置
# ══════════════════════════════════════════════════════════════════

# 缩放百分比：50 = 长宽各一半（面积 25%）。支持小数，如 66.7
$DefaultPercent = 50

# 输出目录：相对路径 -> 见 $OutDirFollowsSource；绝对路径 -> 全部输出到该目录
$DefaultOutDir = 'out'

# $true : 相对输出目录建在「源文件所在目录 / 拖入的文件夹」下
# $false: 相对输出目录建在脚本所在目录下
$OutDirFollowsSource = $true

# 拖入文件夹时是否递归子目录 / 是否在输出端镜像子目录结构
$RecurseFolders        = $true
$MirrorFolderStructure = $true

# 参与处理的扩展名
$Extensions = @('.jpg', '.jpeg')

# JPEG 输出画质（最高画质设置）
$JpegQuality       = 100
$JpegSampling      = '1x1,1x1'   # 4:4:4，不做色度抽样
$JpegInterlace     = 'none'      # 基线，非渐进
$JpegDctMethod     = 'float'

# 输出文件名后缀，例如 '_half' -> IMG_0001_half.jpg；留空则同名
$NameSuffix = ''

# 输出目录已有同名文件时：$false -> 自动加 -1 / -2 ...；$true -> 直接覆盖输出文件
$OverwriteExisting = $false

# 元数据与时间戳
$PreserveMetadata     = $true   # EXIF / IPTC / XMP / ICC
$StripExifThumbnail   = $false  # $true 则丢掉 EXIF 内嵌缩略图
$PreserveFileTime     = $true   # 输出文件沿用原图的创建/修改时间

# 并发数：0 = 自动（CPU 核心数的一半，上限 4）
$DefaultConcurrency = 0

# 降采样引擎：'MPV'（SSIM，推荐） 或 'Magick'（备用）
$DownscaleEngine = 'MPV'

# MPV 算法（SSimDownscaler.glsl 始终挂载）
$MpvDscale = 'catmull_rom'

# MPV 渲染后端：'gpu' 或 'gpu-next'
# 必须用 gpu（老后端）：gpu-next 会用图片内嵌的 ICC 做色彩管理，
# 连 sRGB 的 ICC 也会被 libplacebo 重新换算一遍，导致暗部/饱和色轻微偏色。
$MpvVo = 'gpu'

# MPV 的 GPU 后端：'vulkan' / 'd3d11' / 'auto'（vulkan 起不来的机器改成 auto 或 d3d11）
$MpvGpuApi = 'vulkan'

# 单张处理超时（秒）；mpv 卡在 GPU 上时靠它兜底，别让整批卡死
$WorkerTimeoutSec = 180

# Magick 备用算法
$MagickFilter = 'MagicKernelSharp2021'

# 目标尺寸取偶数（4:4:4 下非必须）
$ForceEvenSize = $false

# ══════════════════════════════════════════════════════════════════
#  路径与工具
# ══════════════════════════════════════════════════════════════════

$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$ScriptPath = $MyInvocation.MyCommand.Path

function Resolve-Tool {
    param([string]$FileName)

    $local = Join-Path $ScriptDir $FileName
    if (Test-Path -LiteralPath $local) { return $local }

    $cmd = Get-Command $FileName -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

$Mpv       = Resolve-Tool 'mpv.exe'
$Magick    = Resolve-Tool 'magick.exe'
$ExifTool  = Resolve-Tool 'exiftool.exe'
$Shader    = Join-Path $ScriptDir 'shaders\SSimDownscaler.glsl'
$LuaScript = Join-Path $ScriptDir 'scripts\auto_screenshot.lua'

# ── 应用命令行覆盖 ────────────────────────────────
if ($PSBoundParameters.ContainsKey('Percent') -and $Percent -gt 0) { $DefaultPercent = $Percent }
if ($PSBoundParameters.ContainsKey('OutDir')  -and $OutDir)        { $DefaultOutDir = $OutDir }
if ($PSBoundParameters.ContainsKey('Engine')  -and $Engine)        { $DownscaleEngine = $Engine }
if ($PSBoundParameters.ContainsKey('Concurrency') -and $Concurrency -gt 0) { $DefaultConcurrency = $Concurrency }

# ══════════════════════════════════════════════════════════════════
#  Win32：DPI 修正 + 隐形宿主窗口（防止 mpv 闪烁）
#  不要在 C# 里面追加中文注释，别问为什么
# ══════════════════════════════════════════════════════════════════
if (-not ('MpvHost' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public class DpiFix {
    [DllImport("user32.dll", SetLastError=true)]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

    [DllImport("user32.dll", SetLastError=true)]
    private static extern bool SetProcessDPIAware();

    public static void Enable() {
        try {
            if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return;
        } catch {}
        try {
            if (SetProcessDpiAwarenessContext(new IntPtr(-2))) return;
        } catch {}
        try {
            SetProcessDPIAware();
        } catch {}
    }
}

public class MpvHost {
    [DllImport("user32.dll")]
    public static extern IntPtr CreateWindowEx(
        uint exStyle, string cls, string title, uint style,
        int x, int y, int w, int h,
        IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);

    [DllImport("user32.dll")]
    public static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint key, byte alpha, uint flags);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hwnd, int cmd);

    [DllImport("user32.dll")]
    public static extern bool DestroyWindow(IntPtr hwnd);

    public static IntPtr Create(int w, int h) {
        uint exStyle = 0x00080000 | 0x00000080 | 0x00000020 | 0x08000000;
        uint style = 0x80000000;

        IntPtr p = CreateWindowEx(
            exStyle,
            "STATIC",
            "",
            style,
            0, 0, w, h,
            IntPtr.Zero,
            IntPtr.Zero,
            IntPtr.Zero,
            IntPtr.Zero
        );

        if (p != IntPtr.Zero) {
            SetLayeredWindowAttributes(p, 0, 0, 2);
            ShowWindow(p, 4);
        }

        return p;
    }
}
"@
}

# ══════════════════════════════════════════════════════════════════
#  工具函数
# ══════════════════════════════════════════════════════════════════

function Get-ImageSize {
    param([string]$Path)

    if (-not $Magick) { return $null }

    $size = & $Magick identify -ping -format "%wx%h" "${Path}[0]" 2>$null
    $size = $size | Select-Object -First 1

    if ($size -match '^(?<W>\d+)x(?<H>\d+)$') {
        return [pscustomobject]@{
            Width  = [int]$Matches['W']
            Height = [int]$Matches['H']
        }
    }

    return $null
}

function Get-TargetSize {
    param([int]$Width, [int]$Height, [double]$Pct)

    $tw = [int][math]::Round($Width  * $Pct / 100.0, [MidpointRounding]::AwayFromZero)
    $th = [int][math]::Round($Height * $Pct / 100.0, [MidpointRounding]::AwayFromZero)

    if ($ForceEvenSize) {
        if ($tw % 2 -ne 0) { $tw-- }
        if ($th % 2 -ne 0) { $th-- }
    }

    $tw = [math]::Max(1, $tw)
    $th = [math]::Max(1, $th)

    return , @($tw, $th)
}

function Copy-ImageMetadata {
    <# 用 exiftool 把原图的 EXIF / IPTC / XMP / ICC 原样搬到输出文件上，并修正尺寸类标签 #>
    param(
        [string]$Source,
        [string]$Target,
        [int]$Width,
        [int]$Height
    )

    if (-not $PreserveMetadata -or -not $ExifTool) { return $true }

    $etArgs = New-Object System.Collections.Generic.List[string]
    $etArgs.Add('-m')
    $etArgs.Add('-q'); $etArgs.Add('-q')
    $etArgs.Add('-overwrite_original')
    $etArgs.Add('-TagsFromFile'); $etArgs.Add($Source)
    $etArgs.Add('-all:all')
    # -all:all 不含 ICC（ICC 是"配置文件"不是普通标签），必须单独指定，
    # 否则输出会丢掉色彩配置文件，看图软件按 sRGB 解释，颜色又变一次
    $etArgs.Add('-icc_profile')
    if ($StripExifThumbnail) { $etArgs.Add('-IFD1:all=') }
    $etArgs.Add("-ExifImageWidth=$Width")
    $etArgs.Add("-ExifImageHeight=$Height")
    $etArgs.Add("-XMP-exif:PixelXDimension=$Width")
    $etArgs.Add("-XMP-exif:PixelYDimension=$Height")
    $etArgs.Add($Target)

    & $ExifTool $etArgs.ToArray() 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Invoke-MpvDownscale {
    <# 用 mpv + SSimDownscaler.glsl 做 SSIM 降采样，结果写入无损 PNG #>
    param(
        [string]$Source,
        [string]$TempPng,
        [int]$TargetW,
        [int]$TargetH
    )

    [DpiFix]::Enable()
    $hwnd = [IntPtr]::Zero

    try {
        $hwnd = [MpvHost]::Create($TargetW, $TargetH)

        $mpvArgs = @(
            "`"$Source`""
            '--no-config', '--idle=no', '--force-window=yes'
            '--vo=' + $MpvVo, "--gpu-api=$MpvGpuApi"
            '--no-hidpi-window-scale', '--osd-level=0'
            '--pause=yes', '--keep-open=yes'
            '--image-display-duration=inf'
            # 不要让 mpv 按 EXIF Orientation 旋转像素，保持与原图像素一致
            '--video-rotate=no'
            # 窗口即目标尺寸，禁止保持比例产生黑边
            '--keepaspect=no', '--panscan=0', '--video-unscaled=no'
            '--deband=no', '--dither-depth=no'
            '--correct-downscaling=yes', '--linear-downscaling=no', '--sigmoid-upscaling=no'
            '--icc-profile-auto=no', '--target-prim=auto', '--target-trc=auto'
            "--dscale=$MpvDscale"
            "--glsl-shader=`"$Shader`""
            '--screenshot-format=png'
            '--screenshot-png-compression=0', '--screenshot-png-filter=0'
            '--screenshot-high-bit-depth=no'
            '--screenshot-tag-colorspace=yes'
            "--script=`"$LuaScript`""
            "--script-opts=output_path=`"$TempPng`""
            '--msg-level=all=warn'
        )

        if ($hwnd -ne [IntPtr]::Zero) {
            $mpvArgs += "--wid=$($hwnd.ToInt64())"
        }

        Start-Process -FilePath $Mpv -ArgumentList $mpvArgs -Wait -WindowStyle Hidden
    }
    finally {
        if ($hwnd -ne [IntPtr]::Zero) {
            [MpvHost]::DestroyWindow($hwnd) | Out-Null
        }
    }
}

function Invoke-MagickDownscale {
    param(
        [string]$Source,
        [string]$TempPng,
        [int]$TargetW,
        [int]$TargetH
    )

    & $Magick "$Source" `
        -alpha off -colorspace RGB `
        -filter $MagickFilter -resize "${TargetW}x${TargetH}!" `
        -colorspace sRGB -set colorspace sRGB `
        -depth 8 -strip `
        "$TempPng" 2>$null
}

# ══════════════════════════════════════════════════════════════════
#  单文件处理（工作单元）
# ══════════════════════════════════════════════════════════════════
function Invoke-DownscaleFile {
    param(
        [string]$Source,
        [string]$Destination,
        [double]$Pct
    )

    if (-not $Magick) {
        Write-Warning 'magick.exe 未找到（脚本目录或 PATH）。'
        return $false
    }

    if (-not (Test-Path -LiteralPath $Source)) {
        Write-Warning "源文件不存在: $Source"
        return $false
    }

    $srcItem = Get-Item -LiteralPath $Source
    $info    = Get-ImageSize -Path $Source

    if (-not $info) {
        Write-Warning "无法读取尺寸，跳过: $($srcItem.Name)"
        return $false
    }

    $target  = Get-TargetSize -Width $info.Width -Height $info.Height -Pct $Pct
    $targetW = $target[0]
    $targetH = $target[1]

    if ($targetW -ge $info.Width -or $targetH -ge $info.Height) {
        Write-Warning "目标尺寸未小于原图（$($info.Width)x$($info.Height) -> ${targetW}x${targetH}），跳过: $($srcItem.Name)"
        return $false
    }

    $destDir = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }

    # 临时 PNG 放系统临时目录，避免污染源目录
    $tmpPng = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName() + '.png')

    try {
        if ($DownscaleEngine -eq 'MPV') {
            if (-not $Mpv)                                { Write-Warning 'mpv.exe 未找到。'; return $false }
            if (-not (Test-Path -LiteralPath $Shader))    { Write-Warning "着色器缺失: $Shader"; return $false }
            if (-not (Test-Path -LiteralPath $LuaScript)) { Write-Warning "Lua 脚本缺失: $LuaScript"; return $false }

            Invoke-MpvDownscale -Source $Source -TempPng $tmpPng -TargetW $targetW -TargetH $targetH
        }
        else {
            Invoke-MagickDownscale -Source $Source -TempPng $tmpPng -TargetW $targetW -TargetH $targetH
        }

        if (-not (Test-Path -LiteralPath $tmpPng)) {
            Write-Warning "降采样失败（无输出）: $($srcItem.Name)"
            return $false
        }

        $outInfo = Get-ImageSize -Path $tmpPng
        if (-not $outInfo -or $outInfo.Width -ne $targetW -or $outInfo.Height -ne $targetH) {
            $got = if ($outInfo) { "$($outInfo.Width)x$($outInfo.Height)" } else { 'unknown' }
            Write-Warning "尺寸不符：期望 ${targetW}x${targetH}，实际 $got，放弃: $($srcItem.Name)"
            return $false
        }

        # ── 转 JPEG（最高画质，只编码一次）──────
        $mkArgs = New-Object System.Collections.Generic.List[string]
        $mkArgs.Add($tmpPng)
        $mkArgs.AddRange([string[]]@('-background', 'white', '-alpha', 'remove', '-alpha', 'off'))
        $mkArgs.Add('-strip')

        # 注意：没有 exiftool 时无法把原图 EXIF 搬到"另一个文件"上
        # （`-profile` 只吃 ICC 配置文件路径，喂 JPEG 会报错），
        # 所以这里不再假装能复制，只在上层给出一次明确警告。

        $mkArgs.AddRange([string[]]@('-quality', [string]$JpegQuality))
        $mkArgs.AddRange([string[]]@('-sampling-factor', $JpegSampling))
        $mkArgs.AddRange([string[]]@('-interlace', $JpegInterlace))
        $mkArgs.AddRange([string[]]@('-define', "jpeg:dct-method=$JpegDctMethod"))
        $mkArgs.AddRange([string[]]@('-define', 'jpeg:optimize-coding=true'))
        $mkArgs.Add($Destination)

        & $Magick $mkArgs.ToArray() 2>$null

        if (-not (Test-Path -LiteralPath $Destination)) {
            Write-Warning "JPEG 编码失败: $($srcItem.Name)"
            return $false
        }

        # ── 回灌 EXIF / ICC / XMP ───────────────
        if (-not (Copy-ImageMetadata -Source $Source -Target $Destination -Width $targetW -Height $targetH)) {
            Write-Warning "元数据写入可能不完整: $($srcItem.Name)"
        }

        # ── 时间戳 ──────────────────────────────
        if ($PreserveFileTime) {
            $destItem = Get-Item -LiteralPath $Destination
            $destItem.CreationTime   = $srcItem.CreationTime
            $destItem.LastWriteTime  = $srcItem.LastWriteTime
        }

        $kb = [math]::Round((Get-Item -LiteralPath $Destination).Length / 1KB)
        Write-Host ("  OK  {0}  {1}x{2} -> {3}x{4}  ({5} KB)" -f `
            $srcItem.Name, $info.Width, $info.Height, $targetW, $targetH, $kb) -ForegroundColor Green

        return $true
    }
    finally {
        if (Test-Path -LiteralPath $tmpPng) {
            Remove-Item -LiteralPath $tmpPng -Force -ErrorAction SilentlyContinue
        }
    }
}

# ══════════════════════════════════════════════════════════════════
#  子进程工作模式
# ══════════════════════════════════════════════════════════════════
if ($WorkerMode) {
    try {
        $ok = Invoke-DownscaleFile -Source $WorkerInput -Destination $WorkerOutput -Pct $DefaultPercent
        exit $(if ($ok) { 0 } else { 1 })
    }
    catch {
        Write-Warning "$($_.Exception.Message)"
        exit 1
    }
}

# ══════════════════════════════════════════════════════════════════
#  主流程：收集文件 -> 计算输出路径 -> 并发派发
# ══════════════════════════════════════════════════════════════════

if (-not $Paths -or $Paths.Count -eq 0) {
    Write-Host ''
    Write-Host '用法：把 .jpg 文件或文件夹拖到 SSIM-Downscale.cmd 上。' -ForegroundColor Yellow
    Write-Host '或：powershell -File SSIM-Downscale-JPG.ps1 -Percent 50 -OutDir out <文件/文件夹>...' -ForegroundColor Yellow
    Write-Host ''
    exit 1
}

function Get-OutputBase {
    param([string]$AnchorDir)

    if ([IO.Path]::IsPathRooted($DefaultOutDir)) { return $DefaultOutDir }
    if ($OutDirFollowsSource) { return (Join-Path $AnchorDir $DefaultOutDir) }
    return (Join-Path $ScriptDir $DefaultOutDir)
}

$tasks = New-Object System.Collections.Generic.List[object]
$seen  = New-Object System.Collections.Generic.HashSet[string]

foreach ($p in $Paths) {
    if (-not $p) { continue }

    $item = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue
    if (-not $item) { Write-Warning "找不到: $p"; continue }

    if ($item.PSIsContainer) {
        $root     = $item.FullName.TrimEnd('\')
        $outBase  = (Get-OutputBase -AnchorDir $root)
        # 带分隔符再比较，否则 out 会把 outputs、out2 这类兄弟目录一起吞掉
        $outPrefix = $outBase.TrimEnd('\') + '\'

        $gci = @{ LiteralPath = $root; File = $true }
        if ($RecurseFolders) { $gci['Recurse'] = $true }

        foreach ($f in (Get-ChildItem @gci -ErrorAction SilentlyContinue)) {
            if ($Extensions -notcontains $f.Extension.ToLowerInvariant()) { continue }
            # 跳过输出目录自身，避免二次处理
            if ($f.FullName.StartsWith($outPrefix, [StringComparison]::OrdinalIgnoreCase)) { continue }

            $sub = ''
            if ($MirrorFolderStructure) {
                $sub = $f.DirectoryName.Substring($root.Length).TrimStart('\')
            }

            $tasks.Add([pscustomobject]@{
                Source  = $f
                OutDirP = $(if ($sub) { Join-Path $outBase $sub } else { $outBase })
            })
        }
    }
    else {
        if ($Extensions -notcontains $item.Extension.ToLowerInvariant()) {
            Write-Warning "非 JPEG，跳过: $($item.Name)"
            continue
        }

        $tasks.Add([pscustomobject]@{
            Source  = $item
            OutDirP = (Get-OutputBase -AnchorDir $item.DirectoryName)
        })
    }
}

# ── 去重 + 计算最终输出文件名 ─────────────────────
$plan = New-Object System.Collections.Generic.List[object]

foreach ($t in $tasks) {
    if (-not $seen.Add($t.Source.FullName.ToLowerInvariant())) { continue }

    $baseName = [IO.Path]::GetFileNameWithoutExtension($t.Source.Name) + $NameSuffix
    $dest     = Join-Path $t.OutDirP ($baseName + '.jpg')

    if ($dest.ToLowerInvariant() -eq $t.Source.FullName.ToLowerInvariant()) {
        Write-Warning "输出路径与原图相同，已跳过（请修改 OutDir 或 NameSuffix）: $($t.Source.Name)"
        continue
    }

    if (-not $OverwriteExisting) {
        $n = 1
        while (Test-Path -LiteralPath $dest) {
            $dest = Join-Path $t.OutDirP ("$baseName-$n.jpg")
            $n++
        }
    }

    $plan.Add([pscustomobject]@{ Source = $t.Source.FullName; Dest = $dest })
}

if ($plan.Count -eq 0) {
    Write-Host '没有可处理的 JPEG 文件。' -ForegroundColor Yellow
    exit 1
}

$maxc = $DefaultConcurrency
if ($maxc -le 0) {
    $maxc = [math]::Max(1, [math]::Min(4, [int]([Environment]::ProcessorCount / 2)))
}
$maxc = [math]::Min($maxc, $plan.Count)

Write-Host ''
Write-Host ("引擎: {0} | 缩放: {1}% | 并发: {2} | 文件: {3}" -f `
    $DownscaleEngine, $DefaultPercent, $maxc, $plan.Count) -ForegroundColor Cyan
if ($DownscaleEngine -eq 'MPV') {
    Write-Host '算法: SSimDownscaler.glsl (SSIM) + dscale=' -NoNewline -ForegroundColor DarkCyan
    Write-Host $MpvDscale -ForegroundColor DarkCyan
}
if (-not $ExifTool) {
    Write-Warning ' 未找到 exiftool.exe：输出文件将不带 EXIF / ICC（ImageMagick 无法把元数据从另一个文件搬过来）。'
}
Write-Host ''

$okCount   = 0
$failCount = 0
$swatch    = [Diagnostics.Stopwatch]::StartNew()

if ($plan.Count -eq 1) {
    # 单文件：直接在当前进程处理，省掉子进程开销
    if (Invoke-DownscaleFile -Source $plan[0].Source -Destination $plan[0].Dest -Pct $DefaultPercent) {
        $okCount++
    } else {
        $failCount++
    }
}
else {
    $hostExe = (Get-Process -Id $PID).Path

    $queue = New-Object System.Collections.Queue
    foreach ($job in $plan) { $queue.Enqueue($job) }

    $running = New-Object System.Collections.ArrayList

    try {
        while ($queue.Count -gt 0 -or $running.Count -gt 0) {

            while ($running.Count -lt $maxc -and $queue.Count -gt 0) {
                $job = $queue.Dequeue()

                $argList = @(
                    '-NoProfile', '-NoLogo', '-ExecutionPolicy', 'Bypass'
                    '-File', "`"$ScriptPath`""
                    '-WorkerMode'
                    '-WorkerInput',  "`"$($job.Source)`""
                    '-WorkerOutput', "`"$($job.Dest)`""
                    '-Percent', ([double]$DefaultPercent).ToString([Globalization.CultureInfo]::InvariantCulture)
                    '-Engine',  $DownscaleEngine
                )

                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName               = $hostExe
                $psi.Arguments              = ($argList -join ' ')
                $psi.UseShellExecute        = $false
                $psi.CreateNoWindow         = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError  = $true
                $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
                $psi.StandardErrorEncoding  = [Text.Encoding]::UTF8
                $psi.WorkingDirectory       = $ScriptDir

                try {
                    $proc = [System.Diagnostics.Process]::Start($psi)
                }
                catch {
                    $failCount++
                    Write-Host ("  FAIL  {0}  {1}" -f (Split-Path -Leaf $job.Source), $_.Exception.Message) -ForegroundColor Red
                    continue
                }

                # 避免子进程写满管道后卡住
                $outTask = $proc.StandardOutput.ReadToEndAsync()
                $errTask = $proc.StandardError.ReadToEndAsync()

                [void]$running.Add([pscustomobject]@{
                    Proc     = $proc
                    Job      = $job
                    OutTask  = $outTask
                    ErrTask  = $errTask
                    Started  = [DateTime]::UtcNow
                    TimedOut = $false
                })
            }

            Start-Sleep -Milliseconds 100

            $finished = New-Object System.Collections.ArrayList
            foreach ($r in $running) {
                if ($r.Proc.HasExited) { [void]$finished.Add($r); continue }
                if (([DateTime]::UtcNow - $r.Started).TotalSeconds -gt $WorkerTimeoutSec) {
                    $r.TimedOut = $true
                    try { $r.Proc.Kill() } catch { }
                    try { [void]$r.Proc.WaitForExit(5000) } catch { }
                    [void]$finished.Add($r)
                }
            }

            foreach ($f in $finished) {
                [void]$running.Remove($f)

                $txt = ''
                try { $txt += $f.OutTask.Result } catch { }
                try { $txt += $f.ErrTask.Result } catch { }
                if ($txt -and $txt.Trim()) { Write-Host $txt.TrimEnd() }

                if ($f.TimedOut) {
                    $failCount++
                    Write-Host ("  FAIL  {0}（超时 {1}s 已终止）" -f (Split-Path -Leaf $f.Job.Source), $WorkerTimeoutSec) -ForegroundColor Red
                }
                elseif ($f.Proc.ExitCode -eq 0) {
                    $okCount++
                }
                else {
                    $failCount++
                    Write-Host ("  FAIL  " + (Split-Path -Leaf $f.Job.Source)) -ForegroundColor Red
                }

                try { $f.Proc.Dispose() } catch { }
            }

            $done = $okCount + $failCount
            Write-Progress -Activity 'SSIM 降采样中' `
                -Status "$done / $($plan.Count)" `
                -PercentComplete ([int](100 * $done / $plan.Count))
        }
    }
    finally {
        Write-Progress -Activity 'SSIM 降采样中' -Completed
        # Ctrl+C 时把还没退出的子进程收掉，避免残留 mpv / 隐藏窗口
        foreach ($r in $running) {
            try { if (-not $r.Proc.HasExited) { $r.Proc.Kill() } } catch { }
            try { $r.Proc.Dispose() } catch { }
        }
    }
}

$swatch.Stop()

Write-Host ''
Write-Host ("完成：成功 {0}，失败 {1}，用时 {2:N1}s" -f `
    $okCount, $failCount, $swatch.Elapsed.TotalSeconds) -ForegroundColor Cyan
Write-Host ("输出目录：{0}" -f (Split-Path -Parent $plan[0].Dest)) -ForegroundColor Cyan
Write-Host ''

exit $(if ($failCount -gt 0) { 1 } else { 0 })
