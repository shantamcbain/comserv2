/**
 * root/static/js/common/tab-attention.js
 *
 * Background tab attention for the Comserv web app — the browser-tab
 * counterpart of an OS notification.  While the user is away from the tab, an
 * event that needs them puts an amber dot on the tab icon (the site / port /
 * branch icon the server already picked in Header.tt) and alternates the tab
 * title with a short alert label, until the user comes back to the tab.
 *
 * Ported from the Hermes webapp (apps/desktop/src/store/browser-tab-attention.ts).
 * One deliberate difference: the base icon here is nearly always SVG
 * (/favicon/port/<port>, /favicon/site/<Site>, /favicon/branch/<branch>, or a
 * static .svg), and Firefox will not draw a viewBox-only SVG into a canvas —
 * it yields a blank bitmap.  So the dot is spliced into the SVG source and the
 * result installed as a data: URL.  Raster icons (.ico/.png) fall back to the
 * canvas overlay.
 *
 * Never focuses or navigates on its own, never fires while the user is looking
 * at the tab, and never runs longer than AUTO_CLEAR_MS unattended.
 *
 * API (window.ComservTabAttention):
 *   flag(text) -> show attention state; retargets an in-flight flash
 *   clear()    -> stop flashing, restore the title and every icon href
 *   isAway()   -> true when the tab is hidden or unfocused
 */
