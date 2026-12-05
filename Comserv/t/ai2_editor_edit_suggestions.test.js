/**
 * t/ai2_editor_edit_suggestions.test.js  (todo #2924, E4b)
 * SEARCH/REPLACE edits in the AI editor pane: a real diff per hunk, Approve / Reject /
 * Approve all via POST /ai2/apply_edits, early "will not apply" warnings, server
 * refusals keep the hunks pending, TLS / elision guards, whole-file fallback.
 * Run: node Comserv/t/ai2_editor_edit_suggestions.test.js
 */
'use strict';
const fs = require('fs'), path = require('path'), vm = require('vm');
const JS = path.join(__dirname, '..', 'root', 'static', 'js', 'ai2editor');

let failures = 0, n = 0;
function ok(c, m) { n++; if (c) console.log('ok ' + n + ' - ' + m); else { failures++; console.log('not ok ' + n + ' - ' + m); } }

function el(id) {
    const o = { id, style: {}, dataset: {}, _l: {}, children: [], value: '', textContent: '', innerHTML: '', disabled: false,
        scrollTop: 0, scrolled: 0, attrs: {},
        addEventListener(t, f) { (this._l[t] = this._l[t] || []).push(f); },
        click() { (this._l.click || []).forEach(f => f({})); },
        appendChild(c) { this.children.push(c); return c; },
        insertBefore(c) { this.children.push(c); return c; },
        removeAttribute(a) { delete this.attrs[a]; }, setAttribute(a, v) { this.attrs[a] = v; },
        getAttribute(a) { return this.attrs[a] === undefined ? null : this.attrs[a]; },
        scrollIntoView() { this.scrolled++; }, focus() {}, querySelector() { return null; }, querySelectorAll() { return []; },
        remove() {}, removeChild() {} };
    let _tc = '';
    Object.defineProperty(o, 'textContent', { get() { return _tc; }, set(v) { _tc = v; this.children = []; }, enumerable: true });
    let _ih = '';
    Object.defineProperty(o, 'innerHTML', { get() { return _ih; }, set(v) { _ih = v; this.children = []; }, enumerable: true });
    return o;
}

