/**
 * t/ai2_editor_edit_blocks.test.js  (todo #2924, E4b)
 * SEARCH/REPLACE parsing (code-blocks.js) and hunk matching/diff (edit-hunks.js).
 * Run: node Comserv/t/ai2_editor_edit_blocks.test.js
 */
'use strict';
const path = require('path');
const D = path.join(__dirname, '..', 'root', 'static', 'js', 'ai2editor');
const CB = require(path.join(D, 'code-blocks.js'));
const EH = require(path.join(D, 'edit-hunks.js'));

let failures = 0, n = 0;
function ok(c, m) { n++; if (c) console.log('ok ' + n + ' - ' + m); else { failures++; console.log('not ok ' + n + ' - ' + m); } }
function eq(a, b, m) { const same = JSON.stringify(a) === JSON.stringify(b); ok(same, m + (same ? '' : '  got=' + JSON.stringify(a) + ' want=' + JSON.stringify(b))); }
const F = '```';
const S = '<<<<<<< SEARCH', M = '=======', R = '>>>>>>> REPLACE';
const OPEN = 'lib/Comserv/Open.pm';
function blk(info, body) { return F + info + '\n' + body + '\n' + F + '\n'; }

// ---------------- parseHunks
{
    const r = CB.parseHunks([S, 'a', 'b', M, 'A', 'B', 'C', R].join('\n'));
    eq(r.hunks, [{ path: '', search: 'a\nb\n', replace: 'A\nB\nC\n' }], 'one hunk: whole lines, each ending in a newline');
    eq(r.problems, [], '  no problems');
}
{
    const r = CB.parseHunks([S, 'x', M, R, '', S, 'y', M, 'Y', R].join('\n'));
    eq(r.hunks.map(h => [h.search, h.replace]), [['x\n', ''], ['y\n', 'Y\n']], 'two hunks in one block; an empty REPLACE deletes the lines');
}
{
    const r = CB.parseHunks(['File: lib/A.pm', S, 'a', M, 'b', R, '# File: lib/B.pm', S, 'c', M, 'd', R].join('\n'));
    eq(r.hunks.map(h => h.path), ['lib/A.pm', 'lib/B.pm'], 'a label line before a hunk inside the fence names that hunk\'s file');
}
{
    const r = CB.parseHunks([S, '  indented', '', 'tail  ', M, '\tnew', R].join('\n'));
    eq(r.hunks[0].search, '  indented\n\ntail  \n', 'whitespace, blank lines and trailing spaces are kept exactly');
    eq(r.hunks[0].replace, '\tnew\n', '  tabs kept');
}
{
    const r = CB.parseHunks([S, 'h1', M, 'x', '=======', 'y', R].join('\n'));
    eq(r.hunks[0].replace, 'x\n=======\ny\n', 'a ======= line inside the REPLACE part is content, not a divider');
}
{
    const r = CB.parseHunks(['<<<<<<<  SEARCH  ', 'a', '=========', 'b', '>>>>>>>  REPLACE  '].join('\n'));
    eq(r.hunks.length, 1, 'marker length (5-9) and spacing are tolerated');
}
for (const [name, body] of [
    ['no divider', [S, 'a', R].join('\n')],
    ['not closed', [S, 'a', M, 'b'].join('\n')],
    ['search not closed', [S, 'a'].join('\n')],
    ['empty search', [S, M, 'b', R].join('\n')],
    ['whitespace-only search', [S, '   ', M, 'b', R].join('\n')],
    ['stray divider', ['text', M, 'more'].join('\n')],
]) {
    const r = CB.parseHunks(body);
    ok(r.problems.length >= 1 && r.hunks.length === 0, 'malformed (' + name + '): reported, nothing returned');
}
{
    const r = CB.parseHunks([S, 'one', M, 'two', R, S, 'three', M, 'four'].join('\n'));
    eq(r.hunks.length, 1, 'a good hunk before a cut-off one is still returned');
    ok(r.problems.length === 1, '  and the cut-off one is reported');
}

