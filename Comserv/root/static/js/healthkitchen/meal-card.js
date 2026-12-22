/* The one meal control handler. My day and the Health Kitchen page both render
   root/healthkitchen/_meal_card.tt and both load this file, so Start / Stop / Done
   behave identically everywhere (web and, through the same JSON, the Android app).

   Done sends consume=1 when "from my kitchen" is ticked: the server then writes the
   consumption log and deducts the ingredients in one transaction. Unticked
   (restaurant, takeout) sends consume=0 and only the log is written. */
(function () {
    'use strict';

    function hmNow() {
        var d = new Date();
        return ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2);
    }

    function stateText(box, done, started, ended) {
        if (done) {
            var t = 'Done';
            if (started) t += ' ' + started + (ended ? '-' + ended : '');
            return t;
        }
        if (started) return 'Started ' + started;
        return 'Not started';
    }

    function setState(box, done, started, ended) {
        var s = box.querySelector('.hk-meal-state');
        if (s) s.textContent = stateText(box, done, started, ended);
        box.classList.toggle('hk-meal-controls--done', !!done);
        box.classList.toggle('hk-meal-controls--started', !done && !!started);
        // Legacy hooks kept so planning's existing row styling still applies.
        box.classList.toggle('my-day-hk--done', !!done);
        box.classList.toggle('my-day-hk--started', !done && !!started);
    }

    function clearButtons(box) {
        box.querySelectorAll('.hk-meal-btn, .hk-meal-consume').forEach(function (b) { b.remove(); });
    }

    function showResult(box, msg, bad) {
        var out = box.querySelector('.hk-meal-result');
        if (!out) return;
        out.textContent = msg || '';
        out.classList.toggle('text-danger', !!bad);
    }

    function describe(d) {
        if (d.already) return 'Already logged for today.';
        var bits = [];
        if (d.deducted && d.deducted.length) {
            bits.push('deducted: ' + d.deducted.map(function (x) {
                return x.name + (x.qty !== undefined && x.qty !== null ? ' ' + x.qty + (x.unit ? ' ' + x.unit : '') : '');
            }).join(', '));
        }
        if (d.skipped && d.skipped.length) {
            var why = d.skipped.map(function (x) {
                return x.name + ' (' + (x.reason || 'not deducted') + ')';
            }).join(', ');
            bits.push('not deducted: ' + why);
        }
        return bits.join(' \u00b7 ');
    }

    document.addEventListener('click', function (ev) {
        var btn = ev.target && ev.target.closest && ev.target.closest('.hk-meal-btn');
        if (!btn) return;
        ev.preventDefault();
        var box = btn.closest('.hk-meal-controls');
        if (!box) return;
        var action = btn.getAttribute('data-action') || '';
        if (action !== 'start' && action !== 'stop' && action !== 'done') return;

        var slot = box.getAttribute('data-slot') || '';
        if (!slot) return;
        var endpoint = box.getAttribute('data-endpoint') || '/healthkitchen/slot_log';

        var body = new URLSearchParams();
        body.set('action', action);
        body.set('slot', slot);
        body.set('ajax', '1');
        if (action === 'done') {
            var cb = box.querySelector('.hk-meal-consume-box');
            body.set('consume', cb && cb.checked ? '1' : '0');
        }
        var rid = box.getAttribute('data-recipe-id') || '';
        if (rid && action === 'done') body.set('recipe_id', rid);
        var site = box.getAttribute('data-sitename') || '';
        if (site) body.set('sitename', site);
        var day = box.getAttribute('data-date') || '';
        if (day) body.set('date', day);

        box.querySelectorAll('.hk-meal-btn').forEach(function (b) { b.disabled = true; });
        showResult(box, 'Saving\u2026', false);

        fetch(endpoint, {
            method: 'POST',
            credentials: 'same-origin',
            headers: {
                'Accept': 'application/json',
                'Content-Type': 'application/x-www-form-urlencoded;charset=UTF-8'
            },
            body: body.toString()
        }).then(function (r) {
            return r.json().then(function (d) { return { http: r.status, d: d }; }, function () {
                return { http: r.status, d: { ok: 0, error: r.status === 403 ? 'Request refused (cross-site).' : 'Bad response' } };
            });
        }).then(function (res) {
            var d = res.d || {};
            if (res.http === 403 || !d.ok) {
                box.querySelectorAll('.hk-meal-btn').forEach(function (b) { b.disabled = false; });
                showResult(box, d.error || (res.http === 403 ? 'Request refused (cross-site).' : 'Could not update'), true);
                return;
            }
            var now = hmNow();
            if (action === 'done') {
                var st = box.querySelector('.hk-meal-state');
                var prev = st ? st.textContent.replace(/^Started\s+/, '') : '';
                var started = (box.classList.contains('hk-meal-controls--started') && prev.indexOf(':') !== -1) ? prev : now;
                setState(box, 1, started, now);
                clearButtons(box);
                showResult(box, describe(d), false);
            } else if (action === 'stop') {
                setState(box, 0, now, '');
                var startBtn = box.querySelector('.hk-meal-btn[data-action="start"]');
                if (startBtn) startBtn.disabled = true;
                var stopBtn = btn;
                if (stopBtn) stopBtn.remove();
                showResult(box, '', false);
                box.querySelectorAll('.hk-meal-btn').forEach(function (b) { if (b !== startBtn) b.disabled = false; });
            } else {
                setState(box, 0, now, '');
                showResult(box, '', false);
                box.querySelectorAll('.hk-meal-btn').forEach(function (b) { b.disabled = false; });
                var sb = box.querySelector('.hk-meal-btn[data-action="start"]');
                if (sb) sb.disabled = true;
            }
        }).catch(function (e) {
            box.querySelectorAll('.hk-meal-btn').forEach(function (b) { b.disabled = false; });
            showResult(box, (e && e.message) ? e.message : 'Could not update', true);
        });
    });
}());
