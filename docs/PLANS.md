# 方向（plans）

一个镜像只装**环境**；方向是**数据**，运行时由 `scripts/plan-boot.sh` 装插件并起服务。
方向目录由 compose 挂载进容器（`./plans:/opt/plans:ro`），**改清单不需要重建镜像**。

镜像里另外内嵌一份方向默认值（`/opt/plans-default`），给没有 compose、也挂不了宿主目录的
环境兜底（例如云原生开发：源码是 checkout 出来的，`/opt/plans` 天然不存在）。
`plan-boot.sh` 的查找顺序是：`DSH_PLANS_DIR` 显式指定 → `/opt/plans`（compose 挂载）→
`/opt/plans-default`（镜像内嵌）→ `<工作区>/plans`（`/data/workspace/plans` 或
`DSH_HOST_WORKSPACE/plans`）。所以**挂载了就用挂载的**，内嵌那份只是最后一道防线。

## 矩阵

| 方向 | 环境 | 镜像 tag | profile | 入口 | 预装 | 实例 |
|---|---|---|---|---|---|---|
| `full` | capable | `:latest` | web | web | 17（作者口味） | 生产（默认） |
| `chat` | base | `:slim` | web | web | 待选 | 按需 |
| `harness` | capable | `:latest` | web | web | 待选 | 按需 |
| `dev` | base | `:slim` | web | web | 0（空白） | 开发实例 |
| `ci` | base（预置 profile，dsh 0.4.0-rc.2） | `:ci` | headless | headless | 1（烤进镜像） | 一次性 CI 任务 |
| `npc` | base（预置 profile，dsh 0.4.0-rc.2） | `:npc` | headless | headless（镜像 `ENTRYPOINT` 是 `run-npc.sh`） | 2（agent-teams + exa，烤进镜像） | CNB Issue/PR 触发的 NPC |

- `full` 是默认方向：`DSH_PLAN` 不设时用它。
- `chat` / `harness` 的清单先留空，选好插件后写进 `plugins.txt` 即可，不用重建镜像。
- `dev` 只给 `docker-compose.dev.yml` 用：空白 dsh + `bootstrap-dev` 把源码 `link:` 进来。
- `ci` 走独立编排 `docker-compose.ci.yml`：headless 一次性任务，profile 在 `:ci` 镜像构建期就装好，
  启动时零 `dsh plugin add`；`DSH_HOME` 默认用匿名卷，`--rm` 即丢，不跨任务残留。
  要让多次任务复用已装好的 profile，在环境里设 `CI_DSH_HOME_VOLUME=dsh-ci-home`，compose 会改用具名卷。
- 环境只有两类：`base`（node + dsh + pnpm + git）和 `capable`（+ Python / LibreOffice / CJK）。
  只有系统依赖不同才需要新镜像；方向不产生镜像。
- `npc` 是唯一「入口不是 plan-boot」的方向：镜像的 `ENTRYPOINT` 直接是
  `/opt/scripts/run-npc.sh`，由它拼 prompt、校验补丁、起 plan-boot、再把结论发回评论。
  详见下一节。

## npc：把 dsh 挂成 CNB NPC

CNB 的 Issue/PR 评论 `@某角色` 会触发一条流水线。两种挂法的差别是**镜像里的 dsh 到底跑不跑**：

| 挂法 | 容器 | 谁跑 agent 循环 |
|---|---|---|
| `type: npc:go` + `docker.image` | PID1 是 `sleep`，镜像只当环境 | 平台进程内，改不了 profile / 补丁 |
| **`docker.image` + `script`** | 镜像 `ENTRYPOINT` 真正执行 | **镜像里的 dsh**，补丁与插件全部生效 |

本方向服务第二条。消费方的 `.cnb.yml` 只写一行：

```yaml
script: /opt/scripts/run-npc.sh
```

镜像里已经齐了：headless profile（含 agent-teams）、exa 搜索插件、`cnb` CLI。
剩下三件事由使用方按需覆盖：

| 环境变量 | 作用 | 默认 |
|---|---|---|
| `DSH_NPC_PATCH` | 模型表 / provider 的补丁层（各仓库不同，所以不进镜像） | `/opt/npc/patch.yml` |
| `DSH_NPC_EXTRA_PATCH` | 外部覆盖层，临时试一条用 | `/opt/npc/extra.patch.yml` |
| `DSH_NPC_ROLE_TABLE` | 角色名 → 模型 + 档位 + provider 的反查表 | `/opt/npc/npc.env` |

