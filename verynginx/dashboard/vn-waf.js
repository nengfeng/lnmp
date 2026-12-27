// vn-waf.js - WAF module for VeryNginx Dashboard
// IIFE pattern for classic script loading. Loaded after vn-config.

(function() {
    // Register factory on global namespace
    window.VN = window.VN || {};
    window.VN.modules = window.VN.modules || {};

    window.VN.modules['vnwaf'] = function createvnwafModule(shared) {
        const { ctx, view, api, store, page, showToast, showUndoToast, showConfirm, validateMatcherIps, asList, mbBindTarget } = shared;
        // Sentinel understood by api/controllers/waf_rules.lua: explicitly
        // remove an optional field when a staged edit clears it. JSON null
        // cannot be used because dkjson decodes it to nil and the key vanishes.
        // The server only accepts the sentinel for the optional fields used
        // below: description, tags, hosts, code and rate_limit.
        const VN_DELETE = '__vn_delete__';
        // Vue Composition API
        const { reactive, ref, computed, watch } = Vue;

    // ---- WAF State ----
    const wafTab = ref('attacks');
    const wafRuleView = ref('list');
    const wafAttackView = ref('stats');
    const wafError = ref('');
    const wafRules = ref([]);
    // 仅显示已禁用规则过滤器（null=关闭，true=开启）。
    const wafFilterDisabled = ref(null);
    const wafCategories = ref({});
    const wafPagination = reactive({ page: 1, limit: 20, total: 0, total_pages: 0 });
    const wafFilterCat = ref('');
    const wafFilterSev = ref('');
    const wafStatsData = ref(null);
    const wafStatsError = ref('');
    const wafHistory = ref([]);
    const wafHistError = ref('');
    const wafRolling = ref(false);
    const wafToggleBusy = ref(false);
    const wafDeleteBusy = ref(false);
    const wafDeletingId = ref('');
    const wafEditModal = reactive({
      show: false, mode: 'create',
      id: '', name: '', description: '', category: '', severity: '',
      action: 'block', code: 403, matcherJson: '{}',
      tagsStr: '', hostsStr: '',
      rateLimitEnabled: false, rateLimitMax: 10, rateLimitWindow: 60, rateLimitAction: 'log'
    });
    const wafEditError = ref('');
    // Visual matcher builder: the shared builder writes back into this field.
    mbBindTarget('waf', () => wafEditModal.matcherJson, v => { wafEditModal.matcherJson = v; });
    const wafSaving = ref(false);
    const wafTestRuleJson = ref('');
    const wafTestCasesJson = ref('');
    // 表单模式: 免写 JSON 的规则测试
    const wafTestMode = ref('form');
    const wafTestPresetRuleId = ref('');
    const wafTestRuleForm = reactive({ field: 'URI', operator: '≈', value: '', action: 'block' });
    function defaultWafTestCaseRow() {
      return { name: '', uri: '/', method: 'GET', ip: '', ua: '', expected: true };
    }
    const wafTestCaseRows = reactive([defaultWafTestCaseRow()]);
    function addWafTestCaseRow() { wafTestCaseRows.push(defaultWafTestCaseRow()); }
    const wafLogPaste = ref('');
    function unescapeNginx(v) {
      return (v || '').replace(/\\x22/g, '"').replace(/\\x27/g, "'").replace(/\\x5C/g, '\\');
    }
    function parseWafAccessLogLine(line) {
      const t = line.trim();
      if (!t || t.startsWith('#')) return null;
      const m = t.match(/^(\S+)\s+\S+\s+\S+\s+\[([^\]]+)\]\s+"([^"]*)"\s+(\d{3})\s+(\S+)\s+"([^"]*)"\s+"([^"]*)"/);
      if (!m) return null;
      const req = unescapeNginx(m[3]).match(/^([A-Z]+)\s+(\S+)(?:\s+\S+)?$/);
      if (!req) return null;
      return {
        name: '', uri: req[2].split('?')[0] + (req[2].includes('?') ? '?' + req[2].split('?').slice(1).join('?') : ''),
        method: req[1], ip: m[1], ua: unescapeNginx(m[7]), expected: true,
      };
    }
    function wafParseAccessLog() {
      const lines = wafLogPaste.value.split('\n');
      let ok = 0, bad = 0;
      for (const ln of lines) {
        const c = parseWafAccessLogLine(ln);
        if (c) { c.name = 'log-' + (wafTestCaseRows.length + 1); wafTestCaseRows.push(c); ok++; }
        else if (ln.trim() && !ln.trim().startsWith('#')) bad++;
      }
      if (!ok && !bad) { showToast('没有可解析的日志行', 'warn'); return; }
      showToast('已添加 ' + ok + ' 条用例' + (bad ? '（' + bad + ' 行无法解析已跳过）' : ''), ok ? 'success' : 'warn');
      wafLogPaste.value = '';
    }
    function removeWafTestCaseRow(i) { if (wafTestCaseRows.length > 1) wafTestCaseRows.splice(i, 1); }
    function wafTestRuleFromForm() {
      const f = wafTestRuleForm;
      return { matcher: { [f.field]: { operator: f.operator, value: f.value } }, action: f.action };
    }
    function wafCasesFromRows() {
      return wafTestCaseRows.map((r, i) => {
        const c = { name: (r.name || '').trim() || ('case' + (i + 1)), uri: r.uri || '/', method: r.method || 'GET', expected: !!r.expected };
        if ((r.ip || '').trim()) c.ip = r.ip.trim();
        if ((r.ua || '').trim()) c.ua = r.ua.trim();
        return c;
      });
    }
    function serializeWafFormToRaw() {
      try {
        wafTestRuleJson.value = JSON.stringify(wafTestRuleFromForm(), null, 2);
        wafTestCasesJson.value = JSON.stringify(wafCasesFromRows(), null, 2);
      } catch (e) { /* noop */ }
    }
    function fillWafFormFromRule(rule) {
      const m = rule && rule.matcher;
      const keys = m && typeof m === 'object' && !Array.isArray(m) ? Object.keys(m) : [];
      if (keys.length === 1 && m[keys[0]] && typeof m[keys[0]] === 'object') {
        wafTestMode.value = 'form';
        wafTestRuleForm.field = keys[0];
        wafTestRuleForm.operator = m[keys[0]].operator || '≈';
        wafTestRuleForm.value = m[keys[0]].value != null ? String(m[keys[0]].value) : '';
        wafTestRuleForm.action = rule.action || 'block';
        wafTestPresetRuleId.value = '';
        return true;
      }
      return false;
    }
    function wafTestModeChanged() {
      if (wafTestMode.value === 'raw') serializeWafFormToRaw();
    }
    async function wafTestLoadPreset() {
      const id = wafTestPresetRuleId.value;
      if (!id) return;
      if (!Array.isArray(wafRules.value) || !wafRules.value.length) await loadWafRules();
      const rule = (wafRules.value || []).find(r => r.id === id);
      if (!rule) { showToast('未找到该规则', 'warn'); return; }
      if (!fillWafFormFromRule(rule)) {
        wafTestMode.value = 'raw';
        wafTestRuleJson.value = JSON.stringify({ matcher: rule.matcher, action: rule.action, code: rule.code }, null, 2);
        showToast('该规则含多条件/组合匹配器，已切换 JSON 模式', 'info');
      } else {
        showToast('已载入规则: ' + id, 'success');
      }
    }
    const wafTestError = ref('');
    const wafTesting = ref(false);
    const wafTestResults = ref(null);
    const wafHits = ref([]);
    const wafHitsError = ref('');
    const wafHitsTime = ref('');
    const wafHitsLimit = ref(50);
    const wafReloadBusy = ref(false);
    const wafAnalytics = ref({ rules: [], dead_rules: [] });
    const wafAnalyticsLoading = ref(false);
    const wafAnalyticsError = ref('');
    const wafPendingChanges = ref([]);
    const wafPendingError = ref('');
    const wafTimeline = ref({ buckets: [], categories: [], bucket_minutes: 5, hours: 1 });
    const wafTimelineSelBucket = ref(null);
    const wafTimelineHours = ref(1);
    const wafTimelineBucket = ref(5);
    const wafTimelineLoading = ref(false);
    const wafTimelineError = ref('');
    const wafTestHistory = ref([]);
    const wafTestHistoryError = ref('');
    const wafHitDetailModal = reactive({ show: false, loading: false, data: null, error: '' });
    const wafIpHits = ref([]);
    const wafIpHitsIp = ref('');
    const wafIpHitsError = ref('');
    const recs = ref([]);
    const recStats = ref(null);
    const recActionLoading = ref(false);
    const pendingActionLoading = ref(false);
    const recError = ref('');
    const recLoading = ref(false);

    // Stale-response guards for list/timeline/stats loaders.
    const gWafRules = shared.createStaleGuard();
    const gWafStats = shared.createStaleGuard();
    const gWafHistory = shared.createStaleGuard();
    const gWafAttack = shared.createStaleGuard();
    const gWafTimeline = shared.createStaleGuard();
    const gWafHits = shared.createStaleGuard();
    const gWafAnalytics = shared.createStaleGuard();
    const gRecs = shared.createStaleGuard();
    const gViewIpHits = shared.createStaleGuard();


    // ---- WAF Methods ----
    function sevClass(s) {
      if (s === 'critical') return 'tag-err';
      if (s === 'high') return 'tag-warn';
      return 'tag-ok';
    }

    function fmtTime(ts) {
      if (!ts) return '-';
      const d = new Date(ts * 1000);
      return d.toLocaleString();
    }

    async function loadWafRules() {
      const tok = gWafRules.mark();
      wafError.value = '';
      try {
        const params = new URLSearchParams();
        params.append('page', wafPagination.page);
        params.append('limit', wafPagination.limit);
        if (wafFilterCat.value) params.append('category', wafFilterCat.value);
        if (wafFilterSev.value) params.append('severity', wafFilterSev.value);
        if (wafFilterDisabled.value) params.append('enabled', 'false');
        const d = await api('GET', '/verynginx/waf/rules?' + params.toString());
        if (!gWafRules.isCurrent(tok)) return;
        if (d.ret === 'success') {
          wafRules.value = asList(d.data.rules);
          wafCategories.value = d.data.categories || {};
          wafPagination.page = d.data.pagination.page;
          wafPagination.limit = d.data.pagination.limit;
          wafPagination.total = d.data.pagination.total;
          wafPagination.total_pages = d.data.pagination.total_pages;
        } else {
          wafError.value = d.message || '规则加载失败';
        }
      } catch (e) { if (gWafRules.isCurrent(tok)) wafError.value = e.message; }
    }

    // ---- Factory drift notice (rules tab) ----
    // Runtime rules vs shipped factory defaults (GET /waf/rules/factory-drift).
    // null + no error = render nothing (0 drift); check failure is separate.
    const wafDrift = ref(null);
    const wafDriftError = ref('');
    const wafDriftOpen = ref(false);
    const gWafDrift = shared.createStaleGuard();

    // Fire-and-forget: loadWafData() never awaits this, so a slow or failing
    // drift check can never gate the rules table render.
    async function loadWafDrift() {
      const tok = gWafDrift.mark();
      let next = null;
      let error = '';
      try {
        const d = await api('GET', '/verynginx/waf/rules/factory-drift');
        if (!d || d.ret !== 'success' || !d.data) {
          error = (d && (d.message || d.err)) || '出厂差异检查失败';
        } else {
          const items = asList(d.data.drift);
          const counts = { content: 0, action: 0, missing: 0 };
          let ok = true;
          for (const it of items) {
            // Unknown/absent kind (older or partial payload) → explicit error,
            // not a misleading "no drift" result.
            if (!it || (it.kind !== 'content' && it.kind !== 'action' && it.kind !== 'missing')) { ok = false; break; }
            counts[it.kind]++;
          }
          if (!ok) error = '出厂差异检查返回未知项';
          else if (items.length > 0) next = { items, counts, checked: d.data.checked };
        }
      } catch (e) {
        error = (e && e.message) || String(e) || '出厂差异检查失败';
      }
      if (!gWafDrift.isCurrent(tok)) return;
      wafDriftError.value = error;
      const had = wafDrift.value;
      wafDrift.value = next;
      if (next && !had) wafDriftOpen.value = false;
    }

    // Banner hint per drift kind. Action drifts are operator overrides
    // (gray-release log etc.) that restore-defaults deliberately preserves,
    // so promising "拉齐出厂内容" for a pure-action drift made the sync
    // button look broken (counter never moves). Spell out what each
    // button can and cannot fix.
    const wafDriftHint = computed(() => {
      const d = wafDrift.value;
      if (!d) return '';
      const parts = [];
      if (d.counts.missing > 0) parts.push(`「恢复默认规则」可补回 ${d.counts.missing} 条缺失规则`);
      if (d.counts.content > 0) parts.push(`「同步出厂内容」可拉齐 ${d.counts.content} 条内容差异（保留启用/动作设置）`);
      if (d.counts.action > 0) parts.push(`动作差异 ${d.counts.action} 条为你的灰度/自定义设置（如 log 级观察），同步出厂内容不会改动它们；「详情」中可逐条「接受出厂动作」拉齐到出厂值`);
      return parts.join('；');
    });

    function formatNumber(n) {
      if (n == null) return '0';
      return Number(n).toLocaleString();
    }

    function formatAgo(seconds) {
      if (seconds < 60) return seconds + ' 秒前';
      if (seconds < 3600) return Math.floor(seconds / 60) + ' 分钟前';
      if (seconds < 86400) return Math.floor(seconds / 3600) + ' 小时前';
      return Math.floor(seconds / 86400) + ' 天前';
    }

    async function loadWafStats() {
      const tok = gWafStats.mark();
      wafStatsError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/stats');
        if (!gWafStats.isCurrent(tok)) return;
        if (d.ret === 'success') {
          wafStatsData.value = d.data || {}; if (wafStatsData.value && Array.isArray(wafStatsData.value.top_rules)) wafStatsData.value.top_rules = asList(wafStatsData.value.top_rules);
        } else {
          wafStatsError.value = d.message || '统计加载失败';
        }
      } catch (e) { if (gWafStats.isCurrent(tok)) wafStatsError.value = e.message; }
    }

    async function loadWafHistory() {
      const tok = gWafHistory.mark();
      wafHistError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/rules/history');
        if (!gWafHistory.isCurrent(tok)) return;
        if (d.ret === 'success') {
          wafHistory.value = asList(d.data);
        } else {
          wafHistError.value = d.message || '历史加载失败';
        }
      } catch (e) { if (gWafHistory.isCurrent(tok)) wafHistError.value = e.message; }
    }

    function remaining(expiresAt) {
      if (!expiresAt) return '-';
      const sec = Math.max(0, Math.floor((expiresAt * 1000 - Date.now()) / 1000));
      if (sec === 0) return '已过期';
      return `${sec}s`;
    }

    async function loadWafData() {
      await loadWafRules();
      // Non-blocking: the rules table has already rendered from loadWafRules()
      // above; the drift check runs in the background and renders nothing on
      // any failure (see loadWafDrift).
      loadWafDrift();
      if (wafTab.value === 'attacks') await loadWafAttackData();
      if (wafTab.value === 'rules' && wafRuleView.value === 'analytics') await loadWafAnalytics();
      if (wafTab.value === 'rules' && wafRuleView.value === 'recs') await loadRecs();
      if (wafTab.value === 'history') { await Promise.all([loadWafHistory(), loadPendingRules()]); }
    }

    async function loadWafAttackData() {
      if (wafAttackView.value === 'stats') await loadWafStats();
      if (wafAttackView.value === 'timeline') await loadWafTimeline();
      if (wafAttackView.value === 'hits') await loadWafHits();
    }

    function wafOpenCreate() {
      wafEditModal.mode = 'create';
      wafEditModal.id = '';
      wafEditModal.name = '';
      wafEditModal.description = '';
      wafEditModal.category = '';
      wafEditModal.severity = '';
      wafEditModal.action = 'block';
      wafEditModal.code = 403;
      wafEditModal.matcherJson = '{}';
      wafEditModal.tagsStr = '';
      wafEditModal.hostsStr = '';
      wafEditModal.rateLimitEnabled = false;
      wafEditModal.rateLimitMax = 10;
      wafEditModal.rateLimitWindow = 60;
      wafEditModal.rateLimitAction = 'log';
      wafEditError.value = '';
      wafEditModal.show = true;
    }

    function wafOpenEdit(rule) {
      wafEditModal.mode = 'edit';
      wafEditModal.id = rule.id;
      wafEditModal.name = rule.name;
      wafEditModal.description = rule.description || '';
      wafEditModal.category = rule.category;
      wafEditModal.severity = rule.severity;
      wafEditModal.action = rule.action;
      wafEditModal.code = rule.code || 403;
      wafEditModal.matcherJson = JSON.stringify(rule.matcher, null, 2);
      wafEditModal.tagsStr = (rule.tags || []).join(', ');
      wafEditModal.hostsStr = (rule.hosts || []).join(', ');
      if (rule.rate_limit && rule.rate_limit.enable) {
        wafEditModal.rateLimitEnabled = true;
        wafEditModal.rateLimitMax = rule.rate_limit.max_hits || 10;
        wafEditModal.rateLimitWindow = rule.rate_limit.window || 60;
        wafEditModal.rateLimitAction = rule.rate_limit.action || 'log';
      } else {
        wafEditModal.rateLimitEnabled = false;
      }
      wafEditModal._originalRule = JSON.stringify({
        name: rule.name, description: rule.description || '',
        category: rule.category, severity: rule.severity,
        action: rule.action, code: rule.code || 403,
        matcher: rule.matcher, tags: rule.tags || [],
        hosts: rule.hosts || [],
        rate_limit: rule.rate_limit || {}
      }, null, 2);
      wafEditError.value = '';
      wafEditModal.show = true;
    }

    const wafDiffLines = computed(() => {
      if (wafEditModal.mode === 'create') return [];
      try {
        const orig = JSON.parse(wafEditModal._originalRule);
        const changed = {
          name: wafEditModal.name,
          description: wafEditModal.description || '',
          category: wafEditModal.category,
          severity: wafEditModal.severity,
          action: wafEditModal.action,
          code: wafEditModal.code || 403,
          matcher: JSON.parse(wafEditModal.matcherJson),
          tags: wafEditModal.tagsStr.split(',').map(t => t.trim()).filter(t => t),
          hosts: wafEditModal.hostsStr.split(',').map(t => t.trim()).filter(t => t),
          rate_limit: wafEditModal.rateLimitEnabled ? {
            enable: true, max_hits: wafEditModal.rateLimitMax,
            window: wafEditModal.rateLimitWindow, action: wafEditModal.rateLimitAction
          } : {}
        };
        const a = JSON.stringify(orig, null, 2).split('\n');
        const b = JSON.stringify(changed, null, 2).split('\n');
        const diff = [];
        const maxLen = Math.max(a.length, b.length);
        for (let i = 0; i < maxLen; i++) {
          const left = a[i] || '';
          const right = b[i] || '';
          if (left !== right) {
            if (left) diff.push({ type: 'removed', text: left });
            if (right) diff.push({ type: 'added', text: right });
          }
        }
        return diff;
      } catch (e) {
        return [];
      }
    });

    const VALID_CATEGORIES = ['sqli', 'xss', 'rce', 'lfi', 'path_traversal', 'scanner', 'bot', 'brute', 'spam', 'custom'];
    const VALID_SEVERITIES = ['critical', 'high', 'medium', 'low'];
    const VALID_ACTIONS = ['block', 'accept', 'log', 'challenge'];

    // Inline matcher JSON validity: recomputed on every keystroke so the user
    // sees a syntax error immediately instead of after the save round-trip.
    const wafMatcherJsonErr = computed(() => {
      const raw = wafEditModal.matcherJson || '';
      if (!raw.trim()) return '匹配器 JSON 不能为空';
      try { JSON.parse(raw); return ''; } catch (e) { return 'JSON 语法错误: ' + e.message; }
    });
    view('wafMatcherJsonErr', wafMatcherJsonErr);


    async function wafSaveRule() {
      wafEditError.value = '';
      const m = wafEditModal;
      if (!m.name) { wafEditError.value = '请输入规则名称'; return; }
      if (!m.category) { wafEditError.value = '请选择分类'; return; }
      if (VALID_CATEGORIES.indexOf(m.category) === -1) { wafEditError.value = '无效分类: ' + m.category; return; }
      if (!m.severity) { wafEditError.value = '请选择严重级别'; return; }
      if (VALID_SEVERITIES.indexOf(m.severity) === -1) { wafEditError.value = '无效严重级别: ' + m.severity; return; }
      if (!m.action) { wafEditError.value = '请选择动作'; return; }
      if (VALID_ACTIONS.indexOf(m.action) === -1) { wafEditError.value = '无效动作: ' + m.action; return; }

      let matcherObj;
      try {
        matcherObj = JSON.parse(m.matcherJson);
      } catch (e) {
        wafEditError.value = '匹配器 JSON 无效: ' + e.message;
        return;
      }

      // Validate numeric fields before sending. A bad code/limit would be
      // silently accepted by the server and yield an invalid rule.
      if (m.code !== '' && m.code != null) {
        const code = Number(m.code);
        if (!Number.isInteger(code) || code < 100 || code > 599) {
          wafEditError.value = '响应码必须是 100-599 之间的整数: ' + m.code;
          return;
        }
      }
      if (m.rateLimitEnabled) {
        const max = Number(m.rateLimitMax);
        const win = Number(m.rateLimitWindow);
        if (!Number.isInteger(max) || max < 1) {
          wafEditError.value = '速率限制最大命中必须是 >= 1 的整数';
          return;
        }
        if (!Number.isInteger(win) || win < 1) {
          wafEditError.value = '速率限制窗口必须是 >= 1 的整数（秒）';
          return;
        }
      }

      // Pre-check any inline matcher IP values so an obviously invalid address
      // is rejected client-side instead of silently matching nothing (or
      // everything) server-side.
      const ipErr = validateMatcherIps(matcherObj);
      if (ipErr) { wafEditError.value = ipErr; return; }

      const tags = m.tagsStr.split(',').map(t => t.trim()).filter(t => t);
      const hosts = m.hostsStr.split(',').map(t => t.trim()).filter(t => t);

      const rule = {
        name: m.name,
        description: m.description || undefined,
        category: m.category,
        severity: m.severity,
        action: m.action,
        code: m.code || undefined,
        matcher: matcherObj,
        tags: tags.length ? tags : undefined
      };

      if (m.rateLimitEnabled) {
        rule.rate_limit = {
          enable: true,
          max_hits: m.rateLimitMax,
          window: m.rateLimitWindow,
          action: m.rateLimitAction
        };
      }

      // Editing an existing rule: fields the operator explicitly cleared must
      // reach the server as a delete sentinel. Omitting them (undefined) used
      // to leave the old description/tags/code/rate_limit in place forever.
      if (hosts.length) rule.hosts = hosts;

      if (wafEditModal.mode === 'edit') {
        let orig = {};
        try { orig = JSON.parse(wafEditModal._originalRule || '{}'); } catch (e) { orig = {}; }
        if (!m.description && orig.description) rule.description = VN_DELETE;
        if (!tags.length && orig.tags && orig.tags.length) rule.tags = VN_DELETE;
        if (!hosts.length && orig.hosts && orig.hosts.length) rule.hosts = VN_DELETE;
        if ((m.code === '' || m.code == null) && orig.code) rule.code = VN_DELETE;
        if (!m.rateLimitEnabled && orig.rate_limit && Object.keys(orig.rate_limit).length) {
          rule.rate_limit = VN_DELETE;
        }
      }

      wafSaving.value = true;
      try {
        let d;
        if (wafEditModal.mode === 'create') {
          d = await api('POST', '/verynginx/waf/rules', rule);
        } else {
          // Stage the change (requires confirmation via History tab)
          d = await api('POST', '/verynginx/waf/rules/' + m.id + '/stage', rule);
        }
        if (d.ret === 'success') {
          wafEditModal.show = false;
          if (wafEditModal.mode === 'edit') {
            showToast('规则变更已暂存，请在 History 标签中确认发布', 'info');
          }
          await loadWafRules();
          loadWafHistory();
        } else {
          wafEditError.value = d.message || '保存失败';
        }
      } catch (e) {
        wafEditError.value = e.message;
      }
      wafSaving.value = false;
    }


    // ---- Pending Rule Changes ----
    async function loadPendingRules() {
      wafPendingError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/rules/pending');
        if (d.ret === 'success') {
          wafPendingChanges.value = asList(d.data);
        } else {
          wafPendingError.value = d.message || '暂存变更加载失败';
        }
      } catch (e) {
        if (e.message !== 'session_expired') wafPendingError.value = e.message;
      }
    }

    async function confirmPendingChange(ruleId) {
      if (pendingActionLoading.value) return;
      pendingActionLoading.value = true;
      try {
        if (!await showConfirm({ title: '发布暂存变更', message: `发布规则 ${ruleId} 的暂存变更？将立即生效，影响所有请求。`, type: 'danger' })) return;
        const d = await api('POST', '/verynginx/waf/rules/' + ruleId + '/confirm');
        if (d.ret === 'success') {
          showToast('规则变更已发布', 'success');
          await Promise.all([loadWafRules(), loadWafHistory(), loadPendingRules()]);
        } else {
          showToast(d.message || '发布失败', 'error');
        }
      } catch (e) {
        showToast(e.message, 'error');
      } finally {
        pendingActionLoading.value = false;
      }
    }

    async function discardPendingChange(ruleId) {
      if (!await showConfirm({ title: '丢弃暂存变更', message: `丢弃规则 ${ruleId} 的暂存变更？此操作不可恢复。`, type: 'danger' })) return;
      try {
        const d = await api('DELETE', '/verynginx/waf/rules/' + ruleId + '/pending');
        if (d.ret === 'success') {
          showToast('规则变更已丢弃', 'info');
          await loadPendingRules();
        } else {
          showToast(d.message || '丢弃失败', 'error');
        }
      } catch (e) {
        showToast(e.message, 'error');
      }
    }


    // ---- WAF Timeline ----
    async function loadWafTimeline() {
      const tok = gWafTimeline.mark();
      wafTimelineLoading.value = true;
      wafTimelineError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/timeline?hours=' + wafTimelineHours.value + '&bucket=' + wafTimelineBucket.value);
        if (!gWafTimeline.isCurrent(tok)) return;
        if (d.ret === 'success') {
          wafTimeline.value = d.data || { buckets: [], categories: [] };
          if (Array.isArray(wafTimeline.value.buckets)) wafTimeline.value.buckets = asList(wafTimeline.value.buckets);
          // categories: legend array rendered via categoryColor(cat) — same hole risk
          if (Array.isArray(wafTimeline.value.categories)) wafTimeline.value.categories = asList(wafTimeline.value.categories);
        } else {
          wafTimelineError.value = d.message || '时间线加载失败';
          wafTimeline.value = { buckets: [], categories: [] };
        }
      } catch (e) {
        if (e.message !== 'session_expired' && gWafTimeline.isCurrent(tok)) wafTimelineError.value = e.message;
        if (gWafTimeline.isCurrent(tok)) wafTimeline.value = { buckets: [], categories: [] };
      } finally {
        // A late stale response must not extinguish a newer request's spinner.
        if (gWafTimeline.isCurrent(tok)) wafTimelineLoading.value = false;
      }
    }

    const hasTimelineData = computed(() => {
      const buckets = (wafTimeline.value && wafTimeline.value.buckets) || [];
      for (const b of buckets) {
        for (const c in (b.counts || {})) {
          if (b.counts[c] > 0) return true;
        }
      }
      return false;
    });

    function timelineBarHeight(counts, cat) {
      let max = 1;
      for (const b of wafTimeline.value.buckets) {
        for (const c in b.counts) {
          if (b.counts[c] > max) max = b.counts[c];
        }
      }
      return Math.round((counts[cat] || 0) / max * 100) + '%';
    }

    function categoryColor(cat) {
      const colors = { sqli: '#ef4444', xss: '#f97316', scanner: '#3b82f6', rce: '#dc2626',
                       path_traversal: '#f59e0b', injection: '#e11d48', other: '#6b7280' };
      return colors[cat] || '#6b7280';
    }


    // ---- Test History ----
    async function loadTestHistory() {
      wafTestHistoryError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/test-history');
        if (d.ret === 'success') {
          wafTestHistory.value = asList(d.data);
        } else {
          wafTestHistoryError.value = d.message || '测试历史加载失败';
        }
      } catch (e) {
        if (e.message !== 'session_expired') wafTestHistoryError.value = e.message;
      }
    }

    async function clearTestHistory() {
      if (!await showConfirm({ title: '清除测试历史', message: '确定清除全部 WAF 测试历史?', type: 'warning' })) return;
      try {
        await api('DELETE', '/verynginx/waf/test-history');
        wafTestHistory.value = [];
        showToast('测试历史已清除', 'info');
      } catch (e) {
        showToast(e.message, 'error');
      }
    }


    // ---- WAF Rule Test ----
    async function wafRunTest() {
      wafTestError.value = '';
      wafTestResults.value = null;

      let rule, cases;
      if (wafTestMode.value === 'form') {
        if (!(wafTestRuleForm.value || '').trim()) {
          wafTestError.value = '请填写匹配值';
          return;
        }
        rule = wafTestRuleFromForm();
        cases = wafCasesFromRows();
      } else {
        try {
          rule = JSON.parse(wafTestRuleJson.value);
        } catch (e) {
          wafTestError.value = 'Invalid rule JSON: ' + e.message;
          return;
        }
        try {
          cases = JSON.parse(wafTestCasesJson.value);
          if (!Array.isArray(cases) || !cases.length) throw new Error('Must be a non-empty array');
        } catch (e) {
          wafTestError.value = 'Invalid test cases JSON: ' + e.message;
          return;
        }
      }

      wafTesting.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/rules/test', { rule, test_cases: cases });
        if (d.ret === 'success') {
          wafTestResults.value = d.data;
          if (wafTestResults.value && Array.isArray(wafTestResults.value.results)) {
            wafTestResults.value.results = asList(wafTestResults.value.results);
          }
          await loadTestHistory();
        } else {
          wafTestError.value = d.message || 'Test failed';
        }
      } catch (e) {
        wafTestError.value = e.message;
      }
      wafTesting.value = false;
    }


    // ---- Hit Detail Drill-down ----
    async function openHitDetail(hit) {
      // Drop any per-IP hits from a previously opened detail so the modal
      // can't show one IP's hits under another IP's detail.
      wafIpHits.value = []
      wafIpHitsIp.value = ''
      wafHitDetailModal.show = true
      wafHitDetailModal.loading = true
      wafHitDetailModal.data = null
      wafHitDetailModal.error = ''
      try {
        const ringIdx = hit.ring_idx != null ? hit.ring_idx : 0
        const d = await api('GET', '/verynginx/waf/hits/' + ringIdx)
        if (d.ret === 'success') {
          wafHitDetailModal.data = d.data
        } else {
          wafHitDetailModal.error = d.message || '加载失败'
        }
      } catch (e) {
        if (e.message === 'session_expired') throw e;
        wafHitDetailModal.error = '加载命中详情失败: ' + e.message
      }
      wafHitDetailModal.loading = false
    }

    async function addToWhitelist(ip) {
      if (!await showConfirm({ title: '加入白名单', message: `将 ${ip} 加入白名单？此后该 IP 将不受 WAF 规则限制。`, type: 'primary' })) return;
      try {
        await api('POST', '/verynginx/reputation/whitelist', { ip })
        showToast('已加入白名单: ' + ip, 'success')
        if (wafHitDetailModal.data) wafHitDetailModal.data.ip_whitelisted = true
      } catch (e) {
        showToast(e.message || 'Failed to add whitelist', 'error')
      }
    }

    async function viewIpHits(ip) {
      const tok = gViewIpHits.mark();
      wafIpHitsError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/hits/by-ip?ip=' + encodeURIComponent(ip))
        if (!gViewIpHits.isCurrent(tok)) return;
        if (d.ret === 'success') {
          wafIpHits.value = asList(d.data)
          wafIpHitsIp.value = ip
        } else {
          wafIpHitsError.value = d.message || 'IP 命中记录加载失败';
          wafIpHits.value = [];
        }
      } catch (e) {
        if (gViewIpHits.isCurrent(tok)) {
          if (e.message !== 'session_expired') wafIpHitsError.value = e.message;
          wafIpHits.value = [];
        }
      }
    }

    async function editRuleById(ruleId) {
      try {
        const rule = wafRules.value.find(r => r.id === ruleId);
        if (rule) {
          wafTab.value = 'rules';
          wafOpenEdit(rule);
          showToast('已定位到规则编辑器: ' + rule.name, 'info');
          return;
        }
        // Not on the current page — fetch the single rule directly instead of
        // reloading the current page (which would never find an out-of-range id).
        const d = await api('GET', '/verynginx/waf/rules/' + encodeURIComponent(ruleId));
        if (d.ret === 'success' && d.data) {
          wafTab.value = 'rules';
          wafOpenEdit(d.data);
          showToast('已定位到规则编辑器: ' + (d.data.name || ruleId), 'info');
        } else {
          showToast('未找到规则: ' + ruleId, 'error');
        }
      } catch (e) {
        if (e.message !== 'session_expired') showToast(e.message, 'error');
      } finally {
        wafHitDetailModal.show = false;
      }
    }


    // ---- WAF Hits ----
    async function loadWafHits() {
      const tok = gWafHits.mark();
      wafHitsError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/hits?limit=' + wafHitsLimit.value);
        if (!gWafHits.isCurrent(tok)) return;
        if (d.ret === 'success') {
          wafHits.value = asList(d.data);
          wafHitsTime.value = wafHits.value.length ? new Date().toLocaleTimeString() : '';
        } else {
          wafHitsError.value = d.message || '命中记录加载失败';
        }
      } catch (e) { if (gWafHits.isCurrent(tok)) wafHitsError.value = e.message; }
    }

    function wafLoadMoreHits() {
      wafHitsLimit.value = 100;
      loadWafHits();
    }


    // ---- WAF Analytics ----
    async function loadWafAnalytics() {
      const tok = gWafAnalytics.mark();
      wafAnalyticsLoading.value = true;
      wafAnalyticsError.value = '';
      try {
        const d = await api('GET', '/verynginx/waf/analytics');
        if (!gWafAnalytics.isCurrent(tok)) return;
        if (d.ret === 'success') {
          // Sub-arrays need their own asList pass: a single null hole from an
          // older/mismatched backend crashes the v-for renders (r.id/dr.id).
          const src = d.data || {};
          wafAnalytics.value = {
            rules: asList(src.rules),
            dead_rules: asList(src.dead_rules),
          };
        } else {
          wafAnalyticsError.value = d.message || '分析数据加载失败';
          wafAnalytics.value = { rules: [], dead_rules: [] };
        }
      } catch (e) {
        if (e.message !== 'session_expired' && gWafAnalytics.isCurrent(tok)) wafAnalyticsError.value = e.message;
        if (gWafAnalytics.isCurrent(tok)) wafAnalytics.value = { rules: [], dead_rules: [] };
      } finally {
        if (gWafAnalytics.isCurrent(tok)) wafAnalyticsLoading.value = false;
      }
    }

    function gradeStyle(g) {
      const colors = { 'A+': '#16a34a', A: '#22c55e', B: '#f59e0b', C: '#f97316', D: '#ef4444' };
      return { background: colors[g] || '#6b7280', color: '#fff' };
    }


    // ---- WAF Recommender ----
    async function loadRecs() {
      const tok = gRecs.mark();
      recError.value = '';
      try {
        const [d, s] = await Promise.all([
          api('GET', '/verynginx/waf/recommendations'),
          api('GET', '/verynginx/waf/recommendations/stats')
        ]);
        if (!gRecs.isCurrent(tok)) return;
        if (d.ret === 'success') recs.value = asList(d.data);
        if (s.ret === 'success') recStats.value = s.data;
      } catch (e) { if (gRecs.isCurrent(tok)) recError.value = e.message; }
    }

    async function runRecAnalysis() {
      recLoading.value = true;
      recError.value = '';
      try {
        const d = await api('POST', '/verynginx/waf/recommendations/analyze');
        if (d.ret === 'success') {
          showToast('分析完成：新增 ' + (d.data.new_recommendations || 0) + ' 条建议', 'success');
          await loadRecs();
        }
      } catch (e) {
        recError.value = e.message;
      } finally {
        recLoading.value = false;
      }
    }

    async function applyRec(id) {
      if (recActionLoading.value) return;
      recActionLoading.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/recommendations/' + id + '/apply');
        if (d.ret === 'success') {
          showToast('规则已应用', 'success');
          await loadRecs();
        } else {
          recError.value = d.message || 'Apply failed';
        }
      } catch (e) {
        recError.value = e.message;
      } finally {
        recActionLoading.value = false;
      }
    }

    async function dismissRec(id) {
      if (recActionLoading.value) return;
      recActionLoading.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/recommendations/' + id + '/dismiss');
        if (d.ret === 'success') {
          await loadRecs();
        } else {
          // Previously a ret != success with HTTP 200 fell through silently.
          recError.value = d.message || 'Dismiss failed';
        }
      } catch (e) {
        recError.value = e.message;
      } finally {
        recActionLoading.value = false;
      }
    }

    // POST /verynginx/waf/rules/reload — the only trigger for a runtime
    // reload of the rules file (no other UI binds to it).
    async function wafReloadRules() {
      if (wafReloadBusy.value) return;
      wafReloadBusy.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/rules/reload');
        if (d.ret === 'success') {
          showToast('规则已从磁盘重载', 'success');
          await loadWafRules();
        } else {
          wafError.value = d.message || '重载失败';
        }
      } catch (e) {
        wafError.value = e.message;
      } finally {
        wafReloadBusy.value = false;
      }
    }

    async function wafRestoreDefaults() {
      if (!await showConfirm({
        title: '恢复默认规则',
        message: '将按 id 补回缺失的出厂规则（当前已有规则和自定义规则不受影响）。继续？',
        type: 'warning',
      })) return;
      wafRolling.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/rules/restore-defaults', {});
        if (d.ret === 'success') {
          const r = d.data || {};
          const skippedNote = r.skipped && r.skipped.length ? `，跳过 ${r.skipped.length} 条无效规则` : '';
          showToast(`已恢复 ${r.restored} 条默认规则${skippedNote}`, 'success');
          await loadWafData();
        } else {
          showToast(d.message || '恢复失败', 'error');
        }
      } catch (e) {
        showToast(e.message || '恢复失败', 'error');
      } finally {
        wafRolling.value = false;
      }
    }

    async function wafSyncDefaults() {
      if (!await showConfirm({
        title: '同步出厂规则内容',
        message: '出厂规则的内容（匹配条件、名称、级别等）将更新为当前版本默认值；你的启用/停用与动作选择（含灰度 log 状态）会保留，自定义规则不受影响。继续？',
        type: 'warning',
      })) return;
      wafRolling.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/rules/restore-defaults', { force: true });
        if (d.ret === 'success') {
          const r = d.data || {};
          const skippedNote = r.skipped && r.skipped.length ? `，跳过 ${r.skipped.length} 条无效规则` : '';
          // Backend message wins when there was nothing to do (e.g. "所有
          // 出厂规则内容均为最新") — the fallback toast above reads like a
          // failed sync even though it succeeded.
          showToast(d.message || `已恢复 ${r.restored} 条、同步 ${r.updated || 0} 条出厂规则${skippedNote}`, 'success');
          await loadWafData();
        } else {
          showToast(d.message || '同步失败', 'error');
        }
      } catch (e) {
        showToast(e.message || '同步失败', 'error');
      } finally {
        wafRolling.value = false;
      }
    }

    async function wafAcceptFactoryAction(id) {
      if (!await showConfirm({
        title: '接受出厂动作',
        message: `将把 ${id} 的动作改为出厂值（你对该规则的灰度/自定义动作将被覆盖；启用状态与匹配内容不受影响）。继续？`,
        type: 'warning',
      })) return;
      wafRolling.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/rules/accept-factory-actions', { ids: [id] });
        if (d.ret === 'success') {
          showToast(d.message || '已接受出厂动作', 'success');
          await loadWafData();
          await loadWafDrift();
        } else {
          showToast(d.message || '操作失败', 'error');
        }
      } catch (e) {
        showToast(e.message || '操作失败', 'error');
      } finally {
        wafRolling.value = false;
      }
    }

    async function wafRollback(btn) {
      if (!btn || !btn.version) return;
      if (!await showConfirm({
        title: btn.label === '撤销此变更' ? '撤销此变更' : '恢复规则版本',
        message: `全部规则将恢复到版本 ${btn.version} 的状态，其后的修改会一并回退。`,
        type: 'danger',
        requireInput: true,
        inputLabel: `请输入版本号 ${btn.version} 确认`,
        inputExpected: String(btn.version),
      })) return;
      wafRolling.value = true;
      try {
        const d = await api('POST', '/verynginx/waf/rules/rollback', { version: btn.version });
        if (d.ret === 'success') {
          await loadWafRules();
        } else {
          wafHistError.value = d.message || '回滚失败';
        }
      } catch (e) {
        wafHistError.value = e.message;
      }
      wafRolling.value = false;
    }


    // ---- Rule delete / toggle / pagination (used from KB page too) ----
    async function wafDeleteRule(rule) {
      const snapshot = JSON.parse(JSON.stringify(rule));
      if (!await showConfirm({
        title: '删除 WAF 规则',
        message: `确认删除规则 "${rule.name}"？\n\n`
          + `此规则当前命中 ${rule.hit_count || 0} 次，停用或删除后命中统计将停止累计。\n`
          + '删除后可在 10 秒内撤销恢复这一条（不恢复历史 hit_count）；历史记录也可整集回滚。',
        type: 'danger',
        confirmLabel: '删除',
      })) return;
      wafDeleteBusy.value = true;
      wafDeletingId.value = rule.id;
      try {
        const d = await api('DELETE', '/verynginx/waf/rules/' + rule.id);
        if (d.ret === 'success') {
          showUndoToast(`已删除规则 "${rule.name}"`, async () => {
            // Real per-rule restore: re-create the deleted definition with its
            // original id. Do not restore hit_count or created_at; create_rule
            // starts a fresh rule version. Fails if the id has since been reused.
            const d = await api('POST', '/verynginx/waf/rules', snapshot);
            if (!d || d.ret !== 'success') throw new Error((d && (d.message || d.err)) || '恢复失败');
            await loadWafRules();
          });
          await loadWafRules();
        } else {
          wafError.value = d.message || 'Delete failed';
        }
      } catch (e) {
        wafError.value = e.message;
      } finally {
        wafDeleteBusy.value = false;
        wafDeletingId.value = '';
      }
    }

    async function wafToggleRule(rule) {
      const enable = rule.enable === false;
      if (!await showConfirm({
        title: enable ? '启用规则' : '停用规则',
        message: enable
          ? `启用规则 "${rule.name}"？\n\n启用后该规则将立即参与所有请求的匹配。\n`
            + `当前命中次数: ${rule.hit_count || 0}，严重级别: ${rule.severity || '-'}`
          : `停用规则 "${rule.name}"？\n\n停用后该规则不再匹配任何请求，直到再次启用。\n`
            + '已累积的命中统计不会被清除，仅停止新增计数。',
        type: enable ? 'primary' : 'warning',
      })) return;
      wafToggleBusy.value = true;
      try {
        const endpoint = enable ? 'enable' : 'disable';
        const d = await api('POST', '/verynginx/waf/rules/' + rule.id + '/' + endpoint);
        if (d.ret === 'success') {
          rule.enable = enable;
        } else {
          // Previously a ret != success with HTTP 200 left the toggle
          // looking inert with no feedback.
          wafError.value = d.message || 'Toggle failed';
        }
      } catch (e) {
        wafError.value = e.message;
      } finally {
        wafToggleBusy.value = false;
      }
    }

    function wafPage(p) {
      wafPagination.page = p;
      loadWafRules();
    }

    function wafFilterChange() {
      wafPagination.page = 1;
      loadWafRules();
    }

    // 「仅显示已禁用」叠加在分类/级别筛选之上，同样触发重新拉取。
    function wafToggleDisabledFilter() {
      wafFilterDisabled.value = wafFilterDisabled.value === true ? null : true;
      wafPagination.page = 1;
      loadWafRules();
    }

    async function wafRefreshAll() {
      await loadWafData();
    }


    // ---- Exports ----
    view('wafTab', wafTab);
    view('wafRuleView', wafRuleView);
    view('wafAttackView', wafAttackView);
    view('wafError', wafError);
    view('wafDrift', wafDrift);
    view('wafDriftError', wafDriftError);
    view('wafDriftOpen', wafDriftOpen);
    view('loadWafDrift', loadWafDrift);
    view('wafDriftHint', wafDriftHint);
    view('wafRules', wafRules);
    const wafRulesTbl = shared.createTableTools(wafRules);
    view('wafRulesTbl', wafRulesTbl);

    // ---- Bulk enable/disable ----
    // Server exposes single-rule POST /waf/rules/:id/enable|disable; bulk mode
    // loops it sequentially, reports per-item failures + retry, and preserves
    // failed selections. Selection uses a checkbox-array v-model over rule ids;
    // hidden/off-page selections are called out before confirmation.
    const wafSelectedIds = ref([]);
    const wafBulkBusy = ref(false);
    const wafBulkFailures = ref([]); // [{ id, name, error }]
    const wafBulkRetryEnable = ref(true);
    const wafBulkProgress = ref({ done: 0, total: 0 });
    const wafAllSelected = computed(() =>
      wafRulesTbl.rows.length > 0 &&
      wafRulesTbl.rows.every(r => wafSelectedIds.value.includes(r.id))
    );
    const wafSelectedHiddenCount = computed(() => {
      const visible = new Set(asList(wafRulesTbl.rows).map(r => r.id));
      return wafSelectedIds.value.filter(id => !visible.has(id)).length;
    });
    const wafSelectionIndeterminate = computed(() => {
      if (!wafRulesTbl.rows.length || wafAllSelected.value) return false;
      const selected = new Set(wafSelectedIds.value);
      return wafRulesTbl.rows.some(r => selected.has(r.id));
    });
    function wafRuleDisplayName(id) {
      const rule = (wafRules.value || []).find(r => r && r.id === id);
      return (rule && (rule.name || rule.id)) || id;
    }
    function wafToggleSelectAll() {
      if (wafAllSelected.value) {
        const visible = new Set(wafRulesTbl.rows.map(r => r.id));
        wafSelectedIds.value = wafSelectedIds.value.filter(id => !visible.has(id));
      } else {
        for (const r of wafRulesTbl.rows) {
          if (!wafSelectedIds.value.includes(r.id)) wafSelectedIds.value.push(r.id);
        }
      }
    }
    async function wafBulkSetEnable(enable) {
      const ids = [...wafSelectedIds.value];
      if (!ids.length || wafBulkBusy.value) return;
      const visible = new Set(wafRulesTbl.rows.map(r => r.id));
      const hiddenCount = ids.filter(id => !visible.has(id)).length;
      wafBulkRetryEnable.value = enable;
      if (!await showConfirm({
        title: enable ? '批量启用规则' : '批量禁用规则',
        message: `${enable ? '启用' : '禁用'}选中的 ${ids.length} 条规则？${enable ? '启用后立即影响流量。' : ''}`
          + (hiddenCount ? `\n\n其中 ${hiddenCount} 条不在当前可见/过滤范围。` : ''),
        type: enable ? 'warning' : 'danger',
        confirmLabel: enable ? '批量启用' : '批量禁用',
      })) return;
      wafBulkBusy.value = true;
      wafBulkProgress.value = { done: 0, total: ids.length };
      const failed = [];
      let ok = 0;
      try {
        wafBulkFailures.value = [];
        for (const id of ids) {
          try {
            const d = await api('POST', '/verynginx/waf/rules/' + encodeURIComponent(id) + (enable ? '/enable' : '/disable'));
            if (d.ret === 'success') {
              ok++;
            } else {
              failed.push({ id, name: wafRuleDisplayName(id), error: d.message || d.err || '未知错误' });
            }
          } catch (e) {
            failed.push({ id, name: wafRuleDisplayName(id), error: (e && e.message) || String(e) || '未知错误' });
          } finally {
            wafBulkProgress.value.done++;
          }
        }
        const fail = failed.length;
        showToast(`批量操作完成：成功 ${ok} 条` + (fail ? `，失败 ${fail} 条` : ''), fail ? 'warning' : 'success');
        wafBulkFailures.value = failed;
        wafSelectedIds.value = failed.map(f => f.id);
        await loadWafRules();
      } finally {
        wafBulkBusy.value = false;
      }
    }
    const wafBulkRetry = () => wafBulkSetEnable(wafBulkRetryEnable.value);
    const wafBulkEnable = () => wafBulkSetEnable(true);
    const wafBulkDisable = () => wafBulkSetEnable(false);
    view('wafSelectedIds', wafSelectedIds);
    view('wafBulkBusy', wafBulkBusy);
    view('wafBulkProgress', wafBulkProgress);
    view('wafBulkFailures', wafBulkFailures);
    view('wafAllSelected', wafAllSelected);
    view('wafSelectedHiddenCount', wafSelectedHiddenCount);
    view('wafSelectionIndeterminate', wafSelectionIndeterminate);
    view('wafToggleSelectAll', wafToggleSelectAll);
    view('wafBulkRetry', wafBulkRetry);
    view('wafBulkEnable', wafBulkEnable);
    view('wafBulkDisable', wafBulkDisable);
    view('wafCategories', wafCategories);
    view('wafPagination', wafPagination);
    view('wafFilterCat', wafFilterCat);
    view('wafFilterSev', wafFilterSev);
    view('wafFilterDisabled', wafFilterDisabled);
    view('wafToggleDisabledFilter', wafToggleDisabledFilter);
    view('wafStatsData', wafStatsData);
    view('wafStatsError', wafStatsError);
    view('wafHistory', wafHistory);
    view('wafHistError', wafHistError);
    view('wafRolling', wafRolling);
    ctx('wafToggleBusy', wafToggleBusy);
    view('wafDeleteBusy', wafDeleteBusy);
    view('wafDeletingId', wafDeletingId);
    view('wafEditModal', wafEditModal);
    view('wafEditError', wafEditError);
    view('wafSaving', wafSaving);
    view('wafTestRuleJson', wafTestRuleJson);
    view('wafTestCasesJson', wafTestCasesJson);
    view('wafTestMode', wafTestMode);
    view('wafTestPresetRuleId', wafTestPresetRuleId);
    view('wafTestLoadPreset', wafTestLoadPreset);
    view('wafTestModeChanged', wafTestModeChanged);
    view('wafTestRuleForm', wafTestRuleForm);
    view('wafTestCaseRows', wafTestCaseRows);
    view('addWafTestCaseRow', addWafTestCaseRow);
    view('wafLogPaste', wafLogPaste);
    view('wafParseAccessLog', wafParseAccessLog);
    view('removeWafTestCaseRow', removeWafTestCaseRow);
    view('wafTestError', wafTestError);
    view('wafTesting', wafTesting);
    view('wafTestResults', wafTestResults);
    view('wafHits', wafHits);
    const wafHitsTbl = shared.createTableTools(wafHits);
    view('wafHitsTbl', wafHitsTbl);
    view('wafHitsError', wafHitsError);
    view('wafHitsTime', wafHitsTime);
    view('wafHitsLimit', wafHitsLimit);
    view('wafReloadRules', wafReloadRules);
    view('wafReloadBusy', wafReloadBusy);
    view('wafAnalytics', wafAnalytics);
    view('wafAnalyticsLoading', wafAnalyticsLoading);
    view('wafAnalyticsError', wafAnalyticsError);
    view('wafPendingChanges', wafPendingChanges);
    view('wafPendingError', wafPendingError);
    view('wafTimeline', wafTimeline);
    view('wafTimelineHours', wafTimelineHours);
    view('wafTimelineBucket', wafTimelineBucket);
    view('wafTimelineLoading', wafTimelineLoading);
    view('wafTimelineSelBucket', wafTimelineSelBucket);
    view('wafTimelineError', wafTimelineError);
    view('wafTestHistory', wafTestHistory);
    view('wafTestHistoryError', wafTestHistoryError);
    view('wafHitDetailModal', wafHitDetailModal);
    view('wafIpHits', wafIpHits);
    view('wafIpHitsIp', wafIpHitsIp);
    view('wafIpHitsError', wafIpHitsError);
    view('recs', recs);
    view('recStats', recStats);
    view('recActionLoading', recActionLoading);
    view('pendingActionLoading', pendingActionLoading);
    view('recError', recError);
    view('recLoading', recLoading);
    view('sevClass', sevClass);
    view('fmtTime', fmtTime);
    ctx('loadWafRules', loadWafRules);
    view('formatNumber', formatNumber);
    view('formatAgo', formatAgo);
    view('loadWafStats', loadWafStats);
    view('loadWafHistory', loadWafHistory);
    view('remaining', remaining);
    ctx('loadWafData', loadWafData);
    view('loadWafAttackData', loadWafAttackData);
    view('wafOpenCreate', wafOpenCreate);
    view('wafOpenEdit', wafOpenEdit);
    view('wafDiffLines', wafDiffLines);
    view('wafSaveRule', wafSaveRule);
    ctx('loadPendingRules', loadPendingRules);
    view('confirmPendingChange', confirmPendingChange);
    view('discardPendingChange', discardPendingChange);
    view('loadWafTimeline', loadWafTimeline);
    view('hasTimelineData', hasTimelineData);
    view('timelineBarHeight', timelineBarHeight);
    view('categoryColor', categoryColor);
    ctx('loadTestHistory', loadTestHistory);
    view('clearTestHistory', clearTestHistory);
    view('wafRunTest', wafRunTest);
    view('openHitDetail', openHitDetail);
    view('addToWhitelist', addToWhitelist);
    view('viewIpHits', viewIpHits);
    view('editRuleById', editRuleById);
    view('loadWafHits', loadWafHits);
    view('wafLoadMoreHits', wafLoadMoreHits);
    view('loadWafAnalytics', loadWafAnalytics);
    view('gradeStyle', gradeStyle);
    view('loadRecs', loadRecs);
    view('runRecAnalysis', runRecAnalysis);
    view('applyRec', applyRec);
    view('dismissRec', dismissRec);
    view('wafRollback', wafRollback);
    view('wafRestoreDefaults', wafRestoreDefaults);
    view('wafSyncDefaults', wafSyncDefaults);
    view('wafAcceptFactoryAction', wafAcceptFactoryAction);

    // History rows are per-save snapshots ("state after this change").
    // Clicking a row's button = UNDO that change: restore the PREVIOUS
    // record's state (which includes what the change removed/modified).
    // Everything recorded after it is rolled back together — snapshot
    // versioning cannot undo a middle change in isolation. The oldest row
    // has no earlier state, so it offers a plain restore of itself.
    function wafRollbackBtn(idx) {
      const h = wafHistory.value[idx];
      if (!h) return null;
      if (idx > 0) {
        const prev = wafHistory.value[idx - 1];
        // The history list view is slimmed server-side (no rule_data), so the
        // undo cannot restore from the previous record's payload — but the
        // rollback endpoint restores a whole-set snapshot BY VERSION, and
        // every record carries one. Undo = roll back to the previous
        // record's version.
        if (prev && prev.version) {
          return {
            version: prev.version,
            label: '撤销此变更',
            title: `撤销「${h.action}」：规则恢复到该次修改之前的状态（其后的修改一并回退）`,
          };
        }
      }
      return { version: h.version, label: '恢复此版本', title: '最早的记录：恢复到该版本保存完成时的规则集' };
    }
    view('wafRollbackBtn', wafRollbackBtn);
    view('wafDeleteRule', wafDeleteRule);
    view('wafToggleRule', wafToggleRule);
    view('wafPage', wafPage);
    view('wafFilterChange', wafFilterChange);
    view('wafRefreshAll', wafRefreshAll);

    // Wipe per-session WAF data on logout.
    // Keyboard: Esc close + focus management for all dialogs.
    shared.bindModal(wafEditModal, { label: 'WAF 规则编辑器' });
    shared.bindModal(wafHitDetailModal, { label: '命中详情' });

    shared.onLogout(() => {
      wafRules.value = [];
      wafCategories.value = {};
      wafDrift.value = null;
      wafDriftOpen.value = false;
      wafStatsData.value = null;
      wafStatsError.value = '';
      wafHistory.value = [];
      wafHistError.value = '';
      wafAnalytics.value = { rules: [], dead_rules: [] };
      wafPendingChanges.value = [];
      wafTimeline.value = { buckets: [], categories: [], bucket_minutes: 5, hours: 1 };
      wafTestHistory.value = [];
      wafHits.value = [];
      wafHitsError.value = '';
      wafHitDetailModal.show = false;
      wafHitDetailModal.data = null;
      wafHitDetailModal.error = '';
      wafHitDetailModal.loading = false;
      wafIpHits.value = [];
      wafIpHitsIp.value = '';
      recs.value = [];
      recStats.value = null;
      recError.value = '';
    });

        // Module initialization (if any)
        // No return needed; ctx()/view() calls register everything
    };
})();