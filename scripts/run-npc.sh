#!/usr/bin/env bash
# ============================================================================
# NPC 入口：一次 CNB Issue/PR 评论触发的任务
# ----------------------------------------------------------------------------
# 拼 prompt -> 叠模型层 patch -> dsh --profile headless -> 自己回评论
#
# 这是 pack 里唯一「不是起服务」的入口，和 ci 的方向一样是一次性的，差别在于
# 它要把对话搬到评论里。用法（由仓库的 .cnb.yml 指定，不是你手敲）：
#
#   script: /opt/scripts/run-npc.sh
#
# 三项输入全来自环境变量：
#   CNB_NPC_NAME  角色名（平台上 @ 括号里那个）；默认当模型 ID 用
#   CNB_NPC_PROMPT / CNB_COMMENT_BODY / CNB_NPC_TRIGGER_CONTENT  人设与本次触发内容
#   DSH_NPC_PATCH 本仓库的模型层 patch（可选，见下）
#
# 补丁是三段拼起来的，后面的覆盖前面的（`--patch` 同 id 后者胜）：
#   plans/npc/patch.yml   方向自带：关身份句 / 执行器 / 搜索 provider
#   DSH_NPC_PATCH         各仓库自己的：provider 与模型表（默认 /opt/npc/patch.yml）
#   DSH_NPC_EXTRA_PATCH   外部覆盖，不进镜像：临时试一条用（默认 /opt/npc/extra.patch.yml）
#
# 角色名 -> 模型 + 档位 + provider 的反查表：
#   DSH_NPC_ROLE_TABLE    默认 /opt/npc/npc.env；文件里定义 NPC_DEFAULT_MODEL /
#                         NPC_DEFAULT_EFFORT 与 NPC_ROLE_{MODEL,EFFORT,PROVIDER} 三个关联数组。
#                         没有这个文件时，角色名直接当模型 ID，档位不指定。
# ============================================================================
set -euo pipefail

# 先定位自己再切工作区：从相对路径调起来时（`bash scripts/run-npc.sh` 这种）
# 切完目录 $0 就解析不到了。
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${CNB_BUILD_WORKSPACE:-/data/workspace}"

# NPC 容器本身是隔离的；headless 里没有审批人，workspace-write 被拒后无法升级。
export DSH_PERMISSION_MODE="${DSH_PERMISSION_MODE:-danger-full-access}"
export DSH_APPROVAL_POLICY="${DSH_APPROVAL_POLICY:-never}"
export DSH_TELEMETRY_DISABLED=1

# DSH_HOME 必须在这里定死一次: plan-boot 缺省用 /data/dsh-home，进度采样器缺省用
# $HOME/.dsh，两个省缺值不一致时「dsh 跑在 A、采样器盯 B」，进度永远不出现。
if [ -z "${DSH_HOME:-}" ]; then
  if [ -d /opt/npc-home/profiles ]; then DSH_HOME=/opt/npc-home; else DSH_HOME="$HOME/.dsh"; fi
  export DSH_HOME
fi

ROLE="${CNB_NPC_NAME:-dsh}"
PROMPT="${CNB_NPC_PROMPT:-}"
BODY="${CNB_COMMENT_BODY:-${CNB_NPC_TRIGGER_CONTENT:-}}"

ROLE_TABLE="${DSH_NPC_ROLE_TABLE:-/opt/npc/npc.env}"
if [ -f "$ROLE_TABLE" ]; then
  # shellcheck disable=SC1090
  . "$ROLE_TABLE"
else
  echo "[npc] 没有角色表 $ROLE_TABLE：角色名直接当模型 ID" >&2
  NPC_DEFAULT_MODEL="${NPC_DEFAULT_MODEL:-$ROLE}"
  NPC_DEFAULT_EFFORT=""
  declare -A NPC_ROLE_MODEL=() NPC_ROLE_EFFORT=() NPC_ROLE_PROVIDER=()
fi

# 显式覆盖优先，其次看角色名（CNB_NPC_NAME 就是平台上选的那个名字）
WANTED="${DSH_NPC_MODEL:-${CNB_NPC_NAME:-$NPC_DEFAULT_MODEL}}"

