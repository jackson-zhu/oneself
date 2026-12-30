# Tailscale 组网脚本 (Mac + Windows)

替代原来 `wg-setup.sh` 的香港 VPS 中转方案:两台机器装 Tailscale 自动组网,
优先 UDP 直连,打洞失败才走官方 DERP 中继。不需要 VPS。
远控还是原生方案:Mac 用屏幕共享 (VNC),Windows 用远程桌面 (RDP)。

## 文件

| 文件 | 平台 | 说明 |
|---|---|---|
| `ts-setup.sh` | macOS | Homebrew formula 版 tailscaled,无 GUI、无菜单栏/Dock 图标 |
| `ts-setup.ps1` | Windows 10/11 | 官方 MSI 静默安装,被控端无人值守模式 |

两个脚本菜单一样:1 被控端 / 2 控制端 / 3 直连检测 / 4 卸载 / q 退出。

## macOS 用法

```bash
curl -fsSLO https://raw.githubusercontent.com/<你的仓库>/ts-setup.sh
sudo /bin/bash ts-setup.sh
```

- 必须用 `/bin/bash` 跑,不能用 zsh/sh(脚本用了 `read -p` 等 bash 语法,
  新版 macOS 默认 shell 是 zsh,直接跑会报错)。
- 前置:装好 Homebrew;机器上不能有 GUI 版 `/Applications/Tailscale.app`
  (两个守护进程会抢 socket,脚本会检测并拒绝)。
- 被控端开机自启(LaunchDaemon),不用登录桌面就能连。

## Windows 用法

管理员 PowerShell(脚本会自动提权,普通 PowerShell 跑也行):

```powershell
powershell -ExecutionPolicy Bypass -File .\ts-setup.ps1
```

- 自动按 CPU 架构下载官方 MSI 静默安装
  (`TS_NOLAUNCH=1` 不弹 GUI,`TS_WINUI=0` 不要新版窗口界面)。
- 被控端开无人值守模式:注销、重启未登录也能连。
- Windows 官方客户端限制:登录后系统托盘仍有 Tailscale 图标,
  可在 任务栏设置 → 其他系统托盘图标 里关掉它的显示。

## 登录(两端一样)

脚本会问登录方式,二选一:

1. 直接回车:终端给出一个 `https://login.tailscale.com/a/...` 链接,
   复制到浏览器打开,用 Google/Microsoft/GitHub/Apple 账号登录授权。
   两台机器必须登**同一个账号**。
2. 粘贴 auth key:Tailscale 后台 Settings → Keys 生成,免浏览器。

## 入网后必做(被控端,一次性)

1. Mac:系统设置 → 通用 → 共享 → 开启「屏幕共享」或「远程管理」(二选一)。
   Windows:设置 → 系统 → 远程桌面 → 开启(需专业版)。
2. Tailscale 后台 Machines 页 → 被控端菜单 → **Disable Key Expiry**
   (不关的话设备密钥 180 天过期,到时连不上)。

## 日常连接

```bash
# 控制端 Mac 连被控端 Mac (IP 固定, 记一次即可)
open vnc://<被控端的 100.x.x.x>
# 或用 MagicDNS 全名 (入网完成时脚本会打印)
open vnc://mac-server.<tailnet>.ts.net

# 控制端 Windows 连被控端 Windows
mstsc /v:<被控端的 100.x.x.x>
```

注意 Mac formula 版的 MagicDNS 限制:它不配置系统 DNS,后台开了
MagicDNS,这台 Mac 上短名字 `open vnc://mac-server` 也解析不了
(Windows 客户端没这问题)。脚本入网后会写一个 scoped resolver
`/etc/resolver/ts.net`,只让 `*.ts.net` 走 Tailscale 内置解析器
100.100.100.100,其他域名不受影响——不要把整机 DNS 改成
100.100.100.100,守护进程一挂全机断 DNS。卸载菜单 4 会一并删掉
这个 resolver 文件(内容被改过则保留)。

## 能不能退 VPS:看直连检测

两台都入网后,任一台跑脚本选 3,或直接:

```bash
sudo tailscale ping <对端名字或 100.x.x.x>   # Mac
tailscale ping <对端名字或 100.x.x.x>        # Windows
```

- `pong ... via <公网IP>:41641` = **直连**,流量不绕任何服务器,
  延迟和带宽都比香港 VPS 中转好,可以退 VPS。
- `pong ... via DERP(hkg)` = 走官方香港中继,共享中继 + TCP 封装,
  体验不如原来的 CN2 GIA。改善办法:一端开 IPv6、路由器开 UPnP、
  或给被控端做 UDP 41641 端口转发,再测。
- 看 NAT 类型:`tailscale netcheck`。

建议和原 WireGuard 并存实测一周(网段不冲突:WG 用 10.0.0.0/24,
Tailscale 用 100.64.0.0/10),确认直连稳定再退 VPS。

## 注意

- 合盖休眠、假显示器、FileVault 等无人值守的坑和原来一样,
  Tailscale 只换网络层,不解决这些。
- 免费 Personal 版条款是非商业用途;商业使用要么付费
  ($8/用户/月),要么自建 Headscale 协调服务器(客户端不变,
  `tailscale up --login-server https://你的服务器`)。
- 卸载走脚本菜单 4;Tailscale 后台 Machines 页的设备记录需手动删。

## 汉化说明

Tailscale 官方没有汉化:CLI、Mac/Windows GUI、管理后台都只有英文,
也没有语言设置可切。两个脚本的菜单和提示是中文,并把 `tailscale up /
status / ping` 的常见英文输出在脚本层转译成中文
(direct→直连、relay→中继、offline→离线、pong→收到回应等);
`netcheck` 等长诊断输出和报错原文仍是英文,方便拿原文排查。
Windows 托盘菜单本身仍是英文,脚本改不了它。
