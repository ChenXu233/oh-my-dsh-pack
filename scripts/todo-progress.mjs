#!/usr/bin/env node
// 把 dsh 会话里的 todo_write 快照读出来，供自建入口在两处呈现：
//   1. 运行中：打一行 `[npc] todo …` 到日志（心跳同样走日志，不污染最终评论）
//   2. 结束时：落一份 Markdown 清单，由 run-npc.sh 拼进最终评论
//
// 为什么是读会话日志而不是读 dsh 的 stdout：headless 的 `--json` 只投影
// assistant 文本 / tool_call / tool_result，`todo/write` 是会话事件，不在投影里。
// 会话日志是 zstd 压缩的追加文件，dsh 运行期间末尾帧不完整——用流式解压取已完整的部分，
// 拿到 error 就停，别用 zstdDecompressSync（整帧解压会在 tail 不完整时直接抛错）。
//
// 用法：
//   node todo-progress.mjs --sessions "$DSH_HOME/sessions" --out /tmp/npc-todo.md \
//        [--interval 10000] [--once]
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const args = process.argv.slice(2);
const arg = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : fallback;
};
const SESSIONS = arg('sessions', path.join(process.env.DSH_HOME || path.join(process.env.HOME, '.dsh'), 'sessions'));
const OUT = arg('out', '/tmp/npc-todo.md');
const INTERVAL = Number(arg('interval', 10000));
const ONCE = args.includes('--once');

// Node < 22.15 没有 zstd 绑定。没有就静默退出：进度是锦上添花，不能让它拖垮主线。
if (typeof zlib.createZstdDecompress !== 'function') process.exit(0);

/** 最新的会话文件：<sessions>/<cwd-slug>/<session-id>/session.v4.jsonl.zstd */
function newestSessionFile() {
  if (!fs.existsSync(SESSIONS)) return null;
  let best = null;
  for (const cwdDir of fs.readdirSync(SESSIONS)) {
    const cwdPath = path.join(SESSIONS, cwdDir);
    if (!fs.statSync(cwdPath).isDirectory()) continue;
    for (const session of fs.readdirSync(cwdPath)) {
      const file = path.join(cwdPath, session, 'session.v4.jsonl.zstd');
      if (!fs.existsSync(file)) continue;
      const mtime = fs.statSync(file).mtimeMs;
      if (!best || mtime > best.mtime) best = { file, mtime };
    }
  }
  return best?.file ?? null;
}

/** 解出目前能完整读到的行；末尾不完整的帧丢掉（dsh 还在往同一个文件追加）。 */
function readLines(file) {
  return new Promise((resolve) => {
    const parts = [];
    const stream = zlib.createZstdDecompress();
    const done = () => resolve(Buffer.concat(parts).toString('utf8').split('\n').filter(Boolean));
    stream.on('data', (chunk) => parts.push(chunk));
    stream.on('error', done);
    stream.on('end', done);
    stream.end(fs.readFileSync(file));
  });
}

/** 最后一份 todo 快照（todo_write 是整表替换，last-write-wins）。 */
async function lastTodos(file) {
  let todos = null;
  for (const line of await readLines(file)) {
    if (!line.includes('"todo/write"')) continue;
    try {
      const event = JSON.parse(line);
      if (event.type === 'todo/write' && Array.isArray(event.data?.todos)) todos = event.data.todos;
    } catch {
      // 半行：下次轮询的完整帧里会有
    }
  }
  return todos;
}

// Markdown 任务列表只有「勾了 / 没勾」，第三态得自己标出来，否则进行中的那条看着和没开始一样。
function render(todos) {
  return todos
    .map((t) => {
      if (t.status === 'completed') return `- [x] ${t.content}`;
      if (t.status === 'in_progress') return `- [ ] **${t.content}** ← 进行中`;
      return `- [ ] ${t.content}`;
    })
    .join('\n');
}

let printed = null;
let running = false;

async function sample() {
  const file = newestSessionFile();
  if (!file) return;
  const todos = await lastTodos(file);
  if (!todos) return;
  const signature = JSON.stringify(todos);
  if (signature === printed) return;
  printed = signature;
  fs.writeFileSync(OUT, render(todos) + '\n');
  const done = todos.filter((t) => t.status === 'completed').length;
  const active = todos.find((t) => t.status === 'in_progress')?.content;
  console.log(`[npc] todo ${done}/${todos.length}${active ? ` · ${active}` : ''}`);
}

async function tick() {
  // 轮询间隔可能比一次解压还短；重入会把同一份快照重复打一遍。
  if (running) return;
  running = true;
  try {
    await sample();
  } finally {
    running = false;
  }
}

await tick();
if (ONCE) process.exit(0);
// 不要 unref：这个进程靠这个定时器活着，unref 会让它立刻退出。
setInterval(tick, Number.isFinite(INTERVAL) && INTERVAL > 0 ? INTERVAL : 10000);
process.on('SIGTERM', () => process.exit(0));
process.on('SIGINT', () => process.exit(0));
