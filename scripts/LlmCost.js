// LlmCost.js — DSH 会话的 token / 花费统计（dsh-tools 内嵌资源）
// 用法: node LlmCost.js [--price <Pricing.json>] <file> [file...]
//       输出人读表 + 末行 __JSON__{...}
//
// 为什么自己解：session.v4.jsonl.zstd 是多帧 zstd 拼接（每帧一次追加），按 magic
// 28 B5 2F FD 切帧后逐帧解压。DSH 生态现有成本工具没有一家支持这个格式。
//
// token 从哪来：assistant/message 事件的 data.usage
//   { inputTokens, outputTokens, totalTokens, cacheReadTokens }
// 模型从哪来：model/selection 事件 data.provider/data.model，按时间正序切换「当前模型」。
//   只有 message 自带的 source 缺 provider/model，所以必须用 selection 回溯。
var fs = require('fs');
var zlib = require('zlib');
var path = require('path');

var MAGIC = Buffer.from([0x28, 0xB5, 0x2F, 0xFD]);

// ── 参考价（元 / 每百万 token）─────────────────────────────────────────
// 来源：dsh-toolkit cost-dashboard 的 PRICING 表，**不是官方账单**，只作相对比较。
// 峰时段按北京时间 9:00-12:00 与 14:00-18:00；其余算谷时。
// 想用自己的价格：写一个 Pricing.json 传 --price，格式见下。
var PRICING = {
  'deepseek-v4-flash':     { inPeak: 0.66, inOff: 0.33, outPeak: 1.32, outOff: 0.66 },
  'deepseek-v4.1-flash':   { inPeak: 0.66, inOff: 0.33, outPeak: 1.32, outOff: 0.66 },
  'deepseek-v4-pro':       { inPeak: 2.00, inOff: 1.00, outPeak: 8.00, outOff: 4.00 },
  'deepseek-v4.1-pro':     { inPeak: 2.00, inOff: 1.00, outPeak: 8.00, outOff: 4.00 },
  '_default':              { inPeak: 2.00, inOff: 1.00, outPeak: 8.00, outOff: 4.00 }
};
var CACHE_READ_RATIO = 0.10;   // 缓存读按输入价的 10% 计
var CACHE_WRITE_RATIO = 1.25;  // 缓存写按输入价的 125% 计（本机日志暂无此字段）

function loadPrice(p) {
  try {
    var j = JSON.parse(fs.readFileSync(p, 'utf8'));
    for (var k in j) if (typeof j[k] === 'object') PRICING[k] = j[k];
    return true;
  } catch (e) { return false; }
}

function priceOf(model) {
  if (PRICING[model]) return PRICING[model];
  var m = String(model || '').toLowerCase();
  for (var k in PRICING) {
    if (k === '_default') continue;
    if (m.indexOf(k.toLowerCase()) >= 0) return PRICING[k];
  }
  return PRICING['_default'];
}

// 北京时间的小时（用于判峰谷）；机器时区就是本地时区时直接用 getHours
function localHour(ms) {
  var d = new Date(ms);
  return d.getHours();
}
function isPeak(ms) {
  var h = localHour(ms);
  return (h >= 9 && h < 12) || (h >= 14 && h < 18);
}

function fmtSize(n) {
  if (n >= 1048576) return (n / 1048576).toFixed(1) + ' MB';
  if (n >= 1024) return (n / 1024).toFixed(0) + ' KB';
  return n + ' B';
}
function fmtTok(n) {
  if (n >= 1e9) return (n / 1e9).toFixed(2) + 'G';
  if (n >= 1e6) return (n / 1e6).toFixed(2) + 'M';
  if (n >= 1e3) return (n / 1e3).toFixed(1) + 'K';
  return String(n);
}
function fmtYuan(v) {
  if (v >= 100) return v.toFixed(1);
  if (v >= 1) return v.toFixed(2);
  return v.toFixed(4);
}
function ymd(ms) {
  var d = new Date(ms);
  function p(x) { return (x < 10 ? '0' : '') + x; }
  return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate());
}