(function () {
    'use strict';

    var FLASH_INTERVAL_MS = 1000;
    var AUTO_CLEAR_MS     = 120000;   // 2 min safety stop if the user never returns
    var BADGE_COLOR       = '#f59e0b'; // amber, same as the Hermes webapp
    var RING_COLOR        = '#ffffff';

    var label          = null;
    var timer          = null;
    var autoTimer      = null;
    var originalTitle  = null;
    var originalHrefs  = [];   // [{ link: HTMLLinkElement, href: string }]
    var badging        = false;
    var showingAlert   = false;

    function userIsAway() {
        if (typeof document === 'undefined') { return false; }
        return document.hidden
            || (typeof document.hasFocus === 'function' && !document.hasFocus());
    }

    function iconLinks() {
        var out = [];
        var nodes = document.querySelectorAll('link[rel~="icon"]');
        for (var i = 0; i < nodes.length; i++) { out.push(nodes[i]); }
        return out;
    }

    function r2(n) { return Math.round(n * 100) / 100; }

    // ── Badge rendering ──────────────────────────────────────────────────────
    // The badge sits top-right of the icon, sized from the SVG's own viewBox so
    // it lands in the same place at 16px and 64px.
    function badgeMarkup(width, height) {
        var cx = width  * 0.76;
        var cy = height * 0.24;
        var rr = Math.min(width, height) * 0.22;
        var sw = Math.min(width, height) * 0.07;
        return '<g><circle cx="' + r2(cx) + '" cy="' + r2(cy) + '" r="' + r2(rr) + '"'
             + ' fill="' + BADGE_COLOR + '" stroke="' + RING_COLOR + '"'
             + ' stroke-width="' + r2(sw) + '"/></g>';
    }

    function badgeSvgSource(svgText) {
        var close = svgText.lastIndexOf('</svg>');
        if (close < 0) { return null; }

        var width = 32;
        var height = 32;
        var vb = /viewBox\s*=\s*"([^"]+)"/i.exec(svgText);
        if (vb) {
            var parts = vb[1].trim().split(/[\s,]+/);
            if (parts.length === 4) {
                width  = parseFloat(parts[2]) || 32;
                height = parseFloat(parts[3]) || 32;
            }
        }

        var badged = svgText.slice(0, close) + badgeMarkup(width, height) + svgText.slice(close);

        // Firefox needs intrinsic dimensions on an SVG used as an image; the
        // generated server icons carry only a viewBox.
        if (!/\swidth\s*=/.test(badged.slice(0, badged.indexOf('>')))) {
            badged = badged.replace(/<svg\b/i, '<svg width="' + width + '" height="' + height + '"');
        }
        return badged;
    }

    function setAllHrefs(href) {
        if (!badging) { return; }
        for (var i = 0; i < originalHrefs.length; i++) {
            originalHrefs[i].link.href = href;
        }
    }

    function rasterBadge(source) {
        var image = new Image();
        image.onload = function () {
            if (!badging) { return; }
            var size = 64;
            var canvas = document.createElement('canvas');
            canvas.width = size;
            canvas.height = size;
            var context = canvas.getContext('2d');
            if (!context) { return; }

            context.drawImage(image, 0, 0, size, size);
            context.beginPath();
            context.arc(size * 0.75, size * 0.25, size * 0.22, 0, Math.PI * 2);
            context.fillStyle = BADGE_COLOR;
            context.fill();
            context.lineWidth = size * 0.06;
            context.strokeStyle = RING_COLOR;
            context.stroke();

            try {
                setAllHrefs(canvas.toDataURL('image/png'));
            } catch (e) {
                // Tainted canvas (cross-origin icon) — leave the icon alone.
                badging = false;
                originalHrefs = [];
            }
        };
        image.src = source;
    }

    function applyBadge() {
        if (badging) { return; }
        var links = iconLinks();
        if (!links.length || !links[0].href) { return; }

        badging = true;
        originalHrefs = [];
        for (var i = 0; i < links.length; i++) {
            originalHrefs.push({ link: links[i], href: links[i].href });
        }

        var source = originalHrefs[0].href;

        // The icons this app serves carry no file extension (/favicon/port/3001),
        // so decide from the bytes, not the URL: fetch, and splice only real SVG.
        fetch(source, { credentials: 'same-origin' })
            .then(function (response) { return response.ok ? response.text() : null; })
            .then(function (text) {
                if (!badging) { return; }
                var badged = text && text.indexOf('<svg') !== -1 ? badgeSvgSource(text) : null;
                if (badged) {
                    setAllHrefs('data:image/svg+xml;charset=utf-8,' + encodeURIComponent(badged));
                } else {
                    rasterBadge(source);   // .ico / .png icon — canvas overlay
                }
            })
            .catch(function () {
                if (!badging) { return; }
                rasterBadge(source);
            });
    }

    function restoreFavicon() {
        for (var i = 0; i < originalHrefs.length; i++) {
            originalHrefs[i].link.href = originalHrefs[i].href;
        }
        originalHrefs = [];
        badging = false;
    }

    // ── Title flash ──────────────────────────────────────────────────────────
    function alertTitle() {
        return '⚠ ' + (label || 'Needs attention');
    }

    function tick() {
        if (!userIsAway()) { clear(); return; }
        showingAlert = !showingAlert;
        document.title = showingAlert ? alertTitle() : originalTitle;
    }

    function onReturn() {
        if (!userIsAway()) { clear(); }
    }

    function clear() {
        if (timer) { clearInterval(timer); }
        timer = null;
        if (autoTimer) { clearTimeout(autoTimer); }
        autoTimer = null;

        showingAlert = false;
        label = null;

        if (originalTitle !== null) {
            document.title = originalTitle;
            originalTitle = null;
        }

        restoreFavicon();

        window.removeEventListener('focus', onReturn);
        document.removeEventListener('visibilitychange', onReturn);
    }

    function flag(text) {
        if (typeof document === 'undefined') { return; }

        label = text || 'Needs attention';

        // While the user is watching, the event is already visible on screen.
        if (!userIsAway()) { return; }

        if (!badging) { applyBadge(); }

        if (timer) { return; }   // already flashing — just retargeted the label

        originalTitle = document.title;
        showingAlert = true;
        document.title = alertTitle();

        window.addEventListener('focus', onReturn);
        document.addEventListener('visibilitychange', onReturn);
        timer = setInterval(tick, FLASH_INTERVAL_MS);
        autoTimer = setTimeout(clear, AUTO_CLEAR_MS);
    }

    // ── Failed mutating request → attention ──────────────────────────────────
    // A POST/PUT/PATCH/DELETE that comes back 5xx or never lands means the user's
    // action was silently lost, so it earns the badge.  GETs are excluded: the
    // health/auth pollers answer 403/404 by design.
    function installFetchWatch() {
        if (typeof window.fetch !== 'function' || window.fetch.__comservAttention) { return; }
        var originalFetch = window.fetch;

        var watched = function (input, init) {
            var method = 'GET';
            try {
                method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
            } catch (e) { /* default GET */ }

            var promise = originalFetch.apply(this, arguments);
            if (method === 'GET' || method === 'HEAD' || method === 'OPTIONS') {
                return promise;
            }

            return promise.then(function (response) {
                if (response && response.status >= 500) {
                    flag('Request failed (HTTP ' + response.status + ')');
                }
                return response;
            }, function (error) {
                if (!error || error.name !== 'AbortError') {
                    flag('Request failed (no response)');
                }
                throw error;
            });
        };

        watched.__comservAttention = true;
        window.fetch = watched;
    }

    window.ComservTabAttention = {
        flag: flag,
        clear: clear,
        isAway: userIsAway
    };

    installFetchWatch();
})();