补丁是三层拼的，后面的覆盖前面的（`--patch` 同 id 后者胜）：

```
plans/npc/patch.yml   方向层：关身份句 / PTC 执行器 / 搜索 provider
DSH_NPC_PATCH         模型层：provider 与模型表（仓库自己的）
DSH_NPC_EXTRA_PATCH   覆盖层：不进镜像的临时改动
```

**没有角色表也能用**：缺 `DSH_NPC_ROLE_TABLE` 时角色名直接当模型 ID，
所以一个只有模型层的仓库上手成本是「一个 patch 文件 + 一行 script」。

**镜像里有哪些入口位置**，接的时候别猜：

| 路径 | 是什么 |
|---|---|
| `/opt/scripts/run-npc.sh` | 入口（也是镜像 `ENTRYPOINT`） |
| `/opt/scripts/plan-boot.sh` | 由入口调起，负责装插件、叠 patch、exec dsh |
| `/opt/plans-default/npc/patch.yml` | 方向层补丁（`run-npc.sh` 的查找路径之一） |
| `/opt/npc/patch.yml` | 模型层补丁的默认位置（放你自己的） |
| `/opt/npc-home` | `DSH_HOME`：headless profile 已烤好，含 agent-teams 与 exa |

**进度回显**：`scripts/todo-progress.mjs` 读 dsh 会话日志里的 `todo_write` 快照——
headless 的 `--json` 投影里没有 `todo/write`，只能在日志里捞。运行中打 `[npc] todo n/m`
进构建日志，结束时拼成清单附在评论末尾。平台那份「执行计划」（`StatusItem.tasks`）
是内置任务自己上报的，OpenAPI 没有写状态的接口，自建入口补不出来。
`DSH_NPC_TODO=0` 关掉。

两个必须知道的坑：

1. **模型请求必须走该仓库自己的凭据**。平台模型的委托令牌 `CNB_TOKEN` 在
   `api.cnb.cool` 上要配合 `compat.supportsDeveloperRole: false`，否则 dsh 在工具集
   变化那轮追加的 `role: developer` 会被网关判成 `400 code 11128`。
2. **dsh 的身份句是内容风控的整段签名**：`You are an AI agent powered by DeepSeek Harness.`
   命中同样 400。`plans/npc/patch.yml` 里已经关掉（`includeHarnessIdentity: false`），
   你后叠的层别把它打开。

## 一个方向由什么组成

```
plans/<方向>/
  plan.env      # PLAN_ENV / PLAN_PROFILE / PLAN_ENTRY + 标题
  plugins.txt   # 每行一个 spec；# 注释
  patch.yml     # 可选：叠加在 profile 层之后（挂载空 bundle patch 的插件 / 非私有默认值）
  config/       # 可选：首启时拷进 $DSH_HOME 的配置文件（目标已存在就跳过）
```

`plan.env` 的有效字段：

| 字段 | 取值 | 作用 |
|---|---|---|
| `PLAN_ENV` | `base` / `capable` | `up.sh` 据此选镜像 tag（`:slim` / `:latest`） |
| `PLAN_PROFILE` | `web` / `headless` | 起 dsh 的哪个 profile |
| `PLAN_ENTRY` | `web` / `headless` | 常驻 web，还是一次性任务 |
| `PLAN_ARGS` | 字符串 | 仅 headless：固化 dsh 调用参数（如 `--json`），追加到每次 `exec dsh` 后面 |
| `PLAN_TITLE` / `PLAN_DESC` | 字符串 | 只用于展示 |

`plugins.txt` 的每行交给 `dsh plugin --profile <profile> add`：npm 包写
`name@version`（**不要写空格**，`name version` 会变成非法包名）、git 写
`github:owner/repo#sha`、本地源码写 `link:/abs/path`。装失败只 WARN，不阻断启动。

启动时 `plan-boot.sh` 会记住上次成功应用的清单（`.plan-<方向>.applied`），
只对**新增/变更**的行执行 `dsh plugin add`；没变的行跳过。从清单里删掉的行只提示、
不自动卸载（避免误删网页手装或 `link:` 的包）。

