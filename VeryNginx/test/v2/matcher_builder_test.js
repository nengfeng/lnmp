#!/usr/bin/env node
// Functional tests for the visual matcher builder.
// Loads vn-common.js with a minimal Vue/browser mock, then drives the builder
// functions registered via view()/ctx() to verify parse -> emit round-trips for
// the matcher shapes actually consumed by matcher/init.lua.
//
// Run: node test/v2/matcher_builder_test.js
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const DASH = path.join(__dirname, '..', '..', 'verynginx', 'dashboard');
const src = fs.readFileSync(path.join(DASH, 'vn-common.js'), 'utf8');

let PASS = 0, FAIL = 0;
const ok = (m) => { PASS++; console.log('  [PASS] ' + m); };
const ko = (m) => { FAIL++; console.log('  [FAIL] ' + m); };

function makeRef(v) { return { value: v }; }

// Collect view()/ctx() exports from a script that calls window.VN.modules[...]
function loadCommon() {
    const exports = {};
    const sandbox = {
        console,
        Math,
        JSON,
        Date,
        setTimeout: () => {},
        clearTimeout: () => {},
        setInterval: () => {},
        clearInterval: () => {},
        Vue: {
            ref: (v) => makeRef(v),
            reactive: (o) => (o || {}),
            computed: (fn) => makeRef(fn()),
            watch: () => {},
            nextTick: (f) => { if (f) f(); },
        },
        window: { VN: { modules: {} }, addEventListener: () => {}, location: { hash: '' } },
        document: { hidden: false, addEventListener: () => {}, querySelector: () => null },
        localStorage: { getItem: () => null, setItem: () => {} },
        fetch: async () => ({ ok: false, status: 0, json: async () => ({}), text: async () => '' }),
        location: { hash: '' },
        navigator: { userAgent: '' },
        btoa: (s) => s,
        atob: (s) => s,
        TextEncoder: function () {},
        URLSearchParams: function () {},
        encodeURIComponent,
        decodeURIComponent,
    };
    sandbox.globalThis = sandbox;
    // ctx/view capture: register into exports. The module reads them from shared.
    const ctx = (name, value) => { exports[name] = value; };
    const view = (name, value) => { exports[name] = value; };
    sandbox.document.documentElement = { getAttribute: () => 'light', setAttribute: () => {} };
    vm.createContext(sandbox);
    vm.runInContext(src, sandbox, { filename: 'vn-common.js' });
    // Invoke the factory with our ctx/view; it registers everything.
    sandbox.window.VN.modules['vncommon']({ ctx, view });
    return exports;
}

