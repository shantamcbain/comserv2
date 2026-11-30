<div id="2026-11-26-healthkitchen-plan-switch" class="cl-entry">
<h3>2026-11-26 — Plan page shows the evening before the start day, and Switch</h3>
<p class="doc-body"><strong>What.</strong> Opening a meal plan adds the missing previous-evening prep row without moving the start day the user picked. The plan page links to that evening and puts a visible Switch control on each programmed dish. Previous day and Next day on the day cards always render, with the date in the URL.</p>
<p class="doc-body"><strong>Why.</strong> A week built from a chosen start day had no evening before day 1, so overnight oats had nowhere to be made. The day-card previous link disappeared when the date was empty, and Switch was hidden inside a details block on a different page.</p>
<p class="doc-body"><strong>Files.</strong> <code>Util/HealthKitchen/WeekPlan.pm</code>, <code>Controller/HealthKitchen.pm</code>, <code>root/healthkitchen/mealplan.tt</code>, <code>root/healthkitchen/_meal_slots.tt</code></p>
</div>