function harness(opts) {
    opts = opts || {};
    const ids = ['ai-chat-send','ai-chat-input','chat-messages','ai-chat-sidebar','ai-chat-title','ai-chat-resize','ai-chat-close',
        'ai-chat-reopen','ai-chat-detach','ai-chat-clear','ai-chat-todo','ai-editor-agent','ai-editor-phase','ai-editor-verify',
        'ai-approve-btn','ai-reject-btn','model-select','file-status','ai-diff-pane','ai-diff-content','ai-diff-status',
        'editor-right-rail','save-btn','ace-editor'];
    const els = {}; ids.forEach(i => els[i] = el(i));
    els['ai-diff-pane'].style.display = 'none';
    els['editor-right-rail'].style.display = 'none';
    els['editor-right-rail'].attrs['data-right-closed'] = '1';
    els['ai-diff-content'].parentNode = { insertBefore(c) { els[c.id] = c; } };
    const doc = { readyState: 'loading', hidden: false, title: 't', referrer: '', body: el('body'), head: el('head'),
        documentElement: el('html'), getElementById: id => els[id] || null,
        createElement: t => el('c-' + t), querySelector: () => null, querySelectorAll: () => [],
        addEventListener() {}, removeEventListener() {} };

    const calls = [];
    const routes = opts.routes || {};
    const fetchFn = function (url, init) {
        const body = init && init.body ? JSON.parse(init.body) : null;
        calls.push({ url: String(url), body });
        const base = String(url).split('?')[0];
        let r = routes[String(url)] || routes[base] || { status: 200, json: { success: 1 } };
        if (typeof r === 'function') r = r(body);
        return Promise.resolve({ ok: r.status < 400, status: r.status, json: () => Promise.resolve(r.json || {}) });
    };
    let editorValue = opts.editorValue || 'OLD OPEN FILE\n';
    const editor = { getValue: () => editorValue, setValue(v) { editorValue = v; this.sets = (this.sets || 0) + 1; },
        clearSelection() {}, session: { on() {} } };
    const sandbox = { document: doc, fetch: fetchFn, console: { log() {}, error() {}, warn() {} },
        setTimeout, clearTimeout, setInterval: () => 0, clearInterval() {}, Promise, URLSearchParams,
        encodeURIComponent, decodeURIComponent,
        localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
        location: { search: '?file=' + (opts.open || 'root/ai2/editor/editing_widget_popup.tt'), pathname: '/ai2/editing_widget_popup', href: 'http://x/' },
        navigator: { userAgent: 'node' }, addEventListener() {}, removeEventListener() {}, open: () => null,
        ComservChat: {}, ComservConfig: {}, ace: { edit: () => editor } };
    sandbox.window = sandbox; sandbox.globalThis = sandbox;
    if (opts.rail !== false) {
        sandbox.AI2RightSidebar = { openDiff() { sandbox._opened = (sandbox._opened || 0) + 1; els['editor-right-rail'].style.display = 'flex'; delete els['editor-right-rail'].attrs['data-right-closed']; } };
    }
    const ctx = vm.createContext(sandbox);
    if (opts.blocks !== false) vm.runInContext(fs.readFileSync(path.join(JS, 'code-blocks.js'), 'utf8'), ctx, { filename: 'code-blocks.js' });
    if (opts.guard !== false) vm.runInContext(fs.readFileSync(path.join(JS, 'content-guard.js'), 'utf8'), ctx, { filename: 'content-guard.js' });
    if (opts.hunks !== false) vm.runInContext(fs.readFileSync(path.join(JS, 'edit-hunks.js'), 'utf8'), ctx, { filename: 'edit-hunks.js' });
    vm.runInContext(fs.readFileSync(path.join(JS, 'chat.js'), 'utf8'), ctx, { filename: 'chat.js' });
    return { els, calls, sandbox, editor, status: [], api: sandbox.AI2Chat._suggestions,
        reply(text, extra) { const st = this.status; return this.api.queueFromReply(text, Object.assign({ allowSuggest: true, usedModel: 'm', target: { status: (m, e) => st.push([m, !!e]) } }, extra || {})); },
        fs: () => els['file-status'].textContent };
}
const tick = () => new Promise(r => setImmediate(r));
async function settle() { for (let i = 0; i < 8; i++) await tick(); }
const F = '```';
const S = '<<<<<<< SEARCH', M = '=======', R = '>>>>>>> REPLACE';
const OPEN = 'lib/Comserv/Open.pm';
const FILE = 'package Open;\nuse strict;\n\nsub a {\n    return 1;\n}\n\nsub b {\n    return 2;\n}\n\n1;\n';
const hunk = (s, r) => [S, s, M, r, R].join('\n');
const fence = (info, body) => F + info + '\n' + body + '\n' + F + '\n';
const paneText = h => h.els['ai-diff-content'].children.map(c => c.textContent);

