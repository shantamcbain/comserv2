/**
 * t/ai2_editor_suggestions.test.js  (todo #2924: E1, E2, E3, E8)
 *   E1 Approve sends the suggestion text (a copy taken before anything is cleared)
 *      and keeps it pending when the save fails.
 *   E2 A block for a file that does not exist is saved with /ai2/create_file.
 *   E3 Each code block is routed to its own file, never to the open file by default.
 *   E8 The right rail opens and the pane scrolls into view when a suggestion arrives.
 * Run: node Comserv/t/ai2_editor_suggestions.test.js
 */
'use strict';
const fs = require('fs'), path = require('path'), vm = require('vm');
const JS = path.join(__dirname, '..', 'root', 'static', 'js', 'ai2editor');

let failures = 0, n = 0;
function ok(c, m) { n++; if (c) console.log('ok ' + n + ' - ' + m); else { failures++; console.log('not ok ' + n + ' - ' + m); } }

function el(id) {
    return { id, style: {}, dataset: {}, _l: {}, children: [], value: '', textContent: '', innerHTML: '', disabled: false,
        scrollTop: 0, scrolled: 0, attrs: {},
        addEventListener(t, f) { (this._l[t] = this._l[t] || []).push(f); },
        click() { (this._l.click || []).forEach(f => f({})); },
        appendChild(c) { this.children.push(c); return c; },
        insertBefore(c) { this.children.push(c); return c; },
        removeAttribute(a) { delete this.attrs[a]; }, setAttribute(a, v) { this.attrs[a] = v; },
        getAttribute(a) { return this.attrs[a] === undefined ? null : this.attrs[a]; },
        scrollIntoView() { this.scrolled++; }, focus() {}, querySelector() { return null; }, querySelectorAll() { return []; },
        remove() {}, removeChild() {} };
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
    vm.runInContext(fs.readFileSync(path.join(JS, 'chat.js'), 'utf8'), ctx, { filename: 'chat.js' });
    return { els, calls, sandbox, editor, status: [], api: sandbox.AI2Chat._suggestions,
        reply(text, extra) { const st = this.status; return this.api.queueFromReply(text, Object.assign({ allowSuggest: true, usedModel: 'm', target: { status: (m, e) => st.push([m, !!e]) } }, extra || {})); },
        fs: () => els['file-status'].textContent };
}
const tick = () => new Promise(r => setImmediate(r));
async function settle() { for (let i = 0; i < 6; i++) await tick(); }
const F = '```';
const OPEN = 'root/ai2/editor/editing_widget_popup.tt';

