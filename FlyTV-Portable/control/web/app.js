'use strict';

const $ = (s) => document.querySelector(s);
const enc = encodeURIComponent;

let checkState = {};

/* ---------- 基础 ---------- */
async function api(path, body, timeoutMs) {
  const opts = body
    ? { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) }
    : {};
  let timer = null;
  if (timeoutMs) {
    const ac = new AbortController();
    opts.signal = ac.signal;
    timer = setTimeout(() => ac.abort(), timeoutMs);
  }
  try {
    const r = await fetch(path, opts);
    const t = await r.text();
    try { return JSON.parse(t); } catch (e) { return { error: t }; }
  } finally { if (timer) clearTimeout(timer); }
}

function toast(msg) {
  let el = document.querySelector('.toast');
  if (!el) { el = document.createElement('div'); el.className = 'toast'; document.body.appendChild(el); }
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(el._t);
  el._t = setTimeout(() => el.classList.remove('show'), 2400);
}

/* ---------- 状态 ----------
   点播页是 iframe 内嵌的原版界面。只有引擎地址真的变化才改写 src，
   否则每轮健康检查都会导致整页重新加载。 */
let frameUrl = 'http://127.0.0.1:9978/web?site=%E5%BB%BA%E5%AE%89%E9%87%87%E9%9B%86';
let healthBusy = false;
let offlineRounds = 0;

/** 控制台进程被结束、或端口顺延到别的号时，扫描 9988~9999 找回新实例。 */
async function findConsole() {
  const host = (location.protocol.indexOf('http') === 0 && location.hostname)
    ? location.hostname : '127.0.0.1';
  const ports = [];
  for (let p = 9988; p <= 9999; p++) ports.push(p);
  const hits = await Promise.all(ports.map(async (p) => {
    const ac = new AbortController();
    const t = setTimeout(() => ac.abort(), 900);
    try {
      const r = await fetch('http://' + host + ':' + p + '/api/ping',
        { signal: ac.signal, cache: 'no-store' });
      if (!r.ok) return 0;
      const d = await r.json();
      return d && d.app === 'flytv-control' ? p : 0;
    } catch (e) { return 0; }
    finally { clearTimeout(t); }
  }));
  return hits.find((p) => p > 0) || 0;
}

async function refreshHealth(loop) {
  if (healthBusy) { if (loop) setTimeout(() => refreshHealth(true), 4000); return; }
  healthBusy = true;
  try {
    const h = await api('/api/health', null, 4000);
    if (!h || typeof h.engine !== 'boolean') throw new Error('bad health');
    offlineRounds = 0;
    const dot = $('#statusDot');
    if (h.engine) {
      dot.className = 'dot on';
      $('#statusText').textContent = `引擎运行中 · ${h.siteCount || 0} 个点播站点`;
      const base = 'http://127.0.0.1:' + (h.enginePort || 9978) + '/web';
      const want = h.entrySite ? base + '?site=' + enc(h.entrySite) : base;
      const f = $('#vodFrame');
      if (f && want !== frameUrl) {
        frameUrl = want;
        f.setAttribute('src', want);
      }
    } else {
      dot.className = 'dot off';
      $('#statusText').textContent = '引擎未响应，正在启动…';
    }
  } catch (e) {
    offlineRounds++;
    $('#statusDot').className = 'dot off';
    $('#statusText').textContent = '控制台未响应 · 正在尝试恢复…';
    const found = await findConsole();
    if (found) {
      if (location.protocol.indexOf('http') === 0 && Number(location.port) === found) {
        offlineRounds = 0;
        $('#statusText').textContent = '控制台已恢复，正在重连…';
      } else {
        location.replace('http://' + (location.hostname || '127.0.0.1') + ':' + found
          + location.pathname + location.search);
        return;
      }
    } else if (offlineRounds >= 2) {
      $('#statusText').textContent = '控制台未运行 · 请双击桌面「FlyTV 影视」';
    }
  } finally {
    healthBusy = false;
    if (loop) setTimeout(() => refreshHealth(true), 4000);
  }
}

