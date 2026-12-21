/**
 * t/ai2_editor_chat_wiring.test.js
 *
 * Regression test for the AI2 code-editor chat sidebar (todo #2739).
 *
 * Symptom it guards: the editor popup loaded, the user typed a prompt and clicked
 * Send, and NOTHING happened — no POST /ai2/chat reached the server. Cause class:
 * a wiring step (model list / resize / detach / file load) threw BEFORE
 * #ai-chat-send got its click handler, leaving a dead button with no message.
 *
 * Guarantees asserted here:
 *   1. A click handler is attached to #ai-chat-send as soon as the module wires up.
 *   2. It is STILL attached when ComservChat.modelSelect.init throws synchronously.
 *   3. Clicking Send with text in the box actually issues POST /ai2/chat.
 *   4. A failing wiring step is reported in the chat panel and/or status line.
 *
 * Run: node Comserv/t/ai2_editor_chat_wiring.test.js
 */

'use strict';

const fs = require('fs');
const path = require('path');
const vm = require('vm');

const CHAT_JS = process.env.CHAT_JS_FILE
    ? path.resolve(process.env.CHAT_JS_FILE)
    : path.join(__dirname, '..', 'root', 'static', 'js', 'ai2editor', 'chat.js');

let failures = 0;
function ok(cond, msg) {
    if (cond) {
        console.log('ok - ' + msg);
    } else {
        failures += 1;
        console.log('NOT OK - ' + msg);
    }
}

function makeElement(id) {
    const el = {
        id: id,
        tagName: 'DIV',
        style: {},
        dataset: {},
        _listeners: {},
        children: [],
        value: '',
        textContent: '',
        innerHTML: '',
        disabled: false,
        scrollTop: 0,
        scrollHeight: 0,
        offsetWidth: 300,
        options: [],
        selectedIndex: 0,
        addEventListener: function (type, fn) {
            (this._listeners[type] = this._listeners[type] || []).push(fn);
        },
        removeEventListener: function () {},
        appendChild: function (child) { this.children.push(child); return child; },
        insertBefore: function (child) { this.children.push(child); return child; },
        removeChild: function () {},
        remove: function () {},
        setAttribute: function () {},
        getAttribute: function () { return null; },
        querySelector: function () { return null; },
        querySelectorAll: function () { return []; },
        focus: function () {},
        fire: function (type, ev) {
            (this._listeners[type] || []).forEach(function (fn) { fn(ev || {}); });
        },
        hasListener: function (type) {
            return !!(this._listeners[type] && this._listeners[type].length);
        }
    };
    return el;
}

function buildHarness(opts) {
    opts = opts || {};
    const ids = [
        'ai-chat-send', 'ai-chat-input', 'chat-messages', 'ai-chat-sidebar', 'ai-chat-title',
        'ai-chat-resize', 'ai-chat-close', 'ai-chat-reopen', 'ai-chat-detach', 'ai-chat-clear',
        'ai-chat-todo', 'ai-editor-agent', 'ai-editor-phase', 'ai-editor-verify',
        'ai-approve-btn', 'ai-reject-btn', 'model-select', 'file-status', 'ai-editor-chat'
    ];
    const els = {};
    ids.forEach(function (id) { els[id] = makeElement(id); });

    const domReadyHandlers = [];

    const document = {
        readyState: 'loading',
        hidden: false,
        title: 'AI Code Editor',
        referrer: '',
        body: makeElement('body'),
        head: makeElement('head'),
        documentElement: makeElement('html'),
        getElementById: function (id) { return els[id] || null; },
        createElement: function (tag) { return makeElement('created-' + tag); },
        querySelector: function () { return null; },
        querySelectorAll: function () { return []; },
        addEventListener: function (type, fn) {
            if (type === 'DOMContentLoaded') domReadyHandlers.push(fn);
        },
        removeEventListener: function () {}
    };

    const fetchCalls = [];
    const fetch = function (url, init) {
        fetchCalls.push({ url: String(url), init: init || {} });
        return Promise.resolve({
            ok: true,
            status: 200,
            json: function () { return Promise.resolve({ success: 1, response: 'ok', model: 'test/model' }); }
        });
    };

    const sandbox = {
        document: document,
        fetch: fetch,
        console: console,
        setTimeout: setTimeout,
        clearTimeout: clearTimeout,
        setInterval: function () { return 0; },
        clearInterval: function () {},
        Promise: Promise,
        URLSearchParams: URLSearchParams,
        encodeURIComponent: encodeURIComponent,
        decodeURIComponent: decodeURIComponent,
        localStorage: {
            getItem: function () { return null; },
            setItem: function () {},
            removeItem: function () {}
        },
        location: { search: '?file=root/admin/planning/DailyPlan.tt', pathname: '/ai2/editing_widget_popup', href: 'http://x/ai2/editing_widget_popup' },
        navigator: { userAgent: 'node-test' },
        addEventListener: function () {},
        removeEventListener: function () {},
        open: function () { return null; },
        ComservChat: opts.comservChat || {},
        ComservConfig: {}
    };
    sandbox.window = sandbox;
    sandbox.globalThis = sandbox;

    const context = vm.createContext(sandbox);
    const src = fs.readFileSync(CHAT_JS, 'utf8');
    vm.runInContext(src, context, { filename: CHAT_JS });

    return {
        els: els,
        context: context,
        fetchCalls: fetchCalls,
        fireDomReady: function () { domReadyHandlers.forEach(function (fn) { fn({}); }); },
        panelText: function () {
            return (els['chat-messages'].children || []).map(function (c) {
                return (c.textContent || '') + (c.innerHTML || '');
            }).join('\n');
        }
    };
}

