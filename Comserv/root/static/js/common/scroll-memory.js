/*
 * scroll-memory.js
 * Keep the reader where they were when the page comes back.
 *
 * WHY: the git dashboard, the planning pages and the AI editor re-render by
 * reloading the whole page (a POST-redirect-GET after a commit/merge, or
 * location.reload()). Every one of those threw the reader back to the top of a
 * long diff, file list or console, so the same spot had to be found again after
 * each action - several times in a row while a commit was being fixed.
 *
 * WHAT IS REMEMBERED: the window scroll position AND the scrollTop of any element
 * that actually scrolls (a <pre> console, a diff pane, a max-height list). This
 * app scrolls in both places: a window-only version left the panes broken.
 *
 * WHEN IT RESTORES: only when the memory is fresh (STALE_MS). An older memory
 * means the reader came back to the page deliberately, and those visits start at
 * the top - restoring then fights the reader instead of helping.
 *
 * Saving happens on scroll (throttled), not on unload: a POST-redirect-GET never
 * fires a usable unload handler on the page being navigated away from.
 */
(function () {
    'use strict';

    var KEY = 'scrollmem:';
    var STALE_MS = 60000;
    var SAVE_AFTER_MS = 200;

    var url = window.location.pathname + window.location.search;
    var store = { at: 0, win: 0, els: {} };
    var timer = null;

    // A stable name for an element across two renders of the same page: its id if
    // it has one, else its tag, classes and position among look-alikes.
    function signature(el) {
        var cls = (el.className && typeof el.className === 'string')
            ? el.className.trim().split(/\s+/).join('.') : '';
        return el.tagName.toLowerCase() + (cls ? '.' + cls : '');
    }

    function keyOf(el) {
        if (!el || el.nodeType !== 1) { return ''; }
        if (el.id) { return '#' + el.id; }
        var k = el.getAttribute && el.getAttribute('data-scroll-key');
        if (k) { return 'k:' + k; }
        var sig = signature(el);
        var n = 0, sib = el.previousElementSibling;
        while (sib) {
            if (signature(sib) === sig) { n++; }
            sib = sib.previousElementSibling;
        }
        return sig + ':' + n;
    }

    function findEl(name) {
        if (name.charAt(0) === '#') { return document.getElementById(name.slice(1)); }
        if (name.slice(0, 2) === 'k:') {
            // Compare the attribute instead of building a selector: a key holding
            // a quote or a bracket would break '[data-scroll-key="..."]'.
            var want = name.slice(2);
            var keyed = document.querySelectorAll('[data-scroll-key]');
            for (var i = 0; i < keyed.length; i++) {
                if (keyed[i].getAttribute('data-scroll-key') === want) { return keyed[i]; }
            }
            return null;
        }
        var m = /^([a-z0-9]+)((?:\.[\w-]+)*):(\d+)$/.exec(name);
        if (!m) { return null; }
        var sel = m[1] + m[2].split('.').filter(Boolean).map(function (c) { return '.' + c; }).join('');
        var list = document.querySelectorAll(sel);
        return list[parseInt(m[3], 10)] || null;
    }

    function flush() {
        timer = null;
        store.win = window.scrollY || window.pageYOffset || 0;
        store.at = Date.now();
        var live = {}, name;
        for (name in store.els) {
            if (!Object.prototype.hasOwnProperty.call(store.els, name)) { continue; }
            if (findEl(name)) { live[name] = store.els[name]; }
        }
        store.els = live;
        try {
            sessionStorage.setItem(KEY + url, JSON.stringify(store));
        } catch (e) {
            /* sessionStorage can be blocked (private mode); the page still works */
        }
    }

    // capture: true - scroll events do not bubble, so a listener on window only
    // ever sees the window. This sees every scrollable descendant too.
    window.addEventListener('scroll', function (event) {
        var t = event.target;
        if (t && t !== document && t !== window && t.nodeType === 1 && t.scrollTop > 0) {
            var name = keyOf(t);
            if (name) { store.els[name] = t.scrollTop; }
        }
        if (timer) { return; }
        timer = window.setTimeout(flush, SAVE_AFTER_MS);
    }, { capture: true, passive: true });

    var saved = null;
    try {
        var raw = sessionStorage.getItem(KEY + url);
        if (raw) { saved = JSON.parse(raw); }
    } catch (e) {
        saved = null;
    }
    if (!saved || !saved.at || (Date.now() - saved.at) > STALE_MS) { return; }
    if (!saved.win && !(saved.els && Object.keys(saved.els).length)) { return; }

    // A restore that lands 250ms after the page is usable must not drag the reader
    // back once they have started scrolling on their own. Wheel/touch/key are
    // user intent; window.scrollTo is not, so it never sets this flag.
    var userMoved = false;
    function noteUserMove() { userMoved = true; }
    window.addEventListener('wheel', noteUserMove, { passive: true });
    window.addEventListener('touchstart', noteUserMove, { passive: true });
    window.addEventListener('keydown', noteUserMove);

    function apply() {
        if (userMoved) { return; }
        var target = saved.win || 0;
        if (target) { window.scrollTo(0, target); }
        var names = Object.keys(saved.els || {});
        for (var i = 0; i < names.length; i++) {
            var el = findEl(names[i]);
            if (el) { el.scrollTop = saved.els[names[i]]; }
        }
    }

    // Twice: deferred scripts and images can grow the content (which makes the
    // browser clamp the scroll), and an autofocus can drag the viewport back to
    // the top after DOMContentLoaded.
    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', apply);
    } else {
        apply();
    }
    window.setTimeout(apply, 250);
    window.addEventListener('load', apply);
})();
