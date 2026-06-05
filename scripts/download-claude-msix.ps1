#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$OutputPath = '',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$script:ExitCode = 0
$script:Skipped = $false
$script:LogPath = ''

$script:DownloadUrl = 'https://claude.ai/api/desktop/win32/x64/msix/latest/redirect'
$script:UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
$script:MinSizeMb = 150

function Write-Step([string]$Message) {
    Write-Host ">> $Message" -ForegroundColor Cyan
}

function Write-Ok([string]$Message) {
    Write-Host "   $Message" -ForegroundColor Green
}

function Write-Warn([string]$Message) {
    Write-Host "   $Message" -ForegroundColor Yellow
}

function Write-Fail([string]$Message) {
    Write-Host "   $Message" -ForegroundColor Red
}

function Format-SizeMb([long]$Bytes) {
    return '{0:N1} MB' -f ($Bytes / 1MB)
}

function Test-NetworkBasic {
    Write-Step '检查网络连通性...'
    try {
        $null = Test-NetConnection -ComputerName 'claude.ai' -Port 443 -WarningAction SilentlyContinue -ErrorAction Stop
        Write-Ok '可连接 claude.ai:443'
        return $true
    }
    catch {
        Write-Warn '无法探测 claude.ai:443（可能被防火墙/网络策略拦截）'
        Write-Warn '将继续尝试下载；若失败请检查代理或网络环境。'
        return $false
    }
}

function Invoke-DownloadWithBits {
    param(
        [string]$Uri,
        [string]$Destination
    )

    Write-Step '下载方式：BITS（带进度条）'
    $temp = "$Destination.download"
    if (Test-Path -LiteralPath $temp) {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }

    Start-BitsTransfer `
        -Source $Uri `
        -Destination $temp `
        -DisplayName 'Claude Desktop MSIX' `
        -Description '正在从官网下载 Claude.msix' `
        -Priority Foreground `
        -TransferType Download `
        -CustomHeaders @("User-Agent: $script:UserAgent") `
        -ErrorAction Stop

    Move-Item -LiteralPath $temp -Destination $Destination -Force
    Write-Ok 'BITS 下载完成'
}

function Invoke-DownloadWithCurl {
    param(
        [string]$Uri,
        [string]$Destination
    )

    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) {
        throw 'curl.exe 不可用'
    }

    Write-Step '下载方式：curl（带进度条）'
    $temp = "$Destination.download"
    if (Test-Path -LiteralPath $temp) {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }

    & curl.exe -L --fail --progress-bar `
        -A $script:UserAgent `
        -o $temp `
        $Uri
    if ($LASTEXITCODE -ne 0) {
        throw "curl 退出码: $LASTEXITCODE"
    }

    Move-Item -LiteralPath $temp -Destination $Destination -Force
    Write-Ok 'curl 下载完成'
}

function Invoke-DownloadWithWebRequest {
    param(
        [string]$Uri,
        [string]$Destination
    )

    Write-Step '下载方式：Invoke-WebRequest（无进度条，请耐心等待）'
    $temp = "$Destination.download"
    if (Test-Path -LiteralPath $temp) {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }

    $previousProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest `
            -Uri $Uri `
            -OutFile $temp `
            -Headers @{ 'User-Agent' = $script:UserAgent } `
            -MaximumRedirection 10 `
            -UseBasicParsing `
            -TimeoutSec 0 `
            -ErrorAction Stop
    }
    finally {
        $ProgressPreference = $previousProgress
    }

    Move-Item -LiteralPath $temp -Destination $Destination -Force
    Write-Ok 'Invoke-WebRequest 下载完成'
}

function Invoke-ClaudeMsixDownload {
    param(
        [string]$Uri,
        [string]$Destination
    )

    $methods = @(
        @{ Name = 'BITS'; Action = { Invoke-DownloadWithBits -Uri $Uri -Destination $Destination } }
        @{ Name = 'curl'; Action = { Invoke-DownloadWithCurl -Uri $Uri -Destination $Destination } }
        @{ Name = 'Invoke-WebRequest'; Action = { Invoke-DownloadWithWebRequest -Uri $Uri -Destination $Destination } }
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($method in $methods) {
        try {
            & $method.Action
            return
        }
        catch {
            $msg = "$($method.Name): $($_.Exception.Message)"
            $errors.Add($msg)
            Write-Warn "下载失败 — $msg"
        }
    }

    throw ($errors -join ' | ')
}

function Test-DownloadedPackage {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw '下载完成但未找到目标文件'
    }

    $size = (Get-Item -LiteralPath $Path).Length
    $sizeMb = $size / 1MB
    Write-Ok "文件大小：$(Format-SizeMb $size)"

    if ($sizeMb -lt $script:MinSizeMb) {
        throw "文件过小（$(Format-SizeMb $size)），可能不是完整 MSIX（通常约 200MB）。请重试或手动下载。"
    }

    $header = [byte[]]::new(4)
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $read = $stream.Read($header, 0, 4)
        if ($read -lt 4 -or $header[0] -ne 0x50 -or $header[1] -ne 0x4B) {
            throw '文件头不是 ZIP/MSIX 格式（应以 PK 开头）'
        }
    }
    finally {
        $stream.Dispose()
    }

    Write-Ok '文件格式校验通过（ZIP/MSIX）'
}

