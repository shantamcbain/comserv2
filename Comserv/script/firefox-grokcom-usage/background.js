/* Persist current grok.com Usage % and record each change. No cookies.
 * 1.4.9: reopen the usage tab after Firefox starts, and say when grok.com
 * needs a login instead of going silent. */
var lastKey = null;
var lastNativeAt = 0;
// Oct 14 2026: post to the aisystem app first (:4006), then other local ports,
// then the native host as last fallback. Never :3001.
var APP_PORTS = [4006, 4003, 4001];
var USAGE_URL = 'https://grok.com/?_s=usage';
var LOGIN_TITLE = 'grok.com usage: please log in to grok.com';
var USAGE_TITLE = 'grok.com usage';

function postOne(port, payload) {
    return fetch('http://127.0.0.1:' + port + '/ai/usage_auto', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Comserv-Grokcom': '1' },
        body: JSON.stringify(payload)
    }).then(function (r) {
        if (!r.ok) throw new Error('http ' + r.status);
        return r.json();
    }).then(function (j) {
        // The running :4006 handler (no -r) drops an unknown status and the
        // native host then answers no_percent. That is not a saved login
        // state - try the next port, then the native host directly.
        if (payload && payload.status === 'needs_login' && j && j.error === 'no_percent') {
            throw new Error('status stripped');
        }
        if (!j || (j.ok === false && j.error !== 'no_percent')) throw new Error('rejected');
        return { port: port, reply: j };
    });
}

function postToApp(payload) {
    var i = 0;
    function next() {
        if (i >= APP_PORTS.length) {
            return browser.runtime.sendNativeMessage('comserv_grokcom_usage', payload)
                .then(function (j) { return { port: 'native', reply: j }; });
        }
        var port = APP_PORTS[i++];
        return postOne(port, payload).catch(next);
    }
    return next().then(function (res) {
        return browser.storage.local.set({ lastPost: { port: res.port, reply: res.reply, at: new Date().toISOString() } });
    });
}

function payloadKey(p) {
    return String(p && p.build) + ':' + String(p && p.chat) + ':' + String(p && p.bot);
}

function hasUsageNumber(p) {
    return ['build', 'chat', 'bot'].some(function (k) {
        return p && typeof p[k] === 'number' && p[k] >= 0 && p[k] <= 100;
    });
}

// State changes only (not every heartbeat). storage.local is the add-on's log;
// the app log is written by /ai/usage_auto.
function note(event, detail) {
    return browser.storage.local.get({ stateLog: [] }).then(function (st) {
        var log = Array.isArray(st.stateLog) ? st.stateLog : [];
        log.push({ event: event, detail: detail || '', at: Date.now() });
        if (log.length > 80) log = log.slice(-80);
        return browser.storage.local.set({ stateLog: log });
    }).catch(function () {
        // No other sink in the extension. The app log covers posts that landed.
    });
}

function clearLoginBadge() {
    browser.browserAction.setBadgeText({ text: '' }).catch(function () {});
    browser.browserAction.setTitle({ title: USAGE_TITLE }).catch(function () {});
    browser.storage.local.get({ needsLogin: null }).then(function (st) {
        if (!st.needsLogin) return;
        return browser.storage.local.remove('needsLogin').then(function () {
            return note('usage_ok', 'LOGIN badge cleared after a usage post');
        });
    }).catch(function () {});
}

function record(payload, reason) {
    if (!payload) return Promise.resolve();
    // A heartbeat repeats the last good numbers and must not clear LOGIN:
    // those numbers are exactly what we kept while grok.com is logged out.
    if (reason === 'page' && hasUsageNumber(payload)) clearLoginBadge();
    var key = payloadKey(payload);
    var changed = key !== lastKey;
    var now = Date.now();
    var heartbeat = (now - lastNativeAt) > 5 * 60 * 1000;
    if (!changed && !heartbeat && lastKey !== null) {
        return browser.storage.local.set({ current: payload }).then(function () {});
    }
    lastKey = key;
    lastNativeAt = now;
    payload.reason = reason || (changed ? 'change' : 'heartbeat');
    return browser.storage.local.get({ history: [] }).then(function (st) {
        var history = Array.isArray(st.history) ? st.history : [];
        if (changed) {
            history.push({
                build: payload.build,
                chat: payload.chat,
                bot: payload.bot,
                at: payload.at,
                href: payload.href
            });
            if (history.length > 200) history = history.slice(-200);
        }
        return browser.storage.local.set({ current: payload, history: history, lastKey: key });
    }).then(function () {
        return postToApp(payload);
    }).catch(function () {
        lastNativeAt = 0;
    });
}

