# 部署与运维

面向要上线、回滚、排错的人。方向选型见 [PLANS.md](PLANS.md)；对外安装说明见 README。

## 0. 结构

| 层 | 在哪 | 改它要做什么 |
|---|---|---|
| 环境 | `Dockerfile` | 重建镜像 + 打 tag |
| 方向 | `plans/<方向>/` | `git pull` + 重启容器（挂载，不重建镜像） |
| 实例 | `docker-compose.yml` / `docker-compose.dev.yml` / `docker-compose.ci.yml` | `git pull` + `up -d` |
| 启动逻辑 | `entrypoint.sh` / `scripts/plan-boot.sh` | 重建镜像 + tag |
| 状态 | named volumes | 不动 |

判定口诀：**环境进镜像，方向进挂载，状态进卷；只有环境变了才重建。**

## 1. 前置条件

**服务器**：Docker + Compose v2；一个能 SSH 的普通用户（默认 `ubuntu`）；该用户能 `sudo -n docker`。
**本机**：`git`、`ssh`；Windows 上开发插件还需要 PowerShell 7（`pwsh`）。
**CNB**：仓库 `cnb.cool/<你>/oh-my-dsh-pack` 是权威源；GitHub 只是镜像。

## 2. 首次部署

```bash
git clone https://cnb.cool/<你>/oh-my-dsh-pack.git ~/harness-deploy
cd ~/harness-deploy
sudo docker compose up -d                 # 默认 full
# 或者选方向：sudo ./scripts/up.sh chat
sudo docker compose logs dsh | grep 'dsh web:'   # 拿带 token 的登录 URL
```

首次启动从 dsh 模板初始化 profile，然后 `scripts/plan-boot.sh` 按方向装插件、启动。

## 3. 日常发布

**push 不会部署**，只做构建验证 + 同步 GitHub 镜像。

```bash
git add -A && git commit -m "..."
git push cnb main          # 验证：构建 capable + ci
git tag v0.2.0 && git push cnb v0.2.0   # 上线：构建 :latest/:slim/:ci/:npc + 推 + 部署
```

tag 流水线：构建 `:latest`（capable）、`:slim`（base）、`:ci`（预置 profile）与 `:npc`（ci + cnb CLI + exa）→ 推 `docker.cnb.cool` →
SSH 上服务器执行 `deploy/ci/remote-deploy.sh`（git fetch/checkout → compose pull → `up -d --force-recreate --wait`）。

部署逻辑在仓库里，**服务器上不存副本**：

| 文件 | 跑在哪 | 干什么 |
|---|---|---|
| `deploy/ci/deploy.sh` | 流水线 runner | 备好 SSH key → scp 部署文件到 `$REMOTE_DIR` → ssh 触发远程脚本 |
| `deploy/ci/remote-deploy.sh` | 服务器 | 更新 checkout → `compose pull` → `up -d --force-recreate --wait`，起不来自动回滚上一版镜像 |

> 旧方案是「服务器 `~/bin/dsh-deploy.sh` + 受限 key 的 `command=` 强制调用 + 脚本自更新」。
> 它有自举问题：v0.2.4 / v0.2.5 两次部署红，都是因为服务器上那份旧副本救不了自己，
> 而 `git pull` 只更新 `~/harness-deploy/deploy/` 下的文件。改成每次 scp 之后，
> 「两份副本不同步」这件事从根上不存在了。

服务器拉镜像是**匿名**的：制品库可见性跟随代码仓库，本仓库 Public，公开制品库制品
「任何人都可以拉取，无需登录鉴权」。`~/.cnb-token` 只在仓库转私有时才有用——脚本容忍它缺失、
也容忍它过期失效（失效时 `docker logout` 退回匿名；带着失效凭据反而会被拒，连公开制品都拉不下来）。

为什么 `--force-recreate`：方向目录是挂载的，只改清单时镜像不变，`up -d` 不会
重启容器；强制重建才会重跑 entrypoint / plan-boot 并装新插件。

服务器上**只有数据**：`~/harness-deploy` 是 git checkout（`plans/` 靠它挂进容器），
加上 `.env`（方向 / 镜像 / 对外地址）和 scp 下来的 `docker-compose.yml`、`remote-deploy.sh`。
`remote-deploy.sh` 每次部署都被覆盖一次，所以你改了它，下一个 tag 就生效，不用登服务器。

**验证真的部署了（不要只看 success）：**

```bash
git -C ~/harness-deploy log --oneline -1     # 应等于被打 tag 的 commit
sudo docker compose ps                       # 应 healthy
sudo docker logs harness-dsh | grep '\[plan\]'
```

## 4. 回滚

把 `docker-compose.yml` 的 `DSH_IMAGE` 指向具体 tag（如 `:v0.1.0` / `:v0.1.0-slim`），
或重新打一个指向旧提交的 tag。

## 4.1 制品标签清理：交给平台

流水线里不写清理脚本。仓库「设置 → 制品」有一项 **Docker 标签清理策略**：