function scan(file) {
  var t0 = Date.now();
  var buf;
  try { buf = fs.readFileSync(file); } catch (e) { return { file: file, ok: false, error: '读失败: ' + e.message }; }
  if (buf.length < 6) return { file: file, ok: false, error: '文件太小' };

  var idx = [], i = 0;
  while ((i = buf.indexOf(MAGIC, i)) >= 0) { idx.push(i); i += 4; }
  if (idx.length === 0) {
    try { buf = zlib.zstdDecompressSync(buf); idx = [0]; }
    catch (e) { return { file: file, ok: false, error: '不是 zstd（找不到帧头）' }; }
  }

  var parts = [];
  for (var k = 0; k < idx.length; k++) {
    var s = idx[k], e = (k + 1 < idx.length) ? idx[k + 1] : buf.length;
    try { parts.push(zlib.zstdDecompressSync(buf.subarray(s, e)).toString('utf8')); }
    catch (err) { /* 坏帧跳过 */ }
  }

  var cur = '?';          // 当前模型
  var byModel = {};       // model -> {in,out,cacheRead,cacheWrite,calls,peakIn,peakOut,offIn,offOut}
  var byDay = {};         // yyyy-mm-dd -> {in,out,cacheRead,calls,yuan}
  var tot = { in: 0, out: 0, cacheRead: 0, cacheWrite: 0, calls: 0, yuan: 0 };
  var selCount = 0, msgNoUsage = 0, msgs = 0;

  var lines = parts.join('').split('\n');
  for (var j = 0; j < lines.length; j++) {
    var ln = lines[j];
    if (!ln || ln.length < 2) continue;
    var o;
    try { o = JSON.parse(ln); } catch (e2) { continue; }

    if (o.type === 'model/selection') {
      var d = o.data || {};
      var pv = d.provider || '?', md = d.model || '?';
      cur = (pv === '?' ? '' : pv + '/') + md;
      selCount++;
      continue;
    }
    if (o.type !== 'assistant/message') continue;
    msgs++;
    var u = o.data && o.data.usage;
    if (!u) { msgNoUsage++; continue; }

    var it = u.inputTokens || 0, ot = u.outputTokens || 0;
    var cr = u.cacheReadTokens || 0, cw = u.cacheWriteTokens || 0;
    // 有的模型把 output 算进 total，有的不算；不对 total 做强假设，只用四个分量
    var pr = priceOf(cur.split('/').slice(-1)[0]);
    var peak = isPeak(o.time || Date.now());
    var inUnit = peak ? pr.inPeak : pr.inOff;
    var outUnit = peak ? pr.outPeak : pr.outOff;
    var yuan = (it / 1e6) * inUnit + (ot / 1e6) * outUnit
             + (cr / 1e6) * inUnit * CACHE_READ_RATIO
             + (cw / 1e6) * inUnit * CACHE_WRITE_RATIO;

    if (!byModel[cur]) byModel[cur] = { in: 0, out: 0, cacheRead: 0, cacheWrite: 0, calls: 0, yuan: 0, peakCalls: 0, offCalls: 0 };
    var g = byModel[cur];
    g.in += it; g.out += ot; g.cacheRead += cr; g.cacheWrite += cw; g.calls++; g.yuan += yuan;
    if (peak) g.peakCalls++; else g.offCalls++;

    var day = ymd(o.time || Date.now());
    if (!byDay[day]) byDay[day] = { in: 0, out: 0, cacheRead: 0, calls: 0, yuan: 0 };
    var dd = byDay[day];
    dd.in += it; dd.out += ot; dd.cacheRead += cr; dd.calls++; dd.yuan += yuan;

    tot.in += it; tot.out += ot; tot.cacheRead += cr; tot.cacheWrite += cw; tot.calls++; tot.yuan += yuan;
  }

  return {
    file: file, ok: true, bytes: buf.length, frames: idx.length,
    msgs: msgs, msgNoUsage: msgNoUsage, selections: selCount,
    byModel: byModel, byDay: byDay, total: tot, ms: Date.now() - t0
  };
}

// ── 参数 ────────────────────────────────────────────────────────────
var argv = process.argv.slice(2);
var priceFile = null, files = [];
for (var a = 0; a < argv.length; a++) {
  if (argv[a] === '--price') { priceFile = argv[++a]; continue; }
  files.push(argv[a]);
}
if (priceFile) loadPrice(priceFile);
if (files.length === 0) {
  console.log('用法: node LlmCost.js [--price Pricing.json] <会话文件> [更多文件...]');
  process.exit(1);
}

// ── 汇总 ────────────────────────────────────────────────────────────
var agg = {};            // model -> 各字段累加
var days = {};           // day -> 累加
var grand = { in: 0, out: 0, cacheRead: 0, cacheWrite: 0, calls: 0, yuan: 0 };
var items = [], totalBytes = 0, totalFrames = 0, noUsage = 0;

