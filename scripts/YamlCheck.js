// YamlCheck.js — cordis.patch.yml 合法性 + 结构体检（dsh-tools 内嵌资源）
// 用法: node YamlCheck.js <patch.yml>  →  一行 JSON
// 为什么这么做：DSH 的 patch 用 !!js 自定义标签，普通 yaml.load 会直接抛
// "unknown tag"。这里注册一个 scalar 类型把它当字符串，才能真解析。
// 判据来源：dsh-toolkit 的 guardian「profile 配置可解析」一项（对应 DSH #649/#1719）。
var fs = require('fs');
var path = require('path');

function out(o) {
  process.stdout.write(JSON.stringify(o));
  process.exit(0);
}

var file = process.argv[2];
if (!file) out({ ok: false, error: '用法: node YamlCheck.js <patch.yml>' });

// js-yaml 从 profile 里找（DSH 自己装的那份，别另装）
var home = process.env.USERPROFILE || process.env.HOME || '';
var cands = [
  process.env.DSH_PROFILE_MODULES,
  path.join(home, '.dsh', 'profiles', 'desktop', 'node_modules', 'js-yaml'),
  path.join(home, '.dsh', 'profiles', 'web', 'node_modules', 'js-yaml'),
  path.join(home, '.dsh', 'profiles', 'acp', 'node_modules', 'js-yaml'),
  path.join(path.dirname(file), 'node_modules', 'js-yaml')
].filter(Boolean);

var yamlDir = null;
for (var i = 0; i < cands.length; i++) {
  try {
    if (fs.existsSync(path.join(cands[i], 'package.json'))) { yamlDir = cands[i]; break; }
  } catch (e) { /* ignore */ }
}
if (!yamlDir) out({ ok: false, error: '找不到 js-yaml（profile 未安装依赖，配置仍可能有效）' });

var yaml;
try { yaml = require(yamlDir); } catch (e) { out({ ok: false, error: '加载 js-yaml 失败: ' + e.message }); }

var text;
try { text = fs.readFileSync(file, 'utf8'); } catch (e) { out({ ok: false, error: '读文件失败: ' + e.message }); }

var T = new yaml.Type('tag:yaml.org,2002:js', { kind: 'scalar', construct: function (d) { return String(d); } });
var schema = yaml.DEFAULT_SCHEMA.extend([T]);

var doc;
try { doc = yaml.load(text, { schema: schema }); }
catch (e) {
  var where = '';
  if (e.mark && typeof e.mark.line === 'number') where = ' 第' + (e.mark.line + 1) + '行';
  out({ ok: false, error: 'YAML 语法错误' + where + ': ' + (e.reason || e.message) });
}

if (doc === null || doc === undefined) out({ ok: false, error: '文件解析为空（顶层是 null）' });
var rows = Array.isArray(doc) ? doc : [doc];

var ids = [];
var presets = [];
var bad = [];
for (var k = 0; k < rows.length; k++) {
  var r = rows[k];
  if (!r || typeof r !== 'object') { bad.push('第 ' + (k + 1) + ' 行不是对象'); continue; }
  if (r.id) ids.push(String(r.id));
  if (r.name === '@deepseek-ai/dsh-agent-preset') {
    var cfg = r.config || {};
    presets.push({
      id: cfg.id || r.id || '',
      order: cfg.order === undefined ? null : cfg.order,
      plugins: Array.isArray(cfg.plugins) ? cfg.plugins.length : 0,
      personaPrefix: cfg.plugins && cfg.plugins[0] && cfg.plugins[0].config && typeof cfg.plugins[0].config.prefix === 'string'
        ? cfg.plugins[0].config.prefix.length : 0
    });
  }
  if (r.insert && !Array.isArray(r.insert)) bad.push('第 ' + (k + 1) + ' 行 insert 不是数组');
}

// 同 id 多次出现 = 覆盖关系（后面的赢），要报出来
var seen = {}, dup = [];
for (var m = 0; m < ids.length; m++) {
  if (seen[ids[m]]) dup.push(ids[m]); else seen[ids[m]] = 1;
}

var result = {
  ok: bad.length === 0,
  file: file,
  bytes: Buffer.byteLength(text, 'utf8'),
  lines: text.split('\n').length,
  entries: rows.length,
  ids: ids.length,
  duplicates: dup,
  presets: presets,
  jsTags: (text.match(/!!js/g) || []).length,
  warnings: bad
};

// 人读 + 机器读两段：C# 只找 __JSON__ 那一行
var L = [];
L.push('  YAML 可解析    ' + (result.ok ? '是' : '否'));
L.push('  文件           ' + result.bytes + ' B / ' + result.lines + ' 行');
L.push('  顶层条目       ' + result.entries + ' 条（id ' + result.ids + ' 个）');
L.push('  !!js 表达式     ' + result.jsTags + ' 个');
if (dup.length) L.push('  重复 id（后者覆盖） ' + dup.join(', '));
if (presets.length === 0) L.push('  agent preset   （无 preset 声明）');
for (var q = 0; q < presets.length; q++) {
  var pz = presets[q];
  L.push('  agent preset   id=' + pz.id + ' order=' + pz.order + ' plugins=' + pz.plugins + ' prefix=' + pz.personaPrefix + ' 字符');
}
for (var w = 0; w < bad.length; w++) L.push('  [问题] ' + bad[w]);
process.stdout.write(L.join('\n') + '\n__JSON__' + JSON.stringify(result) + '\n');
process.exit(0);
