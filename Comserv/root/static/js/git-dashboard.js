/*
 * git-dashboard.js
 * Behaviour for the Admin Git dashboard (/admin/git).
 *
 * Modular, delegation-based — no inline script in the template. Wires:
 *   - "select all" checkbox
 *   - the per-file action buttons (stage/unstage/commit/stash/gitignore/delete)
 *   - simple confirm() gating (delete of untracked files gets a SECOND confirm)
 *
 * Each action button sets the hidden `op` field on the shared file form and submits it,
 * so only the checked `paths` are posted. The server re-validates every path against
 * `git status` before acting, so this JS is convenience/UX only, not a security boundary.
 */
(function () {
    'use strict';

    function ready(fn) {
        if (document.readyState !== 'loading') { fn(); }
        else { document.addEventListener('DOMContentLoaded', fn); }
    }

    // Porcelain prints a rename as "old -> new". That label is not a path.
    // The server indexes only the destination, and a server started without
    // -r still rejects the label. Rewrite the posted value here so a refresh
    // is enough.
    function gitDestPath(value) {
        if (!value || value.indexOf(' -> ') === -1) { return value; }
        var dest = value.slice(value.lastIndexOf(' -> ') + 4);
        if (dest.charAt(0) === '"' && dest.charAt(dest.length - 1) === '"') {
            dest = dest.slice(1, -1);
        }
        return dest;
    }

    // Stable webapp chat id for a git-page row. Must match the ids precreated
    // in the webapp store: local- + sha256("comserv-worktree:" + branch).
    function hermesSha256Hex(text) {
        function rotr(n, x) { return (x >>> n) | (x << (32 - n)); }
        var K = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
        ];
        var bytes = [];
        for (var i = 0; i < text.length; i++) {
            var c = text.charCodeAt(i);
            if (c > 127) { throw new Error('hermesSha256Hex: non-ascii'); }
            bytes.push(c);
        }
        var bitLen = bytes.length * 8;
        bytes.push(0x80);
        while ((bytes.length % 64) !== 56) { bytes.push(0); }
        bytes.push(0, 0, 0, 0,
            (bitLen >>> 24) & 0xff, (bitLen >>> 16) & 0xff, (bitLen >>> 8) & 0xff, bitLen & 0xff);
        var H = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
        var w = new Array(64);
        for (var off = 0; off < bytes.length; off += 64) {
            for (var t = 0; t < 16; t++) {
                w[t] = ((bytes[off + t * 4] << 24) | (bytes[off + t * 4 + 1] << 16) |
                    (bytes[off + t * 4 + 2] << 8) | bytes[off + t * 4 + 3]) | 0;
            }
            for (var u = 16; u < 64; u++) {
                var s0 = rotr(7, w[u - 15]) ^ rotr(18, w[u - 15]) ^ (w[u - 15] >>> 3);
                var s1 = rotr(17, w[u - 2]) ^ rotr(19, w[u - 2]) ^ (w[u - 2] >>> 10);
                w[u] = (w[u - 16] + s0 + w[u - 7] + s1) | 0;
            }
            var a = H[0], b = H[1], c2 = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
            for (var v = 0; v < 64; v++) {
                var S1 = rotr(6, e) ^ rotr(11, e) ^ rotr(25, e);
                var ch = (e & f) ^ ((~e) & g);
                var temp1 = (h + S1 + ch + K[v] + w[v]) | 0;
                var S0 = rotr(2, a) ^ rotr(13, a) ^ rotr(22, a);
                var maj = (a & b) ^ (a & c2) ^ (b & c2);
                var temp2 = (S0 + maj) | 0;
                h = g; g = f; f = e; e = (d + temp1) | 0; d = c2; c2 = b; b = a; a = (temp1 + temp2) | 0;
            }
            H[0] = (H[0] + a) | 0; H[1] = (H[1] + b) | 0; H[2] = (H[2] + c2) | 0; H[3] = (H[3] + d) | 0;
            H[4] = (H[4] + e) | 0; H[5] = (H[5] + f) | 0; H[6] = (H[6] + g) | 0; H[7] = (H[7] + h) | 0;
        }
        var hex = '';
        for (var n = 0; n < 8; n++) {
            hex += ('00000000' + (H[n] >>> 0).toString(16)).slice(-8);
        }
        return hex;
    }

    function rewriteRenamePaths(root) {
        var scope = root || document;
        var nodes = scope.querySelectorAll('[name="paths"], [data-git-view-diff]');
        for (var i = 0; i < nodes.length; i++) {
            var el = nodes[i];
            if (el.name === 'paths' && el.value) {
                el.value = gitDestPath(el.value);
            }
            var diff = el.getAttribute && el.getAttribute('data-git-view-diff');
            if (diff && diff.indexOf(' -> ') !== -1) {
                el.setAttribute('data-git-view-diff', gitDestPath(diff));
            }
        }
    }

    ready(function () {
        /* ---- Card open-state memory (every card starts CLOSED) --------------
           Each card on /admin/git is a <details> that starts closed. Actions on
           this page reload it (a git op reloads after ~1.5s, merge reloads too),
           so without this the card being worked in would shut after every
           Stage/Commit. Keys are the summary label with counts and the branch
           pill stripped, kept in sessionStorage for this tab only — a fresh
           visit still opens fully closed. */
        (function () {
            var KEY = 'gitdash.openCards';
            var cards = [].slice.call(document.querySelectorAll('details.git-collapse'));
            if (!cards.length) { return; }
            function keyOf(d, i) {
                var s = d.querySelector('summary');
                var label = '';
                if (s) {
                    var copy = s.cloneNode(true);
                    var strip = copy.querySelectorAll('.git-count, .git-current-branch');
                    for (var k = 0; k < strip.length; k++) {
                        if (strip[k].parentNode) { strip[k].parentNode.removeChild(strip[k]); }
                    }
                    label = (copy.textContent || '').replace(/\s+/g, ' ').trim();
                }
                return d.id || label || ('card-' + i);
            }
            function save() {
                var open = cards.filter(function (d) { return d.open; }).map(keyOf);
                try { sessionStorage.setItem(KEY, JSON.stringify(open)); } catch (e) {}
            }
            var saved = [];
            try { saved = JSON.parse(sessionStorage.getItem(KEY) || '[]') || []; } catch (e) { saved = []; }
            for (var i = 0; i < cards.length; i++) {
                if (saved.indexOf(keyOf(cards[i], i)) >= 0) { cards[i].open = true; }
                cards[i].addEventListener('toggle', save);
            }
        })();

        document.addEventListener('click', function (e) {
            var btn = e.target && e.target.closest ? e.target.closest('[data-guard-copy]') : null;
            if (!btn) { return; }
            var hit = btn.parentNode ? btn.parentNode.parentNode : null;
            var box = hit ? hit.querySelector('[data-guard-prompt]') : null;
            if (!box) { return; }
            var text = box.value || '';
            if (navigator.clipboard && navigator.clipboard.writeText) {
                navigator.clipboard.writeText(text).then(function () {
                    btn.textContent = 'Copied';
                });
            } else {
                box.select();
                document.execCommand('copy');
                btn.textContent = 'Copied';
            }
        });

        // Shared branch + worktree creation used by both the Git dashboard and
        // the AI editor Git panel.  Both surfaces call the same admin endpoint.
        var createForms = document.querySelectorAll('[data-create-worktree-form]');
        for (var cf = 0; cf < createForms.length; cf++) {
            createForms[cf].addEventListener('submit', function (e) {
                e.preventDefault();
                var formEl = this;
                var statusEl = formEl.querySelector('[data-create-worktree-status]')
                    || formEl.parentNode.querySelector('[data-create-worktree-status]');
                var data = new URLSearchParams(new FormData(formEl));
                var branch = data.get('branch') || '';
                if (!branch) return;
                if (statusEl) statusEl.textContent = 'Creating branch and worktree…';
                fetch('/admin/git/create_worktree', {
                    method: 'POST',
                    headers: {'Content-Type': 'application/x-www-form-urlencoded'},
                    credentials: 'same-origin',
                    body: data.toString()
                }).then(function (r) { return r.json(); })
                  .then(function (result) {
                      if (!result.success) throw new Error(result.error || 'Creation failed');
                      if (statusEl) statusEl.textContent = 'Created ' + result.branch +
                          ' on port ' + result.port + '\n' + (result.path || '');
                      formEl.reset();
                      var parent = formEl.querySelector('[name="parent"]');
                      if (parent) parent.value = 'main';
                  })
                  .catch(function (err) {
                      if (statusEl) statusEl.textContent = 'Git error: ' + err.message;
                  });
            });
        }

        var form = document.querySelector('[data-git-file-form]');
        rewriteRenamePaths(document);

        // "Select all" toggle (only present when the working tree has changes).
        var checkAll = document.querySelector('[data-git-check-all]');
        if (checkAll) {
            checkAll.addEventListener('change', function () {
                var boxes = document.querySelectorAll('[data-git-file]');
                for (var i = 0; i < boxes.length; i++) {
                    boxes[i].checked = checkAll.checked;
                }
            });
        }

        // Top-level (Pull/Safe Pull/Push) forms carrying a confirm prompt.
        var confirmForms = document.querySelectorAll('form[data-git-confirm]');
        for (var i = 0; i < confirmForms.length; i++) {
            confirmForms[i].addEventListener('submit', function (e) {
                var prompt = this.getAttribute('data-git-confirm');
                if (prompt && !window.confirm(prompt)) {
                    e.preventDefault();
                }
            });
        }

        // Host / target selector: re-scope the whole dashboard to the chosen host
        // (local, or a remote host the app SSHes into). Reloading with ?target=KEY
        // keeps everything else (branch, working tree) consistent for that host.
        var targetSelect = document.getElementById('git-target-select');
        if (targetSelect) {
            targetSelect.addEventListener('change', function () {
                var key = this.value || 'local';
                var base = window.location.pathname.split('?')[0];
                var q = new URLSearchParams(window.location.search);
                q.set('target', key);
                window.location.href = base + '?' + q.toString();
            });
        }

        // Before any action form posts, make sure it carries the current host
        // target so the write lands on the right machine.
        function appendTarget(formEl) {
            if (!formEl || !targetSelect) { return; }
            var existing = formEl.querySelector('input[name="target"]');
            if (existing) { existing.value = targetSelect.value; return; }
            var hidden = document.createElement('input');
            hidden.type = 'hidden';
            hidden.name = 'target';
            hidden.value = targetSelect.value;
            formEl.appendChild(hidden);
        }

        // Branch switch via dropdown: submit the parent form on change, with a
        // confirm (uncommitted changes are auto-stashed server-side).
        var switchSelect = document.querySelector('[data-git-switch-select]');
        if (switchSelect) {
            switchSelect._gitPrev = switchSelect.value;
            switchSelect.addEventListener('change', function () {
                if (!window.confirm("Switch to branch '" + this.value +
                        "'? Uncommitted changes are auto-stashed.")) {
                    this.value = this._gitPrev;   // revert selection
                    return;
                }
                var f = this.closest('form[data-git-switch-form]');
                appendTarget(f);
                if (f) { f.submit(); }
            });
        }

        // All POST action forms (Pull / Safe Pull / Push / Switch / Remove) need
        // the target so they run against the selected host.
        var postForms = document.querySelectorAll('form[action*="/admin/git/action"],'
            + 'form[action*="/admin/git_pull"],form[action*="/admin/safe_git_pull"]');
        for (var p = 0; p < postForms.length; p++) {
            appendTarget(postForms[p]);
        }

        // --- "Develop Servers" card: Open / Stop / Restart for zenflow worktree
        // branches. BOUND BEFORE the `if (!form) return` guard below, because the
        // working-tree form is absent when the tree is clean — otherwise these
        // buttons would never get wired and clicking would do nothing. Open opens the
        // branch in a new window (like the old planning-tab button) AND shows a live
        // console you can copy the command from; Stop/Restart POST to
        // /admin/branch_server_action and surface the JSON result.

        // Live console modal elements (resolved once).
        var devConsole    = document.getElementById('git-dev-console');
        var devTitle      = document.getElementById('git-dev-console-title');
        var devCmd        = document.getElementById('git-dev-console-cmd');
        var devLog        = document.getElementById('git-dev-console-log');
        var devOpenLink   = document.getElementById('git-dev-console-open');
        var devPollTimer  = null;

        function closeDevConsole() {
            if (devConsole) { devConsole.style.display = 'none'; }
            if (devPollTimer) { clearInterval(devPollTimer); devPollTimer = null; }
        }

        function showDevConsole(branch, port, url, cmd, kind) {
            if (!devConsole) { return; }
            devTitle.textContent = 'Starting ' + branch + ' on port ' + port + '…';
            devCmd.textContent = cmd || '';
            devLog.textContent = '(waiting for output…)';
            devLog.classList.remove('git-dev-console-error');
            devLog.scrollTop = 0;
            if (devOpenLink && url) { devOpenLink.href = url; devOpenLink.style.display = ''; }
            else if (devOpenLink) { devOpenLink.style.display = 'none'; }
            devConsole.style.display = 'flex';

            if (devPollTimer) { clearInterval(devPollTimer); }
            var logQs = 'branch=' + encodeURIComponent(branch);
            if (kind) { logQs += '&kind=' + encodeURIComponent(kind); }
            devPollTimer = setInterval(function () {
                fetch('/admin/branch_server_log?' + logQs, {
                    credentials: 'same-origin'
                }).then(function (r) { return r.text(); })
                  .then(function (text) {
                      // A launcher error shown by showDevError must not be
                      // replaced by the next poll: the log file may be absent.
                      if (devLog && !devLog.classList.contains('git-dev-console-error')) {
                          devLog.textContent = text || '(no output yet)';
                          devLog.scrollTop = devLog.scrollHeight;
                      }
                  })
                  .catch(function () {});
            }, 1500);
        }

        // Launcher errors are shown IN the console, where the user is already
        // looking, instead of only in a modal alert.
        function showDevError(message) {
            if (!devLog) { return; }
            devLog.textContent = message;
            devLog.classList.add('git-dev-console-error');
            devLog.scrollTop = devLog.scrollHeight;
        }

        // Close buttons inside the console.
        var devCloseBtns = document.querySelectorAll('[data-git-dev-console-close]');
        for (var dc = 0; dc < devCloseBtns.length; dc++) {
            devCloseBtns[dc].addEventListener('click', closeDevConsole);
        }

        function branchServerAction(action, branch, port, btn) {
            if (!branch || !port) {
                return Promise.reject(new Error('missing branch or port'));
            }
            if (btn) { btn.disabled = true; var prev = btn.textContent; }
            var body = new URLSearchParams();
            body.set('action', action);
            body.set('branch', branch);
            body.set('port', port);
            return fetch('/admin/branch_server_action', {
                method: 'POST',
                headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                body: body.toString(),
                credentials: 'same-origin'
            }).then(function (r) {
                var ct = r.headers.get('content-type') || '';
                if (r.status === 302 || r.redirected || ct.indexOf('json') === -1) {
                    throw new Error('not logged in (HTTP ' + r.status + ')');
                }
                return r.json();
            }).then(function (res) {
                if (!res || res.ok == 0) {
                    throw new Error((res && res.error) || (action + ' failed'));
                }
                if (res.queued && res.message) {
                    window.alert(res.message);
                }
                return res;
            }).catch(function (err) {
                window.alert(action + ' ' + branch + ': ' + err.message);
                throw err;
            }).finally(function () { if (btn) { btn.disabled = false; btn.textContent = prev; } });
        }

        function navigateWhenBranchReady(branch, port, url, branchTab) {
            var attempts = 0;
            function navigate() {
                if (branchTab && !branchTab.closed) { branchTab.location = url; }
                else if (url) { window.location.href = url; }
            }
            function poll() {
                attempts += 1;
                var body = new URLSearchParams();
                body.set('action', 'open');
                body.set('branch', branch);
                body.set('port', port);
                fetch('/admin/branch_server_action', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                    body: body.toString(),
                    credentials: 'same-origin'
                }).then(function (r) { return r.json(); })
                  .then(function (res) {
                      if (res && res.ok && res.running) {
                          navigate();
                      } else if (attempts < 60) {
                          window.setTimeout(poll, 500);
                      } else {
                          window.alert('Branch ' + branch + ' did not become ready on port ' + port + '.');
                      }
                  }).catch(function () {
                      if (attempts < 60) { window.setTimeout(poll, 500); }
                      else { window.alert('Branch ' + branch + ' did not become ready on port ' + port + '.'); }
                  });
            }
            poll();
        }

        var devServerButtons = document.querySelectorAll('.git-dev-actions button');
        for (var ds = 0; ds < devServerButtons.length; ds++) {
            devServerButtons[ds].addEventListener('click', function (ev) {
                if (ev) {
                    ev.preventDefault();
                    ev.stopImmediatePropagation();
                }
                var el = this;
                if (el.getAttribute('data-inflight') === '1') { return; }
                el.setAttribute('data-inflight', '1');
                var clearInflight = function () { el.removeAttribute('data-inflight'); };
                var openBranch = el.getAttribute('data-open-branch');
                if (openBranch) {
                    var url = el.getAttribute('data-url') || '';
                    var cmd = el.getAttribute('data-cmd') || '';
                    // Reserve the tab from the user gesture, but do not navigate
                    // until the backend confirms that the branch is listening.
                    var branchTab = url ? window.open('about:blank', '_blank') : null;
                    if (branchTab && !branchTab.closed) {
                        try { branchTab.document.write('<p>Starting ' + openBranch + '…</p>'); } catch (e2) {}
                    }
                    // Then show the console so you can watch boot / copy the command.
                    showDevConsole(openBranch, el.getAttribute('data-port'), url, cmd);
                    branchServerAction('open', openBranch, el.getAttribute('data-port'), el)
                        .then(function (res) {
                            if (res && res.running) {
                                if (branchTab && !branchTab.closed) { branchTab.location = url; }
                                else if (url) { window.location.href = url; }
                            } else {
                                navigateWhenBranchReady(openBranch, el.getAttribute('data-port'), url, branchTab);
                            }
                        })
                        .catch(function () {
                            if (branchTab && !branchTab.closed) { branchTab.close(); }
                        })
                        .then(clearInflight);
                    return;
                }
                // Hermes button: open the precreated webapp chat for this row.
                // The chat already exists on the webapp (:9120) with this row's
                // checkout as its folder. Do not start a dashboard, and do not
                // use hermes:// or the CLI.
                var hermesBranch = el.getAttribute('data-hermes-branch');
                if (hermesBranch) {
                    var sessionId = 'local-' + hermesSha256Hex('comserv-worktree:' + hermesBranch);
                    // Origin choice matters twice: the Agent Screen pane needs a
                    // secure context (crypto.subtle exists on https:// or on
                    // loopback only), but a hard-coded 127.0.0.1 points at the
                    // VIEWER's machine for anyone browsing from another host, so
                    // the tab would open a dead page. Keep loopback when the page
                    // itself is loopback (plain HTTP still counts there); otherwise
                    // use the page's own scheme+host on the Hermes port: https
                    // keeps the secure context, plain HTTP needs the origin in
                    // dom.securecontext.allowlist (see
                    // Documentation/HermesWebappMigrationPlan).
                    var hermesPort = el.getAttribute('data-hermes-port') || '9120';
                    var pageHost = window.location.hostname;
                    var isV6Loop = (pageHost === '::1');
                    var isLoopback = (pageHost === '127.0.0.1' || pageHost === 'localhost' || isV6Loop);
                    var hostPart = isV6Loop ? '[::1]' : pageHost;
                    var hermesOrigin = (isLoopback ? 'http://' : window.location.protocol + '//')
                        + hostPart + ':' + hermesPort;
                    var hermesUrl = hermesOrigin + '/#/' + sessionId;
                    var tab = window.open(hermesUrl, 'hermes-' + hermesBranch);
                    if (!tab) {
                        window.alert('The browser blocked the Hermes tab for ' + hermesBranch + '.');
                    }
                    clearInflight();
                    return;
                }
                var action = el.getAttribute('data-branch-action');
                if (action) {
                    var bname = el.getAttribute('data-branch');
                    branchServerAction(action, bname, el.getAttribute('data-port'), el)
                        .then(function (res) {
                            if (action !== 'stop' && action !== 'restart' && action !== 'start') { return; }
                            var bits = [action, bname];
                            if (res && res.via) { bits.push('via ' + res.via); }
                            if (res && res.unit) { bits.push(res.unit); }
                            if (res && res.cleared && res.cleared.length) {
                                bits.push('stopped pid ' + res.cleared.join(','));
                            }
                            if (res && res.running) { bits.push('listening on :' + res.port); }
                            window.alert(bits.join(' '));
                        })
                        .then(clearInflight);
                } else {
                    clearInflight();
                }
            });
        }

        // --- "Merge" card: merge main into a selected branch, or the selected
        // branch into main. POSTs to /admin/git/merge (source/target) and renders
        // a status badge + output <pre>. On conflict, reveals the Abort button
        // (POST /admin/git/merge/abort). Both directions run inside the branch's
        // own worktree checkout (main->branch) or by branch-name ref (branch->main),
        // so neither requires switching the active branch.
        var mergeSelect = document.querySelector('[data-git-merge-select]');
        var mergeStatus = document.querySelector('[data-git-merge-status]');
        var mergeOutput = document.querySelector('[data-git-merge-output]');
        var mergeAbortBtn = document.querySelector('[data-git-merge-abort]');

        var MERGE_RESULT_KEY = 'comserv-git-merge-result';

        function persistMergeResult(payload) {
            try {
                sessionStorage.setItem(MERGE_RESULT_KEY, JSON.stringify(payload));
            } catch (e) {
                // sessionStorage can be blocked; reload still proceeds.
            }
        }

        function restorePersistedMergeResult() {
            try {
                var raw = sessionStorage.getItem(MERGE_RESULT_KEY);
                if (!raw) { return; }
                sessionStorage.removeItem(MERGE_RESULT_KEY);
                var p = JSON.parse(raw);
                if (!p || !p.title) { return; }
                showMergeResult(!!p.success, !!p.conflict, p.title, p.output || '', '', !!p.mergeInProgress);
            } catch (e) {
                try { sessionStorage.removeItem(MERGE_RESULT_KEY); } catch (e2) {}
            }
        }

        function reloadGitDashboardSoon() {
            window.setTimeout(function () {
                window.location.reload();
            }, 1500);
        }

        function renderGuardHits(hits) {
            var host = document.querySelector('[data-git-guard-hits]');
            if (!host) { return; }
            while (host.firstChild) { host.removeChild(host.firstChild); }
            if (!hits || !hits.length) {
                host.hidden = true;
                return;
            }
            host.hidden = false;
            host.className = 'admin-alert admin-alert-danger';
            var heading = document.createElement('strong');
            heading.textContent = 'Secret guard — how to fix';
            host.appendChild(heading);
            for (var i = 0; i < hits.length; i++) {
                var h = hits[i] || {};
                var block = document.createElement('div');
                block.className = 'git-guard-hit';
                var where = document.createElement('p');
                var loc = h.file || '';
                if (h.line) { loc += ':' + h.line; }
                where.textContent = loc + ' — ' + (h.reason || '');
                block.appendChild(where);
                if (h.editor_note) {
                    var note = document.createElement('p');
                    note.textContent = h.editor_note;
                    block.appendChild(note);
                }
                if (h.editor_url) {
                    var actions = document.createElement('p');
                    var link = document.createElement('a');
                    link.className = 'admin-btn admin-btn-sm admin-btn-primary';
                    link.href = h.editor_url;
                    link.target = 'AI2Editor';
                    link.rel = 'noopener';
                    link.textContent = 'Open in AI editor';
                    actions.appendChild(link);
                    var copyBtn = document.createElement('button');
                    copyBtn.type = 'button';
                    copyBtn.className = 'admin-btn admin-btn-sm';
                    copyBtn.setAttribute('data-guard-copy', '1');
                    copyBtn.textContent = 'Copy fix prompt';
                    actions.appendChild(copyBtn);
                    block.appendChild(actions);
                }
                var box = document.createElement('textarea');
                box.className = 'form-control';
                box.rows = 8;
                box.readOnly = true;
                box.setAttribute('data-guard-prompt', '1');
                box.value = h.prompt || '';
                block.appendChild(box);
                host.appendChild(block);
            }
        }

        function showMergeResult(success, conflict, title, output, autostashNote, canAbort) {
            if (!mergeStatus) { return; }
            mergeStatus.innerHTML = '';
            var badge = document.createElement('span');
            badge.className = 'status-badge ' + (conflict ? 'status-badge-warn'
                : (success ? 'status-badge-ok' : 'status-badge-err'));
            badge.textContent = title;
            mergeStatus.appendChild(badge);
            if (autostashNote) {
                var note = document.createElement('span');
                note.className = 'status-badge status-badge-warn';
                note.style.marginLeft = '6px';
                note.textContent = autostashNote;
                mergeStatus.appendChild(note);
            }
            if (mergeOutput) {
                mergeOutput.style.display = (output && output.length) ? 'block' : 'none';
                mergeOutput.textContent = output || '';
            }
            if (mergeAbortBtn) {
                // Show Abort whenever a merge is still open in the checkout, not
                // only on conflicts: a merge commit refused by a hook leaves
                // MERGE_HEAD behind and there was no way to clear it (2026-12-14).
                mergeAbortBtn.style.display = (conflict || canAbort) ? '' : 'none';
            }
        }

        restorePersistedMergeResult();

        function runMerge(btn) {
            if (!mergeSelect) { return; }
            var direction = btn.getAttribute('data-merge-direction');
            var selBranch = mergeSelect.value || '';
            var source, target;
            if (direction === 'main-to-branch') { source = 'main'; target = selBranch; }
            else { source = selBranch; target = 'main'; }

            var curEl = document.querySelector('[data-git-current-branch]');
            var current = (curEl && curEl.textContent) ? curEl.textContent.trim() : '';
            if (current && current !== 'main' && current !== 'master') {
                if (direction === 'main-to-branch') { target = current; }
                else { source = current; }
            }
            if (source === target || !target || target === 'main' && direction === 'main-to-branch') {
                showMergeResult(false, false, 'failed',
                    'Pick the worktree branch. main cannot merge into itself.');
                return;
            }

            if (btn.getAttribute('data-git-confirm')) {
                var prompt = btn.getAttribute('data-git-confirm');
                if (prompt && !window.confirm(prompt)) { return; }
            }

            if (mergeStatus) {
                mergeStatus.innerHTML = '<span class="status-badge">working…</span>';
            }
            if (mergeAbortBtn) { mergeAbortBtn.style.display = 'none'; }
            if (mergeOutput) { mergeOutput.style.display = 'none'; }

            var body = new URLSearchParams();
            body.set('source', source);
            body.set('target', target);
            // Per-session page token; /admin/git/merge refuses a POST without it.
            var mergeCsrf = btn.getAttribute('data-csrf') || '';
            if (mergeCsrf) { body.set('csrf', mergeCsrf); }
            if (targetSelect) { body.set('target_host', targetSelect.value); }

            fetch(btn.getAttribute('data-merge-url'), {
                method: 'POST',
                headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                body: body.toString(),
                credentials: 'same-origin'
            }).then(function (r) {
                if (!r.ok || !/application\/json/.test(r.headers.get('content-type') || '')) {
                    return r.text().then(function (txt) {
                        var why = 'Merge request returned a non-JSON response (HTTP ' + r.status + ').';
                        if (r.status === 403) { why = 'Administrator access required to merge.'; }
                        else if (txt && txt.length) { why += ' ' + txt.slice(0, 400); }
                        throw new Error(why);
                    });
                }
                return r.json();
            })
              .then(function (res) {
                  console.log('[git-dashboard] merge response:', res);
                  var stashNote = '';
                  if (res.autostash_conflict) {
                      stashNote = 'WIP not cleanly reapplied \u2014 safe in stash@{0} (use Stash Pop)';
                  } else if (res.autostash) {
                      stashNote = 'uncommitted changes preserved & reapplied';
                  }

                  function buildFailBody(r) {
                      var parts = [];
                      if (r.error) { parts.push(String(r.error)); }
                      if (r.fix_hint && (!r.error || String(r.error).indexOf(r.fix_hint) < 0)) {
                          parts.push('What to do: ' + r.fix_hint);
                      }
                      if (r.uncommitted_files && r.uncommitted_files.length) {
                          parts.push('Uncommitted files:\n  - ' + r.uncommitted_files.slice(0, 20).join('\n  - '));
                      }
                      if (r.conflict_files && r.conflict_files.length) {
                          parts.push('Conflict files:\n  - ' + r.conflict_files.join('\n  - '));
                      }
                      if (r.checkout_path) {
                          parts.push('Checkout: ' + r.checkout_path
                              + (r.target_branch ? ' (branch ' + r.target_branch + ')' : ''));
                      }
                      if (r.output && String(r.output).replace(/\s/g, '').length) {
                          parts.push('--- git detail ---\n' + r.output);
                      }
                      if (r.detail && String(r.detail).replace(/\s/g, '').length) {
                          parts.push(String(r.detail));
                      }
                      return parts.join('\n\n') || 'merge failed';
                  }

                  function failTitle(r) {
                      if (r.reason === 'uncommitted_on_main') {
                          return 'blocked \u2014 main has uncommitted changes';
                      }
                      if (r.reason === 'uncommitted' || r.uncommitted) {
                          return 'blocked \u2014 uncommitted changes';
                      }
                      if (r.reason === 'worktree_collision') {
                          return 'blocked \u2014 worktree checkout collision';
                      }
                      if (r.conflict || r.reason === 'conflict') {
                          return 'conflict';
                      }
                      if (r.reason === 'merge_in_progress') {
                          return 'blocked \u2014 merge already in progress';
                      }
                      if (r.reason === 'commit_blocked') {
                          return r.aborted ? 'rolled back \u2014 merge commit refused'
                                           : 'blocked \u2014 merge commit refused';
                      }
                      if (r.reason === 'secret_guard') {
                          return 'blocked \u2014 secret guard';
                      }
                      if (r.reason === 'missing_ref') {
                          return 'failed \u2014 branch/ref not found';
                      }
                      return 'failed';
                  }

                  if (res.conflict) {
                      showMergeResult(false, true, failTitle(res), buildFailBody(res), stashNote);
                      return;
                  }
                  if (res.success) {
                      showMergeResult(true, false, 'merged \u2014 reloading\u2026', res.output || '', stashNote);
                      persistMergeResult({
                          success: true,
                          conflict: false,
                          title: 'merged',
                          output: res.output || ''
                      });
                      reloadGitDashboardSoon();
                  } else {
                      showMergeResult(false, false, failTitle(res), buildFailBody(res), stashNote,
                          !!res.merge_in_progress && !res.aborted);
                      renderGuardHits(res.hits);
                  }
              })
              .catch(function (err) {
                  showMergeResult(false, false, 'error', String(err));
              });
        }

        var mergeBtns = document.querySelectorAll('[data-git-merge]');
        for (var mb = 0; mb < mergeBtns.length; mb++) {
            mergeBtns[mb].addEventListener('click', function () { runMerge(this); });
        }

        if (mergeAbortBtn) {
            mergeAbortBtn.addEventListener('click', function () {
                if (!window.confirm('Abort the in-progress merge? This discards the merge attempt.')) {
                    return;
                }
                if (mergeStatus) {
                    mergeStatus.innerHTML = '<span class="status-badge">aborting…</span>';
                }
                var body = new URLSearchParams();
                if (targetSelect) { body.set('target_host', targetSelect.value); }
                fetch(mergeAbortBtn.getAttribute('data-merge-abort-url'), {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                    body: body.toString(),
                    credentials: 'same-origin'
                }).then(function (r) {
                    if (!r.ok || !/application\/json/.test(r.headers.get('content-type') || '')) {
                        return r.text().then(function (txt) {
                            var why = 'Merge-abort returned a non-JSON response (HTTP ' + r.status + ').';
                            if (txt && txt.length) { why += ' ' + txt.slice(0, 400); }
                            throw new Error(why);
                        });
                    }
                    return r.json();
                })
                  .then(function (res) {
                      showMergeResult(res.success, false, res.success ? 'aborted' : 'abort failed',
                          res.output || res.error || '');
                      if (res.success) {
                          if (typeof window.refreshGitDashboard === 'function') {
                              window.refreshGitDashboard();
                          } else { window.location.reload(); }
                      }
                  })
                  .catch(function (err) {
                      showMergeResult(false, false, 'abort error', String(err));
                  });
            });
        }

        if (!form) { return; }

        var opField        = form.querySelector('[data-git-op-field]');
        var permanentField = form.querySelector('[data-git-permanent-field]');

        function selectedBoxes() {
            return form.querySelectorAll('[data-git-file]:checked');
        }

        // "Suggest message with AI" — POST selected paths (if any) to the suggest
        // endpoint and drop the returned message into the commit/stash input.
        var suggestBtn = document.querySelector('[data-git-suggest]');
        var aiModelSelect = document.querySelector('[data-git-ai-model]');
        if (aiModelSelect && window.ComservChat && ComservChat.modelSelect) {
            ComservChat.modelSelect.init({
                selectEl: aiModelSelect,
                context: 'code',
                onReady: function () {
                    // Full provider list is shown (Ollama + Grok + OpenRouter) so
                    // the user can choose a model that won't stall the workstation.
                    // Per explicit direction, all models are available everywhere;
                    // per-page defaulting/visibility is a separate later choice.
                    var automatic = document.createElement('option');
                    automatic.value = '';
                    automatic.textContent = 'Use automatic model selection';
                    aiModelSelect.insertBefore(automatic, aiModelSelect.firstChild);
                    // Default to nemotron-3.5-lightning:free (north-mini-code:free retired by OpenRouter Nov 2026) for commit message drafting
                    // instead of letting automatic selection potentially pick Grok/SuperGrok.
                    aiModelSelect.value = 'openrouter|nvidia/nemotron-3.5-lightning:free';
                },
                onError: function () {
                    aiModelSelect.innerHTML = '<option value="">Automatic model selection</option>';
                }
            });
        }
        if (suggestBtn) {
            suggestBtn.addEventListener('click', function () {
                var url    = suggestBtn.getAttribute('data-git-suggest-url');
                var status = document.querySelector('[data-git-suggest-status]');
                var msgInput = form.querySelector('[data-git-message]');
                if (!url) { return; }

                var body = new URLSearchParams();
                // Look the selector up here. An outer targetSelect exists in this
                // ready() closure, but this handler must not depend on that name:
                // a missing binding throws and the click does nothing.
                var targetSelect = document.getElementById('git-target-select');
                if (targetSelect && targetSelect.value) {
                    body.append('target', targetSelect.value);
                }
                var boxes = selectedBoxes();
                for (var k = 0; k < boxes.length; k++) {
                    body.append('paths', boxes[k].value);
                }
                if (aiModelSelect && aiModelSelect.value) {
                    body.append('model', aiModelSelect.value);
                }

                suggestBtn.disabled = true;
                if (status) { status.textContent = 'Asking AI…'; }

                fetch(url, {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                    body: body.toString(),
                    credentials: 'same-origin'
                })
                .then(function (r) { return r.json(); })
                .then(function (data) {
                    if (data && data.success && data.message) {
                        if (msgInput) { msgInput.value = data.message; }
                        if (status) {
                            status.textContent = 'Drafted with ' + (data.model || 'AI') +
                                ' — review before committing.';
                            if (data.notice) {
                                status.textContent += ' ' + data.notice;
                            }
                        }
                        if (status && data.junk_files && data.junk_files.length) {
                            status.textContent += ' Warning: backup/runtime file(s) in this change - ' +
                                data.junk_files.join(', ') +
                                '. The commit guard will refuse them; use "Untrack + gitignore"' +
                                ' (reload the page if the button is not shown).';
                        }
                    } else {
                        if (status) {
                            status.textContent = 'AI could not draft a message: ' +
                                ((data && data.error) || 'unknown error');
                        }
                    }
                })
                .catch(function (err) {
                    if (status) { status.textContent = 'Request failed: ' + err; }
                })
                .finally(function () { suggestBtn.disabled = false; });
            });
        }

        function anyUntrackedSelected() {
            var boxes = selectedBoxes();
            for (var j = 0; j < boxes.length; j++) {
                if (boxes[j].getAttribute('data-git-untracked')) { return true; }
            }
            return false;
        }

        // --- Per-file "Diff" buttons: open the file in the AI2 editor (which
        // shows its own diff via ai2editor/file-diff.js), instead of the inline
        // panel. The AI2 editor accepts ?file=<repo-relative path> and loads it.
        // (git_worktree_merge_plan §3.5 — the editor is one of the widget's
        // consumer surfaces; we route the user there rather than re-render.)
        function bindFileDiff() {
            var diffBtns = document.querySelectorAll('[data-git-view-diff]');
            for (var i = 0; i < diffBtns.length; i++) {
                diffBtns[i].addEventListener('click', function () {
                    var path = this.getAttribute('data-git-view-diff');
                    if (!path) return;
                    // git status is repo-relative (e.g. "Comserv/root/..."), but
                    // the AI2 editor + /ai2/file_diff expect app-relative paths
                    // (e.g. "root/..."), so strip the leading app-dir segment.
                    path = path.replace(/^Comserv\//, '');
                    var url = '/ai2/editing_widget_popup?file=' + encodeURIComponent(path);
                    window.open(url, 'AI2Editor',
                        'width=1250,height=820,resizable=yes,scrollbars=yes,' +
                        'menubar=no,toolbar=no,status=no,noopener,noreferrer');
                });
            }
        }
        bindFileDiff();

        var actionButtons = form.querySelectorAll('[data-git-action]');
        for (var b = 0; b < actionButtons.length; b++) {
            actionButtons[b].addEventListener('click', function () {
                var op = this.getAttribute('data-git-action');

                // Commit acts on the staging area, not the checkboxes.
                if (op !== 'commit' && selectedBoxes().length === 0) {
                    window.alert('Select at least one file first.');
                    return;
                }

                var prompt = this.getAttribute('data-git-confirm');
                if (prompt && !window.confirm(prompt)) { return; }

                // Untracked deletes are irreversible -> require a distinct second confirm.
                if (op === 'delete' && anyUntrackedSelected()) {
                    var ok = window.confirm(
                        'One or more selected files are UNTRACKED. Deleting them removes them ' +
                        'permanently from disk — git cannot recover them. Continue?');
                    if (!ok) { return; }
                    if (permanentField) { permanentField.value = '1'; }
                } else if (permanentField) {
                    permanentField.value = '';
                }

                if (opField) { opField.value = op; }
                rewriteRenamePaths(form || document);
                appendTarget(form);
                form.submit();
            });
        }
    });
})();

