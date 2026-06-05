#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$PackagePath = ''
)

$ErrorActionPreference = 'Stop'
$script:ExitCode = 0
$script:LogPath = ''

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

function Test-IsAdmin {
    $principal = New-Object Security.Principal.WindowsPrincipal(
        [Security.Principal.WindowsIdentity]::GetCurrent()
    )
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Stop-ClaudeInstallBlockers {
    Write-Step '安装前清理（进程 / 残留服务 / 旧版 MSIX）...'

    $names = @('Claude', 'cowork-svc', 'cowork', 'chrome-native-host')
    $procs = Get-Process -ErrorAction SilentlyContinue |
        Where-Object {
            $n = $_.ProcessName
            ($names -contains $n) -or ($n -like 'Claude*')
        }
    if ($procs) {
        $procs | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        Write-Ok "已结束 $($procs.Count) 个 Claude 相关进程"
    }
    else {
        Write-Warn '未发现运行中的 Claude 进程'
    }

    $svcName = 'CoworkVMService'
    $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') {
        try {
            Stop-Service -Name $svcName -Force -ErrorAction Stop
            Start-Sleep -Seconds 2
            Write-Ok '已停止 CoworkVMService'
        }
        catch {
            Write-Warn "停止 CoworkVMService 失败: $($_.Exception.Message)"
        }
    }

    $null = & sc.exe delete $svcName 2>&1
    Start-Sleep -Seconds 1

    $regPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\CoworkVMService'
    if (Test-Path -LiteralPath $regPath) {
        try {
            Remove-Item -LiteralPath $regPath -Recurse -Force -ErrorAction Stop
            Write-Ok '已删除 CoworkVMService 注册表残留'
        }
        catch {
            Write-Warn 'CoworkVMService 注册表仍存在，若安装失败请先运行 卸载Claude桌面版.bat 后重启'
        }
    }

    $provisioned = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like '*Claude*' }
    foreach ($pkg in $provisioned) {
        try {
            Remove-AppxProvisionedPackage -Online -PackageName $pkg.PackageName -AllUsers -ErrorAction Stop
            Write-Ok "已移除旧版预置包: $($pkg.PackageName)"
        }
        catch {
            Write-Warn "旧版预置包未能移除: $($pkg.PackageName) — $($_.Exception.Message)"
        }
    }
    if (-not $provisioned) {
        Write-Warn '未发现 Claude 预置包'
    }

    $packages = @(
        Get-AppxPackage -Name '*Claude*' -ErrorAction SilentlyContinue
        Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*Claude*' }
    ) | Sort-Object PackageFullName -Unique

    foreach ($pkg in $packages) {
        try {
            Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
            Write-Ok "已移除旧版 MSIX: $($pkg.PackageFullName)"
        }
        catch {
            try {
                Remove-AppxPackage -Package $pkg.PackageFullName -ErrorAction Stop
                Write-Ok "已移除旧版 MSIX（当前用户）: $($pkg.PackageFullName)"
            }
            catch {
                Write-Warn "旧版 MSIX 未能移除: $($pkg.PackageFullName)"
            }
        }
    }

    if (-not $packages) {
        Write-Warn '未发现已安装的 Claude MSIX'
    }
}

function Show-InstallFailureHelp {
    Write-Host ''
    Write-Fail '安装失败。常见原因与处理：'
    Write-Host '   1. CoworkVMService 幽灵服务残留 — 先运行 卸载Claude桌面版.bat，重启后再装' -ForegroundColor Yellow
    Write-Host '   2. MSIX 文件不完整 — 重新下载 Claude.msix（约 200MB）' -ForegroundColor Yellow
    Write-Host '   3. 企业策略限制 — 联系 IT 放行 MSIX 侧载' -ForegroundColor Yellow
    Write-Host '   4. 查看完整日志 — 打开 log\install-claude-desktop.log' -ForegroundColor Yellow
    Write-Host ''
}

