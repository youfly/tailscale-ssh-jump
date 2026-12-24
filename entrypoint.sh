#!/bin/sh
# 容器内入口：生成 jump 限制配置 -> 上 nft -> 起 tailscaled -> 起 sshd。
# 目标清单二选一（文件优先）：
#   TARGETS_FILE 目标文件，默认 /run/secrets/targets，一行一个 IP[:SSH端口]（不写端口默认 22），
#                # 开头是注释，空行忽略，也可空格/逗号分隔
#   TARGETS      环境变量，空格分隔的目标列表，如 "192.168.1.10:22 100.98.13.20:65422"
#   TS_AUTHKEY_FILE  带 tag:jump 的 auth key 文件，默认 /run/secrets/ts_authkey
#   JUMP_PUBKEY_FILE 跳板专用公钥文件，默认 /run/secrets/jump_pubkey
set -eu

TARGETS_FILE="${TARGETS_FILE:-/run/secrets/targets}"
if [ -f "$TARGETS_FILE" ]; then
  TARGETS="$(sed 's/#.*//' "$TARGETS_FILE" | tr ',' ' ')"
else
  TARGETS="${TARGETS:-}"
fi
# 折叠空白后不能为空
set -- $TARGETS
[ "$#" -gt 0 ] || { echo "没有目标：给 TARGETS_FILE 文件或 TARGETS 环境变量" >&2; exit 1; }
TARGETS="$*"
TS_AUTHKEY_FILE="${TS_AUTHKEY_FILE:-/run/secrets/ts_authkey}"
JUMP_PUBKEY_FILE="${JUMP_PUBKEY_FILE:-/run/secrets/jump_pubkey}"
[ -f "$TS_AUTHKEY_FILE" ] || { echo "找不到 auth key 文件: $TS_AUTHKEY_FILE" >&2; exit 1; }
[ -f "$JUMP_PUBKEY_FILE" ] || { echo "找不到公钥文件: $JUMP_PUBKEY_FILE" >&2; exit 1; }

PERMITOPEN=""
KEY_OPTS="restrict,port-forwarding"
NFT_RULES=""
for t in $TARGETS; do
  # 只写 IP 时端口默认 22；IPv6 要写 [地址] 或 [地址]:端口
  case "$t" in
    \[*\]:*) ip="${t#\[}"; ip="${ip%%\]*}"; port="${t##*:}" ;;
    \[*\])   ip="${t#\[}"; ip="${ip%\]}"; port=22 ;;
    *:*:*)    echo "IPv6 目标要写 [地址]:端口: $t" >&2; exit 1 ;;
    *:*)      ip="${t%:*}"; port="${t##*:}" ;;
    *)        ip="$t"; port=22 ;;
  esac
  case "$port" in ''|*[!0-9]*) echo "目标端口不对: $t" >&2; exit 1 ;; esac
  case "$ip" in
    127.*|::1|0.0.0.0) echo "目标不能是本机回环: $t" >&2; exit 1 ;;
  esac
  if [ "${ip#*:}" != "$ip" ]; then
    PERMITOPEN="$PERMITOPEN [$ip]:$port"
    KEY_OPTS="$KEY_OPTS,permitopen=\"[$ip]:$port\""
    NFT_RULES="$NFT_RULES        meta skuid \"jump\" ip6 daddr $ip tcp dport $port accept
"
  else
    PERMITOPEN="$PERMITOPEN $ip:$port"
    KEY_OPTS="$KEY_OPTS,permitopen=\"$ip:$port\""
    NFT_RULES="$NFT_RULES        meta skuid \"jump\" ip daddr $ip tcp dport $port accept
"
  fi
done
PERMITOPEN="${PERMITOPEN# }"

