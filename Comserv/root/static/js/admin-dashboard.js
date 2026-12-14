/**
 * Admin Dashboard JS
 * Extracted from inline <script> blocks in admin/index.tt
 * Version: 0.01
 * Date: 2026-07-08
 * Author: shanta
 *
 * Uses data-* attribute delegation pattern (no inline onclick handlers).
 */

(function() {
    'use strict';

    // ── Hardware Agent Install ─────────────────────────────────────────────
    function installHwAgent(btn) {
        var ip = btn.getAttribute('data-ip');
        btn.disabled = true;
        btn.textContent = 'Installing…';
        fetch('/admin/install_hardware_agent?ip=' + encodeURIComponent(ip), {
            method: 'POST',
            credentials: 'same-origin'
        })
        .then(function(r) { return r.json(); })
        .then(function(data) {
            btn.textContent = data.success ? 'Done — reloading' : 'Failed — click to retry';
            btn.disabled = false;
            if (data.success) {
                setTimeout(function() { location.reload(); }, 2500);
            } else if (data.output) {
                alert(data.output.slice(0, 500));
            }
        })
        .catch(function(err) {
            btn.textContent = 'Error — retry';
            btn.disabled = false;
            alert('Install error: ' + err);
        });
    }

    // ── Collapsible Admin Sections ─────────────────────────────────────────
    function toggleSection(section) {
        var wasExpanded = section.classList.contains('expanded');
        section.classList.toggle('expanded');
        // On first expand, lazy-load any cards inside this section
        if (!wasExpanded && section.classList.contains('expanded')) {
            lazyLoadCards(section);
        }
    }

    // ── Lazy-load dashboard cards ───────────────────────────────────────────
    var pageCardCache = {};
    // Cards marked with data-card are fetched on first expand and cached in
    // sessionStorage so they don't re-run their (potentially heavy) query on
    // every page reload. See Comserv::Util::AdminDashboard + /admin/api/card/*.
    function lazyLoadCards(scope) {
        var cards = scope.querySelectorAll('.lazy-card[data-card]');
        cards.forEach(function (card) {
            var name = card.getAttribute('data-card');
            if (card.getAttribute('data-loaded') === '1') return;

            var cached = Object.prototype.hasOwnProperty.call(pageCardCache, name) ? pageCardCache[name] : null;
            var cacheKey = 'comserv_card_' + name;
            if (cached === null && name === 'remote_servers') {
                try { cached = sessionStorage.getItem(cacheKey); } catch (e) {}
            }

            if (cached) {
                card.innerHTML = cached;
                card.setAttribute('data-loaded', '1');
                rebindCardWidgets(card);
                return;
            }

            card.setAttribute('data-loaded', 'loading');
            fetch('/admin/api/card/' + name, { credentials: 'same-origin' })
                .then(function (r) {
                    if (!r.ok) throw new Error('HTTP ' + r.status);
                    return r.text();
                })
                .then(function (html) {
                    card.innerHTML = html;
                    card.setAttribute('data-loaded', '1');
                    pageCardCache[name] = html;
                    if (name === 'remote_servers') {
                        try { sessionStorage.setItem(cacheKey, html); } catch (e) {}
                    }
                    rebindCardWidgets(card);
                })
                .catch(function (err) {
                    card.innerHTML = '<div class="stat-panel-error">Failed to load: ' +
                        err.message + ' — <a href="/admin/api/card/' + name +
                        '" target="_blank">open directly</a></div>';
                    card.setAttribute('data-loaded', '0');
                });
        });
    }

    // The lazy card HTML is injected after page load, so re-bind any
    // delegation-based widgets it contains (e.g. hardware-agent install buttons
    // already use event delegation, so this is a no-op safety hook).
    function rebindCardWidgets(card) {
        if (card && card.querySelector('.banner-hosting[data-notify-level="danger"]')) {
            fireSystemNotifications();
        }
    }

    function dbUserSwitchSubmit(form) {
        var result = form.querySelector('.db-user-result') || document.getElementById('db-user-result');
        if (result) {
            result.className = 'db-user-result';
            result.textContent = 'Attempting switch…';
            result.style.display = 'block';
        }
        var data = new FormData(form);
        fetch(form.action, {
            method: 'POST',
            credentials: 'same-origin',
            headers: { 'Accept': 'application/json' },
            body: data
        }).then(function(r) {
            return r.json().catch(function() { return {}; }).then(function(resp) {
                return { ok: r.ok, statusText: r.statusText, resp: resp };
            });
        }).then(function(res) {
            if (res.ok) {
                if (result) {
                    result.className = 'db-user-result success';
                    result.textContent = 'Switched to ' + (data.get('user') || 'new user') + '. Reloading…';
                }
                window.location.reload();
            } else if (result) {
                result.className = 'db-user-result error';
                result.textContent = 'Switch failed: ' + (res.resp.error || res.statusText || 'unknown error');
            }
        }).catch(function() {
            if (result) {
                result.className = 'db-user-result error';
                result.textContent = 'Switch failed: network error';
            }
        });
        return false;
    }

    // Also lazy-load any card whose section is opened via URL hash on load
    function lazyLoadOpenCards() {
        document.querySelectorAll('.admin-section.expanded .lazy-card[data-card]')
            .forEach(function (card) { lazyLoadCards(card.closest('.admin-section')); });
    }

    function fireSystemNotifications() {
        var banners = document.querySelectorAll('.banner-hosting[data-notify-level="danger"]');
        if (!banners.length || typeof Notification === 'undefined') return;
        var msgs = [];
        banners.forEach(function (b) {
            var t = b.querySelector('.banner-hosting-title');
            if (t) msgs.push(String(t.textContent || '').replace(/\s+/g, ' ').trim());
        });
        if (!msgs.length) return;
        var sig = msgs.join('|');
        try {
            if (sessionStorage.getItem('comserv_admin_sys_notify') === sig) return;
        } catch (e) { /* ignore */ }

        // Tab attention runs whether or not the OS notification is allowed.
        if (window.ComservTabAttention) {
            window.ComservTabAttention.flag('Comserv admin: ' + msgs[0]);
        }

        var show = function () {
            msgs.forEach(function (m) {
                try {
                    new Notification('Comserv admin', { body: m, tag: 'comserv-admin-danger' });
                } catch (err) { /* ignore */ }
            });
            try { sessionStorage.setItem('comserv_admin_sys_notify', sig); } catch (e) { /* ignore */ }
        };
        if (Notification.permission === 'granted') {
            show();
        } else if (Notification.permission !== 'denied') {
            Notification.requestPermission().then(function (p) {
                if (p === 'granted') show();
            });
        }
    }

    function expandFromHash() {
        var hash = window.location.hash;
        if (hash) {
            var target = document.querySelector(hash);
            if (target && target.classList.contains('admin-section')) {
                target.classList.add('expanded');
                lazyLoadCards(target);
                target.scrollIntoView({ behavior: 'smooth', block: 'start' });
            }
        }
    }

    // ── Init ───────────────────────────────────────────────────────────────
    document.addEventListener('DOMContentLoaded', function() {
        // Delegate click events on section headers for collapsible cards
        document.addEventListener('click', function(e) {
            var header = e.target.closest('.admin-section .section-header');
            if (header) {
                var section = header.closest('.admin-section');
                if (section) toggleSection(section);
            }
        });

        document.addEventListener('submit', function(e) {
            var form = e.target.closest('.db-user-form');
            if (form) {
                e.preventDefault();
                dbUserSwitchSubmit(form);
            }
        });

        // Delegate click events on hardware agent install buttons
        document.addEventListener('click', function(e) {
            var btn = e.target.closest('[data-hw-install]');
            if (btn) {
                e.preventDefault();
                e.stopPropagation();
                installHwAgent(btn);
            }
        });

        // Auto-expand from URL hash (also lazy-loads any card in that section)
        expandFromHash();

        // Lazy-load any card already expanded on initial render
        lazyLoadOpenCards();

        // #2197 system path: OS Notification for danger banners (in-app is the
        // .banner-hosting list). Once per session signature; never spam.
        fireSystemNotifications();
    });

    // Also handle hash changes (back/forward nav)
    window.addEventListener('hashchange', expandFromHash);

})();