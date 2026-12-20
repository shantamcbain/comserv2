/**
 * t/ai2_editor_code_blocks.test.js  (todo #2924, E3)
 * Which file is each fenced code block in an AI reply for?
 * Run: node Comserv/t/ai2_editor_code_blocks.test.js
 */
'use strict';
const path = require('path');
const CB = require(path.join(__dirname, '..', 'root', 'static', 'js', 'ai2editor', 'code-blocks.js'));

let failures = 0, n = 0;
function ok(c, m) { n++; if (c) console.log('ok ' + n + ' - ' + m); else { failures++; console.log('not ok ' + n + ' - ' + m); } }
function eq(a, b, m) { ok(JSON.stringify(a) === JSON.stringify(b), m + (JSON.stringify(a) === JSON.stringify(b) ? '' : '  got=' + JSON.stringify(a) + ' want=' + JSON.stringify(b))); }
const F = '```';
const OPEN = 'root/ai2/editor/editing_widget_popup.tt';

// --- the E3 bug: two blocks for two files -> each routed to its own file, open file untouched
{
    const r = CB.parse('Update both:\n' + F + 'perl lib/Comserv/Controller/Foo.pm\npackage Foo;\n1;\n' + F + '\n\n' + F + 'html root/foo/index.tt\n<p>x</p>\n' + F + '\n', OPEN);
    eq(r.targets.map(t => t.path), ['lib/Comserv/Controller/Foo.pm', 'root/foo/index.tt'], 'two labelled blocks -> two targets');
    ok(r.targets.every(t => !t.isOpenFile), 'neither block is applied to the open file');
    eq(r.unresolved.length, 0, 'nothing unresolved');
    eq(r.targets[0].code, 'package Foo;\n1;', 'code excludes the fence lines');
}
// --- info-string forms
{
    const forms = [
        F + 'perl lib/A.pm\nx\n' + F,
        F + 'lib/A.pm\nx\n' + F,
        F + 'perl:lib/A.pm\nx\n' + F,
        F + 'perl title="lib/A.pm"\nx\n' + F,
        F + 'perl file=lib/A.pm\nx\n' + F,
        F + 'perl {filename="lib/A.pm"}\nx\n' + F,
        F + 'perl ./Comserv/lib/A.pm\nx\n' + F,
    ];
    forms.forEach(function (f, i) { eq(CB.parse(f, OPEN).targets.map(t => t.path), ['lib/A.pm'], 'fence form #' + (i + 1)); });
}
// --- File: line before the block
{
    const lines = ['File: lib/B.pm', '**File:** `lib/B.pm`', '### lib/B.pm', '`lib/B.pm`:', 'Path: lib/B.pm', '**lib/B.pm**'];
    lines.forEach(function (l) {
        const r = CB.parse(l + '\n\n' + F + 'perl\nsub b {}\n' + F + '\n\nand another thing\n' + F + 'perl lib/C.pm\nsub c {}\n' + F, OPEN);
        eq(r.targets.map(t => t.path), ['lib/B.pm', 'lib/C.pm'], 'label line "' + l + '"');
    });
}
// --- path comment on first line; explicit File: comment is stripped
{
    const r = CB.parse(F + 'perl\n# File: lib/D.pm\npackage D;\n1;\n' + F, OPEN);
    eq(r.targets.map(t => t.path), ['lib/D.pm'], 'first-line "# File:" comment names the target');
    eq(r.targets[0].code, 'package D;\n1;', 'the File: label comment is not written into the file');
    const r2 = CB.parse(F + 'js\n// root/static/js/e.js\nvar e=1;\n' + F, OPEN);
    eq(r2.targets.map(t => t.path), ['root/static/js/e.js'], 'bare first-line path comment names the target');
    ok(/^\/\/ root\/static/.test(r2.targets[0].code), 'bare path comment is kept (may be a real header)');
    const r3 = CB.parse(F + 'html\n<!-- File: root/x/y.tt -->\n<p/>\n' + F, OPEN);
    eq(r3.targets.map(t => t.path), ['root/x/y.tt'], 'html comment label');
    const r4 = CB.parse(F + 'perl\n#!/usr/bin/perl\nuse strict;\n' + F + '\n', OPEN);
    eq(r4.targets.map(t => t.path), [OPEN], 'a shebang line is not a path label (sole block -> open file)');
}
// --- never overwrite the open file when unclear
{
    const two = CB.parse(F + 'perl\npackage A;\n' + F + '\n\n' + F + 'perl\npackage B;\n' + F, OPEN);
    eq(two.targets.length, 0, 'two unlabelled blocks: nothing is applied');
    eq(two.unresolved.length, 2, 'two unlabelled blocks: both reported as unresolved (ask)');
    const mixed = CB.parse(F + 'perl lib/A.pm\nx\n' + F + '\n\n' + F + 'perl\ny\n' + F, OPEN);
    eq(mixed.targets.map(t => t.path), ['lib/A.pm'], 'labelled + unlabelled: labelled one routed');
    eq(mixed.unresolved.length, 1, 'labelled + unlabelled: the unlabelled one is not applied to the open file');
    const none = CB.parse(F + 'perl\nx\n' + F, '');
    eq(none.targets.length, 0, 'unlabelled block with no open file: not applied');
    eq(none.unresolved.length, 1, 'unlabelled block with no open file: reported');
}
// --- sole unlabelled block -> open file
{
    const r = CB.parse('Here you go:\n' + F + 'html\n<p>new</p>\n' + F + '\nDone.', OPEN);
    eq(r.targets.map(t => t.path), [OPEN], 'one unlabelled block applies to the open file');
    ok(r.targets[0].isOpenFile && r.targets[0].source === 'sole-block', 'marked isOpenFile / sole-block');
    const near = CB.parse('Replace `lib/Other.pm` with:\n' + F + 'perl\npackage O;\n' + F, OPEN);
    eq(near.targets.length, 0, 'prose names a different file: not applied to the open file');
    eq(near.unresolved.length, 1, 'prose names a different file: asked');
    const same = CB.parse('Replace `' + OPEN + '` with:\n' + F + 'html\n<p/>\n' + F, OPEN);
    eq(same.targets.map(t => t.path), [OPEN], 'prose naming the open file is fine');
}
// --- unlabelled shell blocks / patches / truncation are never file content
{
    const sh = CB.parse('Run:\n' + F + 'bash\nprove -l t/x.t\n' + F + '\nthen\n' + F + 'html\n<p/>\n' + F, OPEN);
    eq(sh.targets.map(t => t.path), [OPEN], 'a bash block does not count as a second block');
    eq(sh.skipped.length, 1, 'bash block is skipped');
    const shOnly = CB.parse(F + 'sh\nrm -rf x\n' + F, OPEN);
    eq(shOnly.targets.length + shOnly.unresolved.length, 0, 'a lone shell block is never applied to the open file');
    const shFile = CB.parse(F + 'bash scripts/run.sh\n#!/bin/bash\necho hi\n' + F, OPEN);
    eq(shFile.targets.map(t => t.path), ['scripts/run.sh'], 'a labelled shell block IS a file');
    const diff = CB.parse(F + 'diff\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n' + F, OPEN);
    eq(diff.targets.length, 0, 'diff block is not applied as whole-file content');
    eq(diff.skipped.length, 1, 'diff block is reported as skipped');
    const cut = CB.parse('Here:\n' + F + 'perl lib/Big.pm\npackage Big;\nsub a {\n', OPEN);
    eq(cut.targets.length, 0, 'unclosed (cut-off) block is never applied');
    ok(/cut off/.test((cut.skipped[0] || {}).reason || ''), 'cut-off block is reported');
}
// --- duplicates and bad paths
{
    const dup = CB.parse(F + 'perl lib/A.pm\nx\n' + F + '\n' + F + 'perl lib/A.pm\ny\n' + F, OPEN);
    eq(dup.targets.length, 0, 'two blocks for the same file: not applied');
    eq(dup.unresolved.length, 2, 'two blocks for the same file: asked');
    ['../etc/passwd', '/etc/passwd', 'a/../../b.pm', '~/x.pm', 'C:/x.pm', 'lib//x.pm', 'noext', 'a b/c.pm'].forEach(function (p) {
        eq(CB.normPath(p), '', 'normPath rejects "' + p + '"');
    });
    eq(CB.normPath('Comserv/lib/A.pm'), 'lib/A.pm', 'normPath strips the Comserv/ prefix');
    eq(CB.normPath('Makefile'), 'Makefile', 'normPath allows Makefile');
    const evil = CB.parse(F + 'perl ../../etc/passwd\nx\n' + F + '\n' + F + 'perl\ny\n' + F, OPEN);
    eq(evil.targets.length, 0, 'a ../ label is not a target');
    ok(CB.samePath('Comserv/lib/A.pm', './lib/a.pm'), 'samePath ignores prefix/case');
}
// --- tilde fences, CRLF
{
    const r = CB.parse('~~~perl lib/T.pm\r\nx\r\n~~~\r\n', OPEN);
    eq(r.targets.map(t => t.path), ['lib/T.pm'], '~~~ fences and CRLF work');
}
// --- the marker shape the model actually returned (no fence, <<<<<<< REPLACE)
{
    const sample = '[FILE: lib/Comserv/Util/AI/ModelChains.pm]\n\n'
        + '<<<<<<< SEARCH\nold line\n<<<<<<< REPLACE\nnew line\n\n'
        + '<<<<<<< SEARCH\nother\n<<<<<<< REPLACE\nnewer\n';
    const got = CB.parse(sample, OPEN);
    eq(got.edits.map(e => e.path), ['lib/Comserv/Util/AI/ModelChains.pm'],
        'bare <<<<<<< REPLACE hunks bind to the [FILE:] label');
    eq(got.edits[0].search, 'old line\n', 'first SEARCH text kept');
    eq(got.edits[0].replace, 'new line\n\n', 'first REPLACE text kept, next SEARCH closes it');
    ok(got.edits.length === 1, 'the unclosed tail hunk is not applied');
}
console.log('1..' + n);
if (failures) { console.log(failures + ' FAILED'); process.exit(1); }
console.log('all passed');
