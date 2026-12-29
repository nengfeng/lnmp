#!/usr/bin/env node
// Second-batch verified HCI improvements. Source contract checks run alongside
// dashboard_init/check_bindings runtime + template checks; matcher runtime
// checks for unknown field/operator live in matcher_builder_test.js.
'use strict';

const assert = require('assert').strict;
const fs = require('fs');
const path = require('path');

const ROOT = path.join(__dirname, '..', '..');
const DASH = path.join(ROOT, 'verynginx', 'dashboard');
const html = fs.readFileSync(path.join(DASH, 'index.html'), 'utf8');
const common = fs.readFileSync(path.join(DASH, 'vn-common.js'), 'utf8');
const config = fs.readFileSync(path.join(DASH, 'vn-config.js'), 'utf8');
const waf = fs.readFileSync(path.join(DASH, 'vn-waf.js'), 'utf8');

let passed = 0;
function check(name, fn) { fn(); passed++; console.log('  [PASS] ' + name); }

check('matcher unknown field/op no longer silently reset + rejected stays JSON', () => {
    assert(!common.includes("row.field = MB_FIELDS.some(f => f.key === field) ? field : 'URI';"));
    assert(!common.includes("row.op = ['≈', '!≈', '=', '*'].includes(c.operator) ? c.operator : '≈';"));
    assert(!common.includes("? c.name_operator : '='"));
    assert(common.includes('无法可视化编辑未知字段'));
    assert(common.includes('无法可视化编辑未知运算'));
    assert(common.includes('无法可视化编辑未知名称运算'));
    assert(common.includes('无法可视化编辑未知 Composite 运算'));
});

check('named matcher scan + rename references + duplicate-overwrite guard + confirm delete', () => {
    assert(config.includes('function matcherReferences(name)'));
    assert(config.includes('rule.matcher === name'));
    assert(config.includes("ctx('matcherReferences', matcherReferences);"));
    assert(config.includes('const originalName = editMatcherModal._origName || null;'));
    assert(config.includes('const isRename = !!originalName && originalName !== name;'));
    assert(config.includes('cfg.value.matcher[name] && name !== originalName'));
    assert(!config.includes('if (!isRename && cfg.value.matcher && cfg.value.matcher[name])'));
    assert(config.includes('delete newCfg.matcher[originalName];'));
    assert(config.includes('if (rule && rule.matcher === originalName) rule.matcher = name;'));
    assert(config.includes('匹配器名称已存在: '));
    assert(config.includes('不能删除'));
    assert(config.includes('const refs = matcherReferences(name);'));
    assert(config.includes('已确认当前没有规则引用它。'));
});

check('WAF delete has real per-rule restore, not history-only/no-op undo', () => {
    assert(waf.includes('showUndoToast'));
    assert(!waf.includes('WAF 规则撤销暂不支持直接恢复'));
    assert(!waf.includes('No per-rule undo API; do not render a placeholder undo button'));
    assert(waf.includes('const snapshot = JSON.parse(JSON.stringify(rule));'));
    assert(waf.includes("const d = await api('POST', '/verynginx/waf/rules', snapshot);"));
    assert(waf.includes('if (!d || d.ret !== \'success\')'));
    assert(waf.includes('original id'));
    assert(waf.includes('不恢复历史 hit_count'));
    assert(waf.includes('Do not restore hit_count or created_at'));
});

check('WAF bulk progress + per-item failed retry retained', () => {
    assert(waf.includes('wafBulkProgress'));
    assert(waf.includes('wafBulkProgress.value = { done: 0, total: ids.length };'));
    assert(waf.includes('wafBulkProgress.value.done++;'));
    assert(waf.includes('wafBulkFailures'));
    assert(waf.includes('wafBulkRetry'));
    assert(html.includes('{{ wafBulkBusy ? \'正在处理\' : \'已处理\' }} {{ wafBulkProgress.done }} / {{ wafBulkProgress.total }}'));
});

