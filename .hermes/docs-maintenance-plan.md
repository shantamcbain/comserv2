# Documentation Maintenance Plan — Comserv2

Owned by: the Documentation expert (`.hermes.md` role).
Status: active. Last refreshed: 2026-11-19 (InventoryAccounting: INV-R1 recurring supplier invoices documented, dependency marked delivered).

Purpose: keep every documentation surface accurate, consistent, and in sync with the
code — and to give a repeatable process so the docs don't drift again.

---

## 1. The documentation surfaces (what "in order" means)

| Surface | Path / location | Format | Verified by |
|---|---|---|---|
| Rendered user/admin docs | `Comserv/root/Documentation/<Module>/*.tt`, `Documentation/<Module>/*.tt` | `.tt` + YAML META | In-app `/Documentation/...` + theme check |
| Module landing pages | `…/<Module>/index.tt` | `.tt` + META | Manual review |
| AI-context stubs | retired — zero `SUMMARY.md` files exist (see 2.4). Do not require one until a generator writes it. The `.tt` is the source for people and agents. | — | — |
| Changelog | per-entry `.inc` fragments | `Comserv/root/Documentation/changelog/entries/` | Appended via new file; `/Documentation/CHANGELOG` is the generated reader |
| Cross-cutting guidance | `.hermes.md` (this role) | markdown | This plan |
| Per-session handoffs | `Comserv/root/Documentation/session_history/*.md` | markdown | N/A (archive) |
| Agent routing | `Comserv/root/static/config/agents.json` | JSON | `jq` validate |

**Invariant:** every rendered page is a `.tt` with a `PageVersion` header and a `META`
block, themed entirely with `var(--*)` (no hardcoded colors). AI-context files stay
under ~2KB and point at real paths.

---

## 2. Initial audit (2026-08-25) — measured, not guessed

Run from repo root on the `Documentation` branch.

### 2.1 Controller package/filename mismatches
```
MISMATCH Comserv/lib/Comserv/Controller/AI/AIAdmin.pm    -> Comserv::AI::AIAdmin    (want Comserv::Controller::AI::AIAdmin)
MISMATCH Comserv/lib/Comserv/Controller/AI/AIPlanning.pm -> Comserv::AI::AIPlanning (want Comserv::Controller::AI::AIPlanning)
```
**Assessment:** these are *intentional* Catalyst namespace declarations (the `AI`
controllers are mounted under `Comserv::AI`, not `Comserv::Controller::AI`). Do **not**
"fix" the package line without confirming the route mount — listed here for awareness,
not as a defect to auto-correct.

### 2.2 Two disconnected documentation trees
- `Comserv/root/Documentation/` — **827 files** (606 `.tt` + 49 `.md` + 149 `.inc`). This
  is the **single source of rendered truth** (scanned by `Documentation.pm` →
  `ScanMethods`, categories driven by `documentation_config.json` + a DB overlay).
- `Documentation/` — only 4 dirs; `Accounting`/`Inventory` mirror the rendered tree,
  but `DailyPlans` and `script` are unrelated to AI-context. Agents/tooling do **not**
  treat these as one system. AGENTS.md's assumption of `Documentation/<Module>/SUMMARY.md`
  stubs is not met (see 2.4).

### 2.3 Rendered `.tt` compliance (measured, 606 files)
- `META` block present: **455 (75%)** → ~120 pages render without a title/META.
- `PageVersion` header present: **487 (80%)**.
- `var(--*)` theming present: **208 (34%)** → **398 `.tt` are hardcoded-color / unthemed**
  and break on non-default themes. This is the largest compliance gap.

### 2.4 Dead `SUMMARY.md` mechanism
**Zero `SUMMARY.md` files exist anywhere in the repo**, yet AGENTS.md mandates them per
module and `sync-docs.sh` is built to create/maintain them. The contract is currently a
lie. Resolution (revive-by-generation vs retire) is the top item in the improvement plan.

### 2.5 Stray `.md` + stale paths + module coverage
- **49** stray `.md` under the rendered tree (should be `.tt` or archived; `session_history/`
  `.md` are a legitimate archive).
- **62** `.tt` files still contain a stale `/home/shanta/PycharmProjects/comserv2/…` path
  (inside `PageVersion`/references — cosmetic but wrong).
- **24 of 34** top-level modules have **no `index.tt`** landing page.
- `AI_ASSISTANT_GUIDELINES.tt` referenced a non-existent `Documantation.pm` (fixed).
- `README.tt` / `AGENTS.md` point at legacy `Comserv/docs/` paths that no longer exist.

