/**
 * t/ai_chat_model_select_coding.test.js (todo #2924, E9)
 * The editor/code model list keeps the pinned default and coding-chain models.
 * Run: node Comserv/t/ai_chat_model_select_coding.test.js
 */
'use strict';
const fs = require('fs'), path = require('path'), vm = require('vm');
let failures = 0, n = 0;
function ok(c, m) { n++; if (c) console.log('ok ' + n + ' - ' + m); else { failures++; console.log('not ok ' + n + ' - ' + m); } }
const sb = { console, setTimeout, clearTimeout, Promise, localStorage: { getItem: () => null, setItem() {} },
    document: { getElementById: () => null, createElement: () => ({ style: {}, appendChild() {} }), addEventListener() {} },
    fetch: () => Promise.reject(new Error('no net')), ComservConfig: {} };
sb.window = sb; sb.ComservChat = {};
vm.createContext(sb);
vm.runInContext(fs.readFileSync(path.join(__dirname, '..', 'root', 'static', 'js', 'ai-chat', 'model-select.js'), 'utf8'), sb);
const ms = sb.ComservChat.modelSelect;
const NEMO = 'openrouter|nvidia/nemotron-3.5-lightning:free';
const m = (value, x) => Object.assign({ value, label: value, provider: value.split('|')[0], free: /:free$/.test(value) }, x || {});
const catalog = [m(NEMO), m('openrouter|acme/plain-chat:free'), m('openrouter|acme/special:free', { coding_chain: true }),
    m('ollama|qwen2.5-coder:14b', { local: true }), m('ollama|llama3:8b', { local: true }), m('supergrok|grok-4.7')];
const vals = l => l.map(x => x.value);

ok(ms._isCodingModel(m(NEMO)), 'nemotron is a coding model by the regex fallback');
ok(ms._isCodingModel(m('x|acme/special:free', { coding_chain: true })), 'server coding_chain flag makes a model coding');
ok(!ms._isCodingModel(m('openrouter|acme/plain-chat:free')), 'plain chat model is not coding');
for (const ctx of ['editor', 'code', 'git']) {
    const l = vals(ms._applyShortlist(catalog, ctx));
    ok(l.includes(NEMO), ctx + ': pinned default nemotron-3.5-lightning:free is kept');
    ok(l.includes('openrouter|acme/special:free'), ctx + ': coding-chain model is kept');
    ok(l.includes('ollama|qwen2.5-coder:14b') && l.includes('supergrok|grok-4.7'), ctx + ': coder and supergrok kept');
    ok(!l.includes('openrouter|acme/plain-chat:free') && !l.includes('ollama|llama3:8b'), ctx + ': non-coding models hidden');
}
ok(vals(ms._applyShortlist(catalog, 'chat')).length === catalog.length, 'chat context is not coding-filtered');
// pinned default is kept even when no name matches (e.g. renamed) and even past the cap
const only = [m('openrouter|acme/a:free'), m(NEMO.replace('nemotron-3.5-lightning', 'renamed-model'))];
ok(vals(ms._applyShortlist([m(NEMO)].concat(only), 'editor')).includes(NEMO), 'pinned default kept when other rows are non-coding');
const many = []; for (let i = 0; i < 60; i++) many.push(m('openrouter|vendor/code-' + i + ':free'));
many.push(m(NEMO));
ok(vals(ms._applyShortlist(many, 'editor')).includes(NEMO), 'pinned default is not cut by the 40-model cap');
console.log('1..' + n);
if (failures) { console.log(failures + ' FAILED'); process.exit(1); }
console.log('all passed');