/* ---------- 标签 ---------- */
document.querySelectorAll('.tab').forEach((btn) => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tab').forEach((b) => b.classList.remove('active'));
    document.querySelectorAll('.pane').forEach((p) => p.classList.remove('active'));
    btn.classList.add('active');
    $('#pane-' + btn.dataset.tab).classList.add('active');
    if (btn.dataset.tab === 'src') { loadVod(); loadRecommended(); loadAbout(); }
  });
});

/* ---------- 点播源 ---------- */
async function loadVod() {
  const d = await api('/api/vod/configs');
  const box = $('#vodList');
  if (d.error) { box.innerHTML = `<div class="muted">${esc(d.error)}</div>`; return; }
  const list = d.configs || [];
  box.innerHTML = list.length ? list.map((c) => {
    const chk = checkState[c.url];
    const mark = chk ? (chk.ok
      ? `<span class="badge on">检测 ${chk.siteCount} 站点</span>`
      : '<span class="badge">检测不可用</span>') : '';
    return `
    <div class="item ${c.active ? 'active' : ''}">
      <div class="meta">
        <div class="name">${esc(c.name || c.url)}</div>
        <div class="url">${esc(c.url)}</div>
      </div>
      ${mark}
      ${c.active
        ? `<span class="badge on">使用中 · ${d.siteCount || 0} 站点</span>`
        : `<button class="ghost" data-url="${esc(c.url)}">切换</button>`}
      <button class="danger" data-del="${esc(c.url)}">删除</button>
    </div>`;
  }).join('') : '<div class="muted">还没有点播源，点上方「添加推荐源」或自行添加</div>';

  box.querySelectorAll('[data-url]').forEach((b) => b.addEventListener('click', async () => {
    toast('正在切换…');
    const r = await api('/api/vod/select?url=' + enc(b.dataset.url));
    toast(r.error ? r.error : `已切换，共 ${r.siteCount || 0} 个站点`);
    loadVod(); refreshHealth(false);
  }));
  box.querySelectorAll('[data-del]').forEach((b) => b.addEventListener('click', async () => {
    await api('/api/vod/delete?url=' + enc(b.dataset.del));
    toast('已删除');
    loadVod(); loadRecommended();
  }));
}

/* ---------- 推荐源（只读清单，用户点添加才写入） ---------- */
async function loadRecommended() {
  const d = await api('/api/vod/recommended');
  const box = $('#recList');
  if (!box) return;
  box.innerHTML = (d.items || []).map((r) => `
    <div class="item">
      <div class="meta">
        <div class="name">${esc(r.name)}</div>
        <div class="url">${esc(r.url)}</div>
      </div>
      ${r.added ? '<span class="badge on">已添加</span>' : `<button class="ghost" data-rec="${esc(r.url)}">添加</button>`}
    </div>`).join('');
  box.querySelectorAll('[data-rec]').forEach((b) => b.addEventListener('click', async () => {
    await api('/api/vod/recommended/add?url=' + enc(b.dataset.rec));
    await loadVod(); await loadRecommended();
    toast('已添加到点播源列表');
  }));
}

$('#btnRecommended').addEventListener('click', async () => {
  const r = await api('/api/vod/recommended/add', {});
  toast(`已添加 ${r.added || 0} 个推荐源`);
  loadVod(); loadRecommended();
});

/* ---------- PC 可用源（实时实测筛选） ---------- */
$('#btnPcFilter').addEventListener('click', async () => {
  const btn = $('#btnPcFilter');
  btn.disabled = true;
  toast('正在逐个实测采集站，约 10~40 秒…');
  try {
    const r = await api('/api/vod/pc-filter', {});
    const rows = [...(r.kept || []), ...(r.dropped || [])].map((x) => `
      <div class="item">
        <div class="meta"><div class="name">${esc(x.name || x.key)}</div></div>
        <span class="badge ${x.ok ? 'on' : ''}">${esc(x.reason || '')}</span>
      </div>`).join('');
    $('#pcResult').innerHTML = r.ok
      ? `<div class="muted" style="margin-top:12px">实测 ${r.checked} 个采集站，保留 ${(r.kept || []).length} 个直连站点；已切换，可随时切回或删除。</div>
         <div class="list" style="margin-top:8px">${rows}</div>
         <div class="muted">配置文件：${esc(r.file || '')}</div>`
      : `<div class="muted" style="margin-top:12px">生成失败：${esc(r.error || '未找到可用站点')}</div>
         <div class="list" style="margin-top:8px">${rows}</div>`;
    toast(r.ok ? `已保留 ${(r.kept || []).length} 个直连站点并切换` : '未找到可用站点');
    loadVod(); loadRecommended(); refreshHealth(false);
  } catch (e) {
    toast('生成失败：' + (e.message || e));
  } finally { btn.disabled = false; }
});

