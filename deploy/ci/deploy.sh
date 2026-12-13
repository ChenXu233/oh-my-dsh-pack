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
SSH_PORT="${DEPLOY_SSH_PORT:-22}"
# 登录用户: 默认 ubuntu —— 服务器上 ~/harness-deploy 的属主就是它, 部署 key 也挂在
# 它的 authorized_keys 里。注意 $HOME 是【runner】的家目录(/root), 不是服务器的,
# 所以 REMOTE_DIR 不能拿 $HOME 拼, 否则会写成 /root/harness-deploy 然后 ssh 失败。
# key 挂在 root 下时显式传 DEPLOY_SSH_USER=root。
SSH_USER="${DEPLOY_SSH_USER:-ubuntu}"
# 记住调用方有没有显式指定 REMOTE_DIR: 下面换用户时只在没指定时才跟着换目录
REMOTE_DIR_GIVEN="${REMOTE_DIR:-}"
REMOTE_DIR="${REMOTE_DIR:-/home/$SSH_USER/harness-deploy}"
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

# 先探一次连通性: 认证失败时后面的 mkdir/scp 只会丢一句 "Permission denied",
# 而 v0.2.8 那次失败就是 root 下没有 key —— 把原因和做法直接打出来。
# 顺带自愈: 密钥仓库里若还写着 DEPLOY_SSH_USER=root, 这里会自动退到 ubuntu。
probe() { ssh $SSH_OPTS "$1@$DEPLOY_HOST" true 2>/tmp/dsh-ssh-preflight.err; }
log "检查到 $TARGET 的 SSH 连通性"
if ! probe "$SSH_USER"; then
  if [ "$SSH_USER" != "ubuntu" ] && probe ubuntu; then
    log "WARN: 以 $SSH_USER 登录失败, 改用 ubuntu(栈目录属主); 建议把密钥仓库的 DEPLOY_SSH_USER 改成 ubuntu"
    SSH_USER=ubuntu
    TARGET="$SSH_USER@$DEPLOY_HOST"
    [ -n "$REMOTE_DIR_GIVEN" ] || REMOTE_DIR="/home/$SSH_USER/harness-deploy"
  else
    printf '!! 无法以 %s 登录 %s\n' "$SSH_USER" "$DEPLOY_HOST" >&2
    sed 's/^/   /' /tmp/dsh-ssh-preflight.err >&2
    cat >&2 <<'HINT'
   常见原因:
     1) key 挂在别的用户下 —— 本仓库服务器默认 ubuntu; root 的 authorized_keys 是空的。
        要换用户就传 DEPLOY_SSH_USER=<用户名>(密钥仓库 dsh-deploy.yml)。
     2) 该 key 在 authorized_keys 里还带 command="..." 强制项 —— 新方案要用 mkdir/scp,
        必须去掉那个前缀, 只留 restrict。
     3) 私钥与服务器上的公钥不配对。
HINT
    exit 1
  fi
fi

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