for (var f = 0; f < files.length; f++) {
  var r = scan(files[f]);
  items.push({ file: files[f], ok: r.ok, error: r.error, bytes: r.bytes, total: r.total, ms: r.ms });
  if (!r.ok) { console.log('  [跳过] ' + path.basename(path.dirname(files[f])) + '  ' + r.error); continue; }
  totalBytes += r.bytes; totalFrames += r.frames; noUsage += r.msgNoUsage;

  for (var m in r.byModel) {
    if (!agg[m]) agg[m] = { in: 0, out: 0, cacheRead: 0, cacheWrite: 0, calls: 0, yuan: 0 };
    var tgt = agg[m], src = r.byModel[m];
    tgt.in += src.in; tgt.out += src.out; tgt.cacheRead += src.cacheRead; tgt.cacheWrite += src.cacheWrite;
    tgt.calls += src.calls; tgt.yuan += src.yuan;
  }
  for (var d in r.byDay) {
    if (!days[d]) days[d] = { in: 0, out: 0, cacheRead: 0, calls: 0, yuan: 0 };
    var td = days[d], sd = r.byDay[d];
    td.in += sd.in; td.out += sd.out; td.cacheRead += sd.cacheRead; td.calls += sd.calls; td.yuan += sd.yuan;
  }
  grand.in += r.total.in; grand.out += r.total.out; grand.cacheRead += r.total.cacheRead;
  grand.cacheWrite += r.total.cacheWrite; grand.calls += r.total.calls; grand.yuan += r.total.yuan;
}

// ── 打印 ────────────────────────────────────────────────────────────
function pad(s, w) { s = String(s); while (s.length < w) s += ' '; return s; }
function padL(s, w) { s = String(s); while (s.length < w) s = ' ' + s; return s; }
// 中文按 2 宽度算
function dw(s) {
  var n = 0;
  for (var i = 0; i < s.length; i++) n += s.charCodeAt(i) > 255 ? 2 : 1;
  return n;
}
function fit(s, w) {
  s = String(s);
  if (dw(s) > w) { while (dw(s) > w - 1 && s.length > 0) s = s.slice(0, -1); s += '…'; }
  while (dw(s) < w) s += ' ';
  return s;
}
function fitL(s, w) { var t = fit(s, w); return padL(t, w); }

console.log('  ── 按模型 ─────────────────────────────────────────────────────────────');
console.log('  ' + fit('模型', 34) + fitL('调用', 6) + fitL('输入', 9) + fitL('输出', 9) + fitL('缓存读', 9) + fitL('命中率', 8) + fitL('元', 9));
for (var k in agg) {
  var g = agg[k];
  var hit = g.in + g.cacheRead > 0 ? (g.cacheRead / (g.in + g.cacheRead) * 100) : 0;
  var nm = (k === '?') ? '(会话开头未标 model/selection)' : k;
  console.log('  ' + fit(nm, 33) + ' ' + fitL(g.calls, 6) + fitL(fmtTok(g.in), 9) + fitL(fmtTok(g.out), 9)
    + fitL(fmtTok(g.cacheRead), 9) + fitL(hit.toFixed(1) + '%', 8) + fitL(fmtYuan(g.yuan), 9));
}

console.log('  ── 按天 ───────────────────────────────────────────────────────────────');
var dayKeys = Object.keys(days).sort();
for (var di = 0; di < dayKeys.length; di++) {
  var dk = dayKeys[di], dv = days[dk];
  var dHit = dv.in + dv.cacheRead > 0 ? (dv.cacheRead / (dv.in + dv.cacheRead) * 100) : 0;
  console.log('  ' + fit(dk, 12) + fitL(dv.calls, 6) + fitL(fmtTok(dv.in), 9) + fitL(fmtTok(dv.out), 9)
    + fitL(fmtTok(dv.cacheRead), 9) + fitL(dHit.toFixed(1) + '%', 8) + fitL(fmtYuan(dv.yuan), 9));
}

var hitAll = grand.in + grand.cacheRead > 0 ? (grand.cacheRead / (grand.in + grand.cacheRead) * 100) : 0;
console.log('  ────────────────────────────────────────────────────────────────────');
console.log('  合计 会话 ' + files.length + ' 个 / ' + fmtSize(totalBytes) + ' / ' + totalFrames + ' 帧');
console.log('       调用 ' + grand.calls + ' 次 / 输入 ' + fmtTok(grand.in) + ' / 输出 ' + fmtTok(grand.out)
  + ' / 缓存读 ' + fmtTok(grand.cacheRead) + ' / 缓存命中 ' + hitAll.toFixed(1) + '%');
console.log('       参考花费 ¥' + fmtYuan(grand.yuan) + '（价格来自 dsh-toolkit 参考表，非官方账单）');
if (noUsage > 0) console.log('       ' + noUsage + ' 条 assistant/message 没有 usage 字段（旧日志或流式中断）');

process.stdout.write('__JSON__' + JSON.stringify({
  count: files.length, bytes: totalBytes, frames: totalFrames,
  total: grand, byModel: agg, byDay: days, noUsage: noUsage, items: items
}) + '\n');
