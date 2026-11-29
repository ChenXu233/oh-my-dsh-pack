#!/bin/bash
# 服务器端部署脚本 —— 由 CNB 流水线通过「受限 SSH key」触发。
#
# 安装位置: ~/bin/dsh-deploy.sh (chmod 755)
# 对应 authorized_keys 的写法:
#   restrict,command="/home/ubuntu/bin/dsh-deploy.sh" ssh-ed25519 AAAA... cnb-deploy
#
# 因为带 command= 强制项, 这把 key 只能跑本脚本: 拿不到 shell, 不能转发端口,
# 也不能执行任何其他命令 (客户端发来的命令会被忽略, 只本脚本被执行)。
set -euo pipefail

cd "$HOME/harness-deploy"

echo "[deploy] git pull (origin = CNB)"
git pull --ff-only

# 自更新: 流水线执行的是服务器上的 ~/bin/dsh-deploy.sh, 它是本文件的副本,
# git pull 只更新仓库里的 deploy/dsh-deploy.sh, 不会顺带更新它。v0.2.4 就栽在这:
# 仓库里已经是匿名拉取版, 服务器跑的仍是那一版之前要 login 的, 部署照旧卡住。
# 所以 pull 完比一次, 不同就覆盖并重入。用 mv 做原子替换(同目录 rename),
# 正在读旧文件的 bash 不受影响; 重入后两次比对相同, 不会循环。
SELF="$HOME/bin/dsh-deploy.sh"
SRC="$HOME/harness-deploy/deploy/dsh-deploy.sh"
if [ -f "$SRC" ] && ! cmp -s "$SRC" "$SELF" && [ "${DSH_DEPLOY_REEXEC:-0}" != "1" ]; then
  echo "[deploy] 同步脚本 $SRC -> $SELF, 重入"
  if mkdir -p "$HOME/bin" \
     && cp "$SRC" "$SELF.tmp" && chmod 755 "$SELF.tmp" && mv -f "$SELF.tmp" "$SELF"; then
    DSH_DEPLOY_REEXEC=1 exec "$SELF" "$@"
  fi
  # 同步失败不该挡住发布: 旧脚本能跑就跑, 只是这次用的是上一版逻辑
  echo "[deploy] WARN 脚本同步失败, 继续用当前版本"
fi

# 镜像在公开制品库(可见性跟随代码仓库, 本仓库 Public), 匿名就能拉,
# 凭据从来不是必需品。之前这里是无条件 login $HOME/.cnb-token, 结果
# 那个 token 一过期(2026-11-28)整条部署就卡在 login 上, 后面的
# compose pull / up -d 一步都没跑, 生产停在旧版本。
#
# 现在把凭据当可选: 有就用(仓库转私有时还能靠它), 用不成(过期/失效)就
# 登出退回匿名。必须登出 —— 带着过期凭据反而会被 registry 拒绝,
# 连公开制品都拉不下来。
if [ -s "$HOME/.cnb-token" ] \
   && sudo -n docker login docker.cnb.cool -u cnb --password-stdin < "$HOME/.cnb-token" >/dev/null 2>&1; then
  echo "[deploy] docker login ok"
else
  echo "[deploy] no usable credential, pulling as anonymous (public registry)"
  sudo -n docker logout docker.cnb.cool >/dev/null 2>&1 || true
fi

echo "[deploy] compose pull"
sudo -n docker compose pull

# plans/ 是挂载的: 只改清单时镜像不变, up -d 不会重启容器, 所以强制重建,
# 让 entrypoint/plan-boot 重新读清单并装插件。
echo "[deploy] compose up -d --force-recreate"
sudo -n docker compose up -d --force-recreate

echo "[deploy] ps"
sudo -n docker compose ps
