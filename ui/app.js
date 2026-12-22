/* Git Ref Manager 1.3 前端（ui-kit 4.0）
 * 本地同步：填好就自動驗證＋自動預覽；改任何條件預覽就作廢重算；執行時用預覽的 plan（後端再鎖 SHA）。
 * 所有工作都在後端背景子行程跑，這裡只輪詢狀態。 */
(function () {
  'use strict';
  var $ = function (s) { return document.querySelector(s); };
  var $$ = function (s) { return Array.prototype.slice.call(document.querySelectorAll(s)); };
  function esc(t) { return String(t == null ? '' : t).replace(/[&<>"']/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]; }); }
  function ic(n, size) { return window.TbIcons ? TbIcons.svg(n, { size: size || 16 }) : ''; }
  function base(p) { p = String(p || '').replace(/[\\/]+$/, ''); var i = Math.max(p.lastIndexOf('\\'), p.lastIndexOf('/')); return i >= 0 ? p.slice(i + 1) || p : p; }
  function normPath(p) { return String(p || '').trim().replace(/[\\/]+/g, '/').replace(/\/+$/, '').toLowerCase(); }
  function short(id) { return id ? String(id).slice(0, 7) : ''; }
  function debounce(fn, ms) { var t = null; var f = function () { var a = arguments; clearTimeout(t); t = setTimeout(function () { fn.apply(null, a); }, ms); }; f.cancel = function () { clearTimeout(t); }; return f; }
  function n(x) { return Number(x) || 0; }
  function fmtN(x) { return n(x).toLocaleString(); }

  function api(path, body) {
    var o = body === undefined ? {} : { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Toolbox-Request': '1' }, body: JSON.stringify(body || {}) };
    return fetch(path, o).then(function (res) {
      return res.text().then(function (t) { var j = null; try { j = JSON.parse(t); } catch (e) { } return { status: res.status, ok: res.ok, json: j, text: t }; });
    });
  }
  function errText(r) { return (r.json && (r.json.error || r.json.message)) || r.text || ('HTTP ' + r.status); }

  /* ================= 頁首：分頁、說明、深淺色 ================= */
  var pages = tbTabs('#pageTabs', { key: 'grm.page' });
  $('#pageTabs').addEventListener('tb-tab-change', function (e) { if (e.detail.id === 'pg-log') loadHistory(); });
  $('#helpBtn').onclick = function () {
    var cur = pages.current();
    $$('[data-help]').forEach(function (u) { u.hidden = u.dataset.help !== cur; });
    $('#helpTitle').textContent = '功能說明：' + ({ 'pg-sync': '本地同步', 'pg-fetch': 'Fetch', 'pg-wt': 'Worktree', 'pg-log': '紀錄' }[cur] || '');
    tbDialog('#dlgHelp').open();
  };
  function syncMode() { var dark = TbTheme.get().resolved === 'dark'; $('#modeBtn').innerHTML = ic(dark ? 'sun' : 'moon'); }
  $('#modeBtn').onclick = function () { TbTheme.set(TbTheme.get().resolved === 'dark' ? 'light' : 'dark'); syncMode(); };
  document.addEventListener('tb-theme-change', syncMode);
  syncMode();

  /* 選資料夾 */
  function dpFetchDir(path, opts) {
    return api('/api/browse', { path: path || '', scan: !!opts.scan, depth: opts.depth || 2, limit: opts.limit || 50 })
      .then(function (r) { return r.json || { error: r.text || '無法讀取' }; });
  }
  document.addEventListener('click', function (e) {
    var b = e.target.closest('[data-browse]'); if (!b) return;
    var input = b.dataset.browse === 'row' ? b.closest('.gr-dstrow').querySelector('input') : $(b.dataset.browse);
    var start = input.value.trim();
    if (start) { var s = start.replace(/[\\/]+$/, ''); var i = Math.max(s.lastIndexOf('\\'), s.lastIndexOf('/')); if (i > 1) start = s.slice(0, i); }
    TbDirPicker.open({ start: start, dirsOnly: b.dataset.dirsOnly === '1', fetchDir: dpFetchDir, recentKey: 'grm.repo' }).then(function (p) {
      if (!p) return;
      input.value = p;
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
  });

  /* ================= 服務狀態＋執行中工作 ================= */
  var ST = { active: null, ok: null, watchers: {} };
  var KIND = { 'sync-apply': '同步', 'sync-preview': '預覽', fetch: 'Fetch', worktree: 'Worktree' };
  function pct(j) { return j && j.total ? Math.min(100, Math.round(j.done * 100 / j.total)) : null; }
  function pollState() {
    api('/api/state').then(function (r) {
      if (!r.json) throw new Error('bad');
      setSvc(true);
      var was = ST.active;
      ST.active = r.json.activeJob || null;
      paintActive();
      if (ST.active && ST.active.kind !== 'sync-preview' && !ST.watchers[ST.active.id]) watchJob(ST.active.id, ST.active.kind);
      if (was && !ST.active) onIdle();
    }).catch(function (e) { if (e && e.message !== 'bad' && !(e instanceof TypeError && /fetch/i.test(e.message))) console.error(e); setSvc(false); }).then(function () {
      setTimeout(pollState, ST.active ? 400 : 1500);
    });
  }
  function setSvc(ok) {
    if (ST.ok === ok) return;
    ST.ok = ok;
    $('#svcDot').className = 'tb-dot ' + (ok ? 'tb-dot--ok' : 'tb-dot--danger');
    $('#svcTxt').textContent = ok ? '服務正常' : '服務沒有回應';
    $('#svc').title = ok ? '背景服務 ' + location.host : '連不到背景服務，請重新啟動工具';
  }
  function paintActive() {
    var a = ST.active, show = a && a.kind !== 'sync-preview';
    $('#runPill').hidden = !show;
    if (show) {
      var p = pct(a);
      $('#runPillTxt').textContent = (KIND[a.kind] || a.kind) + '中' + (p != null ? ' ' + p + '%' : '');
    }
    var applying = a && a.kind === 'sync-apply', fetching = a && a.kind === 'fetch';
    progress('#dockProg', '#dockBar', '#dockProgTxt', applying ? a : null);
    progress('#fetchProg', '#fetchBar', '#fetchProgTxt', fetching ? a : null);
    $('#applyBtn').hidden = applying; $('#stopBtn').hidden = !applying;
    $('#fetchBtn').hidden = fetching; $('#fetchStop').hidden = !fetching;
    var busyOther = a && a.kind !== 'sync-preview';
    $('#previewBtn').disabled = !!busyOther;
    if (busyOther) { Sync.disarm('有其他工作在跑'); $('#applyBtn').disabled = true; } else Sync.paintDock();
    paintFetchBtn(); paintWtBtn();
    if (LOG.sel) { if (a && a.kind !== 'sync-preview' && !LOG.userPicked && LOG.sel !== a.id && pages.current() === 'pg-log') { renderJobs(); pickJob(a.id); } else paintDetailHead(); }
  }
  function progress(box, bar, txt, a) {
    $(box).hidden = !a; if (!a) return;
    var p = pct(a);
    $(bar).style.width = (p == null ? 5 : Math.max(3, p)) + '%';
    $(txt).textContent = (a.phase || '執行中') + (a.total ? '（' + a.done + '／' + a.total + '）' : '');
  }
  $('#runPill').onclick = function () { pages.select('pg-log'); if (ST.active) { LOG.userPicked = false; renderJobs(); pickJob(ST.active.id); } };
  function cancelJob(id) {
    return api('/api/jobs/cancel', { id: id }).then(function (r) { if (!r.ok) tbToast(errText(r), { kind: 'warn' }); });
  }
  $('#stopBtn').onclick = $('#fetchStop').onclick = $('#jdStop').onclick = function () {
    if (!ST.active) return;
    tbConfirm({ title: '停止工作', message: '停止目前的' + (KIND[ST.active.kind] || '工作') + '？已經寫入的 ref 不會還原。', accept: '停止', danger: true })
      .then(function (ok) { if (ok && ST.active) cancelJob(ST.active.id); });
  };

  /* 等工作結束（重整頁面也會從 /api/state 接回來） */
  function watchJob(id, kind) {
    if (ST.watchers[id]) return;
    ST.watchers[id] = true;
    (function tick() {
      api('/api/jobs?id=' + id + '&cursor=2147483647').then(function (r) {
        if (r.status === 404) { finishJob({ id: id, kind: kind, state: 'Interrupted', error: '服務重新啟動，工作中斷' }); return; }
        var j = r.json;
        if (!j || j.state === 'Running') { setTimeout(tick, 400); return; }
        finishJob(j);
      }).catch(function () { setTimeout(tick, 1500); });
    })();
  }
  function finishJob(j) {
    delete ST.watchers[j.id];
    var res = j.result || {};
    if (j.kind === 'sync-apply') {
      if (res.stale || j.error === 'planStale') tbToast('預覽之後 Repo 有變動，這次沒有套用，已重新預覽', { kind: 'warn' });
      else if (j.state === 'Done') tbToast('同步完成：套用 ' + fmtN(res.applied) + ' 筆' + (res.failed && res.failed.length ? '，失敗 ' + res.failed.length + ' 筆' : ''), { kind: res.failed && res.failed.length ? 'warn' : 'ok' });
      else jobEndToast(j);
      Sync.refresh(true);
    } else if (j.kind === 'fetch') {
      if (j.state === 'Done') tbToast('Fetch 完成：' + fmtN(res.targets) + ' 個 Repo' + (res.failed && res.failed.length ? '，失敗 ' + res.failed.length + ' 個' : ''), { kind: res.failed && res.failed.length ? 'warn' : 'ok' });
      else jobEndToast(j);
      Sync.refresh(true); Fetch.validate();
    } else if (j.kind === 'worktree') {
      if (j.state === 'Done') tbToast('已建立 ' + (res.target || 'Worktree'), { kind: 'ok' });
      else jobEndToast(j);
      Wt.check();
    }
    loadHistory();
  }
  function jobEndToast(j) {
    var what = KIND[j.kind] || '工作';
    if (j.state === 'Cancelled') tbToast(what + '已停止', { kind: 'warn' });
    else if (j.state === 'Interrupted') tbToast(what + '中斷：' + (j.error || ''), { kind: 'warn' });
    else tbToast(what + '失敗：' + (j.error || '看紀錄頁的 Log'), { kind: 'danger', action: { label: '看 Log', onClick: function () { pages.select('pg-log'); pickJob(j.id); } } });
  }
  function onIdle() { if (Sync.wantPreview) Sync.schedulePreview(0); }

  /* 送出工作：忙碌時如果只是自動預覽在跑，先停掉預覽再送 */
  function startJob(path, body) {
    return api(path, body).then(function (r) {
      if (r.status === 409 && ST.active && ST.active.kind === 'sync-preview') {
        return cancelJob(ST.active.id).then(function () { return api(path, body); });
      }
      return r;
    }).then(function (r) {
      if (r.status === 409) { tbToast(/SUBINIT/.test(r.text) ? 'Submodule 初始化還在進行，請稍候' : '還有工作在跑，請等它結束', { kind: 'warn' }); return null; }
      if (!r.ok || !r.json || !r.json.jobId) { if (!(r.json && r.json.error === 'planStale')) tbToast(errText(r), { kind: 'danger' }); return r.json && r.json.error === 'planStale' ? r.json : null; }
      ST.active = { id: r.json.jobId, kind: path.indexOf('apply') > 0 ? 'sync-apply' : path.indexOf('fetch') > 0 ? 'fetch' : 'worktree', done: 0, total: 0, phase: '啟動中' };
      paintActive();
      watchJob(r.json.jobId, ST.active.kind);
      return r.json;
    });
  }

  /* ================= 本地同步 ================= */
  var Sync = (function () {
    var src = $('#syncSrc');
    var dsts = [''];          // 目的 Repo 路徑（畫面上的列）
    var val = null;           // 最近一次驗證結果 { src, rows:[{path, summary, sameCommonDir, originMatch}] }
    var valSeq = 0, validating = false;
    var subsAll = [];         // A 的 Submodule [{path, initialized}]
    var subSel = null;        // null＝全選；否則 Set（小寫路徑）
    var pv = null;            // 目前有效的預覽 { jobId, key, body, result, at }
    var pvRun = null;         // 正在跑的預覽 { id, key }
    var pvErr = null, pvTimer = null;
    var armed = null;         // 先按了「預覽完自動開始」：{ key }＝按下當時的條件，改了就取消
    var valTime = null;       // 最近一次驗證花的時間 { wait, repos }
    var api_ = {};

    /* ---- 目的 Repo 列 ---- */
    function rowState(i) {
      var p = dsts[i].trim();
      if (!p) return { st: 'empty', note: '填路徑後自動驗證並預覽' };
      var r = val && val.byPath[normPath(p)];
      if (!r || validating && !r.fresh) return { st: 'busy', note: '驗證中…' };
      if (r.dup) return { st: 'bad', note: '和上面重複' };
      var s = r.summary || {};
      if (!s.ok) return { st: 'bad', note: s.error || '無法讀取' };
      if (r.sameAsSrc) return { st: 'bad', note: '和 A 是同一個資料夾' };
      if (r.sameCommonDir) return { st: 'bad', note: '和 A 是同一個 Repository（worktree），不需要同步' };
      var head = (s.branch || '') + (s.head ? ' · ' + s.head : '');
      if ($('#optOrigin').checked && r.originMatch === false) return { st: 'warn', note: 'origin 是 ' + (s.origin || '（沒有設定）') + '，和 A 不同', force: true };
      return { st: 'ok', note: head + ' · ' + (s.origin ? '同一個 origin' : '沒有 origin') };
    }
    function renderDsts() {
      var ul = $('#dstList');
      if (ul.children.length !== dsts.length) {
        ul.innerHTML = dsts.map(function (d, i) {
          return '<li class="gr-dstrow" data-i="' + i + '"><span class="gr-dstrow__icon"></span>' +
            '<div class="gr-dstrow__main"><div class="tb-input-row"><input class="tb-input tb-input--mono" aria-label="目的 Repo ' + (i + 1) + '" placeholder="目的 Repo 資料夾" spellcheck="false" autocomplete="off">' +
            '<button type="button" class="tb-btn tb-btn--icon" data-browse="row" title="選資料夾" aria-label="選資料夾">' + ic('folder-open') + '</button></div>' +
            '<div class="gr-dstrow__note"></div></div>' +
            '<button type="button" class="tb-btn tb-btn--ghost tb-btn--icon tb-btn--sm" title="移除" aria-label="移除這個目的 Repo" data-del>' + ic('x') + '</button></li>';
        }).join('');
        $$('#dstList input').forEach(function (inp, i) { inp.value = dsts[i]; });
      }
      $$('#dstList .gr-dstrow').forEach(function (li, i) {
        var s = rowState(i);
        li.className = 'gr-dstrow gr-dstrow--' + s.st;
        var icon = { ok: 'circle-check', warn: 'triangle-alert', bad: 'circle-x', busy: 'loader', empty: 'folder-open' }[s.st];
        li.querySelector('.gr-dstrow__icon').innerHTML = TbIcons.svg(icon, { size: 16 }).replace('<svg', s.st === 'busy' ? '<svg class="gr-spin"' : '<svg');
        var note = li.querySelector('.gr-dstrow__note');
        note.className = 'gr-dstrow__note' + (s.st === 'bad' ? ' gr-dstrow__note--bad' : '');
        note.innerHTML = esc(s.note) + (s.force ? ' <span class="tb-badge tb-badge--warn">需要確認</span>' : '');
        li.querySelector('[data-del]').hidden = dsts.length === 1 && !dsts[0];
      });
      var cnt = dsts.filter(function (d) { return d.trim(); }).length;
      $('#dstCount').textContent = cnt + ' 個';
    }
    $('#dstList').addEventListener('input', function (e) {
      var li = e.target.closest('.gr-dstrow'); if (!li) return;
      dsts[+li.dataset.i] = e.target.value;
      changed(true);
    });
    $('#dstList').addEventListener('click', function (e) {
      var b = e.target.closest('[data-del]'); if (!b) return;
      var i = +b.closest('.gr-dstrow').dataset.i;
      dsts.splice(i, 1); if (!dsts.length) dsts.push('');
      $('#dstList').innerHTML = ''; changed(true);
    });
    $('#addDst').onclick = function () {
      dsts.push(''); $('#dstList').innerHTML = ''; renderDsts();
      var ins = $$('#dstList input'); ins[ins.length - 1].focus();
    };

    /* ---- 驗證 ---- */
    var validateSoon = debounce(function (force) { validate(force); }, 450);
    function validate(force) {
      var s = src.value.trim();
      var list = dsts.map(function (d) { return d.trim(); }).filter(Boolean);
      var seq = ++valSeq;
      if (!s) { val = null; validating = false; renderAll(); return Promise.resolve(); }
      validating = true;
      if (val) Object.keys(val.byPath).forEach(function (k) { val.byPath[k].fresh = false; });
      if (val) val.srcFresh = false;
      renderAll();
      var t0 = Date.now();
      return api('/api/validate', { src: s, dstList: list, force: !!force }).then(function (r) {
        if (seq !== valSeq) return;
        validating = false;
        if (!r.json || !r.json.src) { val = { src: { ok: false, error: errText(r) }, byPath: {}, srcFresh: true }; renderAll(); disarm('驗證失敗'); return; }
        var by = {}, seen = {}, srcKey = normPath(s);
        (r.json.dsts || []).forEach(function (d, i) {
          var p = list[i], k = normPath(p);
          var rootKey = d.summary && d.summary.ok ? normPath(d.summary.commonDir) + '|' + normPath(d.summary.path) : k;
          by[k] = { summary: d.summary, sameCommonDir: d.sameCommonDir, originMatch: d.originMatch, fresh: true, dup: !!seen[k] || !!seen[rootKey], sameAsSrc: k === srcKey };
          seen[k] = true; seen[rootKey] = true;
        });
        val = { src: r.json.src, byPath: by, srcFresh: true };
        subsAll = (r.json.src.ok && r.json.src.submodulePaths) || [];
        valTime = { wait: Date.now() - t0, repos: [r.json.src].concat((r.json.dsts || []).map(function (d) { return d.summary; })) };
        renderAll();
        schedulePreview(150);
        if (!previewBody().key) disarm(previewBody().why);
      }).catch(function () { if (seq === valSeq) { validating = false; renderAll(); disarm('驗證失敗'); } });
    }

    function renderSrc() {
      var box = $('#srcInfo'), s = src.value.trim();
      if (!s) { box.innerHTML = '<div class="tb-small tb-muted">填來源 Repo 的資料夾，或按右邊選資料夾。</div>'; return; }
      if (!val || !val.srcFresh) { box.innerHTML = '<div class="gr-repo__ok gr-repo__ok--busy">' + ic('loader').replace('<svg', '<svg class="gr-spin"') + '驗證中…</div>'; return; }
      var a = val.src;
      if (!a.ok) { box.innerHTML = '<div class="gr-repo__ok gr-repo__ok--bad">' + ic('circle-x') + esc(a.error || '無法讀取') + '</div>'; return; }
      var sm = a.submodules || {};
      box.innerHTML = '<div class="gr-repo__ok">' + ic('circle-check') + '可以同步</div><dl class="tb-kv gr-kv">' +
        '<dt>目前分支</dt><dd class="tb-mono">' + esc(a.branch) + (a.head ? ' · ' + esc(a.head) : '') + '</dd>' +
        '<dt>origin</dt><dd class="tb-mono" title="' + esc(a.origin) + '">' + esc(a.origin || '（沒有設定）') + '</dd>' +
        '<dt>origin 分支</dt><dd>' + fmtN(a.originRefs) + ' 個</dd>' +
        '<dt>Submodule</dt><dd>' + (sm.total ? fmtN(sm.total) + ' 個（已初始化 ' + fmtN(sm.initialized) + '）' : '沒有') + '</dd>' +
        (a.dirty ? '<dt>工作目錄</dt><dd>' + fmtN(a.dirty) + ' 個已追蹤的檔案有未提交變更（不影響同步）</dd>' : '') + '</dl>';
    }

    /* ---- Submodule ---- */
    function initSubs() { return subsAll.filter(function (x) { return x.initialized; }); }
    function isSel(p) { return subSel === null || subSel.has(p.toLowerCase()); }
    function selectedSubs() { return initSubs().filter(function (x) { return isSel(x.path); }).map(function (x) { return x.path; }); }
    function goodRows() {
      if (!val || !val.src || !val.src.ok) return [];
      return dsts.map(function (d) { return d.trim(); }).filter(Boolean).filter(function (p) {
        var r = val.byPath[normPath(p)]; return r && r.fresh && !r.dup && !r.sameAsSrc && r.summary && r.summary.ok && !r.sameCommonDir;
      }).map(function (p) { return { path: p, row: val.byPath[normPath(p)] }; });
    }
    function missingIn(path) {
      var k = path.toLowerCase();
      return goodRows().filter(function (g) {
        var list = g.row.summary.submodulePaths || [];
        return !list.some(function (x) { return x.initialized && x.path.toLowerCase() === k; });
      });
    }
    function renderSubsSummary() {
      var t = subsAll.length, ini = initSubs().length, sel = selectedSubs().length;
      $('#subsBtn').disabled = !t || !$('#optRecurse').checked;
      if (!val || !val.src || !val.src.ok) { $('#subsSummary').textContent = '填好 A 之後會列出 Submodule'; return; }
      if (!t) { $('#subsSummary').textContent = 'A 沒有 Submodule'; return; }
      if (!$('#optRecurse').checked) { $('#subsSummary').textContent = '關閉：只同步主 Repo（A 有 ' + t + ' 個 Submodule）'; return; }
      var miss = initSubs().filter(function (x) { return missingIn(x.path).length; }).length;
      $('#subsSummary').innerHTML = '共 ' + t + ' 個：已選 <b>' + sel + '</b>／' + ini + ' 個已初始化' +
        (t - ini ? '，' + (t - ini) + ' 個 A 沒有初始化會略過' : '') + (miss ? '，' + miss + ' 個 B 還沒初始化' : '');
    }
    var dlgSel = null;
    function renderSubsDialog() {
      var q = $('#subsQ').value.trim().toLowerCase();
      var list = subsAll.filter(function (x) { return !q || x.path.toLowerCase().indexOf(q) >= 0; });
      $('#subsList').innerHTML = list.length ? list.map(function (x) {
        var on = dlgSel.has(x.path.toLowerCase());
        var right;
        if (!x.initialized) right = '<span class="tb-badge">A 沒有初始化</span>';
        else {
          var miss = missingIn(x.path);
          right = miss.length ? '<span class="gr-sub__miss"><span class="gr-sub__right">B 未初始化：</span>' + miss.map(function (g) {
            return '<button type="button" class="tb-btn tb-btn--sm tb-btn--ghost" data-init="' + esc(x.path) + '" data-dst="' + esc(g.path) + '" title="從 A 本機複製到 ' + esc(g.path) + '">從 A 初始化到 ' + esc(base(g.path)) + '</button>';
          }).join('') + '</span>' : '';
        }
        return '<li class="gr-sub' + (x.initialized ? '' : ' is-disabled') + '"><label class="tb-check"><input type="checkbox" data-p="' + esc(x.path) + '"' +
          (x.initialized ? (on ? ' checked' : '') : ' disabled') + '><span class="tb-mono">' + esc(x.path) + '</span></label>' + right + '</li>';
      }).join('') : '<li class="tb-small tb-muted">沒有符合的 Submodule</li>';
      var ini = initSubs().length;
      $('#subsFoot').textContent = '共 ' + subsAll.length + ' 個 · 已選 ' + dlgSel.size + '／' + ini + ' 個已初始化' + (subsAll.length - ini ? ' · A 沒有初始化的 ' + (subsAll.length - ini) + ' 個不能選' : '');
    }
    $('#subsBtn').onclick = function () {
      dlgSel = new Set(selectedSubs().map(function (p) { return p.toLowerCase(); }));
      $('#subsQ').value = '';
      renderSubsDialog();
      tbDialog('#dlgSubs').open().then(function (v) {
        if (v !== 'ok') return;
        subSel = dlgSel.size === initSubs().length ? null : new Set(dlgSel);
        changed(false);
      });
    };
    $('#subsQ').addEventListener('input', renderSubsDialog);
    $('#subsList').addEventListener('change', function (e) {
      var p = e.target.dataset.p; if (!p) return;
      if (e.target.checked) dlgSel.add(p.toLowerCase()); else dlgSel.delete(p.toLowerCase());
      renderSubsDialog();
    });
    $('#subsAll').onclick = function () { initSubs().forEach(function (x) { if (!$('#subsQ').value || x.path.toLowerCase().indexOf($('#subsQ').value.trim().toLowerCase()) >= 0) dlgSel.add(x.path.toLowerCase()); }); renderSubsDialog(); };
    $('#subsNone').onclick = function () { dlgSel.clear(); renderSubsDialog(); };
    $('#subsReval').onclick = function () { validate(true).then(function () { if (dlgSel) renderSubsDialog(); }); };
    $('#subsList').addEventListener('click', function (e) {
      var b = e.target.closest('[data-init]'); if (!b) return;
      b.disabled = true; b.innerHTML = ic('loader', 14).replace('<svg', '<svg class="gr-spin"') + '初始化中…';
      var path = b.dataset.init, dst = b.dataset.dst;
      api('/api/submodule/init-from-a', { src: src.value.trim(), dst: dst, path: path }).then(function (r) {
        if (r.json && r.json.ok) { tbToast(r.json.message || ('已在 ' + base(dst) + ' 初始化 ' + path), { kind: 'ok' }); dlgSel.add(path.toLowerCase()); }
        else tbToast((r.json && (r.json.message || r.json.error)) || r.text || '初始化失敗', { kind: 'danger' });
        return validate(true);
      }).then(function () { renderSubsDialog(); });
    });

    /* ---- 預覽 ---- */
    function previewBody() {
      if (!val || !val.src || !val.src.ok || validating) return { why: validating ? '驗證中…' : (src.value.trim() ? 'A 不能用，先修正來源' : '先填來源 Repo') };
      var g = goodRows();
      if (!g.length) return { why: dsts.some(function (d) { return d.trim(); }) ? '沒有可以同步的目的 Repo' : '加一個目的 Repo' };
      var o = $('#optOrigin').checked, h = $('#optHeads').checked;
      if (!o && !h) return { why: '「origin 分支」和「備份 A 的本地分支」至少要開一個' };
      var body = { src: src.value.trim(), dstList: g.map(function (x) { return x.path; }), includeOrigin: o, includeHeads: h,
        headsPrefix: $('#optHeadsPrefix').value.trim(), recurse: $('#optRecurse').checked, overwrite: $('#optOverwrite').checked };
      if (body.recurse && subsAll.length) body.submodules = selectedSubs();
      return { body: body, key: JSON.stringify(body) };
    }
    function schedulePreview(delay) {
      clearTimeout(pvTimer);
      var b = previewBody();
      if (pv && b.key && pv.key === b.key) { api_.wantPreview = false; renderPreview(); settleArmed(); return; }
      pv = null; pvErr = null;
      renderPreview();
      if (!b.key) return;
      pvTimer = setTimeout(runPreview, delay == null ? 500 : delay);
    }
    function runPreview() {
      var b = previewBody();
      if (!b.key) { renderPreview(); return; }
      if (pvRun && pvRun.key === b.key) return;
      if (ST.active && ST.active.kind !== 'sync-preview') { api_.wantPreview = true; renderPreview(); return; }
      api_.wantPreview = false;
      var at = Date.now();
      var go = function () {
        return api('/api/sync/preview', b.body).then(function (r) {
          if (r.status === 409) { api_.wantPreview = true; setTimeout(function () { if (api_.wantPreview && !(ST.active && ST.active.kind !== 'sync-preview')) runPreview(); }, 800); renderPreview(); return; }
          if (!r.ok || !r.json) { pvErr = errText(r); renderPreview(); settleArmed(); return; }
          pvRun = { id: r.json.jobId, key: b.key, body: b.body, at: at };
          renderPreview();
          pollPreview(pvRun);
        });
      };
      if (pvRun) { var old = pvRun; pvRun = null; cancelJob(old.id).then(go); } else go();
    }
    /* 分段計時的文字：只有時間和次數，沒有路徑，可以直接貼給別人看 */
    function sec(ms) { return (n(ms) / 1000).toFixed(2) + ' 秒'; }
    function timingLines(res) {
      var out = [];
      if (valTime) {
        out.push('驗證 ' + sec(valTime.wait) + '（從送出到收到結果）');
        valTime.repos.forEach(function (s, i) {
          if (!s || !s.timing) return;
          out.push('  ' + (i ? 'B' + i : 'A') + '：' + s.timing.map(function (x) { return x.name + ' ' + sec(x.ms) + '（git ' + n(x.git) + ' 次）'; }).join('、'));
        });
      }
      return out.concat(res.timing || []);
    }
    function pollPreview(run) {
      api('/api/jobs?id=' + run.id + '&cursor=2147483647').then(function (r) {
        if (pvRun !== run) return;
        if (r.status === 404) { pvRun = null; schedulePreview(300); return; }
        var j = r.json;
        if (!j || j.state === 'Running') { pvRun.phase = j && j.phase; pvRun.done = j && j.done; pvRun.total = j && j.total; renderPreview(); setTimeout(function () { pollPreview(run); }, 300); return; }
        pvRun = null;
        if (j.state === 'Done') {
          var now = previewBody();
          if (now.key === run.key) { pv = { jobId: j.id, key: run.key, body: run.body, result: j.result, at: Date.now(), timing: timingLines(j.result), took: Date.now() - run.at }; }
          else { schedulePreview(0); return; }
        } else if (j.state === 'Failed') pvErr = j.error || '預覽失敗';
        else if (armed) disarm('預覽被停止');
        renderPreview();
        settleArmed();
      }).catch(function () { setTimeout(function () { pollPreview(run); }, 1000); });
    }
    api_.wantPreview = false;
    api_.schedulePreview = schedulePreview;

    var openState = {};
    function renderPreview() {
      var box = $('#previewBody'), b = previewBody();
      $('#expandAll').hidden = !pv;
      if (pv) {
        var mins = Math.round((Date.now() - pv.at) / 60000);
        $('#previewWhen').textContent = (mins < 1 ? '剛剛' : mins + ' 分鐘前') + ' · 花 ' + (pv.took / 1000).toFixed(1) + ' 秒';
        renderResult(box, pv.result, pv.body);
      } else {
        $('#previewWhen').textContent = '';
        var msg, cls = 'gr-empty';
        if (pvErr) msg = '<div class="tb-callout tb-callout--danger">' + ic('circle-x') + '<div>預覽失敗：' + esc(pvErr) + '</div></div>';
        else if (!b.key) msg = '<div class="' + cls + '">' + esc(b.why) + '</div>';
        else if (api_.wantPreview) msg = '<div class="' + cls + '">等目前的工作結束後自動預覽</div>';
        else {
          var p = pvRun && pvRun.total ? '（' + n(pvRun.done) + '／' + n(pvRun.total) + ' 個 Repo）' : pvRun && pvRun.phase ? '（' + esc(pvRun.phase) + '）' : '';
          msg = '<div class="' + cls + '">' + ic('loader').replace('<svg', '<svg class="gr-spin"') + ' 預覽中' + p + '…</div>';
        }
        box.innerHTML = msg;
      }
      paintDock();
    }
    function sumRunnable(res, force) {
      var t = { add: 0, upd: 0, dsts: 0, rewind: 0 };
      (res.perDst || []).forEach(function (d) {
        if (d.fatal || (d.originMismatch && !force)) return;
        t.dsts++; t.add += n(d.totalAdd); t.upd += n(d.totalUpdate); t.rewind += n(d.totalRewind);
      });
      return t;
    }
    function renderResult(box, res, body) {
      var per = res.perDst || [], force = $('#forceCb').checked;
      var mis = per.filter(function (d) { return d.originMismatch && !d.fatal; });
      var T = { add: 0, upd: 0, conf: 0, newer: 0, div: 0, rew: 0 };
      per.forEach(function (d) {
        if (d.fatal || (d.originMismatch && !force)) return;
        T.add += n(d.totalAdd); T.upd += n(d.totalUpdate); T.conf += n(d.totalConflict); T.newer += n(d.totalNewer); T.div += n(d.totalDiverged); T.rew += n(d.totalRewind);
      });
      var conflictOnly = T.conf - T.newer - T.div;
      var skipSub = [];
      if (T.newer) skipSub.push('B 比較新 ' + T.newer);
      if (T.div) skipSub.push('分岔 ' + T.div);
      if (conflictOnly > 0) skipSub.push('衝突 ' + conflictOnly);
      var misNames = mis.map(function (d) { return base(d.dst); }).join('、');
      var html = '<div class="tb-metrics gr-metrics">' +
        metric('ok', '新增', T.add, '新分支') +
        metric('', '更新', T.upd, T.rew ? '含 ' + T.rew + ' 筆改回 A 的位置' : '往前移動') +
        metric('warn', '略過', T.conf, skipSub.join('、') || '沒有') +
        metric('danger', '需要確認', force ? 0 : mis.length, !mis.length ? '沒有' : force ? misNames + ' 已打開一起執行' : misNames + ' 的 origin 不同') + '</div>';
      html += '<div class="gr-results">' + per.map(function (d, i) { return dstResult(d, i); }).join('') + '</div>';
      html += '<details class="gr-timing"' + (openState['*timing'] ? ' open' : '') + '><summary>各步驟花多久</summary><pre class="tb-mono tb-small">' + esc(pv.timing.join('\n')) + '</pre>' +
        '<button type="button" class="tb-btn tb-btn--sm" id="copyTiming">' + ic('copy', 14) + '複製計時</button></details>';
      box.innerHTML = html;
      $('#previewBody .gr-timing').addEventListener('toggle', function () { openState['*timing'] = this.open; });
      $('#copyTiming').onclick = function () {
        navigator.clipboard.writeText(pv.timing.join('\n')).then(function () { tbToast('已複製計時', { kind: 'ok' }); }, function () { tbToast('無法複製，請直接選取文字', { kind: 'warn' }); });
      };
      $$('#previewBody .gr-res').forEach(function (el) {
        el.addEventListener('toggle', function () { openState[el.dataset.k] = el.open; });
      });
    }
    function metric(kind, label, v, sub) {
      return '<div class="tb-metric' + (kind ? ' tb-metric--' + kind : '') + '"><span class="tb-metric__label">' + label + '</span><span class="tb-metric__value">' + fmtN(v) + '</span><span class="tb-metric__sub">' + esc(sub) + '</span></div>';
    }
    function dstResult(d, i) {
      var k = normPath(d.dst);
      var changes = n(d.totalAdd) + n(d.totalUpdate);
      var open = openState[k] != null ? openState[k] : (d.fatal || d.originMismatch || (i === 0 && (changes || n(d.totalConflict))));
      var counts = d.fatal ? '<span class="tb-badge tb-badge--danger">無法同步</span>' :
        (d.originMismatch ? '<span class="tb-badge tb-badge--warn">origin 不同，預設不執行</span>' : '') +
        '<span class="gr-res__n"><b class="gr-ok">+' + fmtN(d.totalAdd) + '</b> 新增</span><span class="gr-res__n"><b>' + fmtN(d.totalUpdate) + '</b> 更新</span>' +
        (n(d.totalConflict) ? '<span class="gr-res__n"><b class="gr-warn">' + fmtN(d.totalConflict) + '</b> 略過</span>' : '');
      var bodyHtml = '';
      if (d.fatal) bodyHtml += '<div class="tb-callout tb-callout--danger">' + ic('circle-x') + '<div>' + esc(d.fatal) + '</div></div>';
      if (d.originMismatch) bodyHtml += '<div class="tb-callout tb-callout--warn">' + ic('triangle-alert') + '<div>這個 Repo 的 origin 和 A 不同，可能是 fork。<br><span class="tb-mono tb-small">A：' + esc(d.originA || '（沒有）') + '<br>B：' + esc(d.originB || '（沒有）') + '</span><br>確定要同步的話，打開底部「origin 不同也執行」。</div></div>';
      var quiet = 0;
      (d.entries || []).forEach(function (e) {
        var items = (e.changes && e.changes.items) || [], cs = e.conflicts || [];
        if (!items.length && !cs.length) { quiet++; return; }
        bodyHtml += '<div class="gr-res__label">' + esc(e.label) + '<span class="tb-small tb-muted">新增 ' + n(e.add) + '、更新 ' + n(e.update) + (n(e.skipped) ? '、略過 ' + n(e.skipped) : '') + '</span></div>' +
          '<div class="tb-table-wrap"><table class="tb-table gr-reftable"><thead><tr><th>Ref</th><th>動作</th><th>說明</th></tr></thead><tbody>' +
          items.map(function (c) {
            var act = c.action === '新增' ? '<span class="tb-badge tb-badge--ok">新增</span>' :
              (c.note === 'newer' || c.note === 'diverged') ? '<span class="tb-badge tb-badge--warn">改回 A</span>' : '<span class="tb-badge">更新</span>';
            var why = c.action === '新增' ? short(c.new) : short(c.old) + ' → ' + short(c.new) + (c.note === 'newer' ? '（B 比較新）' : c.note === 'diverged' ? '（分岔）' : '');
            return '<tr><td class="tb-mono">' + esc(c.to) + '</td><td>' + act + '</td><td class="tb-mono tb-small">' + esc(why) + '</td></tr>';
          }).join('') +
          cs.map(function (c) {
            var why = c.kind === 'newer' ? 'B 比較新，略過（要以 A 為準請打開上面的開關）' : c.kind === 'diverged' ? '兩邊各自有 commit（分岔），略過' : c.reason;
            return '<tr><td class="tb-mono">' + esc(c.to) + '</td><td><span class="tb-badge tb-badge--warn">略過</span></td><td class="tb-small gr-why">' + esc(why) + '</td></tr>';
          }).join('') + '</tbody></table></div>' +
          (e.changes && e.changes.more ? '<div class="gr-res__more">…另外 ' + fmtN(e.changes.more) + ' 筆沒有列出（畫面只列前 100 筆）</div>' : '');
      });
      if (quiet && !d.fatal) bodyHtml += '<div class="gr-res__more">' + (quiet === (d.entries || []).length ? '沒有差異，已經和 A 一樣' : '另外 ' + quiet + ' 個 Repo 沒有差異') + '</div>';
      if (d.skipped && d.skipped.length) bodyHtml += '<div class="gr-res__label">略過的 Submodule</div><ul class="gr-res__skip">' + d.skipped.map(function (s) { return '<li>' + esc(s) + '</li>'; }).join('') + '</ul>';
      return '<details class="gr-res' + (d.originMismatch || d.fatal ? ' gr-res--warn' : '') + '" data-k="' + esc(k) + '"' + (open ? ' open' : '') + '>' +
        '<summary class="gr-res__sum"><span class="gr-res__chev">' + ic('chevron-right', 14) + '</span><b>' + esc(base(d.dst)) + '</b><span class="tb-mono tb-small tb-muted gr-res__path">' + esc(d.dst) + '</span><span class="tb-spacer"></span>' + counts + '</summary>' +
        '<div class="gr-res__body">' + bodyHtml + '</div></details>';
    }
    $('#expandAll').onclick = function () {
      var all = $$('#previewBody .gr-res'); var open = !all.every(function (d) { return d.open; });
      all.forEach(function (d) { d.open = open; });
      this.textContent = open ? '全部收合' : '全部展開';
    };

    /* ---- 底部列 ---- */
    function paintDock() {
      var s = src.value.trim(), g = goodRows();
      var what = [];
      if ($('#optOrigin').checked) what.push('origin 分支');
      if ($('#optHeads').checked) what.push('本地分支備份');
      if ($('#optRecurse').checked && subsAll.length) what.push('Submodule ' + selectedSubs().length + ' 個');
      $('#dockHead').innerHTML = s ? '<b>' + esc(base(s)) + '</b> → ' + g.length + ' 個 Repo' + (what.length ? ' · ' + esc(what.join('、')) : '') : '還沒填來源與目的 Repo';
      var force = $('#forceCb').checked, sub, can = false;
      var busy = ST.active && ST.active.kind !== 'sync-preview';
      var mis = pv ? (pv.result.perDst || []).filter(function (d) { return d.originMismatch && !d.fatal; }) : [];
      $('#forceCb').disabled = !mis.length;
      if (pv) {
        var t = sumRunnable(pv.result, force);
        can = t.add + t.upd > 0;
        sub = can ? '預覽完成：' + t.dsts + ' 個 Repo，新增 ' + fmtN(t.add) + '、更新 ' + fmtN(t.upd) + (n(pv.result.totalConflict) ? '、略過 ' + fmtN(pv.result.totalConflict) : '') + '。' : '沒有要同步的內容。';
        if (mis.length) sub += force ? mis.map(function (d) { return base(d.dst); }).join('、') + ' 也會一起執行（origin 不同）。' : mis.map(function (d) { return base(d.dst); }).join('、') + ' 的 origin 與 A 不同，這次不執行。';
      } else {
        var b = previewBody();
        sub = pvErr ? '預覽失敗，修正後會自動重算。' : !b.key ? b.why : api_.wantPreview ? '等目前的工作結束後自動預覽。' : '預覽中…';
      }
      // 還沒預覽完也能先按：按下去只是預約，跑完再照規則決定要不要開始
      var waiting = !pv && !pvErr && (validating ? !!g0() : !!previewBody().key) && !api_.wantPreview;
      if (armed) sub = '預覽中…完成後會自動開始同步。';
      $('#applyLabel').textContent = armed ? '取消自動開始' : waiting ? '預覽完自動開始' : '執行同步';
      if (!busy) $('#dockSub').textContent = sub;
      else if (ST.active.kind === 'sync-apply') $('#dockSub').textContent = '同步中，可以切到別的分頁，完成會通知。';
      $('#applyBtn').disabled = !(can || armed || waiting) || !!busy;
    }

    /* ---- 預約：預覽完自動開始 ---- */
    function g0() { return src.value.trim() && dsts.some(function (d) { return d.trim(); }); }
    // Submodule 用原始勾選比對：驗證完成前後「已初始化」的清單會變，但那不是使用者改的
    function armKey() {
      var s = api_.state();
      s.subs = subSel === null ? null : Array.from(subSel).sort();
      return JSON.stringify(s);
    }
    function disarm(why) {
      if (!armed) return;
      armed = null;
      if (why) tbToast('沒有自動開始同步：' + why, { kind: 'warn' });
      paintDock();
    }
    // 只有完全不需要人看過的預覽才自動開始；其他情況停下來，由使用者自己按「執行同步」
    function armBlocker() {
      if (pvErr) return '預覽失敗';
      if (!pv) return '沒有預覽結果';
      var bad = dsts.some(function (d, i) { return d.trim() && rowState(i).st !== 'ok'; });
      var per = pv.result.perDst || [], t = sumRunnable(pv.result, false);
      if (bad || per.some(function (d) { return d.fatal || d.originMismatch; })) return '有目的 Repo 不能用或 origin 不同，請確認後再執行';
      if (t.rewind) return '有 ' + t.rewind + ' 筆會把 B 改回 A 的位置，請確認後再執行';
      if (n(pv.result.totalConflict)) return '有 ' + fmtN(pv.result.totalConflict) + ' 筆衝突、分岔或 B 比較新，請看過再執行';
      if (!(t.add + t.upd)) return '沒有要同步的內容';
      return '';
    }
    function settleArmed() {
      if (!armed) return;
      if (armed.key !== armKey()) { disarm('條件改過了'); return; }
      if (pvRun || validating) return;   // 還在跑
      var why = armBlocker();
      if (why) { disarm(why); return; }
      armed = null;
      paintDock();
      startApply(pv, false);
    }
    function arm() {
      var key = armKey(), count = dsts.filter(function (d) { return d.trim(); }).length;
      tbConfirm({ title: '預覽完自動開始', accept: '預覽完自動開始',
        message: '預覽完成後，直接把 ' + base(src.value.trim()) + ' 同步到 ' + count + ' 個 Repo。預覽失敗、有衝突或略過的分支、origin 不同、會把 B 改回舊位置時，不會自動開始，會停下來等你確認。' }).then(function (ok) {
        if (!ok) return;
        if (key !== armKey()) { tbToast('條件改過了，請再按一次', { kind: 'warn' }); return; }
        if (ST.active && ST.active.kind !== 'sync-preview') { tbToast('有其他工作在跑，等它結束再按', { kind: 'warn' }); return; }
        armed = { key: key };
        paintDock();
        if (pv || pvErr) settleArmed();   // 確認視窗開著的時候預覽已經跑完
      });
    }
    function startApply(snap, force) {
      return startJob('/api/sync/apply', Object.assign({}, snap.body, { jobId: snap.jobId, forceOrigin: force })).then(function (r) {
        if (r && r.error === 'planStale') { tbToast('條件和預覽時不一樣，已重新預覽', { kind: 'warn' }); pv = null; schedulePreview(0); }
      });
    }
    $('#forceCb').onchange = function () { disarm('條件改過了'); saveLastSoon(); if (pv) renderPreview(); else paintDock(); };
    $('#previewBtn').onclick = function () { pv = null; validate(true); };
    $('#applyBtn').onclick = function () {
      if (armed) { disarm(); return; }
      if (!pv) { arm(); return; }
      var force = $('#forceCb').checked, t = sumRunnable(pv.result, force);
      var mis = (pv.result.perDst || []).filter(function (d) { return d.originMismatch && !d.fatal; });
      var msg = '把 ' + base(pv.body.src) + ' 同步到 ' + t.dsts + ' 個 Repo：新增 ' + fmtN(t.add) + '、更新 ' + fmtN(t.upd) + '。';
      if (mis.length && !force) msg += mis.map(function (d) { return base(d.dst); }).join('、') + ' 的 origin 不同，這次略過。';
      if (t.rewind) msg += '其中 ' + t.rewind + ' 筆會把 B 比較新或分岔的分支改回 A 的位置。';
      var snap = pv;
      tbConfirm({ title: '執行同步', message: msg, accept: '執行同步', danger: !!t.rewind }).then(function (ok) {
        if (!ok || pv !== snap) return;
        startApply(snap, force);
      });
    };

    /* ---- 任何變動 ---- */
    function changed(needValidate) {
      disarm('條件改過了');
      renderDsts();
      if (needValidate) { validating = !!src.value.trim(); renderAll(); validateSoon(false); }
      else { renderAll(); schedulePreview(400); }
      saveLastSoon();
    }
    src.addEventListener('input', function () { changed(true); });
    ['#optHeads', '#optRecurse', '#optOverwrite'].forEach(function (s) { $(s).addEventListener('change', function () { changed(false); }); });
    $('#optOrigin').addEventListener('change', function () { changed(false); });
    $('#optHeadsPrefix').addEventListener('input', function () { changed(false); });

    function renderAll() { renderSrc(); renderDsts(); renderSubsSummary(); renderPreview(); }

    api_.refresh = function (force) { pv = null; validate(!!force); };
    api_.state = function () {
      return { src: src.value.trim(), dsts: dsts.map(function (d) { return d.trim(); }).filter(Boolean),
        origin: $('#optOrigin').checked, heads: $('#optHeads').checked, recurse: $('#optRecurse').checked, overwrite: $('#optOverwrite').checked,
        headsPrefix: $('#optHeadsPrefix').value.trim(), forceAlways: $('#forceCb').checked,
        subs: subSel === null ? null : Array.from(initSubs().filter(function (x) { return subSel.has(x.path.toLowerCase()); }).map(function (x) { return x.path; })) };
    };
    api_.disarm = disarm;
    api_.apply = function (s) {
      disarm('換了設定檔');
      s = s || {};
      src.value = s.src || '';
      dsts = (s.dsts && s.dsts.length ? s.dsts : ['']).slice();
      $('#dstList').innerHTML = '';
      $('#optOrigin').checked = s.origin !== false;
      $('#optHeads').checked = !!s.heads;
      $('#optRecurse').checked = s.recurse !== false;
      $('#optOverwrite').checked = !!s.overwrite;
      $('#optHeadsPrefix').value = s.headsPrefix || '';
      $('#forceCb').checked = !!s.forceAlways;
      subSel = Array.isArray(s.subs) ? new Set(s.subs.map(function (p) { return String(p).toLowerCase(); })) : null;
      pv = null; val = null; subsAll = [];
      renderDsts(); validate(false);
    };
    api_.tick = function () { if (pv) renderPreview(); };
    api_.paintDock = paintDock;
    renderAll();
    return api_;
  })();
  setInterval(Sync.tick, 30000);

  /* ================= Fetch ================= */
  var Fetch = (function () {
    var a = $('#fetchA'), b = $('#fetchB'), res = null, seq = 0;
    function stat(el, kind, text) {
      el.className = 'gr-stat' + (kind ? ' gr-stat--' + kind : ' tb-muted');
      el.innerHTML = (kind === 'ok' ? ic('circle-check', 15) : kind === 'bad' ? ic('circle-x', 15) : kind === 'warn' ? ic('triangle-alert', 15) : kind === 'busy' ? ic('loader', 15).replace('<svg', '<svg class="gr-spin"') : '') + '<span title="' + esc(text) + '">' + esc(text) + '</span>';
    }
    var soon = debounce(validate, 450);
    function validate() {
      var av = a.value.trim(), bv = b.value.trim(), my = ++seq;
      res = null; paint();
      if (!av) return;
      api('/api/validate', { src: av, dstList: bv ? [bv] : [], force: false }).then(function (r) {
        if (my !== seq) return;
        res = r.json || { src: { ok: false, error: errText(r) }, dsts: [] };
        paint();
      });
    }
    function paint() {
      var av = a.value.trim(), bv = b.value.trim();
      if (!av) stat($('#fetchAStat'), '', '必填');
      else if (!res) stat($('#fetchAStat'), 'busy', '驗證中…');
      else if (!res.src.ok) stat($('#fetchAStat'), 'bad', res.src.error || '無法讀取');
      else stat($('#fetchAStat'), 'ok', res.src.branch + (res.src.head ? ' · ' + res.src.head : '') + ' · origin 分支 ' + fmtN(res.src.originRefs) + ' 個');
      var d = res && res.dsts && res.dsts[0];
      if (!bv) stat($('#fetchBStat'), '', '選填');
      else if (!res) stat($('#fetchBStat'), 'busy', '驗證中…');
      else if (!d || !d.summary.ok) stat($('#fetchBStat'), 'bad', (d && d.summary.error) || '無法讀取');
      else if (d.sameCommonDir) stat($('#fetchBStat'), 'warn', '和 A 同一個 Repository，只 Fetch 一次');
      else stat($('#fetchBStat'), 'ok', d.summary.branch + (d.summary.head ? ' · ' + d.summary.head : ''));
      var subs = res && res.src.ok ? n(res.src.submodules && res.src.submodules.initialized) : 0;
      $('#fetchSubDesc').textContent = (res && res.src.ok ? 'A 有 ' + subs + ' 個已初始化；' : '') + '單一 Repo 失敗不影響其他 Repo。';
      $('#fetchHead').innerHTML = av ? '<b>' + esc(base(av)) + '</b>' + (bv && d && d.summary.ok && !d.sameCommonDir ? ' ＋ <b>' + esc(base(bv)) + '</b>' : '') + ' · git fetch origin' +
        ($('#fetchPrune').checked ? ' --prune' : '') + ($('#fetchRecurse').checked ? '（含 Submodule）' : '') : '還沒填 A';
      paintFetchBtn();
    }
    function ready() {
      var bv = b.value.trim(), d = res && res.dsts && res.dsts[0];
      return !!(res && res.src.ok && (!bv || (d && d.summary.ok)));
    }
    [a, b].forEach(function (el) { el.addEventListener('input', function () { res = null; paint(); soon(); saveLastSoon(); }); });
    ['#fetchPrune', '#fetchRecurse'].forEach(function (s) { $(s).addEventListener('change', function () { paint(); saveLastSoon(); }); });
    $('#fetchBtn').onclick = function () {
      var av = a.value.trim(), bv = b.value.trim(), d = res.dsts && res.dsts[0];
      var who = base(av) + (bv && !(d && d.sameCommonDir) ? ' 和 ' + base(bv) : '');
      tbConfirm({ title: '連線到 origin', message: '對 ' + who + ($('#fetchRecurse').checked ? '（含已初始化的 Submodule）' : '') + ' 執行 git fetch origin' + ($('#fetchPrune').checked ? ' --prune' : '') + '？會實際連到遠端。', accept: '開始 Fetch' })
        .then(function (ok) {
          if (!ok) return;
          startJob('/api/fetch/start', { repoA: av, repoB: bv, prune: $('#fetchPrune').checked, recurse: $('#fetchRecurse').checked, confirm: true })
            .then(function (r) { if (r && r.jobId) tbToast('開始 Fetch，進度看頁首', { kind: 'info', ttl: 2000 }); });
        });
    };
    return {
      validate: validate, ready: ready,
      state: function () { return { a: a.value.trim(), b: b.value.trim(), prune: $('#fetchPrune').checked, recurse: $('#fetchRecurse').checked }; },
      apply: function (f) { f = f || {}; a.value = f.a || ''; b.value = f.b || ''; $('#fetchPrune').checked = !!f.prune; $('#fetchRecurse').checked = f.recurse !== false; validate(); }
    };
  })();
  function paintFetchBtn() {
    var busy = ST.active && ST.active.kind !== 'sync-preview';
    $('#fetchBtn').disabled = !(window.FetchReady && FetchReady()) || !!busy;
  }
  window.FetchReady = function () { return Fetch.ready(); };

  /* ================= Worktree ================= */
  var Wt = (function () {
    var ids = ['#wtSrc', '#wtParent', '#wtFolder', '#wtBranch', '#wtStart'], last = null, seq = 0;
    var soon = debounce(check, 400);
    function body() { return { source: $('#wtSrc').value.trim(), parent: $('#wtParent').value.trim(), folderName: $('#wtFolder').value.trim(), branch: $('#wtBranch').value.trim(), startingPoint: $('#wtStart').value.trim() }; }
    function check() {
      var b = body(), my = ++seq;
      if (!b.source) { last = null; $('#wtChecks').innerHTML = '<li class="tb-small tb-muted">填好來源與分支名稱後自動檢查</li>'; $('#wtTargetBox').hidden = true; paintWtBtn(); return; }
      api('/api/worktree/check', b).then(function (r) {
        if (my !== seq) return;
        last = r.json;
        if (!last) { $('#wtChecks').innerHTML = '<li class="gr-check gr-check--bad">' + ic('circle-x') + '<span>' + esc(errText(r)) + '</span></li>'; paintWtBtn(); return; }
        $('#wtChecks').innerHTML = (last.items || []).map(function (c) {
          var k = c.Ok ? 'ok' : 'bad';
          return '<li class="gr-check gr-check--' + k + '">' + ic(c.Ok ? 'circle-check' : 'circle-x') + '<span>' + esc(c.Check) + (c.Msg && c.Msg !== 'OK' ? '<span class="tb-small tb-muted" title="' + esc(c.Msg) + '">' + esc(c.Msg) + '</span>' : '') + '</span></li>';
        }).join('') + (last.warnings || []).map(function (w) {
          return '<li class="gr-check gr-check--warn">' + ic('triangle-alert') + '<span>' + esc(w) + '</span></li>';
        }).join('');
        $('#wtTargetBox').hidden = !last.target;
        $('#wtTarget').textContent = last.target || '';
        paintWtBtn();
      });
    }
    ids.forEach(function (s) { $(s).addEventListener('input', function () { last = null; paintWtBtn(); soon(); saveLastSoon(); }); });
    $('#wtCreate').onclick = function () {
      var b = body(); if (!b.startingPoint) b.startingPoint = 'HEAD';
      startJob('/api/worktree/create', b).then(function (r) { if (r && r.jobId) tbToast('建立中…', { kind: 'info', ttl: 1500 }); });
    };
    return {
      check: check, ok: function () { return !!(last && last.allOk); },
      state: function () { var b = body(); return { source: b.source, parent: b.parent, folder: b.folderName, branch: b.branch, start: b.startingPoint }; },
      apply: function (w) { w = w || {}; $('#wtSrc').value = w.source || ''; $('#wtParent').value = w.parent || ''; $('#wtFolder').value = w.folder || ''; $('#wtBranch').value = w.branch || ''; $('#wtStart').value = w.start || ''; check(); }
    };
  })();
  function paintWtBtn() {
    var busy = ST.active && ST.active.kind !== 'sync-preview';
    $('#wtCreate').disabled = !(window.WtOk && WtOk()) || !!busy;
  }
  window.WtOk = function () { return Wt.ok(); };

  /* ================= 紀錄 ================= */
  var LOG = { items: [], sel: null, filter: '*', cursor: 0, liveId: null };
  var STATE = { Done: ['success', '成功'], Failed: ['failed', '失敗'], Cancelled: ['stopped', '已停止'], Running: ['running', '執行中'], Interrupted: ['stopped', '中斷'] };
  var ICON = { 'sync-apply': 'refresh-cw', 'sync-preview': 'eye', fetch: 'download', worktree: 'folder-open' };
  var view = tbLogView('#jobLog', { key: 'grm.log', emptyText: '選一筆紀錄看 Log', rules: [
    { re: /━━|^\[B\d+\]|^預覽：|^同步：/, cls: 'info' },
    { re: /fatal|error|錯誤|失敗：|無法|異常|中斷|已停止|已手動停止/i, cls: 'err' },
    { re: /完成|成功|^\s*(新增|更新)\b/, cls: 'ok' },
    { re: /略過|skip|warning|警告|有變動/i, cls: 'warn' }
  ] });
  var chips = tbChips('#jobChips', { mode: 'single', onChange: function (v) { LOG.filter = v[0] || '*'; renderJobs(); } });
  function title(j) {
    var m = j.meta || {};
    if (j.kind === 'sync-apply' || j.kind === 'sync-preview') return (KIND[j.kind]) + ' · ' + base(m.src) + ' → ' + ((m.dsts && m.dsts.length) || 0) + ' 個 Repo';
    if (j.kind === 'fetch') return 'Fetch · ' + base(m.repoA) + (m.repoB ? ' ＋ ' + base(m.repoB) : '');
    if (j.kind === 'worktree') return 'Worktree · ' + base(j.target || m.target);
    return j.kind;
  }
  function summary(j) {
    if (j.state === 'Running') return '執行中';
    if (j.error === 'planStale') return '預覽之後 Repo 有變動，沒有套用';
    if (j.state !== 'Done') return j.error || '';
    if (j.kind === 'sync-apply') return '套用 ' + fmtN(j.applied) + ' 筆' + (n(j.conflictSkipped) ? '、略過 ' + fmtN(j.conflictSkipped) : '') + (n(j.failedCount) ? '、失敗 ' + j.failedCount : '');
    if (j.kind === 'sync-preview') return '新增 ' + fmtN(j.totalAdd) + '、更新 ' + fmtN(j.totalUpdate) + '、略過 ' + fmtN(j.totalConflict);
    if (j.kind === 'fetch') return fmtN(j.targets) + ' 個 Repo' + (n(j.failedCount) ? '，失敗 ' + j.failedCount : '');
    if (j.kind === 'worktree') return (j.target || '') + (j.branch ? ' · ' + j.branch : '');
    return '';
  }
  function group(t) {
    var d = String(t || '').slice(0, 10), now = new Date();
    var td = now.getFullYear() + '-' + String(now.getMonth() + 1).padStart(2, '0') + '-' + String(now.getDate()).padStart(2, '0');
    var y = new Date(now.getTime() - 864e5), yd = y.getFullYear() + '-' + String(y.getMonth() + 1).padStart(2, '0') + '-' + String(y.getDate()).padStart(2, '0');
    return d === td ? '今天' : d === yd ? '昨天' : d;
  }
  function allJobs() {
    var list = LOG.items.slice();
    var a = ST.active;
    if (a && a.kind !== 'sync-preview' && !list.some(function (x) { return x.id === a.id; })) list.unshift({ id: a.id, kind: a.kind, state: 'Running', startedAt: a.startedAt, meta: LOG.liveMeta && LOG.liveMeta.id === a.id ? LOG.liveMeta.meta : {} });
    return list;
  }
  function failed(j) { return j.state === 'Failed' || j.state === 'Interrupted' || n(j.failedCount) > 0; }
  function renderJobs() {
    var all = allJobs();
    $('#failN').textContent = all.filter(failed).length;
    var f = LOG.filter;
    var list = all.filter(function (j) {
      return f === '*' || (f === 'failed' ? failed(j) : f === 'sync' ? j.kind === 'sync-apply' : j.kind === f);
    });
    var g = '';
    $('#jobList').innerHTML = list.length ? list.map(function (j) {
      var st = STATE[j.state] || ['stopped', j.state];
      var gg = group(j.startedAt), head = gg !== g ? '<div class="gr-jgroup">' + esc(g = gg) + '</div>' : '';
      return head + '<button type="button" class="gr-jitem' + (j.id === LOG.sel ? ' is-active' : '') + '" data-id="' + j.id + '"><span class="gr-jitem__icon gr-jitem__icon--' + st[0] + '">' + ic(ICON[j.kind] || 'history', 15) + '</span>' +
        '<span class="gr-jitem__t">' + esc(title(j)) + '</span><span class="gr-jitem__r">' + esc(String(j.startedAt || '').slice(11, 16)) + '</span>' +
        '<span class="gr-jitem__s">' + esc(st[1] + (summary(j) ? ' · ' + summary(j) : '')) + '</span></button>';
    }).join('') : '<div class="gr-empty">還沒有紀錄</div>';
    if (list.length && (!LOG.sel || !LOG.userPicked && list[0].id !== LOG.sel)) pickJob(list[0].id);
  }
  function loadHistory() {
    return api('/api/jobs/history').then(function (r) {
      LOG.items = (r.json && r.json.items) || [];
      renderJobs();
      if (LOG.sel && LOG.liveId === LOG.sel && !(ST.active && ST.active.id === LOG.sel)) pickJob(LOG.sel, true);
    });
  }
  function paintDetailHead() {
    var j = allJobs().filter(function (x) { return x.id === LOG.sel; })[0];
    if (!j) return;
    var st = STATE[j.state] || ['stopped', j.state];
    $('#jdBadge').hidden = false;
    $('#jdBadge').className = 'tb-badge tb-badge--' + st[0];
    $('#jdBadge').textContent = st[1];
    $('#jdTitle').textContent = title(j);
    var dur = '';
    if (j.startedAt && j.endedAt) { var s = (new Date(j.endedAt.replace(' ', 'T')) - new Date(j.startedAt.replace(' ', 'T'))) / 1000; if (s >= 0) dur = ' · 花了 ' + (s >= 60 ? Math.floor(s / 60) + ' 分 ' + Math.round(s % 60) + ' 秒' : Math.round(s) + ' 秒'); }
    var a = ST.active && ST.active.id === j.id ? ST.active : null;
    $('#jdSub').textContent = (j.startedAt || '') + dur + (a ? ' · ' + (a.phase || '執行中') + (a.total ? '（' + a.done + '／' + a.total + '）' : '') : '');
    $('#jdStop').hidden = !a;
    var sm = summary(j);
    $('#jdSum').innerHTML = j.state === 'Running' ? '' : '<div class="tb-callout' + (failed(j) ? ' tb-callout--danger' : j.state === 'Done' ? '' : ' tb-callout--warn') + '">' + ic(failed(j) ? 'circle-x' : j.state === 'Done' ? 'circle-check' : 'triangle-alert') + '<div>' + esc(sm || st[1]) + '</div></div>';
  }
  function pickJob(id, keepLog) {
    id = +id;
    var changedSel = LOG.sel !== id;
    LOG.sel = id;
    $$('.gr-jitem').forEach(function (b) { b.classList.toggle('is-active', +b.dataset.id === id); });
    paintDetailHead();
    if (!changedSel && keepLog && LOG.liveId !== id) return;
    var live = ST.active && ST.active.id === id;
    view.clear(); LOG.cursor = 0;
    if (live) { LOG.liveId = id; tailLive(id); return; }
    LOG.liveId = null;
    api('/api/jobs/history/log?id=' + id).then(function (r) {
      if (LOG.sel !== id) return;
      if (r.json && r.json.log) view.append(r.json.log.length ? r.json.log : ['（這筆沒有 Log）']);
      else view.append(['讀不到 Log：' + errText(r)]);
    });
  }
  function tailLive(id) {
    if (LOG.liveId !== id) return;
    api('/api/jobs?id=' + id + '&cursor=' + LOG.cursor).then(function (r) {
      if (LOG.liveId !== id) return;
      if (r.status === 404) { view.append(['（工作已不在服務的記憶體裡，服務可能重新啟動過）']); LOG.liveId = null; return; }
      var j = r.json; if (!j) { setTimeout(function () { tailLive(id); }, 800); return; }
      LOG.liveMeta = { id: id, meta: j.meta };
      view.append((j.log || []).map(function (l) { return l.m; }));
      LOG.cursor = j.next;
      if (j.state === 'Running') setTimeout(function () { tailLive(id); }, 300);
      else LOG.liveId = null;
    }).catch(function () { setTimeout(function () { tailLive(id); }, 1000); });
  }
  $('#jobList').addEventListener('click', function (e) { var b = e.target.closest('.gr-jitem'); if (b) { LOG.userPicked = true; pickJob(b.dataset.id); } });

  /* ================= 設定檔 ================= */
  var NAME_BAD = /[\\/:*?"<>|]/;
  function nameCheck(v) {
    v = (v || '').trim();
    if (!v) return '請輸入名稱';
    if (NAME_BAD.test(v)) return '不能包含 \\ / : * ? " < > |';
    if (/^[._]/.test(v)) return '不能用底線或句點開頭';
    return '';
  }
  var profSel = $('#profileSel'), profNames = [], restoring = false;
  function collect() { return { sync: Sync.state(), fetch: Fetch.state(), wt: Wt.state() }; }
  function applyAll(d) {
    restoring = true;
    try { Sync.apply(d.sync); Fetch.apply(d.fetch); Wt.apply(d.wt); } finally { restoring = false; }
  }
  var saveLastSoon = debounce(function () {
    if (restoring) return;
    api('/api/profiles/last', { data: collect() });
  }, 800);
  function loadProfiles(select) {
    return api('/api/profiles').then(function (r) {
      profNames = ((r.json && r.json.items) || []).map(function (x) { return x.name; });
      var cur = select !== undefined ? select : profSel.value || localStorage.getItem('grm.profile') || '';
      profSel.innerHTML = '<option value="">（未存成設定檔）</option>' + profNames.map(function (nm) { return '<option value="' + esc(nm) + '">' + esc(nm) + '</option>'; }).join('');
      profSel.value = profNames.indexOf(cur) >= 0 ? cur : '';
      localStorage.setItem('grm.profile', profSel.value);
      menu.setItems(menuItems());
    });
  }
  profSel.addEventListener('change', function () {
    var nm = profSel.value;
    localStorage.setItem('grm.profile', nm);
    menu.setItems(menuItems());
    if (!nm) return;
    api('/api/profiles/get?name=' + encodeURIComponent(nm)).then(function (r) {
      if (!r.json || !r.json.data) { tbToast('讀不到設定檔：' + errText(r), { kind: 'danger' }); return; }
      applyAll(r.json.data); saveLastSoon();
      tbToast('已載入設定檔「' + nm + '」，正在重新驗證', { kind: 'info', ttl: 2200 });
    });
  });
  function saveAs(nm) {
    return api('/api/profiles/save', { name: nm, data: collect() }).then(function (r) {
      if (!r.ok) { tbToast(errText(r), { kind: 'danger' }); return false; }
      return loadProfiles(nm).then(function () { return true; });
    });
  }
  function promptName(title, value) {
    return tbPrompt({ title: title, label: '名稱', value: value || '', validate: nameCheck, accept: '儲存' }).then(function (v) { return v == null ? null : v.trim(); });
  }
  function menuItems() {
    var cur = profSel.value;
    return [
      { group: '設定檔（路徑、選項、Submodule 勾選）' },
      { id: 'saveas', label: '另存成新設定檔…', icon: 'save' },
      { id: 'over', label: cur ? '用目前畫面覆寫「' + cur + '」' : '用目前畫面覆寫', icon: 'copy', disabled: !cur },
      { id: 'rename', label: '重新命名…', icon: 'signature', disabled: !cur },
      '-',
      { id: 'del', label: '刪除這個設定檔', icon: 'trash-2', danger: true, disabled: !cur }
    ];
  }
  var menu = tbMenu('#profileMenu', menuItems(), { onSelect: function (it) {
    var cur = profSel.value;
    if (it.id === 'saveas') {
      promptName('另存成新設定檔', cur ? cur + ' 複本' : '').then(function (nm) {
        if (!nm) return;
        var p = profNames.indexOf(nm) >= 0 ? tbConfirm({ title: '覆寫設定檔', message: '「' + nm + '」已經存在，要覆寫嗎？', accept: '覆寫', danger: true }) : Promise.resolve(true);
        p.then(function (ok) { if (ok) saveAs(nm).then(function (s) { if (s) tbToast('已儲存「' + nm + '」', { kind: 'ok' }); }); });
      });
    } else if (it.id === 'over') {
      saveAs(cur).then(function (s) { if (s) tbToast('已覆寫「' + cur + '」', { kind: 'ok' }); });
    } else if (it.id === 'rename') {
      promptName('重新命名設定檔', cur).then(function (nm) {
        if (!nm || nm === cur) return;
        if (profNames.indexOf(nm) >= 0) { tbToast('「' + nm + '」已經存在', { kind: 'warn' }); return; }
        api('/api/profiles/get?name=' + encodeURIComponent(cur)).then(function (r) {
          var data = r.json && r.json.data; if (!data) { tbToast('讀不到原本的設定檔', { kind: 'danger' }); return; }
          return api('/api/profiles/save', { name: nm, data: data }).then(function (s) {
            if (!s.ok) { tbToast(errText(s), { kind: 'danger' }); return; }
            return api('/api/profiles/delete', { name: cur }).then(function () { return loadProfiles(nm); }).then(function () { tbToast('已改名為「' + nm + '」', { kind: 'ok' }); });
          });
        });
      });
    } else if (it.id === 'del') {
      tbConfirm({ title: '刪除設定檔', message: '刪除設定檔「' + cur + '」？畫面上的內容不會清掉。', accept: '刪除', danger: true }).then(function (ok) {
        if (!ok) return;
        api('/api/profiles/delete', { name: cur }).then(function (r) {
          if (!r.ok) { tbToast(errText(r), { kind: 'danger' }); return; }
          loadProfiles('').then(function () { tbToast('已刪除「' + cur + '」', { kind: 'ok' }); });
        });
      });
    }
  } });

  /* ================= 啟動 ================= */
  api('/api/health').then(function (r) { if (r.json && r.json.version) $('#appVer').textContent = r.json.version; });
  loadProfiles();
  api('/api/profiles/last').then(function (r) {
    var d = r.json && r.json.data;
    if (d) applyAll(d);
    else { Fetch.validate(); Wt.check(); }
  });
  loadHistory();
  pollState();
})();