// Oct 31 2026 (Shanta): "Update all branches from main" card. Rows are rendered with textContent only (no HTML from the server).
(function () {
    'use strict';
    var box = document.querySelector('[data-git-update-all]');
    if (!box) { return; }
    var url = box.getAttribute('data-update-all-url');
    var csrf = box.getAttribute('data-csrf') || '';
    var summary = box.querySelector('[data-update-all-summary]');
    var table = box.querySelector('[data-update-all-table]');
    var tbody = table ? table.querySelector('tbody') : null;
    var buttons = box.querySelectorAll('[data-update-all-mode]');
    // No form here on purpose: the card sits inside the Working Tree form, and a
    // nested <form> is dropped by the parser. Buttons are links, so a click always
    // navigates; when this script runs we upgrade it to an AJAX POST in place.
    var form = null;

    function cell(tr, text) { var td = document.createElement('td'); td.textContent = text == null ? '' : String(text); tr.appendChild(td); }
    function render(data) {
        summary.textContent = data.summary || data.error || '';
        if (!tbody || !data.rows) { return; }
        while (tbody.firstChild) { tbody.removeChild(tbody.firstChild); }
        data.rows.forEach(function (r) {
            var tr = document.createElement('tr');
            cell(tr, r.key); cell(tr, r.branch); cell(tr, r.port ? ':' + r.port : '');
            if (r.path) { tr.firstChild.title = r.path; }
            cell(tr, (r.status || r.action) + (r.tree ? ' \u2014 ' + r.tree : ''));
            cell(tr, r.needs_manual ? '\u2691 needs manual' : '');
            cell(tr, (r.behind != null ? r.behind : '') + (r.ahead != null ? ' / ' + r.ahead : ''));
            var before = r.before_sha || r.pre_merge_commit;
            cell(tr, (before ? String(before).substring(0, 10) : '') + (r.after_sha ? ' \u2192 ' + String(r.after_sha).substring(0, 10) : ''));
            // 2026-11-18: skip reason first, then one line per file with its "same as main / differs" note.
            var td = document.createElement('td');
            if (r.reason) { td.appendChild(document.createTextNode(r.reason)); }
            if (r.files && r.files.length) {
                var ul = document.createElement('ul');
                ul.style.margin = '2px 0 0 16px'; ul.style.padding = '0';
                r.files.forEach(function (f) {
                    var li = document.createElement('li');
                    var note = r.file_notes && r.file_notes[f];
                    li.textContent = f + (note ? ' \u2014 ' + note : '');
                    ul.appendChild(li);
                });
                td.appendChild(ul);
            }
            if (r.kept_uncommitted && r.kept_uncommitted.length) {
                var sm = document.createElement('small');
                sm.textContent = 'uncommitted kept as is: ' + r.kept_uncommitted.join(', ');
                td.appendChild(sm);
            }
            tr.appendChild(td);
            cell(tr, r.will_restart ? 'yes' : '');
            tbody.appendChild(tr);
        });
        table.hidden = false;
    }
    function run(mode) {
            var body = new URLSearchParams();
            body.set('mode', mode); body.set('csrf', csrf);
            if (summary) { summary.textContent = mode === 'update' ? 'Updating...' : 'Previewing...'; }
            Array.prototype.forEach.call(buttons, function (b) { b.disabled = true; });
            fetch(url, { method: 'POST', credentials: 'same-origin', body: body,
                         headers: { 'Content-Type': 'application/x-www-form-urlencoded',
                                    'Accept': 'application/json' } })
                .then(function (r) {
                    // A 302 to /user/login (or any HTML error page) is not JSON. Without this guard the
                    // card shows only "Request failed: SyntaxError" and looks like a dead button.
                    var ct = (r.headers.get('content-type') || '').toLowerCase();
                    if (ct.indexOf('json') === -1) {
                        // 404 is NOT an auth problem: the card markup comes from the template on
                        // disk, but Catalyst compiles controller actions at startup. A worktree
                        // whose dev server predates the merged endpoint renders this card and
                        // then 404s every click. Say that instead of blaming the session.
                        if (r.status === 404) {
                            throw new Error('HTTP 404 ' + (ct || 'no content-type') +
                                            ' — this action is not loaded in the running server' +
                                            ' (stale pre-merge code). Restart that worktree\'s dev server, then reload this page.');
                        }
                        throw new Error('HTTP ' + r.status + ' ' + (ct || 'no content-type') +
                                        ' — you are probably signed out. Reload the Git page and sign in again.');
                    }
                    return r.json();
                })
                .then(render)
                .catch(function (e) { if (summary) { summary.textContent = 'Request failed: ' + e; } })
                .then(function () { Array.prototype.forEach.call(buttons, function (b) { b.disabled = false; }); });
    }
    // Only take over the submit when the JS path can actually finish. Any doubt,
    // any throw: fall back to the browser's native POST so the click is never lost.
    // (Shanta 2026-11-03: a preventDefault() followed by a throw left the buttons
    // disabled and the card dead — no request, no message, nothing.)
    // Self-reporting: the card shows any uncaught script error inline.
    window.addEventListener('error', function (e) {
        if (!summary) { return; }
        summary.textContent = 'JS ERROR: ' + (e.message || 'unknown')
            + ' @ ' + String(e.filename || '').split('/').pop() + ':' + (e.lineno || '?');
    });
    // Links always navigate — there is no form to be swallowed by the outer one.
    // When this script runs we POST in place for a nicer result, and any failure
    // falls back to the plain link so the action is never lost.
    Array.prototype.forEach.call(buttons, function (btn) {
        btn.addEventListener('click', function (ev) {
            if (!url || !window.fetch) { return; }
            var mode = btn.getAttribute('data-update-all-mode') || 'preview';
            if (mode === 'update' && !window.confirm('Merge main into every branch whose preview is clean? Branches with conflicts, uncommitted or untracked blockers are skipped and listed. Running -r dev servers will restart.')) {
                ev.preventDefault();
                return;
            }
            ev.preventDefault();
            try {
                run(mode);
            } catch (e) {
                if (btn.href) { window.location = btn.href; }
            }
        });
    });
    if (summary && !summary.textContent) {
        summary.textContent = 'Ready — click Preview.';
    }
})();