(async function () {
    // ---- E1: Approve sends the code and only clears after success
    {
        const h = harness({ routes: { '/ai2/save_file': { status: 200, json: { success: 1, path: OPEN } } } });
        h.reply('Do it:\n' + F + 'html\n<p>NEW CONTENT</p>\n' + F);
        await settle();
        ok(h.api.list().length === 1, 'E1: one suggestion pending');
        h.els['ai-approve-btn'].click ? null : null;
        h.api.approve();
        await settle();
        const save = h.calls.find(c => c.url === '/ai2/save_file');
        ok(save && save.body.content === '<p>NEW CONTENT</p>', 'E1: save_file received the suggestion content (not null)');
        ok(save && save.body.path === OPEN, 'E1: saved to the open file');
        ok(h.api.list().length === 0, 'E1: suggestion cleared after the successful save');
        ok(h.editor.sets === 1 && h.editor.getValue() === '<p>NEW CONTENT</p>', 'E1: editor shows the saved content');
        ok(h.els['ai-diff-pane'].style.display === 'none', 'E1: pane hidden after save');
    }
    // ---- E1: failed save keeps the suggestion
    {
        const h = harness({ routes: { '/ai2/save_file': { status: 500, json: { success: 0, error: 'Failed to write file' } } } });
        h.reply(F + 'html\n<p>KEEP ME</p>\n' + F);
        await settle();
        h.api.approve();
        await settle();
        ok(h.api.list().length === 1 && h.api.list()[0].code === '<p>KEEP ME</p>', 'E1: failed save keeps the suggestion pending (retry possible)');
        ok(/Save failed: Failed to write file/.test(h.els['file-status'].textContent), 'E1: failure is shown');
        ok(h.editor.sets === undefined, 'E1: editor not changed when the save failed');
        ok(h.els['ai-approve-btn'].disabled === false, 'E1: Approve usable again');
    }
    // ---- E2: new file -> create_file, existing other file -> save_file
    {
        const h = harness({ routes: {
            '/ai2/load_file': function () { return { status: 404, json: {} }; },
            '/ai2/create_file': { status: 200, json: { success: 1, created: 1, path: 'root/nextcloud/new.tt' } } } });
        h.reply(F + 'html root/nextcloud/new.tt\n<p>brand new</p>\n' + F);
        await settle();
        ok(h.api.list()[0].exists === false, 'E2: pane knows the file is new');
        ok(/NEW file/.test(h.els['ai-diff-status'].textContent), 'E2: pane says NEW file');
        h.api.approve();
        await settle();
        const c = h.calls.find(x => x.url === '/ai2/create_file');
        ok(c && c.body.path === 'root/nextcloud/new.tt' && c.body.content === '<p>brand new</p>', 'E2: new file saved with /ai2/create_file');
        ok(!h.calls.some(x => x.url === '/ai2/save_file'), 'E2: save_file not used for a new file');
        ok(h.editor.sets === undefined, 'E2: open file in the editor untouched');
        ok(h.api.list().length === 0, 'E2: cleared after create');
        ok(/Created root\/nextcloud\/new.tt/.test(h.els['file-status'].textContent), 'E2: status says Created');
    }
    {
        const h = harness({ routes: { '/ai2/load_file': { status: 200, json: { content: 'a\nb\nc\n' } }, '/ai2/save_file': { status: 200, json: { success: 1 } } } });
        h.reply(F + 'perl lib/Other.pm\npackage Other;\n1;\n' + F);
        await settle();
        ok(h.api.list()[0].exists === true && /replaces the whole file/.test(h.els['ai-diff-status'].textContent), 'E2: existing other file is flagged as a whole-file replace');
        h.api.approve(); await settle();
        ok(h.calls.some(x => x.url === '/ai2/save_file' && x.body.path === 'lib/Other.pm'), 'E2: existing other file saved with save_file at its own path');
        ok(h.editor.sets === undefined, 'E2: open editor buffer not overwritten by a block for another file');
    }
    {   // create refused 409 -> stays pending, says so, no silent overwrite
        const h = harness({ routes: { '/ai2/load_file': { status: 404, json: {} }, '/ai2/create_file': { status: 409, json: { success: 0, error: 'File already exists' } } } });
        h.reply(F + 'perl lib/Race.pm\n1;\n' + F); await settle();
        h.api.approve(); await settle();
        ok(h.api.list().length === 1, 'E2: 409 keeps the suggestion pending');
        ok(!h.calls.some(x => x.url === '/ai2/save_file'), 'E2: 409 does not silently fall through to an overwrite');
        ok(/already exists/.test(h.els['file-status'].textContent), 'E2: 409 explained');
    }
    // ---- E3: several blocks -> several suggestions, each own file
    {
        const h = harness({ routes: { '/ai2/load_file': { status: 404, json: {} } } });
        const parsed = h.reply('Two files:\n' + F + 'perl lib/One.pm\n1;\n' + F + '\n\n' + F + 'html root/two.tt\n<p/>\n' + F);
        await settle();
        const l = h.api.list();
        ok(l.length === 2 && l[0].path === 'lib/One.pm' && l[1].path === 'root/two.tt', 'E3: two blocks -> two pending suggestions with their own paths');
        ok(h.editor.sets === undefined, 'E3: the open file was not overwritten');
        h.api.approve(); await settle();
        ok(h.api.list().length === 1 && h.api.list()[0].path === 'root/two.tt', 'E3: approving one leaves the other pending');
        h.api.reject(); await settle();
        ok(h.api.list().length === 0, 'E3: reject drops only the selected one');
        ok(h.calls.filter(x => /create_file|save_file/.test(x.url)).length === 1, 'E3: only the approved block was written');
    }
    {   // unlabelled multiple blocks -> ask, nothing queued
        const h = harness();
        h.reply(F + 'perl\npackage A;\n' + F + '\n' + F + 'perl\npackage B;\n' + F);
        await settle();
        ok(h.api.list().length === 0, 'E3: unlabelled multi-block reply queues nothing');
        ok(h.els['ai-diff-pane'].style.display === 'none', 'E3: pane stays hidden');
        ok(/which file/i.test(h.els['chat-messages'].children.map(c => c.innerHTML).join(' ')), 'E3: the user is asked which file');
        ok(h.status.some(s => /file unclear/.test(s[0]) && s[1]), 'E3: status flags the unclear file');
    }
    {   // single unlabelled block still works on the open file
        const h = harness();
        h.reply('Here:\n' + F + 'html\n<p>x</p>\n' + F);
        await settle();
        ok(h.api.list().length === 1 && h.api.list()[0].path === OPEN, 'E3: one unlabelled block -> open file');
    }
    {   // not in implement phase -> held, nothing queued
        const h = harness();
        h.reply(F + 'html\n<p>x</p>\n' + F, { allowSuggest: false });
        ok(h.api.list().length === 0 && /held/.test(h.status[0][0]), 'plan/analyze replies are still held');
    }
    {   // module missing -> safe fallback
        const h = harness({ blocks: false });
        h.reply(F + 'perl\na\n' + F + '\n' + F + 'perl\nb\n' + F);
        ok(h.api.list().length === 0, 'fallback without code-blocks.js: several blocks are not applied');
        const h2 = harness({ blocks: false });
        h2.reply(F + 'html\nx\n' + F);
        ok(h2.api.list().length === 1, 'fallback without code-blocks.js: sole block still reaches the open file');
    }
    // ---- E8: rail opens + scroll
    {
        const h = harness();
        ok(h.els['editor-right-rail'].style.display === 'none', 'E8: rail starts hidden');
        h.reply(F + 'html\n<p>x</p>\n' + F);
        ok(h.els['editor-right-rail'].style.display === 'flex' && h.sandbox._opened === 1, 'E8: rail opened via AI2RightSidebar.openDiff');
        ok(h.els['ai-diff-pane'].style.display === 'block', 'E8: suggestion pane visible');
        ok(h.els['ai-diff-pane'].scrolled >= 1, 'E8: pane scrolled into view');
    }
    {
        const h = harness({ rail: false });
        h.reply(F + 'html\n<p>x</p>\n' + F);
        ok(h.els['editor-right-rail'].style.display === 'flex' && h.els['editor-right-rail'].getAttribute('data-right-closed') === null, 'E8: rail opened by fallback when the toggle module is absent');
    }

    // ---- E7: TLS off -> warning + second Approve + ack flag
    {
        const h = harness({ routes: { '/ai2/save_file': { status: 200, json: { success: 1 } } } });
        h.reply(F + 'perl root/x/t.pl\nmy $ua = LWP::UserAgent->new(ssl_opts => { verify_hostname => 0 });\n' + F);
        await settle();
        ok(/TLS verification is turned off: verify_hostname is turned off/.test(h.els['ai-diff-warn'].textContent) && h.els['ai-diff-warn'].style.display === 'block', 'E7: pane shows the TLS warning');
    }
    {
        const h = harness({ routes: { '/ai2/load_file': { status: 404, json: {} }, '/ai2/create_file': { status: 200, json: { success: 1 } } } });
        h.reply(F + 'bash scripts/fetch.sh\ncurl -k https://nextcloud.example/api -u admin:x\n' + F);
        await settle();
        const s0 = h.api.list()[0];
        ok(s0.guard.tls.length === 1, 'E7: client scan finds curl -k');
        h.api.approve(); await settle();
        ok(!h.calls.some(c => /create_file|save_file/.test(c.url)), 'E7: FIRST Approve sends nothing');
        ok(h.api.list()[0].armed === true && /Click "Approve anyway"/.test(h.els['file-status'].textContent), 'E7: first Approve arms and warns');
        ok(h.els['ai-approve-btn'].textContent === 'Approve anyway', 'E7: button says Approve anyway');
        h.api.approve(); await settle();
        const c = h.calls.find(x => x.url === '/ai2/create_file');
        ok(c && c.body.ack_insecure_tls === 1, 'E7: SECOND Approve sends ack_insecure_tls');
        ok(h.api.list().length === 0, 'E7: saved and cleared after the confirmed save');
    }
    {   // ordinary save never carries the flags
        const h = harness({ routes: { '/ai2/save_file': { status: 200, json: { success: 1 } } } });
        h.reply(F + 'html\n<p>fine</p>\n' + F); await settle();
        h.api.approve(); await settle();
        const c = h.calls.find(x => x.url === '/ai2/save_file');
        ok(c && c.body.ack_insecure_tls === 0 && c.body.confirm_shrink === 0, 'E7: a clean save sends both flags as 0');
    }
    {   // server says insecure_tls even though the client scan missed it -> arm, then second click sends the ack
        let n = 0;
        const h = harness({ routes: { '/ai2/save_file': function (b) { n++; return b.ack_insecure_tls ? { status: 200, json: { success: 1 } }
            : { status: 409, json: { success: 0, error: 'Confirmation required', code: 'insecure_tls', problems: ['verify=False'], detail: 'This change turns TLS verification off: verify=False.' } }; } } });
        h.reply(F + 'html\n<p>looks fine</p>\n' + F); await settle();
        h.api.approve(); await settle();
        ok(h.api.list().length === 1 && h.api.list()[0].armed === true, 'E7: server 409 insecure_tls keeps the suggestion and arms it');
        ok(/turns TLS verification off/.test(h.els['file-status'].textContent), 'E7: server detail is shown');
        h.api.approve(); await settle();
        ok(n === 2 && h.api.list().length === 0, 'E7: second Approve sends the ack and saves');
    }
    // ---- E4: elision blocks, shrink arms, cut-off reply held
    {
        const h = harness({ routes: { '/ai2/load_file': { status: 200, json: { content: Array.from({ length: 30 }, (_, i) => 'l' + i).join('\n') + '\n' } } } });
        h.reply(F + 'perl lib/Big.pm\npackage Big;\n# ... rest of file unchanged\n1;\n' + F); await settle();
        ok(h.api.list()[0].guard.elision.length === 1, 'E4: elision marker detected');
        ok(h.els['ai-approve-btn'].disabled === true, 'E4: Approve is disabled for an elided block');
        h.api.approve(); await settle();
        ok(!h.calls.some(c => /save_file|create_file/.test(c.url)), 'E4: nothing is sent for an elided block');
        ok(/leaves part of the file out/.test(h.els['file-status'].textContent), 'E4: user told why');
    }
    {
        const old = Array.from({ length: 30 }, (_, i) => 'l' + i).join('\n') + '\n';
        const h = harness({ routes: { '/ai2/load_file': { status: 200, json: { content: old } }, '/ai2/save_file': { status: 200, json: { success: 1 } } } });
        h.reply(F + 'perl lib/Big.pm\nl0\nl1\nl2\n' + F); await settle();
        ok(h.api.list()[0].guard.shrink.length >= 1, 'E4: shrink detected (30 -> 3 lines)');
        h.api.approve(); await settle();
        ok(!h.calls.some(c => c.url === '/ai2/save_file'), 'E4: first Approve of a shrink sends nothing');
        h.api.approve(); await settle();
        const c = h.calls.find(x => x.url === '/ai2/save_file');
        ok(c && c.body.confirm_shrink === 1, 'E4: second Approve sends confirm_shrink');
    }
    {
        const h = harness();
        const r = h.reply('Here:\n' + F + 'html\n<p>half a fi', { cut: true });
        ok(r && r.held && h.api.list().length === 0, 'E4: a reply that hit the length limit is held (nothing offered)');
        ok(h.status.some(s => /length limit/.test(s[0]) && s[1]), 'E4: status says the reply was cut off');
        ok(/stopped at the model/.test(h.els['chat-messages'].children.map(c => c.innerHTML).join(' ')), 'E4: chat explains');
        const h2 = harness();
        h2.reply('No code here, just text.', { cut: true });
        ok(h2.status.every(s => !/length limit/.test(s[0])), 'E4: a cut reply with no code is not treated as held');
    }
    console.log('1..' + n);
    if (failures) { console.log(failures + ' FAILED'); process.exit(1); }
    console.log('all passed');
})().catch(e => { console.log('CRASH', e && e.stack || e); process.exit(2); });