`link:` 有个硬边界：**pnpm 只建符号链接，不会给被链接的目录装依赖**。被链接的包在运行时
`require` 自己的 dependency 会 `MODULE_NOT_FOUND`，而且报错发生在加载插件时，看上去像
插件本身坏了。所以有 `dependencies` 的包不要走 `link:`，改成两行：

```bash
pnpm pack                                                       # 在该插件仓库里
dsh plugin --profile web add /abs/path/<包名>-<版本>.tgz          # 在开发容器里
```

tgz 一次改动要重打一次，但换来的是依赖真的被装上、和发布链路一致。

## 启动链路

```
./scripts/up.sh <方向>
  └─ 读 plan.env 选 tag，写 .env（DSH_PLAN / DSH_IMAGE）
       └─ docker compose up -d
            └─ /opt/entrypoint.sh
                 ├─ /opt/bootstrap/*.sh        # 镜像内初始化
                 ├─ /opt/dev/*.sh              # 只有开发实例挂载
                 └─ /opt/scripts/plan-boot.sh
                      ├─ 选方向目录: DSH_PLANS_DIR > /opt/plans > /opt/plans-default > <工作区>/plans
                      ├─ source <方向目录>/<方向>/plan.env
                      ├─ dsh --profile <p> --dump-config   # profile 落地
                      ├─ dsh plugin add ...                # 按 plugins.txt 装
                      ├─ dsh --dump-config --patch ...     # 验证 patch.yml, 失败则跳过
                      ├─ cp config/* -> $DSH_HOME          # 仅首次, 不覆盖已有文件
                      └─ exec dsh --profile <p> ...        # web 或 headless
```

> 方向选择写进 `.env`：之后部署脚本的 `docker compose up -d` 会读它，
> 不会被打回默认 `full` / `:latest`。

## 插件配置初始化

三层，从低到高：

| 层 | 放什么 | 在哪 |
|---|---|---|
| 计划默认值 | 非私有、谁都能用的配置；空 bundle patch 插件的挂载行 | `plans/<方向>/patch.yml` |
| 插件自有文件 | mesh 的 peers/publicUrl（`$DSH_HOME/mesh-config.json`）、pet、task-board、workbuddy 等自己写的文件 | `plans/<方向>/config/` 首启落地，之后由插件/设置页维护 |
| 整机迁移 | 私有 provider、凭据、技能、会话、插件数据 | `dsh-config-manager` 导出 → 服务器导入 |

`patch.yml` 只放前两类里"非私有"的部分。私有值（provider baseURL/密钥、mesh 的 peer token 与 meshSecret、本机绝对路径）不进仓库。

私有配置走 `dsh-config-manager`：桌面端按分区勾选导出（settings / ui / providers / plugins / mcp / prompts / skills / agentPresets / agentInstructions / workspaces / secrets / pluginData / pluginFiles），服务器网页导入。**启动期不自动导入**——它的 CLI 只有 backup/verify/restore/snapshots，没有"应用某个 ZIP"的子命令，导入必须经过人工确认冲突与路径映射。

迁移步骤（`dsh-config-manager`）：

1. 桌面：设置 → 备份与迁移 → 导出，只勾要带的分区（`secrets` / `pluginFiles` 默认别带，后者可能含明文凭据）
2. 服务器：同一入口导入，冲突逐项决策；导入前它会自动备份当前配置，出错可回滚
3. `pluginData` 只收声明了 `dsh.dataDirs` 的插件（外加内置取证来源）；pet / task-board / image-gen / whale 这些没声明，不在任何分区里，迁移要手工拷 `$DSH_HOME/<目录>`

注意 `dsh-workspace-mesh`（0.3.5）：

- **挂载**：0.3.4 起它的 `cordis.patch.yml` 自带 `insert` 行，`dsh plugin add` 装完就挂载了，
  `plans/full/patch.yml` 里不要再写 `- insert: id: mesh` —— 两处都写会在组合树里出现两个
  `id: mesh` 条目。0.3.3 的 bundle patch 是空数组，当年才必须手工 insert。