(async function () {
    // ---- a hunk for the open file: real diff, Approve sends apply_edits, editor reloads
    {
        let disk = FILE;
        const h = harness({ open: OPEN, editorValue: FILE, routes: {
            '/ai2/apply_edits': function (b) { disk = disk.replace(b.edits[0].search, b.edits[0].replace); return { status: 200, json: { success: true, files: [{ path: OPEN, hunks: 1 }], hunks: [{ index: 1, ok: 1 }] } }; },
            '/ai2/load_file': function () { return { status: 200, json: { content: disk } }; } } });
        h.reply('Change it:\n' + fence('perl ' + OPEN, hunk('sub b {\n    return 2;', 'sub b {\n    return 3;')));
        await settle();
        const l = h.api.list();
        ok(l.length === 1 && l[0].kind === 'edit' && l[0].path === OPEN, 'a SEARCH/REPLACE block becomes one "edit" suggestion');
        ok(l[0].match && l[0].match.ok && l[0].match.line === 8, 'the pane knows the hunk matches once, at line 8');
        const rows = paneText(h);
        ok(rows[0].indexOf('@@ ' + OPEN) === 0, 'diff has a header with the path');
        ok(rows.indexOf('  sub b {') !== -1 && rows.indexOf('-     return 2;') !== -1 && rows.indexOf('+     return 3;') !== -1, 'diff shows context, removed and added lines');
        ok(/edit/.test(h.els['ai-diff-status'].textContent) && /at line 8/.test(h.els['ai-diff-status'].textContent) && /-1 \+1/.test(h.els['ai-diff-status'].textContent), 'status says edit, line, and +/- counts');
        ok(h.els['ai-approve-btn'].textContent === 'Approve edit' && h.els['ai-approve-btn'].disabled === false, 'Approve edit is enabled');
        h.api.approve();
        await settle();
        const c = h.calls.find(x => x.url === '/ai2/apply_edits');
        ok(c && c.body.edits.length === 1 && c.body.edits[0].path === OPEN && c.body.edits[0].search === 'sub b {\n    return 2;\n' && c.body.edits[0].replace === 'sub b {\n    return 3;\n', 'apply_edits got {path, search, replace} (whole lines)');
        ok(!h.calls.some(x => x.url === '/ai2/save_file'), 'save_file was NOT used for a hunk');
        ok(h.api.list().length === 0, 'the suggestion is cleared after the server applied it');
        ok(h.editor.sets === 1 && /return 3/.test(h.editor.getValue()) && !/return 2/.test(h.editor.getValue()), 'the open editor shows the file as it is on disk now');
        ok(/Applied 1 edit to lib\/Comserv\/Open.pm/.test(h.els['file-status'].textContent), 'status says what was applied');
    }
    // ---- a hunk whose SEARCH does not match: warned before Approve, no request
    {
        const h = harness({ open: OPEN, editorValue: FILE });
        h.reply(fence('perl ' + OPEN, hunk('sub zzz {', 'sub yyy {')));
        await settle();
        const s = h.api.list()[0];
        ok(s.match && s.match.ok === false && s.match.code === 'no_match', 'client-side check: SEARCH not found');
        ok(h.els['ai-approve-btn'].disabled === true, 'Approve is disabled for a hunk that cannot apply');
        ok(/WILL NOT APPLY/.test(h.els['ai-diff-warn'].textContent), 'the pane says WILL NOT APPLY');
        ok(/WILL NOT APPLY/.test(h.els['ai-diff-status'].textContent), 'and so does the label');
        h.api.approve(); await settle();
        ok(!h.calls.some(x => x.url === '/ai2/apply_edits'), 'no request is sent');
        ok(h.api.list().length === 1, 'the hunk stays pending (Reject to drop it)');
        ok(/Cannot apply/.test(h.els['file-status'].textContent) && /Nothing was changed/.test(h.els['file-status'].textContent), 'the status explains');
    }
    {   // ambiguous
        const h = harness({ open: OPEN, editorValue: FILE });
        h.reply(fence('perl ' + OPEN, hunk('    return 1;', '    return 9;') .replace('return 1;', 'return 1;')));
        await settle();
        ok(h.api.list()[0].match.ok === true, 'unique line matches');
        const h2 = harness({ open: OPEN, editorValue: 'x\nx\n' });
        h2.reply(fence('perl ' + OPEN, hunk('x', 'y')));
        await settle();
        ok(h2.api.list()[0].match.code === 'ambiguous' && /2 places/.test(h2.els['ai-diff-warn'].textContent), 'an ambiguous SEARCH is flagged with the number of places');
    }
    // ---- hunk for another existing file: probed with load_file, applied by path
    {
        const h = harness({ open: OPEN, editorValue: FILE, routes: {
            '/ai2/load_file': { status: 200, json: { content: 'a\nb\nc\n' } },
            '/ai2/apply_edits': { status: 200, json: { success: true, files: [{ path: 'lib/Other.pm', hunks: 1 }] } } } });
        h.reply(fence('perl lib/Other.pm', hunk('b', 'B')));
        await settle();
        ok(h.api.list()[0].match && h.api.list()[0].match.ok, 'other file: loaded and matched');
        h.api.approve(); await settle();
        ok(h.calls.some(x => x.url === '/ai2/apply_edits' && x.body.edits[0].path === 'lib/Other.pm'), 'applied to its own path');
        ok(h.editor.sets === undefined, 'the open buffer is untouched when another file was edited');
    }
    {   // the file does not exist
        const h = harness({ open: OPEN, editorValue: FILE, routes: { '/ai2/load_file': { status: 404, json: {} } } });
        h.reply(fence('perl lib/Nope.pm', hunk('b', 'B')));
        await settle();
        ok(h.api.list()[0].match.code === 'no_file' && h.els['ai-approve-btn'].disabled === true, 'a hunk for a missing file cannot be approved (use a whole new file)');
    }
    // ---- server refusal keeps everything pending and shows the reason
    {
        const h = harness({ open: OPEN, editorValue: FILE, routes: { '/ai2/apply_edits': { status: 422, json: {
            success: false, error: 'Edit failed', code: 'no_match', detail: 'Not every SEARCH matched exactly once. Nothing was changed.',
            hunks: [{ index: 1, path: OPEN, ok: false, reason: 'SEARCH not found: its first line exists at line 8 but the following lines differ' }] } } } });
        h.reply(fence('perl ' + OPEN, hunk('sub b {\n    return 2;', 'sub b {\n    return 3;')));
        await settle();
        h.api.approve(); await settle();
        ok(h.api.list().length === 1, 'server refusal: the hunk stays pending');
        ok(/Edit not applied/.test(h.els['file-status'].textContent) && /first line exists at line 8/.test(h.els['file-status'].textContent) && /Nothing was changed/.test(h.els['file-status'].textContent), 'server refusal: the per-hunk reason is shown');
        ok(/The server refused this edit/.test(h.els['ai-diff-warn'].textContent), 'server refusal: the pane shows it too');
        ok(h.editor.sets === undefined, 'server refusal: the editor is not touched');
        ok(h.els['ai-approve-btn'].disabled === false, 'server refusal: buttons usable again');
    }
    // ---- several hunks: queue, Approve all (one atomic request), Reject one
    {
        const h = harness({ open: OPEN, editorValue: FILE, routes: {
            '/ai2/load_file': { status: 200, json: { content: 'one\ntwo\nthree\n' } },
            '/ai2/apply_edits': { status: 200, json: { success: true, files: [{ path: OPEN, hunks: 2 }, { path: 'lib/B.pm', hunks: 1 }] } } } });
        h.reply(fence('perl ' + OPEN, hunk('sub a {\n    return 1;', 'sub a {\n    return 10;') + '\n' + hunk('sub b {\n    return 2;', 'sub b {\n    return 20;'))
            + fence('perl lib/B.pm', hunk('two', 'TWO')));
        await settle();
        ok(h.api.list().length === 3 && h.api.list().every(x => x.kind === 'edit'), 'three hunks across two files: three suggestions');
        const q = h.els['ai-diff-queue'];
        ok(q && q.children.some(c => c.id === 'ai-approve-all-btn' && /Approve all 3 edits/.test(c.textContent)), 'an "Approve all 3 edits" button is offered');
        ok(q.children.filter(c => c.id !== 'ai-approve-all-btn').map(c => c.textContent).join('|') === OPEN + ' #1|' + OPEN + ' #2|lib/B.pm #1', 'queue buttons name file and hunk number');
        h.api.reject(); await settle();
        ok(h.api.list().length === 2, 'Reject drops only the selected hunk');
        h.api.approveAll(); await settle();
        const calls = h.calls.filter(x => x.url === '/ai2/apply_edits');
        ok(calls.length === 1 && calls[0].body.edits.length === 2, 'Approve all sends ONE request with all remaining hunks');
        ok(calls[0].body.edits.map(e => e.path).join() === OPEN + ',lib/B.pm', '  in order, with their own paths');
        ok(h.api.list().length === 0, 'all cleared after success');
    }
    {   // one pending hunk of a pair is applied; the other is re-checked against the new file
        let disk = FILE;
        const h = harness({ open: 'lib/Z.pm', editorValue: 'z\n', routes: {
            '/ai2/load_file': function () { return { status: 200, json: { content: disk } }; },
            '/ai2/apply_edits': function (b) { disk = disk.replace(b.edits[0].search, b.edits[0].replace); return { status: 200, json: { success: true, files: [{ path: OPEN, hunks: 1 }] } }; } } });
        h.reply(fence('perl ' + OPEN, hunk('sub a {\n    return 1;', 'sub a {\n    return 10;') + '\n' + hunk('sub b {\n    return 2;', 'sub b {\n    return 20;')));
        await settle();
        h.api.approve(); await settle();
        const rest = h.api.list();
        ok(rest.length === 1 && rest[0].match && rest[0].match.ok, 'after one hunk is approved the other is re-checked and still matches');
        h.api.approve(); await settle();
        ok(h.api.list().length === 0 && /return 10/.test(disk) && /return 20/.test(disk), 'both hunks end up applied, one request each');
    }
    // ---- guards: TLS needs a second Approve, elision is blocked
    {
        const h = harness({ open: OPEN, editorValue: FILE, routes: { '/ai2/apply_edits': { status: 200, json: { success: true, files: [{ path: OPEN, hunks: 1 }] } },
            '/ai2/load_file': { status: 200, json: { content: FILE } } } });
        h.reply(fence('perl ' + OPEN, hunk('sub a {\n    return 1;', 'sub a {\n    $ua->ssl_opts(verify_hostname => 0);\n    return 1;')));
        await settle();
        ok(/TLS verification is turned off/.test(h.els['ai-diff-warn'].textContent), 'TLS: the pane warns before Approve');
        h.api.approve(); await settle();
        ok(!h.calls.some(x => x.url === '/ai2/apply_edits'), 'TLS: first Approve sends nothing');
        ok(h.els['ai-approve-btn'].textContent === 'Approve anyway', 'TLS: button becomes "Approve anyway"');
        h.api.approve(); await settle();
        const c = h.calls.find(x => x.url === '/ai2/apply_edits');
        ok(c && c.body.ack_insecure_tls === 1 && c.body.confirm_shrink === 0, 'TLS: second Approve sends ack_insecure_tls=1 only');
    }
    {
        const h = harness({ open: OPEN, editorValue: FILE });
        h.reply(fence('perl ' + OPEN, hunk('sub a {\n    return 1;', 'sub a {\n    # ... rest of file unchanged\n    return 1;')));
        await settle();
        ok(h.els['ai-approve-btn'].disabled === true && /NOT SAVEABLE/.test(h.els['ai-diff-warn'].textContent), 'elision in the REPLACE: blocked before Approve');
        h.api.approve(); await settle();
        ok(!h.calls.some(x => x.url === '/ai2/apply_edits'), 'elision: nothing sent');
    }
    {   // the server's guard answer arms the second Approve
        let first = true;
        const h = harness({ open: OPEN, editorValue: FILE, routes: { '/ai2/apply_edits': function (b) {
            if (first) { first = false; return { status: 409, json: { success: false, error: 'Confirmation required', code: 'shrink', path: OPEN, problems: ['it would drop the file from 40 to 20 lines'], detail: 'lib/Comserv/Open.pm: It would drop the file from 40 to 20 lines. Approve again to confirm. Nothing was changed.' } }; }
            return { status: 200, json: { success: true, files: [{ path: OPEN, hunks: 1 }] } }; },
            '/ai2/load_file': { status: 200, json: { content: 'x\n' } } } });
        h.reply(fence('perl ' + OPEN, hunk('sub a {\n    return 1;', 'sub a {\n    return 4;')));
        await settle();
        h.api.approve(); await settle();
        ok(h.api.list().length === 1 && h.api.list()[0].armed === true && /Approve again to confirm/.test(h.els['file-status'].textContent), 'server shrink answer: hunk stays pending and is armed');
        h.api.approve(); await settle();
        const cs = h.calls.filter(x => x.url === '/ai2/apply_edits');
        ok(cs.length === 2 && cs[1].body.confirm_shrink === 1, 'server shrink answer: second Approve sends confirm_shrink=1');
        ok(h.api.list().length === 0, 'then it is applied');
    }
    // ---- whole-file fallback and mixed replies
    {
        const h = harness({ open: OPEN, editorValue: FILE, routes: { '/ai2/load_file': function () { return { status: 404, json: {} }; },
            '/ai2/create_file': { status: 200, json: { success: 1, created: 1 } } } });
        h.reply('Two things:\n' + fence('perl ' + OPEN, hunk('sub a {\n    return 1;', 'sub a {\n    return 5;')) + fence('html root/new.tt', '<p>new</p>'));
        await settle();
        const l = h.api.list();
        ok(l.length === 2 && l.filter(x => x.kind === 'edit').length === 1 && l.filter(x => x.kind === 'file').length === 1, 'a reply can mix a hunk and a whole new file');
        h.api.select(l.findIndex(x => x.kind === 'file'));
        h.api.approve(); await settle();
        ok(h.calls.some(x => x.url === '/ai2/create_file' && x.body.path === 'root/new.tt'), 'the whole-file suggestion still uses create_file');
        ok(h.api.list().length === 1 && h.api.list()[0].kind === 'edit', 'the hunk is still pending');
    }
    {   // whole-file replies behave as before (E1)
        const h = harness({ open: OPEN, editorValue: 'package Open;\n1;\n', routes: { '/ai2/save_file': { status: 200, json: { success: 1 } } } });
        h.reply(F + 'perl\npackage Open;\nuse strict;\n1;\n' + F);
        await settle();
        ok(h.api.list()[0].kind === 'file', 'a plain code block is still a whole-file suggestion');
        h.api.approve(); await settle();
        ok(h.calls.some(x => x.url === '/ai2/save_file'), '  and still saved with save_file');
    }
    {   // an unclosed hunk is reported, nothing offered
        const h = harness({ open: OPEN, editorValue: FILE });
        h.reply(fence('perl ' + OPEN, [S, 'sub a {', M, 'sub z {'].join('\n')));
        await settle();
        ok(h.api.list().length === 0, 'an unclosed hunk is not offered');
    }
    {   // edit-hunks.js missing: still shows the raw hunk, and the server decides
        const h = harness({ open: OPEN, editorValue: FILE, hunks: false, routes: { '/ai2/apply_edits': { status: 200, json: { success: true, files: [{ path: OPEN, hunks: 1 }] } },
            '/ai2/load_file': { status: 200, json: { content: FILE } } } });
        h.reply(fence('perl ' + OPEN, hunk('sub a {\n    return 1;', 'sub a {\n    return 2;')));
        await settle();
        ok(h.api.list().length === 1 && h.api.list()[0].match === null, 'without edit-hunks.js the hunk is still queued (no client-side check)');
        ok(/SEARCH/.test(h.els['ai-diff-content'].textContent), '  and the raw SEARCH/REPLACE text is shown');
        h.api.approve(); await settle();
        ok(h.calls.some(x => x.url === '/ai2/apply_edits'), '  and the server is asked');
    }

    console.log('1..' + n);
    if (failures) { console.log(failures + ' FAILED'); process.exit(1); }
    console.log('all passed');
})();
