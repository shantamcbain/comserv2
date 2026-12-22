<div id="2026-12-09-one-branch-copy-autorepair" class="cl-entry">
<h3>2026-12-09 — One-branch rule repairs copies of main instead of refusing the commit</h3>
<p class="doc-body"><strong>What.</strong> The Git dashboard commit now drops files that carry main's exact
content from a non-main branch commit and continues, instead of refusing the whole commit with
"Commit refused (one branch per change)". A file the branch already tracks is restored to that
branch's own HEAD version in the index (and in the working tree only when the working copy is
main's too, so extra local edits survive); a file main has that the branch does not track is
untracked and left on disk. The result message names every file it dropped and points at
"Merge main → this branch" for receiving the content.</p>
<p class="doc-body"><strong>Why.</strong> Tool fan-outs rewrite the same backend file into every worktree, so
`Comserv/lib/Comserv/Util/BranchServerControl.pm` and `Comserv/t/branch_server_control.t` sat in
the mailnewletter index on 2026-12-07, -08 and -09 and refused every commit there. Because the
bytes are proven identical to `main:&lt;path&gt;`, dropping them cannot lose unique work — it is exactly
the "unstage or discard" step the old message asked the operator to perform by hand. A repair that
fails still refuses with the original wording, and the audit log records what was dropped.
`~/.comserv/bin/artifact_guard.py` also now covers both BranchServerControl paths, so the sweep
clears future fan-outs before a commit ever sees them.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/lib/Comserv/Controller/Admin/Git.pm</code>
(commit op, one-branch guard)</p>
</div>
