/* Account dashboard: Nextcloud card behaviour - v1.0 2026-12-08, todo #2991.
   - shows only the panel for the chosen mode (without JS every option stays visible)
   - warns before submit when the Comserv password is too short for Nextcloud and
     switches to "different username and password"
   - Nextcloud Login Flow v2: start, open the Nextcloud tab, poll until linked.
   The poll token never reaches the browser; it stays in the server session. */
(function () {
    'use strict';
    var card = document.getElementById('nextcloud');
    var form = document.getElementById('nc-add-form');
    if (!card || !form) { return; }
    var MIN = parseInt(card.getAttribute('data-min'), 10) || 10;
    var BASE = card.getAttribute('data-base') || '';
    var CSRF = card.getAttribute('data-csrf') || '';
    var warn = document.getElementById('nc-short-warn');
    var submit = document.getElementById('nc-submit');
    var note = document.getElementById('nc-pw-note');
    var panels = form.querySelectorAll('.acct-panel');
    var radios = form.querySelectorAll('input[name="mode"]');
    var pollTimer = null;

    function mode() {
        for (var i = 0; i < radios.length; i++) { if (radios[i].checked) { return radios[i].value; } }
        return 'same';
    }
    function setMode(m) {
        for (var i = 0; i < radios.length; i++) { radios[i].checked = (radios[i].value === m); }
        apply();
    }
    function apply() {
        var m = mode();
        for (var i = 0; i < panels.length; i++) {
            var on = panels[i].getAttribute('data-mode') === m;
            panels[i].hidden = !on;
            var inputs = panels[i].querySelectorAll('input');
            for (var j = 0; j < inputs.length; j++) { inputs[j].disabled = !on; }
        }
        if (submit) {
            submit.hidden = (m === 'link');
            submit.textContent = (m === 'link_pw') ? 'Link account' : 'Create account';
        }
        if (note) { note.hidden = (m === 'link'); }
        if (m !== 'same') { hideWarn(); }
    }
    function showWarn(len) {
        if (!warn) { return; }
        warn.textContent = 'Your Comserv password is ' + (len === 1 ? '1 character' : len + ' characters') +
            ', which is too short for Nextcloud (it needs ' + MIN + ' or more). You will need a different password for Nextcloud; ' +
            'your Comserv password stays as it is.';
        warn.hidden = false;
    }
    function hideWarn() { if (warn) { warn.hidden = true; } }

    var pw = document.getElementById('comserv_password');
    if (pw) {
        pw.addEventListener('input', function () {
            var n = pw.value.length;
            if (n > 0 && n < MIN) { showWarn(n); } else { hideWarn(); }
        });
    }
    for (var r = 0; r < radios.length; r++) { radios[r].addEventListener('change', apply); }

    form.addEventListener('submit', function (ev) {
        if (mode() === 'same' && pw && pw.value.length > 0 && pw.value.length < MIN) {
            ev.preventDefault();
            var n = pw.value.length;
            pw.value = '';
            setMode('other');
            showWarn(n);
            var u = document.getElementById('nc_username');
            if (u && !u.value) { u.value = card.getAttribute('data-username') || ''; }
            var p1 = document.getElementById('nc_password');
            if (p1) { p1.focus(); }
        }
    });

    /* ---- Login Flow v2 ---- */
    var btn = document.getElementById('nc-flow-start');
    var status = document.getElementById('nc-flow-status');
    var linkBox = document.getElementById('nc-flow-link');
    var anchor = document.getElementById('nc-flow-anchor');
    function say(t) { if (status) { status.textContent = t; } }
    function post(url, data) {
        var body = new URLSearchParams();
        body.set('csrf', CSRF);
        for (var k in data) { if (Object.prototype.hasOwnProperty.call(data, k)) { body.set(k, data[k]); } }
        return fetch(url, { method: 'POST', credentials: 'same-origin', cache: 'no-store',
            headers: { 'Accept': 'application/json', 'Content-Type': 'application/x-www-form-urlencoded' }, body: body.toString() })
            .then(function (res) { return res.json().catch(function () { return { ok: false, status: 'error', error: 'Unexpected answer (HTTP ' + res.status + ').' }; }); });
    }
    var check = document.getElementById('nc-flow-check');
    var inFlight = false, active = false, lastOk = 0, failures = 0;
    var MAX_WAIT_MS = 20 * 60 * 1000, startedAt = 0;
    function stop() { active = false; if (pollTimer) { clearInterval(pollTimer); pollTimer = null; } if (btn) { btn.disabled = false; } }
    function showCheck(on) { if (check) { check.hidden = !on; } }
    function done(kind, text) {      /* kind: ok | error | wait */
        stop();
        say(text);
        if (status) { status.className = 'acct-sub acct-flow--' + kind; }
        showCheck(false);
    }
    function poll() {
        if (inFlight || !active) { return; }
        if (Date.now() - startedAt > MAX_WAIT_MS) {
            done('error', 'The Nextcloud sign-in expired (20 minutes). Click "Sign in on Nextcloud" to start again.');
            return;
        }
        inFlight = true;
        post(card.getAttribute('data-poll-url'), {}).then(function (j) {
            inFlight = false;
            if (!active && j.status !== 'linked') { return; }
            failures = 0; lastOk = Date.now();
            if (j.status === 'linked') {
                done('ok', 'Linked' + (j.nc_user ? ' as ' + j.nc_user : '') + '. Reloading...');
                window.location.href = card.getAttribute('data-settings-url');
            } else if (j.status === 'pending') {
                say('Waiting for you to approve on Nextcloud... In the Nextcloud tab, sign in and click "Grant access".');
                if (status) { status.className = 'acct-sub acct-flow--wait'; }
                showCheck(true);
            } else {
                done(j.status === 'expired' ? 'error' : 'error', j.error || 'The sign-in did not finish. Click "Sign in on Nextcloud" to start again.');
            }
        }).catch(function () {
            inFlight = false;
            failures++;
            if (failures >= 3) {
                stop(); say('Lost contact with Comserv. Click "Check again" once it is back.');
                if (status) { status.className = 'acct-sub acct-flow--error'; }
                active = true;   /* keep the flow; Check again resumes */
            }
        });
    }
    if (check) {
        check.addEventListener('click', function () {
            failures = 0;
            if (!pollTimer) { active = true; pollTimer = setInterval(poll, 3000); }
            say('Checking...');
            poll();
        });
    }
    if (btn) {
        btn.addEventListener('click', function () {
            var site = document.getElementById('nc_site_id');
            if (!site || !site.value) { say('Choose a site first.'); return; }
            btn.disabled = true; say('Asking Nextcloud for a sign-in...'); showCheck(false);
            if (linkBox) { linkBox.hidden = true; }
            var tab = window.open('about:blank', '_blank');   /* opened inside the click so it is not blocked */
            post(card.getAttribute('data-start-url'), { site_id: site.value }).then(function (j) {
                if (!j.ok || !j.login_url || j.login_url.indexOf(BASE + '/') !== 0) {
                    if (tab) { tab.close(); }
                    done('error', j.error || 'Nextcloud did not start the sign-in.'); return;
                }
                if (anchor) { anchor.href = j.login_url; }
                if (linkBox) { linkBox.hidden = false; }
                if (tab) { try { tab.opener = null; } catch (e) { /* ignore */ } tab.location.href = j.login_url; }
                say('Waiting for you to approve on Nextcloud... In the Nextcloud tab, sign in and click "Grant access".');
                if (status) { status.className = 'acct-sub acct-flow--wait'; }
                showCheck(true);
                if (pollTimer) { clearInterval(pollTimer); }
                active = true; startedAt = Date.now(); failures = 0;
                pollTimer = setInterval(poll, 3000);
            }).catch(function () { if (tab) { tab.close(); } done('error', 'Could not reach Comserv. Try again.'); });
        });
    }
    apply();
})();