if [ -n "${NPC_ROLE_MODEL[$WANTED]+set}" ]; then
  MODEL="${NPC_ROLE_MODEL[$WANTED]}"
  EFFORT="${NPC_ROLE_EFFORT[$WANTED]-}"
  PROVIDER="${NPC_ROLE_PROVIDER[$WANTED]:-cnb}"
else
  MODEL="$WANTED"
  EFFORT="${NPC_DEFAULT_EFFORT:-}"
  PROVIDER="${NPC_ROLE_PROVIDER[$NPC_DEFAULT_MODEL]:-cnb}"
  [ "$WANTED" = "$NPC_DEFAULT_MODEL" ] || \
    echo "[npc] 角色 '$WANTED' 不在角色表里，按模型 ID 处理" >&2
fi

TASK="$(printf '你是「%s」。\n\n角色要求：\n%s\n\n请处理以下消息：\n%s\n\n要求：直接在仓库中完成能完成的工作；结束时只输出一段简洁的结论，不要输出执行日志。' \
  "$ROLE" "$PROMPT" "$BODY")"

# ---------------------------------------------------------------------------
# 拼 patch：方向层（只读目录）复制一份出来，再往后追加模型层与覆盖层
# ---------------------------------------------------------------------------
find_plans_src() {
  local c
  for c in "${DSH_NPC_PLANS_SRC:-}" "$SELF_DIR/../plans" /opt/plans-default /opt/plans; do
    [ -n "$c" ] && [ -d "$c/npc" ] && { printf '%s' "$c"; return; }
  done
  echo "[npc] 找不到 plans/npc 目录（试过 DSH_NPC_PLANS_SRC、$SELF_DIR/../plans、/opt/plans-default、/opt/plans）" >&2
  exit 1
}

PLANS_SRC="$(find_plans_src)"
WORK_PLANS="$(mktemp -d)/plans"
cp -R "$PLANS_SRC" "$WORK_PLANS"
PATCH_FILE="$WORK_PLANS/npc/patch.yml"

append_patch() {
  local layer="$1" label="$2"
  [ -f "$layer" ] || return 0
  # 必须是纯顶层 `- id:` 列表；写成 `[]` 或映射会把整份 patch 弄坏
  grep -qE '^[[:space:]]*-[[:space:]]' "$layer" || return 0
  printf '\n' >> "$PATCH_FILE"
  cat "$layer" >> "$PATCH_FILE"
  echo "[npc] 叠加 $label: $layer" >&2
}

MODEL_LAYER="${DSH_NPC_PATCH:-/opt/npc/patch.yml}"
append_patch "$MODEL_LAYER" "模型层"
append_patch "${DSH_NPC_EXTRA_PATCH:-/opt/npc/extra.patch.yml}" "覆盖层"

# 没有模型层就只剩 profile 默认的 provider（deepseek-official），那需要
# DEEPSEEK_API_KEY。裸跑时报错点在建镜像之后、离"少写一个 patch"很远，所以先说清楚。
if [ ! -f "$MODEL_LAYER" ]; then
  echo "[npc] WARN: 没有模型层补丁 $MODEL_LAYER —— dsh 会用默认 provider（deepseek-official），" >&2
  echo "[npc]       需要环境里有 DEEPSEEK_API_KEY，否则会在第一轮请求就 MISSING_CREDENTIAL。" >&2
  echo "[npc]       走 CNB 平台模型就把 provider 写进这个文件：见 docs/PLANS.md 的 npc 一节。" >&2
fi

