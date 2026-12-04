// static/js/ai2editor/content-guard.js
// AI Editor: warn BEFORE Approve about three things in a suggested file
// (todo #2924: E4 elision + shrink, E7 TLS off). The server runs the same
// checks in Comserv::Util::EditorFile::check_content and is the authority;
// this only lets the pane warn early. Pure functions, unit-tested under node
// (t/ai2_editor_content_guard.test.js).
(function (root, factory) {
    if (typeof module === 'object' && module.exports) module.exports = factory();
    else root.AI2ContentGuard = factory();
})(typeof window !== 'undefined' ? window : this, function () {
    'use strict';

    var SHRINK_MIN_LINES = 10;
    var SHRINK_MAX_LOSS = 0.30;

    var ELISION = [
        /^\s*(?:(?:#|\/\/|\/\*+|<!--|--|;|%)\s*)?(?:\.{3}|\u2026|\[\.{3}\]|\(\.{3}\))\s*(?:\*\/|-->)?\s*$/,
        /^\s*(?:#|\/\/|\/\*+|<!--|--|\*)\s*.*(?:\.{3}|\u2026).*\b(?:rest|remaining|existing|unchanged|same|omitted|truncated|previous|snip|elided|other)\b/i,
        /^\s*(?:#|\/\/|\/\*+|<!--|--)\s*(?:\.{3}\s*)?(?:rest\s+of|remaining|existing|previous|unchanged|other|same\s+as)\b.{0,60}\b(?:code|file|content|methods?|subs?|functions?|lines?|template|section|page|unchanged|here|before|above|below)\b/i
    ];

    var TLS = [
        [/verify_hostname\s*(?:=>|=)\s*(?:0\b|'0'|"0"|undef\b|false\b)/ig, 'verify_hostname is turned off'],
        [/SSL_verify_mode\s*(?:=>|=)\s*(?:0x0+\b|0\b|\S*SSL_VERIFY_NONE\b)/ig, 'SSL_verify_mode is turned off'],
        [/\bSSL_VERIFY_NONE\b/g, 'SSL_VERIFY_NONE is used'],
        [/PERL_LWP_SSL_VERIFY_HOSTNAME\W{0,4}(?:=>|=)\s*(?:0\b|'0'|"0")/g, 'PERL_LWP_SSL_VERIFY_HOSTNAME=0'],
        [/rejectUnauthorized\s*:\s*false/g, 'rejectUnauthorized: false'],
        [/NODE_TLS_REJECT_UNAUTHORIZED\W{0,4}(?:=|:)\s*['"]?0/g, 'NODE_TLS_REJECT_UNAUTHORIZED=0'],
        [/(?:^|[\s;&|`(])curl\b[^\n]*?\s(?:-[A-Za-z]*k[A-Za-z]*(?=\s|$)|--insecure\b)/gm, 'curl -k / --insecure'],
        [/--no-check-certificate\b/g, '--no-check-certificate'],
        [/\bverify\s*=\s*False\b/g, 'verify=False'],
        [/InsecureSkipVerify\s*:\s*true/ig, 'InsecureSkipVerify: true'],
        [/CURLOPT_SSL_VERIFY(?:PEER|HOST)\b[^\n]{0,20}?(?:=>|,|=)\s*(?:0\b|false\b)/ig, 'CURLOPT_SSL_VERIFY* disabled'],
        [/\bssl_verify(?:_server|_peer)?\s*(?:=>|=)\s*0\b/ig, 'ssl_verify disabled']
    ];

    function count(re, text) {
        var m = String(text || '').match(re);
        return m ? m.length : 0;
    }

    function tlsFindings(oldText, newText) {
        var hits = [];
        TLS.forEach(function (p) {
            var n = count(p[0], newText);
            if (n && n > count(p[0], oldText)) hits.push(p[1]);
        });
        return hits;
    }

    function elisionFindings(oldText, newText) {
        var had = {};
        String(oldText || '').split('\n').forEach(function (l) { had[l] = true; });
        var hits = [];
        String(newText || '').split('\n').forEach(function (line) {
            if (had[line]) return;
            for (var i = 0; i < ELISION.length; i++) {
                if (ELISION[i].test(line)) { hits.push(line.trim().slice(0, 80)); break; }
            }
        });
        return hits;
    }

    function lines(text) {
        var a = String(text || '').split('\n');
        if (a.length && a[a.length - 1] === '') a.pop();
        return a;
    }

    function shrinkFindings(oldText, newText) {
        if (oldText === undefined || oldText === null || oldText === '') return [];
        var o = lines(oldText), n = lines(newText);
        if (o.length < SHRINK_MIN_LINES) return [];
        var why = [];
        if (n.length < o.length * (1 - SHRINK_MAX_LOSS)) {
            why.push('the file would shrink from ' + o.length + ' to ' + n.length + ' lines ('
                + Math.round(100 * (o.length - n.length) / o.length) + '% fewer)');
        }
        var head = o.slice(0, 8).filter(function (l) { return /\S/.test(l); }).slice(0, 3);
        var top = {};
        n.slice(0, 10).forEach(function (l) { top[l] = true; });
        if (head.length && !head.some(function (l) { return top[l]; })) {
            why.push('the first lines of the file (its header) would be removed');
        }
        return why;
    }

    // scan(oldText|null, newText) -> { elision: [], tls: [], shrink: [] }
    function scan(oldText, newText) {
        return {
            elision: elisionFindings(oldText, newText),
            tls: tlsFindings(oldText, newText),
            shrink: shrinkFindings(oldText, newText)
        };
    }

    return { scan: scan, tlsFindings: tlsFindings, elisionFindings: elisionFindings, shrinkFindings: shrinkFindings };
});
