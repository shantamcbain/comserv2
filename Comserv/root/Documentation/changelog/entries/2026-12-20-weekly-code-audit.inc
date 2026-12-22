<div id="2026-12-20-weekly-code-audit" class="cl-entry">
<h3>2026-12-20 - Commit checks cover Python and the whole diff</h3>
<p class="doc-body"><strong>What.</strong> The Git page commit and the weekly audit now run a Python security scan, and a large commit is reviewed in per-file chunks instead of the first 60,000 characters. Any file the review did not cover is named. The weekly pass includes <code>.py</code> and skips virtualenv bytecode. The chunking tests are dated Dec 16; this note is the Dec 20 ship.</p>
<p class="doc-body"><strong>Why.</strong> Commit checks had no Python scan, and a big commit's later files were never shown to the reviewer. Open audit items stay in the off-repo register. This page does not list them.</p>
<p class="doc-body"><strong>Files.</strong> <code>script/git/py_security_scan.py</code>, <code>script/git/weekly_code_audit.py</code>, <code>script/git/secret_guard.sh</code>, <code>lib/Comserv/Util/AI/ReviewRun.pm</code>, <code>lib/Comserv/Util/AI/CodeReviewer.pm</code>, <code>t/ai_review_chunks.t</code>.</p>
</div>