### 2.6 Healthy sub-system (the model to follow)
Changelog = **149 per-entry `.inc` fragments** under `changelog/entries/`, organized by
date (2024:12, 2025:68, 2026:69), present on every branch, parse-on-read, never
merge-collide. The rendered-doc tree should adopt the same "single source + generated
reader" discipline.

> The file `.hermes/docs-improvement-plan.md` is not in the tree. The live coordinator is `Comserv/root/Documentation/DocumentationMasterPlan.tt`. `SUMMARY.md` stays retired until something generates it.

---

## 3. Standing process (do every session)

1. **On any code/doc change:** add a per-entry changelog **fragment** at
   `Comserv/root/Documentation/changelog/entries/YYYY-MM-DD-slug.inc`
   (wrapper `<div id="slug" class="cl-entry">`, `<h3>` date-title, `doc-body`
   paragraphs). Do **not** hand-edit the root `CHANGELOG.tt` — it is a generated
   reader. This dir exists on every branch, so the note is available everywhere
   and never collides on merge.
2. **On any doc change:** ensure `.tt` + META + `PageVersion`; update the sibling
   `SUMMARY.md` if the module's AI-facing facts changed.
3. **After controller/model edits:** run
   `bash Documentation/script/sync-docs.sh --dry-run`, then for real if the auto-index
   is stale.
4. **Before claiming done:** re-run the audits in §2 (controller mismatch scan, stray
   `.md` grep, stale-path grep) and confirm no new drift.

### Recent session examples (follow the rules)
- 2026-09-25: AISYSTEM usage + SuperGrok week guard (aisystem worktree). grok.com Settings → Usage via Firefox add-on (no cookies); Hermes crontab guard until reset 2026-10-01 10:31 PDT; `/ai/usage` snapshot path because `:4006` must not be restarted.
  - Changelog fragment `2026-09-25-aisystem-now-grokcom-guard.inc`.
  - Updated `AISYSTEMPlan.tt` Now + §4/4b, `MASTER_PLAN.tt` AISYSTEM card, `models/Grok.tt` §4.5.
  - Handoff `.hermes/plans/2026-09-25-aisystem-usage-grokcom-guard.md`.
  - No server ops. Do not File→Quit Firefox (tab groups).
- 2026-09-11: Reactive dev server fix (comserv_server.pl -r "Too many open files" / Linux::Inotify2 exhaustion from multi-worktree -r processes + full-root watching).
  - Added changelog fragment (per §3 rule).
  - Restricted restart watcher to `lib/` only (consistent with Twiggy path).
  - Created .hermes/plans/ summary for new-session context + updated this plan.
  - No server ops performed. User-side: ulimit + sysctl + stale process cleanup.
  - See .hermes/plans/2026-09-11-dev-server-inotify-restart-fix.md and the .inc fragment.
- 2026-10-05: Fixed /ai/usage 500 (TT parse errors in usage cards).
  - Removed unresolved git merge conflict and fixed `| format` inside ternary in fallover + health cards.
  - Changelog fragment `2026-10-05-fix-usage-monitor-templates.inc`.
  - Verified `/ai/usage` now returns 200; followed comserv2-session-doc-sync.

- 2026-11-01: Git merge-state audit cleanup (main worktree).
  - Added merge-target preflight for active `MERGE_HEAD` and unmerged index entries; routed main→worktree merges through the shared guarded service path.
  - Made Merge Abort idempotent and preserved stderr for real failures; closed audit todos #2521, #2537, and #2643 after compile/test verification.
  - Changelog fragment `2026-11-01-git-merge-state-preflight.inc`; handoff `.hermes/plans/2026-11-01-git-audit-root-cause-fixes.md`.
  - No commit or server restart performed; propagation to other branch worktrees remains Next.

---

## 4. Backlog (prioritized)

Driven by the audit in §2. The full phased plan (with phases 0–5) is in
`.hermes/docs-improvement-plan.md`.

| # | Item | Effort | Risk | Owner |
|---|---|---|---|---|
| P1 | **Theming sweep** — migrate 398 unthemed `.tt` files to `var(--*)` (highest-impact compliance gap) | L | low | docs |
| P1 | **Resolve dead `SUMMARY.md` mechanism** — generate stubs from META, or formally retire from AGENTS.md | M | low | docs |
| P1 | **Unify the two doc trees** — declare `Comserv/root/Documentation/` the single source; repurpose/retire `Documentation/` | M | med | docs |
| P1 | Fix `Documantation.pm` typo in `AI_ASSISTANT_GUIDELINES.tt` | S | none | docs |
| P2 | Backfill `META`/`PageVersion` on ~120 missing `.tt` pages | M | low | docs |
| P2 | Add `index.tt` to the 24 modules lacking one | M | low | docs |
| P2 | Convert/archive 49 stray `.md` under rendered tree | M | low | docs |
| P3 | Scrub 62 stale `PycharmProjects` paths | M | low | docs |
| P3 | Correct `README.tt` / `AGENTS.md` legacy `Comserv/docs/` references | S | none | docs |
| P3 | Add a docs lint to CI (META, PageVersion, theming, stray `.md`) | M | med | docs+dev |