- 「自动清理标签」勾上，每日凌晨执行
- 「最多保留 N 个标签」，推送时间更早的先清
- 可勾跳过：`latest`、语义化版本（`1.2.3`）、带前缀的语义化版本（`v1.2.3`）、
  近 7 天有拉取记录的标签，以及最多 10 条自定义 glob（如 `release-*`）

它由平台执行，不需要 `registry-package-delete:rw` 的令牌；清理后未引用的 artifact
由 GC 回收。建议至少勾「跳过带前缀的语义化版本标签」，否则 `v0.1.0` 这类回滚点会被按数量清掉。

> 之前 `.cnb.yml` 里手写过一段 `prune artifact tags older than 3 months`，2026-11 已删：
> 它要单独的删除令牌，失败又会挡住部署。参见 Issue #13。

## 5. 密钥：CNB 密钥仓库

CNB 没有 `from_secret`。敏感值放**密钥仓库**，用 `imports` 注入；仓库禁止 clone，
只能 Web 编辑。文件里用 `allow_slugs` / `allow_branches` / `allow_events` 声明最小范围。

```yaml
# ChenXu233/secrets 的 dsh-deploy.yml
DEPLOY_HOST: "服务器地址"
DEPLOY_SSH_KEY: |
  -----BEGIN OPENSSH PRIVATE KEY-----
  ...
  -----END OPENSSH PRIVATE KEY-----
# 可选（都有默认值）:
# DEPLOY_SSH_USER: root      # 私钥挂在哪个账号的 authorized_keys 上
# DEPLOY_SSH_PORT: "22"
# DEPLOY_STACK_USER: ubuntu  # 私钥挂 root、栈目录属主是 ubuntu 时填这个, 脚本会 sudo -u 切过去
# DEPLOY_KNOWN_HOSTS: |      # ssh-keyscan 的输出; 配了就 StrictHostKeyChecking=yes
allow_slugs:
  - ChenXu233/oh-my-dsh-pack
allow_branches:
  - main
  - "v*"
allow_events:
  - push
  - tag_push
```

> `allow_branches` 检查的是 `CNB_BRANCH`：分支事件是分支名，tag 事件是 tag 名，
> 所以 `v*` 也要放行。`github-sync.yml` 同时被 push 和 tag 流水线引用，
> 它的 `allow_events` / `allow_branches` 同样要含 `tag_push` 和 `v*`。

部署 key 现在**不需要** `command=` 那个强制项了（旧方案靠它把 key 锁死在
`~/bin/dsh-deploy.sh` 上，那也正是两份副本不同步的根源）。现在 key 必须有 shell，
因为流水线要 `mkdir` / `scp` / `sh`。代价与对策：

- **登录用户默认 `ubuntu`**（服务器上 `~/harness-deploy` 的属主）。key 挂在 root 下时
  在密钥仓库设 `DEPLOY_SSH_USER=root`；脚本会先探连通性，root 登录失败时自动退到
  `ubuntu` 并打一条 WARN。
- 远端目录默认 `/home/<用户>/harness-deploy`，可用 `REMOTE_DIR` 覆盖。
- 上线大改清单后首启要装插件，`remote-deploy.sh` 的 `HEALTH_TIMEOUT` 默认 600s；
  超时会判定失败并回滚到上一版镜像。

- 强烈建议 `restrict` 之外再加 `from="<CNB 出口 IP>"`，或专用一把只能登录该机器的 key；
- `deploy/ci/remote-deploy.sh` 里是 `docker compose`（多数机器上需要 sudo），
  等价 root 级能力。**任何合进 main 的改动，下一次 tag 部署就会在服务器上执行**，
  改这两个脚本请按「能 root 服务器」的标准评审。

> 为什么放弃 `command=` 方案：它把「逻辑」放在服务器上，仓库里的修改要靠脚本自更新过去，
> 而自更新只有在新副本已经登陆之后才生效 —— 两次发布（v0.2.4 / v0.2.5）就是这么连红的。
> 逻辑留在流水线里、每次 scp，看起来"服务器上的权限放大了"，实际上**减少了服务器上不可见的副本**。

> **不要把服务器密钥提交进仓库。** 两个原因：
> 一是这把私钥等于服务器 root（脚本里有 `sudo docker`），进了 git 历史就再也删不干净——
> GitHub 是公开镜像，`raw.githubusercontent.com` 匿名可读，等于直接公开；
> 二是流水线本身并不需要仓库里的任何凭据，`imports` 从密钥仓库注入已经够用。
> 想让服务器少存东西，正解不是把密钥搬进仓库，而是**根本不用凭据**（见上一节，匿名拉取已够）。

## 6. 开发实例（只给插件作者）

```bash
./scripts/up.sh dev                                        # 起空白 dsh（独立栈）
pwsh -File scripts/sync-plugin.ps1 -Plugin <插件目录名>     # build → scp → 重启
docker compose -f docker-compose.dev.yml down -v           # 重置（连卷清掉）
```