$('#btnCheck').addEventListener('click', async () => {
  toast('正在逐个检测，稍候…');
  const r = await api('/api/vod/check', {});
  checkState = {};
  (r.results || []).forEach((x) => { checkState[x.url] = x; });
  const rows = (r.results || []).map((x) => `
    <div class="item">
      <div class="meta"><div class="url">${esc(x.url)}</div></div>
      ${x.ok ? `<span class="badge on">${x.siteCount} 站点</span>` : '<span class="badge">加载失败</span>'}
    </div>`).join('');
  $('#checkResult').innerHTML = rows
    ? `<div class="list" style="margin-top:12px">${rows}</div><div class="muted">已恢复原配置：${esc(r.restored || '')}</div>`
    : `<div class="muted">检测失败：${esc(r.error || '没有可检测的源')}</div>`;
  loadVod();
  toast('检测完成，已恢复原配置');
});

$('#btnVodAdd').addEventListener('click', async () => {
  const url = $('#vodUrl').value.trim();
  if (!url) return toast('请填写点播源地址');
  await api('/api/vod/add?url=' + enc(url) + '&name=' + enc($('#vodName').value.trim()));
  const r = await api('/api/vod/select?url=' + enc(url));
  toast(r.error ? r.error : `已添加并切换（${r.siteCount || 0} 站点）`);
  $('#vodUrl').value = ''; $('#vodName').value = '';
  loadVod(); refreshHealth(false);
});

/* ---------- 运行信息 ---------- */
async function loadAbout() {
  const d = await api('/api/about');
  $('#about').innerHTML = `
    <dt>引擎版本</dt><dd>${esc(d.engineVersion || '未知')}</dd>
    <dt>控制台版本</dt><dd>${esc(d.consoleVersion || '')}</dd>
    <dt>安装目录</dt><dd>${esc(d.installRoot || '')}</dd>
    <dt>数据目录</dt><dd>${esc(d.dataDir || '')}</dd>
    <dt>更新建议</dt><dd>${esc(d.guide || '')} · <a href="${d.releasePage}" target="_blank" style="color:#a5b4fc">打开 GitHub Release</a></dd>`;
}

/* ---------- 引擎操作 ---------- */
$('#btnRestart').addEventListener('click', async () => {
  toast('正在重启引擎…');
  await api('/api/engine/restart', {});
  setTimeout(() => {
    const f = $('#vodFrame');
    if (f) f.setAttribute('src', frameUrl);
    refreshHealth(false);
    toast('引擎已重启');
  }, 4000);
});
$('#btnStop').addEventListener('click', async () => {
  if (!confirm('停止引擎后点播将不可用，确定？')) return;
  await api('/api/engine/stop', {});
  toast('引擎已停止，重新打开桌面快捷方式即可恢复');
  setTimeout(() => refreshHealth(false), 1200);
});

/* ---------- 工具 ---------- */
function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (m) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[m]));
}

/* ---------- 启动 ---------- */
(async function boot() {
  frameUrl = $('#vodFrame').getAttribute('src') || frameUrl;
  refreshHealth(true);
  try { await loadVod(); await loadRecommended(); } catch (e) { /* 离线时保留状态提示 */ }
  const tab = new URLSearchParams(location.search).get('tab');
  if (tab) {
    const btn = document.querySelector(`.tab[data-tab="${tab}"]`);
    if (btn) btn.click();
  }
})();