Items marked P1/P2 are safe, mechanical, and doc-only — good first commits on this
branch. P3 needs a quick owner sign-off.

---

## 5. Schedule (cadence)

- **Every session:** §3 standing process.
- **Weekly:** re-run §2 audits; update this plan's "Last refreshed" date; sweep the
  P2 backlog one batch at a time.
- **On merge to main:** confirm `sync-docs.sh` ran (post-commit hook) and every change
  since the last release has a `changelog/entries/*.inc` fragment (the root
  `CHANGELOG.tt` is a generated reader, not hand-edited).

---

## 6. Definition of "done" for documentation

- Every rendered page renders on all themes (no hardcoded colors).
- Each change since last release has a changelog fragment under `changelog/entries/`
  (root `CHANGELOG.tt` is a generated reader, not edited by hand).
- No controller/model change is undocumented (sync hook green).
- No dead path/reference in the top-level docs.
- This plan's audit section is no more than one week stale.

---

## 7. Recent session — Proxmox pool summary (2026-10-27)

`/proxmox` on :4016 now lists each configured server as a card and, under Summary, draws one history chart per node metric. Each chart uses the page width, labels the value axis and the time axis for the selected Hour/Day/Week/Month/Year window, and shows a color key for each signed-in server. Only servers with a stored API token get a line. ProxmoxDevelopment and workstation still have no token. Handoff: `.hermes/plans/proxmox-pool-summary-graphs.md`. Tracking row is under project #79; left In Progress, clock stopped.

---

## 8. Recent session — Update-all-from-main + work-log clock (2026-11-04)

`/admin/git`'s "Update all from main" card now works: the card's buttons sat in a `<form>` nested inside the page's outer form, and seven `[%#` comments ended with `#]` instead of `%]`, swallowing the markup between them — every click was a no-op. Preview also skipped 12 of 16 worktrees because a mode-only typechange (`.zencoder/scripts/updateprompt.pl`) counted as a dirty blocker; each candidate is now re-checked with `git diff --quiet main`, and `Comserv/root/config/worktrees.json` is untracked in all 26 repos. The work-log clock survives midnight (`_duration_hms` adds elapsed days from `start_date`), `close_log` refuses to bill over 12h, and `reap_orphan_logs` closes clocks left on finished todos. Docs: `system/git_worktree_merge_plan.tt` v0.5 §3.7, `TODO_SYSTEM_DOCUMENTATION.tt` clock rules, changelog `2026-11-04-git-update-all-and-worklog-clocks.inc`. Todo #2006 closed to status 2 (resume point in the log). Not verified through the running `:4004` — restart owed.

---

## 9. Recent session — Result-side decimal size, and a frozen merge (2026-11-12, healthkitchen)

Schema comparison listed every `decimal` column with no Size on the Result row, so "Update Table" emitted `MODIFY … decimal NULL` and MariaDB resolved it to `decimal(10,0)`; `inventory_items.net_weight_g` could not be corrected at all. The hole was the *read* direction: Result files declare `size => [10, 2]` and `ResultParser` had no array branch, so the size parsed as `undef` (the nested-hash branch turned `[10, 2]` into an empty list). Parser and `schema_compare_table`/`get_result_field_info` now flatten the array to the DB parser's `"p,s"` form before the grid or the ALTER is built. Verified by calling `Admin::SchemaComparison::schema_compare_table` in-process — Result sizes now `(10,0)/(6,2)/(10,2)`, with `net_weight_g` and `markup_percent` still `(10,0)` on the table side, which is real pre-existing drift to apply. The reason the fix looked inert for hours: a dashboard merge of `main` into `healthkitchen` had left four conflicted files with markers inside `Git.pm` and `Api.pm`, so the app could not compile and `:4015` kept serving 14:53 code. Marker scan before any "still broken" verdict. Docs: `SchemaMasterPlan.tt` §11 defect 5, `HealthKitchenPlan.tt` HK-PANTRY stock-out, changelog `2026-11-12-schema-compare-decimal-size.inc`. Todo 2469 (status 5, dead clock) stopped to 2; 2638 open at 1 pending a work order.

