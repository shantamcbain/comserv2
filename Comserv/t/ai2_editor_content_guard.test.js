/**
 * t/ai2_editor_content_guard.test.js (todo #2924: E4 elision/shrink, E7 TLS off)
 * Same rules as Comserv::Util::EditorFile::check_content (t/ai2_editor_write_guards.t).
 * Run: node Comserv/t/ai2_editor_content_guard.test.js
 */
'use strict';
const path = require('path');
const G = require(path.join(__dirname, '..', 'root', 'static', 'js', 'ai2editor', 'content-guard.js'));
let failures = 0, n = 0;
function ok(c, m) { n++; if (c) console.log('ok ' + n + ' - ' + m); else { failures++; console.log('not ok ' + n + ' - ' + m); } }
const L = k => Array.from({ length: k }, (_, i) => 'line ' + (i + 1)).join('\n') + '\n';

['# ... rest of file unchanged', '// ... existing code ...', '/* ... rest of the code ... */', '<!-- ... unchanged ... -->', '    ...',
 '# existing code here', '// rest of the file unchanged', '# [...]', '# ... other methods unchanged'].forEach(function (m) {
    ok(G.scan(L(12), L(12) + m + '\n').elision.length === 1, 'elision: ' + m);
});
ok(G.scan('x\n', "my $s = 'wait...';\nprint \"Loading...\\n\";\n# a normal comment about the rest of the page\n").elision.length === 0, 'normal text is not flagged');
ok(G.scan(L(3) + '// ... existing code ...\n', L(3) + '// ... existing code ...\nmore\n').elision.length === 0, 'a marker already on disk is allowed');

ok(G.scan(L(40), L(20)).shrink.length === 1, 'shrink: 40 -> 20 flagged');
ok(G.scan(L(40), L(30)).shrink.length === 0, 'shrink: 25% loss is fine');
ok(G.scan(L(40), L(27)).shrink.length === 1, 'shrink: 32.5% loss is flagged');
ok(G.scan(L(8), 'x\n').shrink.length === 0, 'shrink: small files are free');
ok(G.scan('<!-- a -->\n<!-- b -->\n<!-- c -->\n' + L(30), L(33)).shrink.some(s => /header/.test(s)), 'shrink: lost header flagged');
ok(G.scan('<!-- a -->\n<!-- b -->\n<!-- c -->\n' + L(30), '<!-- a -->\n<!-- b -->\n<!-- c -->\nnew\n' + L(29)).shrink.length === 0, 'shrink: header kept is fine');
ok(G.scan('package X;\nuse strict;\n' + L(30), 'package Y;\nuse strict;\n' + L(30)).shrink.length === 0, 'shrink: one changed first line is fine');
ok(G.scan(null, L(50)).shrink.length === 0, 'shrink: new file has nothing to lose');

['ssl_opts => { verify_hostname => 0 }', '$ua->ssl_opts(verify_hostname => 0);', 'SSL_verify_mode => 0x00', 'SSL_verify_mode => SSL_VERIFY_NONE',
 "$ENV{PERL_LWP_SSL_VERIFY_HOSTNAME} = 0;", '{ rejectUnauthorized: false }', "process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'", 'curl -k https://x',
 'curl -sSLk https://x', 'curl --insecure https://x', 'wget --no-check-certificate https://x', 'requests.get(u, verify=False)', 'InsecureSkipVerify: true',
 'curl_setopt($c, CURLOPT_SSL_VERIFYPEER, false);', 'ssl_verify => 0'].forEach(function (t) {
    ok(G.scan('hello\n', 'hello\n' + t + '\n').tls.length >= 1, 'tls off: ' + t);
});
['verify_hostname => 1', 'curl -sS https://x', 'curl --key k.pem --cert c.pem https://x', 'SSL_verify_mode => SSL_VERIFY_PEER', 'verify=True'].forEach(function (t) {
    ok(G.scan('hello\n', 'hello\n' + t + '\n').tls.length === 0, 'not flagged: ' + t);
});
ok(G.scan('verify_hostname => 0\n', 'verify_hostname => 0\nmore\n').tls.length === 0, 'tls: existing occurrence is not new');
ok(G.scan('verify_hostname => 0\n', 'verify_hostname => 0\nverify_hostname => 0\n').tls.length === 1, 'tls: an added occurrence is flagged');
console.log('1..' + n);
if (failures) { console.log(failures + ' FAILED'); process.exit(1); }
console.log('all passed');