# 模型/档位/provider 占位符只在这段里替换：仓库的模型层写了 __MODEL__ 一类的名字，
# 就把角色名拆出来的真值填进去。用 awk 而不是 sed——EFFORT 可能是空串，
# 模型名字里又带 - 和 .，sed 里空指针和分隔符都很容易出错。
NPC_MODEL="$MODEL" NPC_EFFORT="$EFFORT" NPC_PROVIDER="$PROVIDER" awk '
  !/^[[:space:]]*reasoningEffort:[[:space:]]*__EFFORT__[[:space:]]*$/ {
    gsub(/__MODEL__/, ENVIRON["NPC_MODEL"])
    gsub(/__PROVIDER__/, ENVIRON["NPC_PROVIDER"])
    gsub(/__EFFORT__/, ENVIRON["NPC_EFFORT"])
    print
    next
  }
  # 没有思考档位：连这一行一起删掉，让适配器用默认（不发 reasoning_effort）
  length(ENVIRON["NPC_EFFORT"]) > 0 {
    gsub(/__PROVIDER__/, ENVIRON["NPC_PROVIDER"])
    gsub(/__EFFORT__/, ENVIRON["NPC_EFFORT"])
    print
  }
' "$PATCH_FILE" > "$PATCH_FILE.tmp"
mv "$PATCH_FILE.tmp" "$PATCH_FILE"

echo "[npc] role=$WANTED model=$MODEL effort=${EFFORT:-<none>} provider=$PROVIDER" >&2

# 校验失败就明确报错：patch 坏了时 dsh 会退回默认 provider，然后静默空转，
# 那种失败要翻很久日志。
if ! dsh --profile headless --dump-config --patch "$PATCH_FILE" > /tmp/npc-patch-check.log 2>&1; then
  echo "[npc] patch 校验失败，日志尾部：" >&2
  tail -n 20 /tmp/npc-patch-check.log >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 进度回显：dsh 的 todo_write 只写会话日志，headless 的 --json 投影里没有它
# ---------------------------------------------------------------------------
# 平台那份「执行计划」（StatusItem.tasks）是内置任务自己上报的，OpenAPI 没有写状态的
# 接口，自建入口补不出来。所以进度落在两处：运行中的构建日志 + 结项评论里的清单。
TODO_MD="$(mktemp)"
TODO_PID=""
PROGRESS_JS="$SELF_DIR/todo-progress.mjs"
if [ "${DSH_NPC_TODO:-1}" != "0" ] && command -v node >/dev/null 2>&1 && [ -f "$PROGRESS_JS" ]; then
  node "$PROGRESS_JS" --sessions "$DSH_HOME/sessions" \
    --out "$TODO_MD" --interval "${DSH_NPC_TODO_INTERVAL:-10}" 2>/dev/null &
  TODO_PID=$!
fi

stop_progress() {
  [ -n "$TODO_PID" ] || return 0
  kill "$TODO_PID" 2>/dev/null || true
  wait "$TODO_PID" 2>/dev/null || true
  # 稳态采样已经打过进度行了，这里的补采只为刷新文件，不再刷屏
  node "$PROGRESS_JS" --sessions "$DSH_HOME/sessions" --out "$TODO_MD" --once >/dev/null 2>&1 || true
  TODO_PID=""
}

progress_section() {
  [ -s "$TODO_MD" ] || return 0
  local done total
  done="$(grep -c '^- \[x\]' "$TODO_MD" || true)"
  total="$(grep -c '^- \[' "$TODO_MD" || true)"
  printf '\n\n---\n\n**执行进度 %s/%s**\n\n%s\n' "$done" "$total" "$(cat "$TODO_MD")"
}

# ---------------------------------------------------------------------------
# 跑 dsh
# ---------------------------------------------------------------------------
# stdout 与 stderr 分开收：dsh 把最终答案写 stdout，把 `dsh: reasoning:` 这类诊断写
# stderr。合起来收的话推理过程会混进评论正文，而它恰好是读者最不需要的那部分。
LOG_OUT="$(mktemp)"
LOG_ERR="$(mktemp)"
echo "[npc] 日志: $LOG_OUT / $LOG_ERR" >&2

# 长任务在模型调用之间会长时间不写日志；平台的无输出看门狗只看 stdout/stderr。
# 心跳带 [npc] 前缀，会被 clean_output 过滤掉，不会混进最终评论。
heartbeat() {
  local pid="$1"
  while kill -0 "$pid" 2>/dev/null; do
    printf '[npc] heartbeat %s\n' "$(date -u +%H:%M:%S)" >&2
    sleep 30
  done
}