// ---------------- parse(): edits
{
    const r = CB.parse('Change it:\n' + blk('perl lib/Comserv/Foo.pm', [S, 'a', M, 'b', R].join('\n')), OPEN);
    eq(r.edits.length, 1, 'a labelled edit block -> one edit');
    eq([r.edits[0].path, r.edits[0].search, r.edits[0].replace, r.edits[0].isOpenFile], ['lib/Comserv/Foo.pm', 'a\n', 'b\n', false], '  path/search/replace; not the open file');
    eq(r.targets.length, 0, '  it is NOT also a whole-file target');
    eq(r.unresolved.length, 0, '  nothing unresolved');
}
{
    const r = CB.parse('File: lib/Comserv/Foo.pm\n' + blk('', [S, 'a', M, 'b', R].join('\n')), OPEN);
    eq(r.edits.map(e => e.path), ['lib/Comserv/Foo.pm'], 'label line before the fence names the edit file');
}
{
    const r = CB.parse(blk('perl lib/A.pm', [S, 'a1', M, 'a2', R, S, 'a3', M, 'a4', R].join('\n'))
        + blk('perl lib/B.pm', [S, 'b1', M, 'b2', R].join('\n')), OPEN);
    eq(r.edits.map(e => e.path + '#' + e.hunk), ['lib/A.pm#1', 'lib/A.pm#2', 'lib/B.pm#1'], 'several hunks and files are kept in order with hunk numbers');
}
{
    const r = CB.parse('Here:\n' + blk('perl', [S, 'a', M, 'b', R].join('\n')), OPEN);
    eq(r.edits.map(e => [e.path, e.isOpenFile, e.source]), [[OPEN, true, 'open-file']], 'an unlabelled hunk goes to the open file (the server needs an exact unique match)');
}
{
    const r = CB.parse(blk('perl', [S, 'a', M, 'b', R].join('\n')) + '\n' + blk('perl', [S, 'c', M, 'd', R].join('\n')), OPEN);
    eq(r.edits.length, 2, 'two unlabelled edit blocks both go to the open file');
}
{
    const r = CB.parse('Edit `lib/Other.pm` like this:\n' + blk('perl', [S, 'a', M, 'b', R].join('\n')), OPEN);
    eq(r.edits.length, 0, 'an unlabelled hunk whose lead-in names ANOTHER file is not applied to the open file');
    eq(r.unresolved.length, 1, '  it is reported as unresolved');
    ok(/lib\/Other\.pm/.test(r.unresolved[0].reason), '  and says which file the text mentions');
}
{
    const r = CB.parse(blk('perl', [S, 'a', M, 'b', R].join('\n')), '');
    eq(r.edits.length, 0, 'no open file and no label: unresolved');
    eq(r.unresolved.length, 1, '  one unresolved');
}
{
    const r = CB.parse(blk('perl lib/A.pm', [S, 'a', M, 'b', R].join('\n')) + blk('perl lib/A.pm', 'package A;\n1;'), OPEN);
    eq(r.edits.length, 0, 'whole-file block + hunks for the same file: ambiguous');
    eq(r.targets.length, 0, '  neither is applied');
    eq(r.unresolved.length, 2, '  both are reported');
}
{
    const r = CB.parse(blk('perl lib/A.pm', [S, 'a', M, 'b', R].join('\n')) + blk('html root/n.tt', '<p>new</p>'), OPEN);
    eq([r.edits.length, r.targets.length], [1, 1], 'hunks for one file and a whole new file for another coexist');
    eq(r.targets[0].path, 'root/n.tt', '  the whole-file block keeps its own path');
}
{
    const r = CB.parse(blk('perl', [S, 'a', M, 'b', R].join('\n')) + blk('perl', 'package X;\n1;'), OPEN);
    eq(r.targets.length, 0, 'an unlabelled whole-file block next to an edit block is not guessed');
    eq(r.unresolved.length, 1, '  it is unresolved');
    eq(r.edits.length, 1, '  the hunk still goes to the open file');
}
{
    const text = 'x\n' + F + 'perl lib/A.pm\n' + [S, 'a', M, 'b'].join('\n');   // reply cut off mid-hunk
    const r = CB.parse(text, OPEN);
    eq(r.edits.length, 0, 'a cut-off block yields no edits');
    ok(r.skipped.length === 1 && /cut off/.test(r.skipped[0].reason), '  and is reported as cut off');
}
{
    const r = CB.parse(blk('perl lib/A.pm', [S, 'a', M, 'b'].join('\n')), OPEN);
    eq(r.edits.length, 0, 'a closed fence with an unclosed hunk yields no edit');
    ok(r.skipped.some(k => /not closed/.test(k.reason)), '  and says the hunk is not closed');
}
{
    const r = CB.parse(blk('perl ../../etc/x.pm', [S, 'a', M, 'b', R].join('\n')), OPEN);
    eq(r.edits.map(e => e.path), [OPEN], 'a ../ label is not trusted as a path (falls back to the rules above)');
}
{
    const r = CB.parse('plain text with no code', OPEN);
    eq([r.edits, r.targets, r.unresolved, r.skipped], [[], [], [], []], 'no code: all lists empty (edits is always present)');
}
{   // a normal whole-file reply is unchanged by the edit support
    const r = CB.parse(blk('perl lib/Comserv/Foo.pm', 'package Foo;\n1;'), OPEN);
    eq([r.targets.length, r.edits.length], [1, 0], 'whole-file block still parses as before');
}

