#!/bin/sh
# =============================================================================
# 在目标服务器上执行一次部署：更新 checkout → 拉镜像 → 重建容器 → 等健康检查
#
# 由 deploy/ci/deploy.sh 通过 ssh 触发并 scp 到 $REMOTE_DIR（工作目录就是它）。
# 输入（流水线通过 ssh 的环境变量前缀传入）:
#   DSH_IMAGE       镜像仓库, 如 docker.cnb.cool/chenxu233/oh-my-dsh-pack
#   DSH_IMAGE_TAG   本次发布的 tag, 如 v0.2.6
#   DSH_DEPLOY_REF  要 checkout 的提交/tag
#   DSH_PLAN        方向(可选, 不传则保留 .env 里已有的, 首次默认 full)
#
# 脚本本身是幂等的: 重复执行只是再 pull 一次 + 重建一次容器。
# =============================================================================
set -eu

log() { printf '==> %s\n' "$*"; }
die() { printf '!! %s\n' "$*" >&2; exit 1; }

DSH_IMAGE="${DSH_IMAGE:-docker.cnb.cool/chenxu233/oh-my-dsh-pack}"
DSH_IMAGE_TAG="${DSH_IMAGE_TAG:-latest}"
DSH_DEPLOY_REF="${DSH_DEPLOY_REF:-}"
DSH_PLAN="${DSH_PLAN:-full}"
# 首启要把 plugins.txt 里的插件逐个 pnpm add（17 个包在服务器网络下 5~8 分钟），
# 180s 会在正常安装途中就判超时并把新镜像回滚掉 —— v0.2.6 上线时连炸两次。
# 注意 --wait 在容器被判 unhealthy 时立即失败, 不会等满这个超时; 真正的容错
# 是 compose healthcheck 的 start_period+retries(≈13 分钟), 这里的 900s 只是
# 兜底上限, 必须大于 healthcheck 的容错窗口。
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-900}"

[ -f docker-compose.yml ] || die "当前目录缺少 docker-compose.yml（应由流水线同步过来）"
command -v docker >/dev/null 2>&1 || die "服务器上找不到 docker"
docker compose version >/dev/null 2>&1 || die "需要 Docker Compose v2（docker compose version 不可用）"

# ---- 1. 更新 checkout: plans/ 是挂载的, 不更新它等于用旧清单起新镜像 ----
if [ -d .git ]; then
  log "更新仓库到 ${DSH_DEPLOY_REF:-origin/main}"
  # 匿名 HTTPS + 公开仓库: 服务器不需要任何凭据。私有仓库才需要 token, 见 docs/DEPLOY.md
  git -c safe.directory="$(pwd)" fetch --tags --prune origin || die "git fetch 失败"
  git -c safe.directory="$(pwd)" checkout --force "${DSH_DEPLOY_REF:-origin/main}" \
    || die "checkout ${DSH_DEPLOY_REF:-origin/main} 失败"
  # 部署文件是流水线 scp 下来的, checkout 用的是仓库版本 —— 两者本来就该一致
else
  log "WARN 当前目录不是 git checkout, 跳过更新（plans/ 可能是旧的）"
fi

FULL_IMAGE="$DSH_IMAGE:$DSH_IMAGE_TAG"

# ---- 2. 首次部署: 生成 .env（方向 + 对外地址）----
# DSH_PUBLIC_URL 必须和 Caddy 反代出去的域名一致, 否则 dsh 的鉴权回调会跳错地址
if [ ! -f .env ]; then
  log "首次部署, 生成 .env（方向 $DSH_PLAN）"
  # 注意: set -e 下块里最后一句不能是 `[ ... ] && cmd` —— 条件为假时会让整个脚本退出
  ( umask 077
    {
      printf 'DSH_PLAN=%s\n' "$DSH_PLAN"
      printf 'DSH_IMAGE=%s\n' "$FULL_IMAGE"
      if [ -n "${DSH_PUBLIC_URL:-}" ]; then printf 'DSH_PUBLIC_URL=%s\n' "$DSH_PUBLIC_URL"; fi
      if [ -n "${DSH_TRUSTED_HOST:-}" ]; then printf 'DSH_TRUSTED_HOST=%s\n' "$DSH_TRUSTED_HOST"; fi
    } > .env
  )