- **peers 坑还在**：`config.peers` 是 volatile 引用，不是数组时 `?? []` 不生效，
  `createTypertTransport` 会抛 `options.peers is not iterable`，整个条目激活失败。
  所以 `plans/full/config/mesh-config.json` 必须预置 `{"peers": []}`（首启落地，之后归插件维护）。
- **配置来源**：`publicUrl` / `hub` / `peers` 只认 `mesh-config.json`，写进 `patch.yml` 会被 schema 丢掉。

### DSH 版本

| 档位 | dsh | 谁用 |
|---|---|---|
| `capable` / `slim`（`:latest` / `:slim`） | **0.4.0-rc.2** | `full` / `harness` / `chat` / `dev` |
| `ci` / `npc`（`:ci` / `:npc`） | **0.4.0-rc.2** | `ci` / `npc` 方向 |

四档统一 0.4.0-rc.2（npm `latest` / `next` 当前指向它，0.4.0 稳定版未发）。版本钉在五处，
改版本要一起改：`Dockerfile` 的 `ARG DSH_VERSION` 默认值、`Dockerfile.cache` 的默认值、
`docker-compose.yml` / `docker-compose.dev.yml` 的 `DSH_VERSION` 默认值、`.cnb.yml` 的
`--build-arg`。**不要写 `next`**：重建镜像就会被动升级。

底座 `node:24.24.0-bookworm-slim`：0.4.0 的 `engines.node` 仍是 `^24.22.3 || >=26.13.1`
（与 0.3.0 相同），浮动 tag 会悄悄跨过 24.22.3 这条线。

**ci / npc 已回归统一版本**：当年这两档停在 0.2.2-rc.5，是因为构建期烤进 headless profile
的 `@chenxu233/dsh-agent-teams@0.2.6` 读 `ctx.root`——cordis 4.2（dsh 0.2.3 起）把它改成
symbol 键，激活时抛 `Error: cannot get property "root" without inject`。作者已发 0.3.0
（engines `>=0.3.0-rc.1`，peer cordis `^4.0.2`）完成适配，0.4.0 / cordis 4.3 声明兼容，
流水线不再单独指定版本。

**0.4.0 的插件口径**（与 0.3.0 相同）：判定看插件自己的 `engines.dsh`，没有才看
`@deepseek-ai/dsh*` peer；semver 且 prerelease 参与匹配，所以 `<0.4.0` 会放过 0.4.0-rc.2，
`<0.4.0-0` 不会。`dsh plugin add` 对不兼容的包**直接拒绝并回滚**，plan-boot 只留一条
`[plan] WARN`。

**0.3.0-rc.1 → 0.4.0-rc.2 的清单变化**（2026-12-30）：

- **移除 `dsh-workspace-mesh`**：作者把上界钉在 `<0.4.0`，未发 0.4 兼容版（latest 0.5.0
  也是 0.3.x 口径）。声明虽不拦（无 engines 才看 peer，而它有 engines——装上即被拒），
  且运行兼容未验证；`plans/full/config/mesh-config.json` 保留，作者发版后加回一行即可。
- **恢复 `@chenxu233/dsh-agent-teams@0.3.0`**：0.2.6 的 ctx.root 问题已适配，engines
  `>=0.3.0-rc.1` 放行 0.4.0-rc.2；ci/npc 预装的同为此版。
- **版本升级**：`dsh-better-sidebar` 0.37.0（起自 `>=0.4.0-rc.1`）、`@michengai/dsh-btw`
  1.6.3、`dsh-context` 0.101.3、linxin666 skill-explorer / task-board 0.4.45
  （明确声明 `>=0.4.0-rc.2`，旧 0.4.25 只声明到 `>=0.3.0-alpha.1`）。
- 0.3.0 时代暂缓的其余 6 个包（genui / archive-manager / config-manager / mcp-connector /
  notify-me / rewind）声明都已放宽，是否加回待实测后逐个决定。

`plans/full/plugins.txt` 现在 17 个包。声明兼容 != 运行兼容，换完版本要真启动一次，
看日志里有没有 `warning: N entries did not activate`。

**数据单向迁移**：0.4.0 把 workspace / schedule 存储升到 v3，**旧版 dsh 拒绝读取升级后的
数据**。升级前备份 `dsh-home` 卷；要回滚就得连数据一起回，不能只换镜像。

