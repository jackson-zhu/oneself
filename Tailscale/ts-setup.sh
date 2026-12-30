#!/bin/bash
#
# Tailscale 组网一键脚本 (macOS, 无 GUI 版)
#
# 拓扑:
#   被控端 Mac  ──┐
#                 ├── Tailscale 自动组网 (优先直连, 失败走 DERP 中继)
#   控制端 Mac  ──┘   不需要 VPS, 远控用 macOS 原生屏幕共享 (VNC)
#
# 用法: 两台 Mac 都跑 `sudo /bin/bash ts-setup.sh`, 按菜单分别选 1/2。
#       注意必须用 bash 跑, 不能用 zsh/sh (脚本用了 read -p 等 bash 语法)。
#       装的是 Homebrew formula 版 tailscaled: 无菜单栏图标、无 Dock 图标、
#       应用程序里没有 Tailscale.app, 开机自启 (LaunchDaemon), 无人值守可用。

set -euo pipefail

# macOS 上把 Homebrew 路径塞进 PATH, 方便以 root 身份调用 tailscale
for p in /opt/homebrew/bin /usr/local/bin; do
  [[ -d "$p" ]] && export PATH="$p:$PATH"
done

# ==================== 工具函数 ====================

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# Tailscale 官方没有汉化 (CLI 和 GUI 都只有英文, 无语言设置),
# 脚本层把常见输出转译成中文; netcheck 等长输出仍是英文原文。
zh() {
  # 用系统自带 BSD sed: -l 行缓冲, [[:<:]] 是它的词边界写法
  /usr/bin/sed -l \
    -e 's/To authenticate, visit:/请打开下面链接完成授权:/' \
    -e 's/^Logged out\./未登录。/' \
    -e 's/offline, last seen/离线, 上次在线/g' \
    -e 's/[[:<:]]offline[[:>:]]/离线/g' \
    -e 's/[[:<:]]idle[[:>:]]/空闲/g' \
    -e 's/[[:<:]]active[[:>:]]/活跃/g' \
    -e 's/relay "/中继 "/g' \
    -e 's/[[:<:]]direct[[:>:]]/直连/g' \
    -e 's/[[:<:]]tx[[:>:]]/已发送/g' \
    -e 's/[[:<:]]rx[[:>:]]/已接收/g' \
    -e 's/^pong from /收到回应: /' \
    -e 's/ via DERP/ 经中继 DERP/g' \
    -e 's/ via / 经 /g' \
    -e 's/ in \([0-9][0-9]*\)ms/ 耗时 \1ms/g'
}

require_mac_root() {
  [[ "$(uname -s)" == "Darwin" ]] || die "此脚本只能在 macOS 上运行 (Windows 请用 ts-setup.ps1)"
  [[ $EUID -eq 0 ]] || die "此操作需要 root 权限, 请用 sudo /bin/bash $0 重跑"
  [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]] || \
    die "请以普通用户 sudo /bin/bash $0 运行, 不要直接用 root 登录"
}

# Homebrew 前缀 (Apple Silicon vs Intel 自动识别), 没有则引导手动装
brew_prefix() {
  if [[ -x /opt/homebrew/bin/brew ]]; then
    echo "/opt/homebrew"
  elif [[ -x /usr/local/bin/brew ]]; then
    echo "/usr/local"
  else
    cat >&2 <<EOF

  未检测到 Homebrew。请退出本脚本, 以普通用户身份手动运行:

    /bin/bash -c "\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

  装完之后再重新执行: sudo /bin/bash $0

EOF
    return 1
  fi
}

# ==================== 安装 + 启动守护进程 ====================

# 成功后全局变量: BREW_PREFIX, TS (tailscale 命令绝对路径)
ensure_tailscale() {
  # GUI 版和 formula 版的守护进程会抢 socket, 不能共存
  if [[ -d /Applications/Tailscale.app ]]; then
    die "检测到 GUI 版 /Applications/Tailscale.app, 与无 GUI 版冲突。请先退出并删除它 (含系统设置里的网络扩展), 再跑本脚本"
  fi

  BREW_PREFIX=$(brew_prefix) || die "请先手动安装 Homebrew, 再重新运行本脚本"
  TS="$BREW_PREFIX/bin/tailscale"

  if [[ -x "$TS" ]]; then
    log "tailscale (formula 版) 已安装"
  else
    log "以用户 $SUDO_USER 身份 brew install --formula tailscale ..."
    sudo -u "$SUDO_USER" -H "$BREW_PREFIX/bin/brew" install --formula tailscale
  fi

  if [[ -S /var/run/tailscaled.socket ]]; then
    log "tailscaled 守护进程已在运行"
  else
    log "启动 tailscaled 并设置开机自启 (LaunchDaemon) ..."
    "$BREW_PREFIX/bin/brew" services start tailscale
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      [[ -S /var/run/tailscaled.socket ]] && break
      sleep 1
    done
    [[ -S /var/run/tailscaled.socket ]] || \
      die "tailscaled 启动失败, 查日志: $BREW_PREFIX/var/log/tailscaled.log"
  fi
}

