# Tailscale 组网一键脚本 (Windows)
#
# 拓扑:
#   被控端 (Mac/Win) ──┐
#                      ├── Tailscale 自动组网 (优先直连, 失败走 DERP 中继)
#   控制端 (Mac/Win) ──┘   不需要 VPS
#
# 用法: 管理员 PowerShell 里跑:
#   powershell -ExecutionPolicy Bypass -File .\ts-setup.ps1
# 按菜单选 1 (被控端) 或 2 (控制端)。脚本会自动提权, 不用手动右键管理员。
#
# 和 Mac 版的区别 (Windows 官方客户端的限制, 脚本绕不过):
#   - 静默装 MSI (TS_NOLAUNCH=1 不弹 GUI, TS_WINUI=0 不要新版窗口界面),
#     但登录 Windows 后系统托盘里仍会有 Tailscale 图标, 可在
#     任务栏设置 -> 其他系统托盘图标 里手动关掉它的显示。
#   - 被控端用 unattended (无人值守) 模式: 注销/重启未登录也能连。

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$TsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'

function Log($msg)  { Write-Host "[+] $msg" -ForegroundColor Green }
function Warn($msg) { Write-Host "[!] $msg" -ForegroundColor Yellow }
function Die($msg)  { Write-Host "[x] $msg" -ForegroundColor Red; exit 1 }