fi

# 方向/镜像标签写回 .env: 手工 `docker compose up -d` 时不会悄悄回落到 latest
set_env() {
  key="$1"; val="$2"
  touch .env
  grep -v "^${key}=" .env > .env.tmp 2>/dev/null || true
  printf '%s=%s\n' "$key" "$val" >> .env.tmp
  mv .env.tmp .env
}
set_env DSH_IMAGE "$FULL_IMAGE"
export DSH_IMAGE="$FULL_IMAGE"

# ---- 3. 记录当前镜像: 新版本起不来时自动回滚 ----
PREV_IMAGE="$(docker inspect --format '{{.Config.Image}}' harness-dsh 2>/dev/null || true)"
[ -n "$PREV_IMAGE" ] && log "当前运行镜像: $PREV_IMAGE"

rollback() {
  [ -n "${PREV_IMAGE:-}" ] || { log "没有可回滚的上一版镜像, 保持现状"; return 0; }
  log "注意: 若新版 dsh 已完成存储迁移(0.4.0 起 v3), 旧镜像可能读不了数据, 回滚前确认 backups/ 里部署前的卷快照还在"
  log "回滚到 $PREV_IMAGE"
  DSH_IMAGE="$PREV_IMAGE" docker compose up -d --remove-orphans --force-recreate || true
  set_env DSH_IMAGE "$PREV_IMAGE"
}

log "拉取镜像 $FULL_IMAGE"
if ! docker compose pull; then
  cat >&2 <<'HINT'

!! 拉取镜像失败, 常见原因:
   1) 制品库是私有的, 服务器还没登录过:
        docker login docker.cnb.cool -u cnb -p <CNB 访问令牌>
      (本仓库 Public, 公开制品匿名可拉, 正常不需要这步)
   2) 该 tag 的镜像不存在: 确认流水线「构建并推送镜像」这一步成功
HINT
  exit 1
fi

# ---- 3.5 备份数据卷: dsh 0.4.0 起 workspace/schedule 存储升 v3, 旧版读不了
# 升级后的数据, 回滚必须连数据一起回。备份失败不阻断部署, 只 WARN。
# 先停旧容器再 tar: 运行中热备份 SQLite 可能截到写一半的页, 回滚时打不开。
docker compose stop dsh >/dev/null 2>&1 || true
DSH_HOME_VOL="$(docker inspect --format '{{ range .Mounts }}{{ if eq .Destination "/data/dsh-home" }}{{ .Name }}{{ end }}{{ end }}' harness-dsh 2>/dev/null || true)"
if [ -n "$DSH_HOME_VOL" ]; then
  mkdir -p "$PWD/backups"
  log "备份数据卷 $DSH_HOME_VOL -> backups/"
  docker run --rm -v "$DSH_HOME_VOL":/src:ro -v "$PWD/backups":/backup alpine \
    sh -c 'tar czf "/backup/dsh-home-$(date +%F-%H%M%S).tgz" -C /src .' \
    || log "WARN 数据卷备份失败, 继续部署(回滚时数据不可还原, 自行评估风险)"
else
  log "WARN 找不到现有 dsh-home 卷(首次部署?), 跳过备份"
fi

# ---- 4. 重建容器 ----
# --force-recreate 是必须的: plans/ 是挂载的, 只改清单时镜像不变,
# 普通 up -d 不会重启容器, plan-boot 也就不会重跑装插件。
log "重建容器（等待健康检查, 最多 ${HEALTH_TIMEOUT}s）"
if ! docker compose up -d --remove-orphans --force-recreate --wait --wait-timeout "$HEALTH_TIMEOUT"; then
  printf '!! 新容器未能在 %ss 内就绪\n' "$HEALTH_TIMEOUT" >&2
  docker compose logs --tail 120 >&2 || true
  rollback
  die "部署失败: 已尝试回滚到上一版镜像"
fi

log "容器状态"
docker compose ps
docker image prune -f >/dev/null 2>&1 || true

# 登录 URL 带 token, 只在首次启动时打印一次; 这里给出获取方式而不是直接刷到日志
log "部署完成: $FULL_IMAGE"
log "登录 URL: docker compose logs dsh | grep -o 'dsh web: .*' | tail -1"