// ---------------- edit-hunks: locate / applyOne
const FILE = 'sub a {\n    return 1;\n}\n\nsub b {\n    return 1;\n}\n\nsub c { 3 }\n';
{
    const r = EH.locate(FILE, 'sub c { 3 }\n');
    ok(r.ok && r.line === 9, 'unique match: ok, with its line number');
    const o = EH.applyOne(FILE, 'sub c { 3 }\n', 'sub c { 4 }\n');
    eq(o.text, FILE.replace('sub c { 3 }', 'sub c { 4 }'), 'applyOne replaces only that text');
}
{
    const r = EH.locate(FILE, '    return 1;\n');
    ok(!r.ok && r.code === 'ambiguous' && r.count === 2, 'two matches: ambiguous, with the count');
    ok(/lines 2, 6/.test(r.reason), '  and the lines');
    const o = EH.applyOne(FILE, 'sub a {\n    return 1;\n', 'sub a {\n    return 2;\n');
    ok(o.ok && /return 2/.test(o.text) && /sub b \{\n    return 1;/.test(o.text), 'more context makes it unique');
}
{
    const r = EH.locate(FILE, 'sub zzz {\n');
    ok(!r.ok && r.code === 'no_match', 'no match');
    ok(!/zzz/.test(r.reason), '  the reason does not echo the search text');
    const r2 = EH.locate(FILE, 'sub b {\n    return 99;\n');
    ok(!r2.ok && /first line exists at line 5/.test(r2.reason), 'near miss names the line of the first matching line');
    const r3 = EH.locate('a\n  b  \nc\n', 'a\n  b\nc\n');
    ok(!r3.ok && r3.code === 'whitespace' && /trailing/.test(r3.reason), 'trailing-space near miss is named');
    const r4 = EH.locate('a\n    b\nc\n', 'a\n  b\nc\n');
    ok(!r4.ok && r4.code === 'whitespace' && /indentation/.test(r4.reason), 'indentation near miss is named');
}
{
    ok(EH.locate(FILE, 'eturn 1;\n').code === 'partial_line', 'a SEARCH that starts inside a line is refused');
    ok(EH.locate(FILE, '').code === 'empty_search', 'empty SEARCH refused');
    ok(EH.locate(FILE, '  \n').code === 'empty_search', 'whitespace-only SEARCH refused');
    ok(EH.applyOne(FILE, 'sub c { 3 }\n', 'sub c { 3 }\n').code === 'no_change', 'identical replacement refused');
    const e = EH.applyOne('x\ny\nlast', 'last\n', 'final\n');
    eq(e.text, 'x\ny\nfinal', 'unterminated last line matches a "line\\n" hunk and stays unterminated');
    const c = EH.applyOne('a\r\nb\r\nc\r\n', 'b\n', 'B1\nB2\n');
    eq(c.text, 'a\r\nB1\r\nB2\r\nc\r\n', 'CRLF file: line endings preserved');
    eq(EH.applyOne('abc\nline 1\nline 10\n', 'line 1\n', 'one\n').text, 'abc\none\nline 10\n', '"line 1" does not match inside "line 10"');
}

// ---------------- edit-hunks: diff
{
    const d = EH.diffLines('a\nb\nc\n', 'a\nB\nc\nd\n');
    eq(d.map(x => x.t + x.s), [' a', '-b', '+B', ' c', '+d'], 'real line diff: unchanged lines are context, changes are -/+');
    eq(EH.summarize('a\nb\nc\n', 'a\nB\nc\nd\n'), { removed: 1, added: 2 }, 'summarize counts removed/added');
    eq(EH.diffLines('x\n', '').map(x => x.t + x.s), ['-x'], 'deletion');
    eq(EH.diffLines('', 'x\n').map(x => x.t + x.s), ['+x'], 'insertion');
    eq(EH.diffLines('a\n', 'a\n').map(x => x.t + x.s), [' a'], 'identical');
    const big = Array.from({ length: 3000 }, (_, i) => 'l' + i).join('\n') + '\n';
    const bd = EH.diffLines(big, big.replace('l5\n', 'five\n'));
    ok(bd.length >= 3000, 'a very large hunk falls back to remove-all/add-all without hanging');
}

console.log('1..' + n);
if (failures) { console.log(failures + ' FAILED'); process.exit(1); }
console.log('all passed');
