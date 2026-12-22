// static/js/ai2editor/code-blocks.js
// AI Editor: work out which FILE each fenced code block in an AI reply is for
// (todo #2924, E3). Pure functions, no DOM, so it is unit-tested under node
// (t/ai2_editor_code_blocks.test.js) and loaded in the browser before chat.js.
//
// A block's target path comes from, in this order:
//   1. its fence info string:  ```perl lib/Foo.pm   ```lib/Foo.pm
//                              ```perl title="lib/Foo.pm"   ```perl:lib/Foo.pm
//   2. a "File: path" line (or a line that is only a path) just before the fence
//   3. a path comment on the first line of the block:  # File: lib/Foo.pm
//
// A block that names no file is applied to the open file ONLY when it is the
// single file-like block in the reply and nothing near it points at another
// file. Anything else is returned as `unresolved` so the UI asks instead of
// overwriting the open file.
//
// SEARCH/REPLACE edit blocks (todo #2924, E4b): a fenced block holding
//     <<<<<<< SEARCH / exact current lines / ======= / new lines / >>>>>>> REPLACE
// is a change-only edit, not a whole file. Each hunk becomes an `edits` entry
// {path, search, replace}; the path is found the same way as above (fence info,
// a label line before the fence, or a label/path line just before the hunk
// inside the fence). A hunk that names no file goes to the open file - safe
// because the server only applies a hunk whose SEARCH matches that file exactly
// once - unless the text above it names a different file.
(function (root, factory) {
    if (typeof module === 'object' && module.exports) module.exports = factory();
    else root.AI2CodeBlocks = factory();
})(typeof window !== 'undefined' ? window : this, function () {
    'use strict';

    var NOT_FILE_LANGS = /^(bash|sh|shell|zsh|console|terminal|text|txt|output|log|plaintext|cmd|powershell|ps1|shell-session|sh-session)$/i;
    var PATCH_LANGS = /^(diff|patch|udiff)$/i;
    var BARE_NAMES = /^(Makefile|Dockerfile|Rakefile|Gemfile|cpanfile|Procfile)$/;
    var KEY_RE = /^(?:title|file|filename|path|name)=["']?([^"']+?)["']?$/i;

    // Returns a clean app-relative path, or '' when the text is not a safe,
    // plain relative path. The server re-validates everything; this only
    // decides whether a label looks like a file at all.
    function normPath(raw) {
        if (raw === undefined || raw === null) return '';
        var p = String(raw).trim();
        p = p.replace(/^[`'"*(\[]+|[`'"*)\]:,;]+$/g, '').trim();
        p = p.replace(/\\/g, '/').replace(/^\.\//, '').replace(/^Comserv\//, '');
        if (!p || p.length > 300) return '';
        if (/^[\/~]/.test(p) || /^[A-Za-z]:/.test(p)) return '';
        if (/(^|\/)\.\.(\/|$)/.test(p)) return '';
        if (!/^[A-Za-z0-9_.@+\-\/]+$/.test(p)) return '';
        if (/\/\/|\/$/.test(p)) return '';
        var base = p.split('/').pop();
        if (!/\.[A-Za-z0-9]{1,8}$/.test(base) && !BARE_NAMES.test(base)) return '';
        if (/^\.+$/.test(base)) return '';
        return p;
    }

    function samePath(a, b) {
        var x = normPath(a), y = normPath(b);
        return !!x && !!y && x.toLowerCase() === y.toLowerCase();
    }

    // Path (if any) named in a fence info string, after the language word.
    function pathFromInfo(info) {
        var s = String(info || '').trim();
        if (!s) return '';
        var toks = s.split(/\s+/);
        for (var i = 0; i < toks.length; i++) {
            var t = toks[i].replace(/[{}]/g, '');
            var kv = KEY_RE.exec(t);
            if (kv) { var kp = normPath(kv[1]); if (kp) return kp; continue; }
            var parts = t.split(/[:,]/);   // perl:lib/Foo.pm
            for (var j = parts.length - 1; j >= 0; j--) {
                var np = normPath(parts[j]);
                if (np) return np;
            }
        }
        return '';
    }

    function langFromInfo(info) {
        var s = String(info || '').trim();
        if (!s) return '';
        var first = s.split(/\s+/)[0].replace(/[{}]/g, '');
        first = first.split(/[:,=]/)[0];
        return normPath(first) && first.indexOf('/') !== -1 ? '' : first;
    }

    var LABEL_LINE = /^\s*(?:#{1,6}\s*|>\s*|[-*]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*(?:file(?:name)?|path|target)\s*(?:\*\*|__)?\s*[:=\-]\s*(?:\*\*|__)?\s*(.+?)\s*$/i;
    var PATH_ONLY_LINE = /^\s*(?:#{1,6}\s*|>\s*|[-*]\s+|\d+[.)]\s+)?(?:\*\*|__)?`?([A-Za-z0-9_.@+\-\/]+)`?(?:\*\*|__)?:?\s*$/;

    function pathFromLineBefore(line) {
        if (line === undefined || line === null) return '';
        var m = LABEL_LINE.exec(line);
        if (m) { var p = normPath(m[1].replace(/\s*\(.*$/, '')); if (p) return p; }
        m = PATH_ONLY_LINE.exec(line);
        if (m) return normPath(m[1]);
        return '';
    }

    // Other file paths mentioned in a prose line, e.g. "Update `lib/Foo.pm`:".
    function mentionedPaths(line) {
        var out = [];
        var re = /[`'"(]?([A-Za-z0-9_.@+\-]+(?:\/[A-Za-z0-9_.@+\-]+)+)[`'")]?/g, m;
        while ((m = re.exec(String(line || ''))) !== null) {
            var p = normPath(m[1]);
            if (p && out.indexOf(p) === -1) out.push(p);
        }
        return out;
    }

    var COMMENT_LABEL = /^\s*(?:#|\/\/|--|;|\/\*+|<!--|%|\*)\s*(?:file(?:name)?|path)\s*[:=]\s*(\S+?)\s*(?:\*\/|-->)?\s*$/i;
    var COMMENT_PATH = /^\s*(?:#|\/\/|\/\*+|<!--)\s*([A-Za-z0-9_.@+\-]+(?:\/[A-Za-z0-9_.@+\-]+)+)\s*(?:\*\/|-->)?\s*$/;

    // Returns { path, strip } for a first-line path comment. Only an explicit
    // "File:"/"Path:" label is stripped from the code; a bare path comment is
    // kept because it may be a real header of the file.
    function pathFromFirstLine(code) {
        var nl = code.indexOf('\n');
        var first = nl === -1 ? code : code.slice(0, nl);
        var m = COMMENT_LABEL.exec(first);
        if (m) { var p = normPath(m[1]); if (p) return { path: p, strip: true }; }
        m = COMMENT_PATH.exec(first);
        if (m) { var q = normPath(m[1]); if (q) return { path: q, strip: false }; }
        return { path: '', strip: false };
    }

    // Split an AI reply into fenced blocks. An unclosed fence (the reply was
    // cut off) is returned with truncated=true and must never be applied.
    function scanBlocks(text) {
        var lines = String(text || '').replace(/\r\n?/g, '\n').split('\n');
        var blocks = [];
        var i = 0;
        while (i < lines.length) {
            var open = /^\s{0,3}(`{3,}|~{3,})\s*([^`]*)$/.exec(lines[i]);
            if (!open) { i++; continue; }
            var fence = open[1], info = open[2] || '';
            var before = i > 0 ? lines[i - 1] : '';
            if (before.trim() === '' && i > 1) before = lines[i - 2];
            var body = [], closed = false, j = i + 1;
            var closeRe = new RegExp('^\\s{0,3}' + (fence.charAt(0) === '`' ? '`' : '~') + '{' + fence.length + ',}\\s*$');
            for (; j < lines.length; j++) {
                if (closeRe.test(lines[j])) { closed = true; break; }
                body.push(lines[j]);
            }
            blocks.push({ info: info, before: before, code: body.join('\n'), truncated: !closed });
            i = closed ? j + 1 : lines.length;
        }
        return blocks;
    }

    var HUNK_OPEN = /^<{5,9}\s*SEARCH\s*$/;
    // Models often write <<<<<<< REPLACE where the contract says =======.
    var HUNK_MID = /^(?:={5,9}\s*|<{5,9}\s*REPLACE\s*)$/;
    var HUNK_CLOSE = /^>{5,9}\s*REPLACE\s*$/;

    function hasHunkMarkers(code) {
        return /^<{5,9}\s*SEARCH\s*$/m.test(String(code || '')) || /^>{5,9}\s*REPLACE\s*$/m.test(String(code || ''));
    }

    // Parse the hunks inside one fenced block.
    // -> { hunks: [{ path, search, replace }], problems: ['reason', ...] }
    // search/replace are whole lines, each ending in "\n" (replace '' when the
    // REPLACE part is empty = delete the lines).
    function parseHunks(code) {
        var lines = String(code || '').replace(/\r\n?/g, '\n').split('\n');
        var out = { hunks: [], problems: [] };
        var state = 0, sLines = [], rLines = [], label = '', lastLabel = '';
        for (var i = 0; i < lines.length; i++) {
            var ln = lines[i];
            if (state === 0) {
                if (HUNK_OPEN.test(ln)) { state = 1; sLines = []; rLines = []; label = lastLabel; continue; }
                if (HUNK_MID.test(ln) || HUNK_CLOSE.test(ln)) { out.problems.push('a stray ' + (HUNK_MID.test(ln) ? '=======' : '>>>>>>> REPLACE') + ' marker outside a hunk'); continue; }
                if (ln.trim() !== '') {
                    var fileTag = /\[FILE:\s*([^\]]+)\]/.exec(ln);
                    var tagged = fileTag ? normPath(String(fileTag[1]).replace(/:\d.*$/, '').trim()) : '';
                    var lp = tagged || pathFromLineBefore(ln) || pathFromFirstLine(ln).path;
                    // A prose line between hunks is not a path. Clear the
                    // carried label so the next file is not inherited.
                    lastLabel = lp || '';
                }
                continue;
            }
            if (state === 1) {
                if (HUNK_MID.test(ln)) { state = 2; continue; }
                if (HUNK_OPEN.test(ln) || HUNK_CLOSE.test(ln)) { out.problems.push('a hunk has no ======= divider'); state = 0; continue; }
                sLines.push(ln);
                continue;
            }
            if (HUNK_CLOSE.test(ln)) {
                if (!sLines.length || !sLines.join('\n').trim()) {
                    out.problems.push('a hunk has an empty SEARCH part (to create a file, give the whole file instead)');
                } else {
                    out.hunks.push({
                        path: label,
                        search: sLines.join('\n') + '\n',
                        replace: rLines.length ? rLines.join('\n') + '\n' : ''
                    });
                }
                state = 0; label = '';
                continue;
            }
            if (HUNK_OPEN.test(ln)) {
                // A later SEARCH with no replacement lines is a truncated hunk.
                // Do not push it: an empty replace would delete the matched text.
                if (sLines.length && sLines.join('\n').trim() && rLines.length) {
                    out.hunks.push({
                        path: label,
                        search: sLines.join('\n') + '\n',
                        replace: rLines.join('\n') + '\n'
                    });
                } else {
                    out.problems.push('a hunk is missing its >>>>>>> REPLACE end');
                }
                state = 1; sLines = []; rLines = []; label = lastLabel;
                continue;
            }
            rLines.push(ln);
        }
        if (state !== 0) out.problems.push('the last hunk is not closed (no >>>>>>> REPLACE)');
        return out;
    }

    // parse(text, openPath) ->
    //   { targets:    [{ path, code, lang, source, isOpenFile }],
    //     unresolved: [{ code, lang, reason }],
    //     edits:      [{ path, search, replace, lang, source, isOpenFile, hunk }]   // SEARCH/REPLACE hunks (E4b)
    //     skipped:    [{ lang, reason }]   // patches, shell commands, cut-off blocks
    //   }
    function parse(text, openPath) {
        var out = { targets: [], unresolved: [], skipped: [], edits: [] };
        var blocks = scanBlocks(text);
        var cands = [];
        var editCands = [];   // hunks from SEARCH/REPLACE blocks
        blocks.forEach(function (b, idx) {
            var lang = langFromInfo(b.info);
            var path = pathFromInfo(b.info);
            var source = path ? 'fence' : '';
            var code = b.code;
            if (b.truncated) {
                out.skipped.push({ lang: lang, path: path, reason: 'cut off (the reply ended inside this code block)' });
                return;
            }
            if (!path) { path = pathFromLineBefore(b.before); if (path) source = 'label-line'; }
            if (hasHunkMarkers(code)) {
                var ph = parseHunks(code);
                ph.problems.forEach(function (pr) { out.skipped.push({ lang: lang, path: path, reason: 'SEARCH/REPLACE block not applied: ' + pr }); });
                ph.hunks.forEach(function (h, hi) {
                    editCands.push({ idx: idx, lang: lang, path: h.path || path, source: h.path ? 'hunk-label' : (source || ''),
                        search: h.search, replace: h.replace, before: b.before, hunk: hi + 1 });
                });
                return;
            }
            if (!path) {
                var fl = pathFromFirstLine(code);
                if (fl.path) {
                    path = fl.path; source = 'first-line';
                    if (fl.strip) code = code.slice(code.indexOf('\n') === -1 ? code.length : code.indexOf('\n') + 1);
                }
            }
            if (PATCH_LANGS.test(lang)) {
                out.skipped.push({ lang: lang, path: path, reason: 'a diff/patch, not whole-file content' });
                return;
            }
            if (!path && NOT_FILE_LANGS.test(lang)) {
                out.skipped.push({ lang: lang, reason: 'a shell command/output, not file content' });
                return;
            }
            if (!code.trim()) { out.skipped.push({ lang: lang, path: path, reason: 'empty' }); return; }
            cands.push({ idx: idx, lang: lang, path: path, source: source, code: code, before: b.before });
        });

        // Hunks are often written in the reply itself, not inside a fence.
        if (!editCands.length && hasHunkMarkers(text)) {
            var raw = parseHunks(text);
            raw.problems.forEach(function (pr) {
                out.skipped.push({ lang: '', path: '', reason: 'SEARCH/REPLACE block not applied: ' + pr });
            });
            raw.hunks.forEach(function (h, hi) {
                editCands.push({ idx: -1, lang: '', path: h.path, source: h.path ? 'hunk-label' : '',
                    search: h.search, replace: h.replace, before: '', hunk: hi + 1 });
            });
        }

        var named = {};
        cands.forEach(function (c) { if (c.path) { var k = c.path.toLowerCase(); named[k] = (named[k] || 0) + 1; } });

        // SEARCH/REPLACE hunks (E4b). Never mix a whole-file block and hunks for the same file.
        var editPaths = {};
        editCands.forEach(function (e) { if (e.path) editPaths[e.path.toLowerCase()] = true; });
        var editBlocks = {};
        editCands.forEach(function (e) { editBlocks[e.idx] = true; });
        var editBlockCount = Object.keys(editBlocks).length;
        editCands.forEach(function (e) {
            var path = e.path;
            if (!path && normPath(openPath)) {
                var near = mentionedPaths(e.before).filter(function (p) { return !samePath(p, openPath); });
                if (near.length && !mentionedPaths(e.before).some(function (p) { return samePath(p, openPath); })) {
                    out.unresolved.push({ lang: e.lang, hunk: true, reason: 'the text above an edit mentions ' + near[0] + ', not the open file' });
                    return;
                }
                path = normPath(openPath);
                e.source = 'open-file';
            }
            if (!path) {
                out.unresolved.push({ lang: e.lang, hunk: true, reason: 'an edit hunk does not say which file it is for and no file is open' });
                return;
            }
            if (named[path.toLowerCase()]) {
                out.unresolved.push({ lang: e.lang, hunk: true, path: path,
                    reason: 'the reply has both a whole-file block and edit hunks for ' + path + ' (unclear which to use)' });
                return;
            }
            out.edits.push({ path: path, search: e.search, replace: e.replace, lang: e.lang, source: e.source,
                isOpenFile: samePath(path, openPath), hunk: e.hunk });
        });
        // A whole-file block for a file that also has hunks is ambiguous too.
        var totalBlocks = cands.length + editBlockCount;

        cands.forEach(function (c) {
            if (c.path && editPaths[c.path.toLowerCase()]) {
                out.unresolved.push({ code: c.code, lang: c.lang, path: c.path,
                    reason: 'the reply has both a whole-file block and edit hunks for ' + c.path + ' (unclear which to use)' });
                return;
            }
            if (c.path) {
                if (named[c.path.toLowerCase()] > 1) {
                    out.unresolved.push({ code: c.code, lang: c.lang, path: c.path,
                        reason: 'several blocks are labelled ' + c.path + ' (it is unclear which is the whole file)' });
                    return;
                }
                out.targets.push({ path: c.path, code: c.code, lang: c.lang, source: c.source,
                    isOpenFile: samePath(c.path, openPath) });
                return;
            }
            if (totalBlocks === 1 && normPath(openPath)) {
                var near = mentionedPaths(c.before).filter(function (p) { return !samePath(p, openPath); });
                if (near.length && !mentionedPaths(c.before).some(function (p) { return samePath(p, openPath); })) {
                    out.unresolved.push({ code: c.code, lang: c.lang,
                        reason: 'the text above it mentions ' + near[0] + ', not the open file' });
                    return;
                }
                out.targets.push({ path: normPath(openPath), code: c.code, lang: c.lang, source: 'sole-block', isOpenFile: true });
                return;
            }
            out.unresolved.push({ code: c.code, lang: c.lang,
                reason: totalBlocks > 1 ? 'the reply has several code blocks and this one does not say which file it is for'
                                          : 'no file is open and the block does not name one' });
        });
        return out;
    }

    return { parse: parse, parseHunks: parseHunks, normPath: normPath, samePath: samePath, scanBlocks: scanBlocks };
});
