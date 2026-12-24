#!/usr/bin/env bash
# 在跳板机上以 root 运行。只做三件事：
#   1. 建一个无 shell 的 jump 用户，公钥带 restrict + permitopen 限制
#   2. 给 sshd 加 Match User 块：只能转发到列出的 目标IP:SSH端口
#   3. 加一张独立 nftables 表兜底：tailnet 进来只放行 SSH 端口，
#      jump 用户往外只能连列出的目标，连本机回环/本机地址都拒绝
# 不动管理员账号、不动现有防火墙表、不碰 tailscaled 的出站流量。
#
# 用法：
#   ./setup-jump.sh --pubkey-file ./jump.pub --target 192.168.1.10:22 --target 100.98.13.20:65422
#   ./setup-jump.sh --dry-run --outdir /tmp/jump-out --pubkey-file ./jump.pub --target 192.168.1.10:22
set -euo pipefail

JUMP_USER="jump"
SSH_PORT="22"
PUBKEY_FILE=""
DRY_RUN=0
OUTDIR=""
TARGETS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --user) JUMP_USER="$2"; shift 2 ;;
    --ssh-port) SSH_PORT="$2"; shift 2 ;;
    --pubkey-file) PUBKEY_FILE="$2"; shift 2 ;;
    --target) TARGETS+=("$2"); shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --outdir) OUTDIR="$2"; shift 2 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

[ "${#TARGETS[@]}" -ge 1 ] || { echo "至少给一个 --target 目标IP:SSH端口" >&2; exit 2; }
[ -n "$PUBKEY_FILE" ] && [ -f "$PUBKEY_FILE" ] || { echo "需要 --pubkey-file 指向跳板专用公钥文件" >&2; exit 2; }

# 校验目标：只接受 IP[:端口]（不写端口默认 22），不接受域名（PermitOpen 按客户端报的字符串匹配，
# 域名/IP 混用容易对不上；IP 最确定）。拒绝回环和本机地址。
LOCAL_IPS="$(hostname -I 2>/dev/null || true)"
PERMITOPEN=""
KEY_OPTS="restrict,port-forwarding"
NFT_V4=""
NFT_V6=""
for t in "${TARGETS[@]}"; do
  # 只写 IP 时端口默认 22；IPv6 要写 [地址] 或 [地址]:端口
  case "$t" in
    \[*\]:*) ip="${t#\[}"; ip="${ip%%\]*}"; port="${t##*:}" ;;
    \[*\])   ip="${t#\[}"; ip="${ip%\]}"; port=22 ;;
    *:*:*)    echo "IPv6 目标要写 [地址]:端口: $t" >&2; exit 2 ;;
    *:*)      ip="${t%:*}"; port="${t##*:}" ;;
    *)        ip="$t"; port=22 ;;
  esac
  case "$port" in ''|*[!0-9]*) echo "目标端口不对: $t" >&2; exit 2 ;; esac
  case "$ip" in
    127.*|::1|0.0.0.0) echo "目标不能是本机回环: $t" >&2; exit 2 ;;
  esac
  for lip in $LOCAL_IPS; do
    [ "$ip" = "$lip" ] && { echo "目标不能是跳板机自己的地址: $t" >&2; exit 2; }
  done
  if [[ "$ip" == *:* ]]; then
    PERMITOPEN="$PERMITOPEN [$ip]:$port"
    KEY_OPTS="$KEY_OPTS,permitopen=\"[$ip]:$port\""
    NFT_V6="$NFT_V6 ip6 daddr $ip tcp dport $port accept"$'\n'
  else
    PERMITOPEN="$PERMITOPEN $ip:$port"
    KEY_OPTS="$KEY_OPTS,permitopen=\"$ip:$port\""
    NFT_V4="$NFT_V4 ip daddr $ip tcp dport $port accept"$'\n'
  fi
done
PERMITOPEN="${PERMITOPEN# }"

PUBKEY="$(grep -v '^#' "$PUBKEY_FILE" | grep -v '^$' | head -n1)"
[ -n "$PUBKEY" ] || { echo "公钥文件是空的: $PUBKEY_FILE" >&2; exit 2; }
AUTHORIZED_KEY="$KEY_OPTS $PUBKEY"

SSHD_BLOCK="# >>> ssh-jump begin >>>
Match User $JUMP_USER
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AllowTcpForwarding local
    PermitOpen $PERMITOPEN
    PermitListen none
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
    ForceCommand /usr/sbin/nologin
# <<< ssh-jump end <<<"

