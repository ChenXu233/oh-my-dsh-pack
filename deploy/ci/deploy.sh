#!/bin/sh
# =============================================================================
# 从 CNB 流水线 SSH 到服务器：同步部署文件 → 远程执行部署
#
# 与旧方案的区别（旧方案见 git 历史里的 deploy/dsh-deploy.sh）:
#   旧: 服务器上放一份 ~/bin/dsh-deploy.sh, 靠 authorized_keys 的 command= 强制调用,
#       仓库里改了脚本还得等它自更新(自举问题: 旧脚本救不了自己, v0.2.4/v0.2.5 连红两次)。
#   新: 部署逻辑留在流水线里, 每次由 runner scp 上去再执行。服务器只存数据
#       ($REMOTE_DIR 下的 checkout / compose / .env), 不存逻辑, 不存在两份副本不同步。
#
# 变量来源：
#   密钥仓库 imports（ChenXu233/secrets 的 dsh-deploy.yml）
#     DEPLOY_HOST / DEPLOY_SSH_KEY / [DEPLOY_SSH_PORT] / [DEPLOY_SSH_USER]
#     / [DEPLOY_STACK_USER] / [DEPLOY_KNOWN_HOSTS]
#   .cnb.yml 的 env
#     IMAGE_REPO / REMOTE_DIR
#   CNB 内置
#     CNB_BRANCH（tag_push 事件下即标签名）
# =============================================================================
set -eu

die() { printf '!! %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

cd "$(dirname "$0")/../.."

[ -n "${DEPLOY_HOST:-}" ] || die "DEPLOY_HOST 未配置 —— 见密钥仓库 dsh-deploy.yml"
[ -n "${DEPLOY_SSH_KEY:-}" ] || die "DEPLOY_SSH_KEY 未配置 —— 见密钥仓库 dsh-deploy.yml"

TAG="${CNB_BRANCH:-latest}"
IMAGE_REPO="${IMAGE_REPO:-docker.cnb.cool/chenxu233/oh-my-dsh-pack}"
REMOTE_DIR="${REMOTE_DIR:-$HOME/harness-deploy}"
SSH_PORT="${DEPLOY_SSH_PORT:-22}"
# 登录用户: 新 key 如果直接挂在 root 的 authorized_keys, 就传 DEPLOY_SSH_USER=root
SSH_USER="${DEPLOY_SSH_USER:-root}"
# 部署实际的栈目录属主。新 key 挂在 root 下而 ~/harness-deploy 是 ubuntu 的时候,
# 传 DEPLOY_STACK_USER=ubuntu: 登录后切过去再跑, 免得 checkout 归属被改成 root。
STACK_USER="${DEPLOY_STACK_USER:-}"

if [ -n "$STACK_USER" ] && [ "$STACK_USER" != "$SSH_USER" ]; then
  RUN="sudo -n -u $STACK_USER -H sh"
else
  RUN="sh"
fi

TARGET="$SSH_USER@$DEPLOY_HOST"

log "准备 SSH 凭据"
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
KEY_FILE="$HOME/.ssh/dsh_deploy_key"
KH_FILE="$HOME/.ssh/dsh_known_hosts"

# 私钥来自密钥仓库的多行变量；去掉可能的 CRLF, 否则 ssh 报 invalid format
printf '%s\n' "$DEPLOY_SSH_KEY" | tr -d '\r' > "$KEY_FILE"
chmod 600 "$KEY_FILE"

if [ -n "${DEPLOY_KNOWN_HOSTS:-}" ]; then
  printf '%s\n' "$DEPLOY_KNOWN_HOSTS" | tr -d '\r' > "$KH_FILE"
  STRICT="-o StrictHostKeyChecking=yes"
else
  # 未提供指纹: 首次连接接受并记录(TOFU)。想杜绝中间人就在密钥仓库配 DEPLOY_KNOWN_HOSTS
  : > "$KH_FILE"
  ssh-keyscan -p "$SSH_PORT" -T 10 "$DEPLOY_HOST" 2>/dev/null >> "$KH_FILE" || true
  STRICT="-o StrictHostKeyChecking=accept-new"
fi

SSH_OPTS="-i $KEY_FILE -p $SSH_PORT -o UserKnownHostsFile=$KH_FILE -o ConnectTimeout=15 -o ServerAliveInterval=15 -o BatchMode=yes -o IdentitiesOnly=yes $STRICT"
SCP_OPTS="-i $KEY_FILE -P $SSH_PORT -o UserKnownHostsFile=$KH_FILE -o ConnectTimeout=15 -o BatchMode=yes -o IdentitiesOnly=yes $STRICT"

log "同步部署文件到 $TARGET:$REMOTE_DIR"
ssh $SSH_OPTS "$TARGET" "mkdir -p '$REMOTE_DIR'"
scp $SCP_OPTS deploy/ci/remote-deploy.sh "$TARGET:$REMOTE_DIR/remote-deploy.sh"
scp $SCP_OPTS docker-compose.yml        "$TARGET:$REMOTE_DIR/docker-compose.yml"

# 被部署的提交: 服务器上要能 checkout 到同一个 commit, 否则容器里挂的 plans/ 是旧的。
# CNB_COMMIT 在 tag_push 下就是 tag 指向的提交; 拿不到就退回 tag 名。
REF="${CNB_COMMIT:-$TAG}"

log "在服务器上执行部署（镜像 $IMAGE_REPO:$TAG）"
ssh $SSH_OPTS "$TARGET" \
  "cd '$REMOTE_DIR' && DSH_IMAGE='$IMAGE_REPO' DSH_IMAGE_TAG='$TAG' DSH_DEPLOY_REF='$REF' $RUN ./remote-deploy.sh"

log "部署完成: $IMAGE_REPO:$TAG"
