<div id="2026-12-09-hermes-chain-trim" class="cl-entry">
<h3>2026-12-09 - Hermes fallback chain trimmed to the three live steps</h3>
<p class="doc-body"><strong>What.</strong> <code>data/ai_model_chains.json</code> now lists
<code>hermes_fallback_chain</code> as <code>particle-ai/particle-1</code> &rarr; <code>ollama|gemma4-64k</code>
&rarr; <code>openrouter|nvidia/nemotron-3.5-lightning:free</code>, mirroring
<code>~/.hermes/config.yaml</code> fallback_providers exactly. <code>hermes_emergency_chain</code> is the
free-only floor (<code>gemma4</code>, <code>nemotron</code>) after the dead Nous solar-mini4 step was removed.
The Oct-Nov chain comments are marked SUPERSEDED and a dated <code>_chains_20261208</code> entry records why
each step left.</p>
<p class="doc-body"><strong>Why.</strong> Hermes ends a turn after three fallback hops, so the four retired Nous
free models and the no-longer-free ernie step sat in front of the local model and ended turns before gemma was
ever called. Luna is out because its probation tripped on Nov 2 (10 of 10 sessions) and awaits Shanta's audit
approval; Super Grok is the primary quota model, not a fallback hop, and the guard already strips
<code>supergrok|</code> from this list.</p>
<p class="doc-body"><strong>Files.</strong> <code>data/ai_model_chains.json</code></p>
</div>
