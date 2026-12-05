// SessionCheck.js — DSH 会话日志体检（dsh-tools 内嵌资源）
// 用法: node SessionCheck.js <file> [file...]   → 每个文件一行摘要 + 末行 __JSON__{...}
//
// 为什么要自己解：DSH 的 session.v4.jsonl.zstd 是**多帧 zstd 拼接**（每帧一次追加），
// 不是单个压缩流，标准 zstd 工具解不开整份。唯一解是按 magic 28 B5 2F FD 切帧，
// 逐帧解压后拼成 JSONL。调研过 DSH 生态现有的成本/统计工具，没有一家支持这个格式。
var fs = require('fs');
var zlib = require('zlib');
var path = require('path');

var MAGIC = Buffer.from([0x28, 0xB5, 0x2F, 0xFD]);

function fmtSize(n) {
  if (n >= 1048576) return (n / 1048576).toFixed(1) + ' MB';
  if (n >= 1024) return (n / 1024).toFixed(0) + ' KB';
  return n + ' B';
}

function scan(file) {
  var t0 = Date.now();
  var buf;
  try { buf = fs.readFileSync(file); } catch (e) { return { file: file, ok: false, error: '读失败: ' + e.message }; }
  if (buf.length < 6) return { file: file, ok: false, error: '文件太小' };

  var idx = [], i = 0;
  while ((i = buf.indexOf(MAGIC, i)) >= 0) { idx.push(i); i += 4; }
  if (idx.length === 0) {
    // 兜底：可能是单帧无 magic 的普通 zstd
    try { buf = zlib.zstdDecompressSync(buf); idx = [0]; } catch (e) { return { file: file, ok: false, error: '不是 zstd（找不到帧头）' }; }
  }

  var parts = [];
  for (var k = 0; k < idx.length; k++) {
    var s = idx[k], e = (k + 1 < idx.length) ? idx[k + 1] : buf.length;
    try { parts.push(zlib.zstdDecompressSync(buf.subarray(s, e)).toString('utf8')); } catch (err) { /* 坏帧跳过 */ }
  }
  var text = parts.join('');
  var lines = text.split('\n');

  var c = {
    events: 0, userMsgs: 0, asstMsgs: 0, toolCalls: 0, toolResults: 0,
    compactions: 0, summaries: 0, retries: 0, subagents: 0, jobs: 0,
    turns: 0, steps: 0, badLines: 0, sessionId: '', cwd: '', tsFirst: 0, tsLast: 0
  };
  for (var j = 0; j < lines.length; j++) {
    var ln = lines[j];
    if (!ln || ln.length < 2) continue;
    var o;
    try { o = JSON.parse(ln); } catch (e2) { c.badLines++; continue; }
    c.events++;
    var t = o.type || '';
    if (t === 'session') { c.sessionId = o.id || ''; c.cwd = o.cwd || ''; }
    else if (t === 'user/message') c.userMsgs++;
    else if (t === 'assistant/message') c.asstMsgs++;
    else if (t === 'tool/call') c.toolCalls++;
    else if (t === 'tool/result') c.toolResults++;
    else if (t === 'compaction/start') c.compactions++;
    else if (t === 'compaction/summary') c.summaries++;
    else if (t === 'llm/retry') c.retries++;
    else if (t === 'subagent/catalog') c.subagents++;
    else if (t === 'job/registered') c.jobs++;
    else if (t === 'turn/start') c.turns++;
    else if (t === 'step/start') c.steps++;
    if (typeof o.time === 'number') { if (!c.tsFirst || o.time < c.tsFirst) c.tsFirst = o.time; if (o.time > c.tsLast) c.tsLast = o.time; }
  }

  var mins = (c.tsFirst && c.tsLast) ? Math.round((c.tsLast - c.tsFirst) / 60000) : 0;
  return {
    file: file, ok: true, bytes: buf.length, frames: idx.length,
    events: c.events, userMsgs: c.userMsgs, asstMsgs: c.asstMsgs,
    toolCalls: c.toolCalls, toolResults: c.toolResults,
    compactions: c.compactions, summaries: c.summaries,
    retries: c.retries, subagents: c.subagents, jobs: c.jobs,
    turns: c.turns, steps: c.steps, badLines: c.badLines,
    minutes: mins, cwd: c.cwd, sessionId: c.sessionId,
    mtime: fs.statSync(file).mtime.toISOString(), ms: Date.now() - t0
  };
}

// ── 反模式判据（借鉴 codeburn / claude-doctor 的思路，阈值按本机实测调整）──
function smell(r) {
  var s = [];
  if (r.retries >= 5) s.push('重试 ' + r.retries + ' 次（模型/网络抖动，看看是不是路由问题）');
  if (r.compactions >= 300) s.push('压缩 ' + r.compactions + ' 次（上下文反复打满，该拆会话）');
  // 差 1 是正常态（最后一次 tool/call 的结果落在下一帧，或会话被中断在调用中间）
  if (r.toolCalls - r.toolResults >= 2) s.push('工具调用 ' + r.toolCalls + ' 但结果只有 ' + r.toolResults + '（有中断/失败）');
  if (r.badLines > 0) s.push('坏行 ' + r.badLines + ' 条（JSON 解析失败）');
  if (r.userMsgs > 0 && r.asstMsgs > 0 && r.userMsgs > r.asstMsgs * 3) s.push('用户消息远多于助手（在反复催/纠正）');
  return s;
}

var files = process.argv.slice(2);
var out = [], total = { bytes: 0, events: 0, toolCalls: 0, compactions: 0, retries: 0, frames: 0 };

for (var f = 0; f < files.length; f++) {
  var r = scan(files[f]);
  out.push(r);
  if (!r.ok) { console.log('  [跳过] ' + path.basename(path.dirname(files[f])) + '  ' + r.error); continue; }
  var name = path.basename(path.dirname(files[f]));
  if (name.length > 40) name = '…' + name.slice(-39);
  var dur = r.minutes >= 60 ? (r.minutes / 60).toFixed(1) + 'h' : r.minutes + 'm';
  console.log('  ' + (fmtSize(r.bytes) + '        ').slice(0, 9)
    + (r.frames + '帧').padEnd(7)
    + ('U' + r.userMsgs).padEnd(7)
    + ('A' + r.asstMsgs).padEnd(7)
    + ('T' + r.toolCalls).padEnd(7)
    + ('压' + r.compactions).padEnd(7)
    + ('重' + r.retries).padEnd(6)
    + dur.padEnd(7)
    + name);
  var sm = smell(r);
  for (var q = 0; q < sm.length; q++) console.log('         [提示] ' + sm[q]);
  total.bytes += r.bytes; total.events += r.events; total.toolCalls += r.toolCalls;
  total.compactions += r.compactions; total.retries += r.retries; total.frames += r.frames;
}

console.log('  ── 合计：' + files.length + ' 个会话 / ' + fmtSize(total.bytes) + ' / ' + total.frames + ' 帧 / '
  + total.events + ' 事件 / 工具调用 ' + total.toolCalls + ' / 压缩 ' + total.compactions + ' / 重试 ' + total.retries);
process.stdout.write('__JSON__' + JSON.stringify({ count: files.length, total: total, items: out }) + '\n');