function Wait-BeforeClose {
    Write-Host '----------------------------------------' -ForegroundColor DarkGray
    if ($script:LogPath) {
        Write-Host "完整日志: $script:LogPath" -ForegroundColor Cyan
    }
    if ($script:ExitCode -eq 0) {
        Write-Host '安装流程已结束（成功）。' -ForegroundColor Green
    }
    else {
        Write-Host '安装流程已结束（失败）。请查看上方红字或日志文件。' -ForegroundColor Red
    }
    Write-Host '按回车键关闭此窗口...' -ForegroundColor Yellow
    [void](Read-Host)
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$rootDir = Split-Path -Parent $scriptDir
$pkgDir = Join-Path $rootDir 'pkg'
$logDir = Join-Path $rootDir 'log'
$null = New-Item -ItemType Directory -Force -Path $pkgDir, $logDir
$script:LogPath = Join-Path $logDir 'install-claude-desktop.log'

try {
    Start-Transcript -Path $script:LogPath -Append -Force | Out-Null

    if (-not $PackagePath) {
        $PackagePath = Join-Path $pkgDir 'Claude.msix'
    }

    Write-Host ''
    Write-Host '========================================' -ForegroundColor DarkGray
    Write-Host '   Claude Desktop 离线安装（全用户）' -ForegroundColor Magenta
    Write-Host '========================================' -ForegroundColor DarkGray
    Write-Host '   说明：' -ForegroundColor DarkGray
    Write-Host '   1. 请将 Claude.msix 放在 pkg 目录（或运行 scripts\下载安装包.bat 下载）' -ForegroundColor DarkGray
    Write-Host '   2. 安装成功后必须重启电脑才能打开 Claude' -ForegroundColor DarkGray
    Write-Host "   3. 日志文件: $script:LogPath"
    Write-Host ''

    if (-not (Test-Path -LiteralPath $PackagePath)) {
        Write-Fail "未找到 MSIX 安装包：$PackagePath"
        Write-Host '请将 Claude.msix 放在 pkg 目录，或运行 scripts\下载安装包.bat 下载后重试。' -ForegroundColor Yellow
        $script:ExitCode = 1
    }
    elseif (-not (Test-IsAdmin)) {
        Write-Fail '需要管理员权限。'
        Write-Host '请双击 安装Claude桌面版.bat，脚本会自动请求管理员权限。' -ForegroundColor Yellow
        $script:ExitCode = 1
    }
    else {
        $PackagePath = (Resolve-Path -LiteralPath $PackagePath).Path
        $msixSizeMb = [math]::Round((Get-Item -LiteralPath $PackagePath).Length / 1MB, 1)

        Write-Step "安装包：$PackagePath ($msixSizeMb MB)"
        if ($msixSizeMb -lt 150) {
            Write-Warn '安装包偏小，可能不是完整 MSIX，建议重新下载（通常约 200MB）'
        }

        Stop-ClaudeInstallBlockers

        try {
            Write-Step '正在全用户预置安装...'
            Add-AppxProvisionedPackage -Online -PackagePath $PackagePath -SkipLicense -Regions 'all' | Out-Null
            Write-Ok '全用户预置安装完成。'

            $provisioned = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like '*Claude*' }
            $installed = Get-AppxPackage -Name '*Claude*' -AllUsers -ErrorAction SilentlyContinue

            if ($provisioned) {
                Write-Ok "已预置包：$($provisioned.PackageName)"
            }
            if ($installed) {
                Write-Ok "已注册用户包：$($installed.PackageFullName)"
            }
            if (-not $provisioned -and -not $installed) {
                Write-Warn '命令执行完成，但未检测到 Claude 包。'
                $script:ExitCode = 1
            }
            else {
                $userPkgDir = Join-Path $env:LOCALAPPDATA 'Packages\Claude_pzs8sxrjxfjjc'
                $needsReboot = $false

                if ($installed -and $installed.Status -ne 'Ok') {
                    $needsReboot = $true
                    Write-Warn "当前包状态：$($installed.Status)（未完成，此时打不开 Claude）"
                }
                if (-not (Test-Path -LiteralPath $userPkgDir)) {
                    $needsReboot = $true
                    Write-Warn '当前用户尚未完成注册（Packages 目录未生成）'
                }

                Write-Host ''
                if ($needsReboot) {
                    Write-Host '========================================' -ForegroundColor Red
                    Write-Host '  重要：必须先重启电脑，才能打开 Claude！' -ForegroundColor Red
                    Write-Host '  安装成功 ≠ 可立即使用，Servicing 状态需重启完成注册' -ForegroundColor Red
                    Write-Host '========================================' -ForegroundColor Red
                }
                else {
                    Write-Ok '安装已完成，可从开始菜单启动 Claude。'
                }
            }
        }
        catch {
            Write-Fail $_.Exception.Message
            if ($_.Exception.Message -match '0x80073CF6|windows\.service|0x80070002') {
                Write-Warn '常见原因：CoworkVMService 幽灵服务残留，请先卸载并重启。'
            }
            Show-InstallFailureHelp
            $script:ExitCode = 1
        }
    }
}
catch {
    Write-Fail "脚本异常: $($_.Exception.Message)"
    $script:ExitCode = 1
}
finally {
    try { Stop-Transcript | Out-Null } catch {}
    Wait-BeforeClose
    exit $script:ExitCode
}
