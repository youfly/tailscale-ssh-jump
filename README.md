# Tailscale SSH 跳板机完整方案（只能 SSH，不能碰其他任何服务）

## 目标与判定标准

跳板机只做一件事：让授权客户端经它 SSH 到清单里列出的目标机 SSH 端口。
以下全部不允许，验证时逐条测：

- 没列出的机器（哪怕也是 SSH 端口）
- 列出机器的非 SSH 端口
- 跳板机本机服务（含回环 127.0.0.1）
- 局域网、宿主机、其他容器、公网的任何服务（包括拿它当 SOCKS/端口转发代理）
- 在跳板机上拿到 shell 手动操作
- 拿它当 exit node、子网路由器或通用代理

## 总体结构

一个专用 Docker 容器，里面只有 tailscaled + sshd，没有其他服务。
不用 Tailscale 自带 SSH（`--ssh=false`），用 OpenSSH 的 PermitOpen 精确控制转发目标。
四道门，任意一层配错另外几层还兜着：

1. **Tailscale policy**：谁能进来、跳板机在 tailnet 内能主动连谁
2. **sshd 限制**：进来之后只能转发到列出的目标 IP:SSH端口，无 shell
3. **容器 nftables**：入站只放行 tailnet 的 22，出站按 jump 用户锁死
4. **容器权限**：不 privileged、不用 host 网络、不发布端口、不挂 docker.sock

## 第一道门：Tailscale policy

合并进现有 policy file（仓库根目录 `policy-snippet.hujson`），不要整份替换。
**必须删掉默认 allow-all**（acls 里 `* -> *:*` 或 grants 里 `* -> *`），
以及任何能覆盖 `tag:jump` 的宽规则，否则限制不起作用。
现有需要的访问（例如 muse -> rn）逐条写成明确 grant 保留。

```hujson
"tagOwners": {
  "tag:jump": ["autogroup:admin"],
  "tag:ssh-target": ["autogroup:admin"],
},
"grants": [
  // 只有管理员自己的设备能碰跳板机 22 端口。
  // 想再收窄（例如不让 muse 碰），src 换成具体设备 IP/hosts 别名。
  { "src": ["autogroup:admin"], "dst": ["tag:jump"], "ip": ["tcp:22"] },
  // 跳板机在 tailnet 内只能主动连目标机 SSH 端口。
  // 目标不在 tailnet（局域网机器）时这条可不写，那侧靠 PermitOpen+nft。
  // 目标 SSH 非 22 端口时改成实际端口，如 tcp:65422。
  { "src": ["tag:jump"], "dst": ["tag:ssh-target"], "ip": ["tcp:22"] },
],
"tests": [
  {
    "src": "tag:jump",
    "accept": ["tag:ssh-target:22"],
    "deny": ["tag:ssh-target:443", "tag:jump:443"],
  },
],
```

原理：服务器把 policy 编译成每台机器的包过滤规则下发，执行在各机器本地的
tailscaled 里；完全不允许的节点连公钥和地址都不下发，隧道都建不起来。

## 第二道门：sshd 限制（entrypoint 按 targets.txt 自动生成）

- 专用 `jump` 用户：nologin、无密码、只能公钥，`AllowUsers jump`。
- `AllowTcpForwarding local` + `PermitOpen 目标IP:SSH端口`（逐个列）：
  ProxyJump 能用，`-D` SOCKS、`-L` 转发到其他地址端口全部被拒。
- `PermitListen none` 禁远程转发 `-R`；关 TTY、agent 转发、X11、
  tunnel、stream-local 转发；`ForceCommand /sbin/nologin`。
- authorized_keys 再叠 `restrict,port-forwarding,permitopen="目标:端口"`，
  与 sshd 配置互相独立。
- 跳板钥匙只给网络通道，不带目标机登录权限；登目标机还要目标机自己的钥匙。

## 第三道门：容器 nftables（entrypoint 按 targets.txt 自动生成）

独立表 `inet ssh_jump`，只在容器自己的网络命名空间里：

- 入站 policy drop：只放行已建立连接、lo、tailscale0 的 tcp:22、
  eth0 的 udp:41641（tailscaled 的 WireGuard 直连端口）。
  宿主机、局域网、其他容器都摸不到 sshd，tailnet 里也只能碰 22。
- 出站：`jump` 用户只放行到列出的目标 IP:SSH端口，回环直接 drop，其余全 drop。
  tailscaled/sshd 主进程是 root，不受 skuid 限制，控制面和 DERP 出站正常。

## 第四道门：容器权限（compose.yaml）

- 内核 TUN 模式：`cap_add: [NET_ADMIN]` + `/dev/net/tun`。
  不能用官方镜像默认的 userspace 模式（普通进程出站要走 SOCKS 代理，转发会断）。
