/*
 * branch-sync.js — Branch Servers card (/planning/daily, /planning/daily-legacy,
 * /Documentation/DailyPlan): live "vs main" state with its own Refresh button.
 *
 * The card used to render only static branch/port info, so seeing whether a branch
 * had moved relative to main meant leaving the page and coming back. Now:
 *   - on load it fills every [data-branch-sync="<port>"] cell once, and
 *   - [data-branch-sync-refresh] re-reads /planning/branch_sync in place.
 * Read-only for the Branch Servers grid. Needs-attention rows are separate:
 * their buttons POST source and target to /admin/git/merge, the git page action.
 */
(function () {
    'use strict';

    function ready(fn) {
        if (document.readyState !== 'loading') { fn(); }
        else { document.addEventListener('DOMContentLoaded', fn); }
    }

    ready(function () {
        var btn = document.querySelector('[data-branch-sync-refresh]');
        var cells = document.querySelectorAll('[data-branch-sync]');
        if (!cells.length) { return; }          // this page has no Branch Servers table
        var url = (btn && btn.getAttribute('data-branch-sync-url')) || '/planning/branch_sync';
        var note = document.querySelector('[data-branch-sync-note]');

        var MUTED = 'var(--text-muted-color,#777)';
        var WARN  = '#fd7e14';
        var BAD   = '#dc3545';
        var OK    = 'var(--success-color,#28a745)';

        function describe(r) {
            if (r.missing) { return { text: 'not checked out here', color: BAD }; }
            if (r.merge_in_progress) { return { text: 'merge in progress', color: BAD }; }
            var bits = [];
            var color = MUTED;
            if (r.behind > 0) { bits.push(r.behind + ' behind main'); color = WARN; }
            if (r.ahead > 0) { bits.push(r.ahead + ' ahead'); }
            if (!bits.length) { bits.push('in sync with main'); color = OK; }
            if (r.dirty > 0) { bits.push(r.dirty + ' uncommitted'); color = WARN; }
            return { text: bits.join(' · '), color: color };
        }

        function render(data) {
            var rows = (data && data.branches) || [];
            rows.forEach(function (r) {
                var targets = document.querySelectorAll('[data-branch-sync="' + r.port + '"]');
                var d = describe(r);
                Array.prototype.forEach.call(targets, function (td) {
                    td.textContent = d.text;
                    td.style.color = d.color;
                    td.title = (r.branch ? 'branch ' + r.branch : r.label || '') +
                               (r.behind || r.ahead ? ' — ' + (r.behind || 0) + ' behind / ' + (r.ahead || 0) + ' ahead of main' : '');
                });
            });
            if (note) {
                note.textContent = 'updated ' + new Date().toLocaleTimeString();
                note.style.color = MUTED;
            }
        }

        function refresh() {
            if (btn) { btn.disabled = true; }
            if (note) { note.textContent = 'refreshing…'; note.style.color = MUTED; }
            fetch(url, { credentials: 'same-origin', headers: { 'Accept': 'application/json' } })
                .then(function (res) {
                    // A login redirect or HTML error page is not JSON — say so instead
                    // of throwing "unexpected character at line 1".
                    var ct = res.headers.get('content-type') || '';
                    if (ct.indexOf('json') < 0) { throw new Error('not JSON (session expired?)'); }
                    return res.json();
                })
                .then(function (data) {
                    if (!data || data.success === 0) { throw new Error((data && data.error) || 'refresh failed'); }
                    render(data);
                })
                .catch(function (err) {
                    if (note) { note.textContent = 'refresh failed: ' + err.message; note.style.color = BAD; }
                })
                .then(function () { if (btn) { btn.disabled = false; } });
        }

        if (btn) {
            // On /Documentation/DailyPlan the card's header IS a <summary>: a plain
            // click there would toggle the whole card shut while refreshing it.
            btn.addEventListener('click', function (e) {
                e.preventDefault();
                e.stopPropagation();
                refresh();
            });
        }
        refresh();   // fill on load; the button re-runs the same path
    });

    // Planning "Branches needing attention" rows. Same POST body as
    // git-dashboard.js runMerge (source, target → /admin/git/merge). Does not
    // reuse that function: on a worktree it ignores the chosen branch and
    // always merges the checkout you are on, which is wrong for this list.
    function mergeFailText(res) {
        var parts = [];
        if (res.error) parts.push(String(res.error));
        if (res.fix_hint && (!res.error || String(res.error).indexOf(res.fix_hint) < 0)) {
            parts.push('What to do: ' + res.fix_hint);
        }
        if (res.uncommitted_files && res.uncommitted_files.length) {
            parts.push('Uncommitted files:\n  - ' + res.uncommitted_files.slice(0, 20).join('\n  - '));
        }
        if (res.conflict_files && res.conflict_files.length) {
            parts.push('Conflict files:\n  - ' + res.conflict_files.join('\n  - '));
        }
        if (res.checkout_path) {
            parts.push('Checkout: ' + res.checkout_path
                + (res.target_branch ? ' (branch ' + res.target_branch + ')' : ''));
        }
        if (res.output && String(res.output).replace(/\s/g, '').length) {
            parts.push(String(res.output));
        }
        return parts.join('\n\n') || 'merge failed';
    }

    function setMergeStatus(el, kind, text) {
        if (!el) return;
        el.hidden = false;
        el.classList.remove('is-ok', 'is-err');
        if (kind) el.classList.add(kind);
        el.textContent = text;
    }

    ready(function () {
        if (!document.querySelector('[data-attention-merge]')) return;
        document.addEventListener('click', function (ev) {
            var btn = ev.target && ev.target.closest
                ? ev.target.closest('[data-attention-merge]') : null;
            if (!btn || btn.disabled) return;

            var source = btn.getAttribute('data-merge-source') || '';
            var target = btn.getAttribute('data-merge-target') || '';
            var url = btn.getAttribute('data-merge-url') || '';
            if (!source || !target || source === target || !url) return;

            var prompt = source === 'main'
                ? 'Merge main into ' + target + '?\n\nSame action as the git page. The branch worktree must be clean.'
                : 'Merge ' + source + ' into main?\n\nSame action as the git page, including the test gate.';
            if (!window.confirm(prompt)) return;

            var row = btn.closest('.attention-item');
            var status = row ? row.querySelector('.attention-merge-status') : null;
            var buttons = row ? row.querySelectorAll('[data-attention-merge]') : [btn];
            for (var i = 0; i < buttons.length; i++) buttons[i].disabled = true;
            setMergeStatus(status, '', 'Working…');

            var body = new URLSearchParams();
            body.set('source', source);
            body.set('target', target);
            // Per-session page token; /admin/git/merge refuses a POST without it.
            var csrf = btn.getAttribute('data-merge-csrf') || '';
            if (csrf) { body.set('csrf', csrf); }

            fetch(url, {
                method: 'POST',
                headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                body: body.toString(),
                credentials: 'same-origin'
            }).then(function (r) {
                var ct = r.headers.get('content-type') || '';
                if (!r.ok || ct.indexOf('json') < 0) {
                    return r.text().then(function (txt) {
                        var why = 'Merge request returned a non-JSON response (HTTP ' + r.status + ').';
                        if (r.status === 403) why = 'Administrator access required to merge.';
                        else if (txt && txt.length) why += ' ' + txt.slice(0, 400);
                        throw new Error(why);
                    });
                }
                return r.json();
            }).then(function (res) {
                for (var i = 0; i < buttons.length; i++) buttons[i].disabled = false;
                if (res && res.success) {
                    setMergeStatus(status, 'is-ok',
                        'Merged ' + (res.direction || (source + ' -> ' + target))
                        + '. Refresh the page to update the counts.');
                    return;
                }
                setMergeStatus(status, 'is-err', mergeFailText(res || {}));
            }).catch(function (err) {
                for (var i = 0; i < buttons.length; i++) buttons[i].disabled = false;
                setMergeStatus(status, 'is-err', (err && err.message) ? err.message : 'merge failed');
            });
        });
    });
})();
