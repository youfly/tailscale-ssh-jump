# 官方镜像做底，钉死版本不跟 stable 漂移；升级时改这里重新 build
FROM tailscale/tailscale:v1.106.6

# jump 密码字段改 *（无密码但不锁定）：adduser -D 默认是 ! 锁定，
# sshd 无 PAM 时会连公钥认证一起拒绝。PasswordAuthentication 已关，* 不带来密码入口。
RUN apk add --no-cache openssh-server nftables \
 && adduser -D -s /sbin/nologin jump \
 && sed -i 's/^jump:[^:]*:/jump:*:/' /etc/shadow \
 && mkdir -p /home/jump/.ssh /var/lib/ssh-jump /var/run/tailscale \
 && chown jump:jump /home/jump/.ssh \
 && chmod 700 /home/jump/.ssh

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