check('command palette + shortcuts use shared modal keyboard/focus + dialog roles', () => {
    assert(common.includes('const cmdPaletteModal = reactive({ show: false });'));
    assert(common.includes('const kbShortcutsModal = reactive({ show: false });'));
    assert(common.includes("watch(cmdPaletteOpen, (v) => { cmdPaletteModal.show = v; });"));
    assert(common.includes("watch(kbShortcutsOpen, (v) => { kbShortcutsModal.show = v; });"));
    assert(common.includes("bindModal(cmdPaletteModal, { label: '命令面板', onClose: () => closeCmdPalette(), trackInput: false });"));
    assert(common.includes("bindModal(kbShortcutsModal, { label: '快捷键帮助', onClose: () => { kbShortcutsOpen.value = false; }, trackInput: false });"));
    assert(common.includes("document.querySelectorAll('.modal-overlay,.cmd-overlay')"));
    assert(html.includes('class="cmd-palette" role="dialog" aria-modal="true" aria-label="命令面板"'));
    assert(html.includes('class="cmd-palette" role="dialog" aria-modal="true" aria-label="快捷键帮助"'));
    assert(html.includes('<button type="button" class="cmd-esc" @click="closeCmdPalette" aria-label="关闭命令面板">Esc</button>'));
    assert(html.includes('<button type="button" class="cmd-esc" @click="kbShortcutsOpen=false" aria-label="关闭快捷键帮助">Esc</button>'));
});

check('command palette shortcuts are accurate + numeric query-empty execution + return restore', () => {
    assert(common.includes("else if (/^[1-6]$/.test(e.key) && !cmdQuery.value.trim())"));
    assert(common.includes('CMD_ACTIONS.find(a => a.shortcut === e.key)?.action;'));
    assert(common.includes('if (cmdPaletteOpen.value) closeCmdPalette();'));
    assert(common.includes('else openCmdPalette();'));
    assert(common.includes('function closeCmdPalette() { cmdPaletteOpen.value = false; cmdQuery.value = \'\'; }'));
    assert(!common.includes('// Close palette/shortcuts on Escape (separate from modal Escape trap).'));
    assert(common.includes("['1–6', '全局跳转；命令面板 query 为空时执行 palette shortcut"));
    // The shared bindModal saves + restores prevFocus.
    assert(common.includes('prevFocus: document.activeElement'));
    assert(common.includes('entry.prevFocus.focus();'));
});

check('mobile nav exposes expanded/controls + Escape + outside close + return focus', () => {
    assert(html.includes('id="mobile-nav-toggle"'));
    assert(html.includes(':aria-expanded="mobileNavOpen"'));
    assert(html.includes('aria-controls="primary-nav"'));
    assert(html.includes('id="primary-nav"'));
    assert(common.includes("if (e.key === 'Escape' && mobileNavOpen.value)"));
    assert(common.includes('restoreMobileNavFocus();'));
    assert(common.includes("target.closest('#topnav')"));
    assert(common.includes("document.getElementById('mobile-nav-toggle')"));
});

check('config export is download-safe + object URL revoked after click', () => {
    assert(config.includes('document.body.appendChild(a);'));
    assert(config.includes('a.click();'));
    assert(config.includes('a.remove();'));
    assert(!config.includes("a.click();\n      URL.revokeObjectURL(url);"));
    assert(config.includes('Revoking synchronously can cancel downloads in some browsers.'));
    assert(config.includes('setTimeout(() => URL.revokeObjectURL(url), 1000);'));
});

check('factory drift distinguishes checked-clean from check-failed + retry', () => {
    assert(waf.includes('wafDriftError'));
    assert(waf.includes("error = (d && (d.message || d.err)) || '出厂差异检查失败';"));
    assert(waf.includes('出厂差异检查返回未知项'));
    assert(waf.includes('wafDriftError.value = error;'));
    assert(!waf.includes('/* silent: failures render nothing */'));
    assert(html.includes('v-if="wafDriftError"'));
    assert(html.includes('无法检查出厂差异：{{ wafDriftError }}'));
    assert(html.includes('@click="loadWafDrift"'));
    assert(!html.includes('silent (nothing rendered) on 0 drift or any failure.'));
});

console.log('dashboard HCI batch 2 tests: ' + passed + ' passed, 0 failed');