PLAN_BOOT="$SELF_DIR/plan-boot.sh"
[ -x "$PLAN_BOOT" ] || PLAN_BOOT=/opt/scripts/plan-boot.sh
[ -x "$PLAN_BOOT" ] || { echo "[npc] 找不到 plan-boot.sh" >&2; exit 1; }

set +e
DSH_PLAN=npc DSH_PLANS_DIR="$WORK_PLANS" "$PLAN_BOOT" "$TASK" >"$LOG_OUT" 2>"$LOG_ERR" &
BOOT_PID=$!
heartbeat "$BOOT_PID" &
HEARTBEAT_PID=$!
wait "$BOOT_PID"
RC=$?
kill "$HEARTBEAT_PID" 2>/dev/null || true
wait "$HEARTBEAT_PID" 2>/dev/null || true
set -e

# ---------------------------------------------------------------------------
# 收尾：脱敏 -> 剥控制行 -> 截断 -> 附进度 -> 发评论
# ---------------------------------------------------------------------------
# 脱敏：ANSI、当前委托令牌、网关错误里的 requestId
sanitize() {
  sed \
    -e 's/\x1b\[[0-9;]*m//g' \
    -e "s|${CNB_TOKEN:-__no_token__}|***|g" \
    -e 's/\(requestId[^0-9a-fA-F]\{0,8\}\)[0-9a-fA-F]\{16,\}/\1***/g' \
    -e 's/\(request_id[^0-9a-fA-F]\{0,8\}\)[0-9a-fA-F]\{16,\}/\1***/g'
}

# 只留 dsh 的最终输出：去掉 plan/bootstrap/npc 控制行、收敛连续空行。
# 分节结构由角色 prompt 约束，脚本层不替模型猜语义。
clean_output() {
  awk '
    BEGIN { blank = 1 }
    /^\[(plan|bootstrap|dev|npc)\]/ { next }
    { sub(/[ \t]+$/, ""); line = $0 }
    NF { print line; blank = 0; next }
    !blank { print ""; blank = 1 }
  '
}

OUTPUT="$(sanitize < "$LOG_OUT" | clean_output)"

# 答案在 stdout 里为空时才看 stderr：那里除错误还有推理过程，不该拿来当正文。
if [ -z "$OUTPUT" ]; then
  OUTPUT="$(sanitize < "$LOG_ERR" | clean_output)"
fi

if [ "$RC" -ne 0 ]; then
  OUTPUT="$(printf 'DSH 执行失败（exit %s）。\n\n日志尾部：\n\n```text\n%s\n```' \
    "$RC" "$( { tail -n 20 "$LOG_OUT"; tail -n 40 "$LOG_ERR"; } 2>/dev/null | sanitize)")"
fi

[ -n "$OUTPUT" ] || OUTPUT="DSH 没有返回内容，请查看本次构建日志。"

# 评论有长度上限：保留结尾的结论，不再从头粗暴截断
truncate_reply() {
  local text="$1" max="${2:-6000}" tail_keep head_keep omitted
  [ "${#text}" -le "$max" ] && { printf '%s' "$text"; return; }
  tail_keep=1500
  head_keep=$(( max - tail_keep - 120 ))
  [ "$head_keep" -lt 1000 ] && head_keep=1000
  omitted=$(( ${#text} - head_keep - tail_keep ))
  printf '%s\n\n…（中间省略 %s 字，完整输出见构建日志）…\n\n%s' \
    "${text:0:$head_keep}" "$omitted" "${text: -$tail_keep}"
}

reply() {
  printf '%s\n' "$1" > /tmp/reply.md
  case "${CNB_EVENT:-}" in
    *pull_request*) cnb pulls comment --body-file /tmp/reply.md ;;
    *)              cnb issues comment --body-file /tmp/reply.md ;;
  esac
}

stop_progress
# 先截结论再加进度段：进度清单本身短，不该被 6000 字的截断切掉一半。
PROGRESS="$(progress_section)"
reply "$(truncate_reply "$OUTPUT" 6000)${PROGRESS}"
