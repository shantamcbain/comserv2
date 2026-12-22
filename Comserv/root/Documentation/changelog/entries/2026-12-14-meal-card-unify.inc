<div id="2026-12-14-meal-card-unify" class="cl-entry">
<h3>2026-12-14 — One meal card, one writer: Done deducts stock, and Chat with AI logs meals by voice or text</h3>
<p class="doc-body"><strong>What.</strong> The meal control on <code>My day</code> and on
<code>/healthkitchen</code> is now one partial (<code>root/healthkitchen/_meal_card.tt</code>) driven by
one handler (<code>static/js/healthkitchen/meal-card.js</code>), so the same buttons send the same request.
<strong>Done</strong> is no longer timing-only: it writes the consumption row and deducts the recipe's
ingredients in <strong>one transaction</strong> — if a deduction fails, nothing is written and the reply
says why. A "from my kitchen" checkbox is ticked by default; unticking it is the restaurant / takeout case,
which logs the meal and leaves stock alone. <code>static/js/planning/my-day.js</code> is retired, and
<code>AppDashboard</code> now emits an <code>actions</code> array so the Android app renders the same controls
instead of hard-coding them.</p>
<p class="doc-body"><strong>Chat with AI, typed or spoken.</strong> "I had a coffee", "I ate breakfast at
Denny's", "just had my morning drink" are writes, not questions. A new intent
(<code>Model::AI2::ChatIntent::looks_like_meal_log</code>) plus
<code>Model::AI2::HealthKitchen</code> resolves the slot, detects out-of-home wording (a named restaurant,
"takeout", "lunch out", "ordered") as <code>consume=0</code>, and calls the same
<code>MealLog::log_meal</code> the button calls. Voice needs nothing extra: the transcript arrives as the
prompt text, which is decision <strong>D11</strong> ("voice is another way in, not a second record") made real.
The intercept never fires for the AI Editor, the page/newsletter helper, or a caller that passed
<code>skip_app_writes</code>.</p>
<p class="doc-body"><strong>Why.</strong> Two writers split by concern meant each page offered a different
subset of actions: My day could not touch stock at all, and the Health Kitchen page needed a second "Mark
made" click to deduct what the same meal had already eaten. Stock movement is a property of the meal event,
so it is now a parameter of that event rather than a separate endpoint.</p>
<p class="doc-body"><strong>Files.</strong> <code>Util::HealthKitchen::_consume_recipe_locked</code> (extracted
from <code>consume_recipe</code>, which keeps its public signature),
<code>Util::HealthKitchen::MealLog::log_meal</code>, <code>Util::HealthKitchen::SlotApi</code>,
<code>Util::HealthKitchen::AppDashboard</code>, <code>Controller::Api::HealthKitchen</code>,
<code>Model::AI2::HealthKitchen</code>, <code>Model::AI2::ChatIntent</code>, <code>Model::AI2::Chat</code>,
<code>root/healthkitchen/_meal_card.tt</code>, <code>root/healthkitchen/_meal_slots.tt</code>,
<code>root/admin/planning/MyDay.tt</code>, <code>root/js_load.tt</code>,
<code>static/js/healthkitchen/meal-card.js</code>, <code>root/healthkitchen/mark.tt</code> (new),
<code>Util::AppTime::is_ymd</code>, <code>Util::NextcloudCalDAV::add_meal_links</code>;
removed <code>static/js/planning/my-day.js</code>.</p>
<p class="doc-body"><strong>Guards.</strong> A slot already finished today is not logged or deducted twice
(the Done button's existing rule, now enforced inside <code>log_meal</code> so chat gets it too). Lines with
no numeric quantity or no stock conversion are reported as "not deducted" on the card, never skipped
silently. Every catch routes through <code>log_with_details</code>.</p>
<p class="doc-body"><strong>Fixed on the way (pre-existing bug).</strong> <code>HealthKitchen</code> loaded a recipe
with <code>{ prefetch =&gt; 'lines' }</code> in three places. <code>lines</code> is a MariaDB reserved word, so
the generated join was <code>JOIN lines ON lines.recipe_id = me.id</code> and MariaDB rejected it with a
syntax error — every caller caught that as "Could not load recipe." and deducted nothing. So
<strong>"Mark made" had been silently deducting nothing at all</strong>, and the meal-plan stock ranking
(which prefetched the same way) ranked on no ingredients. The prefetch is gone; <code>$recipe-&gt;lines</code>
lazy-loads, one extra query per make. Verified against live data: a line with quantity 1 <code>each</code>
linked to <code>inventory_items</code> 281 took <code>inventory_stock_levels</code> 124 from 2.000 to 1.000
inside the transaction and back to 2.000 on rollback.</p>
<p class="doc-body"><strong>Review fixes (same day).</strong> Two callers passed an <em>undef</em> scalar for the
<code>_consume_recipe_locked</code> state argument, so the failing ingredient was written to a copy and
every rollback said "database error"; both now initialise <code>$state = {}</code> before the transaction,
and the reply names the ingredient — proven by pointing a recipe line at another site's inventory item:
<em>"Nothing deducted (all-or-nothing). Ceylon cinnamon: Inventory item 1 is not on site Shanta"</em>.
<code>Chat.pm</code> used to discard a failed meal write and fall through to the model, which could then
claim the meal was logged; a matched intent that fails now returns its own reply. The Done JSON payload was
whitelisted down to seven keys, so <code>consumed</code>/<code>deducted</code>/<code>skipped</code> never
reached the card — they do now, plus <code>code</code> and <code>rolled_back</code>. Slot API errors map on
the reason, not on the word "log" (which sent "Please log in." to a 500), and a rolled-back deduction is a
409, not a server fault. <code>log_meal</code> honours a posted <code>date</code> instead of silently
ignoring it. Alternation groups are non-capturing so <code>\b</code> applies to every branch.
<code>looks_like_meal_log</code> now refuses another day ("I had a coffee yesterday") and food-topic
questions ("meal plan", "coffee recipe", "breakfast slot time"), which would otherwise have written and
deducted. <code>use utf8</code> added to the model (the <code>café</code> class was mojibake without it), the
out-of-home reply names the place, and non-ASCII in the JS and the partial became escapes/entities.
<strong>Known trade-off:</strong> dropping <code>prefetch =&gt; 'lines'</code> leaves one extra indexed
query per recipe on the recipe list and meal-plan pages (N+1). A quoted join alias would keep one query, but
DBIC emits the relationship name as an alias and quoting it would mean turning on
<code>quote_names</code> for the whole schema; the extra selects are preferred to that risk.</p>
<p class="doc-body"><strong>Calendar mail (2026-12-15).</strong> A routine meal on the Health Kitchen
calendar no longer opens its todo. The event URL is
<code>/healthkitchen/mark/&lt;slot&gt;</code> when the todo carries <code>hk_day_slot:</code>, and
<code>/healthkitchen</code> otherwise. The description lists both, so the Nextcloud reminder has a link to
the full page and a link to one slot. That page is the same card: Done posts to
<code>/healthkitchen/slot_log</code> with the day shown, which is the writer My day and the API already use.
An unsigned mail link cannot write by itself (a mail client prefetches GET). Logging in returns to the
mark page via the existing <code>destination</code> parameter.</p>
<p class="doc-body"><strong>Verified.</strong> <code>perl -c</code> on all ten touched modules under the app's
perlbrew 5.40.0 with <code>PERL5LIB=/home/shanta/perl5/lib/perl5</code>; <code>node --check</code> on
<code>meal-card.js</code>; the partial renders under Template Toolkit with real arguments; intent tests (8
positive, 7 negative sentences, out-of-home, food naming, slot picking) pass. Against the live database:
<code>log_meal</code> created intake row 26 for slot supper (<code>source=slot</code>, correct
<code>log_date</code>/<code>kind</code>/<code>slot_key</code>), returned
<code>skipped =&gt; [{reason =&gt; 'no recipe for this slot, so nothing was deducted'}]</code>, and a second call
returned <code>already =&gt; 1</code> without writing or deducting again; the probe row was deleted and the day
is back to its original single row.</p>
<p class="doc-body"><strong>Verified live, signed in (2026-12-15).</strong> Calendar: the real Nextcloud dry-run
now reports 9 Health Kitchen events <em>would update</em> with the kitchen links (5 of them carry
<code>Mark done: /healthkitchen/mark/&lt;slot&gt;</code>) and the 6 personal todos unchanged. Mark page:
<code>/healthkitchen/mark/first_drink</code> rendered the card as a logged-in user (slot, today's date, Start and
Done, kitchen tick on); Done wrote row 30 and, with the tick removed first, left stock alone; the row was then
deleted. Past day: <code>done</code> on 2019-01-02 wrote row 31 with <code>log_date = 2019-01-02</code> (also
deleted), and <code>start</code> on that day was refused 400 <em>"Start and Stop only apply to today."</em>;
2026-02-31 fell back to today. My day rendered 5 cards with <code>data-sitename</code> and no
<code>data-date</code> (today), <code>/healthkitchen</code> rendered 5 cards with
<code>data-date</code> set. All four surfaces post to <code>/healthkitchen/slot_log</code>.</p>
</div>