## CI 用法（ci 方向）

CI 的痛点不是"装哪些插件"，而是**每次冷启都装一遍**。ci 方向把这件事挪到镜像构建期：

```
构建期 (:ci 镜像)                      运行期 (每次 CI 任务)
  dsh --profile headless --dump-config    从 /opt/ci-profile 拷回 profile（毫秒）
  dsh plugin add agent-teams               exec dsh --profile headless --json <PLAN_ARGS 之外的参数>
  cp profile -> /opt/ci-profile            --rm 丢掉 DSH_HOME
```

### 构建与取镜像

```bash
# 打 tag 会自动构建并推送 :ci / :<tag>-ci（同时推 :latest/:slim 并部署）
git tag v0.2.0 && git push cnb v0.2.0

# 或：在 main 分支详情页点「构建 CI 制品包」按钮（web_trigger_ci_image，只推 :ci，不动生产）
# 本地没有 CI 环境时也能验：
docker pull docker.cnb.cool/chenxu233/oh-my-dsh-pack:ci
```

### 一次性跑一个任务

```bash
CI_WORKSPACE=$PWD DEEPSEEK_API_KEY=xxx \
  ./scripts/up.sh ci '写一个 bug 报告并写到 /data/workspace/report.md'
```

`up.sh ci` 会切到 `docker-compose.ci.yml`：

- 当前 checkout 挂到 `/data/workspace`，dsh 直接读写
- 不分配 TTY（`tty: false`），保住 `--json` 行流，`jq` 能逐行读
- 不发布端口、不挂 healthcheck、不留后台容器
- `PLAN_ARGS` 默认 `--json`；调调用方参数走 `./scripts/up.sh ci -a <AGENT> -w <WORKFLOW> "prompt"`

**profile 复用 / 冷启权衡**：默认匿名卷每次丢弃 DSH_HOME，从 `/opt/ci-profile` 拷回（纯本地 IO，毫秒级）。
若 profile 变大、连拷贝都想省，设 `CI_DSH_HOME_VOLUME=dsh-ci-home` 改用具名卷，第一次之后目录已存在，
`plan-boot` 连拷都不做。代价是会话历史等状态会跨任务残留；CI 场景通常更在意隔离，默认保持匿名卷。

### headless 的两个坑（CI 必读）

1. **沙箱在容器里不可用，而且失败是静默的。** 内核没开 landlock / bwrap namespace 被拒时，
   `workspace-write` 会让所有 bash 工具失败，但进程仍然 `exit 0`、输出 `final: done`。
   ci 方向在 `plan.env` 里直接 `export DSH_PERMISSION_MODE=danger-full-access` +
   `DSH_APPROVAL_POLICY=never`：容器本身就是边界，没有人能点确认。
2. **slash 命令在 headless 不执行。** `dsh headless "/review"` 里的 `/review` 是当普通用户消息
   递进去的，不走 composer 的 command runtime。**所有靠 slash 命令暴露能力的插件在 CI 里等于没装。**
   实测 headless 基线 24 个工具，只有 `@chenxu233/dsh-agent-teams` 会真加工具（+15），
   已预置进 `:ci` 镜像；`dsh-gemini-tool-schema` 往 stdout 打印、污染 `--json` 流，别装。

> 退出码：工具失败当前不会改变 dsh 的退出码。CI 要判失败，用仓库自带的
> `scripts/ci-run.sh`，它跑完会扫 `--json` 流里的 `tool_result.status=error`，
> 有 error 就 exit 1；没用这个薄壳就得自己解析。

## 加一个方向

1. `mkdir -p plans/<名字>`，写 `plan.env` 和可选的 `plugins.txt`
2. `./scripts/up.sh <名字>`
3. 需要新系统依赖时才改 `Dockerfile`（会重建镜像）；只改清单不用。

## 切方向

- **插件只增不减**：`plan-boot.sh` 只 `add`，不删已装的包。先 `full` 后 `chat`，
  full 的插件仍然挂着。
- 要干净重来（会丢会话历史）：

  ```bash
  docker compose run --rm -e DSH_PLAN_RESET=1 -e DSH_PLAN_RESET_ONLY=1 dsh
  ./scripts/up.sh <方向>
  ```