function testSendWiredWithWorkingModelSelect() {
    const h = buildHarness({
        comservChat: {
            modelSelect: {
                init: function () { return Promise.resolve(); },
                getSelectedValue: function () { return 'openrouter|cohere/north-mini-code:free'; }
            }
        }
    });
    h.fireDomReady();
    ok(h.els['ai-chat-send'].hasListener('click'), 'Send click handler attached (normal model list)');
}

function testSendWiredWhenModelSelectThrows() {
    const h = buildHarness({
        comservChat: {
            modelSelect: {
                init: function () { throw new Error('model catalog exploded'); },
                getSelectedValue: function () { return ''; }
            }
        }
    });
    let threw = false;
    try {
        h.fireDomReady();
    } catch (e) {
        threw = true;
    }
    ok(!threw, 'wiring survives a throwing model-select init (no uncaught error)');
    ok(h.els['ai-chat-send'].hasListener('click'),
        'Send click handler STILL attached when the model list blows up');
    ok(/model select/i.test(h.panelText()) || /model select/i.test(h.els['file-status'].textContent),
        'the model-select failure is reported visibly');
}

function testSendIssuesChatPost() {
    const h = buildHarness({
        comservChat: {
            modelSelect: {
                init: function () { return Promise.resolve(); },
                getSelectedValue: function () { return 'openrouter|cohere/north-mini-code:free'; }
            }
        }
    });
    h.fireDomReady();
    // Substantive brief (>=100 chars, no "fix/help/broken", names the file) so the
    // phase-AutoClarify gate does not hold the turn — see testThinAskHeldVisible().
    h.els['ai-chat-input'].value =
        'Review the DailyPlan template pipeline end to end and explain how the stash, the queries '
        + 'and the includes reach root/admin/planning/DailyPlan.tt in this application';
    h.els['ai-chat-send'].fire('click');
    return new Promise(function (resolve) {
        setTimeout(function () {
            const posted = h.fetchCalls.filter(function (c) {
                return c.url.indexOf('/ai2/chat') === 0 && (c.init.method || '').toUpperCase() === 'POST';
            });
            ok(posted.length === 1, 'clicking Send issues exactly one POST /ai2/chat (got ' + posted.length + ')');
            resolve();
        }, 250);
    });
}

// A thin ask is HELD for Clarify on purpose (no model spend). That is allowed —
// but it must be visible, because from the user's seat "Send did nothing".
function testThinAskHeldVisible() {
    const h = buildHarness({
        comservChat: {
            modelSelect: {
                init: function () { return Promise.resolve(); },
                getSelectedValue: function () { return ''; }
            }
        }
    });
    h.fireDomReady();
    h.els['ai-chat-input'].value = 'help';
    h.els['ai-chat-send'].fire('click');
    ok(/clarify/i.test(h.panelText()), 'a held (clarify) send is announced in the chat panel');
    ok(/nothing sent/i.test(h.els['file-status'].textContent),
        'the status line says nothing was sent yet when Clarify holds the turn');
}

function testVerifySendsImplement() {
    const h = buildHarness({
        comservChat: {
            modelSelect: {
                init: function () { return Promise.resolve(); },
                getSelectedValue: function () { return ''; }
            }
        }
    });
    h.fireDomReady();
    h.els['ai-editor-verify'].fire('click');
    return new Promise(function (resolve) {
        setTimeout(function () {
            const posted = h.fetchCalls.filter(function (c) {
                return c.url.indexOf('/ai2/chat') === 0 && (c.init.method || '').toUpperCase() === 'POST';
            });
            ok(posted.length === 1, 'clicking Verify issues exactly one POST /ai2/chat (got ' + posted.length + ')');
            const body = posted.length ? JSON.parse(posted[0].init.body) : {};
            ok(body.phase === 'implement', 'Verify sends phase=implement (got ' + body.phase + ')');
            ok(/Implement now/.test(body.prompt || ''), 'Verify prompt tells the model to implement now');
            ok(!/Send again/.test(h.panelText()), 'Verify does not tell the user to send again');
            resolve();
        }, 250);
    });
}

