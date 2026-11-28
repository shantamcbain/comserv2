/* My day (all sites): Health Kitchen slot Start/Done via POST /healthkitchen/slot_log.
   Updates the row in place. Does not change the recurring todo (IntakeLog is the source of truth). */
(function () {
    'use strict';

    function label(done, started, ended) {
        if (done) {
            var t = 'Done';
            if (started) t += ' ' + started + (ended ? '-' + ended : '');
            return t;
        }
        if (started) return 'Started ' + started;
        return 'Not started';
    }

    function hmNow() {
        var d = new Date();
        return ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2);
    }

    function applyState(box, done, started, ended) {
        box.classList.toggle('my-day-hk--done', !!done);
        box.classList.toggle('my-day-hk--started', !done && !!started);
        var st = box.querySelector('.my-day-hk-state');
        if (st) st.textContent = label(done, started, ended);
        var buttons = box.querySelectorAll('.my-day-hk-btn');
        if (done) {
            buttons.forEach(function (b) { b.remove(); });
        } else {
            buttons.forEach(function (b) {
                if (b.getAttribute('data-action') === 'start') b.disabled = !!started;
            });
        }
        var err = box.querySelector('.my-day-hk-err');
        if (err) err.remove();
    }

    function showError(box, msg) {
        var err = box.querySelector('.my-day-hk-err');
        if (!err) {
            err = document.createElement('span');
            err.className = 'my-day-hk-err';
            box.appendChild(err);
        }
        err.textContent = msg || 'Could not update';
    }

    document.addEventListener('click', function (ev) {
        var btn = ev.target && ev.target.closest && ev.target.closest('.my-day-hk-btn');
        if (!btn) return;
        ev.preventDefault();
        var box = btn.closest('.my-day-hk');
        if (!box) return;
        var action = btn.getAttribute('data-action') || '';
        var slot = btn.getAttribute('data-slot') || box.getAttribute('data-slot') || '';
        if (!slot || (action !== 'start' && action !== 'done')) return;
        btn.disabled = true;
        var body = new URLSearchParams();
        body.set('action', action);
        body.set('slot', slot);
        body.set('ajax', '1');
        var site = box.getAttribute('data-sitename') || '';
        if (site) body.set('sitename', site);
        fetch('/healthkitchen/slot_log', {
            method: 'POST',
            credentials: 'same-origin',
            headers: {
                'Accept': 'application/json',
                'Content-Type': 'application/x-www-form-urlencoded;charset=UTF-8'
            },
            body: body.toString()
        }).then(function (r) {
            return r.json().then(function (d) {
                return { http: r.status, d: d };
            }, function () {
                return { http: r.status, d: { ok: 0, error: r.status === 403 ? 'Request refused (cross-site).' : 'Bad response' } };
            });
        }).then(function (res) {
            var d = res.d || {};
            if (res.http === 403 || !d.ok) {
                btn.disabled = false;
                showError(box, d.error || (res.http === 403 ? 'Request refused (cross-site).' : 'Could not update'));
                return;
            }
            var now = hmNow();
            if (action === 'done') {
                var started = box.classList.contains('my-day-hk--started')
                    ? (box.querySelector('.my-day-hk-state').textContent.replace(/^Started\s+/, '') || now)
                    : now;
                if (started.indexOf(' ') !== -1) started = now;
                applyState(box, 1, started, now);
            } else {
                applyState(box, 0, now, '');
            }
        }).catch(function (e) {
            btn.disabled = false;
            showError(box, e && e.message ? e.message : 'Could not update');
        });
    });
}());