function Wait-BeforeClose {
    Write-Host '----------------------------------------' -ForegroundColor DarkGray
    if ($script:LogPath) {
        Write-Host "完整日志: $script:LogPath" -ForegroundColor Cyan
    }
    if ($script:Skipped) {
        Write-Host '已取消，未重新下载。' -ForegroundColor Yellow
    }
    elseif ($script:ExitCode -eq 0) {
        Write-Host '下载流程已结束（成功）。' -ForegroundColor Green
        Write-Host '下一步：回到上级目录，双击 安装Claude桌面版.bat 安装，安装后重启电脑。' -ForegroundColor DarkGray
    }
    else {
        Write-Host '下载流程已结束（失败）。请查看上方红字或日志文件。' -ForegroundColor Red
    }
    Write-Host '按回车键关闭此窗口...' -ForegroundColor Yellow
    [void](Read-Host)
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$rootDir = Split-Path -Parent $scriptDir
$pkgDir = Join-Path $rootDir 'pkg'
$logDir = Join-Path $rootDir 'log'
$null = New-Item -ItemType Directory -Force -Path $pkgDir, $logDir
$script:LogPath = Join-Path $logDir 'download-claude-msix.log'

try {
    Start-Transcript -Path $script:LogPath -Append -Force | Out-Null

    if (-not $OutputPath) {
        $OutputPath = Join-Path $pkgDir 'Claude.msix'
    }
    else {
        $OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    }

    Write-Host ''
    Write-Host '========================================' -ForegroundColor DarkGray
    Write-Host '   Claude Desktop MSIX 官网下载' -ForegroundColor Magenta
    Write-Host '========================================' -ForegroundColor DarkGray
    Write-Host '   来源: claude.ai 官方 API（自动跟随重定向）' -ForegroundColor DarkGray
    Write-Host "   保存至: $OutputPath"
    Write-Host "   日志: $script:LogPath"
    Write-Host ''

    if ((Test-Path -LiteralPath $OutputPath) -and -not $Force) {
        $existingMb = Format-SizeMb (Get-Item -LiteralPath $OutputPath).Length
        Write-Warn "已存在 Claude.msix（$existingMb）"
        $answer = Read-Host '是否覆盖下载？输入 yes 后回车，其他键取消'
        if ($answer -notmatch '^(?i)yes$') {
            Write-Warn '已取消，保留现有文件。'
            $script:Skipped = $true
        }
        else {
            $Force = $true
        }
    }

    if (-not $script:Skipped -and (-not (Test-Path -LiteralPath $OutputPath) -or $Force)) {
        $null = Test-NetworkBasic

        Write-Step "开始下载：$script:DownloadUrl"
        Invoke-ClaudeMsixDownload -Uri $script:DownloadUrl -Destination $OutputPath
        Test-DownloadedPackage -Path $OutputPath

        Write-Host ''
        Write-Ok "已保存：$OutputPath"
    }
}
catch {
    Write-Fail $_.Exception.Message
    Write-Host ''
    Write-Fail '下载失败。常见原因：'
    Write-Host '   1. 网络无法访问 claude.ai — 需可直连海外或使用系统代理' -ForegroundColor Yellow
    Write-Host '   2. 企业防火墙拦截 — 联系 IT 放行 HTTPS 出站' -ForegroundColor Yellow
    Write-Host '   3. 磁盘空间不足 — MSIX 约 200MB，临时文件还需额外空间' -ForegroundColor Yellow
    Write-Host '   4. 手动下载 — 浏览器打开上述 URL，保存为 Claude.msix 放到 pkg 目录' -ForegroundColor Yellow
    $script:ExitCode = 1
}
finally {
    try { Stop-Transcript | Out-Null } catch {}
    Wait-BeforeClose
    exit $script:ExitCode
}