function testChatSelectLoadsChosenConversation() {
    const h = buildHarness();
    h.fireDomReady();
    const sel = h.els['ai-editor-chat'];
    ok(sel && sel.hasListener('change'), 'chat select is wired');
    sel.value = '591';
    sel.fire('change');
    return new Promise(function (resolve) {
        setTimeout(function () {
            const hit = h.fetchCalls.some(function (c) {
                return String(c.url).indexOf('/api/chat/messages/591') !== -1;
            });
            ok(hit, 'choosing a chat loads that conversation, not the latest session chat');
            resolve();
        }, 30);
    });
}

function testImplementNarrationIsUnusable() {
    const h = buildHarness();
    const p = h.context.AI2Chat && h.context.AI2Chat._prompt;
    ok(!!(p && p.implementReplyIsUnusable), 'implement reply check is exported');
    if (!p || !p.implementReplyIsUnusable) return;
    ok(p.implementReplyIsUnusable('[FILE: lib/Comserv/Util/AI/ModelChains.pm] - Insert the block\n```\n[FILE: lib/Comserv/Util/AI/ModelChains.pm:440-445]\n```'),
        'a [FILE:] citation with no SEARCH hunk is not an edit');
    ok(!p.implementReplyIsUnusable('```perl lib/Comserv/Util/AI/ModelChains.pm\n<<<<<<< SEARCH\nold\n=======\nnew\n>>>>>>> REPLACE\n```'),
        'a fenced SEARCH hunk is an edit');
    ok(!p.implementReplyIsUnusable('ok'), 'a two-letter reply is left to the other junk checks');
}

function testLaunchPageDoesNotReplaceNamedWork() {
    const h = buildHarness();
    const p = h.context.AI2Chat && h.context.AI2Chat._prompt;
    ok(!!(p && p.workPathsForPrompt), 'work path check is exported');
    if (!p || !p.workPathsForPrompt) return;
    const prior = 'Implement lib/Comserv/Util/AI/ModelChains.pm and lib/Comserv/Util/AI/ModelTrial.pm';
    const got = p.workPathsForPrompt(
        'reject all 4 you are editing the wrong files.\\n\\nThis turn edits only root/admin/git/index.tt. Do not edit any other file in this reply: lib/Comserv/Controller/Git.pm',
        'root/admin/git/index.tt',
        prior
    );
    ok(got[0] === 'lib/Comserv/Util/AI/ModelChains.pm', 'a continue/reject on the launch page follows the earlier named file');
    ok(got.indexOf('root/admin/git/index.tt') === -1, 'the launch page is not the work');
    ok(got.indexOf('lib/Comserv/Controller/Git.pm') === -1, 'a do-not-edit path is not the work');
}

function testPlanStaysInHistory() {
    const h = buildHarness();
    const p = h.context.AI2Chat && h.context.AI2Chat._prompt;
    ok(!!(p && p.historyWithPlan), 'plan history helper is exported');
    if (!p || !p.historyWithPlan) return;
    const plan = '## Plan\\nOne model per day, in lib/Comserv/Util/AI/ModelChains.pm.';
    const recent = [
        { role: 'user', content: 'please continue' },
        { role: 'assistant', content: 'x'.repeat(5000) }
    ];
    const got = p.historyWithPlan(plan, recent);
    ok(got[0].role === 'assistant' && got[0].content.indexOf('## Plan') === 0, 'the plan is the first history message');
    ok(got[got.length - 1].content.length < 1300, 'a later long reply is shortened');
    ok(got[got.length - 1].content.indexOf('## Plan') === -1, 'the shortened reply is not the plan');
}

function testFailedIndexTurnsAreDropped() {
    const h = buildHarness();
    const p = h.context.AI2Chat && h.context.AI2Chat._prompt;
    ok(!!(p && p.turnsWithoutFailedEdits), 'failed-turn filter is exported');
    if (!p || !p.turnsWithoutFailedEdits) return;
    const got = p.turnsWithoutFailedEdits([
        { role: 'user', content: 'Please continue This turn edits only root/admin/git/index.tt.' },
        { role: 'assistant', content: 'root/admin/git/index.tt\n<<<<<<< SEARCH\nold\n=======' },
        { role: 'user', content: 'Implement the plan.' }
    ], 'root/admin/git/index.tt');
    ok(got.length === 1 && got[0].content === 'Implement the plan.', 'failed index.tt turns are not sent again');
}

async function main() {
    testSendWiredWithWorkingModelSelect();
    testSendWiredWhenModelSelectThrows();
    await testSendIssuesChatPost();
    await testVerifySendsImplement();
    await testChatSelectLoadsChosenConversation();
    testThinAskHeldVisible();
    testImplementNarrationIsUnusable();
    testLaunchPageDoesNotReplaceNamedWork();
    testPlanStaysInHistory();
    testFailedIndexTurnsAreDropped();
    console.log(failures === 0 ? '\nAll AI2 editor chat wiring checks passed' : '\n' + failures + ' check(s) FAILED');
    process.exit(failures === 0 ? 0 : 1);
}

main();