# ==================== MagicDNS 解析 ====================
#
# formula 版 tailscaled 不配置系统 DNS (官方 wiki 明说要自己设),
# 所以后台开了 MagicDNS, 这台 Mac 上 open vnc://mac-server 短名字
# 照样解析不了。解法不是把整机 DNS 改成 100.100.100.100 (守护进程
# 一挂全机断 DNS), 而是 scoped resolver: 只让 *.ts.net 走
# Tailscale 内置解析器, 其他域名完全不受影响。
# 代价: 只能用全名 mac-server.<tailnet>.ts.net, 短名字不行。

MAGICDNS_RESOLVER=/etc/resolver/ts.net

setup_magicdns_resolver() {
  if [[ -f "$MAGICDNS_RESOLVER" ]] && \
     grep -q '^nameserver 100\.100\.100\.100$' "$MAGICDNS_RESOLVER"; then
    log "MagicDNS scoped resolver 已存在 ($MAGICDNS_RESOLVER)"
    return 0
  fi
  if [[ -f "$MAGICDNS_RESOLVER" ]]; then
    warn "$MAGICDNS_RESOLVER 已存在且内容不同, 不覆盖; MagicDNS 全名可能解析不了, 用 100.x IP 连接不受影响"
    return 0
  fi
  mkdir -p /etc/resolver
  printf 'nameserver 100.100.100.100\nsearch_order 1\ntimeout 5\n' \
    > "$MAGICDNS_RESOLVER"
  dscacheutil -flushcache 2>/dev/null || true
  log "已写 MagicDNS scoped resolver: $MAGICDNS_RESOLVER (只影响 *.ts.net)"
}