NFT_FILE="table inet ssh_jump {
    chain input {
        type filter hook input priority -10; policy accept;
        ct state established,related accept
        iifname \"tailscale0\" tcp dport $SSH_PORT accept
        iifname \"tailscale0\" drop
    }
    chain output {
        type filter hook output priority -10; policy accept;
        ct state established,related accept
        meta skuid \"$JUMP_USER\" ip daddr 127.0.0.0/8 drop
        meta skuid \"$JUMP_USER\" ip6 daddr ::1 drop
$(printf '%s' "$NFT_V4" | sed "s/^ /        meta skuid \"$JUMP_USER\" /")
$(printf '%s' "$NFT_V6" | sed "s/^ /        meta skuid \"$JUMP_USER\" /")
        meta skuid \"$JUMP_USER\" drop
    }
}
"

if [ "$DRY_RUN" = 1 ]; then
  [ -n "$OUTDIR" ] || { echo "--dry-run 需要 --outdir" >&2; exit 2; }
  mkdir -p "$OUTDIR"
  printf '%s\n' "$AUTHORIZED_KEY" > "$OUTDIR/authorized_keys"
  printf '%s\n' "$SSHD_BLOCK" > "$OUTDIR/sshd-jump-block.conf"
  printf '%s' "$NFT_FILE" > "$OUTDIR/ssh-jump.nft"
  echo "dry-run 已写到 $OUTDIR"
  exit 0
fi

[ "$(id -u)" = 0 ] || { echo "要以 root 运行" >&2; exit 2; }
command -v sshd >/dev/null || [ -x /usr/sbin/sshd ] || { echo "没装 openssh-server" >&2; exit 2; }
command -v nft >/dev/null || { echo "没装 nftables" >&2; exit 2; }
[ -x /usr/sbin/nologin ] || { echo "找不到 /usr/sbin/nologin" >&2; exit 2; }

# 1. jump 用户：无 shell、无密码
if ! id "$JUMP_USER" >/dev/null 2>&1; then
  useradd -m -s /usr/sbin/nologin "$JUMP_USER"
fi
# 密码字段 *（无密码不锁定）：-L 锁定在 sshd 无 PAM 时会连公钥一起拒
usermod -s /usr/sbin/nologin -p '*' "$JUMP_USER"
install -d -m 700 -o "$JUMP_USER" -g "$JUMP_USER" "/home/$JUMP_USER/.ssh"
printf '%s\n' "$AUTHORIZED_KEY" > "/home/$JUMP_USER/.ssh/authorized_keys"
chown "$JUMP_USER:$JUMP_USER" "/home/$JUMP_USER/.ssh/authorized_keys"
chmod 600 "/home/$JUMP_USER/.ssh/authorized_keys"

# 2. sshd Match 块追加到主配置末尾（放 drop-in 里 Match 会吞掉后面的全局配置）
cp -a /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.$(date +%Y%m%d%H%M%S)"
awk '/^# >>> ssh-jump begin >>>/{skip=1} !skip{print} /^# <<< ssh-jump end <<</{skip=0}' \
  /etc/ssh/sshd_config > /etc/ssh/sshd_config.tmp
printf '\n%s\n' "$SSHD_BLOCK" >> /etc/ssh/sshd_config.tmp
mv /etc/ssh/sshd_config.tmp /etc/ssh/sshd_config
if ! /usr/sbin/sshd -t; then
  echo "sshd 配置校验失败，已保留备份，未 reload" >&2
  exit 1
fi
systemctl reload ssh 2>/dev/null || systemctl reload sshd

# 3. nftables 兜底表 + 开机自启
install -d -m 755 /etc/ssh-jump
printf '%s' "$NFT_FILE" > /etc/ssh-jump/ssh-jump.nft
nft -c -f /etc/ssh-jump/ssh-jump.nft
nft delete table inet ssh_jump 2>/dev/null || true
nft -f /etc/ssh-jump/ssh-jump.nft
cat > /etc/systemd/system/ssh-jump-nft.service <<'UNIT'
[Unit]
Description=SSH jump host nftables restrictions
After=network-pre.target
Before=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/ssh-jump/ssh-jump.nft
ExecStop=/usr/sbin/nft delete table inet ssh_jump

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable ssh-jump-nft.service >/dev/null

echo "完成。当前监听的服务（跳板机上不该有 SSH/tailscaled 以外的监听）："
ss -tulnp 2>/dev/null | grep LISTEN || true
echo
echo "下一步把这台机加入 tailnet（先在 policy 里写好 tag:jump）："
echo "  tailscale up --hostname=ssh-jump --advertise-tags=tag:jump --ssh=false --advertise-exit-node=false --accept-routes=false --accept-dns=false"