# authorized_keys：一行一把公钥，每把都叠 restrict + 只许转发到列出的目标；
# # 开头是注释，空行忽略
: > /home/jump/.ssh/authorized_keys
KEY_COUNT=0
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in ''|'#'*) continue ;; esac
  printf '%s %s\n' "$KEY_OPTS" "$line" >> /home/jump/.ssh/authorized_keys
  KEY_COUNT=$((KEY_COUNT+1))
done < "$JUMP_PUBKEY_FILE"
[ "$KEY_COUNT" -gt 0 ] || { echo "公钥文件是空的" >&2; exit 1; }
chown jump:jump /home/jump/.ssh/authorized_keys
chmod 600 /home/jump/.ssh/authorized_keys

# sshd 主机钥匙持久化在 volume 里，容器重建不换钥匙
if [ ! -f /var/lib/ssh-jump/ssh_host_ed25519_key ]; then
  ssh-keygen -t ed25519 -N '' -f /var/lib/ssh-jump/ssh_host_ed25519_key
fi
chmod 600 /var/lib/ssh-jump/ssh_host_ed25519_key

cat > /etc/ssh/sshd_config <<EOF
Port 22
HostKey /var/lib/ssh-jump/ssh_host_ed25519_key
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers jump
AuthenticationMethods publickey
AllowTcpForwarding local
PermitOpen $PERMITOPEN
PermitListen none
AllowStreamLocalForwarding no
AllowAgentForwarding no
X11Forwarding no
PermitTunnel no
PermitTTY no
ForceCommand /sbin/nologin
EOF
/usr/sbin/sshd -t

# nft：tailnet 进来只放行 22；eth0 只放行 tailscaled 的 WireGuard UDP；
# jump 用户往外只放行到列出的目标，回环直接 drop。
# tailscaled/sshd 主进程是 root，不受 skuid jump 限制，控制面出站正常。
cat > /etc/ssh-jump.nft <<EOF
table inet ssh_jump {
    chain input {
        type filter hook input priority -10; policy drop;
        ct state established,related accept
        iifname "lo" accept
        iifname "tailscale0" tcp dport 22 accept
        iifname "eth0" udp dport 41641 accept
    }
    chain output {
        type filter hook output priority -10; policy accept;
        ct state established,related accept
        meta skuid "jump" ip daddr 127.0.0.0/8 drop
        meta skuid "jump" ip6 daddr ::1 drop
$NFT_RULES        meta skuid "jump" drop
    }
}
EOF
nft -c -f /etc/ssh-jump.nft
nft -f /etc/ssh-jump.nft

# 内核 TUN 模式（不是 userspace）：sshd 的出站转发要走真实路由，
# userspace 模式下普通进程出站必须走 SOCKS 代理，跳板转发会断。
tailscaled \
  --state=/var/lib/tailscale/tailscaled.state \
  --statedir=/var/lib/tailscale \
  --socket=/var/run/tailscale/tailscaled.sock \
  --port=41641 &
TAILSCALED_PID=$!

i=0
while [ ! -S /var/run/tailscale/tailscaled.sock ]; do
  i=$((i+1)); [ "$i" -gt 50 ] && { echo "tailscaled 没起来" >&2; exit 1; }
  sleep 0.2
done

tailscale --socket=/var/run/tailscale/tailscaled.sock up \
  --auth-key="file:$TS_AUTHKEY_FILE" \
  --hostname=ssh-jump \
  --advertise-tags=tag:jump \
  --ssh=false \
  --advertise-exit-node=false \
  --accept-routes=false \
  --accept-dns=false

/usr/sbin/sshd -D -e &
SSHD_PID=$!

trap 'kill $SSHD_PID $TAILSCALED_PID 2>/dev/null || true' TERM INT
# 任一进程退出就让容器退出，靠 restart 策略拉起，不带病运行
while kill -0 "$TAILSCALED_PID" 2>/dev/null && kill -0 "$SSHD_PID" 2>/dev/null; do
  sleep 2
done
echo "tailscaled 或 sshd 已退出，容器退出" >&2
exit 1
