// vn-common.js - Shared state + core utilities for VeryNginx Dashboard
// IIFE pattern for classic script loading. Loaded FIRST.

(function() {
    // Register factory on global namespace
    window.VN = window.VN || {};
    window.VN.modules = window.VN.modules || {};

    window.VN.modules['vncommon'] = function createvncommonModule(shared) {
        const { ctx, view } = shared;
        // Vue Composition API
        const { reactive, ref, computed, watch } = Vue;

    // Module-level store so api() can access it for session expiration handling
    let store = reactive({ loggedIn: false, user: null });
    view('store', store);

    // ---- API ----
    let csrfToken = null;

    // ---- Config optimistic concurrency ----
    // GET /config exposes the effective config hash in the X-Config-Hash
    // response header (and, for standard caching, a quoted ETag). Full-config
    // saves echo the hash back as X-Config-Hash so a stale edit is rejected
    // with 409 instead of silently overwriting a concurrent one. The hash
    // lives in an HTTP header on purpose: putting it in the JSON body would
    // make the editor round-trip it into config.json on the next save.
    //
    // We use the custom X-Config-Hash header, NOT the standard If-Match:
    // on this nginx (1.30.7) the not-modified response filter turns any
    // 200 answer whose specific If-Match value does not match the response
    // ETag into a 412, and a successful POST /config reply carries no ETag
    // (only GET /config sets one), so even a correct save would come back
    // 412. A custom header is not evaluated by nginx and is the reliable
    // transport. The server still accepts If-Match as a fallback for
    // environments whose responses are not filtered that way.
    let configHash = '';
    function parseEtag(value) {
      if (!value || typeof value !== 'string') return '';
      let v = value.trim();
      if (v.startsWith('W/')) v = v.slice(2);
      if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) v = v.slice(1, -1);
      return v;
    }
    function setConfigHash(value) { configHash = parseEtag(value); }
    function getConfigHash() { return configHash; }
    function configSaveHeaders() {
      const headers = {};
      if (configHash) headers['X-Config-Hash'] = configHash;
      return headers;
    }
    function configErrorMessage(err) {
      const msg = err && err.message ? err.message : String(err);
      return msg === 'config_changed' ? '配置已被其他会话修改，请刷新后重试' : msg;
    }
    ctx('parseEtag', parseEtag);
    ctx('setConfigHash', setConfigHash);
    ctx('getConfigHash', getConfigHash);
    ctx('configSaveHeaders', configSaveHeaders);
    ctx('configErrorMessage', configErrorMessage);

    // Strict IP literal validation (IPv4 0-255 per octet, IPv6 with optional /prefix).
    // Mirrors core/ip_reputation.lua validate_whitelist_entry semantics on the
    // client side: /0 rejected, IPv4 CIDR must not have host bits set
    // (1.2.3.4/24 is ambiguous and the server rejects it).
    function isValidIpLiteral(ip, allowPrefix) {
      if (!ip || typeof ip !== 'string') return false;
      const s = ip.trim();
      if (!s) return false;
      if (s.includes(':')) {
        // IPv4-mapped IPv6 literal (::ffff:a.b.c.d): validate embedded v4.
        const mapped = s.toLowerCase().match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/);
        if (mapped) {
          ip = mapped[1]; // fall through to the IPv4 path below
        } else {
          // IPv6 literal (optionally /<prefix> for whitelist use). NOTE: v6
          // CIDR is rejected — server-side matching only does v4 math + exact
          // string equality, so an accepted v6 CIDR would be a silent dead entry.
          const body = allowPrefix ? s.split('/')[0] : s;
          if (!/^[0-9a-fA-F:]+$/.test(body) || !body.includes(':')) return false;
          if (allowPrefix && s.includes('/')) return false;
          return true;
        }
      }
      // IPv4 literal (optionally with /<prefix>)
      const body = allowPrefix ? s.split('/')[0] : s;
      const parts = body.split('.');
      if (parts.length !== 4) return false;
      let num = 0;
      for (const p of parts) {
        if (!/^\d+$/.test(p)) return false;
        const n = Number(p);
        if (n < 0 || n > 255) return false;
        if (p.length > 1 && p[0] === '0') return false; // no leading zeros
        num = num * 256 + n;
      }
      if (allowPrefix && s.includes('/')) {
        const p = Number(s.split('/')[1]);
        if (!Number.isInteger(p) || p < 1 || p > 32) return false;
        // Host bits must be zero (network address form)
        const mask = (2 ** (32 - p)) - 1;
        if ((num & mask) !== 0) return false;
      }
      return true;
    }

    // Recursively validate any matcher IP value. Match conditions that carry
    // an "IP" key (string value, or {value: "..."}) are checked against
    // isValidIpLiteral — bare IPs only: the matcher engine compares strings
    // and has no CIDR semantics, so a CIDR would silently never match.
    // Returns an error string or null. Traverses arrays and nested objects.
    function validateMatcherIps(node, trail) {
      trail = trail || '';
      if (node == null || typeof node !== 'object') return null;
      if (Array.isArray(node)) {
        for (let i = 0; i < node.length; i++) {
          const e = validateMatcherIps(node[i], trail + '[' + i + ']');
          if (e) return e;
        }
        return null;
      }
      for (const k in node) {
        const v = node[k];
        if (k === 'IP') {
          const val = (typeof v === 'string') ? v : (v && typeof v.value === 'string' ? v.value : null);
          if (val != null && !isValidIpLiteral(val, false)) {
            return '匹配器 IP 值无效: ' + val + '（位于 ' + (trail ? trail + '.' : '') + 'IP）';
          }
        } else if (typeof v === 'object') {
          const e = validateMatcherIps(v, trail ? trail + '.' + k : k);
          if (e) return e;
        }
      }
      return null;
    }
    ctx('validateMatcherIps', validateMatcherIps);

    // Session-expired errors are raised by api() on 401/403 and already
    // handled centrally (store.loggedIn=false -> login page). Swallow them at
    // the global level so timer-driven refreshes (loadStatus every 3s, etc.)
    // don't produce unhandled Promise rejections / console noise.
    window.addEventListener('unhandledrejection', (ev) => {
      const reason = ev && ev.reason;
      if (reason && reason.message === 'session_expired') {
        ev.preventDefault();
      }
    });

    async function api(method, path, body, opts2) {
      async function doFetch() {
        const opts = { method, credentials: 'same-origin' };
        if (body) {
          if (body instanceof URLSearchParams) {
            opts.body = body;
          } else if (typeof body === 'object' && !(body instanceof FormData)) {
            opts.headers = { 'Content-Type': 'application/json' };
            opts.body = JSON.stringify(body);
          } else {
            opts.body = body;
          }
        }
        if (method !== 'GET' && csrfToken) {
          opts.headers = opts.headers || {};
          opts.headers['X-CSRF-Token'] = csrfToken;
        }
        if (opts2 && opts2.headers) {
          opts.headers = opts.headers || {};
          Object.assign(opts.headers, opts2.headers);
        }
        return await fetch(path, opts);
      }

      function parseError(res) {
        return res.text().catch(() => '').then((text) => {
          let msg;
          try { const j = JSON.parse(text); msg = j.message || j.err || text; } catch { msg = text || `HTTP ${res.status}`; }
          return msg;
        });
      }

      let res = await doFetch();

      // 401 = authentication problem. This can be a genuinely expired session,
      // OR a stale CSRF token (e.g. after a server restart dropped the
      // server-side CSRF state while the stateless HMAC session is still
      // valid). Self-heal once: refresh the CSRF token and retry. If the
      // refresh itself fails (401), the session is truly gone.
      if (res.status === 401 && path !== '/verynginx/login' && path !== '/verynginx/csrf') {
        const refreshed = await refreshCsrf();
        if (refreshed) {
          res = await doFetch();
        } else {
          csrfToken = null;
          store.loggedIn = false;
          store.user = null;
          sessionExpiredNotice.value = true;
          throw new Error('session_expired');
        }
      }

      if (res.status === 401 && path !== '/verynginx/login') {
        csrfToken = null;
        store.loggedIn = false;
        store.user = null;
        sessionExpiredNotice.value = true;
        throw new Error('session_expired');
      }

      // 403 = operation forbidden (e.g. whitelisted IP). This is NOT an auth
      // failure — keep the session alive and surface the server's message.
      if (res.status === 403 && path !== '/verynginx/login') {
        throw new Error(await parseError(res));
      }

      // 429 = API rate limited (api/init.lua middleware, e.g. hammering
      // POST /config). Translate to one actionable line — the raw body tells
      // the operator nothing about what to do differently.
      if (res.status === 429) {
        throw new Error('操作过于频繁，请稍候重试');
      }

      if (!res.ok) {
        throw new Error(await parseError(res));
      }
      if (opts2 && opts2.text) {
        const text = await res.text();
        return opts2.includeHeaders ? { data: text, headers: res.headers } : text;
      }
      const data = await res.json();
      return opts2 && opts2.includeHeaders ? { data, headers: res.headers } : data;
    }

    async function refreshCsrf() {
      try {
        const d = await fetch('/verynginx/csrf', { method: 'GET', credentials: 'same-origin' });
        if (d.ok) {
          const j = await d.json();
          csrfToken = j.csrf_token;
          return true;
        } else {
          return false;
        }
      } catch (e) {
        return false;
      }
    }

    async function refreshCsrfOnce() {
      if (csrfToken) return true;
      return await refreshCsrf();
    }

    // ===== Shared UI utilities (toast, confirm modal) =====

    // Toast queue. Tiered auto-dismiss: success/info stay short, warnings a
    // bit longer, errors are sticky (manual close only) so a save failure
    // can't be displaced by the next poller's success toast before it's read.
    // The list is capped — a flapping poller erroring every 3s must not grow
    // the stack without bound.
    const toasts = ref([]);
    let toastSeq = 0;
    const TOAST_DURATION = { success: 2500, info: 3000, warning: 6000, error: 0 }; // 0 = sticky
    const TOAST_MAX = 5;

    function showToast(msg, type, opts) {
      opts = opts || {};
      const t = type || 'info';
      // Dedup consecutive identical messages — a poller erroring every 3s
      // must not fill the sticky stack with copies of one failure.
      const last = toasts.value[toasts.value.length - 1];
      if (!opts.actionLabel && last && last.type === t && last.msg === String(msg)) return;
      const item = {
        id: ++toastSeq, msg: String(msg), type: t, timer: null,
        actionLabel: String(opts.actionLabel || ''),
        onAction: typeof opts.onAction === 'function' ? opts.onAction : null,
      };
      toasts.value.push(item);
      while (toasts.value.length > TOAST_MAX) {
        const dropped = toasts.value.shift();
        if (dropped.timer) clearTimeout(dropped.timer);
      }
      let dur = TOAST_DURATION[t] === undefined ? 3000 : TOAST_DURATION[t];
      if (opts.duration != null) dur = opts.duration;
      if (dur > 0) item.timer = setTimeout(() => dismissToast(item.id), dur);
    }
    ctx('showToast', showToast);

    // Undoable-action toast: shows a success toast with a 10s "撤销" button
    // that runs the reverse API. Replaces the per-module kbUndoToast pattern.
    function showUndoToast(msg, undoFn) {
      showToast(msg, 'success', {
        actionLabel: '撤销',
        duration: 10000,
        onAction: async () => {
          try { await undoFn(); }
          catch (e) { showToast('撤销失败: ' + e.message, 'error'); }
        },
      });
    }
    // showUndoToast is a module-level utility, not a template binding.
    ctx('showUndoToast', showUndoToast);

    function dismissToast(id) {
      const i = toasts.value.findIndex(t => t.id === id);
      if (i >= 0) {
        const t = toasts.value[i];
        if (t.timer) clearTimeout(t.timer);
        toasts.value.splice(i, 1);
      }
    }
    view('toasts', toasts);
    view('dismissToast', dismissToast);

    const confirmModal = reactive({
      show: false,
      title: '',
      message: '',
      type: 'danger',
      requireInput: false,
      inputLabel: '',
      inputValue: '',
      inputExpected: '',
      confirmLabel: '确认',
      cancelLabel: '取消',
    });
    view('confirmModal', confirmModal);

    // A queue so overlapping showConfirm() calls don't clobber each other's
    // pending Promise (the old single-resolve design let a second confirm
    // overwrite the first's resolver, orphaning it).
    let confirmQueue = [];

    function renderConfirm() {
      const top = confirmQueue[0];
      if (!top) { confirmModal.show = false; return; }
      const o = top.opts;
      confirmModal.title = o.title || '';
      confirmModal.message = o.message || '';
      confirmModal.type = o.type || 'danger';
      confirmModal.requireInput = !!o.requireInput;
      confirmModal.inputLabel = o.inputLabel || '';
      // String()-normalize: callers pass numbers too (e.g. a rule version),
      // and the confirm path calls .trim() on this field.
      confirmModal.inputExpected = (o.inputExpected === undefined || o.inputExpected === null)
          ? '' : String(o.inputExpected);
      confirmModal.inputValue = '';
      confirmModal.confirmLabel = o.confirmLabel || '确认';
      confirmModal.cancelLabel = o.cancelLabel || '取消';
      confirmModal.show = true;
    }

    function closeConfirm(res) {
      const top = confirmQueue.shift();
      confirmModal.show = false;
      if (top) top.resolve(res);
      if (confirmQueue.length) renderConfirm();
    }

    function showConfirm(opts) {
      return new Promise((resolve) => {
        confirmQueue.push({ opts, resolve });
        if (confirmQueue.length === 1) renderConfirm();
      });
    }
    ctx('showConfirm', showConfirm);

    function confirmModalOk() {
      if (confirmModal.requireInput) {
        if (confirmModal.inputValue.trim() !== confirmModal.inputExpected.trim()) {
          showToast('确认文本不匹配', 'error');
          return;
        }
      }
      closeConfirm(true);
    }
    view('confirmModalOk', confirmModalOk);

    function confirmModalCancel() {
      closeConfirm(false);
    }
    view('confirmModalCancel', confirmModalCancel);

    // Safety net: resolve any confirm closed without going through
    // confirmModalOk/Cancel (e.g. a future direct `show = false`) as "false".
    // Normal closes are already shifted+resolved by closeConfirm, leaving the
    // queue empty so this watcher is a no-op for them.
    watch(() => confirmModal.show, (show) => {
      if (!show && confirmQueue.length) closeConfirm(false);
    });

    // Escape closes the topmost queued confirm as "false". Its typed input is
    // a confirmation phrase, not editor content — exclude from dirty tracking.
    bindModal(confirmModal, { onClose: () => closeConfirm(false), trackInput: false });

    // ===== Shared navigation state =====
    const page = ref('dashboard');
    view('page', page);
    // Top-level group navigation: 'dashboard' | 'protect' | 'system' | 'config' | 'advanced' | 'about'
    const groupPage = ref('dashboard');
    view('groupPage', groupPage);
    const dashTab = ref('overview');
    view('dashTab', dashTab);
    const advTab = ref('fingerprints');
    view('advTab', advTab);
    const cfgTab = ref('system');
    view('cfgTab', cfgTab);
    const theme = ref(document.documentElement.getAttribute('data-theme') === 'dark' ? 'dark' : 'light');
    view('theme', theme);
    const mobileNavOpen = ref(false);
    view('mobileNavOpen', mobileNavOpen);

    // ---- First-time intro tour ----
    // 引导步骤配置：导航目标 + 描述文案（先定义，view() 注册后才能引用）
    const INTRO_STEPS = [
      {
        page: 'dashboard',
        title: '仪表盘',
        body: '这是你的首页，显示连接数、请求速率、上游健康、WAF 命中和共享字典使用率。数字变红或变黄时说明需要关注。',
      },
      {
        page: 'waf',
        title: '看到攻击了？去「防护」→ WAF',
        body: '点击顶部「防护」→「WAF」→「攻击」→「命中」，这里列出所有被拦截的请求。点任意一行可展开完整详情（IP、URI、TLS 指纹、请求头），用于事后分析和调优规则。',
      },
      {
        page: 'frequency',
        title: '频率限制 — 防 CC / 暴力破解',
        body: '防护 → 频率限制。按模板一键套用登录防爆破、API 限流等场景，或用「+ 手动新建」自定义规则。规则生效后会立即限制超限请求。',
      },
      {
        page: 'kb',
        title: '内核封禁 — 系统级自动拦截',
        body: '系统 → 内核封禁。将屡教不改的恶意 IP 直接封在系统内核层。注意观察/执行模式的区别：观察只记日志，执行才会真正写入封禁表。',
      },
    ];

    const introStep = ref(0); // 0=未开始, 1-4=步骤, 5=已完成
    const introShow = ref(false);
    view('INTRO_STEPS', INTRO_STEPS);
    view('introStep', introStep);
    view('introShow', introShow);

    function startIntro() {
      introStep.value = 1;
      introShow.value = true;
    }
    function completeIntro() {
      try { localStorage.setItem('vn_seen_intro', '1'); } catch(e) {}
      introShow.value = false;
      introStep.value = 0;
    }
    function replayIntro() {
      try { localStorage.removeItem('vn_seen_intro'); } catch(e) {}
      startIntro();
    }
    view('completeIntro', completeIntro);
    view('replayIntro', replayIntro);
    view('introNext', introNext);
    view('introBack', introBack);

    function introNext() {
      const s = introStep.value;
      if (s >= INTRO_STEPS.length) { completeIntro(); return; }
      const step = INTRO_STEPS[s];
      introStep.value = s + 1;
      // Navigate to the target page/tab; wait for data load
      if (shared.navigateTo) shared.navigateTo(step.page);
    }
    function introBack() {
      const s = introStep.value;
      if (s <= 1) { completeIntro(); return; }
      const step = INTRO_STEPS[s - 2];
      introStep.value = s - 1;
      if (shared.navigateTo) shared.navigateTo(step.page);
    }

    // 登录成功后若为首次访问则弹出引导
    let _introTriggered = false;
    watch(() => store.loggedIn, (v) => {
      if (v) {
        // Start nowTick ticker so the "最后成功 X 秒前" label stays fresh.
        _startNowTick();
        // Fire intro tour on first login only.
        if (!_introTriggered) {
          _introTriggered = true;
          try {
            if (!localStorage.getItem('vn_seen_intro')) startIntro();
          } catch(e) {}
        }
      } else {
        _stopNowTick();
      }
    });

    // ---- Command palette (Ctrl+K) + keyboard shortcuts help (?) ----
    const cmdPaletteOpen = ref(false);
    const cmdQuery = ref('');
    const kbShortcutsOpen = ref(false);
    // Reuse shared modal keyboard/focus lifecycle without changing existing
    // cmdPaletteOpen / kbShortcutsOpen call sites.
    const cmdPaletteModal = reactive({ show: false });
    const kbShortcutsModal = reactive({ show: false });
    view('cmdPaletteOpen', cmdPaletteOpen);
    view('cmdQuery', cmdQuery);
    view('kbShortcutsOpen', kbShortcutsOpen);

    // Commands available in the palette; each has a label, optional shortcut,
    // and either a page target or an action callback.
    const CMD_ACTIONS = [
      { label: '仪表盘', shortcut: '1', action: () => { navigateTo('dashboard'); cmdPaletteOpen.value = false; } },
      { label: '防护 · WAF', shortcut: '2', action: () => { navigateTo('waf'); cmdPaletteOpen.value = false; } },
      { label: '防护 · 频率限制', shortcut: null, action: () => { navigateTo('frequency'); cmdPaletteOpen.value = false; } },
      { label: '防护 · IP 声誉', shortcut: null, action: () => { navigateTo('reputation'); cmdPaletteOpen.value = false; } },
      { label: '系统 · 内核封禁', shortcut: '3', action: () => { navigateTo('kb'); cmdPaletteOpen.value = false; } },
      { label: '系统 · GeoIP', shortcut: null, action: () => { navigateTo('geoip'); cmdPaletteOpen.value = false; } },
      { label: '配置管理', shortcut: '4', action: () => { navigateTo('config'); cmdPaletteOpen.value = false; } },
      { label: '高级 · TLS 指纹', shortcut: '5', action: async () => { cmdPaletteOpen.value = false; if (await navigateTo('advanced')) advTab.value = 'fingerprints'; } },
      { label: '高级 · 审计日志', shortcut: null, action: async () => { cmdPaletteOpen.value = false; if (await navigateTo('advanced')) advTab.value = 'audit'; } },
      { label: '关于', shortcut: '6', action: () => { navigateTo('about'); cmdPaletteOpen.value = false; } },
      { label: '切换深色/浅色模式', shortcut: '⌘D', action: () => { toggleTheme(); cmdPaletteOpen.value = false; } },
    ];
    ctx('CMD_ACTIONS', CMD_ACTIONS);

    // Filtered commands based on query
    const cmdFiltered = computed(() => {
      const q = cmdQuery.value.trim().toLowerCase();
      if (!q) return CMD_ACTIONS;
      return CMD_ACTIONS.filter(a => a.label.toLowerCase().includes(q));
    });
    view('cmdFiltered', cmdFiltered);

    function openCmdPalette() {
      cmdQuery.value = '';
      cmdPaletteOpen.value = true;
      Vue.nextTick(() => {
        const input = document.querySelector('#cmd-palette-input');
        if (input) input.focus();
      });
    }
    function closeCmdPalette() { cmdPaletteOpen.value = false; cmdQuery.value = ''; }
    ctx('openCmdPalette', openCmdPalette);
    view('closeCmdPalette', closeCmdPalette);
    view('cmdSelect', (action) => { action(); cmdPaletteOpen.value = false; });
    const cmdIdx = ref(0);
    view('cmdIdx', cmdIdx);
    // Watch cmdQuery: reset idx so filtered results always start at top.
    watch(cmdQuery, () => { cmdIdx.value = 0; });

    // Cmd palette keyboard nav: ↑↓ arrows, Enter, Escape
    window.addEventListener('keydown', (e) => {
      if (!cmdPaletteOpen.value) return;
      const items = document.querySelectorAll('.cmd-item');
      if (e.key === 'ArrowDown') { e.preventDefault(); cmdIdx.value = Math.min(cmdIdx.value + 1, items.length - 1); items[cmdIdx.value]?.scrollIntoView({ block: 'nearest' }); }
      else if (e.key === 'ArrowUp') { e.preventDefault(); cmdIdx.value = Math.max(cmdIdx.value - 1, 0); items[cmdIdx.value]?.scrollIntoView({ block: 'nearest' }); }
      else if (e.key === 'Enter') { e.preventDefault(); const action = cmdFiltered.value[cmdIdx.value]?.action; if (action) action(); cmdPaletteOpen.value = false; }
      // Numeric command shortcuts work while the palette query is empty;
      // once typing starts, digits are ordinary query input.
      else if (/^[1-6]$/.test(e.key) && !cmdQuery.value.trim()) {
        const action = CMD_ACTIONS.find(a => a.shortcut === e.key)?.action;
        if (action) { e.preventDefault(); action(); cmdPaletteOpen.value = false; }
      }
    });

    // Keyboard shortcuts reference list for the help modal
    const KB_SHORTCUTS = [
      ['⌘K', '打开命令面板'],
      ['?', '显示快捷键帮助'],
      ['Esc', '关闭弹窗/面板'],
      ['1–6', '全局跳转；命令面板 query 为空时执行 palette shortcut；主导航仪表盘/WAF/内核封禁/配置/高级/关于'],
      ['⌘D', '切换深色/浅色模式'],
      ['←→', '在可排序表头间移动焦点'],
      ['Enter / Space', '对聚焦的列切换排序方向'],
    ];
    view('KB_SHORTCUTS', KB_SHORTCUTS);

    // Register palette + help with shared Escape / Tab-trap / return-focus.
    watch(cmdPaletteOpen, (v) => { cmdPaletteModal.show = v; });
    watch(kbShortcutsOpen, (v) => { kbShortcutsModal.show = v; });
    bindModal(cmdPaletteModal, { label: '命令面板', onClose: () => closeCmdPalette(), trackInput: false });
    bindModal(kbShortcutsModal, { label: '快捷键帮助', onClose: () => { kbShortcutsOpen.value = false; }, trackInput: false });

    // Global keydown: Ctrl+K open palette, ? show shortcuts, Esc close either.
    // This runs BEFORE the modal Tab-trap handler so palette/shortcuts can
    // intercept even when a modal is open.
    window.addEventListener('keydown', (e) => {
      // Ctrl/Cmd+K → command palette
      if ((e.ctrlKey || e.metaKey) && e.key === 'k') {
        e.preventDefault();
        if (cmdPaletteOpen.value) closeCmdPalette();
        else openCmdPalette();
        return;
      }
      // ? → shortcuts help (only when not typing in an input)
      if (e.key === '?' && !e.ctrlKey && !e.metaKey) {
        const tag = document.activeElement && document.activeElement.tagName;
        if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') {
          e.preventDefault();
          kbShortcutsOpen.value = !kbShortcutsOpen.value;
        }
      }
      // Ctrl/Cmd+D → toggle theme (guard against typing in input fields).
      // ⚠️ Do NOT use Ctrl/Cmd+1-9 here: browsers intercept those at the UI
      // layer (tab-switching) before JavaScript ever sees them, so
      // preventDefault() is ineffective and the handler never fires.
      if ((e.ctrlKey || e.metaKey) && e.key === 'd' && !e.shiftKey) {
        const tag = document.activeElement && document.activeElement.tagName;
        if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') {
          e.preventDefault();
          toggleTheme();
        }
      }
      // Plain 1-6 → jump to top-level nav (no modifier — matches GitHub/Linear/
      // Notion convention and avoids all browser-reserved key combos).
      if (!e.ctrlKey && !e.metaKey && !e.shiftKey && !cmdPaletteOpen.value && !kbShortcutsOpen.value && !confirmModal.show) {
        const tag = document.activeElement && document.activeElement.tagName;
        if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') {
          const num = parseInt(e.key, 10);
          if (num >= 1 && num <= 6) {
            e.preventDefault();
            const targets = ['dashboard','waf','kb','config','advanced','about'];
            const t = targets[num - 1];
            if (t) { navigateTo(t); mobileNavOpen.value = false; }
          }
        }
      }
    });

    // Mobile navigation: Escape + outside click + keyboard return focus.
    function restoreMobileNavFocus() {
      const toggle = document.getElementById('mobile-nav-toggle');
      if (toggle && typeof toggle.focus === 'function') toggle.focus();
    }
    window.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && mobileNavOpen.value) {
        e.preventDefault();
        mobileNavOpen.value = false;
        restoreMobileNavFocus();
      }
    });
    document.addEventListener('click', (e) => {
      if (!mobileNavOpen.value) return;
      const target = e.target;
      const inside = target && typeof target.closest === 'function' && target.closest('#topnav');
      if (!inside) mobileNavOpen.value = false;
    });

    // view('theme', theme); is BELOW — keep intro setup here, defer onLogout
    // registration until logoutHooks exists (see the block after line ~680).

    function toggleTheme() {
      const newTheme = theme.value === 'dark' ? 'light' : 'dark';
      theme.value = newTheme;
      document.documentElement.setAttribute('data-theme', newTheme);
      try { localStorage.setItem('vn_theme', newTheme); } catch(e) {}
    }
    view('toggleTheme', toggleTheme);

    // ===== Shared data state (populated by domain modules) =====
    const loading = ref(false);
    view('loading', loading);
    const loginUser = ref('');
    view('loginUser', loginUser);
    const loginPass = ref('');
    view('loginPass', loginPass);
    const loginError = ref('');
    view('loginError', loginError);
    // Login field helpers: password visibility toggle + Caps Lock detection
    // (the two most common causes of a mistyped admin password).
    const loginPassVisible = ref(false);
    view('loginPassVisible', loginPassVisible);
    const loginCapsLock = ref(false);
    view('loginCapsLock', loginCapsLock);
    // One-shot flag: set when api() force-ends the session (401 self-heal
    // failed), shown as a notice on the login page so an involuntary kick
    // isn't silent. Cleared on the next successful login.
    const sessionExpiredNotice = ref(false);
    view('sessionExpiredNotice', sessionExpiredNotice);
    const status = ref({});
    ctx('status', status);
    const connHistory = ref([]);
    view('connHistory', connHistory);
    const cfg = ref({});
    view('cfg', cfg);
    const healthData = ref({});
    view('healthData', healthData);
    const overview = ref({});
    view('overview', overview);
    const dictUsage = ref([]);
    view('dictUsage', dictUsage);
    const rawJson = ref('');
    view('rawJson', rawJson);
    // Set by the JSON editor textarea's @input; cleared whenever loadConfig()
    // re-syncs the textarea from saved state (load/save/import paths).
    const jsonDirty = ref(false);
    view('jsonDirty', jsonDirty);
    const jsonError = ref('');
    view('jsonError', jsonError);
    watch(rawJson, (val) => {
      jsonError.value = '';
      if (!val) return;
      try { JSON.parse(val); } catch (e) { jsonError.value = 'JSON: ' + e.message; }
    });
    const jsonSaving = ref(false);
    view('jsonSaving', jsonSaving);
    const statsData = ref(null);
    view('statsData', statsData);
    const statsType = ref('long');
    view('statsType', statsType);
    const statsHost = ref('');
    view('statsHost', statsHost);
    const statsHosts = ref([]);
    view('statsHosts', statsHosts);
    const statsError = ref('');
    view('statsError', statsError);
    const expandedUri = ref(null);
    view('expandedUri', expandedUri);
    const editMatcherModal = reactive({ show: false, name: '', conditions: '' });
    view('editMatcherModal', editMatcherModal);

    // versionInfo / topPaths are shared between dashboard (loader) and other
    // modules (advanced/about). Owned here to avoid load-order coupling.
    const versionInfo = ref({ version: '', commit: '' });
    view('versionInfo', versionInfo);
    const topPaths = ref([]);
    view('topPaths', topPaths);

    // Shared audit filter state (used by advanced/audit module)
    const auditFilterUser = ref('');
    view('auditFilterUser', auditFilterUser);
    const auditFilterAction = ref('');
    view('auditFilterAction', auditFilterAction);
    const auditFilterSince = ref('');
    view('auditFilterSince', auditFilterSince);
    const auditFilterUntil = ref('');
    view('auditFilterUntil', auditFilterUntil);

    // Expose core utilities
    ctx('api', api);
    view('isValidIpLiteral', isValidIpLiteral);
    ctx('refreshCsrf', refreshCsrf);
    ctx('refreshCsrfOnce', refreshCsrfOnce);
    ctx('csrfToken', () => csrfToken); // getter for current token
    ctx('clearCsrf', () => { csrfToken = null; });

    // Audit ring buffer size — must match core/audit.lua RING_SIZE (1000).
    // Used by vn-advanced.js and vn-kb.js for the audit API limit.
    const AUDIT_LIMIT = 1000;
    ctx('AUDIT_LIMIT', AUDIT_LIMIT);

    // ---- Polling registry ----
    // Refresh transparency: pause switch + per-poll freshness. Two timestamps
    // are kept per poller — when it was last ASKED and when it last SUCCEEDED.
    // The old badge only tracked the request, so a backend returning 502 kept
    // the label at "1 秒前" and made stale data look fresh. Only a successful
    // load advances the displayed age now; a failure flips the badge to an
    // explicit "更新失败" state with the last-success age.
    const autoRefreshPaused = ref(false);
    view('autoRefreshPaused', autoRefreshPaused);
    // name -> { okAt, triedAt, error, failures, inFlight, nextAt }
    const pollState = reactive({});
    // Names of pollers whose timer is currently running. Declared before the
    // refreshStatus computed because the Node init gate evaluates computed()
    // immediately (unlike Vue), so a later const would be in its TDZ. Internal
    // only — the template reads refreshStatus, not this list.
    const activePollNames = ref([]);
    const nowTick = ref(Date.now());
    // nowTick drives the "最后成功 X 秒前" label. Run only while logged in so
    // the interval is killed on logout (consistent with registerPoll semantics).
    let _nowTickTimer = null;
    function _startNowTick() { if (_nowTickTimer) return; _nowTickTimer = setInterval(() => { nowTick.value = Date.now(); }, 1000); }
    function _stopNowTick() { if (!_nowTickTimer) return; clearInterval(_nowTickTimer); _nowTickTimer = null; }
    // Human labels for poll failures — "overview 自动刷新失败" means nothing
    // to an operator; the card name does.
    const POLL_LABELS = {
        status: '连接状态', overview: '概览', live: '实时流量',
        health: '上游健康', wafTrend: '攻击趋势', dictDiag: '字典诊断',
    };
    function pollStateOf(name) {
        if (!pollState[name]) {
            pollState[name] = { okAt: 0, triedAt: 0, error: '', failures: 0, inFlight: false, nextAt: 0 };
        }
        return pollState[name];
    }
    const refreshStatus = computed(() => {
        const names = activePollNames.value;
        if (!names.length || !store.loggedIn) return { level: 'idle', text: '', failed: 0 };
        let newestOk = 0, failed = 0, firstErr = '';
        for (const n of names) {
            const st = pollState[n];
            if (!st) continue;
            if (st.error) { failed++; if (!firstErr) firstErr = st.error; }
            else if (st.okAt > newestOk) newestOk = st.okAt;
        }
        const age = newestOk ? Math.max(0, Math.floor((nowTick.value - newestOk) / 1000)) : -1;
        const ago = age < 0 ? '尚无成功数据' : (age < 5 ? '刚刚' : age + ' 秒前');
        if (failed) {
            return { level: 'err', text: '更新失败 · 最后成功 ' + ago, failed, error: firstErr };
        }
        if (age < 0) return { level: 'pending', text: '加载中…', failed: 0 };
        return { level: 'ok', text: age < 5 ? '刚刚更新' : '最后成功 ' + ago, failed: 0 };
    });
    view('refreshStatus', refreshStatus);
    // Pages where an active poller exists — badge only shown when the current
    // page is one of these. Without this guard, the badge would display a
    // stale "last updated N seconds ago" on pages (waf, kb, advanced, etc.)
    // that have no live auto-refresh at all.
    const pollActivePages = ref([]);
    view('pollActivePages', pollActivePages);
    function refreshPollActivePages() {
        // Read declared pages from poll specs for active timers.
        const result = new Set();
        const names = [];
        for (const [name, p] of polls) {
            if (p.timer !== null) {
                names.push(name);
                for (const pg of p.pages) result.add(pg);
            }
        }
        pollActivePages.value = [...result];
        activePollNames.value = names;
    }
    // Re-evaluate on navigation so the badge reflects the current page
    // regardless of watch-registration order (syncPolls may run before or
    // after this watcher; calling refreshPollActivePages at the end of
    // syncPolls is the canonical trigger point).
    watch([page, dashTab, cfgTab], refreshPollActivePages);
    function toggleAutoRefresh() {
        autoRefreshPaused.value = !autoRefreshPaused.value;
        syncPolls();
    }
    view('toggleAutoRefresh', toggleAutoRefresh);

    // Central lifecycle for every auto-refresh poller. Each poller declares an
    // `active()` predicate; syncPolls() reconciles start/stop on navigation.
    // Pollers MUST register here instead of wiring ad-hoc per-page watches -
    // ad-hoc clear logic is how the status/overview/health timer leak crept in.
    const polls = new Map();

    function registerPoll(name, spec) {
        if (polls.has(name)) {
            const msg = 'Duplicate poll registration: ' + name;
            console.error('[VeryNginx] ' + msg);
            if (window.VN && window.VN._dups) window.VN._dups.push(msg);
            return;
        }
        polls.set(name, {
            name,
            active: spec.active,
            interval: spec.interval,
            // A poller may declare its loader as `load` or as `run`. The
            // dict-diagnostics poller used `run:`, and only `load` was copied
            // here, so `run` was silently dropped, poll.load stayed undefined,
            // and every tick of that poller failed with
            // "poll.load is not a function" — on the overview tab, once a
            // minute, for as long as the panel was open there. Accept both.
            load: spec.load || spec.run,
            timer: null,
            // Declared pages this poller covers. Used by refreshPollActivePages
            // so the badge knows which page to show on without depending on
            // timer state or hard-coded name checks.
            pages: spec.pages || [],
        });
    }

    function syncPolls() {
        if (!store.loggedIn) { stopAllPolls(); return; }
        // Two independent pause sources: the user switch and a hidden tab.
        // Nothing polls in the background — a dashboard left open overnight
        // used to fire thousands of requests (and re-read access logs) while
        // nobody was looking. On return, syncPolls() loads every active poller
        // immediately, so the first frame back is fresh.
        if (autoRefreshPaused.value || (typeof document !== 'undefined' && document.hidden)) {
            stopAllPolls();
            return;
        }
        for (const poll of polls.values()) {
            const shouldRun = poll.active();
            if (shouldRun && poll.timer === null) {
                poll.timer = setInterval(() => runPollLoad(poll), poll.interval);
                runPollLoad(poll);
            } else if (!shouldRun && poll.timer !== null) {
                clearInterval(poll.timer);
                poll.timer = null;
            }
        }
        refreshPollActivePages();
    }

    // Run one poller tick. Three guards live here rather than in each loader:
    //  1. single-flight — a slow backend must not stack overlapping requests
    //     (the fixed interval keeps ticking; extra ticks are simply skipped);
    //  2. exponential backoff on failure (interval × 2^n, capped at 60s) so a
    //     down backend isn't hammered every 3s;
    //  3. one toast per failure streak (at the 3rd miss) plus a recovery toast,
    //     instead of an error every tick or a silent stale view.
    function runPollLoad(poll, force) {
        const st = pollStateOf(poll.name);
        if (st.inFlight) return Promise.resolve();
        if (!force && st.nextAt && Date.now() < st.nextAt) return Promise.resolve();
        st.inFlight = true;
        st.triedAt = Date.now();
        return Promise.resolve()
            .then(() => poll.load())
            .then(() => {
                const recovered = st.failures >= 3;
                st.okAt = Date.now();
                st.error = '';
                st.failures = 0;
                st.nextAt = 0;
                if (recovered) showToast((POLL_LABELS[poll.name] || poll.name) + ' 自动刷新已恢复', 'success', { duration: 3000 });
            })
            .catch((e) => {
                const msg = (e && e.message) ? e.message : String(e);
                // Session expiry is handled centrally (login page). Counting it
                // as a data failure would flash "更新失败" on the way out.
                if (msg === 'session_expired') return;
                st.failures += 1;
                st.error = msg;
                st.nextAt = Date.now() + Math.min(poll.interval * Math.pow(2, Math.min(st.failures, 5)), 60000);
                console.error('[VeryNginx] poll load failed (' + poll.name + '): ' + msg);
                if (st.failures === 3) {
                    showToast((POLL_LABELS[poll.name] || poll.name) + ' 自动刷新失败：' + msg + '（将自动重试）', 'error', { duration: 8000 });
                }
            })
            .finally(() => { st.inFlight = false; });
    }

    // "立即刷新": force every active poller once, ignoring backoff. The badge
    // only offered pause/resume; there was no way to say "I fixed it, check now".
    function refreshNow() {
        for (const [name, poll] of polls) {
            if (poll.timer !== null) {
                pollStateOf(name).nextAt = 0;
                runPollLoad(poll, true);
            }
        }
    }
    view('refreshNow', refreshNow);

    // Resume polling when the tab becomes visible again (and stop it when it
    // goes away). Registered outside syncPolls so the user switch and the
    // visibility state stay independent.
    if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
        document.addEventListener('visibilitychange', () => {
            if (document.hidden) {
                stopAllPolls();
                refreshPollActivePages();
            } else {
                syncPolls();
            }
        });
    }

    function stopAllPolls() {
        for (const poll of polls.values()) {
            if (poll.timer !== null) {
                clearInterval(poll.timer);
                poll.timer = null;
            }
        }
    }

    ctx('registerPoll', registerPoll);
    ctx('syncPolls', syncPolls);
    ctx('stopAllPolls', stopAllPolls);
    ctx('refreshPollActivePages', refreshPollActivePages);

    // ---- Global navigation ----
    // Central navigation handler — all topnav links use this.
    // Data loading is explicit per-page; pages not listed rely on watches
    // (dashboard → syncPolls/stats, config → vn-config watch, advanced → vn-dashboard watch).
    // Cross-module functions are late-bound via shared to avoid load-order coupling.
    async function navigateTo(newPage) {
      // Unsaved-change guard across every editor (KB form, rule/matcher/WAF
      // editors via modal input tracking, JSON editor). Confirm -> discard.
      const unsaved = collectUnsaved();
      if (unsaved.length) {
        if (!await showConfirm({
          title: '未保存的更改',
          message: `${unsaved.join('、')}有未保存的更改，离开将丢失。确定放弃并离开？`,
          type: 'warning',
        })) return false;
        discardUnsaved();
      }
      page.value = newPage;
      // Sync top-level group based on target page
      if (newPage === 'dashboard') groupPage.value = 'dashboard';
      else if (['waf', 'frequency', 'reputation'].includes(newPage)) groupPage.value = 'protect';
      else if (['geoip', 'kb'].includes(newPage)) groupPage.value = 'system';
      else if (newPage === 'config') groupPage.value = 'config';
      else if (newPage === 'advanced') groupPage.value = 'advanced';
      else if (newPage === 'about') groupPage.value = 'about';
      // Per-page data loading
      if (newPage === 'waf') { if (shared.loadWafData) await shared.loadWafData(); }
      else if (newPage === 'frequency') { if (shared.loadFrequencyData) await shared.loadFrequencyData(); }
      else if (newPage === 'reputation') { if (shared.loadRepData) await shared.loadRepData(); }
      else if (newPage === 'geoip') { if (shared.loadGeoIP) await shared.loadGeoIP(); if (shared.loadGeoIPStatus) await shared.loadGeoIPStatus(); }
      else if (newPage === 'kb') { if (shared.loadKbData) await shared.loadKbData(); }
      return true;
    }
    view('navigateTo', navigateTo);

    // ---- Unsaved-change guard registry ----
    // Non-modal editors (KB settings form, config JSON textarea) register a
    // {label, isDirty, discard} triple; modal editors are tracked automatically
    // by bindModal() via delegated input listeners. collectUnsaved() feeds both
    // the in-app navigation guard and the beforeunload safety net.
    const dirtyGuards = [];
    function registerDirtyGuard(label, isDirty, discard) {
      dirtyGuards.push({ label, isDirty, discard });
    }
    ctx('registerDirtyGuard', registerDirtyGuard);

    function collectUnsaved() {
      const labels = [];
      for (const g of dirtyGuards) {
        let d = false;
        try { d = !!g.isDirty(); } catch (_) { /* treat as clean */ }
        if (d) labels.push(g.label);
      }
      for (const en of modalStack) {
        if (en.dirty && en.label) labels.push(en.label);
      }
      return labels;
    }
    ctx('collectUnsaved', collectUnsaved);

    function discardUnsaved() {
      for (const g of dirtyGuards) {
        let d = false;
        try { d = !!g.isDirty(); } catch (_) { /* already clean */ }
        if (d) { try { g.discard(); } catch (_) { /* keep going */ } }
      }
      for (const en of modalStack) {
        if (en.dirty) en.modal.show = false;
      }
    }
    ctx('discardUnsaved', discardUnsaved);

    window.addEventListener('beforeunload', (e) => {
      if (!collectUnsaved().length) return;
      e.preventDefault();
      e.returnValue = '';
    });

    registerDirtyGuard('配置 JSON 编辑器',
      () => jsonDirty.value,
      () => { rawJson.value = JSON.stringify(cfg.value || {}, null, 2); jsonDirty.value = false; });

    // ---- Logout hooks ----
    // Modules register a callback here so that logging out can wipe their
    // per-session data (otherwise a re-login as a different account flashes
    // the previous session's records). doLogout() calls runLogoutHooks().
    const logoutHooks = [];
    function onLogout(cb) { if (typeof cb === 'function') logoutHooks.push(cb); }
    ctx('onLogout', onLogout);
    // Defer intro logout hook registration until logoutHooks is initialized.
    if (typeof introStep !== 'undefined') {
      onLogout(() => {
        _introTriggered = false;
        try { localStorage.removeItem('vn_seen_intro'); } catch(e) {}
        introShow.value = false;
        introStep.value = 0;
      });
    }
    function runLogoutHooks() {
      for (const cb of logoutHooks) {
        try { cb(); } catch (e) { console.error('[VeryNginx] logout hook failed', e); }
      }
    }
    ctx('runLogoutHooks', runLogoutHooks);

    // ---- Stale-response guard ----
    // Returns a guard for one resource. Call mark() before an async fetch and
    // isCurrent(token) after it; if a newer request started in the meantime the
    // older response is ignored (prevents slow out-of-order responses from
    // overwriting fresh state when the user switches filters/pages quickly).
    function createStaleGuard() {
      let n = 0;
      return {
        mark: () => ++n,
        isCurrent: (t) => t === n,
      };
    }
    ctx('createStaleGuard', createStaleGuard);

    // ---- Table sort/filter toolkit ----
    // Client-side instant filter + click-to-sort over the rows already loaded
    // (server-paginated tables therefore sort/filter within the current page).
    // Expose one instance per table as a single view() binding and use it from
    // the template as: v-model="t.state.filter", v-for="r in t.rows",
    // th @click="t.sortBy('col')". A third click on the same column clears
    // sorting; nulls always sort last.
    // Keyboard: columns are focusable (tabindex=0 via CSS class), ArrowRight
    // / ArrowLeft walk the column list; Enter/Space delegates to @click handler.
    function createTableTools(sourceRef) {
      const state = reactive({ sortKey: '', sortDir: 1, filter: '' });
      const rows = computed(() => {
        let list = (sourceRef && sourceRef.value) || [];
        if (Array.isArray(list)) list = list.filter(r => r && typeof r === 'object');
        const q = state.filter.trim().toLowerCase();
        if (q) list = list.filter(r => JSON.stringify(r).toLowerCase().includes(q));
        if (!state.sortKey) return list;
        const k = state.sortKey;
        const dir = state.sortDir;
        return [...list].sort((a, b) => {
          const va = a ? a[k] : undefined;
          const vb = b ? b[k] : undefined;
          if (va == null && vb == null) return 0;
          if (va == null || vb == null) return va == null ? 1 : -1;
          if (typeof va === 'number' && typeof vb === 'number') return (va - vb) * dir;
          return String(va).localeCompare(String(vb)) * dir;
        });
      });
      function sortBy(key) {
        if (state.sortKey === key) {
          if (state.sortDir === 1) { state.sortDir = -1; }
          else { state.sortKey = ''; state.sortDir = 1; }
        } else {
          state.sortKey = key;
          state.sortDir = 1;
        }
      }
      const sortKeys = [];
      // MUST be reactive(): template ref-unwrapping is SHALLOW — a computed
      // inside a PLAIN returned object stays a ref, so v-for="r in t.rows"
      // iterates the ref instance itself and any r.id access throws,
      // white-screening the subtree (proxyRefs unwraps only setup() top-level
      // or reactive() members). reactive() unwraps `rows` to the array.
      // Consequence for script code: read `.rows` DIRECTLY (no .value).
      return reactive({ state, rows, sortBy, sortKeys });
    }
    ctx('createTableTools', createTableTools);
    // Global delegated listener for sortable-table keyboard interaction.
    // Arrow keys need sortKeys populated; Enter/Space delegates to the
    // existing @click handler (th.click()) which already has the correct
    // tools reference via Vue's template closure. This avoids any
    // table↔tools mapping issues.
    if (typeof document !== 'undefined') {
      document.addEventListener('keydown', (e) => {
        if (!e.target || !e.target.closest) return;
        const th = e.target.closest('th.sortable[tabindex="0"]');
        if (!th) return;
        const col = th.getAttribute('data-sort-col');
        if (!col) return;
        const table = th.closest('table');
        if (!table) return;
        // Lazy-populate sortKeys for Arrow navigation on first keystroke.
        if (!table.__vnTools) {
          const keys = [];
          for (const t of table.querySelectorAll('th.sortable[tabindex="0"]')) {
            const k = t.getAttribute('data-sort-col');
            if (k && !keys.includes(k)) keys.push(k);
          }
          table.__vnTools = { sortKeys: keys };
        }
        const keys = table.__vnTools.sortKeys || [];
        const idx = keys.indexOf(col);
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          // Delegate to the template @click handler which has the correct
          // tools bound via closure — no mapping ambiguity.
          th.click();
        } else if (e.key === 'ArrowRight') {
          e.preventDefault();
          const next = keys[(idx + 1) % Math.max(keys.length, 1)];
          if (next) table.querySelector(`th[data-sort-col="${CSS.escape(next)}"]`)?.focus();
        } else if (e.key === 'ArrowLeft') {
          e.preventDefault();
          const prev = keys[(idx - 1 + Math.max(keys.length, 1)) % Math.max(keys.length, 1)];
          if (prev) table.querySelector(`th[data-sort-col="${CSS.escape(prev)}"]`)?.focus();
        }
      });
    }

    // ---- Safe list coercion ----
    // API arrays must never hand null/undefined ITEMS to a v-for: a single
    // corrupt entry crashes the whole render ("Cannot read properties of
    // undefined (reading 'id')"). Use for every list assigned from a response.
    function asList(v) {
      return (Array.isArray(v) ? v : []).filter(r => r != null);
    }
    ctx('asList', asList);

    // Render a value that may not have arrived yet. "0" is a real reading
    // (0 connections, 0 hits); undefined/null is "we don't know yet" and must
    // not be painted as a reassuring zero.
    function numOrDash(v) {
      return (v === undefined || v === null || v === '') ? '—' : Number(v).toLocaleString();
    }
    view('numOrDash', numOrDash);

    // aria-sort for a sortable column, driven by the table tools state.
    function ariaSort(tools, key) {
      if (!tools || !tools.state || tools.state.sortKey !== key) return 'none';
      return tools.state.sortDir === 1 ? 'ascending' : 'descending';
    }
    view('ariaSort', ariaSort);

    // ---- Clipboard ----
    // Clipboard API requires a secure context; fall back to a temporary
    // textarea + execCommand for plain-http deployments.
    async function copyText(text) {
      const s = String(text == null ? '' : text);
      try {
        if (navigator.clipboard && window.isSecureContext) {
          await navigator.clipboard.writeText(s);
          showToast('已复制到剪贴板', 'success');
          return true;
        }
      } catch (e) { /* fall through to legacy path */ }
      try {
        const ta = document.createElement('textarea');
        ta.value = s;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        const ok = document.execCommand('copy');
        document.body.removeChild(ta);
        showToast(ok ? '已复制到剪贴板' : '复制失败', ok ? 'success' : 'error');
        return ok;
      } catch (e) {
        showToast('复制失败', 'error');
        return false;
      }
    }
    view('copyText', copyText);

    // Cross-page drill-downs. A WAF hit shows an IP but the reputation detail
    // modal only exists on the reputation page, so copy+paste was the only
    // way to get from "who is this" to "what do we know about it".
    async function openIpReputation(ip) {
      if (!ip) return;
      await navigateTo('reputation');
      if (shared.repOpenDetail) shared.repOpenDetail(ip, 'overview');
    }
    view('openIpReputation', openIpReputation);

    // Live-traffic host -> per-host request stats (the host filter already
    // exists on the stats tab; it just wasn't reachable from the card).
    async function openHostStats(host) {
      if (!host) return;
      await navigateTo('dashboard');
      if (shared.dashTab) shared.dashTab.value = 'stats';
      if (shared.statsHost) shared.statsHost.value = host;
      if (shared.loadStats) shared.loadStats();
    }
    view('openHostStats', openHostStats);

    // ---- Visual matcher builder -------------------------------------------
    // Hand-writing matcher JSON in production is error-prone. This builder
    // edits a CONDITION MODEL (rows + AND/OR/NOT logic) and emits the exact
    // JSON the matcher module expects. It writes back into whichever editor
    // field opened it (registered by name via ctx('mbBindTarget')), so no
    // save path changes: editors still JSON.parse their own field on save.
    const MB_FIELDS = [
      { key: 'URI', label: 'URI 路径', named: false, ph: '/admin' },
      { key: 'IP', label: '客户端 IP', named: false, ph: '203.0.113.10' },
      { key: 'UserAgent', label: 'User-Agent', named: false, ph: '(?:curl|Go-http-client)' },
      { key: 'Host', label: 'Host 域名', named: false, ph: 'example.com' },
      { key: 'Referer', label: 'Referer', named: false, ph: 'evil.example' },
      { key: 'Method', label: '请求方法', named: false, ph: 'POST' },
      { key: 'Args', label: 'URL/表单参数', named: true, ph: 'union select' },
      { key: 'Header', label: '请求头', named: true, ph: 'X-Forwarded-For' },
      { key: 'Cookie', label: 'Cookie', named: true, ph: 'session=' },
    ];
    const MB_OPS = [
      { key: '≈', label: '正则匹配 (≈)' },
      { key: '!≈', label: '正则不匹配 (!≈)' },
      { key: '=', label: '精确相等 (=)' },
      { key: '*', label: '存在任意值 (*)' },
    ];
    const mbTargets = {}; // name -> { get, set }
    const mb = reactive({
      show: false, target: '', mode: 'visual', logic: 'single',
      rows: [], json: '', error: '',
    });

    function mbBindTarget(name, get, set) { mbTargets[name] = { get, set }; }
    ctx('mbBindTarget', mbBindTarget);

    function mbNewRow() {
      return { field: 'URI', nameOp: '=', nameVal: '', op: '≈', value: '' };
    }

    // Parse a matcher definition object into rows + logic. Supports the
    // single-condition shape {Field:{...}} and Composite (one level; nested
    // composites are left as raw JSON rather than silently mangled).
    // Normalize a matcher to the clean authoring form mbParse accepts, so a
    // matcher in its COMPILED RUNTIME form visualizes too. The matcher engine
    // itself ignores '_'-prefixed keys and prefers _sorted_conditions
    // (matcher/init.lua precompute + compile_runtime_snapshot add _matcher_crc
    // / _sorted_conditions and inner duplicate copies); the builder did not.
    function mbNormalizeMatcher(obj) {
      if (Array.isArray(obj)) return obj.map(mbNormalizeMatcher);
      if (!obj || typeof obj !== 'object') return obj;
      const out = {};
      for (const k of Object.keys(obj)) {
        if (k.charAt(0) === '_') continue;   // drop compile-time metadata
        out[k] = mbNormalizeMatcher(obj[k]);
      }
      // If nothing authored remains, unpack the compiled mirror list
      // _sorted_conditions ([{type, cond, order}]) back into a matcher.
      if (Object.keys(out).length === 0
          && Array.isArray(obj._sorted_conditions) && obj._sorted_conditions.length) {
        return mbRebuildSorted(obj._sorted_conditions);
      }
      return out;
    }
    function mbRebuildSorted(sorted) {
      const items = (sorted || []).filter(s => s && typeof s.type === 'string' && s.cond);
      const conds = items.map(s => ({ [s.type]: mbNormalizeMatcher(s.cond) }));
      if (conds.length === 0) return {};
      if (conds.length === 1) return conds[0];
      return { Composite: { operator: 'AND', conditions: conds } };
    }
    function mbParse(obj) {
      if (!obj || typeof obj !== 'object' || Array.isArray(obj)) throw new Error('匹配器必须是 JSON 对象');
      obj = mbNormalizeMatcher(obj);
      if (!obj || typeof obj !== 'object' || Array.isArray(obj)) throw new Error('匹配器必须是 JSON 对象');
      const keys = Object.keys(obj);
      if (keys.length === 1 && keys[0] === 'Composite') {
        const c = obj.Composite || {};
        if (c.operator !== undefined && !['AND', 'OR', 'NOT'].includes(c.operator)) {
          throw new Error('无法可视化编辑未知 Composite 运算 ' + c.operator + '；请保留 JSON 模式');
        }
        const logic = c.operator === undefined ? 'OR' : c.operator;
        if (!Array.isArray(c.conditions) || c.conditions.length === 0) throw new Error('Composite.conditions 不能为空');
        const rows = [];
        for (const cond of c.conditions) {
          const inner = mbParseCondition(cond);
          if (inner === null) throw new Error('嵌套 Composite 暂不支持可视化编辑，请用 JSON 模式');
          rows.push(inner);
        }
        return { logic, rows };
      }
      if (keys.length === 1) {
        return { logic: 'single', rows: [mbParseCondition({ [keys[0]]: obj[keys[0]] })] };
      }
      throw new Error('顶层只能有一个字段或 Composite；多条件请用 Composite 包裹');
    }

    function mbParseCondition(cond) {
      if (!cond || typeof cond !== 'object') throw new Error('条件必须是对象');
      const keys = Object.keys(cond);
      if (keys.length !== 1) throw new Error('每个条件只能有一个字段');
      if (keys[0] === 'Composite') return null;
      const field = keys[0];
      const c = cond[field];
      if (!c || typeof c !== 'object') throw new Error('字段 ' + field + ' 的条件必须是对象');
      if (!MB_FIELDS.some(f => f.key === field)) {
        throw new Error('无法可视化编辑未知字段 ' + field + '；请保留 JSON 模式');
      }
      if (c.operator !== undefined && !['≈', '!≈', '=', '*'].includes(c.operator)) {
        throw new Error('无法可视化编辑未知运算 ' + c.operator + '；请保留 JSON 模式');
      }
      if (c.name_operator !== undefined && !['=', '≈', '*'].includes(c.name_operator)) {
        throw new Error('无法可视化编辑未知名称运算 ' + c.name_operator + '；请保留 JSON 模式');
      }
      const row = mbNewRow();
      row.field = field;
      row.op = c.operator === undefined ? '≈' : c.operator;
      row.value = c.value != null ? String(c.value) : '';
      row.nameOp = c.name_operator === undefined ? '=' : c.name_operator;
      row.nameVal = c.name_value != null ? String(c.name_value) : '';
      return row;
    }

    function mbFieldNamed(field) {
      const f = MB_FIELDS.find(x => x.key === field);
      return !!(f && f.named);
    }
    function mbAddRow() { mb.rows.push(mbNewRow()); mbEmit(); }
    function mbRemoveRow(i) { if (mb.rows.length > 1) { mb.rows.splice(i, 1); mbEmit(); } }
    function mbMoveRow(i, delta) {
      const j = i + delta;
      if (j < 0 || j >= mb.rows.length) return;
      const r = mb.rows[i]; mb.rows[i] = mb.rows[j]; mb.rows[j] = r; mbEmit();
    }

    function mbEmit() {
      const conditions = mb.rows.map(r => {
        const c = { operator: r.op };
        if (r.op !== '*') c.value = r.value;
        if (mbFieldNamed(r.field)) {
          c.name_operator = r.nameOp;
          if (r.nameOp !== '*') c.name_value = r.nameVal;
        }
        return { [r.field]: c };
      });
      let obj;
      if (mb.logic === 'single' && conditions.length === 1) obj = conditions[0];
      else obj = { Composite: { operator: mb.logic === 'single' ? 'OR' : mb.logic, conditions } };
      mb.json = JSON.stringify(obj, null, 2);
      mb.error = '';
    }

    function mbOpen(name) {
      const t = mbTargets[name];
      if (!t) { showToast('该编辑器未注册条件构建器', 'error'); return; }
      mb.target = name; mb.show = true; mb.error = ''; mb.mode = 'visual';
      const raw = t.get();
      try {
        const obj = JSON.parse(raw && raw.trim() ? raw : '{}');
        const parsed = mbParse(obj);
        mb.logic = parsed.logic; mb.rows = parsed.rows.length ? parsed.rows : [mbNewRow()];
        mbEmit();
      } catch (e) {
        mb.mode = 'json'; mb.json = raw || '{}'; mb.error = '无法可视化解析现有匹配器：' + e.message;
      }
    }
    function mbRawToRows() {
      try {
        const parsed = mbParse(JSON.parse(mb.json));
        mb.logic = parsed.logic; mb.rows = parsed.rows.length ? parsed.rows : [mbNewRow()];
        mb.mode = 'visual'; mb.error = '';
        return true;
      } catch (e) { mb.error = e.message; return false; }
    }
    function mbMode(m) {
      if (m === mb.mode) return;
      if (m === 'visual') {
        // Only switch to visual when the JSON parses cleanly; on failure stay
        // in JSON mode with the error shown instead of rendering stale rows
        // from a previous visualization.
        mbRawToRows();
        return;
      }
      mb.error = ''; mb.mode = m;
    }
    function mbApply() {
      const t = mbTargets[mb.target];
      if (!t) { showToast('该编辑器未注册条件构建器', 'error'); return; }
      if (mb.mode === 'json') {
        try { JSON.parse(mb.json); } catch (e) { mb.error = 'JSON 语法错误：' + e.message; return; }
      } else { mbEmit(); }
      t.set(mb.json);
      mb.show = false;
      showToast('条件已写入编辑器，保存规则后生效', 'success');
    }

    view('mb', mb);
    view('mbFields', MB_FIELDS);
    view('mbOps', MB_OPS);
    view('mbFieldNamed', mbFieldNamed);
    view('mbAddRow', mbAddRow);
    view('mbRemoveRow', mbRemoveRow);
    view('mbMoveRow', mbMoveRow);
    view('mbEmit', mbEmit);
    view('mbOpen', mbOpen);
    view('mbMode', mbMode);
    view('mbRawToRows', mbRawToRows);
    view('mbApply', mbApply);

    // Shared keyboard + focus lifecycle for the condition builder (opened
    // inside WAF / frequency / config editors); it previously lacked
    // Escape, focus trapping, return-focus and dialog naming.
    bindModal(mb, { label: '条件构建器' });

    // ---- Table accessible names ----
    // 54 tables, mostly built inline in the template with no caption. Rather
    // than hand-name every one (and forget the next), derive a name from the
    // nearest heading/strong and set aria-label. A MutationObserver keeps it
    // correct for tables that only exist on a tab that is opened later.
    function describeTable(table) {
      if (table.getAttribute('aria-label') || table.querySelector('caption')) return;
      let el = table.previousElementSibling;
      let label = '';
      while (el && !label) {
        if (/^(STRONG|H2|H3|H4)$/.test(el.tagName)) {
          label = (el.textContent || '').trim();
        } else if (el.matches && el.matches('.card, .config-section')) {
          const h = el.querySelector('strong, h2, h3, h4');
          if (h) label = (h.textContent || '').trim();
        }
        el = el.previousElementSibling;
      }
      if (label) table.setAttribute('aria-label', label.replace(/\s+/g, ' ').slice(0, 80));
    }
    function scanTables() {
      if (typeof document === 'undefined' || typeof document.querySelectorAll !== 'function') return;
      const tables = document.querySelectorAll('#app table');
      for (const t of tables) describeTable(t);
    }
    let _tableScanQueued = false;
    function queueTableScan() {
      if (_tableScanQueued) return;
      _tableScanQueued = true;
      Promise.resolve().then(() => { _tableScanQueued = false; scanTables(); });
    }
    if (typeof MutationObserver !== 'undefined' && typeof document !== 'undefined'
        && typeof document.getElementById === 'function') {
      const root = document.getElementById('app');
      if (root) new MutationObserver(queueTableScan).observe(root, { childList: true, subtree: true });
    }
    watch([page, dashTab, cfgTab], queueTableScan);

    // ---- Modal keyboard accessibility ----
    // One composable for every dialog: Escape closes the topmost modal, focus
    // moves to its first field on open and returns to the opener on close,
    // and Tab is trapped inside the dialog so it can't wander to the page
    // behind it. Modals register via bindModal(modal[, {onClose}]); the stack
    // handles confirm-over-modal nesting.
    const modalStack = [];

    function modalFocusable(el) {
      return Array.from(el.querySelectorAll(
        'input:not([disabled]):not([type="hidden"]), select:not([disabled]), textarea:not([disabled]), button:not([disabled]), [tabindex]:not([tabindex="-1"])'
      )).filter(x => x.offsetWidth > 0 || x.offsetHeight > 0);
    }

    function topModalOverlay() {
      const overlays = document.querySelectorAll('.modal-overlay,.cmd-overlay');
      return overlays.length ? overlays[overlays.length - 1] : null;
    }

    window.addEventListener('keydown', (e) => {
      if (!modalStack.length) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        const top = modalStack[modalStack.length - 1];
        if (top.onClose) top.onClose();
        else top.modal.show = false;
      } else if (e.key === 'Tab') {
        const overlay = topModalOverlay();
        if (!overlay) return;
        const items = modalFocusable(overlay);
        if (!items.length) { e.preventDefault(); return; }
        const first = items[0];
        const last = items[items.length - 1];
        if (!overlay.contains(document.activeElement)) {
          e.preventDefault();
          first.focus();
        } else if (e.shiftKey && document.activeElement === first) {
          e.preventDefault();
          last.focus();
        } else if (!e.shiftKey && document.activeElement === last) {
          e.preventDefault();
          first.focus();
        }
      }
    });

    function bindModal(modal, opts) {
      opts = opts || {};
      watch(() => modal.show, (show) => {
        if (show) {
          const entry = { modal, onClose: opts.onClose, prevFocus: document.activeElement, dirty: false, label: opts.label || '', handlers: null };
          modalStack.push(entry);
          Vue.nextTick(() => {
            const overlay = topModalOverlay();
            if (!overlay) return;
            const dialog = overlay.querySelector('.modal') || overlay.querySelector('.cmd-palette') || overlay.querySelector('.intro-card') || overlay;
            if (!dialog.hasAttribute('aria-labelledby') && !dialog.hasAttribute('aria-label')) {
              dialog.setAttribute('aria-label', opts.label || '对话框');
            }
            // Track user edits inside this dialog so the navigation guard can
            // warn before discarding half-filled forms. Confirm dialogs opt
            // out (their input is a typed confirmation, not content).
            if (opts.trackInput !== false) {
              entry.handlers = {
                input: () => { entry.dirty = true; },
                change: () => { entry.dirty = true; },
              };
              overlay.addEventListener('input', entry.handlers.input);
              overlay.addEventListener('change', entry.handlers.change);
            }
            if (overlay.contains(document.activeElement)) return;
            const target = overlay.querySelector('input:not([type="hidden"]):not([disabled]), select:not([disabled]), textarea:not([disabled])');
            if (target) target.focus();
          });
        } else {
          const idx = modalStack.findIndex(en => en.modal === modal);
          if (idx >= 0) {
            const entry = modalStack.splice(idx, 1)[0];
            if (entry.handlers) {
              const overlay = topModalOverlay();
              if (overlay) {
                overlay.removeEventListener('input', entry.handlers.input);
                overlay.removeEventListener('change', entry.handlers.change);
              }
            }
            try {
              if (entry.prevFocus && document.body.contains(entry.prevFocus)) entry.prevFocus.focus();
            } catch (_) { /* detached element */ }
          }
        }
      });
    }
    ctx('bindModal', bindModal);

    // vn-common owns the shared dashboard/config state — clear it on logout.
    onLogout(() => {
      status.value = {};
      connHistory.value = [];
      cfg.value = {};
      rawJson.value = '';
      healthData.value = {};
      overview.value = {};
      dictUsage.value = [];
      statsData.value = null;
      versionInfo.value = { version: '', commit: '' };
      topPaths.value = [];
      // Audit filters shape the next session's audit view — reset them so a
      // different account doesn't inherit the previous session's filter.
      auditFilterUser.value = '';
      auditFilterAction.value = '';
      auditFilterSince.value = '';
      auditFilterUntil.value = '';
      // Stop the nowTick ticker so it doesn't keep firing after logout.
      _stopNowTick();
      // Sticky error toasts from the old session must not linger on the
      // login page of the next one.
      for (const t of toasts.value) { if (t.timer) clearTimeout(t.timer); }
      toasts.value = [];
      // Freshness stamps from the previous session would render a bogus
      // "最后成功" right after re-login.
      for (const k of Object.keys(pollState)) delete pollState[k];
      activePollNames.value = [];
    });

        // Module initialization (if any)
        // No return needed; ctx()/view() calls register everything
    };
})();