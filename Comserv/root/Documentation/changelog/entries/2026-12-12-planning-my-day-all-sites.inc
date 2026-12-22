<div id="2026-12-12-planning-my-day-all-sites" class="cl-entry">
<h3>2026-12-12 — My day, all sites: one day across every site, plus JSON API, ICS and Health Kitchen check-off</h3>
<p class="doc-body"><strong>What.</strong> <code>/planning/my_day</code> (and <code>/planning/my_day/YYYY-MM-DD</code>) lists one
day's todos from every SiteName in the logged-in user's <code>user_site_roles</code> — the same filter calendar
phase 1 uses — sorted with personal appointments first and then by time. Every row carries its site and links to
<code>/todo/details?record_id=ID</code>. Rows that are Health Kitchen day slots (<code>first_drink</code>,
<code>breakfast</code>, <code>plate_1000</code>, <code>plate_1700</code>, <code>happy_hour</code>) get a
Start/Done control that posts to <code>/healthkitchen/slot_log</code> with the todo's own sitename; the row updates
in place and the recurring todo is left alone because <code>IntakeLog</code> is the record.
<code>GET /api/planning/my_day?date=YYYY-MM-DD</code> returns the same list as JSON (sites, items, and an
<code>agenda</code> grouping: personal first, then up to four work groups, then data entry), and the existing
<code>/calendar/feed/&lt;token&gt;.ics</code> feed carries the same day.</p>
<p class="doc-body"><strong>Why.</strong> The Daily Planning page is scoped to one site, so a person who works across
sites could not see their day in one place, and nothing could answer "what is on today" over the API for the Android
client. The same list had to be readable from the page, from a token-authenticated JSON call, and from the calendar
subscription without three separate implementations.</p>
<p class="doc-body"><strong>Files.</strong> <code>Controller::Planning::my_day</code>,
<code>Controller::Api::api_planning_my_day</code>, <code>Util::CalendarFeed::my_day_items</code> /
<code>_merge_hk_intake</code>, <code>Util::DailyAgenda</code>,
<code>Util::HealthKitchen::MealSlots::intake_state</code>, <code>Util::HealthKitchen::SlotApi</code>,
<code>admin/planning/MyDay.tt</code>, <code>static/js/planning/my-day.js</code>,
<code>Documentation/features/my_day.tt</code>.</p>
<p class="doc-body"><strong>Auth.</strong> The JSON endpoint has no LAN bypass: it needs a session or
<code>Authorization: Bearer &lt;token&gt;</code>, and a calendar-feed token is accepted when its scope is
<code>calendar,todo</code> / <code>read</code> / own-only. A feed link only works while one exists — the Subscribe
page creates it and shows it once.</p>
<p class="doc-body"><strong>Verified.</strong> <code>t/planning_my_day.t</code> (36 tests) passes. Live on the aisystem
worktree (:4006) with a scoped feed token: the JSON call returned 200 with 16 sites and 32 items for the day and a
populated <code>agenda</code>, and <code>/calendar/feed/&lt;token&gt;.ics</code> returned 200 with the same day's
items as events. The verification token was deleted afterwards.</p>
</div>