function main() {
    console.log('== visual matcher builder ==');
    let e;
    try { e = loadCommon(); }
    catch (err) { ko('vn-common factory failed: ' + err.message); return finish(); }

    const mb = e.mb;
    if (!mb || typeof e.mbOpen !== 'function') { ko('builder exports missing'); return finish(); }
    ok('builder exports present (mb, mbOpen, mbApply, ...)');

    // Register a fake target editor
    let target = '{}';
    e.mbBindTarget('test', () => target, (v) => { target = v; });

    // 1) simple single condition round-trip
    target = JSON.stringify({ URI: { operator: '≈', value: '/admin' } });
    e.mbOpen('test');
    if (mb.logic === 'single' && mb.rows.length === 1 && mb.rows[0].field === 'URI'
        && mb.rows[0].value === '/admin') ok('single condition parsed into a row');
    else ko('single condition parse: ' + JSON.stringify(mb));
    e.mbApply();
    let parsed = JSON.parse(target);
    if (parsed.URI && parsed.URI.value === '/admin') ok('single condition emits original JSON shape');
    else ko('single condition emit: ' + target);

    // 2) named field (Args) round-trip with name_operator/name_value
    target = JSON.stringify({ Args: { name_operator: '=', name_value: 'id', operator: '≈', value: '\\d+' } });
    e.mbOpen('test');
    const row = mb.rows[0];
    if (row.field === 'Args' && row.nameVal === 'id' && row.nameOp === '=' && row.value === '\\d+')
        ok('Args name/value parsed');
    else ko('Args parse: ' + JSON.stringify(row));
    e.mbApply();
    parsed = JSON.parse(target);
    if (parsed.Args && parsed.Args.name_value === 'id' && parsed.Args.value === '\\d+')
        ok('Args name/value emitted');
    else ko('Args emit: ' + target);

    // 3) OR composite with two conditions
    target = JSON.stringify({ Composite: { operator: 'OR', conditions: [
        { URI: { operator: '≈', value: '/favicon.ico' } },
        { UserAgent: { operator: '≈', value: 'Go-http-client' } },
    ] } });
    e.mbOpen('test');
    if (mb.logic === 'OR' && mb.rows.length === 2) ok('OR composite parsed into 2 rows');
    else ko('OR parse: ' + JSON.stringify(mb));
    e.mbApply();
    parsed = JSON.parse(target);
    if (parsed.Composite && parsed.Composite.operator === 'OR' && parsed.Composite.conditions.length === 2)
        ok('OR composite emitted');
    else ko('OR emit: ' + target);

    // 4) operator '*' must not carry a value
    e.mbOpen('test');
    mb.logic = 'single';
    mb.rows = [{ field: 'Header', nameOp: '=', nameVal: 'X-Test', op: '*', value: '' }];
    e.mbApply();
    parsed = JSON.parse(target);
    if (parsed.Header && parsed.Header.operator === '*' && !('value' in parsed.Header))
        ok("'*' operator omits value field");
    else ko("'*' emit: " + target);

    // 5) nested composite is rejected (left to JSON mode) rather than mangled
    target = JSON.stringify({ Composite: { operator: 'AND', conditions: [
        { Composite: { operator: 'OR', conditions: [{ URI: { operator: '=', value: '/x' } }] } },
    ] } });
    e.mbOpen('test');
    if (mb.mode === 'json' && /嵌套/.test(mb.error)) ok('nested composite falls back to JSON mode with error');
    else ko('nested composite handling: mode=' + mb.mode + ' error=' + mb.error);

    // 6) invalid JSON input goes to JSON mode, not a throw
    target = 'this is not json';
    e.mbOpen('test');
    if (mb.mode === 'json') ok('invalid JSON opens in JSON mode');
    else ko('invalid JSON mode: ' + mb.mode);

    // 7) Regression: switching to visual must NOT force visual mode / render
    //    stale rows when the JSON is unparseable.
    const cleanMatcher = JSON.stringify({ Composite: { operator: 'OR', conditions: [
        { URI: { operator: '=', value: '/favicon.ico' } },
        { URI: { operator: '≈', value: '/wp-content/uploads/' } },
    ] } });
    // seed a previous visualization so stale rows exist
    mb.mode = 'json'; mb.json = cleanMatcher; mb.error = '';
    e.mbRawToRows();
    const staleSnapshot = JSON.stringify(mb.rows);
    // truly unparseable input (not JSON / not a matcher) for the stale-visual regression
    const junkJson = '{ broken json ,,,';

    // (a) direct button mbRawToRows: returns false, error shown, stale rows not adopted, JSON untouched
    mb.mode = 'json'; mb.json = junkJson; mb.error = '';
    const rawRet = e.mbRawToRows();
    if (rawRet === false && mb.error && JSON.stringify(mb.rows) === staleSnapshot && mb.json === junkJson)
        ok('unparseable JSON: mbRawToRows returns false, error shown, stale rows not adopted, JSON untouched');
    else ko('unparseable mbRawToRows: ret=' + rawRet + ' error=' + mb.error + ' rows=' + JSON.stringify(mb.rows));

    // (b) mode toggle mbMode('visual'): does NOT force visual; stays JSON with error
    mb.mode = 'json'; mb.json = junkJson; mb.error = '';
    e.mbMode('visual');
    if (mb.mode === 'json' && mb.error && JSON.stringify(mb.rows) === staleSnapshot)
        ok("mbMode('visual') with unparseable JSON stays in JSON mode, no stale-visual");
    else ko("mbMode('visual') forced stale visual: mode=" + mb.mode + ' error=' + mb.error);

    // (c) control: mode toggle with valid clean JSON DOES switch to visual + reparse rows
    mb.mode = 'json'; mb.json = cleanMatcher; mb.error = '';
    e.mbMode('visual');
    if (mb.mode === 'visual' && !mb.error && mb.rows.length === 2 && mb.rows[1].value === '/wp-content/uploads/')
        ok("mbMode('visual') with valid JSON switches to visual and reparses rows");
    else ko("mbMode('visual') valid: mode=" + mb.mode + ' rows=' + JSON.stringify(mb.rows));

    // (d) standalone button returns true on success
    mb.mode = 'json'; mb.json = cleanMatcher; mb.error = '';
    if (e.mbRawToRows() === true && mb.mode === 'visual') ok('mbRawToRows returns true on success');
    else ko('mbRawToRows success return value');

    // 8) Auto-normalize: a COMPILED runtime matcher (_matcher_crc /
    //    _sorted_conditions / inner duplicate copies, matcher.precompute +
    //    compile_runtime_snapshot output) is stripped + unpacked, then parsed.
    const compiledMatcher = JSON.stringify({
        Composite: { operator: 'OR', conditions: [
            { _matcher_crc: 1, _sorted_conditions: [{ type: 'URI', cond: { operator: '=', value: '/favicon.ico' }, order: 2 }], URI: { operator: '=', value: '/favicon.ico' } },
            { _matcher_crc: 2, _sorted_conditions: [{ type: 'URI', cond: { operator: '≈', value: '/wp-content/uploads/' }, order: 2 }], URI: { operator: '≈', value: '/wp-content/uploads/' } },
        ] },
        _sorted_conditions: [{ type: 'Composite', cond: { operator: 'OR', conditions: [] }, order: 10 }],
        _matcher_crc: 3,
        _matcher_def: { anything: true },
    });

    // (a) compiled form now re-parses into visual
    mb.mode = 'json'; mb.json = compiledMatcher; mb.error = '';
    const compRet = e.mbRawToRows();
    if (compRet === true && mb.mode === 'visual' && !mb.error
        && mb.rows.length === 2 && mb.rows[0].op === '=' && mb.rows[0].value === '/favicon.ico'
        && mb.rows[1].op === '≈' && mb.rows[1].value === '/wp-content/uploads/' && mb.logic === 'OR')
        ok('compiled runtime matcher auto-normalized (strip _ keys + unpack mirror) and visualized');
    else ko('compiled matcher normalize: ret=' + compRet + ' mode=' + mb.mode + ' logic=' + mb.logic + ' rows=' + JSON.stringify(mb.rows) + ' err=' + mb.error);

    // (b) emitted JSON is CLEAN: no '_'-prefixed metadata anywhere, correct shape
    let outTarget = compiledMatcher;
    e.mbBindTarget('clean-emit', () => compiledMatcher, (v) => { outTarget = v; });
    mb.target = 'clean-emit'; mb.mode = 'visual';
    e.mbApply();
    let emitted = JSON.parse(outTarget);
    const hasUnderscoreKey = (o) => o && typeof o === 'object' && (Array.isArray(o) ? o.some(hasUnderscoreKey)
        : Object.keys(o).some(k => k.charAt(0) === '_' || hasUnderscoreKey(o[k])));
    if (!hasUnderscoreKey(emitted) && emitted.Composite && emitted.Composite.conditions.length === 2
        && emitted.Composite.conditions.every(c => Object.keys(c).length === 1))
        ok('mbApply emits clean authoring JSON (no _ keys, 1-key conditions)');
    else ko('clean emit: ' + outTarget);

    // (c) inert / metadata-only matcher still NOT visualizable (and not savable): {} and _-keys-only
    mb.mode = 'json'; mb.error = '';
    mb.json = '{}'; const rEmpty = e.mbRawToRows();
    const emptyOk = (rEmpty === false && mb.mode === 'json');
    mb.json = '{"_matcher_crc":123,"_sorted_conditions":[]}'; const rMeta = e.mbRawToRows();
    const metaOk = (rMeta === false && mb.mode === 'json');
    if (emptyOk && metaOk) ok('empty {} and metadata-only matcher still rejected (P1 no empty matcher)');
    else ko('inert matcher handling: empty ret=' + rEmpty + ' meta ret=' + rMeta + ' mode=' + mb.mode);

    // (d) inner _ keys stripped inside Composite conditions
    mb.mode = 'json'; mb.error = '';
    mb.json = JSON.stringify({ Composite: { operator: 'AND', conditions: [ { _matcher_crc: 9, URI: { operator: '=', value: '/a' } } ] } });
    const rInner = e.mbRawToRows();
    if (rInner === true && mb.rows.length === 1 && mb.rows[0].value === '/a') ok('inner _ keys stripped inside Composite conditions');
    else ko('inner _ strip in Composite: ' + JSON.stringify(mb.rows) + ' err=' + mb.error);

    // Unknown fields / operators must remain in JSON, never silently reset.
    mb.mode = 'json'; mb.error = '';
    mb.json = JSON.stringify({ Foo: { operator: '=', value: 'x' } });
    const unknownField = e.mbRawToRows();
    if (unknownField === false && mb.mode === 'json' && /未知字段/.test(mb.error)) ok('unknown field rejected, not reset to URI');
    else ko('unknown field reset: ' + mb.error + ' mode=' + mb.mode);

    mb.mode = 'json'; mb.error = '';
    mb.json = JSON.stringify({ URI: { operator: '???', value: 'x' } });
    const unknownOp = e.mbRawToRows();
    if (unknownOp === false && mb.mode === 'json' && /未知运算/.test(mb.error)) ok('unknown operator rejected, not reset to ≈');
    else ko('unknown operator reset: ' + mb.error + ' mode=' + mb.mode);

    mb.mode = 'json'; mb.error = '';
    mb.json = JSON.stringify({ URI: { operator: '=', value: 'x', name_operator: '???' } });
    const unknownNameOp = e.mbRawToRows();
    if (unknownNameOp === false && mb.mode === 'json' && /未知名称运算/.test(mb.error)) ok('unknown name operator rejected');
    else ko('unknown name operator reset: ' + mb.error + ' mode=' + mb.mode);

    mb.mode = 'json'; mb.error = '';
    mb.json = JSON.stringify({ Composite: { operator: 'XOR', conditions: [ { URI: { operator: '=', value: 'x' } } ] } });
    const unknownComposite = e.mbRawToRows();
    if (unknownComposite === false && mb.mode === 'json' && /Composite/.test(mb.error)) ok('unknown Composite operator rejected, not reset to OR');
    else ko('unknown Composite operator reset: ' + mb.error + ' mode=' + mb.mode);

    finish();
}

function finish() {
    console.log('');
    console.log('matcher builder tests: %d passed, %d failed', PASS, FAIL);
    process.exit(FAIL ? 1 : 0);
}

main();
