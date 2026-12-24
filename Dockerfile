# 官方镜像做底，钉死版本不跟 stable 漂移；升级时改这里重新 build
FROM tailscale/tailscale:v1.106.6

RUN apk add --no-cache openssh-server nftables \
 && adduser -D -s /sbin/nologin jump \
 && passwd -l jump \
 && mkdir -p /home/jump/.ssh /var/lib/ssh-jump /var/run/tailscale \
 && chown jump:jump /home/jump/.ssh \
 && chmod 700 /home/jump/.ssh

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
