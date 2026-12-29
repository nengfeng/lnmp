// vn-kb.js - Kernel blocking module for VeryNginx Dashboard
// IIFE pattern for classic script loading. Loaded LAST (after all domain modules).

(function() {
    // Register factory on global namespace
    window.VN = window.VN || {};
    window.VN.modules = window.VN.modules || {};

    window.VN.modules['vnkb'] = function createvnkbModule(shared) {
        const { ctx, view, api, page, status, connHistory, isValidIpLiteral, showToast, showUndoToast, showConfirm, asList } = shared;
        // Vue Composition API
        const { reactive, ref, computed, watch } = Vue;

    // ---- Kernel Blocking State ----
    const kbStatus = ref({
      host_ip: '',
      host_port: 0,
      configured: { enabled: false, mode: 'observe', emergency_pause: false, topology: 'unknown', protected_addresses: [], protected_ports: [] },
      effective: { global_mode: 'disabled', global_install_reachable: false, scanner: { mode: 'disabled', reason_codes: [] }, cc: { mode: 'disabled', reason_codes: [] }, reason_codes: [] },
      health: { state: 'unknown' },
      counters: { installed: 0, candidates: 0, rejected: 0, degraded: 0, rate_limited: 0, paused: 0, installed_scanner: 0, installed_cc: 0, installed_manual: 0, desired: 0, drift: 0 },
      promotion_bucket: { tokens_available: 0, rate_limited_recent: 0 },
      migration: { status: 'unknown' },
      cc_rules: [],
      lifecycle: {},
      whitelist_generation: {},
      last_reconcile: null,
    });
    const kbEntries = ref([]);
    const kbCandidates = ref([]);
    const kbTimeline = ref([]);
    const kbTimelineFilter = ref('');
    const kbEntriesNext = ref(null);
    const kbCandidatesNext = ref(null);
    const kbEntriesPrev = ref([]);
    const kbCandidatesPrev = ref([]);
    const kbEntriesCurrentCursor = ref(null);
    const kbCandidatesCurrentCursor = ref(null);
    const kbBucketHistory = ref([]);
    const kbBucketHistoryLoading = ref(false);
    const kbBucketHistoryError = ref('');
    const kbDiff = ref({ missing_in_kernel: [], orphan_in_kernel: [], desired_count: 0, actual_count: 0 });
    const kbDiffError = ref('');
    const kbTab = ref('entries');
    const kbNewIP = ref('');
    const kbNewIPErr = ref('');
    const kbNewPolicy = ref('scanner');
    const kbNewTTL = ref(300);
    const kbNewTTLErr = ref('');
    // Per-region loading errors: one failing tab must not be cleared or
    // overwritten by an unrelated successful request. `kbError` remains a
    // computed combined view for the shared page banner.
    const kbStatusError = ref('');
    const kbEntriesError = ref('');
    const kbCandidatesError = ref('');
    const kbTimelineError = ref('');
    const kbError = computed(() => {
      const errs = [kbStatusError.value];
      if (kbTab.value === 'entries') errs.push(kbEntriesError.value);
      else if (kbTab.value === 'candidates') errs.push(kbCandidatesError.value);
      else if (kbTab.value === 'timeline') errs.push(kbTimelineError.value);
      return errs.filter(Boolean).join('；');
    });
    const kbBusy = ref(false);
    const kbFilterPolicy = ref('');
    const kbFilterState = ref('');
    const kbFilterIP = ref('');
    const kbForm = reactive({
      enabled: false,
      mode: 'observe',
      topology: 'direct',
      protected_addresses_str: '',
      protected_ports_str: '',
      cc_enforce_ready: false,
      scanner_enabled: true,
      cc_enabled: true,
      ccRuleIdsStr: '',
    });
    const kbDetail = reactive({ show: false, entry: null });
    const kbDetailJson = computed(() => kbDetail.entry ? JSON.stringify(kbDetail.entry, null, 2) : '');
    const kbFormDirty = ref(false);
    function kbMarkFormDirty() { kbFormDirty.value = true; }

    // Expansion state for CC rule rows. Kept in a Set keyed by rule_id so it
    // survives status reloads (the API returns fresh cc_rules objects each time,
    // so storing _expanded on the API object would reset on every refresh).
    const expandedCcRules = reactive(new Set());
    function toggleCcRule(id) {
      if (expandedCcRules.has(id)) expandedCcRules.delete(id);
      else expandedCcRules.add(id);
    }

    // Stale-response guards for list/timeline loaders (rapid filter/page
    // switches must not let a slow old response overwrite fresh state).
    const gKbEntries = shared.createStaleGuard();
    const gKbCandidates = shared.createStaleGuard();
    const gKbTimeline = shared.createStaleGuard();
    const gKbDashboard = shared.createStaleGuard();
    const gKbBucket = shared.createStaleGuard();

    const KB_REASON_HELP = {
      global_disabled: { title: '内核封禁已禁用', advice: '启用全局开关，然后从观察模式开始。' },
      global_observe: { title: '全局模式为观察', advice: '观察模式仅收集候选。检查清单变绿后切换到执行模式。' },
      helper_unavailable: { title: '防火墙 Helper 不可达', advice: '启动 firewall-helper.socket 并检查 /run/verynginx/firewall-helper.sock。' },
      topology: { title: '拓扑阻止执行安装', advice: '设置 topology=direct 并在配置中配置受保护地址/端口。' },
      emergency_pause: { title: '紧急暂停已开启', advice: '点击恢复晋升以允许新的自动安装。' },
      family_disabled: { title: '地址族已禁用', advice: '在内核封禁下启用 ipv4 和/或 ipv6。' },
      disabled_with_active_entries: { title: '已禁用但内核条目仍存在', advice: '条目按 TTL 过期，或在确认后使用刷新自动集合。' },
      scanner_disabled: { title: '扫描器策略已禁用', advice: '如果需要扫描器晋升，请启用扫描器策略。' },
      cc_disabled: { title: 'CC 策略已禁用', advice: '启用 CC 策略并配置规则 ID。' },
      no_rule_ids: { title: '未配置 CC 规则 ID', advice: '在内核封禁 CC 下添加频率规则 ID。' },
      cc_not_enforce_ready: { title: 'CC 未就绪执行', advice: '先在观察模式下校准 CC 策略，再设置 cc.enforce_ready=true。' },
      invalid_rule_ref: { title: 'CC 规则引用无效', advice: '修复或移除无效的规则 ID 以使所有引用可解析。' },
      helper_unreachable: { title: 'Helper 不可达', advice: '恢复 Helper 进程/套接字。' },
    };

    function kbCollectReasonCodes() {
      const codes = [];
      const eff = kbStatus.value.effective || {};
      (eff.reason_codes || []).forEach(c => codes.push(c));
      if (eff.scanner && eff.scanner.reason_codes) eff.scanner.reason_codes.forEach(c => codes.push(c));
      if (eff.cc && eff.cc.reason_codes) eff.cc.reason_codes.forEach(c => codes.push(c));
      const uniq = [];
      codes.forEach(c => { if (c && !uniq.includes(c)) uniq.push(c); });
      return uniq;
    }

    const kbReasonItems = computed(() => kbCollectReasonCodes().map(code => {
      const help = KB_REASON_HELP[code] || { title: code, advice: '参见设计文档 / 日志了解详情。' };
      return { code, title: help.title, advice: help.advice };
    }));

    function kbEffMode(policy) {
      const eff = kbStatus.value.effective || {};
      if (policy === 'scanner') return (eff.scanner && eff.scanner.mode) || '-';
      if (policy === 'cc') return (eff.cc && eff.cc.mode) || '-';
      return eff.global_mode || '-';
    }
    function kbEffReachable(policy) {
      const eff = kbStatus.value.effective || {};
      if (policy === 'scanner') return !!(eff.scanner && eff.scanner.install_reachable);
      if (policy === 'cc') return !!(eff.cc && eff.cc.install_reachable);
      return !!eff.global_install_reachable;
    }
    // Total promotion tokens available right now, summed over BOTH buckets.
    // /kernel-blocking/status nests per-bucket state under
    // promotion_bucket.enforce / .observe — there is no top-level
    // tokens_available, so the old template read painted a permanent 0.
    function kbTokens() {
      const b = (kbStatus.value && kbStatus.value.promotion_bucket) || {};
      return ((b.enforce && b.enforce.tokens_available) || 0)
           + ((b.observe && b.observe.tokens_available) || 0);
    }

    const ccAutoReady = computed(() => {
      const e = kbStatus.value.effective || {};
      return !!(e.cc && e.cc.auto_ready);
    });

    const kbChecklist = computed(() => {
      const c = kbStatus.value.configured || {};
      const m = kbStatus.value.migration || {};
      const healthOk = kbStatus.value.health && kbStatus.value.health.state === 'ok';
      const hasRules = (c.cc_rule_ids && c.cc_rule_ids.length) || (kbStatus.value.cc_rules && kbStatus.value.cc_rules.length);
      return [
        { id: 'enabled', label: '全局已启用（内核封禁总开关）', ok: !!c.enabled },
        { id: 'observe_first', label: '功能已启用，建议先跑观察模式再切 enforce', ok: !!c.enabled },
        { id: 'topology', label: 'topology=direct 已配置（enforce 模式写 nftables 必需）', ok: c.topology === 'direct' },
        { id: 'scope', label: '已配置受保护地址和端口（scope binding 未定则写不进 nftables）', ok: (c.protected_addresses||[]).length > 0 && (c.protected_ports||[]).length > 0 },
        { id: 'helper', label: 'Helper 健康（nftables 执行进程可达）', ok: !!healthOk },
        { id: 'cc_rules', label: 'CC 规则 ID 已配置（仅使用 CC 自动封禁时需要）', ok: !!hasRules || c.cc_enabled === false },
          { id: 'migration', label: '频率规则 ID 已分配（v2 计数器命名空间冷切换完成）', ok: m.status === 'completed' || m.status === 'no_rules' },
        { id: 'cc_ready', label: 'CC enforce_ready 已确认（仅使用 CC 执行时需要；自动就绪后可一键启用）', ok: !!c.cc_enforce_ready || c.cc_enabled === false, auto_ready: kbStatus.value.effective && kbStatus.value.effective.cc && kbStatus.value.effective.cc.auto_ready },
      ];
    });

    function formatKbTime(ts) {
      if (!ts) return '-';
      const d = new Date(ts * 1000);
      if (isNaN(d.getTime())) return String(ts);
      return d.toLocaleString();
    }
    function formatKbExpiry(ts) {
      if (!ts) return '-';
      const now = Math.floor(Date.now() / 1000);
      const left = ts - now;
      if (left <= 0) return '已过期';
      if (left < 60) return left + 's left';
      if (left < 3600) return Math.floor(left / 60) + 'm left';
      if (left < 86400) return Math.floor(left / 3600) + 'h left';
      return Math.floor(left / 86400) + 'd left';
    }
    function kbEvidenceSummary(c) {
      const e = (c && c.evidence) || {};
      const parts = [];
      if (e.block_hits != null) parts.push('blocks=' + e.block_hits);
      if (e.violation_count != null) parts.push('violations=' + e.violation_count);
      if (e.flagged != null) parts.push('flagged=' + String(e.flagged));
      if (e.strict != null) parts.push('strict=' + String(e.strict));
      if (e.reason) parts.push(e.reason);
      return parts.join(' ') || '-';
    }
    function kbSyncFormFromStatus() {
      if (kbFormDirty.value) return;
      const c = kbStatus.value.configured || {};
      kbForm.enabled = !!c.enabled;
      kbForm.mode = c.mode || 'observe';
      kbForm.topology = c.topology || 'unknown';
      kbForm.protected_addresses_str = (c.protected_addresses || []).join(', ');
      kbForm.protected_ports_str = (c.protected_ports || []).join(', ');
      kbForm.cc_enforce_ready = !!c.cc_enforce_ready;
      kbForm.ccRuleIdsStr = (c.cc_rule_ids || []).map(String).join(', ');
      kbForm.scanner_enabled = c.scanner_enabled !== false;
      kbForm.cc_enabled = c.cc_enabled !== false;
    }
    // IDs inside kb.cc.rule_ids that reference no existing frequency rule
    // (renamed/deleted there). CC auto-promotion silently does nothing for
    // them — surface them on the page so the operator can fix the list in
    // the frequency panel before enabling CC.
    const ccInvalidRuleIds = computed(() => {
      return (kbStatus.value.cc_rules || [])
          .filter(r => !r.reference_valid)
          .map(r => r.rule_id);
    });
    // Re-pull the CC rule ID membership from the current status — e.g. after
    // checking the CC box in the frequency panel while the KB page is open.
    function kbRefreshCcFromStatus() {
      const c = kbStatus.value.configured || {};
      kbForm.ccRuleIdsStr = (c.cc_rule_ids || []).map(String).join(', ');
    }
    function kbOpenDetail(entry) {
      kbDetail.entry = entry;
      kbDetail.show = true;
    }
    function kbReloadList() {
      kbStatusError.value = '';
      if (kbTab.value === 'entries') {
        kbEntriesError.value = '';
        loadKbEntries();
      } else if (kbTab.value === 'candidates') {
        kbCandidatesError.value = '';
        loadKbCandidates();
      } else if (kbTab.value === 'timeline') {
        kbTimelineError.value = '';
        loadKbTimeline();
      }
    }


    const statusRow = computed(() => status.value);


    // ---- Bucket trend chart data ----
    const kbTrendPoints = computed(() => {
      const samples = kbBucketHistory.value;
      if (samples.length < 2) return { enforce: '', observe: '', max: 1, labels: [] };
      const max = Math.max(
        ...samples.map(s => Math.max(s.enforce_tokens || 0, s.observe_tokens || 0)),
        1
      );
      const w = 100 / (samples.length - 1);
      // 5% top/bottom margin: y = 5 + (1 - v/max) * 90 (same convention as
      // wafTrendSpark in vn-dashboard.js). v=0 → 95 (bottom), v=max → 5 (top).
      const toPts = (key) => samples.map((s, i) => {
        const v = s[key] || 0;
        return `${(i * w).toFixed(1)},${(5 + (1 - v / max) * 90).toFixed(1)}`;
      }).join(' ');
      const labels = samples.map(s => {
        const d = new Date(s.t * 1000);
        return d.getHours().toString().padStart(2, '0') + ':' + d.getMinutes().toString().padStart(2, '0');
      });
      return { enforce: toPts('enforce_tokens'), observe: toPts('observe_tokens'), max, labels };
    });

    // Fill anchors at y=95 (bottom of viewBox with 5% margin) so the gradient
    // reaches the chart floor without extending beyond it.
    const kbTrendFillEnforce = computed(() => {
      const p = kbTrendPoints.value;
      if (!p.enforce) return '';
      return `0,95 ${p.enforce} 100,95`;
    });
    const kbTrendFillObserve = computed(() => {
      const p = kbTrendPoints.value;
      if (!p.observe) return '';
      return `0,95 ${p.observe} 100,95`;
    });

    // 5% top/bottom margin for connection trend chart.
    const connLinePoints = computed(() => {
      const pts = connHistory.value;
      if (pts.length < 2) return '';
      const max = Math.max(...pts, 1);
      const w = 100 / (pts.length - 1);
      return pts.map((v, i) => `${(i * w).toFixed(1)},${(5 + (1 - v / max) * 90).toFixed(1)}`).join(' ');
    });

    const connFillPoints = computed(() => {
      const pts = connHistory.value;
      if (pts.length < 2) return '';
      const max = Math.max(...pts, 1);
      const w = 100 / (pts.length - 1);
      const line = pts.map((v, i) => `${(i * w).toFixed(1)},${(5 + (1 - v / max) * 90).toFixed(1)}`).join(' ');
      return `0,95 ` + line + ` 100,95`;
    });


    // ---- Kernel Blocking ----
    async function loadKbData() {
      kbStatusError.value = '';
      kbEntriesError.value = '';
      kbCandidatesError.value = '';
      kbTimelineError.value = '';
      const statusRequest = (async () => {
        try {
          const d = await api('GET', '/verynginx/kernel-blocking/status');
          if (d.ret === 'success') {
            kbStatusError.value = '';
            kbStatus.value = Object.assign({}, kbStatus.value, d.data || {});
            kbSyncFormFromStatus();
          } else {
            kbStatusError.value = d.message || '状态加载失败';
          }
        } catch (e) {
          kbStatusError.value = e.message;
        }
      })();
      let tabRequest;
      if (kbTab.value === 'candidates') tabRequest = loadKbCandidates();
      else if (kbTab.value === 'timeline') tabRequest = loadKbTimeline();
      else if (kbTab.value === 'dashboard') tabRequest = loadKbDashboard();
      else tabRequest = loadKbEntries();
      await Promise.all([statusRequest, tabRequest]);
    }

    async function loadKbEntries(cursor) {
      const tok = gKbEntries.mark();
      kbEntriesError.value = '';
      try {
        let url = '/verynginx/kernel-blocking/entries?page_size=50';
        if (cursor) url += '&cursor=' + cursor;
        if (kbFilterPolicy.value) url += '&policy=' + encodeURIComponent(kbFilterPolicy.value);
        if (kbFilterIP.value) url += '&ip=' + encodeURIComponent(kbFilterIP.value);
        const d = await api('GET', url);
        if (!gKbEntries.isCurrent(tok)) return;
        if (d.ret === 'success') {
          kbEntriesError.value = '';
          kbEntriesCurrentCursor.value = cursor || null;
          if (!cursor) kbEntriesPrev.value = [];
          kbEntries.value = asList(d.data.entries);
          kbEntriesNext.value = d.data.next_cursor;
        } else {
          kbEntriesError.value = d.message || '条目加载失败';
        }
      } catch (e) { if (gKbEntries.isCurrent(tok)) kbEntriesError.value = e.message; }
    }

    function kbEntriesPageNext() {
      if (!kbEntriesNext.value) return;
      kbEntriesPrev.value.push(kbEntriesCurrentCursor.value);
      loadKbEntries(kbEntriesNext.value);
    }

    function kbEntriesPagePrev() {
      const prev = kbEntriesPrev.value.pop();
      if (prev != null) loadKbEntries(prev);
    }

    async function loadKbCandidates(cursor) {
      const tok = gKbCandidates.mark();
      kbCandidatesError.value = '';
      try {
        let url = '/verynginx/kernel-blocking/candidates?page_size=50';
        if (cursor) url += '&cursor=' + cursor;
        if (kbFilterState.value) url += '&state=' + encodeURIComponent(kbFilterState.value);
        if (kbFilterIP.value) url += '&ip=' + encodeURIComponent(kbFilterIP.value);
        const d = await api('GET', url);
        if (!gKbCandidates.isCurrent(tok)) return;
        if (d.ret === 'success') {
          kbCandidatesError.value = '';
          kbCandidatesCurrentCursor.value = cursor || null;
          if (!cursor) kbCandidatesPrev.value = [];
          kbCandidates.value = asList(d.data.entries);
          kbCandidatesNext.value = d.data.next_cursor;
        } else {
          kbCandidatesError.value = d.message || '候选加载失败';
        }
      } catch (e) { if (gKbCandidates.isCurrent(tok)) kbCandidatesError.value = e.message; }
    }

    function kbCandidatesPageNext() {
      if (!kbCandidatesNext.value) return;
      kbCandidatesPrev.value.push(kbCandidatesCurrentCursor.value);
      loadKbCandidates(kbCandidatesNext.value);
    }

    function kbCandidatesPagePrev() {
      const prev = kbCandidatesPrev.value.pop();
      if (prev != null) loadKbCandidates(prev);
    }

    async function loadKbTimeline() {
      const tok = gKbTimeline.mark();
      kbTimelineError.value = '';
      try {
        let url = '/verynginx/audit?limit=' + shared.AUDIT_LIMIT;
        if (kbTimelineFilter.value) {
          // Specific action filter - exact match on server
          url += '&action=kernel_blocking.' + encodeURIComponent(kbTimelineFilter.value);
        } else {
          // No filter: prefix match to get all kernel_blocking events within ring
          url += '&action_prefix=kernel_blocking';
        }
        const d = await api('GET', url);
        if (!gKbTimeline.isCurrent(tok)) return;
        if (d.ret === 'success') {
          kbTimelineError.value = '';
          const all = d.data || [];
          kbTimeline.value = all;
        } else {
          kbTimelineError.value = d.message || '时间线加载失败';
        }
      } catch (e) { if (gKbTimeline.isCurrent(tok)) kbTimelineError.value = e.message; }
    }

    // Reload timeline when the filter changes while on the timeline tab
    watch(kbTimelineFilter, () => {
      if (page.value === 'kb' && kbTab.value === 'timeline') loadKbTimeline();
    });

    // Clear the dirty-form guard when leaving the KB page
    watch(page, (p) => {
      if (p !== 'kb') kbFormDirty.value = false;
    });

    function kbTimelineActionLabel(action) {
      const map = {
        'kernel_blocking.promote': '封禁',
        'kernel_blocking.clear': '解除',
        'kernel_blocking.reconcile': '协调',
        'kernel_blocking.lifecycle': '生命周期',
      };
      return map[action] || action || '-';
    }

    function kbTimelineActionClass(action) {
      if (action === 'kernel_blocking.promote') return 'tag-err';
      if (action === 'kernel_blocking.clear') return 'tag-ok';
      if (action === 'kernel_blocking.reconcile') return 'tag-info';
      return 'tag-warn';
    }

    async function loadKbBucketHistory() {
      const tok = gKbBucket.mark();
      kbBucketHistoryLoading.value = true;
      kbBucketHistoryError.value = '';
      try {
        const d = await api('GET', '/verynginx/kernel-blocking/bucket-history');
        if (!gKbBucket.isCurrent(tok)) return;
        if (d.ret === 'success') {
          kbBucketHistory.value = asList(d.data.samples);
        } else {
          kbBucketHistoryError.value = d.message || '桶历史加载失败';
          kbBucketHistory.value = [];
        }
      } catch (e) {
        if (e.message !== 'session_expired' && gKbBucket.isCurrent(tok)) kbBucketHistoryError.value = e.message;
        if (gKbBucket.isCurrent(tok)) kbBucketHistory.value = [];
      } finally {
        if (gKbBucket.isCurrent(tok)) kbBucketHistoryLoading.value = false;
      }
    }

    async function loadKbDiff() {
      kbDiffError.value = '';
      try {
        const d = await api('GET', '/verynginx/kernel-blocking/diff');
        if (d.ret === 'success') {
          kbDiff.value = d.data || kbDiff.value;
          // diff lists render directly via v-for (.id/.ip) — no table tools
          if (kbDiff.value) {
            if (Array.isArray(kbDiff.value.missing_in_kernel)) kbDiff.value.missing_in_kernel = asList(kbDiff.value.missing_in_kernel);
            if (Array.isArray(kbDiff.value.orphan_in_kernel)) kbDiff.value.orphan_in_kernel = asList(kbDiff.value.orphan_in_kernel);
          }
        }
        else kbDiffError.value = d.message || '差异加载失败';
      } catch (e) {
        if (e.message !== 'session_expired') kbDiffError.value = e.message;
      }
    }

    async function loadKbDashboard() {
      await Promise.all([loadKbBucketHistory(), loadKbDiff()]);
    }

    async function enableCcEnforceReady() {
      if (!await showConfirm({
        title: '启用 CC 执行',
        message: '启用后，系统将根据 CC 规则自动将高频请求 IP 封禁到内核层。\n\n'
          + '生效前请确认：① CC 规则已创建且引用了正确的 rule_ids；② Helper 健康；③ 拓扑已设置。\n'
          + '未满足条件时启用将导致封禁静默失效（IP 仍会累积分数但不会被拦截）。',
        type: 'danger',
        requireInput: true,
        inputLabel: '请输入 "ENABLE" 确认',
        inputExpected: 'ENABLE',
      })) return;
      kbBusy.value = true;
      try {
        const full = await api('GET', '/verynginx/config');
        if (!full || typeof full !== 'object') throw new Error('config load failed');
        const kb = Object.assign({}, full.kernel_ip_blocking || {});
        kb.cc = Object.assign({}, kb.cc || {}, { enforce_ready: true });
        full.kernel_ip_blocking = kb;
        const d = await api('POST', '/verynginx/config', full, {
          headers: shared.configSaveHeaders ? shared.configSaveHeaders() : {},
        });
        if (d.ret === 'success') {
          showToast('CC enforce_ready enabled — CC auto-promotion active', 'success');
          if (shared.loadConfig) await shared.loadConfig();
          if (shared.cfg) shared.cfg.value = full;
          await loadKbData();
        } else {
          showToast(d.message || '保存失败', 'error');
        }
      } catch (e) {
        showToast(shared.configErrorMessage ? shared.configErrorMessage(e) : e.message, 'error');
      }
      finally { kbBusy.value = false; }
    }

    async function kbSaveSettings() {
      // Validate protected ports/addresses client-side. The schema only WARNs,
      // and a bad port reaches the firewall helper and explodes there. Catch it
      // here with a clear message instead.
      const ports = kbForm.protected_ports_str.split(',').map(function(s) { return s.trim(); }).filter(Boolean);
      for (const p of ports) {
        const n = Number(p);
        if (!Number.isInteger(n) || n < 1 || n > 65535) {
          showToast('受保护端口无效 (1-65535): ' + p, 'error'); return;
        }
      }
      const addrs = kbForm.protected_addresses_str.split(',').map(function(s) { return s.trim(); }).filter(Boolean);
      for (const a of addrs) {
        if (!isValidIpLiteral(a, true)) {
          showToast('受保护地址无效 (IP/CIDR): ' + a, 'error'); return;
        }
      }
      if (kbForm.mode === 'enforce' && !kbForm.enabled) {
        showToast('启用执行模式前必须先启用全局开关', 'error'); return;
      }
      if (kbForm.mode === 'enforce' && !await showConfirm({
        title: '切换到执行模式',
        message: '切换到「执行」模式后，系统将根据规则自动将可疑 IP 封禁到内核层。\n\n'
          + '⚠️ 注意：执行模式下匹配的 IP 会被直接拦截，无法访问您的服务。\n'
          + '建议先在「观察」模式运行一段时间，确认规则没有误伤正常流量后再切换。\n\n'
          + '请确认：Helper 进程健康 / 拓扑已设置 / 规则已引用。',
        type: 'warning',
      })) return;
      if (kbForm.cc_enforce_ready && !await showConfirm({
        title: '启用 CC 自动封禁',
        message: 'CC（Content Copying）自动封禁用于拦截高频请求的恶意 IP。\n\n'
          + '此功能需要：① 频率限制面板中有 CC 规则的 rule_ids 被正确引用；'
          + '② CC 模块已启用；③ 全局模式为执行或观察。\n'
          + '未满足条件时启用不会报错，但封禁会静默失效。',
        type: 'danger',
      })) return;
      kbBusy.value = true;
      try {
        const full = await api('GET', '/verynginx/config');
        if (!full || typeof full !== 'object') throw new Error('config load failed');
        const kb = Object.assign({}, full.kernel_ip_blocking || {});
        kb.enabled = !!kbForm.enabled;
        kb.mode = kbForm.mode;
        kb.topology = kbForm.topology || 'unknown';
        kb.protected_addresses = kbForm.protected_addresses_str.split(',').map(function(s) { return s.trim(); }).filter(Boolean);
        kb.protected_ports = kbForm.protected_ports_str.split(',').map(function(s) { return s.trim(); }).filter(Boolean).map(function(s) { return Number(s); });
        kb.scanner = Object.assign({}, kb.scanner || {}, { enabled: !!kbForm.scanner_enabled });
        kb.cc = Object.assign({}, kb.cc || {}, {
          enabled: !!kbForm.cc_enabled,
          enforce_ready: !!kbForm.cc_enforce_ready,
          // Deduped: the config schema uses unique_items for cc.rule_ids.
          rule_ids: Array.from(new Set(
              (kbForm.ccRuleIdsStr || '').split(/[，,\s]+/).map(s => s.trim()).filter(Boolean)
          )),
        });
        full.kernel_ip_blocking = kb;
        const d = await api('POST', '/verynginx/config', full, {
          headers: shared.configSaveHeaders ? shared.configSaveHeaders() : {},
        });
        if (d.ret === 'success') {
          showToast('内核锁阻设置已保存', 'success');
          if (shared.loadConfig) await shared.loadConfig();
          if (shared.cfg) shared.cfg.value = full;
          kbFormDirty.value = false;
          await loadKbData();
        } else {
          showToast(d.message || '保存失败', 'error');
        }
      } catch (e) {
        showToast(shared.configErrorMessage ? shared.configErrorMessage(e) : e.message, 'error');
      }
      finally { kbBusy.value = false; }
    }

    // Aliased for brevity in call sites.
    const undoToast = showUndoToast;

    async function kbPromote() {
      kbNewIPErr.value = '';
      kbNewTTLErr.value = '';
      if (!(kbNewIP.value || '').trim()) { kbNewIPErr.value = '请输入 IP'; showToast('请输入 IP', 'error'); return; }
      // Client-side IP format validation (IPv4/IPv6 literal)
      const ip = kbNewIP.value.trim();
      if (!isValidIpLiteral(ip, false)) { kbNewIPErr.value = 'IP 格式无效'; showToast('IP 格式无效: ' + ip, 'error'); return; }
      const ttlNum = Number(kbNewTTL.value);
      if (!Number.isInteger(ttlNum) || ttlNum < 60) {
        kbNewTTLErr.value = '请输入整数秒数，最少 60 秒';
        showToast(kbNewTTLErr.value, 'error');
        return;
      }
      const ttl = ttlNum;
      const policy = kbNewPolicy.value;
      if (!await showConfirm({
        title: '手动封禁 IP',
        message: `将 IP ${ip} 加入内核封禁表，策略: ${policy}，TTL: ${ttl} 秒。\n\n`
          + `${policy === 'manual' ? '手动封禁：仅由管理员操作，不受扫描器/CC 规则影响。' : '自动策略：该 IP 会被加入 ' + policy + ' 集合，在 TTL 到期后自动解除。'}`
          + '\n封禁期间该 IP 的所有流量将被 nftables DROP。',
        type: 'danger',
        confirmLabel: '封禁',
      })) return;
      kbBusy.value = true;
      try {
        const d = await api('POST', '/verynginx/kernel-blocking/promote', {
          ip, policy, ttl: ttl
        });
        if (d.ret === 'success') {
          undoToast(`IP ${ip} 已封禁 (${policy}, TTL ${ttl}s)`, async () => {
            await api('POST', '/verynginx/kernel-blocking/clear', { ip });
            showToast('已撤销：解除 ' + ip + ' 的封禁', 'success');
            await loadKbData();
          });
          kbNewIP.value = '';
          await loadKbData();
        } else {
          showToast(d.message || '封禁失败', 'error');
        }
      } catch (e) { showToast(e.message, 'error'); }
      finally { kbBusy.value = false; }
    }

    async function kbPromoteIp(ip, policy) {
      if (!isValidIpLiteral(ip || '', false)) { showToast('IP 格式无效: ' + (ip || ''), 'error'); return; }
      if (!await showConfirm({
        title: '晋升 IP',
        message: `将候选 IP ${ip} 立即晋升为 ${policy} 策略，TTL 300 秒。\n\n`
          + '晋升意味着绕过令牌桶限速直接写入内核封禁表。通常用于确认某候选 IP 确实是恶意攻击者。'
          + '\n晋升后该 IP 在 5 分钟内不可再被候选池回收。',
        type: 'danger',
      })) return;
      kbBusy.value = true;
      try {
        const d = await api('POST', '/verynginx/kernel-blocking/promote', { ip, policy, ttl: 300 });
        if (d.ret === 'success') {
          undoToast('IP ' + ip + ' 已晋升 (' + policy + ', TTL 300s)', async () => {
            await api('POST', '/verynginx/kernel-blocking/clear', { ip });
            showToast('已撤销：解除 ' + ip + ' 的封禁', 'success');
            await loadKbData();
          });
          await loadKbData();
        } else {
          showToast(d.message || '晋升失败', 'error');
        }
      } catch (e) { showToast(e.message, 'error'); }
      finally { kbBusy.value = false; }
    }

    // ---- Enable: one-click path ----
    // The standalone kbReconcile button is for manual/force use and shows a
    // confirm dialog. A fresh enable goes straight: flip 全局启用, save
    // policy settings (kbSaveSettings), then reconcile so the kernel
    // entries reflect the desired state immediately.
    //
    // When the enforce-mode prerequisites are met (direct topology +
    // protected addresses/ports configured — both already in the status
    // API), the enable jumps straight to enforce: the standard
    // kbSaveSettings warning is shown for the mode switch. Otherwise it
    // enables in observe, the safe starting point.
    function kbPrereqsMet() {
      const c = kbStatus.value.configured || {};
      return c.topology === 'direct'
          && Array.isArray(c.protected_addresses) && c.protected_addresses.length > 0
          && Array.isArray(c.protected_ports) && c.protected_ports.length > 0;
    }
    // CC auto-promotion is ready when the CC policy is enabled AND the
    // referenced rule IDs are non-empty — the config.lua enforce gate
    // ("cc.enabled requires non-empty cc.rule_ids in enforce mode").
    function ccReady() {
      const c = kbStatus.value.configured || {};
      return !!c.cc_enabled && Array.isArray(c.cc_rule_ids) && c.cc_rule_ids.length > 0;
    }
    const kbEnableLabel = computed(() => (kbPrereqsMet() ? '启用内核封禁（执行）' : '启用内核封禁'));
    const kbHostIpOk = computed(() => {
      const ip = (kbStatus.value.host_ip || '').trim();
      return !!ip && ip !== '0.0.0.0' && ip !== '::';
    });
    const kbHostPortOk = computed(() => {
      const p = kbStatus.value.host_port;
      return typeof p === 'number' && p > 0;
    });
    // One-click write: append the address the panel was reached from
    // (status.host_ip) to the protected addresses list, deduped.
    function kbFillProtectedWithHostIp() {
      const ip = kbStatus.value.host_ip;
      if (!ip || ip === '0.0.0.0' || ip === '::') return;
      const cur = (kbForm.protected_addresses_str || '').split(',').map(s => s.trim()).filter(Boolean);
      if (cur.indexOf(ip) === -1) {
        cur.push(ip);
        kbForm.protected_addresses_str = cur.join(', ');
        kbMarkFormDirty();
      }
    }
    // One-click write for the ports list: append the panel's listening
    // port (status.host_port), deduped. Enforce mode rejects an empty
    // protected_ports (config.lua), so the user must pass that gate.
    function kbFillProtectedWithHostPort() {
      const port = kbStatus.value.host_port;
      if (!port || typeof port !== 'number') return;
      const cur = (kbForm.protected_ports_str || '').split(',').map(s => s.trim()).filter(Boolean);
      const s = String(port);
      if (cur.indexOf(s) === -1) {
        cur.push(s);
        kbForm.protected_ports_str = cur.join(', ');
        kbMarkFormDirty();
      }
    }
    async function kbEnable() {
      kbForm.enabled = true;
      kbForm.mode = kbPrereqsMet() ? 'enforce' : 'observe';
      // When CC is ready, activate it in the SAME save: kbSaveSettings
      // persists cc.enforce_ready, so the one-click enable reaches
      // "CC auto-promotion active" without the banner's second click.
      if (kbForm.mode === 'enforce' && ccReady()) {
        kbForm.cc_enforce_ready = true;
      }
      kbMarkFormDirty();
      await kbSaveSettings();
      if (kbStatus.value.effective.global_install_reachable) {
        kbBusy.value = true;
        try {
          const d = await api('POST', '/verynginx/kernel-blocking/reconcile', {});
          if (d.ret === 'success') {
            const ccMsg = ccReady() ? '；CC 自动封禁已激活' : '';
            showToast('内核封禁已启用，内核条目已同步' + ccMsg, 'success');
          }
          else showToast(d.message || '协调失败', 'error');
          await loadKbData();
        } catch (e) { showToast(e.message, 'error'); }
        finally { kbBusy.value = false; }
      }
    }

    async function kbReconcile() {
      if (!await showConfirm({
        title: '触发内核协调',
        message: '强制将内核中的封禁条目与配置期望状态对齐。\n\n'
          + '协调会：① 添加期望但内核中缺失的条目；② 移除内核中存在但期望中不存在的孤儿条目。\n'
          + '通常进程崩溃或 Helper 异常后需要手动触发。正常运行时系统会自动协调。',
        type: 'primary',
      })) return;
      kbBusy.value = true;
      try {
        const d = await api('POST', '/verynginx/kernel-blocking/reconcile', {});
        if (d.ret === 'success') {
          const r = d.data || {};
          showToast('协调完成: 添加=' + ((r.to_add&&r.to_add.length)||r.applied_add||0) + ' 移除=' + ((r.to_remove&&r.to_remove.length)||r.applied_remove||0), 'success');
          await loadKbData();
        } else {
          showToast(d.message || '协调失败', 'error');
        }
      } catch (e) { showToast(e.message, 'error'); }
      finally { kbBusy.value = false; }
    }

    async function kbClear(ip) {
      if (!isValidIpLiteral(ip || '', false)) { showToast('IP 格式无效: ' + (ip || ''), 'error'); return; }
      // Snapshot the visible entries for this IP so 撤销 can re-promote them
      // with their remaining TTL. Entries on unloaded pages can't be restored —
      // in that case the toast carries no undo button. The snapshot MUST be
      // built before showConfirm: the dialog message reads prior.length, and
      // a `const prior` declared after the call would be in its temporal dead
      // zone there — the whole action died with a ReferenceError before the
      // dialog could open.
      const nowSec = Math.floor(Date.now() / 1000);
      const prior = [];
      for (const e of (kbEntries.value || [])) {
        if (!e || e.ip !== ip) continue;
        const policy = e.list || e.policy;
        if (!policy) continue;
        const left = e.expires_at ? Math.floor(e.expires_at - nowSec) : 300;
        prior.push({ policy, ttl: Math.min(Math.max(left, 30), 86400) });
      }
      if (!await showConfirm({
        title: '清除封禁',
        message: `从内核封禁表中移除 ${ip} 的所有条目。\n\n`
          + '此操作立即生效，该 IP 恢复可访问。'
          + (prior.length ? `\n\n系统将为您保留 ${prior.length} 条原始封禁记录，可在撤销按钮中一键恢复。` : ''),
        type: 'danger',
      })) return;
      kbBusy.value = true;
      try {
        const d = await api('POST', '/verynginx/kernel-blocking/clear', { ip });
        if (d.ret === 'success') {
          if (prior.length) {
            undoToast('已清除 ' + ip + ' 的封禁 (' + prior.length + ' 条)', async () => {
              for (const p of prior) {
                await api('POST', '/verynginx/kernel-blocking/promote', { ip, policy: p.policy, ttl: p.ttl });
              }
              showToast('已撤销：恢复 ' + ip + ' 的 ' + prior.length + ' 条封禁', 'success');
              await loadKbData();
            });
          } else {
            showToast('已清除 ' + ip + ' 的封禁', 'success');
          }
          await loadKbData();
        } else {
          showToast(d.message || '清除失败', 'error');
        }
      } catch (e) { showToast(e.message, 'error'); }
      finally { kbBusy.value = false; }
    }

    async function kbPause(paused) {
      if (!await showConfirm({
        title: paused ? '暂停自动晋升' : '恢复自动晋升',
        message: paused
          ? '暂停后，扫描器和 CC 识别出的恶意 IP 将不再被自动晋升到内核封禁表。\n\n'
            + '已有的封禁条目不会被清除，仅停止新增。适用于正在排查误封或紧急止血。'
            + '\n恢复后晋升逻辑继续从候选池接管。'
          : '恢复自动晋升后，系统将继续按扫描器/CC 规则自动将可疑 IP 晋升到内核封禁表。\n\n'
            + '如果期间积累了大量候选，恢复后可能立即触发批量晋升。',
        type: 'warning',
      })) return;
      kbBusy.value = true;
      try {
        const d = await api('POST', '/verynginx/kernel-blocking/pause', { paused });
        if (d.ret === 'success') {
          showToast(paused ? '晋升已暂停' : '晋升已恢复', 'success');
          await loadKbData();
        } else {
          showToast(d.message || '暂停失败', 'error');
        }
      } catch (e) { showToast(e.message, 'error'); }
      finally { kbBusy.value = false; }
    }

    async function kbFlushAuto() {
      if (!await showConfirm({
        title: '刷新自动封禁集合',
        message: '清除所有由扫描器和 CC 规则自动晋升的内核封禁条目。\n\n'
          + '⚠️ 影响范围：\n'
          + '• 删除 scanner_drop 和 cc_drop 集合中的所有条目\n'
          + '• 保留 manual_drop（手动封禁）和 allow（白名单）\n'
          + '• 不影响候选池和晋升逻辑，后续仍会自动生成新封禁\n\n'
          + '适用场景：误封大规模流量后的紧急止血，或测试环境重置。',
        type: 'danger',
      })) return;
      if (!await showConfirm({
        title: '最终确认：刷新自动封禁',
        message: '此操作不可撤销（手动封禁和白名单不受影响）。\n\n'
          + '请输入 "FLUSH" 确认执行。',
        type: 'danger',
        requireInput: true,
        inputLabel: '请输入 "FLUSH" 确认',
        inputExpected: 'FLUSH',
      })) return;
      kbBusy.value = true;
      try {
        const d = await api('POST', '/verynginx/kernel-blocking/flush-auto');
        if (d.ret === 'success') {
          showToast('已清理自动条目 (' + ((d.data && d.data.removed) || 0) + ')', 'success');
          await loadKbData();
        } else {
          showToast(d.message || 'Flush failed', 'error');
        }
      } catch (e) { showToast(e.message, 'error'); }
      finally { kbBusy.value = false; }
    }

    // ---- Exports ----
    view('kbStatus', kbStatus);
    view('kbEntries', kbEntries);
    const kbEntriesTbl = shared.createTableTools(kbEntries);
    view('kbEntriesTbl', kbEntriesTbl);
    view('kbCandidates', kbCandidates);
    const kbCandidatesTbl = shared.createTableTools(kbCandidates);
    view('kbCandidatesTbl', kbCandidatesTbl);
    view('kbTimeline', kbTimeline);
    const kbTimelineTbl = shared.createTableTools(kbTimeline);
    view('kbTimelineTbl', kbTimelineTbl);
    view('kbTimelineFilter', kbTimelineFilter);
    view('kbEntriesNext', kbEntriesNext);
    view('kbCandidatesNext', kbCandidatesNext);
    view('kbEntriesPrev', kbEntriesPrev);
    view('kbCandidatesPrev', kbCandidatesPrev);
    ctx('kbBucketHistory', kbBucketHistory);
    view('kbBucketHistoryLoading', kbBucketHistoryLoading);
    view('kbBucketHistoryError', kbBucketHistoryError);
    view('kbDiff', kbDiff);
    view('kbDiffError', kbDiffError);
    view('kbTab', kbTab);
    view('kbNewIP', kbNewIP);
    view('kbNewIPErr', kbNewIPErr);
    view('kbNewPolicy', kbNewPolicy);
    view('kbNewTTL', kbNewTTL);
    view('kbNewTTLErr', kbNewTTLErr);
    view('kbError', kbError);
    view('kbBusy', kbBusy);
    view('kbFilterPolicy', kbFilterPolicy);
    view('kbFilterState', kbFilterState);
    view('kbFilterIP', kbFilterIP);
    view('kbForm', kbForm);
    view('kbDetail', kbDetail);
    view('kbDetailJson', kbDetailJson);
    ctx('kbFormDirty', kbFormDirty);
    view('kbMarkFormDirty', kbMarkFormDirty);
    view('kbReasonItems', kbReasonItems);
    view('kbEffMode', kbEffMode);
    view('kbEffReachable', kbEffReachable);
    view('kbTokens', kbTokens);
    view('ccAutoReady', ccAutoReady);
    view('kbChecklist', kbChecklist);
    view('formatKbTime', formatKbTime);
    view('formatKbExpiry', formatKbExpiry);
    view('kbEvidenceSummary', kbEvidenceSummary);
    view('kbOpenDetail', kbOpenDetail);
    view('kbReloadList', kbReloadList);
    view('statusRow', statusRow);
    view('kbTrendPoints', kbTrendPoints);
    view('kbTrendFillEnforce', kbTrendFillEnforce);
    view('kbTrendFillObserve', kbTrendFillObserve);
    view('connLinePoints', connLinePoints);
    view('connFillPoints', connFillPoints);
    view('loadKbData', loadKbData);
    view('loadKbEntries', loadKbEntries);
    view('kbEntriesPageNext', kbEntriesPageNext);
    view('kbEntriesPagePrev', kbEntriesPagePrev);
    view('loadKbCandidates', loadKbCandidates);
    view('kbCandidatesPageNext', kbCandidatesPageNext);
    view('kbCandidatesPagePrev', kbCandidatesPagePrev);
    view('loadKbTimeline', loadKbTimeline);
    view('kbTimelineActionLabel', kbTimelineActionLabel);
    view('kbTimelineActionClass', kbTimelineActionClass);
    view('loadKbBucketHistory', loadKbBucketHistory);
    view('loadKbDashboard', loadKbDashboard);
    view('enableCcEnforceReady', enableCcEnforceReady);
    view('kbSaveSettings', kbSaveSettings);
    view('kbEnable', kbEnable);
    view('kbEnableLabel', kbEnableLabel);
    view('kbFillProtectedWithHostIp', kbFillProtectedWithHostIp);
    view('kbHostIpOk', kbHostIpOk);
    view('kbHostPortOk', kbHostPortOk);
    view('kbFillProtectedWithHostPort', kbFillProtectedWithHostPort);
    view('ccInvalidRuleIds', ccInvalidRuleIds);
    view('kbRefreshCcFromStatus', kbRefreshCcFromStatus);
    view('kbPromote', kbPromote);
    view('kbPromoteIp', kbPromoteIp);
    view('kbReconcile', kbReconcile);
    view('kbClear', kbClear);
    view('kbPause', kbPause);
    view('kbFlushAuto', kbFlushAuto);
    view('expandedCcRules', expandedCcRules);
    view('toggleCcRule', toggleCcRule);

    // Wipe per-session kernel-blocking data on logout. kbStatus (global
    // policy/config) is intentionally left for the next load to refresh.
    // Keyboard: Esc close + focus management for all dialogs.
    shared.bindModal(kbDetail, { label: '内核封禁详情' });

    // Unsaved-settings guard: the centralized navigateTo/beforeunload checks
    // consult this alongside modal-dirty tracking.
    shared.registerDirtyGuard('内核封禁设置', () => kbFormDirty.value, () => { kbFormDirty.value = false; });

    shared.onLogout(() => {
      kbEntries.value = [];
      kbCandidates.value = [];
      kbTimeline.value = [];
      kbDiff.value = { missing_in_kernel: [], orphan_in_kernel: [], desired_count: 0, actual_count: 0 };
      kbBucketHistory.value = [];
      kbEntriesNext.value = null;
      kbCandidatesNext.value = null;
      kbEntriesPrev.value = [];
      kbCandidatesPrev.value = [];
      kbEntriesCurrentCursor.value = null;
      kbCandidatesCurrentCursor.value = null;
      kbDetail.show = false;
      kbDetail.entry = null;
      expandedCcRules.clear();
    });

        // Module initialization (if any)
        // No return needed; ctx()/view() calls register everything
    };
})();