var lastLoginPost = 0;
function showLoginNeeded(msg) {
    var at = (msg && typeof msg.at === 'number') ? Math.floor(msg.at) : Math.floor(Date.now() / 1000);
    var why = (msg && msg.why) || '';
    browser.browserAction.setBadgeText({ text: 'LOGIN' }).catch(function () {});
    browser.browserAction.setBadgeBackgroundColor({ color: '#c0392b' }).catch(function () {});
    browser.browserAction.setTitle({ title: LOGIN_TITLE }).catch(function () {});
    browser.storage.local.get({ needsLogin: null }).then(function (st) {
        var prev = st.needsLogin;
        return browser.storage.local.set({ needsLogin: { at: at, why: why, href: (msg && msg.href) || '' } }).then(function () {
            if (!prev || prev.why !== why) return note('needs_login', why || 'login');
        });
    }).catch(function () {});
    var now = Date.now();
    if (now - lastLoginPost < 60000) return;
    lastLoginPost = now;
    postToApp({ status: 'needs_login', at: at }).then(function () {
        return note('needs_login_posted', String(at));
    }).catch(function (e) {
        lastLoginPost = 0;
        return note('needs_login_post_failed', String(e && e.message || e));
    });
}

browser.storage.local.get({ lastKey: null, current: null }).then(function (st) {
    lastKey = st.lastKey || (st.current ? payloadKey(st.current) : null);
});

// Oct 31 2026 (v1.4.7, Shanta): Firefox throttles background tabs, so a grok.com usage tab
// left in the background kept showing old numbers. Remember which tabs reported the usage
// panel and reload them every RELOAD_MS so the meter stays fresh. A tab is skipped while it
// is the active tab of the focused window (you are looking at it, so it is fresh anyway).
var RELOAD_MS = 5 * 60 * 1000;
var usageTabs = {};   // tabId -> { href, at }

browser.runtime.onMessage.addListener(function (msg, sender) {
    if (!msg) return;
    if (msg.type === 'needs_login') {
        showLoginNeeded(msg);
        return;
    }
    if (msg.type !== 'grokcom_usage' || !msg.payload) return;
    if (sender && sender.tab && sender.tab.id != null) {
        usageTabs[sender.tab.id] = { href: msg.payload.href || sender.tab.url || '', at: Date.now() };
    }
    record(msg.payload, 'page');
});

browser.tabs.onRemoved.addListener(function (tabId) { delete usageTabs[tabId]; });

function reloadUsageTabs() {
    Object.keys(usageTabs).forEach(function (k) {
        var id = Number(k), info = usageTabs[k];
        browser.tabs.get(id).then(function (tab) {
            if (!tab || !/^https:\/\/([a-z0-9-]+\.)?grok\.com\//.test(tab.url || '')) { delete usageTabs[k]; return; }
            // Only a tab that is still on the page that showed the usage numbers.
            if (info.href && tab.url !== info.href) return;
            if (tab.active) {
                return browser.windows.get(tab.windowId).then(function (w) {
                    if (!w.focused) return browser.tabs.reload(id);
                });
            }
            return browser.tabs.reload(id);
        }).then(function () {
            return browser.storage.local.set({ lastReload: { tab: id, at: new Date().toISOString() } });
        }).catch(function () { delete usageTabs[k]; });
    });
}
window.setInterval(reloadUsageTabs, RELOAD_MS);

window.setInterval(function () {
    browser.storage.local.get({ current: null }).then(function (st) {
        if (st.current) record(st.current, 'heartbeat');
    });
}, 5 * 60 * 1000);

// 1.4.9: Firefox restart discards every tab and the in-memory usageTabs map,
// so the RELOAD_MS timer above has nothing to refresh and the meter stays
// silent. This script already runs on startup, so the load-time call is the
// only one. A separate onStartup listener would run it twice.
var ensureInflight = null;
var usageTabChecked = false;

function isUsageTabUrl(url) {
    return typeof url === 'string'
        && /^https:\/\/([a-z0-9-]+\.)?grok\.com\//.test(url)
        && url.indexOf('_s=usage') >= 0;
}

function queryUsageTabs() {
    return browser.tabs.query({ url: ['https://grok.com/*', 'https://*.grok.com/*'] }).then(function (tabs) {
        return (tabs || []).filter(function (t) { return isUsageTabUrl(t.url); });
    });
}

function reloadDiscardedUsageTabs(tabs, why) {
    var jobs = [];
    (tabs || []).forEach(function (t) {
        if (!(t.discarded || t.status === 'unloaded')) return;
        jobs.push(browser.tabs.reload(t.id).then(function () {
            return note('usage_tab_reloaded', why + ' discarded tab ' + t.id);
        }));
    });
    return Promise.all(jobs);
}

function ensureUsageTab(why) {
    if (usageTabChecked) return Promise.resolve();
    if (ensureInflight) return ensureInflight;
    usageTabChecked = true;
    ensureInflight = queryUsageTabs().then(function (hits) {
        if (hits.length) return reloadDiscardedUsageTabs(hits, why);
        // Session restore may still be putting the usage tab back. Wait, then
        // open one only if it is still missing. Close nothing.
        return new Promise(function (resolve) {
            window.setTimeout(resolve, 10000);
        }).then(function () {
            return queryUsageTabs().then(function (later) {
                if (later.length) return reloadDiscardedUsageTabs(later, why);
                return browser.tabs.create({ url: USAGE_URL, active: false }).then(function (tab) {
                    return note('usage_tab_opened', why + ' tab ' + (tab && tab.id != null ? tab.id : ''));
                });
            });
        });
    }).catch(function (e) {
        return note('usage_tab_check_failed', why + ' ' + (e && e.message || e));
    }).then(function () {
        ensureInflight = null;
    });
    return ensureInflight;
}

ensureUsageTab('load');
