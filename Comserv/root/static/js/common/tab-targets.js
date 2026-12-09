/**
 * CSC tab targets — todo 2993 "Reuse open tabs with named link targets".
 *
 * Problem: internal links written as target="_blank" open a NEW tab on every
 * click, so the same app page (a todo, My day, Git) piles up in many tabs.
 * Fix: for INTERNAL links only, swap target="_blank" for a per-area name such
 * as target="csc-todo". Browsers reuse a browsing context that already has that
 * name (when it is in the same browsing context group), so the second click
 * goes to the tab that is already open.
 *
 * OFF by default. Turn on per browser with ?csc_tab_targets=1 (saved in
 * localStorage); turn off with ?csc_tab_targets=0. While off, this file does
 * nothing and does not touch the page.
 *
 * Rules:
 *  - Only links/forms whose target is "_blank" are changed. Links with no
 *    target (same-tab navigation) are left alone.
 *  - External links keep "_blank" (and their rel=noopener/noreferrer).
 *  - data-csc-tab="off" on a link opts it out; data-csc-tab="csc-xyz" forces a name.
 *  - rel="noopener"/"noreferrer" is removed from INTERNAL links we rename,
 *    because with noopener a named target behaves like _blank and is not reused
 *    (MDN rel=noopener; WHATWG html#11291). Same-origin pages do not need it.
 *  - Links are fixed at click time (capture phase), so links added later by JS
 *    (for example the planning modals) are covered too.
 *  - Ctrl/Cmd/Shift/Alt-click and middle-click are left to the browser.
 *  - window.open(...) calls are not changed by this slice.
 */
(function (root) {
    'use strict';

    var STORAGE_KEY = 'csc.tabTargets';

    // Longest / most specific prefixes first. Compared case-insensitively,
    // on whole path segments only ("/ai" does not match "/ai2").
    var AREA_MAP = [
        ['/admin/git', 'csc-git'],
        ['/admin/git_pull', 'csc-git'],
        ['/todo', 'csc-todo'],
        ['/log', 'csc-todo'],
        ['/planning', 'csc-planning'],
        ['/helpdesk', 'csc-helpdesk'],
        ['/documentation', 'csc-docs'],
        ['/project', 'csc-project'],
        ['/inventory', 'csc-inventory'],
        ['/accounting', 'csc-accounting'],
        ['/file', 'csc-files'],
        ['/ai', 'csc-ai'],
        ['/ai2', 'csc-ai'],
        ['/admin', 'csc-admin'],
        ['/navigation', 'csc-admin'],
        ['/site', 'csc-admin']
    ];
    var DEFAULT_NAME = 'csc-app';

    function areaForPath(pathname) {
        var p = String(pathname || '/').toLowerCase();
        for (var i = 0; i < AREA_MAP.length; i++) {
            var pre = AREA_MAP[i][0];
            if (p === pre || p.indexOf(pre + '/') === 0) return AREA_MAP[i][1];
        }
        return DEFAULT_NAME;
    }

    // Returns the path if href is an internal app page on this origin, else null.
    function internalPath(href, baseHref, origin) {
        if (href == null) return null;
        href = String(href).trim();
        if (!href || href.charAt(0) === '#') return null;
        if (/^(javascript|mailto|tel|data|blob):/i.test(href)) return null;
        try {
            var u = new URL(href, baseHref);
            if (u.protocol !== 'http:' && u.protocol !== 'https:') return null;
            if (u.origin !== origin) return null;
            return u.pathname;
        } catch (e) {
            return null;
        }
    }

    function isBlank(t) {
        return !!t && String(t).toLowerCase() === '_blank';
    }

    function stripNoopener(el) {
        var rel = el.getAttribute('rel');
        if (!rel) return;
        var keep = rel.split(/\s+/).filter(function (x) {
            var l = x.toLowerCase();
            return l && l !== 'noopener' && l !== 'noreferrer';
        });
        if (keep.length) el.setAttribute('rel', keep.join(' '));
        else el.removeAttribute('rel');
    }

    // Decide and apply the target for one <a>, <area> or <form>. Returns the
    // name applied, or null if the element was left unchanged.
    function applyTo(el, baseHref, origin) {
        if (!el || !el.getAttribute) return null;
        var tag = (el.nodeName || '').toUpperCase();
        if (tag !== 'A' && tag !== 'AREA' && tag !== 'FORM') return null;
        if (el.hasAttribute('download')) return null;

        var forced = el.getAttribute('data-csc-tab');
        if (forced === 'off') return null;

        if (!isBlank(el.getAttribute('target'))) return null;

        var href = tag === 'FORM' ? el.getAttribute('action') : el.getAttribute('href');
        var path = internalPath(href, baseHref, origin);
        if (path == null) return null;

        var name = forced || areaForPath(path);
        el.setAttribute('target', name);
        stripNoopener(el);
        return name;
    }

    function readPref() {
        try {
            var q = String(root.location && root.location.search || '');
            if (/[?&]csc_tab_targets=1(?:&|$)/.test(q)) {
                try { root.localStorage.setItem(STORAGE_KEY, '1'); } catch (e1) { /* ignore */ }
                return true;
            }
            if (/[?&]csc_tab_targets=0(?:&|$)/.test(q)) {
                try { root.localStorage.removeItem(STORAGE_KEY); } catch (e2) { /* ignore */ }
                return false;
            }
            return root.localStorage.getItem(STORAGE_KEY) === '1';
        } catch (e) {
            return false;
        }
    }

    var api = {
        areaForPath: areaForPath,
        internalPath: internalPath,
        applyTo: applyTo,
        isEnabled: readPref,
        AREA_MAP: AREA_MAP
    };

    if (typeof module !== 'undefined' && module.exports) {
        module.exports = api;           // node tests
        return;
    }
    root.CSCTabTargets = api;

    if (!root.document || !readPref()) return;   // OFF by default: do nothing

    var doc = root.document;
    function handle(el) {
        applyTo(el, root.location.href, root.location.origin);
    }

    doc.addEventListener('click', function (e) {
        if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        var el = e.target && e.target.closest ? e.target.closest('a, area') : null;
        if (el) handle(el);
    }, true);

    // Middle-click / "open in new tab" via auxclick is deliberately not handled.

    doc.addEventListener('submit', function (e) {
        if (e.target && (e.target.nodeName || '').toUpperCase() === 'FORM') handle(e.target);
    }, true);
})(typeof window !== 'undefined' ? window : globalThis);
