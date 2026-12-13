# syntax=docker/dockerfile:1
#
# 一个镜像仓, 四档 target:
#   --target slim    只有 dsh 本体 + 启动脚本          -> :slim   (chat)
#   --target capable + Python/LibreOffice/中文字体     -> :latest (full / harness / dev)
#   --target ci       + 预置 headless profile          -> :ci     (一次性 CI 任务)
#   --target npc      ci + cnb CLI + exa 插件          -> :npc    (CNB Issue/PR 触发的 NPC)
#
# 为什么必须分档: PPT/文档/PDF 这些能力靠的是系统依赖(office 技能会去找
# Python 库和 LibreOffice), 装插件装不出来。把 LibreOffice 塞进所有档位
# 又会让只想聊天的人白扛 1G+。
#
# 方向(plans/)的日常来源是挂载: compose 挂 ./plans:/opt/plans:ro, 改清单不用重建。
# 镜像里另外内嵌一份默认值到 /opt/plans-default(见 scripts/bake-plans.sh):
# 云原生开发这类没有 compose、也挂不了宿主目录的环境, 靠它才起得来。
# 版本钉死, 不要写 next/latest: next 会漂(2026-12-12 起指向 0.3.0-rc.1), 重建镜像
# 就会被动升级, 而插件的 engines.dsh / peer 范围是按 dsh 版本判定的。
# 例外: ci / npc 两档仍用 0.2.2-rc.5 —— 它们在构建期烤进 headless profile 的唯一
# 插件 @chenxu233/dsh-agent-teams 读 ctx.root, cordis 4.2 起会激活失败。流水线里用
# --build-arg DSH_VERSION=0.2.2-rc.5 单独指定(见 .cnb.yml)。详见 docs/PLANS.md。
ARG DSH_VERSION=0.3.0-rc.1

# ============================================================================
# base: 所有档位共用的底座
# ============================================================================
# node: dsh 0.3.0-rc.1 的 engines 是 ^24.22.3 || >=26.13.1 (0.2.2-rc.5 只要 >=24.9.0)。
# 钉到具体 patch 而不是浮动的 node:24 —— 它跟到哪一版不可控, 会悄悄跨过 24.22.3 这条线。
FROM node:24.24.0-bookworm-slim AS base
ARG DSH_VERSION
ENV NODE_ENV=production
# 低内存服务器护栏: 限制 V8 堆 (构建期 npm 与运行期 dsh 都生效)
ENV NODE_OPTIONS=--max-old-space-size=768

RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates tini \
 && rm -rf /var/lib/apt/lists/*

# node 镜像自带 UID 1000 的 node 用户, 直接复用 (useradd -u 1000 会因 UID 冲突失败)
RUN mkdir -p /data/dsh-home /data/workspace \
 && chown -R node:node /data

# dsh 把插件管理委托给 pnpm, slim/full/dev 首启要装插件, 所以 pnpm 必须可用。
# 保留全局安装: `dsh plugin` 直接执行 PATH 上的 pnpm, 这里对齐官方运行时大版本。
RUN npm install -g "@deepseek-ai/dsh@${DSH_VERSION}" pnpm@11 \
 && dsh --version && pnpm --version && npm cache clean --force

ENV DSH_HOME=/data/dsh-home
WORKDIR /data/workspace

# 启动逻辑 + 镜像内初始化: 两档共用, 差别只在系统依赖。
COPY --chown=node:node scripts/plan-boot.sh /opt/scripts/plan-boot.sh
COPY --chown=node:node bootstrap/ /opt/bootstrap/
COPY --chown=node:node entrypoint.sh /opt/entrypoint.sh
# 方向数据的内嵌默认值: 兜底没有挂载的环境(云原生开发没有 compose, 挂不了宿主目录)。
# 注意 .dockerignore 排了 plans/, 构建上下文里没有它 —— 脚本改从 .git 读 HEAD 的
# plans/, 读不到就跳过(挂载方式不受影响)。
COPY --chown=node:node scripts/bake-plans.sh /tmp/bake-plans.sh
RUN chmod +x /opt/bootstrap/*.sh /opt/scripts/*.sh /opt/entrypoint.sh /tmp/bake-plans.sh 2>/dev/null || true \
 && sh /tmp/bake-plans.sh /opt/plans-default \
 && rm -f /tmp/bake-plans.sh

USER node
VOLUME ["/data/dsh-home", "/data/workspace"]
EXPOSE 3080
ENTRYPOINT ["/usr/bin/tini", "--", "/opt/entrypoint.sh"]

# ============================================================================
# slim: base 环境, 只有 dsh 本体 (chat)
# ============================================================================
FROM base AS slim

# ============================================================================
# ci: headless 专用档 (预置 profile, 容器启动零 dsh plugin add)
# ----------------------------------------------------------------------------
# 注意版本: ci/npc 两档要用 --build-arg DSH_VERSION=0.2.2-rc.5 —— 下面预装的
# agent-teams 在 0.3.0(cordis 4.2)上激活失败。生产档(capable/slim)才是 0.3.0-rc.1。
# CI 每次冷启都装插件太慢, 这一档在 build 期就把 headless profile 和实测唯一
# 有用的 agent-teams 装好, 存到 /opt/ci-profile (非 VOLUME)。
# 不能写 /data/dsh-home: 那是 VOLUME, 构建期写入在运行时会被空卷盖掉。
# plan-boot 启动 ci 方向时从 /opt/ci-profile 本地拷进 DSH_HOME (毫秒级 IO)。
# ============================================================================
FROM base AS ci
USER root

# 构建期用 base 已装好的 pnpm 预置 profile; 保留 pnpm 供用户后续 dsh plugin add。
# 只清理全局 npm 包树里的开发和 sourcemap 文件: ci 运行时只用转译后的 js/cjs,
# 不碰插件目录、dsh 配置和 PATH 上的 pnpm, 也不改变 slim/capable。
# 必须把装好的 profile 落进 /opt/ci-profile: dsh 把它写在 $DSH_HOME/profiles/<name>,
# 少了 cp 这一句 /opt/ci-profile 就是个空目录 —— plan-boot 第 2 步「从预置镜像还原」
# 永远不触发(:ci 每次冷启都要自己装 agent-teams), npc 档的
# cp -a /opt/ci-profile/headless 更是直接失败(PR #23 合入后 main 就是这条红的)。
RUN mkdir -p /opt/ci-home /opt/ci-profile \
 && DSH_HOME=/opt/ci-home dsh --profile headless --dump-config >/dev/null \
 && DSH_HOME=/opt/ci-home dsh plugin --profile headless add "@chenxu233/dsh-agent-teams@0.2.6" \
 && cp -a /opt/ci-home/profiles/headless /opt/ci-profile/headless \
 && find "$(npm root -g)" -type f \
      \( -name '*.map' \
         -o \( -name '*.ts' -o -name '*.cts' -o -name '*.mts' -o -name '*.tsx' \) ! -name '*.d.ts' \
      \) -delete \
 && rm -rf /opt/ci-home /root/.npm /root/.cache/pnpm \
 && chown -R node:node /opt/ci-profile
USER node

# ============================================================================
# npc: 给 CNB NPC 当入口 (Issue/PR 评论触发的一次性任务)
# ----------------------------------------------------------------------------
# 底座就是 ci 档，差别只有三件事:
#   1. 多装 cnb CLI —— 结论靠它自己发回评论，不是平台代发;
#   2. 多装 exa 搜索插件 —— NPC 容器每次都是新的，运行时装等于每次 @ 都重来一遍;
#   3. ENTRYPOINT 换成 run-npc.sh —— 拼 prompt、跑 dsh、回评论都在那一个脚本里。
#
# 为什么不像 ci 那样留个 /opt/ci-profile 等运行时还原: NPC 不需要跨任务复用，
# 直接把 profile 放在 DSH_HOME 里最省事。这里刻意把 DSH_HOME 指到 /opt/npc-home —
# base 的 /data/dsh-home 是 VOLUME，构建期写进去的东西运行时会挂个空卷盖掉。
#
# 方向目录只 COPY 了 npc 一个（.dockerignore 里 plans/* 全排、单独放行 plans/npc）。
# bake-plans.sh 那套「从 git archive 读 plans/」在这里指望不上：构建上下文里没有 .git，
# 所以直接落到 run-npc.sh 的查找路径 /opt/plans-default/npc 上。
#
# 用法（消费方的 .cnb.yml）：
#   script: /opt/scripts/run-npc.sh
#   另有可选的 DSH_NPC_PATCH（本仓库的模型表）与 DSH_NPC_ROLE_TABLE（角色反查表）。
#
# 必须带 AS npc: 少了别名, 流水线的 `--target npc` 会直接报
#   target stage [npc] could not be found
# PR #23 合入后 main 第一条红就是这个 —— .cnb.yml 里四处 --target npc 全靠这个名字。
# ============================================================================
FROM ci AS npc
USER root

RUN apt-get update \
 && apt-get install -y --no-install-recommends ripgrep jq \
 && rm -rf /var/lib/apt/lists/* \
 && npm install -g @cnbcool/cnb-cli \
 && npm cache clean --force

# 先搬 ci 档预置的 profile（含 agent-teams）再装 exa: dsh plugin 在空
# DSH_HOME 里会建一份空 profile，agent-teams 会一起丢。
RUN mkdir -p /opt/npc-home/profiles /opt/npc \
 && cp -a /opt/ci-profile/headless /opt/npc-home/profiles/headless \
 && DSH_HOME=/opt/npc-home dsh plugin --profile headless add "@tonydua/dsh-web-search-exa@0.2.3" \
 && DSH_HOME=/opt/npc-home dsh --profile headless --dump-config >/dev/null \
 && rm -rf /root/.npm /root/.cache/pnpm \
 && chown -R node:node /opt/npc-home /opt/npc

COPY --chown=node:node plans/npc /opt/plans-default/npc
COPY --chown=node:node scripts/run-npc.sh scripts/todo-progress.mjs scripts/plan-boot.sh /opt/scripts/
RUN chmod +x /opt/scripts/run-npc.sh /opt/scripts/plan-boot.sh

USER node
ENV DSH_HOME=/opt/npc-home

# 不用 pack 的 entrypoint：它先跑 bootstrap 再 exec plan-boot，而 NPC 场景要的是
# 「跑一次 dsh、把结论发回评论」，由 run-npc.sh 自己决定什么时候起 plan-boot。
ENTRYPOINT ["/opt/scripts/run-npc.sh"]

# ============================================================================
# capable: 能"出东西"的一档 (full / harness / dev)
# ============================================================================
FROM base AS capable
USER root

# 预留位: 默认不装, 需要时 --build-arg 打开
#   INSTALL_FFMPEG=1    视频合成/抽帧
#   INSTALL_CHROMIUM=1  需要真实浏览器的抓取/自动化
ARG INSTALL_FFMPEG=0
ARG INSTALL_CHROMIUM=0

# Office 文档(Word/Excel/PPT)与 PDF 导出:
#   python 库负责"写", LibreOffice 负责"渲染/转换", CJK 字体负责中文不乱码。
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      python3 python3-pip \
      libreoffice-writer libreoffice-impress libreoffice-calc \
      fonts-noto-cjk \
 && rm -rf /var/lib/apt/lists/*

# 与 dsh 的 office-* 技能对齐 (见 office-pptx / office-xlsx / office-docx 的 SKILL.md)
RUN pip3 install --break-system-packages --no-cache-dir \
      python-docx python-pptx openpyxl XlsxWriter Pillow lxml

RUN set -eux; \
    if [ "${INSTALL_FFMPEG}" = "1" ]; then \
      apt-get update && apt-get install -y --no-install-recommends ffmpeg && rm -rf /var/lib/apt/lists/*; \
    fi; \
    if [ "${INSTALL_CHROMIUM}" = "1" ]; then \
      apt-get update && apt-get install -y --no-install-recommends chromium && rm -rf /var/lib/apt/lists/*; \
    fi

USER node
