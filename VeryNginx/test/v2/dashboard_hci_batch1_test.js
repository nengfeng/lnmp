#!/usr/bin/env node
// Regression checks for the first dashboard human-computer interaction batch.
// Source-level checks complement (not replace) dashboard_init/check_bindings
// runtime + template validation; no real browser is required offline.
'use strict';

const assert = require('assert').strict;
const fs = require('fs');
const path = require('path');

const ROOT = path.join(__dirname, '..', '..');
const DASH = path.join(ROOT, 'verynginx', 'dashboard');
const html = fs.readFileSync(path.join(DASH, 'index.html'), 'utf8');
const common = fs.readFileSync(path.join(DASH, 'vn-common.js'), 'utf8');
const kb = fs.readFileSync(path.join(DASH, 'vn-kb.js'), 'utf8');
const waf = fs.readFileSync(path.join(DASH, 'vn-waf.js'), 'utf8');
const rep = fs.readFileSync(path.join(DASH, 'vn-reputation.js'), 'utf8');
const css = fs.readFileSync(path.join(DASH, 'style.css'), 'utf8');

let passed = 0;
function check(name, fn) {
    fn();
    passed++;
    console.log('  [PASS] ' + name);
}

check('FPM uses verified historical/current fields and no misleading max_listen_queue danger', () => {
    assert(html.includes('FPM 活跃/历史峰值'));
    assert(!html.includes('FPM 活跃/上限'));
    assert(html.includes('FPM 监听队列（当前/峰值）'));
    assert(!html.includes('FPM 监听队列（峰值）'));
    assert(html.includes("(live.backend.fpm.listen_queue||0) > 10"));
    assert(!html.includes("(live.backend.fpm.max_listen_queue||0) > 0"));
    assert(html.includes("(live.backend.fpm.max_children_reached || 0) > 0"));
    assert(html.includes("live.backend.fpm.available === false"));
    assert(html.includes("live.backend.fpm.error"));
    assert(html.includes('pm.status_path'));
    assert(html.includes('/php-fpm_status'));
});

check('empty KB state opens candidates instead of re-rendering entries', () => {
    assert(html.includes("kbTab='candidates';loadKbCandidates()"));
    assert(!html.includes('暂无正在封禁的 IP。<button type="button" class="linklike" @click="navigateTo(\'kb\')">查看候选 IP</button>'));
});

check('KB loading errors are per-region and retry clears current error', () => {
    for (const name of ['kbStatusError', 'kbEntriesError', 'kbCandidatesError', 'kbTimelineError']) {
        assert(kb.includes('const ' + name + " = ref('')"));
    }
    assert(!kb.includes('kbError.value'));
    const reload = kb.slice(kb.indexOf('function kbReloadList'), kb.indexOf('function kbReloadList') + 900);
    assert(reload.includes('kbStatusError.value = \'\''));
    assert(reload.includes('kbEntriesError.value = \'\''));
    assert(reload.includes('kbCandidatesError.value = \'\''));
    assert(reload.includes('kbTimelineError.value = \'\''));
    assert(html.includes('v-if="kbError" class="error" role="alert"'));
});

check('confirm modal supports concrete confirm/cancel labels + named dialog', () => {
    assert(common.includes("confirmLabel: '确认'"));
    assert(common.includes("cancelLabel: '取消'"));
    assert(common.includes("confirmModal.confirmLabel = o.confirmLabel || '确认'"));
    assert(common.includes("confirmModal.cancelLabel = o.cancelLabel || '取消'"));
    assert(html.includes('{{ confirmModal.confirmLabel || \'确认\' }}'));
    assert(html.includes('{{ confirmModal.cancelLabel || \'取消\' }}'));
    assert(html.includes('aria-labelledby="confirm-modal-title"'));
    assert(html.includes('id="confirm-modal-title"'));
});

check('WAF delete has no placeholder undo button', () => {
    // Batch 2 replaces the original placeholder with real per-rule restore.
    assert(waf.includes('showUndoToast')); // real undo, not a no-op button
    assert(!waf.includes('WAF 规则撤销暂不支持直接恢复'));
    assert(!waf.includes('No per-rule undo API; do not render a placeholder undo button'));
    assert(waf.includes("confirmLabel: '删除'"));
});