# 自动提权: 不是管理员就以管理员重开自己
$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Log '需要管理员权限, 正在提权重开 ...'
    Start-Process powershell.exe -Verb RunAs -ArgumentList `
        "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit 0
}


# Tailscale 官方没有汉化 (CLI 和 GUI 都只有英文, 无语言设置),
# 脚本层把常见输出转译成中文; netcheck 等长输出仍是英文原文。
function ConvertTo-Zh {
    param([Parameter(ValueFromPipeline = $true)][string]$Line)
    process {
        $Line `
            -replace 'To authenticate, visit:', '请打开下面链接完成授权:' `
            -replace '^Logged out\.', '未登录。' `
            -replace 'offline, last seen', '离线, 上次在线' `
            -replace '\boffline\b', '离线' `
            -replace '\bidle\b', '空闲' `
            -replace '\bactive\b', '活跃' `
            -replace 'relay "', '中继 "' `
            -replace '\bdirect\b', '直连' `
            -replace '\btx\b', '已发送' `
            -replace '\brx\b', '已接收' `
            -replace '^pong from ', '收到回应: ' `
            -replace ' via DERP', ' 经中继 DERP' `
            -replace ' via ', ' 经 ' `
            -replace ' in (\d+)ms', ' 耗时 $1ms'
    }
}

# ==================== 安装 ====================

function Ensure-Tailscale($role) {
    if (Test-Path $TsExe) {
        Log 'Tailscale 已安装'
    } else {
        $arch = switch ($env:PROCESSOR_ARCHITECTURE) {
            'AMD64' { 'amd64' }
            'ARM64' { 'arm64' }
            'x86'   { 'x86' }
            default { Die "不支持的 CPU 架构: $env:PROCESSOR_ARCHITECTURE" }
        }
        $url = "https://pkgs.tailscale.com/stable/tailscale-setup-latest-$arch.msi"
        $msi = Join-Path $env:TEMP 'tailscale-setup.msi'
        Log "下载官方 MSI ($arch): $url"
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $msi

        $props = 'TS_NOLAUNCH=1 TS_WINUI=0'
        if ($role -eq 'server') { $props += ' TS_UNATTENDEDMODE=always' }
        Log "静默安装 ($props) ..."
        $p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList `
            "/i `"$msi`" /qn /norestart $props"
        Remove-Item $msi -Force -ErrorAction SilentlyContinue
        if ($p.ExitCode -notin 0, 3010) {
            Die "MSI 安装失败, 退出码 $($p.ExitCode) (3010 是成功但需重启)"
        }
        if (-not (Test-Path $TsExe)) { Die "装完没找到 $TsExe, 安装可能没成功" }
    }

    # 服务开机自启并确保在运行
    $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    if (-not $svc) { Die '没找到 Tailscale 服务, 安装可能不完整' }
    Set-Service -Name 'Tailscale' -StartupType Automatic
    if ($svc.Status -ne 'Running') {
        Start-Service -Name 'Tailscale'
        $svc.WaitForStatus('Running', '00:00:30')
    }
    Log 'Tailscale 服务已运行 (开机自启)'
}

# ==================== 入网登录 ====================

function Do-Up($role) {
    $defaultHost = if ($role -eq 'server') { 'win-server' } else { 'win-client' }
    $hostName = Read-Host "本机在 Tailscale 里的名字 [$defaultHost]"
    if (-not $hostName) { $hostName = $defaultHost }
    if ($hostName -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*$') {
        Die "名字只能用字母、数字和连字符, 且不能以连字符开头: $hostName"
    }

    Write-Host ''
    Write-Host '登录方式二选一:'
    Write-Host '  - 直接回车: 浏览器授权 (终端会给出一个链接, 打开登录同一账号即可)'
    Write-Host '  - 粘贴 auth key: 在 Tailscale 后台 Settings -> Keys 生成, 免浏览器'
    $secure = Read-Host 'auth key (可留空, 输入不回显)' -AsSecureString
    $authKey = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))

    $upArgs = @('up', "--hostname=$hostName")
    if ($role -eq 'server') { $upArgs += '--unattended=true' }
    if ($authKey) {
        if ($authKey -notlike 'tskey-auth-*') {
            Warn 'auth key 格式看起来不对 (应以 tskey-auth- 开头), 仍尝试继续'
        }
        $upArgs += "--auth-key=$authKey"
        Log "用 auth key 入网 (名字: $hostName) ..."
    } else {
        Log "入网 (名字: $hostName), 下面出现的链接请复制到浏览器打开并登录 ..."
    }
    & $TsExe @upArgs | ConvertTo-Zh
    if ($LASTEXITCODE -ne 0) { Die "tailscale up 失败, 退出码 $LASTEXITCODE" }

    $ip4 = (& $TsExe ip -4 | Select-Object -First 1)
    Write-Host ''
    Log "======= 入网完成 (角色: $role) ======="
    Write-Host "  本机名字          : $hostName"
    Write-Host "  本机 Tailscale IP : $ip4"
    Write-Host ''
    & $TsExe status | ConvertTo-Zh
    Write-Host ''

    if ($role -eq 'server') {
        Write-Host '【被控端还要做两件一次性手工操作】'
        Write-Host '  1. 开远程桌面: 设置 -> 系统 -> 远程桌面 -> 开启 (需 Windows 专业版)'
        Write-Host '  2. Tailscale 后台 Machines 页 -> 本机菜单 -> Disable Key Expiry'
        Write-Host '     (不关的话设备密钥 180 天后过期, 到时就连不上了)'
        Write-Host ''
        Write-Host "  控制端连本机: mstsc /v:$ip4   (Mac 上用 Microsoft Remote Desktop 连 $ip4)"
    } else {
        Write-Host '【控制端日常使用】'
        Write-Host '  连 Windows 被控端: mstsc /v:<被控端的 100.x.x.x>'
        Write-Host '  连 Mac 被控端    : 用任意 VNC 客户端连 <被控端的 100.x.x.x>:5900'
        Write-Host ''
        Write-Host '  两台都入网后, 跑本脚本选 3 测一下是直连还是走中继。'
    }
}

function Setup-Windows($role) {
    Ensure-Tailscale $role
    Do-Up $role
}

# ==================== 直连检测 ====================

function Check-Direct {
    if (-not (Test-Path $TsExe)) { Die 'Tailscale 还没装, 请先选 1 或 2' }
    & $TsExe status | ConvertTo-Zh
    Write-Host ''
    $peer = Read-Host '输入对端的名字或 100.x.x.x IP'
    if (-not $peer) { Die '对端不能为空' }

    Write-Host ''
    Log "tailscale ping $peer (最多 10 次, 打通直连会提前停) ..."
    & $TsExe ping --c 10 $peer | ConvertTo-Zh
    if ($LASTEXITCODE -ne 0) {
        Warn 'ping 没通: 对端可能不在线, 或还没入同一个账号的网络'
    }
    Write-Host ''
    Write-Host '怎么看结果:'
    Write-Host '  pong ... via <公网IP>:41641   = 直连, 这就是你要的, 可以退 VPS'
    Write-Host '  pong ... via DERP(hkg) 等     = 走官方中继, 体验不如原来的 CN2 GIA'
    Write-Host '                                  试试给一端开 IPv6 / 路由器 UPnP /'
    Write-Host '                                  给被控端做 UDP 41641 端口转发再测'
    Write-Host "想看 NAT 类型和中继延迟: & '$TsExe' netcheck"
}

# ==================== 卸载 ====================

function Uninstall-Windows {
    $ans = Read-Host '确认卸载本机 Tailscale 并退出网络? [y/N]'
    if ($ans -notmatch '^[yY]$') { Die '已取消' }

    if (Test-Path $TsExe) {
        & $TsExe logout
        if ($LASTEXITCODE -ne 0) { Warn 'logout 失败或本来就没登录, 继续卸载' }
    }
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        winget uninstall --id Tailscale.Tailscale -e --silent `
            --accept-source-agreements
        if ($LASTEXITCODE -ne 0) { Die "winget 卸载失败, 退出码 $LASTEXITCODE" }
    } else {
        Die '没找到 winget, 请到 设置 -> 应用 -> 已安装的应用 里手动卸载 Tailscale'
    }
    Log '已卸载。Tailscale 后台 Machines 页里这台设备的记录需手动删除'
}

# ==================== 主菜单 ====================

Write-Host ''
Write-Host '╔══════════════════════════════════════════════════════════╗'
Write-Host '║            Tailscale 组网一键脚本 (Windows)              ║'
Write-Host '║   被控端 ── Tailscale 直连/中继 ── 控制端                ║'
Write-Host '║   静默安装, 被控端无人值守模式                           ║'
Write-Host '╠══════════════════════════════════════════════════════════╣'
Write-Host '║  1) 被控端安装配置   (无人值守, 注销/重启也能连)         ║'
Write-Host '║  2) 控制端安装配置                                       ║'
Write-Host '║  3) 直连检测         (看是 direct 还是走 DERP 中继)      ║'
Write-Host '║  4) 卸载                                                 ║'
Write-Host '║  q) 退出                                                 ║'
Write-Host '╚══════════════════════════════════════════════════════════╝'
Write-Host ''

$choice = Read-Host '请选择 [1/2/3/4/q]'
switch ($choice) {
    '1' { Setup-Windows 'server' }
    '2' { Setup-Windows 'client' }
    '3' { Check-Direct }
    '4' { Uninstall-Windows }
    { $_ -in 'q', 'Q' } { exit 0 }
    default { Die "无效选择: $choice" }
}