---

## 10. Recent session — INV-R1 recurring supplier invoices (2026-11-19, InventoryAccounting)

Recurring AP is in: schedules (`inventory_recurring_invoices` + `..._lines`) generate draft supplier
invoices from `/Accounting/recurring` or `script/generate_recurring_invoices.pl`, with calendar-correct
stepping, an idempotent per-period run and a row lock so the button and the cron job cannot bill the
same period twice. Two reviewer rounds shaped the code: the local-IP auth bypass and the hardcoded
admin username were removed (administrator role only), every POST is same-origin gated via
`Util::OriginCheck`, the site comes from the session (a `sitename` param cannot switch it), supplier
and account ids are re-validated against the site, money fields must be numeric, dates are real
calendar dates, tax/shipping and item/location line links survive an edit, and the list page no longer
does an N+1 line count. Docs: `Accounting/invoices.tt` §6a (admin-only/site note, tax+shipping fields,
cron script), `3dPrintingPlan.tt` INV-R1 marked delivered, changelog
`2026-11-19-inv-r1-recurring-supplier-invoice.inc`. Todos: #2190 and #2763 status 3, duplicate #2764
cancelled. STILL OWED: the two tables are not yet created in the live `ency` DB — that is an in-app
schema-compare "Create Table from Result" step (never hand DDL), so Run Due has nothing to read until
it runs.

---

## 11. Recent session — consignment container count, end to end (2026-11-30, 3d)

A container count now runs the whole loop from one photo: count page (latest picture + maintained numbers
per colour + history thumbnails) -> review page (the photo the read came from, the verified text) ->
apply -> stock, invoice, replacement consignment and print top-up. Proven on count #15, Co-op Sprouting
Lids: `0 blue, 2 yellow, 2 red, 3 green` against maintained 2 of each; blue -2 billed, green +1 surplus
left alone; stock 8 -> 7 with a `count_adjust` of -1; invoice `INV-3D-0002` $3.57 (2 x $2.55 less 30%
Co-op commission); `REPL-3D-15` with 2 blue owed and print job #201 queued. Five defects fell out of the
pass: `FOREACH c IN colours` clobbered the Catalyst context so every `c.uri_for` rendered empty (loop vars
must not be `c`); nothing served a count photo at all, so two no-cache inline routes were added and the
newest of count-photo vs app photo-read is chosen by timestamp after `_ts_key` normalisation; `uri_for`
path args must be scalars (`[pl.id]` produced `ARRAY(0x...)` links); the `inventory_consignments.invoice_id`
column was declared in the Result class but absent from the table, which killed every query on that table
until it was applied through the in-app schema compare; and DBIC emits a `lines` relationship as an
unquoted join alias, which MariaDB rejects because `LINES` is reserved, so five consignment actions
reported "not found" for rows that existed — the prefetch is gone and the relations load lazily.
The read itself is still the weak link: local VL models undercount overlapped lids (7B said 1 red / 2
green where there were 2 red / 3 green), the 7B encoder needs ~4.9 GiB on an 8 GB card shared with the
desktop and dies with `500 unexpected EOF`, and `gemma4-64k` returns empty. The count now runs
`qwen2.5vl:3b` with 7b as fallback, asks for an enumerated lid list so the app does the tally, and caps
confidence at 0.30 with a note whenever the model hands back only a total. Grok vision stays dead until
`GROK_API_KEY` or `/run/secrets/grok_api_key` exists. Docs: `Inventory/consignment.tt` section 8
"Counting a Container" (new, page 1.01) and changelog `2026-11-30-consignment-count-doc.inc` plus the four
code fragments of 2026-11-29/30. Todo #2666 done with its clock closed.

---

## 12. Recent session — newsletter editor workflow docs (2026-12-05, mailnewletter)

The member guide and a new workflow plan now match the code: a newsletter is the named
publication, an issue is one edition, management opens Create Issue, and that page creates
a newsletter. CSC can change SiteName. Ask AI is on both create forms. Docs:
`NewsletterWorkflow.tt`, `guides/newsletters-how-to-use.tt`, a current-state banner on
`Mailing_List_System_Plan.tt` (its SQL stays a 2025 design note), changelog
`2026-12-05-newsletter-workflow-docs.inc`. Todo #2967 filed as the quarterly re-audit
(status 1, not started). Content todos #2931 and #2922 left open. Location-aware #2944
not approved. Not live: port 4013 has no `-r`. Hosting News page 84 is still SiteName `3d`.