check('WAF bulk operations expose hidden scope, failed items, retry + indeterminate', () => {
    for (const name of [
        'wafBulkFailures', 'wafSelectedHiddenCount', 'wafSelectionIndeterminate',
        'wafBulkRetry', 'wafBulkRetryEnable',
    ]) assert(waf.includes(name));
    assert(waf.includes("failed.push({ id, name: wafRuleDisplayName(id)"));
    assert(waf.includes('wafSelectedIds.value = failed.map(f => f.id);'));
    assert(html.includes('{{ wafSelectedHiddenCount }} 条不可见'));
    assert(html.includes('v-if="wafBulkFailures.length"'));
    assert(html.includes('@click="wafBulkRetry"'));
    assert(html.includes(':indeterminate.prop="wafSelectionIndeterminate"'));
    assert(html.includes("@click=\"wafSelectedIds = [];wafBulkFailures=[];wafBulkProgress={done:0,total:0}\""));
});

check('matcher + IP reputation dialogs use shared keyboard/focus lifecycle + names', () => {
    assert(common.includes("bindModal(mb, { label: '条件构建器' });"));
    assert(rep.includes("shared.bindModal(repDetailModal, { label: 'IP 声誉详情' });"));
    assert(html.includes('aria-labelledby="matcher-builder-title"'));
    assert(html.includes('id="matcher-builder-title"'));
    assert(html.includes('for="mb-logic"'));
    assert(html.includes(":aria-label=\"'上移第 ' + (i+1) + ' 条条件'\""));
    assert(html.includes(":aria-label=\"'下移第 ' + (i+1) + ' 条条件'\""));
    assert(html.includes('id="mb-error" class="error" v-if="mb.error" role="alert"'));
});

check('field errors are programmatically associated + error/status announcements', () => {
    assert(html.includes(':aria-invalid="!!kbNewIPErr"'));
    assert(html.includes(':aria-describedby="kbNewIPErr ? \'kb-new-ip-err\' : null"'));
    assert(html.includes(':aria-invalid="!!kbNewTTLErr"'));
    assert(html.includes(':aria-describedby="kbNewTTLErr ? \'kb-new-ttl-err\' : null"'));
    assert(html.includes('id="kb-new-ip-err" role="alert"'));
    assert(html.includes('id="kb-new-ttl-err" role="alert"'));
    assert(html.includes(':role="t.type === \'error\' ? \'alert\' : \'status\'"'));
    assert(html.includes(':aria-live="t.type === \'error\' ? \'assertive\' : \'polite\'"'));
});

check('KB TTL + IP client validation agree with inline validation', () => {
    assert(html.includes('min="60"'));
    assert(html.includes('Number.isInteger(kbNewTTL)'));
    assert(kb.includes("if (!(kbNewIP.value || '').trim())"));
    assert(kb.includes('kbNewIPErr.value = \'请输入 IP\''));
    assert(kb.includes('kbNewIPErr.value = \'IP 格式无效\''));
    assert(kb.includes('!Number.isInteger(ttlNum) || ttlNum < 60'));
    assert(kb.includes('kbNewTTLErr.value = \'请输入整数秒数，最少 60 秒\''));
});

check('sort arrow-key focus is scoped to current table', () => {
    const arrows = common.slice(common.indexOf("e.key === 'ArrowRight'"), common.indexOf("e.key === 'ArrowLeft'") + 500);
    assert(arrows.includes('table.querySelector'));
    assert(!arrows.includes('document.querySelector(`th[data-sort-col='));
});

check('reduced-motion preference disables animation + transition', () => {
    assert(css.includes('@media (prefers-reduced-motion: reduce)'));
    assert(css.includes('animation-duration: .01ms !important;'));
    assert(css.includes('animation-iteration-count: 1 !important;'));
    assert(css.includes('transition-duration: .01ms !important;'));
});

check('shared bindModal assigns dialog accessible name when no labelledby', () => {
    assert(common.includes("dialog.setAttribute('aria-label', opts.label || '对话框');"));
    assert(common.includes("!dialog.hasAttribute('aria-labelledby') && !dialog.hasAttribute('aria-label')"));
});

console.log('dashboard HCI batch 1 tests: ' + passed + ' passed, 0 failed');