开发实例是独立 project（`harness-dev`）、独立卷（`dsh-dev-*`）、独立端口（3211），
与生产栈互不影响。插件源码一个子目录一个包，放在 `/srv/dev-plugins`，由
`bootstrap-dev/20-link-plugins.sh` 逐个 `link:` 装进 `web` profile。
远程访问可给 Caddy 加一个 dev 子域，或在 `.env` 里填 `DSH_DEV_PUBLIC_URL`。

## 7. 排错

| 症状 | 原因 | 修法 |
|---|---|---|
| 流水线在 deploy 阶段红 | 密钥缺 `DEPLOY_SSH_KEY` / `DEPLOY_HOST` | 看 ERROR 行，补密钥仓库 |
| imports 报 404/403 | slug / 分支 / `allow_*` 不匹配 | 核对 URL 与 allow 规则 |
| 流水线绿但服务器没变 | 部署阶段被跳过 | 现在缺变量会 exit 1；查 deploy 日志 |
| 部署日志停在 `docker pull`，报 `unauthorized` | 服务器存了过期的 `~/.cnb-token` 之类凭据 | 删掉即可（公开制品库匿名可拉） |
| SSH 报 `Permission denied (publickey)` | 私钥与服务器 `authorized_keys` 里的公钥不配对，或 `DEPLOY_SSH_USER` 写错 | 重新生成 key，公钥追加到对应账号；`DEPLOY_SSH_USER` 与账号对齐 |
| SSH 报 `PTY allocation request failed` / 命令被忽略 | 旧 key 还带 `command=` 强制项 | 去掉 `command=`，只要 `restrict`（见 5 节） |
| 部署报 `checkout <sha> 失败` | 服务器上 `~/harness-deploy` 不是 CNB 的 clone，或该 commit 还没 fetch 到 | 确认 origin 指向 CNB 且是公开仓库（匿名 HTTPS 可读） |
| 部署报 `git fetch` 要求输入密码 | 服务器上的 remote 指向私有地址 / 用 SSH 地址 | 改回 `https://cnb.cool/<slug>.git` |
| tag 流水线在 Prepare 阶段红，报 `does not conform to allow_events` | 密钥仓库没放行 `tag_push`（或 `allow_branches` 没放行 `v*`） | 在密钥仓库 Web 编辑补上 |
| 改了清单没生效 | 容器没重启 | `sudo docker compose up -d --force-recreate` |
| 所有插件安装失败，pnpm 报 `ERR_PNPM_INVALID_DEPENDENCY_NAME` | 清单用了 `name version`（空格） | 改成 `name@version`，清掉 profile 里的坏 key 后重启 |
| 插件没装上 / 装上不生效 | dsh 0.3.0 起对 `engines.dsh` 或 `@deepseek-ai/dsh*` peer 不兼容的包直接拒绝并回滚；也可能只是没 reconcile | 先看日志里的 `[plan] WARN` 和 `incompatible-version`；换兼容版本或从清单移除。`dsh plugin allow-version` 只是风险接受，不是修复 |
| 插件装了但没挂载（设置页不出现） | 该包 `cordis.patch.yml` 为空，`add` 只装包；mesh 0.3.4+ 已自带 insert，别再手插 | 在 `plans/<方向>/patch.yml` 加 `- insert: - id: <id>`；`dsh --dump-config` 里搜得到才算挂上 |
| 启动日志有 `warning: N entries did not activate` | 插件声明兼容但运行时不兼容（例：agent-teams 读 `ctx.root`，cordis 4.2 起拿不到） | 按插件名去清单里找、暂时移出；等作者发兼容版本。声明兼容 ≠ 运行兼容 |
| 重建镜像后插件集体被拒 | 镜像里的 dsh 版本漂了（以前用 `next`） | 版本现在钉死在 `Dockerfile` / `Dockerfile.cache` / compose / `.cnb.yml`（四档统一 0.4.0-rc.2）；看 `[plan] dsh <版本>` 日志确认 |
| 部署阶段报"新容器未能在 Ns 内就绪"并回滚 | 首启要按 `plugins.txt` 逐个 pnpm add，清单大改后可能要 5~8 分钟 | 默认已放宽到 600s；仍不够就手动补一次 `HEALTH_TIMEOUT=900 sh deploy/ci/remote-deploy.sh` |
| `dsh plugin` 报 pnpm 缺失 | 镜像没装 pnpm | Dockerfile 里 `npm install -g pnpm@11` |
| dev 实例第一次 link 失败 | profile 还没落地 | 脚本已先 `--dump-config`；看 `[dev]` 日志 |
| 旧版本 tag 越堆越多 | 平台清理策略没开 | 仓库「设置 → 制品 → Docker 标签清理策略」，见 4.1 节 |

## 8. 上线验收

- [ ] 流水线绿，deploy 阶段日志有 `==> 部署完成: <镜像>:<tag>`
- [ ] 服务器 `git log -1` == CNB main
- [ ] `docker compose ps` 显示 healthy
- [ ] `docker logs harness-dsh` 有 `[plan]`（开发实例还要有 `[dev]`）
- [ ] 仓库里没有任何主机地址、密钥、私有仓库地址
