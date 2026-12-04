/**
 * t/ai2_editor_clarify_prompt.test.js (todo #2924: E5, E6)
 *  E5 long/structured asks skip the Clarify gate; the expected-behaviour question is for short asks only.
 *  E6 the clarify follow-up sends the user's text verbatim; the check line uses the live port/branch (never :4006).
 * Run: node Comserv/t/ai2_editor_clarify_prompt.test.js
 */
'use strict';
const fs = require('fs'), path = require('path'), vm = require('vm');
const CHAT = path.join(__dirname, '..', 'root', 'static', 'js', 'ai2editor', 'chat.js');
let failures = 0, n = 0;
function ok(c, m) { n++; if (c) console.log('ok ' + n + ' - ' + m); else { failures++; console.log('not ok ' + n + ' - ' + m); } }

function el(id) {
    return { id, style: {}, dataset: {}, children: [], value: '', textContent: '', innerHTML: '', disabled: false,
        addEventListener() {}, appendChild(c) { this.children.push(c); return c; }, insertBefore(c) { return c; },
        setAttribute() {}, getAttribute() { return null; }, removeAttribute() {}, querySelector() { return null; },
        querySelectorAll() { return []; }, focus() {}, remove() {} };
}
function harness(o) {
    o = o || {};
    const els = {};
    ['ai-chat-send', 'ai-chat-input', 'chat-messages', 'file-status', 'branch-select'].forEach(i => els[i] = el(i));
    if (o.branch) els['branch-select'].value = o.branch;
    const doc = { readyState: 'loading', hidden: false, title: 't', referrer: '', body: el('b'), head: el('h'), documentElement: el('html'),
        getElementById: id => els[id] || null, createElement: t => el(t), querySelector: () => null, querySelectorAll: () => [],
        addEventListener() {}, removeEventListener() {} };
    const sb = { document: doc, fetch: () => Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve({}) }),
        console: { log() {}, error() {}, warn() {} }, setTimeout, clearTimeout, setInterval: () => 0, clearInterval() {}, Promise,
        URLSearchParams, encodeURIComponent, decodeURIComponent, localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
        location: { search: '?file=root/x/y.tt', pathname: '/ai2/editing_widget_popup', hostname: o.hostname || 'workstation.local', port: o.port === undefined ? '4017' : o.port, href: 'http://x/' },
        navigator: { userAgent: 'node' }, addEventListener() {}, removeEventListener() {}, open: () => null, ComservChat: {}, ComservConfig: {} };
    sb.window = sb; sb.globalThis = sb;
    const ctx = vm.createContext(sb);
    vm.runInContext(fs.readFileSync(CHAT, 'utf8'), ctx);
    return sb.AI2Chat._prompt;
}
const H = harness({ branch: 'nextcloud' });

// ---- E5
const spec = 'Build the Nextcloud admin dashboard. It must list every instance, show quota use, and the page fails closed when the API is missing. ' +
    'Details: the controller is Comserv::Controller::Nextcloud, the template is root/nextcloud/admin/dashboard.tt, use the existing Nextcloud model, ' +
    'do not add new tables, the stash key is nc_instances, and every action needs the admin role. Acceptance: load the page as admin, as developer and as guest ' +
    'and confirm the guest is refused. Also keep the style of the other admin pages and add a changelog entry when done.';
ok(spec.length >= 400, 'sample spec is 400+ characters (' + spec.length + ')');
ok(H.isLongOrStructuredAsk(spec), 'E5: 400+ characters counts as long');
ok(!H.looksVague(spec, ''), 'E5: a long spec is not vague');
ok(H.promptGaps(spec, '').length === 0, 'E5: a long spec has no gaps, even with the words "fails"/"missing"');
const list = 'Fix these:\n1. header missing\n2. footer wrong\n3. menu broken';
ok(H.isLongOrStructuredAsk(list) && !H.looksVague(list, ''), 'E5: a numbered list skips clarify');
const bullets = '- add the button\n- wire the click';
ok(H.isLongOrStructuredAsk(bullets), 'E5: two bullet items count as structured');
const pathAsk = 'Please update root/nextcloud/admin/dashboard.tt so the header is wider';
ok(H.isLongOrStructuredAsk(pathAsk) && !H.looksVague(pathAsk, ''), 'E5: a named source path skips clarify');
ok(!H.isLongOrStructuredAsk('fix it'), 'E5: "fix it" is still short');
ok(H.looksVague('fix it', ''), 'E5: a thin ask is still vague');
const shortBroken = 'the menu is broken and does not work';
ok(H.promptGaps(shortBroken, '').some(g => /should happen instead/.test(g)), 'E5: short asks still get the expected-behaviour question');
const mid = 'the page is broken and fails to load for some people when they open it from the menu on a slow connection';
ok(mid.length >= 100 && mid.length < 200 && H.promptGaps(mid, '').some(g => /should happen instead/.test(g)), 'E5: a 100-200 character ask still gets it');
const midLong = mid + ' and it keeps happening all day long on every browser that we have tried so far on this site and others';
ok(midLong.length >= 200 && midLong.length < 400 && !H.promptGaps(midLong, '').some(g => /should happen instead/.test(g)), 'E5: 200+ characters no longer gets it');
const logPaste = 'SQL_QUOTED_IDENTIFIER_CASE x '.repeat(30) + ' Address already in use';
ok(logPaste.length > 400 && H.promptGaps(logPaste, '').some(g => /server log paste/.test(g)), 'E5: a long server-log paste still asks what to do with it');
ok(H.looksVague(logPaste, ''), 'E5: log noise is still held');

// ---- E6
const out = H.synthesizePrompt(spec, 'Admin role only.', 'root/x/y.tt');
ok(out.indexOf(spec) === 0, 'E6: the original text is sent verbatim at the start');
ok(/### Clarifications from user\nAdmin role only\./.test(out), 'E6: answers are appended below');
ok(!/Refined engineering task|fabricated/i.test(out), 'E6: no rewrite wrapper');
ok(!/:4006/.test(out), 'E6: :4006 is not hard-coded');
ok(/Check changes on: workstation\.local:4017 \(branch nextcloud\)/.test(out), 'E6: check line uses the live port and branch');
const noAns = H.synthesizePrompt('do the thing', '', '');
ok(!/Clarifications/.test(noAns) && noAns.indexOf('do the thing') === 0, 'E6: no answers -> no empty section');
const H2 = harness({ port: '', branch: '' });
ok(!/Check changes on/.test(H2.synthesizePrompt('x', '', 'a.tt')), 'E6: no live info -> the check line is dropped');
const H3 = harness({ port: '4006', branch: 'aisystem' });
ok(/:4006 \(branch aisystem\)/.test(H3.synthesizePrompt('x', '', 'a.tt')), 'E6: :4006 appears only when this really is :4006');

console.log('1..' + n);
if (failures) { console.log(failures + ' FAILED'); process.exit(1); }
console.log('all passed');
