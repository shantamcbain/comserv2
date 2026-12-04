// static/js/ai2editor/edit-hunks.js
// AI Editor: SEARCH/REPLACE hunks (todo #2924, E4b). Pure functions, no DOM,
// unit-tested under node (t/ai2_editor_edit_hunks.test.js), loaded before chat.js.
//
//   locate(text, search)        -> { ok, start, end, line } | { ok:false, code, reason }
//   applyOne(text, search, replace) -> { ok, text, line } | { ok:false, code, reason }
//   diffLines(search, replace)  -> [{ t: ' ' | '-' | '+', s: 'line' }]  (real line diff)
//   summarize(search, replace)  -> { removed, added }
//
// locate() follows the server (Comserv::Util::EditorEdits): the SEARCH text must
// match the file exactly once, on whole lines. The server stays the authority;
// this only lets the pane show "will not apply" before Approve.
(function (root, factory) {
    if (typeof module === 'object' && module.exports) module.exports = factory();
    else root.AI2EditHunks = factory();
})(typeof window !== 'undefined' ? window : this, function () {
    'use strict';

    function lineNo(text, pos) {
        var n = 1, i = -1;
        while ((i = text.indexOf('\n', i + 1)) !== -1 && i < pos) n++;
        return n;
    }

    function allIndexes(text, s) {
        var out = [], from = 0, i;
        while ((i = text.indexOf(s, from)) !== -1) { out.push(i); from = i + 1; }
        return out;
    }

    function locate(text, search, replace) {
        text = String(text === undefined || text === null ? '' : text);
        search = String(search === undefined || search === null ? '' : search);
        replace = String(replace === undefined || replace === null ? '' : replace);
        if (!search.length) return { ok: false, code: 'empty_search', reason: 'SEARCH text is empty' };
        if (!/\S/.test(search)) return { ok: false, code: 'empty_search', reason: 'SEARCH is only whitespace; include some real lines to anchor the change' };

        var crlf = /\r\n/.test(text) && !/(^|[^\r])\n/.test(text);
        if (crlf) { search = search.replace(/\r?\n/g, '\r\n'); replace = replace.replace(/\r?\n/g, '\r\n'); }

        var cands = [[search, replace, false]];
        if (/\n$/.test(search) && !/\n$/.test(text)) {
            cands.push([search.replace(/\r?\n$/, ''), replace.replace(/\r?\n$/, ''), true]);
        }
        var partial = false;
        for (var k = 0; k < cands.length; k++) {
            var s = cands[k][0], r = cands[k][1], eof = cands[k][2];
            if (!s.length) continue;
            var all = allIndexes(text, s), ok = [];
            all.forEach(function (i) {
                var e = i + s.length;
                if (!(i === 0 || text.charAt(i - 1) === '\n')) return;
                if (!(e === text.length || s.charAt(s.length - 1) === '\n' || text.charAt(e) === '\n' || text.charAt(e) === '\r')) return;
                if (eof && e !== text.length) return;
                ok.push(i);
            });
            if (ok.length === 1) return { ok: true, start: ok[0], end: ok[0] + s.length, line: lineNo(text, ok[0]), replace: r };
            if (ok.length > 1) {
                var lines = ok.slice(0, 5).map(function (i) { return lineNo(text, i); });
                return { ok: false, code: 'ambiguous', count: ok.length, line: lines[0],
                    reason: 'SEARCH matches ' + ok.length + ' places (lines ' + lines.join(', ') + (ok.length > 5 ? ', ...' : '')
                          + '); add more surrounding lines so it matches exactly once' };
            }
            if (all.length) partial = true;
        }
        if (partial) return { ok: false, code: 'partial_line', reason: 'SEARCH matches only part of a line; a hunk must be whole lines' };

        var loose = function (t) { return t.replace(/[ \t]+(?=\r?\n|$)/g, '').replace(/\r\n/g, '\n'); };
        if (loose(text).indexOf(loose(search)) !== -1) {
            return { ok: false, code: 'whitespace', reason: 'SEARCH not found, but it matches when trailing spaces/tabs are ignored; copy the lines exactly as they are in the file' };
        }
        var norm = function (t) { return t.replace(/\r\n/g, '\n').replace(/[ \t]+/g, ' ').replace(/^ /gm, '').replace(/ $/gm, ''); };
        if (norm(text).indexOf(norm(search)) !== -1) {
            return { ok: false, code: 'whitespace', reason: 'SEARCH not found, but it matches when indentation/spacing is ignored; copy the lines exactly as they are in the file' };
        }
        var first = search.split(/\r?\n/).filter(function (l) { return /\S/.test(l); })[0];
        if (first) {
            first = first.trim();
            var at = text.indexOf(first);
            if (at !== -1) {
                return { ok: false, code: 'no_match', line: lineNo(text, at),
                    reason: 'SEARCH not found: its first line exists at line ' + lineNo(text, at) + ' but the following lines differ; re-read the file and copy the lines exactly' };
            }
        }
        return { ok: false, code: 'no_match', reason: 'SEARCH not found in the file; re-read the file and copy the lines exactly' };
    }

    function applyOne(text, search, replace) {
        var loc = locate(text, search, replace);
        if (!loc.ok) return loc;
        text = String(text);
        var out = text.slice(0, loc.start) + loc.replace + text.slice(loc.end);
        if (out === text) return { ok: false, code: 'no_change', reason: 'replacement is identical to the existing text' };
        return { ok: true, text: out, line: loc.line };
    }

    function splitLines(t) {
        t = String(t === undefined || t === null ? '' : t).replace(/\r\n/g, '\n');
        if (t === '') return [];
        if (t.charAt(t.length - 1) === '\n') t = t.slice(0, -1);
        return t.split('\n');
    }

    var MAX_CELLS = 4000000;

    // Line diff via longest common subsequence; unchanged lines are context.
    function diffLines(search, replace) {
        var a = splitLines(search), b = splitLines(replace), n = a.length, m = b.length, out = [], i, j;
        if (n * m > MAX_CELLS) {
            a.forEach(function (s) { out.push({ t: '-', s: s }); });
            b.forEach(function (s) { out.push({ t: '+', s: s }); });
            return out;
        }
        var L = [];
        for (i = 0; i <= n; i++) { L.push(new Array(m + 1)); for (j = 0; j <= m; j++) L[i][j] = 0; }
        for (i = n - 1; i >= 0; i--) {
            for (j = m - 1; j >= 0; j--) {
                L[i][j] = a[i] === b[j] ? L[i + 1][j + 1] + 1 : Math.max(L[i + 1][j], L[i][j + 1]);
            }
        }
        i = 0; j = 0;
        while (i < n && j < m) {
            if (a[i] === b[j]) { out.push({ t: ' ', s: a[i] }); i++; j++; }
            else if (L[i + 1][j] >= L[i][j + 1]) { out.push({ t: '-', s: a[i] }); i++; }
            else { out.push({ t: '+', s: b[j] }); j++; }
        }
        while (i < n) { out.push({ t: '-', s: a[i++] }); }
        while (j < m) { out.push({ t: '+', s: b[j++] }); }
        return out;
    }

    function summarize(search, replace) {
        var d = diffLines(search, replace), r = 0, a = 0;
        d.forEach(function (x) { if (x.t === '-') r++; else if (x.t === '+') a++; });
        return { removed: r, added: a };
    }

    return { locate: locate, applyOne: applyOne, diffLines: diffLines, summarize: summarize, splitLines: splitLines };
});