# 本机 MagicDNS 全名, 拿不到后缀就返回空 (后台没开 MagicDNS 时)
magicdns_fqdn() {
  local host="$1" suffix
  suffix=$("$TS" status --json 2>/dev/null | \
    sed -n 's/.*"MagicDNSSuffix":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  if [[ -n "$suffix" ]]; then
    echo "$host.$suffix"
  fi
  return 0
}

# ==================== 入网登录 ====================

# 参数: $1=role (server|client)
do_up() {
  local role="$1" default_host host auth_key
  if [[ "$role" == "server" ]]; then
    default_host="mac-server"
  else
    default_host="mac-client"
  fi

  echo
  read -r -p "本机在 Tailscale 里的名字 [$default_host]: " host
  host="${host:-$default_host}"
  [[ "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] || \
    die "名字只能用字母、数字和连字符, 且不能以连字符开头: $host"

  echo
  echo "登录方式二选一:"
  echo "  - 直接回车: 浏览器授权 (终端会给出一个链接, 打开登录同一账号即可)"
  echo "  - 粘贴 auth key: 在 Tailscale 后台 Settings -> Keys 生成, 免浏览器"
  read -r -s -p "auth key (可留空): " auth_key
  echo

  if [[ -n "$auth_key" ]]; then
    [[ "$auth_key" == tskey-auth-* ]] || warn "auth key 格式看起来不对 (应以 tskey-auth- 开头), 仍尝试继续"
    log "用 auth key 入网 (名字: $host) ..."
    "$TS" up --hostname="$host" --auth-key="$auth_key" | zh
  else
    log "入网 (名字: $host), 下面出现的链接请复制到浏览器打开并登录 ..."
    "$TS" up --hostname="$host" | zh
  fi

  setup_magicdns_resolver

  local ip4 fqdn
  ip4=$("$TS" ip -4 | head -n 1)
  fqdn=$(magicdns_fqdn "$host")
  echo
  log "======= 入网完成 (角色: $role) ======="
  echo "  本机名字     : $host"
  echo "  本机 Tailscale IP: $ip4"
  if [[ -n "$fqdn" ]]; then
    echo "  本机 MagicDNS 全名: $fqdn"
  else
    warn "没拿到 MagicDNS 后缀 (后台 DNS 页确认 MagicDNS 已开); 连接用上面的 100.x IP 即可, IP 是固定的"
  fi
  echo
  "$TS" status | zh || true
  echo

  if [[ "$role" == "server" ]]; then
    cat <<EOF
  【被控端还要做两件一次性手工操作】
    1. 系统设置 -> 通用 -> 共享 -> 开启 "屏幕共享" 或 "远程管理" (二选一)
    2. Tailscale 后台 Machines 页 -> 本机菜单 -> Disable Key Expiry
       (不关的话设备密钥 180 天后过期, 到时就连不上了)

  控制端连本机:  open vnc://$ip4
EOF
    if [[ -n "$fqdn" ]]; then
      echo "             或 open vnc://$fqdn   (全名才行, 短名字 $host 在 Mac formula 版上解析不了)"
    fi
  else
    cat <<EOF
  【控制端日常使用】
    open vnc://<被控端的 100.x.x.x>     # 连被控端屏幕共享, IP 固定记一次即可
    open vnc://<被控端全名>             # 如 mac-server.<tailnet>.ts.net
    sudo $TS status                     # 看各设备在线/直连/中继状态
    注意: Mac formula 版上短名字 (open vnc://mac-server) 解析不了,
          这是它不配系统 DNS 的限制, 用 IP 或全名; Windows 客户端没这问题。

  两台都入网后, 跑本脚本选 3 测一下是直连还是走中继。
EOF
  fi
}

setup_mac() {
  require_mac_root
  ensure_tailscale
  do_up "$1"
}

# ==================== 直连检测 ====================

check_direct() {
  require_mac_root
  BREW_PREFIX=$(brew_prefix) || die "未检测到 Homebrew, 请先选 1 或 2 安装"
  TS="$BREW_PREFIX/bin/tailscale"
  [[ -x "$TS" ]] || die "tailscale 还没装, 请先选 1 或 2"

  "$TS" status | zh || true
  echo
  local peer
  read -r -p "输入对端的名字或 100.x.x.x IP: " peer
  [[ -n "$peer" ]] || die "对端不能为空"

  echo
  log "tailscale ping $peer (最多 10 次, 打通直连会提前停) ..."
  if ! "$TS" ping --c 10 "$peer" | zh; then
    warn "ping 没通: 对端可能不在线, 或还没入同一个账号的网络"
  fi
  cat <<EOF

  怎么看结果:
    pong ... via <公网IP>:41641   = 直连, 这就是你要的, 可以退 VPS
    pong ... via DERP(hkg) 等     = 走官方中继, 体验不如你原来的 CN2 GIA
                                    试试给一端开 IPv6 / 路由器 UPnP /
                                    给被控端做 UDP 41641 端口转发再测
  想看 NAT 类型和中继延迟: sudo $TS netcheck
EOF
}

# ==================== 卸载 ====================

uninstall_mac() {
  require_mac_root
  local ans
  read -r -p "确认卸载本机 Tailscale 并退出网络? [y/N] " ans
  [[ "$ans" =~ ^[yY]$ ]] || die "已取消"

  BREW_PREFIX=$(brew_prefix) || die "未检测到 Homebrew, 无可卸载"
  TS="$BREW_PREFIX/bin/tailscale"

  if [[ -x "$TS" ]]; then
    "$TS" logout 2>/dev/null || warn "logout 失败或本来就没登录, 继续卸载"
  fi
  "$BREW_PREFIX/bin/brew" services stop tailscale 2>/dev/null || true
  sudo -u "$SUDO_USER" -H "$BREW_PREFIX/bin/brew" uninstall --formula tailscale
  rm -rf /Library/Tailscale
  # scoped resolver 只在内容是我们写的那份时才删
  if [[ -f "$MAGICDNS_RESOLVER" ]] && \
     grep -q '^nameserver 100\.100\.100\.100$' "$MAGICDNS_RESOLVER"; then
    rm -f "$MAGICDNS_RESOLVER"
    log "已删除 MagicDNS scoped resolver ($MAGICDNS_RESOLVER)"
  fi
  log "已卸载。Tailscale 后台 Machines 页里这台设备的记录需手动删除"
}

# ==================== 主菜单 ====================

show_menu() {
  cat <<'EOF'

╔══════════════════════════════════════════════════════════╗
║            Tailscale 组网一键脚本 (macOS)                ║
║   被控 Mac ── Tailscale 直连/中继 ── 控制 Mac            ║
║   无 GUI、无菜单栏图标, 远控用原生屏幕共享               ║
╠══════════════════════════════════════════════════════════╣
║  1) 被控端安装配置   (开机自启, 无人值守)                ║
║  2) 控制端安装配置                                       ║
║  3) 直连检测         (看是 direct 还是走 DERP 中继)      ║
║  4) 卸载                                                 ║
║  q) 退出                                                 ║
╚══════════════════════════════════════════════════════════╝

EOF
  local choice
  read -r -p "请选择 [1/2/3/4/q]: " choice
  case "$choice" in
    1)   setup_mac "server" ;;
    2)   setup_mac "client" ;;
    3)   check_direct ;;
    4)   uninstall_mac ;;
    q|Q) exit 0 ;;
    *)   die "无效选择: $choice" ;;
  esac
}

show_menu
