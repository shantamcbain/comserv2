<div id="2026-12-07-xss-wizard-theme-editor" class="cl-entry">
<h3>2026-12-07 - Escape AI fields in wizards and theme-editor popups</h3>
<p class="doc-body"><strong>What.</strong> Hive-inspection and project-wizard values, and the save-success message, are escaped before they enter HTML. A View link is rendered only for an http or https URL. The theme-editor background popup and property modal no longer drop raw theme values or element text into an HTML string. Color inputs accept only a hex color. The preview is set through the CSSOM from the raw values, so repeat and position still match.</p>
<p class="doc-body"><strong>Why.</strong> Aikido flagged those innerHTML assignments as XSS. The proposed patch escaped CSS keywords and then compared the escaped strings, which would break the selects. Todo 2985. The other eight flagged files were not bugs and were left alone.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/ai-chat/wizards.js</code>, <code>root/static/js/theme-editor.js</code></p>
</div>