- `cap_drop: [NET_RAW]`：它在 Docker 默认能力集里自带，必须明确丢掉；
  代价至多容器里 ping 不可用，SSH 的普通 TCP 转发不受影响。
  若 tailscaled 日志明确报缺 NET_RAW 再加回。
- 不 `privileged`、不 `network_mode: host`、不写 `ports`、不挂 docker.sock。
- 专用 docker 网络 `jump-net`，不让其他容器和它同网段。
- capability 只给容器 root 进程；sshd 会话降权到 jump 用户后 capability 清除，
  跳板使用者改不了防火墙。NET_ADMIN 作用域只限容器 netns，碰不到宿主机防火墙。
- 两个 volume 持久化：tailscale 状态（丢了变新节点）、sshd 主机钥匙（丢了报 host key 变化）。
- auth key（后台生成时勾 `tag:jump`）和跳板公钥用 compose secrets 挂入，
  不进镜像、不写环境变量明文。

## 落地步骤

1. Tailscale 后台 Access controls 合并 policy，删默认 allow-all，保存时 tests 应通过。
2. 后台生成 auth key，勾 `tag:jump`，写入 `ts_authkey.txt`（已在 .gitignore，别提交）。
3. 客户端生成跳板专用钥匙：`ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_jump`，
   公钥拷为 `jump.pub`。
4. 写 `targets.txt`（参考 `targets.example.txt`），一行一个目标 IP[:SSH端口]（不写端口默认 22），
   `#` 注释、空行忽略；公网、局域网、tailnet 地址都可以，只接受 IP 不接受域名，
   回环和本机地址会被 entrypoint 拒绝。改目标改这个文件重建容器即可，
   不用动 compose。不想用文件也可以删 compose 里 secrets 的 targets，
   改用环境变量 `TARGETS: "192.168.1.10:22 100.98.13.20:65422"`，文件优先。
5. 目标机在 tailnet 里的，打上 `tag:ssh-target`。
6. `docker compose up -d`（镜像由 GitHub Actions 构建推到 GHCR；本地构建把 compose 里 image 换成 build），看 `docker compose logs` 确认 tailscaled
   以 hostname `ssh-jump` 上线、sshd 起来。后台关掉 ssh-jump 节点的 key expiry。
7. 客户端 `~/.ssh/config`：

   ```
   Host jump
       HostName ssh-jump
       User jump
       IdentityFile ~/.ssh/id_ed25519_jump
       IdentitiesOnly yes
       ForwardAgent no

   Host target1
       HostName 192.168.1.10
       User <目标机用户>
       ProxyJump jump
       ForwardAgent no
   ```

## 验证（全过才算隔离成立）

正向：

- `ssh target1` 能通，目标机上看到来源是跳板机。

负向（都应失败）：

- `ssh jump` 无 shell，直接断开。
- `ssh -W 192.168.1.10:443 jump` 被拒（administratively prohibited）。
- `ssh -W 127.0.0.1:22 jump` 被拒。
- `ssh -W <没列出的机器IP>:22 jump` 被拒。
- `ssh -D 1080 jump` 后经 SOCKS 连任何地址都失败。
- tailnet 里连 jump 的非 22 端口超时；局域网/宿主机连容器 IP 的 22 超时。
- 跳板机连不了 tailnet 其他机器的非 SSH 端口，也选不了它当 exit node。

## 边界与残余风险（说清楚，不假装不存在）

- 管理员维护入口（docker exec、宿主机 root）不受限制，别把宿主机权限给别人。
- 容器 root 被攻陷（tailscaled/sshd 漏洞）时，NET_ADMIN 能删容器内 nft 规则、
  改路由，进而连容器网络够得着的服务。这是单容器方案的上限；
  要再强一档就拆双容器（tailscale 独占 NET_ADMIN 写 nft，sshd 共享 netns
  但不给 NET_ADMIN），或用独立 VM/LXC。
- 登上目标机之后再往外 SSH 是目标机账号的权限，跳板管不到第二跳；
  目标机自己的 sshd 转发策略要单独收紧。
- Tailscale 控制面是信任根：它能改 policy、下发钥匙。私钥不出本机，
  数据面是端到端 WireGuard，DERP 只能转发密文。

## 裸机/VM 版

不用 Docker 时跑 `setup-jump.sh`（root，`--pubkey-file` + 逐个 `--target`），
限制逻辑与容器版一致，policy 不变。管理员维护账号单独留，公网 SSH 关掉。

镜像由 GitHub Actions 多架构构建（amd64/arm64）推到 ghcr.io/youfly/tailscale-ssh-jump。
运行时隔离尚未真机实测，第一次起若报错，看 logs 对号处理。
