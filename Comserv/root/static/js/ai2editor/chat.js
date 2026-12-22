/**
 * ai2editor/chat.js
 * Wires the AI2 editor popup's right-hand chat sidebar to /ai2/chat and
 * turns the AI's code suggestion into an Approve/Reject diff pane.
 *
 * Flow:
 *   1. User types a prompt about the open file -> Send.
 *   2. We POST to /ai2/chat with the current file path + content.
 *   3. AI response is rendered in #chat-messages.
 *   4. If the response contains a fenced code block, we surface it in the
 *      #ai-diff-pane as a suggestion with Approve / Reject.
 *   5. Approve applies the suggestion to the Ace editor and saves via
 *      /ai2/save_file. Reject discards the suggestion (editor untouched).
 *
 * No inline JS in templates; loaded from js_load.tt for /ai2/editing_widget_popup.
 */

(function () {
    'use strict';

    // Mark this page as AI Editor so Chat-with-AI Apply Fix / coding paths stay off elsewhere.
    try { window.AI2_EDITOR = true; } catch (e) { /* ignore */ }


    const NS = 'AI2EditorChat';
    let _activeFile = '';

    function getEditor() {
        if (typeof ace === 'undefined') return null;
        const el = document.getElementById('ace-editor');
        if (!el) return null;
        try {
            return ace.edit('ace-editor');
        } catch (e) {
            return null;
        }
    }

    function currentFilePath() {
        if (window.AI2_FILE_TO_LOAD) return window.AI2_FILE_TO_LOAD;
        if (_activeFile) return _activeFile;
        // The popup is opened with ?file=<rel_path>; that is the editable path.
        try {
            const p = new URLSearchParams(window.location.search).get('file');
            if (p) return p;
        } catch (e) { /* ignore */ }
        return '';
    }

    // Returns context distinguishing the *open editable file* from the *current page / endpoint*.
    // Important: the file clicked to open AI Editor is often the page itself, but not always
    // (e.g. error on page X, open editor from page Y to fix X; error message usually provided).
    function getEditorContext() {
        const openFile = currentFilePath();
        let currentPage = '';
        try {
            currentPage = window.location.pathname || '';
            // If opened from a different surface, try referer as hint
            if (!currentPage || currentPage.includes('/ai2/')) {
                const ref = document.referrer ? new URL(document.referrer).pathname : '';
                if (ref && !ref.includes('/ai2/')) currentPage = ref;
            }
        } catch (e) {}
        return { openFile, currentPage, pageVsFileDiffer: !!(openFile && currentPage && openFile.toLowerCase() !== currentPage.toLowerCase()) };
    }

    function setActiveFile(path) {
        _activeFile = path || '';
        if (path) window.AI2_FILE_TO_LOAD = path;
    }

    // Stub for early preload called from core openFile.
    // Beefs up auto-pipeline: pre-fetches related controller(s) so they are ready when chat starts.
    // Uses the strengthened infer that handles open-file vs page and errors.
    async function preloadRelatedPipeline(path, extraHint = '') {
        try {
            const paths = await inferRelatedPipelineFiles(path, extraHint);
            // Fire the loads so cache / network is warm; chat will re-use via filesP later
            await Promise.all(paths.map(p => fetchLoadFile(p).catch(() => null)));
            console.log('[AI2Chat] preloaded pipeline for', path, paths);
        } catch (e) { /* non-fatal */ }
    }

    function escapeHtml(s) {
        return String(s)
            .replace(/&/g, '&amp;')
            .replace(/</g, '&lt;')
            .replace(/>/g, '&gt;');
    }

    // Extract the first fenced code block from an AI response.
    // Returns { lang, code } or null.
    function extractCodeBlock(text) {
        if (!text) return null;
        const fence = text.match(/```([a-zA-Z0-9_+#.-]*)\n([\s\S]*?)```/);
        if (fence) {
            return { lang: fence[1] || '', code: fence[2].replace(/\n$/, '') };
        }
        return null;
    }

    function appendMessageTo(box, who, html) {
        if (!box) return;
        const div = document.createElement('div');
        div.style.marginBottom = '8px';
        div.innerHTML = '<strong>' + (who === 'AI' ? 'AI:' : 'You:') + '</strong> ' + html;
        box.appendChild(div);
        box.scrollTop = box.scrollHeight;
    }

    function textFromHtml(html) {
        const doc = new DOMParser().parseFromString(String(html || ''), 'text/html');
        return (doc.body && doc.body.textContent || '').trim();
    }

    // Last AI message text (stripped of HTML) — used to prefill the "Add Todo" form.
    function lastAiText() {
        for (let i = chatLog.length - 1; i >= 0; i--) {
            if (chatLog[i].who === 'AI') return textFromHtml(chatLog[i].html);
        }
        return '';
    }

    // The plan to implement. Skip a short "still checking" reply and use the
    // real plan above it. Capped so the implement turn still has room for source.
    function approvedPlanText() {
        for (let i = chatLog.length - 1; i >= 0; i--) {
            if (chatLog[i].who !== 'AI') continue;
            const text = textFromHtml(chatLog[i].html);
            if (!text) continue;
            if (/^Plan verified\b/i.test(text)) continue;
            if (text.length < 800 && !/##\s*Plan/.test(text)
                && /\b(I am checking|I'm checking|I will check|I'll check|checking the existing)\b/i.test(text)) {
                continue;
            }
            return text.slice(0, 12000);
        }
        return '';
    }

    // Back-compat alias for the in-editor (main) chat.
    function appendMessage(who, html) {
        appendMessageTo(document.getElementById('chat-messages'), who, html);
    }

    // --- Resize the chat sidebar by dragging its left edge ---
    function initResize() {
        const sidebar = document.getElementById('ai-chat-sidebar');
        const handle = document.getElementById('ai-chat-resize');
        if (!sidebar || !handle) return;
        let startX = 0, startW = 0, dragging = false;
        handle.addEventListener('mousedown', function (e) {
            dragging = true;
            startX = e.clientX;
            startW = sidebar.offsetWidth;
            document.body.style.cursor = 'col-resize';
            e.preventDefault();
        });
        document.addEventListener('mousemove', function (e) {
            if (!dragging) return;
            const delta = startX - e.clientX;   // drag left => wider
            const newW = Math.max(220, Math.min(window.innerWidth * 0.7, startW + delta));
            sidebar.style.setProperty('--ai-chat-w', newW + 'px');
        });
        document.addEventListener('mouseup', function () {
            if (dragging) { dragging = false; document.body.style.cursor = ''; }
        });
    }

    // --- Shared chat log: the conversation is ONE logical chat, whether the
    //     panel is attached to the editor or detached into its own window.
    //     We keep the messages in memory and re-render whichever view is active,
    //     so detaching/reattaching never loses context. ---
    let chatLog = [];   // [{who:'You'|'AI'|'Think', html?, summary?, steps?, open?, done?}]

        function ensureEditorChatContrast(doc) {
        doc = doc || document;
        if (!doc || !doc.head) return;
        if (doc.getElementById('ai2-editor-chat-contrast-css')) {
            // Allow upgrades after deploy: replace contents
            var existing = doc.getElementById('ai2-editor-chat-contrast-css');
            if (existing && existing.getAttribute('data-v') === '2') return;
            if (existing) existing.remove();
        }
        const style = doc.createElement('style');
        style.id = 'ai2-editor-chat-contrast-css';
        style.setAttribute('data-v', '2');
        style.textContent = [
            '#ai-chat-sidebar{background:#1e1f22!important;color:#f2f2f2!important;display:flex!important;flex-direction:column!important;min-height:0!important;}',
            '#ai-chat-sidebar .chat-messages,#ai-chat-sidebar #chat-messages{flex:1 1 auto!important;min-height:0!important;background:#1a1b1e!important;color:#f2f2f2!important;font-size:13px!important;line-height:1.45!important;}',
            '#ai-chat-sidebar .chat-msg{margin-bottom:10px;padding:8px 10px;border-radius:6px;border:1px solid #3a3f4a;color:#f2f2f2!important;word-break:break-word;overflow-wrap:anywhere;}',
            '#ai-chat-sidebar .chat-msg-you{background:#243044!important;border-color:#3d5a80;}',
            '#ai-chat-sidebar .chat-msg-ai{background:#252830!important;border-color:#4a5568;}',
            '#ai-chat-sidebar .chat-msg strong{color:#9ecbff!important;}',
            '#ai-chat-sidebar .chat-msg-you strong{color:#ffd27a!important;}',
            '#ai-chat-sidebar .chat-msg pre,#ai-chat-sidebar .chat-msg code{background:#0f1115!important;color:#e6edf3!important;border:1px solid #333;border-radius:4px;padding:6px 8px;display:block;white-space:pre-wrap;font-size:12px!important;max-height:280px;overflow:auto;}',
            '#ai-chat-sidebar .ai2-chat-input-row{flex:0 0 auto!important;display:flex!important;flex-direction:row!important;align-items:flex-end!important;gap:6px!important;padding:8px!important;border-top:1px solid #555!important;background:#1e1f22!important;width:100%!important;box-sizing:border-box!important;}',
            '#ai-chat-sidebar #ai-chat-input{flex:1 1 auto!important;min-width:0!important;min-height:36px!important;max-height:120px!important;background:#0f1115!important;color:#f2f2f2!important;border:1px solid #555!important;border-radius:3px!important;padding:8px!important;font-size:13px!important;box-sizing:border-box!important;}',
            '#ai-chat-sidebar #ai-chat-input::placeholder{color:#9aa3b2!important;opacity:1!important;}',
            /* neutralize leaked widget class if still present */
            '#ai-chat-sidebar .chat-input{flex:0 0 auto!important;display:flex!important;flex-direction:row!important;align-items:flex-end!important;background:#1e1f22!important;}'
        ].join('');
        doc.head.appendChild(style);
    }

function ensureThinkingStyles(doc) {
        doc = doc || document;
        if (!doc || !doc.head) return;
        if (doc.getElementById('ai2-editor-thinking-css')) return;
        const style = doc.createElement('style');
        style.id = 'ai2-editor-thinking-css';
        style.textContent = [
            '.ai-thinking{margin:8px 0;border:1px solid #4a5568;border-radius:6px;background:#252830;color:#c8d0dc;font-size:12px;}',
            '.ai-thinking summary{cursor:pointer;padding:6px 10px;list-style:none;font-weight:600;color:#9ecbff;}',
            '.ai-thinking summary::-webkit-details-marker{display:none;}',
            '.ai-thinking summary::before{content:"▸ ";display:inline-block;transition:transform .1s;}',
            '.ai-thinking[open] summary::before{transform:rotate(90deg);}',
            '.ai-thinking-body{padding:4px 10px 8px;border-top:1px solid #3a4150;}',
            '.ai-thinking-step{padding:4px 0;border-bottom:1px solid #333842;white-space:pre-wrap;line-height:1.35;}',
            '.ai-thinking-step:last-child{border-bottom:none;}',
            '.ai-thinking-live{border-color:#0e639c;box-shadow:0 0 0 1px rgba(14,99,156,.35);}',
            '.ai-thinking-live summary{color:#7ec8ff;}'
        ].join('');
        doc.head.appendChild(style);
    }

    function autosizePrompt(el) {
        if (!el || !el.style) return;
        el.style.height = 'auto';
        const max = 200;
        const next = Math.min(Math.max(el.scrollHeight, 32), max);
        el.style.height = next + 'px';
        el.style.overflowY = (el.scrollHeight > max) ? 'auto' : 'hidden';
    }

    function wirePromptBox(el, onSend) {
        if (!el || el._ai2PromptWired) return;
        el._ai2PromptWired = true;
        autosizePrompt(el);
        el.addEventListener('input', function () { autosizePrompt(el); });
        el.addEventListener('keydown', function (e) {
            if (e.key === 'Enter' && !e.shiftKey) {
                e.preventDefault();
                if (typeof onSend === 'function') onSend();
            }
        });
    }

    function refreshChatViews() {
        const attachedBox = document.getElementById('chat-messages');
        if (attachedBox && sidebarAttached()) renderChatLog(attachedBox);
        const w = window._aiChatWin;
        if (w && !w.closed) {
            const dBox = w.document.getElementById('chat-messages');
            if (dBox) renderChatLog(dBox);
        }
    }

    function renderChatLog(box) {
        if (!box) return;
        ensureThinkingStyles(box.ownerDocument || document);
        ensureEditorChatContrast(box.ownerDocument || document);
        box.innerHTML = '';
        if (!chatLog.length) {
            box.innerHTML = '<div class="chat-msg chat-msg-ai"><strong>AI:</strong> How can I help with this file?</div>';
            return;
        }
        for (let i = 0; i < chatLog.length; i++) {
            const e = chatLog[i];
            if (e.who === 'Think') {
                const details = document.createElement('details');
                details.className = 'ai-thinking' + (e.done ? '' : ' ai-thinking-live');
                details.open = e.open !== false;
                if (e.id) details.dataset.thinkId = e.id;
                const summary = document.createElement('summary');
                summary.textContent = e.summary || 'AI thinking…';
                const body = document.createElement('div');
                body.className = 'ai-thinking-body';
                (e.steps || []).forEach(function (step) {
                    const stepEl = document.createElement('div');
                    stepEl.className = 'ai-thinking-step';
                    stepEl.textContent = step;
                    body.appendChild(stepEl);
                });
                details.appendChild(summary);
                details.appendChild(body);
                box.appendChild(details);
                continue;
            }
            const div = document.createElement('div');
            div.className = 'chat-msg ' + (e.who === 'AI' ? 'chat-msg-ai' : 'chat-msg-you');
            div.innerHTML = '<strong>' + (e.who === 'AI' ? 'AI:' : 'You:') + '</strong> ' + e.html;
            box.appendChild(div);
        }
        box.scrollTop = box.scrollHeight;
    }

    // The single place a message is recorded + shown in whichever view is live.
    function recordMessage(who, html) {
        chatLog.push({ who: who, html: html });
        refreshChatViews();
    }

    // '' until the user picks. 'new' means the next send must not reuse the session chat.
    var _editorChatChoice = '';
    var _editorChatLoad = 0;

    function stampedEditorChatId() {
        const side = document.getElementById('ai-chat-sidebar');
        const id = side && (side.dataset.conversationId || side.getAttribute('data-conversation-id'));
        return id ? String(id) : '';
    }

    function pinnedEditorChatId() {
        try {
            if (window.sessionStorage) {
                const pinned = sessionStorage.getItem('ai2editor_conversation_id');
                if (pinned) return String(pinned);
            }
        } catch (e) { /* storage blocked */ }
        return stampedEditorChatId();
    }

    function selectedEditorChatId() {
        if (_editorChatChoice === 'new') return '';
        const sel = document.getElementById('ai-editor-chat');
        if (sel && sel.value) return String(sel.value);
        if (_editorChatChoice) return String(_editorChatChoice);
        return pinnedEditorChatId();
    }

    function rememberEditorChat(id) {
        if (!id) return;
        _editorChatChoice = String(id);
        _lastConversationId = String(id);
        const conv = editorConvFor(currentFilePath() || '');
        conv.id = id;
        try {
            if (window.sessionStorage) {
                sessionStorage.setItem('ai2editor_conversation_id', String(id));
                sessionStorage.removeItem('ai2editor_cleared');
            }
        } catch (e) { /* storage blocked */ }
        const sel = document.getElementById('ai-editor-chat');
        if (sel && sel.value !== String(id)) sel.value = String(id);
    }

    function applyEditorMessages(id, msgs) {
        rememberEditorChat(id);
        _approvedPlan = '';
        _approvedSpec = '';
        let phase = '';
        msgs.forEach(function (m) {
            const who = m.role === 'user' ? 'You' : 'AI';
            recordMessage(who, escapeHtml(m.content || '').replace(/\n/g, '<br>'));
            if (m.role !== 'user') notePlanCandidate(m.content);
            else noteSpecCandidate(m.content);
            if (!m.metadata) return;
            try {
                const meta = typeof m.metadata === 'string' ? JSON.parse(m.metadata) : m.metadata;
                if (meta && meta.phase) phase = String(meta.phase);
            } catch (e) { /* metadata is optional */ }
        });
        if (phase) setEditorPhase(phase);
        if (phase === 'implement') _planApproved = true;
        setStatus('Chat #' + id + ' (' + msgs.length + ' messages)');
        let lastAi = '';
        for (let i = msgs.length - 1; i >= 0; i--) {
            if (msgs[i] && msgs[i].role !== 'user') { lastAi = msgs[i].content || ''; break; }
        }
        if (lastAi && /<<<<<<< SEARCH/.test(lastAi)) {
            const open = currentFilePath();
            const planPaths = pathsFromAsk(_approvedPlan).filter(function (p) { return p !== open; });
            const hunkPaths = pathsFromAsk(lastAi);
            const onlyOpen = !!(open && hunkPaths.length && hunkPaths.every(function (p) { return p === open; }));
            if (!(planPaths.length && onlyOpen)) {
                queueSuggestionsFromReply(lastAi, { allowSuggest: true, usedModel: 'saved reply', target: {} });
            }
        }
    }

    function loadEditorConversation(id) {
        if (!id) return;
        const token = ++_editorChatLoad;
        chatLog = [];
        refreshChatViews();
        rememberEditorChat(id);
        fetch('/api/chat/messages/' + encodeURIComponent(id), { credentials: 'same-origin' })
            .then(function (r) { return r.json(); })
            .then(function (data) {
                if (token !== _editorChatLoad) return;
                const msgs = data && data.messages;
                if (!msgs || !msgs.length) {
                    setStatus('Chat #' + id + ' has no messages');
                    return;
                }
                chatLog = [];
                applyEditorMessages(id, msgs);
            })
            .catch(function () { /* leave the panel empty */ });
    }

    function fillEditorChatList() {
        const sel = document.getElementById('ai-editor-chat');
        if (!sel || typeof sel.appendChild !== 'function') return;
        fetch('/ai/get_conversation_list', { credentials: 'same-origin' })
            .then(function (r) { return r.json(); })
            .then(function (data) {
                const rows = (data && data.conversations) || [];
                const current = selectedEditorChatId();
                while (sel.firstChild) sel.removeChild(sel.firstChild);
                const blank = document.createElement('option');
                blank.value = '';
                blank.textContent = 'New chat';
                sel.appendChild(blank);
                const seen = {};
                rows.forEach(function (c) {
                    if (!c || c.id == null) return;
                    seen[String(c.id)] = 1;
                    const opt = document.createElement('option');
                    opt.value = String(c.id);
                    const title = String(c.title || c.preview || 'Chat').replace(/\s+/g, ' ').slice(0, 72);
                    opt.textContent = '#' + c.id + ' ' + title;
                    sel.appendChild(opt);
                });
                if (current && !seen[current]) {
                    const opt = document.createElement('option');
                    opt.value = current;
                    opt.textContent = '#' + current;
                    sel.appendChild(opt);
                }
                if (current) sel.value = current;
            })
            .catch(function () { /* the picker stays on New chat */ });
    }

    function wireEditorChatSelect() {
        const sel = document.getElementById('ai-editor-chat');
        if (!sel || sel._wired) return;
        sel._wired = true;
        sel.addEventListener('change', function () {
            if (!sel.value) {
                _editorChatChoice = 'new';
                _editorChatLoad += 1;
                _lastConversationId = '';
                const conv = editorConvFor(currentFilePath() || '');
                conv.id = null;
                chatLog = [];
                refreshChatViews();
                if (typeof clearSuggestion === 'function') clearSuggestion();
                try {
                    if (window.sessionStorage) {
                        sessionStorage.removeItem('ai2editor_conversation_id');
                        const stamped = stampedEditorChatId();
                        if (stamped) sessionStorage.setItem('ai2editor_cleared', stamped);
                    }
                } catch (e) { /* storage blocked */ }
                setStatus(_approvedPlan
                    ? 'New chat. Failed turns dropped. The plan will be sent with the next message. The open page stays loaded and is not the file to edit.'
                    : 'New chat');
                return;
            }
            loadEditorConversation(sel.value);
        });
        fillEditorChatList();
    }

    // Hard refresh wipes the in-page log. Prefer the chat the user picked;
    // the session id is only the fallback, and it moves to whichever chat was saved last.
    function restoreEditorChat() {
        if (chatLog.length) return;
        const id = pinnedEditorChatId();
        if (!id) return;
        try {
            if (window.sessionStorage && sessionStorage.getItem('ai2editor_cleared') === String(id)) return;
        } catch (e) { /* storage blocked */ }
        loadEditorConversation(id);
    }

    // Build conversation history for the model — strips HTML to plain text
    // and returns [{role:'user'|'assistant', content}] for the last N exchanges.
    // This lets the AI editor maintain context across turns (like Hermes).
    // Skipped thinking entries (client-only), keeps only user+assistant.
    var _lastConversationId = '';
    function buildConversationHistory(maxExchanges) {
        maxExchanges = maxExchanges || 8;
        var history = [];
        var count = 0;
        for (var i = chatLog.length - 1; i >= 0 && count < maxExchanges; i--) {
            var entry = chatLog[i];
            if (!entry || entry.who === 'Think') continue;
            var role = (entry.who === 'You') ? 'user' : 'assistant';
            // Strip HTML tags for clean history
            var content = String(entry.html || '');
            content = content.replace(/<[^>]+>/g, ' ');
            content = content.replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"');
            content = content.replace(/\s+/g, ' ').trim();
            if (!content) continue;
            history.unshift({ role: role, content: content });
            count++;
        }
        return history;
    }

    // The plan is the first long assistant reply that is a plan, not a hunk dump.
    // Later sends keep that text. The last few turns are not a substitute for it.
    function notePlanCandidate(text) {
        if (_approvedPlan) return;
        const t = String(text || '').trim();
        if (t.length < 800) return;
        if (/<<<<<<< SEARCH/.test(t)) return;
        if (/^##\s+(?:Analyze|Plan)\b/m.test(t) || /\n##\s+(?:Analyze|Plan)\b/.test(t)) {
            _approvedPlan = t.slice(0, 12000);
        }
    }

    function noteSpecCandidate(text) {
        if (_approvedSpec) return;
        const t = String(text || '');
        if (!pathsFromAsk(t).length) return;
        _approvedSpec = t.slice(0, 12000);
    }

    function historyWithPlan(plan, recent) {
        const tail = (recent || []).slice(-4).map(function (m) {
            const c = String((m && m.content) || '');
            return { role: m.role, content: c.length > 1200 ? c.slice(0, 1200) + ' …' : c };
        });
        const p = String(plan || '').trim();
        if (!p) return tail;
        const head = p.length > 12000 ? p.slice(0, 12000) : p;
        return [{ role: 'assistant', content: head }].concat(tail.filter(function (m) {
            return !(m.role === 'assistant' && head.indexOf(String(m.content || '').slice(0, 80)) === 0);
        }));
    }

    function turnsWithoutFailedEdits(turns, openPath) {
        const open = String(openPath || '');
        return (turns || []).filter(function (m) {
            const c = String((m && m.content) || '');
            if (/This turn edits only|The previous reply was not applied|Reply with ONLY one hunk/i.test(c)) return false;
            if (open && m.role === 'assistant' && c.indexOf(open) !== -1 && /<<<<<<< SEARCH/.test(c)) return false;
            return true;
        });
    }

    // Live thinking trail in chat (visible + kept for daily agent analysis).
    function startLiveThinking(meta) {
        ensureThinkingStyles(document);
        try {
            const w = window._aiChatWin;
            if (w && !w.closed) ensureThinkingStyles(w.document);
        } catch (e0) { /* ignore */ }
        const id = 'think-' + Date.now() + '-' + Math.random().toString(36).slice(2, 7);
        const startedAt = Date.now();
        const entry = {
            who: 'Think',
            id: id,
            open: true,
            done: false,
            summary: '⏳ AI thinking…',
            steps: []
        };
        chatLog.push(entry);

        function find() {
            for (let i = chatLog.length - 1; i >= 0; i--) {
                if (chatLog[i].id === id) return chatLog[i];
            }
            return entry;
        }
        function addStep(text) {
            const e = find();
            e.steps.push(String(text));
            refreshChatViews();
        }
        function setSummary(text) {
            const e = find();
            e.summary = String(text);
            refreshChatViews();
        }
        if (meta && meta.agent) addStep('Agent: ' + meta.agent);
        if (meta && meta.phase) addStep('Phase: ' + meta.phase);
        if (meta && meta.model) addStep('Model: ' + meta.model);
        if (meta && meta.file) addStep('Open file: ' + meta.file);
        addStep('Preparing request…');
        setSummary('⏳ Thinking — ' + (meta && meta.phase ? meta.phase + ' / ' : '') + (meta && meta.model ? meta.model : 'model') + ' (0s)');

        const heartbeat = setInterval(function () {
            const secs = Math.round((Date.now() - startedAt) / 1000);
            const e = find();
            if (e.done) return;
            e.summary = '⏳ Still thinking — ' + (meta && meta.phase ? meta.phase + ' / ' : '')
                + (meta && meta.model ? meta.model : 'model') + ' (' + secs + 's)';
            // Refresh last wait step or append tick every 5s for the record
            if (secs > 0 && secs % 5 === 0) {
                const waitLabel = 'Waiting on model… ' + secs + 's elapsed';
                if (!e.steps.length || e.steps[e.steps.length - 1].indexOf('Waiting on model') !== 0) {
                    e.steps.push(waitLabel);
                } else {
                    e.steps[e.steps.length - 1] = waitLabel;
                }
            }
            refreshChatViews();
            if (typeof setStatus === 'function') {
                setStatus('AI thinking… ' + secs + 's (' + ((meta && meta.model) || '') + ')');
            }
        }, 1000);

        function finalize(ok, extraSteps) {
            clearInterval(heartbeat);
            const e = find();
            e.done = true;
            const secs = Math.round((Date.now() - startedAt) / 1000);
            (extraSteps || []).forEach(function (s) { e.steps.push(String(s)); });
            e.steps.push(ok ? ('Done in ' + secs + 's') : ('Failed after ' + secs + 's'));
            e.summary = (ok ? '🔍 AI thinking' : '⚠️ AI thinking (failed)')
                + ' (' + e.steps.length + ' steps, ' + secs + 's)';
            refreshChatViews();
            return e.steps.slice();
        }

        return { id: id, addStep: addStep, setSummary: setSummary, finalize: finalize, startedAt: startedAt };
    }

    // --- Attach/Detach is a VIEW TOGGLE of one chat, not two chats. ---
    //   attached:  sidebar shown in editor (uses real estate)
    //   detached:  sidebar hidden (real estate released), chat in own window
    function sidebarAttached() { return !_detached; }

    // --- Single view-state: considers BOTH close (collapse) and detach ----
    //   attached + open :  sidebar visible in editor (uses real estate)
    //   attached + closed: sidebar hidden, floating 💬 to reopen
    //   detached         : sidebar hidden (real estate released), chat in own window
    let _detached = false;
    let _closed = false;

    function sidebarAttached() { return !_detached; }

    function applyViewState() {
        try {
            const sidebar = document.getElementById('ai-chat-sidebar');
            const btn = document.getElementById('ai-chat-detach');
            const reopen = document.getElementById('ai-chat-reopen');
            // Hidden if closed OR detached; otherwise shown (flex child of .main,
            // so the editor expands to fill the freed space — pinned to edges).
            if (sidebar) sidebar.style.display = (_closed || _detached) ? 'none' : 'flex';
            if (reopen) reopen.style.display = _closed ? 'block' : 'none';
            if (btn) btn.textContent = _detached ? '⊞ Attach' : '⤢ Detach';
            try {
                document.dispatchEvent(new CustomEvent('ai2:chat-view', {
                    detail: { closed: _closed, detached: _detached }
                }));
            } catch (evErr) { /* ignore */ }
            if (window.AI2EditorCore && typeof window.AI2EditorCore.resizeEditor === 'function') {
                window.AI2EditorCore.resizeEditor();
            }
            // Keep the log in sync with whichever view is now active.
            if (_detached) {
                const w = window._aiChatWin;
                if (w && !w.closed) renderChatLog(w.document.getElementById('chat-messages'));
            } else {
                renderChatLog(document.getElementById('chat-messages'));
            }
        } catch (e) {
            console.error('[AI2EditorChat] applyViewState error', e);
        }
    }

    // --- Close / reopen the chat sidebar (collapse to free editor space). ---
    // Distinct from detach: closing keeps the chat attached but hidden, with a
    // floating 💬 button to bring it back. Detach moves it to a separate window.
    function initClose() {
        const closeBtn = document.getElementById('ai-chat-close');
        const reopenBtn = document.getElementById('ai-chat-reopen');
        if (closeBtn) closeBtn.addEventListener('click', function () {
            _closed = true;
            applyViewState();
        });
        if (reopenBtn) reopenBtn.addEventListener('click', function () {
            _closed = false;
            applyViewState();
        });
    }

    function initDetach() {
        const btn = document.getElementById('ai-chat-detach');
        const sidebar = document.getElementById('ai-chat-sidebar');
        if (!btn || !sidebar) return;

        btn.addEventListener('click', function () {
            try {
                if (!_detached) {
                    // --- Detach: release editor real estate, open chat window ---
                    _detached = true;
                    if (!window._aiChatWin || window._aiChatWin.closed) {
                        openDetachedWindow();
                    } else {
                        window._aiChatWin.focus();
                    }
                    applyViewState();
                } else {
                    // --- Re-attach: bring chat back into the editor sidebar ---
                    _detached = false;
                    if (window._aiChatWin && !window._aiChatWin.closed) {
                        window._aiChatWin.close();
                        window._aiChatWin = null;
                    }
                    applyViewState();
                }
            } catch (e) {
                console.error('[AI2EditorChat] detach toggle error', e);
                _detached = false;
                applyViewState();
            }
        });
    }

    function openDetachedWindow() {
        let w = null;
        try {
            w = window.open('', 'AI2ChatDetach',
                'width=420,height=700,left=' + (screen.width - 440) + ',top=40,resizable=yes');
        } catch (e) {
            console.error('[AI2EditorChat] window.open blocked', e);
            _detached = false; applyViewState(); return;
        }
        if (!w) { _detached = false; applyViewState(); return; }
        try {
            window._aiChatWin = w;
            w.document.write(
                '<!DOCTYPE html><html><head><meta charset="utf-8">' +
                '<title>AI Chat — editor</title>' +
                '<style>body{margin:0;font-family:system-ui,sans-serif;background:#1e1f22;color:#ddd;height:100vh;display:flex;flex-direction:column;}' +
                '#chat-messages{flex:1;overflow:auto;padding:8px;font-size:0.9em;}' +
                '#chat-input{flex:1;min-height:32px;max-height:200px;resize:none;overflow-y:hidden;padding:6px;border:1px solid #555;border-radius:3px;background:#1e1f22;color:#ddd;font:inherit;line-height:1.35;}' +
                '#send{background:#0e639c;color:#fff;border:none;padding:6px 12px;border-radius:3px;cursor:pointer;align-self:flex-end;}' +
                '.bar{display:flex;gap:6px;padding:6px;border-top:1px solid #555;align-items:flex-end;}' +
                '#chat-status{padding:4px 8px;font-size:11px;color:#9ecbff;border-top:1px solid #333;min-height:16px;}' +
                '#chat-status.err{color:#f88;}' +
                'h3{margin:0;padding:8px;background:#2b2b2b;font-size:13px;display:flex;justify-content:space-between;align-items:center;}' +
                '#attach{background:transparent;border:1px solid #555;color:#aaa;border-radius:3px;cursor:pointer;font-size:11px;padding:1px 6px;}</style>' +
                '</head><body>' +
                '<h3>AI Chat — detached <button id="attach">⊞ Attach</button></h3>' +
                '<div id="chat-messages"></div>' +
                '<div id="chat-status">Ready</div>' +
                '<div class="bar"><textarea id="chat-input" rows="1" placeholder="Describe the bug… vague asks get Clarify first. Enter send, Shift+Enter newline"></textarea>' +
                '<button id="send">Send</button></div>' +
                '</body></html>'
            );
            w.document.close();
            ensureThinkingStyles(w.document);
            renderChatLog(w.document.getElementById('chat-messages'));

            const dInput = w.document.getElementById('chat-input');
            const dSend = w.document.getElementById('send');
            const dMsgs = w.document.getElementById('chat-messages');
            const dStatus = w.document.getElementById('chat-status');
            const target = {
                messages: dMsgs,
                input: dInput,
                sendBtn: dSend,
                status: function (msg, isError) {
                    if (!dStatus) return;
                    dStatus.textContent = msg || '';
                    dStatus.className = isError ? 'err' : '';
                }
            };
            function fire() {
                const v = (dInput.value || '').trim();
                if (!v) return;
                dInput.value = '';
                autosizePrompt(dInput);
                try {
                    sendPrompt(v, target);
                } catch (err) {
                    console.error('[AI2EditorChat] send failed', err);
                    target.status('Send failed: ' + (err && err.message ? err.message : err), true);
                    recordMessage('AI', '<span style="color:#f66">Send failed: ' + escapeHtml(String(err && err.message ? err.message : err)) + '</span>');
                }
            }
            dSend.addEventListener('click', fire);
            wirePromptBox(dInput, fire);

            // "Attach" inside the detached window re-attaches into the editor.
            const attachBtn = w.document.getElementById('attach');
            if (attachBtn) attachBtn.addEventListener('click', function () {
                try {
                    if (window.opener && !window.opener.closed && window.opener._aiReattach) {
                        window.opener._aiReattach();
                    } else {
                        window.close();
                    }
                } catch (err) { window.close(); }
            });

            // Closing the detached window re-attaches into the editor automatically.
            w.addEventListener('beforeunload', function () {
                try {
                    window._aiChatWin = null;
                    if (_detached) { _detached = false; applyViewState(); }
                } catch (err) { /* non-fatal */ }
            });
        } catch (e) {
            console.error('[AI2EditorChat] openDetachedWindow error', e);
            _detached = false; applyViewState();
        }
    }

    // Called from the detached window's "Attach" button.
    window._aiReattach = function () {
        if (_detached) {
            _detached = false;
            if (window._aiChatWin && !window._aiChatWin.closed) {
                window._aiChatWin.close();
                window._aiChatWin = null;
            }
            applyViewState();
        }
    };

    function setStatus(msg, isError) {
        const el = document.getElementById('file-status');
        if (el) {
            el.textContent = msg;
            el.style.color = isError ? '#f66' : '#888';
        }
    }

    // --- AI suggestions (todo #2924: E1 approve, E2 new files, E3 per-block target, E8 reveal) ---
    // One entry per code block that names its own file. Each has its own
    // Approve/Reject; the pane shows one at a time and a small list to pick.
    let pendingSuggestions = [];    // [{ id, path, code, lang, source, exists, oldLines, busy }]
    let currentSuggestion = 0;
    let _suggestionSeq = 0;

    function samePathLoose(a, b) {
        if (window.AI2CodeBlocks && typeof window.AI2CodeBlocks.samePath === 'function') {
            return window.AI2CodeBlocks.samePath(a, b);
        }
        const n = function (x) { return String(x || '').trim().replace(/^\.\//, '').replace(/^Comserv\//, '').toLowerCase(); };
        return !!n(a) && n(a) === n(b);
    }

    function selectedSuggestion() {
        return pendingSuggestions[currentSuggestion] || null;
    }

    // E8: the Approve/Reject buttons live in the right rail, which starts
    // closed. Open it and scroll the suggestion into view whenever one arrives.
    function revealSuggestionPane() {
        try {
            if (window.AI2RightSidebar && typeof window.AI2RightSidebar.openDiff === 'function') {
                window.AI2RightSidebar.openDiff();
            } else {
                const rail = document.getElementById('editor-right-rail');
                if (rail) {
                    rail.style.display = 'flex';
                    if (rail.removeAttribute) rail.removeAttribute('data-right-closed');
                }
            }
        } catch (e) { /* non-fatal */ }
        try {
            const rail = document.getElementById('editor-right-rail');
            if (rail) rail.scrollTop = 0;
            const pane = document.getElementById('ai-diff-pane');
            if (pane && typeof pane.scrollIntoView === 'function') pane.scrollIntoView({ block: 'nearest' });
        } catch (e) { /* non-fatal */ }
    }

    function suggestionLabel(s) {
        if (s.kind === 'edit') {
            const sm = (window.AI2EditHunks && window.AI2EditHunks.summarize) ? window.AI2EditHunks.summarize(s.search, s.replace) : null;
            let t = s.path + ' — edit' + (s.hunk ? ' ' + s.hunk : '');
            if (s.match && s.match.ok) t += ' at line ' + s.match.line;
            else if (s.match && s.match.ok === false) t += ' (WILL NOT APPLY)';
            else if (s.exists === null) t += ' (checking file…)';
            if (sm) t += ' (-' + sm.removed + ' +' + sm.added + ' lines)';
            return t;
        }
        const kind = s.exists === false ? 'NEW file' : (s.exists === true ? 'replaces the whole file' : 'checking file…');
        const lines = String(s.code).split('\n').length;
        let t = s.path + ' — ' + kind + ' (' + lines + ' lines';
        if (s.exists === true && s.oldLines) t += ', was ' + s.oldLines;
        return t + ')';
    }

    function ensureQueueEl() {
        let q = document.getElementById('ai-diff-queue');
        if (q) return q;
        const content = document.getElementById('ai-diff-content');
        if (!content || !content.parentNode || !document.createElement) return null;
        q = document.createElement('div');
        q.id = 'ai-diff-queue';
        q.style.cssText = 'margin:4px 0;display:flex;flex-wrap:wrap;gap:4px;';
        content.parentNode.insertBefore(q, content);
        return q;
    }

    function renderSuggestions() {
        const pane = document.getElementById('ai-diff-pane');
        const content = document.getElementById('ai-diff-content');
        const status = document.getElementById('ai-diff-status');
        const approveBtn = document.getElementById('ai-approve-btn');
        const rejectBtn = document.getElementById('ai-reject-btn');
        if (!pane || !content) return;
        if (!pendingSuggestions.length) {
            pane.style.display = 'none';
            content.textContent = '';
            const q0 = document.getElementById('ai-diff-queue');
            if (q0) q0.innerHTML = '';
            return;
        }
        if (currentSuggestion >= pendingSuggestions.length) currentSuggestion = pendingSuggestions.length - 1;
        const s = selectedSuggestion();
        if (s.kind === 'edit') renderEditDiff(content, s); else content.textContent = s.code;
        if (status) {
            status.textContent = ' — ' + (currentSuggestion + 1) + ' of ' + pendingSuggestions.length + ': '
                + suggestionLabel(s) + (s.kind === 'edit' ? '. Review the change, then Approve to apply it.' : '. Review, then Approve to save.');
        }
        const blocked = !!(s.guard && s.guard.elision && s.guard.elision.length)
            || !!(s.kind === 'edit' && s.match && s.match.ok === false);
        if (approveBtn) {
            approveBtn.disabled = !!s.busy || blocked;
            approveBtn.textContent = s.armed ? 'Approve anyway' : (s.kind === 'edit' ? 'Approve edit' : 'Approve');
        }
        if (rejectBtn) rejectBtn.disabled = !!s.busy;
        let warn = document.getElementById('ai-diff-warn');
        if (!warn && content.parentNode && document.createElement) {
            warn = document.createElement('div');
            warn.id = 'ai-diff-warn';
            warn.style.cssText = 'margin:4px 0;padding:4px 6px;border:1px solid #c62828;background:#3b1f1f;color:#ff8a80;font-size:12px;';
            content.parentNode.insertBefore(warn, content);
        }
        if (warn) {
            const wt = guardWarningText(s);
            warn.textContent = wt ? (wt + (s.armed ? ' Click "Approve anyway" to save it regardless.' : (blocked ? '' : ' You will be asked to confirm.'))) : '';
            warn.style.display = wt ? 'block' : 'none';
        }
        const q = ensureQueueEl();
        if (q) {
            q.innerHTML = '';
            if (pendingSuggestions.length > 1) {
                pendingSuggestions.forEach(function (it, i) {
                    const b = document.createElement('button');
                    b.type = 'button';
                    b.textContent = it.kind === 'edit' ? it.path + ' #' + (it.hunk || i + 1) : it.path;
                    b.title = 'Show this suggestion';
                    b.style.cssText = 'font-size:11px;padding:1px 6px;border-radius:3px;cursor:pointer;border:1px solid #555;'
                        + (i === currentSuggestion ? 'background:#0e639c;color:#fff;' : 'background:#3c3f41;color:#ddd;');
                    b.addEventListener('click', function () { currentSuggestion = i; renderSuggestions(); });
                    q.appendChild(b);
                });
                const editSugs = pendingSuggestions.filter(function (x) { return x.kind === 'edit'; });
                if (editSugs.length > 1) {
                    const ab = document.createElement('button');
                    ab.type = 'button';
                    ab.id = 'ai-approve-all-btn';
                    ab.textContent = 'Approve all ' + editSugs.length + ' edits';
                    ab.title = 'Apply every edit in one all-or-nothing request';
                    ab.disabled = editSugs.some(function (x) {
                        return x.busy || (x.guard && x.guard.elision && x.guard.elision.length) || (x.match && x.match.ok === false);
                    });
                    ab.style.cssText = 'font-size:11px;padding:1px 8px;border-radius:3px;cursor:pointer;border:1px solid #2e7d32;background:#2e7d32;color:#fff;margin-left:6px;';
                    ab.addEventListener('click', approveAllEdits);
                    q.appendChild(ab);
                }
            }
        }
        pane.style.display = 'block';
    }

    // Find out whether the target exists (and how long it is) so the pane says
    // "NEW file" or "replaces the whole file" before the user approves.
    // E4/E7: warn before Approve about elision markers, a big shrink and TLS
    // verification being turned off. The server checks the same things.
    function refreshGuard(s) {
        const scanFn = (window.AI2ContentGuard && typeof window.AI2ContentGuard.scan === 'function') ? window.AI2ContentGuard.scan : null;
        if (s.kind === 'edit') {
            // E4b: apply the hunk to the current text (same whole-line, exactly-once rule as the server)
            // and scan the result. The server re-checks against the file on disk.
            s.match = null;
            let after = null;
            if (s.exists === false) {
                s.match = { ok: false, code: 'no_file', reason: 'the file does not exist (a hunk edits an existing file)' };
            } else if (typeof s.oldContent === 'string' && window.AI2EditHunks) {
                const r = window.AI2EditHunks.applyOne(s.oldContent, s.search, s.replace);
                if (r.ok) { s.match = { ok: true, line: r.line }; after = r.text; }
                else s.match = { ok: false, code: r.code, reason: r.reason };
            }
            s.guard = scanFn
                ? (after !== null ? scanFn(s.oldContent, after) : scanFn(null, s.replace))
                : { elision: [], tls: [], shrink: [] };
            if (s.srvGuard) {
                ['elision', 'tls', 'shrink'].forEach(function (k) {
                    (s.srvGuard[k] || []).forEach(function (m) { if (s.guard[k].indexOf(m) === -1) s.guard[k].push(m); });
                });
            }
            return;
        }
        s.guard = scanFn
            ? scanFn(s.exists === false ? null : (s.oldContent === undefined ? null : s.oldContent), s.code)
            : { elision: [], tls: [], shrink: [] };
        if (s.srvGuard) {
            ['elision', 'tls', 'shrink'].forEach(function (k) {
                (s.srvGuard[k] || []).forEach(function (m) { if (s.guard[k].indexOf(m) === -1) s.guard[k].push(m); });
            });
        }
    }

    // E4b: show one SEARCH/REPLACE hunk as a real line diff (red removed, green added).
    function renderEditDiff(content, s) {
        content.textContent = '';
        const H = window.AI2EditHunks;
        if (!H || !document.createElement) {
            content.textContent = '<<<<<<< SEARCH\n' + s.search + '=======\n' + s.replace + '>>>>>>> REPLACE';
            return;
        }
        const head = document.createElement('div');
        head.style.cssText = 'color:#7fb7ff;white-space:pre;';
        head.textContent = '@@ ' + s.path + (s.match && s.match.ok ? ' — line ' + s.match.line : '') + ' @@';
        content.appendChild(head);
        const css = {
            '+': 'background:#12361f;color:#8fe3a2;white-space:pre;',
            '-': 'background:#3b1f1f;color:#ff9d9d;white-space:pre;',
            ' ': 'color:#bbb;white-space:pre;'
        };
        H.diffLines(s.search, s.replace).forEach(function (row) {
            const d = document.createElement('div');
            d.style.cssText = css[row.t] || css[' '];
            d.textContent = row.t + ' ' + row.s;
            content.appendChild(d);
        });
    }

    function guardWarningText(s) {
        const g = s.guard || {};
        const parts = [];
        if (s.kind === 'edit' && s.match && s.match.ok === false) parts.push('WILL NOT APPLY — ' + s.match.reason + '.');
        if (s.serverReason) parts.push('The server refused this edit: ' + s.serverReason + '.');
        if (g.elision && g.elision.length) parts.push('NOT SAVEABLE — the code leaves part of the file out ("' + g.elision[0] + '"). Ask for the complete file.');
        if (g.tls && g.tls.length) parts.push('TLS verification is turned off: ' + g.tls.join(', ') + '.');
        if (g.shrink && g.shrink.length) parts.push('Big change: ' + g.shrink.join('; ') + '.');
        return parts.join(' ');
    }

    function probeSuggestionTarget(s) {
        if (samePathLoose(s.path, currentFilePath())) {
            const ed = getEditor();
            s.exists = true;
            try {
                s.oldContent = ed ? String(ed.getValue()) : undefined;
                s.oldLines = s.oldContent ? s.oldContent.split('\n').length : 0;
            } catch (e) { s.oldLines = 0; }
            refreshGuard(s);
            return Promise.resolve();
        }
        return fetch('/ai2/load_file?path=' + encodeURIComponent(s.path), { credentials: 'same-origin' })
            .then(function (res) {
                if (res.status === 404) { s.exists = false; refreshGuard(s); return null; }
                if (!res.ok) { s.exists = null; refreshGuard(s); return null; }
                return res.json().then(function (d) {
                    s.exists = true;
                    s.oldContent = d && typeof d.content === 'string' ? d.content : undefined;
                    s.oldLines = s.oldContent ? s.oldContent.split('\n').length : 0;
                    refreshGuard(s);
                });
            })
            .catch(function () { s.exists = null; refreshGuard(s); });
    }

    function showSuggestions(list) {
        pendingSuggestions = (list || []).map(function (t) {
            _suggestionSeq += 1;
            return { id: _suggestionSeq, path: t.path, code: t.code, lang: t.lang || '', source: t.source || '',
                     kind: t.kind === 'edit' ? 'edit' : 'file', search: t.search, replace: t.replace, hunk: t.hunk || 0,
                     exists: null, oldLines: 0, busy: false, armed: false, guard: { elision: [], tls: [], shrink: [] } };
        });
        pendingSuggestions.forEach(refreshGuard);
        currentSuggestion = 0;
        renderSuggestions();
        revealSuggestionPane();
        const probes = pendingSuggestions.map(function (s) {
            return probeSuggestionTarget(s).then(function () {
                if (pendingSuggestions.indexOf(s) !== -1) renderSuggestions();
            });
        });
        Promise.all(probes).then(function () {
            if (!pendingSuggestions.length) return;
            renderSuggestions();
            announcePendingDecisions();
        });
    }

    function announcePendingDecisions() {
        const byPath = {};
        pendingSuggestions.forEach(function (s) {
            byPath[s.path] = (byPath[s.path] || 0) + 1;
        });
        const where = Object.keys(byPath).map(function (p) { return byPath[p] + ' on ' + p; }).join(', ');
        const dead = pendingSuggestions.filter(function (s) {
            return s.kind === 'edit' && s.match && s.match.ok === false;
        });
        let msg;
        if (dead.length === pendingSuggestions.length) {
            msg = pendingSuggestions.length + ' edit(s) are shown (' + where
                + '), but none match the file. Nothing was changed. Reject them.';
        } else {
            msg = pendingSuggestions.length + ' edit(s) need your decision (' + where
                + '). Approve or Reject them in the diff pane on the right. Nothing is saved until you Approve.';
            if (dead.length) msg += ' ' + dead.length + ' of them do not match and cannot be approved.';
        }
        recordMessage('AI', '<span style="color:#ffd27a;">[needs you]</span> ' + escapeHtml(msg));
        setStatus(msg, dead.length === pendingSuggestions.length);
    }

    function removeSuggestion(s) {
        const i = pendingSuggestions.indexOf(s);
        if (i === -1) return;
        pendingSuggestions.splice(i, 1);
        if (i < currentSuggestion) currentSuggestion -= 1;
        if (currentSuggestion >= pendingSuggestions.length) currentSuggestion = Math.max(0, pendingSuggestions.length - 1);
        renderSuggestions();
    }

    function clearSuggestion() {
        pendingSuggestions = [];
        currentSuggestion = 0;
        renderSuggestions();
    }

    function loadCurrentFileContent() {
        if (window.AI2Wysiwyg && typeof window.AI2Wysiwyg.flushToAce === 'function') {
            window.AI2Wysiwyg.flushToAce();
        }
        const ed = getEditor();
        if (ed) {
            try {
                const v = ed.getValue();
                if (v && v.length) return Promise.resolve(v);
            } catch (e) { /* Ace not ready */ }
        }
        const path = currentFilePath();
        if (!path || !window.AI2EditorCore || typeof window.AI2EditorCore.loadFileContent !== 'function') {
            return Promise.resolve('');
        }
        return window.AI2EditorCore.loadFileContent(path)
            .then(function (data) { return data && data.content ? data.content : ''; })
            .catch(function () { return ''; });
    }

    /* AI2_ATTACH_DECISION_START */
    const DEFAULT_APP_PATHS = [
        'lib/Comserv/Controller/AI2.pm',
        'lib/Comserv/Model/AI2/Chat.pm',
        'lib/Comserv/Model/AI2/CodeRead.pm',
        'lib/Comserv/Model/AI2/Router.pm'
    ];

    // A how-to URL is not an ask about the editor. Todo 2735: the HealthKitchen
    // brief contained http://host/ai2/editing_widget_popup and that alone made
    // isAboutAiEditor true, so the named Result files were never loaded.
    function textWithoutInstructionUrls(text) {
        return String(text || '')
            .replace(/https?:\/\/[^\s<>"')\]]+/gi, ' ')
            .replace(/(?:^|[\s`'"(:=])\/ai2\/editing_widget_popup\b/gi, ' ');
    }

    function promptNamedSourcePaths(text) {
        const raw = String(text || '');
        const re = /(?:^|[\s`'"(=:,])((?:Comserv\/)?(?:lib|root|script|t)\/[A-Za-z0-9_./-]+\.(?:pm|tt|js|pl|t))/gi;
        const out = [];
        let m;
        while ((m = re.exec(raw)) !== null) {
            const p = m[1].replace(/^Comserv\//i, '');
            if (out.indexOf(p) === -1) out.push(p);
        }
        return out;
    }

    // Drop the lines this client appends, and a "do not edit PATH" mention,
    // so those paths are not treated as the work.
    function pathsFromAsk(text) {
        let body = String(text || '');
        body = body.replace(/\n*This turn edits only[\s\S]*$/i, '');
        body = body.replace(/\n*The previous reply was not applied[\s\S]*$/i, '');
        body = body.replace(/\bdo not (?:edit|touch|change)\b[^\n]*/gi, ' ');
        return promptNamedSourcePaths(body);
    }

    // The editor always opens the page it was launched from. That file stays
    // in the editor. It is not the work when this prompt, or an earlier user
    // message in the chat, names other source files.
    function workPathsForPrompt(prompt, openPath, priorText) {
        const open = String(openPath || '');
        const asked = pathsFromAsk(prompt).filter(function (p) { return p !== open; });
        if (asked.length) return asked;
        if (pathsFromAsk(prompt).length) return [];
        const fromPrior = pathsFromAsk(priorText).filter(function (p) { return p !== open; });
        if (fromPrior.length) return fromPrior;
        const fromSpec = pathsFromAsk(_approvedSpec).filter(function (p) { return p !== open; });
        if (fromSpec.length) return fromSpec;
        return pathsFromAsk(_approvedPlan).filter(function (p) { return p !== open; });
    }

    // eval #31: attach the four AI2 sources only when the ask is about the
    // editor itself. Do not count /ai2/ that appears only in a how-to URL.
    function isAboutAiEditor(text, openPath) {
        const p = textWithoutInstructionUrls(text).toLowerCase()
            + ' ' + String(openPath || '').toLowerCase();
        return /\bai2\b|ai editor|ai-editor|chat with ai|\bchat\.pm\b|\brouter\.pm\b|coderead|\/ai2\//.test(p);
    }

    // Named lib/root/script/t paths always load, including on a review brief
    // (wantEval). The launch file is added by the caller when it is a source
    // path; a .tt buffer is sent as content, not fetched again.
    function evalFetchPaths(openPath, promptText) {
        const paths = promptNamedSourcePaths(promptText);
        if (isAboutAiEditor(promptText, openPath)) {
            DEFAULT_APP_PATHS.forEach(function (p) {
                if (paths.indexOf(p) === -1) paths.push(p);
            });
        }
        if (openPath && /^(lib|root\/static|sql|script|t)\//.test(openPath)
            && paths.indexOf(openPath) === -1) {
            paths.unshift(openPath);
        }
        return paths;
    }

    function evalAttachPlan(openPath, openContent, promptText) {
        const fetchPaths = evalFetchPaths(openPath, promptText).slice();
        const buffer = !!(openPath && openContent && String(openContent).length
            && !/^(lib|root\/static|sql|script|t)\//.test(openPath));
        return {
            bufferPath: buffer ? openPath : '',
            fetchPaths: buffer
                ? fetchPaths.filter(function (p) { return p !== openPath; })
                : fetchPaths
        };
    }
    /* AI2_ATTACH_DECISION_END */

    // Infer related controller / pipeline files from an opened template or page path.
    // Beefed up: uses getEditorContext() to handle cases where the *open file* (the one being edited)
    // differs from the *analyzed page/endpoint* (e.g. fix a failing page by opening editor elsewhere;
    // error message usually provided in prompt).
    // Also extracts file paths from error messages/stack traces.
    // Prefers AI2 paths during legacy->AI2 refactor. Tries legacy resolve_route for accuracy if available.
    // Enables earlier auto-knowledge of the "background pipeline" (controller action, stash population,
    // models, includes, date logic, action bars, etc.).
    async function inferRelatedPipelineFiles(openPath, promptHint = '') {
        const related = [];
        // The prompt's named sources are the investigation set. Do not also
        // pull the launch page's controller (the editor is often opened from
        // an unrelated page, and that file then fills the prompt budget).
        const hint = String(promptHint || '').replace(
            /\bdo not (?:edit|touch|change)\s+(?:lib|root|script|t)\/[\w\/.-]+\.(?:pm|tt|js|pl|t)/gi, ' ');
        const named = promptNamedSourcePaths(hint);
        if (named.length) {
            // The named files are the whole set. A path like Model/AI2/Router.pm
            // used to look like "this ask is about the editor" and the four
            // editor sources were added on top, which pushed the prompt over
            // the size that grok-4.7 will answer.
            named.forEach(function (p) {
                if (related.indexOf(p) === -1) related.push(p);
            });
            return related;
        }
        const ctx = getEditorContext();
        const primary = openPath || ctx.openFile || '';
        if (!primary && !ctx.currentPage) return related;

        const candidates = new Set();
        if (primary) candidates.add(primary);
        if (ctx.currentPage) candidates.add(ctx.currentPage);
        if (ctx.pageVsFileDiffer) {
            // When they differ, still try to resolve the "real" page
            candidates.add(ctx.currentPage);
        }

        // Error message / stack trace extraction (common when fixing load failures)
        if (promptHint) {
            const errPaths = promptHint.match(/(?:lib|root|script|Comserv)\/[\w\/.-]+\.(?:pm|tt|js|pl)/gi) || [];
            errPaths.forEach(p => candidates.add(p.replace(/^Comserv\//, '')));
            // Also look for common error indicators pointing at Planning etc.
            if (/planning|daily|DailyPlan/i.test(promptHint)) {
                candidates.add('lib/Comserv/Controller/Planning.pm');
            }
        }

        for (let cand of candidates) {
            if (!cand) continue;
            const p = cand.toLowerCase();

            // Try to get better mapping via legacy resolve_route (still useful during AI2 refactor;
            // returns controller + template). Non-blocking.
            try {
                const url = '/ai/resolve_route?path=' + encodeURIComponent(cand);
                const r = await fetch(url, { credentials: 'include' }).then(res => res.ok ? res.json() : null).catch(() => null);
                if (r && r.controller) {
                    const ctrlPath = r.controller.replace(/\./g, '/').replace('Comserv::Controller::', 'lib/Comserv/Controller/') + '.pm';
                    if (ctrlPath && !related.includes(ctrlPath)) related.push(ctrlPath);
                }
                if (r && r.template) {
                    if (!related.includes(r.template)) related.push(r.template);
                }
            } catch (e) { /* ignore, fall back to heuristics */ }

            // Template -> controller heuristics (Catalyst / TT conventions)
            if (p.endsWith('.tt') || p.includes('/root/')) {
                if (p.includes('dailyplan') || p.includes('planning/daily')) {
                    related.push('lib/Comserv/Controller/Planning.pm');
                }
                const match = p.match(/root\/(?:admin\/)?([^\/]+)\/.*\.tt$/);
                if (match) {
                    let ctrl = 'lib/Comserv/Controller/' + match[1].charAt(0).toUpperCase() + match[1].slice(1) + '.pm';
                    if (!related.includes(ctrl)) related.push(ctrl);
                }
                if (p.includes('/admin/')) {
                    const adminMatch = p.match(/root\/admin\/([^\/]+)\//);
                    if (adminMatch) {
                        const ctrl = 'lib/Comserv/Controller/Admin/' + adminMatch[1].charAt(0).toUpperCase() + adminMatch[1].slice(1) + '.pm';
                        if (!related.includes(ctrl)) related.push(ctrl);
                    }
                }
            } else if (p.endsWith('.pm')) {
                // If a controller is primary, pull its likely template too for context
                if (!related.includes(cand)) related.push(cand);
                // crude reverse
                const ctrlName = cand.split('/').pop().replace('.pm', '');
                const possibleTpl = 'root/' + ctrlName.toLowerCase() + '/' + ctrlName.toLowerCase() + '.tt'; // rough
                // better: we already have the open file
            }

            // Core editor sources only when the ask is about the editor.
            // The page the editor was opened from is not that ask.
            if (isAboutAiEditor(promptHint, '')) {
                DEFAULT_APP_PATHS.forEach(function (f) {
                    if (!related.includes(f)) related.push(f);
                });
            }
        }

        // Dedup
        return [...new Set(related)];
    }

    function isEvaluatePrompt(text) {
        const p = String(text || '').toLowerCase();
        if (/\bevaluat/.test(p)) return true;
        if (/\bread.{0,30}\bevaluat/.test(p)) return true;
        if (/\b(look at|look over|review|inspect)\b/.test(p) && /\b(code|file|source)\b/.test(p)) return true;
        return false;
    }

    function fetchLoadFile(path) {
        return fetch('/ai2/load_file?path=' + encodeURIComponent(path), { credentials: 'include' })
            .then(function (res) { return res.json(); })
            .then(function (data) {
                if (data && data.content) return { path: path, content: data.content };
                return null;
            })
            .catch(function () { return null; });
    }

    function loadFilesForEval(openPath, openContent, promptText) {
        const plan = evalAttachPlan(openPath, openContent, promptText);
        return Promise.all(plan.fetchPaths.map(fetchLoadFile)).then(function (rows) {
            const got = rows.filter(Boolean);
            if (plan.bufferPath) {
                return [{ path: plan.bufferPath, content: openContent }].concat(got);
            }
            if (!got.length && openPath && openContent && String(openContent).length) {
                return [{ path: openPath, content: openContent }];
            }
            return got;
        });
    }

    // Total cap so a turn never ships 200K+ chars to a free model (eval #31).
    const MAX_PROMPT_FILE_CHARS = 90000;
    function filesToPromptBlob(files) {
        if (!files || !files.length) return '';
        let left = MAX_PROMPT_FILE_CHARS;
        const out = [];
        files.forEach(function (f) {
            if (left <= 2000) {
                out.push('[FILE: ' + f.path + '] (not attached: size limit; ask with [READ_FILE: ' + f.path + ':START-END])');
                return;
            }
            const full = String(f.content || '');
            const cap = Math.min(48000, left);
            let body = full.slice(0, cap);
            if (full.length > cap) {
                body += '\n... [cut at ' + cap + ' of ' + full.length + ' chars; ask with [READ_FILE: ' + f.path + ':START-END]]';
            }
            left -= body.length;
            out.push('[FILE: ' + f.path + '] (live /ai2/load_file)\n```\n' + body + '\n```');
        });
        return out.join('\n\n');
    }

    function isDiskCapabilityPrompt(text) {
        const p = String(text || '').toLowerCase();
        if (/\b(how do i|please fix|refactor|implement)\b/.test(p)) return false;
        if (/\b(what|which)\s+files\b/.test(p)) return true;
        if (/\bon disk\b/.test(p) && /\b(read|able|access|see|open)\b/.test(p)) return true;
        if (/\bable(?:\s+to)?\s+read\b/.test(p)) return true;
        if (/\b(can|could|do)\s+you\b/.test(p) && /\b(read|access|see)\b/.test(p)
            && /\b(file|files|code|disk|source)\b/.test(p)) return true;
        return false;
    }

    function flattenTree(nodes, depth, acc) {
        if (!nodes || !nodes.length) return acc;
        depth = depth || 0;
        acc = acc || [];
        for (let i = 0; i < nodes.length && acc.length < 80; i++) {
            const n = nodes[i];
            if (!n) continue;
            const pad = new Array(depth + 1).join('  ');
            acc.push(pad + (n.type === 'dir' ? n.name + '/' : n.name));
            if (n.type === 'dir' && n.children && depth < 1) {
                flattenTree(n.children.slice(0, 14), depth + 1, acc);
            }
        }
        return acc;
    }

    function finishSend(target, sendBtn, msg, status, isError) {
        if (sendBtn) { sendBtn.disabled = false; sendBtn.textContent = 'Send'; }
        recordMessage('AI', '<span style="color:#7fb7ff;font-size:0.85em;">[live-read]</span> '
            + escapeHtml(msg).replace(/\n/g, '<br>'));
        if (target.status) target.status(status || 'Live read', isError);
    }

    function liveAnswerDiskQuestion(prompt, target, sendBtn) {
        const open = currentFilePath() || '(none open)';
        return fetch('/ai2/file_tree', { credentials: 'include' })
            .then(function (res) { return res.json(); })
            .then(function (data) {
                const lines = flattenTree((data && data.tree) || []);
                const msg = 'Yes. Live read from this app via GET /ai2/file_tree (not Hy3).\n'
                    + 'Allowed tops: lib/, root/, sql/, script/, t/. Secrets (.env, keys) refused.\n'
                    + 'Currently open: ' + open + '\n\n'
                    + (lines.length ? lines.join('\n') : '(tree empty or not authorized)')
                    + '\n\nOpen a file in Project, or name a path such as lib/Comserv/Model/AI2/Chat.pm';
                finishSend(target, sendBtn, msg, 'Live file-tree read');
            })
            .catch(function (err) {
                finishSend(target, sendBtn, 'Live read failed: ' + (err && err.message ? err.message : err),
                    'Live read failed', true);
            });
    }


    // --- Agent + phase (clarify → analyze → plan → verify → implement) ---
    // Planning local hints (nimble/tev1) for DailyPlan work when the user
    // actually picks them. Header select wins only after a change event.
    // Otherwise send empty so the server Router classifies
    // (SuperGrok if allotment OK, else paid, else free).
    const CLARIFY_MODEL = 'ollama|tev1:0.8b';
    const ANALYZE_MODEL = 'ollama|nimble';
    const PLAN_MODEL    = 'ollama|nimble';
    const IMPLEMENT_MODEL = 'openrouter|nvidia/nemotron-3.5-lightning:free';   // Nov 22 2026: north-mini gone from OpenRouter
    let _userPickedModel = false;
    let _escalatedThisSend = false;
    let _editorPhase = 'analyze'; // clarify | analyze | plan | implement
    let _planApproved = false;
    let _approvedPlan = '';
    let _approvedSpec = '';
    // Pending clarify session: original vague ask + gap questions awaiting answers.
    let _clarifySession = null; // { original, gaps, askedAt }
    // 2026-10-15: one conversation per open file. Server only knows history we
    // send, so keep a short raw-text history (no file blobs) and the first ask.
    let _editorConv = { id: null, file: null, firstAsk: '', history: [] };
    const EDITOR_RETRY_MODEL = 'openrouter|google/gemma-4-31b-it:free';
    function editorConvFor(filePath) {
        const f = filePath || '';
        if (_editorConv.file !== f) {
            _editorConv = { id: null, file: f, firstAsk: '', history: [] };
        }
        return _editorConv;
    }

    function currentEditorAgentId() {
        const sel = document.getElementById('ai-editor-agent');
        const v = sel && sel.value ? sel.value : 'programming';
        return v || 'programming';
    }

    function currentEditorPhase() {
        const sel = document.getElementById('ai-editor-phase');
        if (sel && sel.value) _editorPhase = sel.value;
        return _editorPhase || 'analyze';
    }

    function setEditorPhase(phase) {
        _editorPhase = phase || 'analyze';
        const sel = document.getElementById('ai-editor-phase');
        if (sel) sel.value = _editorPhase;
        const badge = document.getElementById('ai-editor-phase-badge');
        if (badge) {
            badge.textContent = 'Phase: ' + _editorPhase + (_planApproved ? ' (plan approved)' : '');
        }
    }

    function resolveEditorModel(phase) {
        const filePath = currentFilePath() || '';
        const isPlanningContext = /dailyplan|planning|todo.*sort|focus.*queue/i.test(filePath) ||
                                  /daily.*plan|planning.*page/i.test(document.title || '');

        // Header model select usually wins, but for planning/DailyPlan analysis we bias
        // hard toward local nimble (the model actually used for todo/daily planning sort).
        const picked = (window.ComservChat && ComservChat.modelSelect)
            ? ComservChat.modelSelect.getSelectedValue()
            : '';
        // Header pick wins only after the user changes the dropdown.
        // Otherwise return empty so the server Router classifies.
        if (_userPickedModel && picked) {
            if (isPlanningContext && (phase === 'plan' || phase === 'analyze')) {
                return picked || PLAN_MODEL;
            }
            if (phase === 'clarify') return picked || CLARIFY_MODEL;
            if (phase === 'implement') return picked || IMPLEMENT_MODEL;
            if (phase === 'plan') return picked || PLAN_MODEL;
            return picked || ANALYZE_MODEL;
        }
        return '';
    }

    // todo #2924 E5: a long or structured ask is a spec, not a thin ask. It must
    // never be held at the Clarify gate (a precise 2,000-character spec was
    // blocked with "what should happen instead?" because it contained "fail").
    // Long = roughly 400+ characters; structured = two or more numbered/bulleted
    // items, or a named source path.
    const LONG_ASK_CHARS = 400;
    function isLongOrStructuredAsk(prompt) {
        const p = String(prompt || '').trim();
        if (p.length >= LONG_ASK_CHARS) return true;
        const items = p.split(/\r?\n/).filter(function (l) { return /^\s*(?:\d+[.)]|[-*•])\s+\S/.test(l); });
        if (items.length >= 2) return true;
        if (p.length >= 60 && promptNamedSourcePaths(p).length >= 1) return true;
        return false;
    }

    // Local gap detection — no tokens. Used before any clarify/analyze model call.
    function promptGaps(prompt, filePath) {
        const p = String(prompt || '').trim();
        const lower = p.toLowerCase();
        const gaps = [];
        const longAsk = isLongOrStructuredAsk(p);
        if (longAsk) {
            // Only the "this is a pasted server log" question can still apply.
            if (/SQL_[A-Z_]+\s*=>/.test(p) || /Address already in use/i.test(p) || /failed to listen to port/i.test(p)) {
                gaps.push('That looks like a server log paste. What do you want fixed — the bug behind it, or help reading the log?');
            }
            return gaps;
        }
        if (p.length < 40) {
            gaps.push('What exactly is broken or missing? (one sentence symptom)');
        }
        const hasSite = /\b(sitename|site\s*name|3d|bmaster|csc|forager|brew)\b/i.test(p);
        if (!hasSite && /\b(site|nav|menu|feature|addon|module)\b/i.test(lower)) {
            gaps.push('Which sitename / host is this on? (e.g. 3d, CSC, BMaster)');
        }
        const hasPath = /(?:^|\s)(?:lib\/|root\/|Comserv\/|[\w.-]+\.(?:pm|tt|js|sql))\b/.test(p)
            || (filePath && filePath.length > 0);
        if (!hasPath && /\b(bug|broken|fix|error|fail|not work|missing|gate|nav)\b/i.test(lower)) {
            gaps.push('Any file/module path you already suspect, or should we search from Root/nav?');
        }
        // Expected-behaviour question: short asks only (E5).
        if (p.length < 200 && /\b(not work|broken|fail|wrong|missing|no .+ feature)\b/i.test(lower)
            && !/\b(expected|should|want|instead)\b/i.test(lower)) {
            gaps.push('What should happen instead? (expected behavior)');
        }
        // Only ask for repro steps when the ask is BOTH short AND bug-shaped.
        // Todo #2739: this used to fire for ANY prompt under 200 chars without
        // repro keywords, on the popup's default analyze phase — so a normal
        // brief was swallowed into Clarify and Send produced no request at all.
        const bugShaped = /\b(bug|broken|fix|error|fail|not work|wrong|crash)\b/i.test(lower);
        if (bugShaped && !/\b(repro|steps|when i|after i|click|login|guest)\b/i.test(lower) && p.length < 120) {
            gaps.push('How do you reproduce it? (short steps)');
        }
        if (/\b(addon|feature)\b/i.test(lower) && !/\b(site_modules|enabled_modules|hosting|nav)\b/i.test(lower)) {
            gaps.push('Is this a site *feature* (nav/module enablement) or something else?');
        }
                if (/SQL_[A-Z_]+\s*=>/.test(p) || /Address already in use/i.test(p) || /failed to listen to port/i.test(p)) {
            gaps.push('That looks like a server log paste. What do you want fixed — the bug behind it, or help reading the log?');
        }
        // Dedup, max 4
        const out = [];
        gaps.forEach(function (g) { if (out.indexOf(g) === -1) out.push(g); });
        return out.slice(0, 4);
    }

    function looksLikeLogNoise(prompt) {
        const p = String(prompt || '');
        let hits = 0;
        if (/SQL_[A-Z_]+\s*=>/.test(p)) hits++;
        if (/Address already in use/i.test(p)) hits++;
        if (/Exiting eval via next/i.test(p)) hits++;
        if (/failed to listen to port/i.test(p)) hits++;
        if (/_initialize_ai_chat_schema/i.test(p)) hits++;
        if (/HTTP\/Server\/PSGI/i.test(p)) hits++;
        if (/\[workstation \(Standalone\):\d+\]/.test(p)) hits++;
        if (/SQL_QUOTED_IDENTIFIER_CASE/i.test(p)) hits++;
        if (/shanta@workstation:/i.test(p)) hits++;
        return hits >= 2;
    }

    // Free code models often invent tool calls or echo shell noise instead of analyzing.
    function looksLikeJunkAnalyzeReply(text, phase) {
        const t = String(text || '').trim();
        if (!t) return true;
        if (looksLikeLogNoise(t)) return true;
        if (/^\{\s*"source"\s*:/.test(t)) return true;
        if (/^[\[{]/.test(t) && /[\]}]$/.test(t)) {
            try { JSON.parse(t); return true; } catch (e) { /* not pure JSON */ }
        }
        if (/\[ACTION:\s*\{/i.test(t) && t.length < 800) return true;
        if (/^\s*\[ACTION:/i.test(t)) return true;
        if ((phase === 'analyze' || phase === 'plan' || phase === 'clarify')
            && (/list_files|read_file|run_terminal|\[run,\s*cwd=/i.test(t))
            && !/root cause|enabled_modules|SiteModule|can_beekeep/i.test(t)) {
            return true;
        }
        if ((t.match(/\[run,\s*cwd=/gi) || []).length >= 3) return true;
        if ((phase === 'plan' || phase === 'implement') && t.length < 800
            && !/##\s*Plan/.test(t) && !/SEARCH\/REPLACE/.test(t) && !/\[READ_FILE:/.test(t)
            && /\b(I am checking|I'm checking|I will check|I'll check|checking the existing|Loading the|Loading those|I'll load|I will load|Let me start|Now I'll)\b/i.test(t)) {
            return true;
        }
        // An implement reply that only narrates, or cites [FILE: path] lines, changes nothing.
        // The applier accepts <<<<<<< SEARCH hunks, or a fence whose info line names a path.
        if (phase === 'implement' && implementReplyIsUnusable(t)) return true;
        return false;
    }

    function implementReplyHasEdit(text) {
        const t = String(text || '');
        if (/<<<<<<< SEARCH/.test(t)) return true;
        if (/```[^\n]{0,120}\b(?:lib|root|script|t)\//.test(t)) return true;
        return false;
    }

    function implementReplyIsUnusable(text) {
        const t = String(text || '').trim();
        if (!t || implementReplyHasEdit(t)) return false;
        if (/\[FILE:/.test(t)) return true;
        return t.length >= 40;
    }

    function looksVague(prompt, filePath) {
        const p = String(prompt || '').trim();
        if (/^(skip\s+clarify|analyze\s+now|looks\s+good)\b/i.test(p)) return false;
        if (/^## Refined engineering task/.test(p)) return false; // already fabricated
        if (looksLikeLogNoise(p)) return true;
        if (isLongOrStructuredAsk(p)) return false;   // E5: a spec goes straight to analyze/plan
        const gaps = promptGaps(p, filePath);
        // One missing fact is enough — do not burn an analyze turn on a thin ask.
        if (gaps.length >= 1) return true;
        if (p.length < 100) return true;
        if (/\b(fix|help|broken|not working|whats wrong|what'?s wrong|happening)\b/i.test(p)) {
            return true;
        }
        return false;
    }

    function isSkipClarify(prompt) {
        return /^\s*(skip\s+clarify|analyze\s+now|looks\s+good|just\s+analyze)\b/i.test(String(prompt || ''));
    }

    // Where is this editor running? Never hard-code a port: each worktree has its
    // own (:4006 aisystem, :4017 nextcloud, ...). Returns '' when unknown.
    function liveCheckTarget() {
        let port = '', host = '', branch = '';
        try {
            port = String((window.location && window.location.port) || '');
            host = String((window.location && window.location.hostname) || '');
        } catch (e) { /* ignore */ }
        try {
            const sel = document.getElementById('branch-select');
            if (sel && sel.value) branch = String(sel.value);
        } catch (e2) { /* ignore */ }
        if (!port && !branch) return '';
        return (host || 'this server') + (port ? ':' + port : '') + (branch ? ' (branch ' + branch + ')' : '');
    }

    // todo #2924 E6: the user's text goes out VERBATIM; clarification answers are
    // appended below it. The old version replaced the ask with a "Refined
    // engineering task" rewrite that also hard-coded ":4006".
    function synthesizePrompt(original, answers, filePath) {
        const conv = editorConvFor(filePath);
        const first = String(conv.firstAsk || '').trim();
        const orig = String(original || '').trim();
        const ans = String(answers || '').trim();
        const lines = [];
        if (first && first !== orig) {
            lines.push(first, '', '### Follow-up in the same conversation', orig);
        } else {
            lines.push(orig);
        }
        if (ans) {
            lines.push('', '### Clarifications from user', ans);
        }
        lines.push('', '### Editor context', 'Open file: ' + (filePath || '(none)'));
        const target = liveCheckTarget();
        if (target) lines.push('Check changes on: ' + target + ' (no prod deploy).');
        return lines.join('\n');
    }

    function beginClarifySession(original, gaps, target, sendBtn) {
        _clarifySession = {
            original: original,
            gaps: gaps.slice(),
            askedAt: Date.now()
        };
        setEditorPhase('clarify');
        const qHtml = gaps.map(function (g, i) {
            return (i + 1) + '. ' + escapeHtml(g);
        }).join('<br>');
        recordMessage('AI',
            '<span style="color:#ffd27a;font-size:0.9em;">[clarify · free]</span> '
            + 'Your ask is a bit thin for a good analysis. Please answer:<br><br>'
            + qHtml
            + '<br><br><span style="opacity:0.85;">Reply with answers in one message, or say '
            + '<code>skip clarify</code> / <code>analyze now</code> to proceed anyway.</span>');
        if (sendBtn) { sendBtn.disabled = false; sendBtn.textContent = 'Send'; }
        if (target && target.status) {
            target.status('Clarify — nothing sent to the model yet; answer the questions (or say "analyze now")');
        }
    }

    function phaseContract(phase, agentId, promptText) {
        const navRelevant = /\b(nav|menu|feature|module|addon|enabled_modules|site_modules)\b/i.test(String(promptText || ''));
        const lines = [
            '[AI Editor agent=' + agentId + ' phase=' + phase + ']',
            'Contract:',
            '0) clarify — ask only for missing facts; do not analyze code deeply yet.',
            'A) analyze — cost-effective analysis; no ## FIX / large rewrites.',
            'B) plan — short plan for user verify; docs/changelog notes only as text; do not create todos; end by asking for "approve plan".',
            'C) implement — code suggestion only after plan approval (or explicit implement request).'
        ];
        // Note on open file vs analyzed page (key during refactoring and error fixing)
        lines.push('CONTEXT NOTE: Primary open file (buffer) is usually the clicked page, but can differ (e.g. open editor from stable page to fix a broken one). Error messages are often supplied — use them + auto-attached pipeline controllers.');

        if (agentId === 'analyze') {
            lines.push('You are the Analyze worker: read open buffers and named paths; explain root cause and a short plan only. Never emit ## FIX, never rewrite files, never ask the user to paste files already loaded via /ai2/load_file. Use auto-attached controller for pipeline understanding.');
        } else if (agentId === 'documentation') {
            lines.push('You are in documentation mode: prefer docs/changelog/planning guidance; do not emit code file rewrites unless asked.');
        } else {
            lines.push('You are in programming mode: do NOT divert to FocusTune; never create todos or emit [ACTION: create_todo]; stay on code/docs/plan for this file.');
        }
        if (phase === 'clarify') {
            lines.push('Current phase CLARIFY: ask 2–4 short questions about missing context only. No root-cause essay.');
        } else if (phase === 'analyze') {
            lines.push('Current phase ANALYZE: respond with analysis only. Prefer evidence from loaded files'
                + (navRelevant ? ' and Comserv patterns (features/modules/nav).' : ' (template, controller, settings).'));
        } else if (phase === 'plan') {
            lines.push('Current phase PLAN: propose the full plan in this reply. Do not end by saying you are still checking the code. Wait for user "approve plan" / Verify before code. Reference background pipeline from auto-loaded files.');
        } else {
            lines.push('Current phase IMPLEMENT: the plan is already approved. Do not restate it and do not stop to say you are checking the code. Provide concrete code for Approve/Reject in this reply. For an EXISTING file give SEARCH/REPLACE hunks (only the changed lines, each labelled with the file path); whole files only for NEW or small files. A [FILE: path] block is a citation of existing lines and is discarded. An edit is applied only from a fenced block that contains <<<<<<< SEARCH / ======= / >>>>>>> REPLACE, or a fence info line that names the path (```perl lib/Foo.pm). Do not edit the open buffer unless the plan names that file.');
        }
        return lines.join('\n');
    }

    function todoStartReminder() {
        let todoId = '';
        try {
            const q = new URLSearchParams(window.location.search);
            todoId = q.get('todo_id') || q.get('record_id') || '';
        } catch (e) { /* ignore */ }
        if (!todoId && window.AI2_TODO_ID) todoId = String(window.AI2_TODO_ID);
        if (!todoId) {
            // Look for todo #NNNN in recent chat
            try {
                const blob = chatLog.map(function (e) { return e.html || ''; }).join(' ');
                const m = blob.match(/todo\s*#?\s*(\d{3,})/i) || blob.match(/record_id[=: ]+(\d{3,})/i);
                if (m) todoId = m[1];
            } catch (e2) { /* ignore */ }
        }
        if (!todoId) return '';
        return '\n[TODO CONTEXT] Existing todo #' + todoId
            + ' — remind user to Start it first (POST /todo/open_log) before coding if not already started. '
            + 'Link: /todo/details?record_id=' + todoId + '\n';
    }

    function maybeAdvancePhaseFromUser(prompt) {
        const p = String(prompt || '').toLowerCase();
        // Analyze worker never auto-advances to implement from chat text.
        if (currentEditorAgentId() === 'analyze') {
            if (/\b(make\s+a\s+)?plan\b|\bpropose\b/.test(p) && currentEditorPhase() === 'analyze') {
                setEditorPhase('plan');
            }
            return;
        }
        // Waiting/negative wording must not advance (e.g. "wait for Verify before implementing").
        const waitingOrNegative = /\b(wait\s+for|do\s+not|don't|dont|never|before)\b/.test(p)
            && /\b(verify|implement)/.test(p);
        if (!waitingOrNegative && (
            /\bapprove\s+plan\b/.test(p)
            || /\bplan\s+approved\b/.test(p)
            || /\bverified\b/.test(p)
            || /\bgo\s+ahead\b/.test(p)
            || /\bwrite\s+the\s+code\b/.test(p)
            || /\bplease\s+implement\b/.test(p)
            || /\bimplement\s+now\b/.test(p)
        )) {
            _planApproved = true;
            setEditorPhase('implement');
            return;
        }
        if (/\b(make\s+a\s+)?plan\b|\bpropose\b/.test(p) && currentEditorPhase() === 'analyze') {
            setEditorPhase('plan');
        }
    }

    function sendPrompt(prompt, target, opts) {
        opts = opts || {};
        target = target || {
            messages: document.getElementById('chat-messages'),
            input: document.getElementById('ai-chat-input'),
            sendBtn: document.getElementById('ai-chat-send'),
            status: function (msg, isError) { setStatus(msg, isError); }
        };
        const input = target.input;
        const sendBtn = target.sendBtn;
        if (!prompt || !prompt.trim()) return;

        if (target.status) target.status('Starting…');
        // Record to the shared chat log (survives attach/detach).
        if (!opts.retry) recordMessage('You', escapeHtml(prompt));
        const rawAsk = prompt;

        if (sendBtn) { sendBtn.disabled = true; sendBtn.textContent = '...'; }

        // Disk-capability questions must NEVER reach Hy3.
        if (isDiskCapabilityPrompt(prompt)) {
            if (target.status) target.status('Live reading project tree...');
            liveAnswerDiskQuestion(prompt, target, sendBtn);
            return;
        }

        const filePathEarly = currentFilePath();

        const conv = editorConvFor(filePathEarly);
        const chosenChat = selectedEditorChatId();
        if (_editorChatChoice === 'new') {
            conv.id = null;
            _lastConversationId = '';
        } else if (chosenChat) {
            conv.id = chosenChat;
            _lastConversationId = chosenChat;
        }
        if (!opts.retry && !conv.firstAsk && !_clarifySession) conv.firstAsk = String(prompt).trim();

        // Answer an open clarify session → fabricate analyze prompt (no extra clarify model $).
        if (opts.retry) {
            // junk-reply retry: same prompt, fixed model, no clarify/phase changes
        } else if (_clarifySession) {
            const original = _clarifySession.original;
            const answers = isSkipClarify(prompt) ? '' : prompt;
            _clarifySession = null;
            const fabricated = synthesizePrompt(original, answers, filePathEarly);
            recordMessage('AI',
                '<span style="color:#7fb7ff;font-size:0.9em;">[fabricated prompt → analyze · free]</span><br>'
                + '<pre style="white-space:pre-wrap;margin:6px 0;font-size:0.85em;opacity:0.95;">'
                + escapeHtml(fabricated) + '</pre>');
            setEditorPhase('analyze');
            prompt = fabricated;
            if (target.status) target.status('Fabricated prompt — starting analyze…');
        } else {
            // Auto-clarify when ask is thin (or phase is Clarify).
            maybeAdvancePhaseFromUser(prompt);
            let phasePeek = currentEditorPhase();
            const wantClarify = (phasePeek === 'clarify')
                || ((phasePeek === 'analyze' || phasePeek === 'plan') && looksVague(prompt, filePathEarly));
            if (wantClarify && !isSkipClarify(prompt)) {
                const gaps = promptGaps(prompt, filePathEarly);
                if (gaps.length) {
                    beginClarifySession(prompt, gaps, target, sendBtn);
                    return;
                }
                if (phasePeek === 'clarify') setEditorPhase('analyze');
            }
        }

        // Agent + phase first so thinking UI can name model/phase immediately.
        if (!opts.retry) maybeAdvancePhaseFromUser(prompt);
        const agentId = currentEditorAgentId();
        const phase = currentEditorPhase() === 'clarify' ? 'analyze' : currentEditorPhase();
        if (currentEditorPhase() === 'clarify') setEditorPhase('analyze');
        const model = opts.model || resolveEditorModel(phase);
        // Retry (opts.model) is an explicit next-model. A header pin is not a
        // user choice — leave model empty so the server picks.
        const sendModel = opts.model || ((_userPickedModel && model) ? model : '');
        const route = _escalatedThisSend ? 'escalate' : (sendModel ? 'explicit' : 'auto');
        const filePath = filePathEarly;

        if (target.status) target.status('AI thinking…');
        const liveThink = startLiveThinking({
            agent: agentId,
            phase: phase,
            model: model,
            file: filePath || '(none)'
        });

        const workPaths = workPathsForPrompt(prompt, filePath, chatLog.filter(function (e) {
            return e && e.who === 'You';
        }).map(function (e) {
            return String(e.html || '').replace(/<[^>]+>/g, ' ');
        }).join('\n'));
        loadCurrentFileContent().then(function (fileContent) {
            liveThink.addStep('Loaded editor buffer' + (fileContent && fileContent.length
                ? ' (' + fileContent.length + ' chars)' : ' (empty)'));
            const wantEval = isEvaluatePrompt(prompt);
            let filesP = wantEval
                ? loadFilesForEval(filePath, fileContent, prompt)
                : Promise.resolve((!workPaths.length && fileContent && fileContent.length)
                    ? [{ path: filePath, content: fileContent }] : []);

            // The launch page stays in the editor. It is not attached when the
            // chat already names other source files.
            if (!wantEval && (filePath || workPaths.length)) {
                filesP = filesP.then(async function (baseFiles) {
                    const promptForHint = workPaths.length ? workPaths.join('\n') : (prompt || '');
                    const pipelinePaths = await inferRelatedPipelineFiles(workPaths.length ? '' : filePath, promptForHint);
                    const extra = await Promise.all(pipelinePaths.map(function (rp) {
                        if (rp === filePath) return null;
                        return fetchLoadFile(rp);
                    })).then(function (extras) { return extras.filter(Boolean); });

                    const seen = new Set(baseFiles.map(function (f) { return f.path; }));
                    extra.forEach(function (ef) {
                        if (!seen.has(ef.path)) {
                            baseFiles.push(ef);
                            seen.add(ef.path);
                        }
                    });
                    const named = promptNamedSourcePaths(promptForHint);
                    if (named.length) {
                        baseFiles = baseFiles.filter(function (f) {
                            const p = f.path || '';
                            if (named.indexOf(p) !== -1) return true;
                            return !/\.tt$/i.test(p);
                        });
                        baseFiles.sort(function (a, b) {
                            const ia = named.indexOf(a.path);
                            const ib = named.indexOf(b.path);
                            if (ia === -1 && ib === -1) return 0;
                            if (ia === -1) return 1;
                            if (ib === -1) return -1;
                            return ia - ib;
                        });
                    }
                    return baseFiles;
                });
            }

            return filesP.then(function (files) {
                let ask = prompt;
                if (phase === 'implement' && files.length > 1 && !opts.formatFix) {
                    const named = workPaths.length ? workPaths : promptNamedSourcePaths(prompt);
                    const keep = (named.length ? named[0] : files[0].path);
                    const kept = files.filter(function (f) { return f.path === keep; });
                    files = kept.length ? kept : files.slice(0, 1);
                }
                if (opts.formatFix) {
                    const named = workPaths.length ? workPaths : promptNamedSourcePaths(prompt);
                    const keep = named.length ? named[0] : '';
                    if (keep) {
                        files = files.filter(function (f) { return f.path === keep; });
                    } else if (files.length > 1) {
                        files = files.slice(0, 1);
                    }
                    const one = keep || (files[0] && files[0].path) || 'the file';
                    ask += '\n\nThe previous reply was not applied. It had no SEARCH hunk. '
                        + 'Reply with ONLY one hunk for ' + one + ' and no other file. '
                        + 'Do not narrate. A [FILE: path] block is not an edit.\n\n'
                        + '```perl ' + one + '\n'
                        + '<<<<<<< SEARCH\nexact current lines\n=======\nnew lines\n>>>>>>> REPLACE\n```';
                }
                if (filePath && workPaths.length && workPaths.indexOf(filePath) === -1) {
                    ask += '\n\nThe editor is open on ' + filePath
                        + '. That loaded page stays as-is. Do not edit it. This turn edits '
                        + workPaths[0] + '.';
                }
                const blob = filesToPromptBlob(files);
                const contract = phaseContract(phase, agentId, prompt) + todoStartReminder();
                const ctx = getEditorContext();
                let contextNote = '';
                if (ctx.pageVsFileDiffer) {
                    contextNote = '\n[EDITOR CONTEXT] Open file for editing: ' + (ctx.openFile || 'none') +
                        ' | Analyzed / current page: ' + (ctx.currentPage || 'unknown') +
                        ' (may differ when fixing errors from another surface; error details usually in prompt)';
                }
                const fullPrompt = blob
                    ? (contract + contextNote + '\n\n' + ask + '\n\n---\nThese files were loaded live from this app via GET /ai2/load_file (including auto pipeline controllers). They ARE in this message. Never say you cannot see them or ask the user to paste.\n\n' + blob)
                    : (contract + contextNote + '\n\n' + ask);
                if (files.length) {
                    liveThink.addStep('Attached files: ' + files.map(function (f) { return f.path; }).join(', '));
                    if (target.status) target.status('Loaded ' + files.map(function (f) { return f.path; }).join(', '));
                }
                liveThink.addStep('Calling /ai2/chat (waiting on provider)…');
                if (target.status) target.status('Asking AI…');
                const history = historyWithPlan(_approvedPlan, turnsWithoutFailedEdits(buildConversationHistory(8), filePath).slice(-4));

                return fetch('/ai2/chat', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({
                        prompt: fullPrompt,
                        ...(sendModel ? { model: sendModel } : {}),
                        route: route,
                        user_picked: _userPickedModel ? 1 : 0,
                        agent_id: agentId,
                        phase: phase,
                        page_path: (workPaths.length && files[0] && files[0].path) || filePath || (files[0] && files[0].path) || '',
                        page_title: ((workPaths.length && files[0] && files[0].path) || filePath || '').split('/').pop(),
                        page_content: (files[0] && files[0].content) || (workPaths.length ? '' : fileContent) || '',
                        history: history,
                        ...((conv.id || _lastConversationId) ? { conversation_id: conv.id || _lastConversationId } : {})
                    })
                });
            });
        }).then(function (res) { return res.json(); })
          .then(function (data) {
              if (sendBtn) { sendBtn.disabled = false; sendBtn.textContent = 'Send'; }
              // Remember conversation_id for next turn
              if (data && data.conversation_id) {
                  if (_editorChatChoice && _editorChatChoice !== 'new') {
                      rememberEditorChat(_editorChatChoice);
                  } else {
                      rememberEditorChat(data.conversation_id);
                  }
              }
              if (!data || data.success === 0 || data.error) {
                  const err = (data && data.error) ? data.error : 'No response';
                  const serverSteps = (data && data.thinking && data.thinking.length) ? data.thinking : [];
                  liveThink.finalize(false, serverSteps.concat(['Error: ' + err]));
                  recordMessage('AI', '<span style="color:#f66">' + escapeHtml(err) + '</span>');
                  if (target.status) target.status('AI error: ' + err, true);
                  return;
              }
              if (data.conversation_id && conv.file === (filePath || '')) conv.id = data.conversation_id;
              const usedModel = (data.model ? data.model + (data.provider ? ' (' + data.provider + ')' : '') : EDITOR_MODEL);
              const resp = data.response || '';
              const serverSteps = (data.thinking && data.thinking.length) ? data.thinking : [];
              const extra = serverSteps.slice();
              if (data.provider) extra.push('Provider: ' + data.provider);
              if (data.model) extra.push('Model used: ' + data.model);
              if (data.fallback) extra.push('Fallback used' + (data.fallback_from ? ' from ' + data.fallback_from : ''));
              liveThink.finalize(true, extra);
              if (data.files_read && data.files_read.length) {
                  recordMessage('AI', '<span style="color:#7fb7ff;font-size:0.85em;">[read ' + escapeHtml(data.files_read.join(', ')) + ']</span>');
                  if (target.status) target.status('Read ' + data.files_read.join(', '));
              }
              const extracted = (window.ComservChat && ComservChat.featureTodo && ComservChat.featureTodo.extractActions)
                  ? ComservChat.featureTodo.extractActions(resp)
                  : { cleanText: resp, actions: [] };
              const display = extracted.cleanText || resp;
              // Prefix the reply with the model actually used, for transparency.
              if (looksLikeJunkAnalyzeReply(display, phase) && !opts.retry) {
                  if (phase === 'implement' && implementReplyIsUnusable(display)) {
                      liveThink.finalize(false, ['Implement reply had no SEARCH hunk; asking again for one file']);
                      recordMessage('AI', '<span style="color:#f88;font-size:0.85em;">[not applied]</span> '
                          + 'That reply had no SEARCH hunk, so nothing was changed. Asking again for one file.');
                      sendPrompt(prompt, target, { retry: true, formatFix: true });
                      return;
                  }
                  // 2026-10-15: retry once on the next model in the chain before giving up.
                  const nextModel = /gemma-4-31b/i.test(String(data.model || model || ''))
                      ? 'openrouter|nvidia/nemotron-3.5-lightning:free' : EDITOR_RETRY_MODEL;
                  liveThink.finalize(false, ['Rejected junk reply from ' + (data.model || 'model') + '; retrying on ' + nextModel]);
                  recordMessage('AI', '<span style="color:#f88;font-size:0.85em;">[rejected junk reply from '
                      + escapeHtml(data.model || 'model') + ' — retrying once on ' + escapeHtml(nextModel) + ']</span>');
                  sendPrompt(prompt, target, { retry: true, model: nextModel });
                  return;
              }
              if (looksLikeJunkAnalyzeReply(display, phase)) {
                  if (!_escalatedThisSend) {
                      _escalatedThisSend = true;
                      liveThink.addStep('Reply was junk — asking the router to pick another available model');
                      recordMessage('AI',
                          '<span style="color:#ffd27a;">[switch]</span> That reply was not usable. '
                          + 'Asking the router to pick from the models that are actually available.');
                      if (target.status) target.status('Switching model…');
                      return fetch('/ai2/chat', {
                          method: 'POST',
                          headers: { 'Content-Type': 'application/json' },
                          body: JSON.stringify({
                              prompt: fullPrompt,
                              model: '',
                              route: 'escalate',
                              user_picked: 0,
                              agent_id: agentId,
                              phase: phase,
                              page_path: filePath || '',
                              page_title: filePath ? filePath.split('/').pop() : '',
                              page_content: fileContent || '',
                              history: history,
                              conversation_id: _lastConversationId || ''
                          })
                      }).then(function (res2) { return res2.json(); }).then(function (data2) {
                          if (sendBtn) { sendBtn.disabled = false; sendBtn.textContent = 'Send'; }
                          if (data2 && data2.conversation_id) _lastConversationId = String(data2.conversation_id);
                          const used2 = (data2 && data2.model) ? data2.model : 'router';
                          const text2 = (data2 && data2.response) || (data2 && data2.error) || '';
                          if (!data2 || data2.success === 0 || looksLikeJunkAnalyzeReply(text2, phase)) {
                              recordMessage('AI',
                                  '<span style="color:#f88;">[rejected reply]</span> '
                                  + 'The router retry also failed'
                                  + (used2 ? ' (' + escapeHtml(used2) + ')' : '') + '.');
                              if (target.status) target.status('Model switch did not produce a usable reply', true);
                              return;
                          }
                          recordMessage('AI',
                              '<span style="color:#7fb7ff;font-size:0.85em;">[' + escapeHtml(used2) + ']</span> '
                              + escapeHtml(text2).replace(/\n/g, '<br>'));
                          if (target.status) target.status('Reply from ' + used2);
                      });
                  }
                  liveThink.finalize(false, ['Rejected junk/log-like model reply']);
                  recordMessage('AI',
                      '<span style="color:#f88;">[rejected reply]</span> '
                      + 'That model response was not an analysis of the task.');
                  if (target.status) target.status('Rejected junk model reply', true);
                  // Re-open clarify on the last real user ask (not fabricated blob) when possible.
                  if (!_clarifySession) {
                      beginClarifySession(conv.firstAsk || rawAsk, [
                          'Confirm what should change, in one sentence.',
                          'Name any file, setting or URL you already know is involved.'
                      ], target, sendBtn);
                  }
                  return;
              }
              conv.history.push({ role: 'user', content: String(rawAsk).slice(0, 4000) });
              conv.history.push({ role: 'assistant', content: String(display).slice(0, 4000) });
              notePlanCandidate(display);
              var bodyHtml = escapeHtml(display).replace(/\n/g, '<br>');
              recordMessage('AI', '<span style="color:#7fb7ff;font-size:0.85em;">[' + escapeHtml(usedModel) + ']</span> ' + bodyHtml);

              // Belt-and-suspenders: programming/docs agents must not create todos from chat.
              const skipTodoCreate = /^(programming|coding|code|documentation|analyze)$/i.test(agentId);
              if (!skipTodoCreate && data.todo_action && window.ComservChat && ComservChat.featureTodo
                  && typeof ComservChat.featureTodo.handleServerResult === 'function') {
                  ComservChat.featureTodo.handleServerResult(data.todo_action, {
                      host: document.getElementById('chat-messages'),
                      status: target.status,
                      pagePath: currentFilePath() || window.location.pathname
                  });
              }
              if (data.invoice_action && window.ComservChat && ComservChat.featureInvoice
                  && typeof ComservChat.featureInvoice.handleServerResult === 'function') {
                  ComservChat.featureInvoice.handleServerResult(data.invoice_action, {
                      host: document.getElementById('chat-messages')
                  });
              }
              if (!skipTodoCreate && extracted.actions && extracted.actions.length && window.ComservChat.featureTodo.handleAction) {
                  extracted.actions.forEach(function (a) {
                      if (a.action === 'create_todo' || a.action === 'create_project') {
                          ComservChat.featureTodo.handleAction(a, {
                              host: document.getElementById('chat-messages'),
                              status: target.status,
                              pagePath: currentFilePath() || window.location.pathname
                          });
                      }
                  });
              }

              const allowSuggest = (currentEditorAgentId() !== 'documentation')
                  && (currentEditorAgentId() !== 'analyze')
                  && (currentEditorPhase() === 'implement' || _planApproved
                      || /\b(implement|apply|write code|fix now)\b/i.test(prompt));
              queueSuggestionsFromReply(display, {
                  coderead: data.provider === 'ai2-coderead',
                  cut: !!(data.reply_cut || String(data.finish_reason || '').toLowerCase() === 'length'),
                  allowSuggest: allowSuggest,
                  usedModel: usedModel,
                  target: target
              });
          })
          
          .catch(function (err) {
              if (sendBtn) { sendBtn.disabled = false; sendBtn.textContent = 'Send'; }
              try { liveThink.finalize(false, ['Request failed: ' + (err && err.message ? err.message : err)]); } catch (e2) { /* ignore */ }
              recordMessage('AI', '<span style="color:#f66">Request failed: ' + escapeHtml(err.message) + '</span>');
              if (target.status) target.status('Request failed: ' + err.message, true);
          });
    }

    // Parse a reply into per-file suggestions (E3) and surface them (E8).
    // A block is only ever applied to the file it names; a block that names no
    // file is applied to the open file only when it is the single block.
    function legacyParse(text, openPath) {
        const fences = String(text || '').match(/```[a-zA-Z0-9_+#.-]*\n[\s\S]*?```/g) || [];
        const out = { targets: [], unresolved: [], skipped: [] };
        if (fences.length === 1 && openPath) {
            const m = fences[0].match(/```([a-zA-Z0-9_+#.-]*)\n([\s\S]*?)```/);
            out.targets.push({ path: openPath, code: m[2].replace(/\n$/, ''), lang: m[1] || '', source: 'sole-block', isOpenFile: true });
        } else if (fences.length) {
            out.unresolved.push({ reason: 'code-blocks.js did not load, so the target file cannot be worked out' });
        }
        return out;
    }

    function queueSuggestionsFromReply(display, o) {
        const target = o.target || {};
        const setS = function (m, err) { if (target.status) target.status(m, err); };
        if (o.coderead) { setS('Replied (no code suggestion)'); return null; }
        const parsed = (window.AI2CodeBlocks && typeof window.AI2CodeBlocks.parse === 'function')
            ? window.AI2CodeBlocks.parse(display, currentFilePath())
            : legacyParse(display, currentFilePath());
        if (o.cut && o.allowSuggest && !(parsed.edits && parsed.edits.length) && /```|~~~|<<<<<<< SEARCH/.test(String(display))) {
            // E4: the model stopped at its length limit, so any code in this reply may be incomplete.
            recordMessage('AI', '<span style="color:#ffd27a;">[held]</span> The reply stopped at the model\'s length limit, '
                + 'so its code may be incomplete and was NOT offered for Approve. Ask for one file at a time, or for a shorter change.');
            setS('Reply was cut off at the length limit: code held', true);
            return { targets: [], unresolved: [], skipped: [], held: true };
        }
        if (o.cut && parsed.edits && parsed.edits.length) {
            recordMessage('AI', '<span style="color:#ffd27a;">[tail cut]</span> The reply hit the length limit. Closed hunks are offered; the unfinished tail was not.');
        }
        // E4b: SEARCH/REPLACE hunks become 'edit' suggestions next to the whole-file ones.
        const editSugs = (parsed.edits || []).map(function (e) {
            return { kind: 'edit', path: e.path, code: e.replace, search: e.search, replace: e.replace,
                     lang: e.lang, source: e.source, hunk: e.hunk };
        });
        const allSugs = parsed.targets.concat(editSugs);
        const found = allSugs.length + parsed.unresolved.length;
        if (!o.allowSuggest) {
            setS(found ? 'Plan/analyze reply (code suggestion held until implement/Verify)' : 'Replied (no code suggestion)');
            return parsed;
        }
        if (parsed.skipped.length) {
            recordMessage('AI', '<span style="color:#ffd27a;font-size:0.85em;">[not applied] '
                + parsed.skipped.map(function (k) { return escapeHtml((k.path || k.lang || 'block') + ': ' + k.reason); }).join('; ')
                + '</span>');
        }
        if (parsed.unresolved.length) {
            recordMessage('AI', '<span style="color:#ffd27a;">[which file?]</span> '
                + parsed.unresolved.length + ' code block(s) were NOT applied because the target file is unclear: '
                + parsed.unresolved.map(function (u) { return escapeHtml(u.reason); }).join('; ')
                + '. Tell me the file for each block, or ask me to label every block with its path '
                + '(e.g. <code>```perl lib/Comserv/Foo.pm</code>). Nothing was changed.');
        }
        if (allSugs.length) {
            // A suggestion is always applied to the MAIN editor window,
            // even when chat is detached into its own window.
            showSuggestions(allSugs);
            const where = allSugs.map(function (s) { return s.path; }).filter(function (p, i, a) { return a.indexOf(p) === i; }).join(', ');
            recordMessage('AI', '<span style="color:#ffd27a;">[needs you]</span> '
                + escapeHtml(allSugs.length + ' edit(s) are ready (' + where + '). Checking whether they match. Nothing is saved until you Approve or Reject.'));
            setS((allSugs.length > 1 ? allSugs.length + ' suggestions ready' : 'Suggestion ready')
                + ' (' + (o.usedModel || 'model') + ')' + (parsed.unresolved.length ? ' — ' + parsed.unresolved.length + ' block(s) need a file name' : ''));
        } else {
            setS(parsed.unresolved.length ? 'Code block(s) not applied: file unclear' : 'Replied (no code suggestion)',
                 !!parsed.unresolved.length);
        }
        return parsed;
    }

    function postJson(url, payload) {
        return fetch(url, {
            method: 'POST',
            credentials: 'same-origin',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify(payload)
        }).then(function (res) {
            return res.json().catch(function () { return {}; }).then(function (d) {
                d = d || {};
                d._status = res.status;
                return d;
            });
        });
    }

    function saveErrorText(data) {
        let m = (data && (data.error || data.detail)) || 'unknown error';
        if (data && data.error === 'Syntax error' && data.detail) m += ': ' + String(data.detail).split('\n')[0];
        if (data && data.error === 'Forbidden') m += ' (path refused: ' + (data.detail || 'outside the editor root') + ')';
        return m;
    }

    // E1: take a COPY of the suggestion first and send the copy. The suggestion
    // stays pending until the save succeeds, so a failed save can be retried.
    function approveSuggestion() {
        const s = selectedSuggestion();
        if (!s || s.busy) return;
        if (s.kind === 'edit') { approveEdits([s]); return; }
        const sug = { path: s.path, code: String(s.code) };
        refreshGuard(s);
        const g = s.guard || { elision: [], tls: [], shrink: [] };
        if (g.elision.length) {
            renderSuggestions();
            setStatus('Not saved: the code leaves part of the file out. Ask the AI for the complete file.', true);
            return;
        }
        if ((g.tls.length || g.shrink.length) && !s.armed) {
            // E4/E7: a risky change needs a deliberate second Approve.
            s.armed = true;
            renderSuggestions();
            setStatus('Warning: ' + guardWarningText(s) + ' Click "Approve anyway" to confirm.', true);
            return;
        }
        const flags = { confirm_shrink: (s.armed && g.shrink.length) ? 1 : 0, ack_insecure_tls: (s.armed && g.tls.length) ? 1 : 0 };
        const filePath = currentFilePath();
        const isOpen = samePathLoose(sug.path, filePath);
        const editor = getEditor();
        if (isOpen && !editor) {
            setStatus('Editor not available', true);
            return;
        }
        if (!sug.path) {
            setStatus('This suggestion has no file path', true);
            return;
        }
        s.busy = true;
        renderSuggestions();
        setStatus('Saving ' + sug.path + '...');
        const saveBtn = document.getElementById('save-btn');
        if (isOpen && saveBtn) { saveBtn.disabled = true; saveBtn.textContent = 'Saving...'; }

        const decide = isOpen
            ? Promise.resolve('save')
            : (s.exists === null
                ? probeSuggestionTarget(s).then(function () { return s.exists === false ? 'create' : 'save'; })
                : Promise.resolve(s.exists === false ? 'create' : 'save'));

        decide.then(function (mode) {
            const payload = { path: sug.path, content: sug.code, ack_insecure_tls: flags.ack_insecure_tls };
            if (mode !== 'create') payload.confirm_shrink = flags.confirm_shrink;
            return postJson(mode === 'create' ? '/ai2/create_file' : '/ai2/save_file', payload).then(function (data) {
                return { mode: mode, data: data };
            });
        })
        .then(function (r) {
            s.busy = false;
            if (saveBtn && isOpen) { saveBtn.disabled = false; saveBtn.textContent = 'Save'; }
            if (r.data && r.data.success) {
                if (isOpen && editor) {
                    editor.setValue(sug.code, -1);
                    editor.clearSelection();
                    if (window.AI2Wysiwyg && typeof window.AI2Wysiwyg.refreshFromAce === 'function') {
                        window.AI2Wysiwyg.refreshFromAce();
                    }
                    markClean();
                    if (saveBtn) saveBtn.style.display = 'none';
                }
                setStatus((r.mode === 'create' ? 'Created ' : 'Saved ') + sug.path);
                console.log('[AI Editor Success] Approved &', r.mode, sug.path);
                removeSuggestion(s);   // only after a successful save
            } else {
                const code = r.data && r.data.code;
                if (code === 'elision' || code === 'shrink' || code === 'insecure_tls') {
                    // The server's check is the authority: show it and require a deliberate second Approve.
                    const key = code === 'insecure_tls' ? 'tls' : code;
                    s.srvGuard = s.srvGuard || {};
                    s.srvGuard[key] = (r.data.problems && r.data.problems.length) ? r.data.problems : [r.data.detail || code];
                    refreshGuard(s);
                    s.armed = key !== 'elision';
                    renderSuggestions();
                    setStatus((r.data.detail || 'Not saved') + (key === 'elision' ? '' : ' Click "Approve anyway" to confirm.'), true);
                    return;
                }
                if (r.mode === 'create' && r.data && r.data._status === 409) {
                    s.exists = true;    // somebody created it meanwhile: next Approve replaces it, visibly
                    setStatus('Create refused: ' + sug.path + ' already exists. Approve again to replace it, or Reject.', true);
                } else {
                    setStatus('Save failed: ' + saveErrorText(r.data), true);
                }
                renderSuggestions();
            }
        })
        .catch(function (err) {
            s.busy = false;
            if (saveBtn && isOpen) { saveBtn.disabled = false; saveBtn.textContent = 'Save'; }
            setStatus('Save error: ' + (err && err.message ? err.message : err), true);
            renderSuggestions();
        });
    }

    // E4b: apply one or more SEARCH/REPLACE hunks with POST /ai2/apply_edits.
    // The server matches every SEARCH exactly once and is all-or-nothing, so a
    // failure leaves every file as it was and the hunks stay pending.
    function approveEdits(list) {
        list = (list || []).filter(Boolean);
        if (!list.length || list.some(function (x) { return x.busy; })) return;
        list.forEach(refreshGuard);
        const cut = list.find(function (x) { return x.guard && x.guard.elision && x.guard.elision.length; });
        if (cut) {
            renderSuggestions();
            setStatus('Not applied: an edit leaves part of the file out. Ask the AI for exact SEARCH/REPLACE hunks.', true);
            return;
        }
        const nm = list.find(function (x) { return x.match && x.match.ok === false; });
        if (nm) {
            renderSuggestions();
            setStatus('Cannot apply ' + nm.path + (nm.hunk ? ' edit ' + nm.hunk : '') + ': ' + nm.match.reason + '. Nothing was changed.', true);
            return;
        }
        const filePath = currentFilePath();
        const editor = getEditor();
        if (list.some(function (x) { return samePathLoose(x.path, filePath); }) && _dirty) {
            setStatus('This file has unsaved changes in the editor. Save them first, then approve the edit.', true);
            return;
        }
        const risky = list.filter(function (x) { return x.guard.tls.length || x.guard.shrink.length; });
        if (risky.length && !risky.every(function (x) { return x.armed; })) {
            risky.forEach(function (x) { x.armed = true; });
            renderSuggestions();
            setStatus('Warning: ' + guardWarningText(risky[0]) + ' Click "Approve anyway" to confirm.', true);
            return;
        }
        const payload = {
            edits: list.map(function (x) { return { path: x.path, search: x.search, replace: x.replace }; }),
            confirm_shrink: risky.some(function (x) { return x.armed && x.guard.shrink.length; }) ? 1 : 0,
            ack_insecure_tls: risky.some(function (x) { return x.armed && x.guard.tls.length; }) ? 1 : 0
        };
        list.forEach(function (x) { x.busy = true; x.serverReason = ''; });
        renderSuggestions();
        setStatus('Applying ' + list.length + ' edit' + (list.length > 1 ? 's' : '') + '...');
        postJson('/ai2/apply_edits', payload).then(function (data) {
            list.forEach(function (x) { x.busy = false; });
            if (data && data.success) {
                const files = data.files || [];
                files.forEach(function (f) {
                    if (editor && samePathLoose(f.path, filePath)) reloadOpenFileFromDisk(f.path, editor);
                });
                list.forEach(removeSuggestion);   // only after the server applied them
                setStatus('Applied ' + list.length + ' edit' + (list.length > 1 ? 's' : '') + ' to ' + files.map(function (f) { return f.path; }).join(', '));
                pendingSuggestions.filter(function (x) {
                    return files.some(function (f) { return samePathLoose(f.path, x.path); });
                }).forEach(function (x) {
                    probeSuggestionTarget(x).then(function () { if (pendingSuggestions.indexOf(x) !== -1) renderSuggestions(); });
                });
                return;
            }
            const code = data && data.code;
            const rows = (data && data.hunks) || [];
            rows.forEach(function (row) {
                const x = list[(row.index || 0) - 1];
                if (x && row.ok === false && row.reason) x.serverReason = row.reason;
            });
            if (code === 'elision' || code === 'shrink' || code === 'insecure_tls') {
                const key = code === 'insecure_tls' ? 'tls' : code;
                list.forEach(function (x) {
                    if (data.path && !samePathLoose(x.path, data.path)) return;
                    x.srvGuard = x.srvGuard || {};
                    x.srvGuard[key] = (data.problems && data.problems.length) ? data.problems : [data.detail || code];
                    refreshGuard(x);
                    x.armed = key !== 'elision';
                });
                renderSuggestions();
                setStatus((data.detail || 'Not applied') + (key === 'elision' ? '' : ' Click "Approve anyway" to confirm.'), true);
                return;
            }
            const firstBad = rows.find(function (row) { return row.ok === false; });
            let why = (data && (data.detail || data.error)) || 'unknown error';
            if (firstBad && firstBad.reason) why = (firstBad.path || '') + ' (edit ' + firstBad.index + '): ' + firstBad.reason + '. Nothing was changed.';
            if (data && data.error === 'Syntax error' && data.detail) why = String(data.detail).split('\n').slice(0, 2).join(' ');
            setStatus('Edit not applied: ' + why, true);
            list.forEach(function (x) {
                probeSuggestionTarget(x).then(function () { if (pendingSuggestions.indexOf(x) !== -1) renderSuggestions(); });
            });
            renderSuggestions();
        }).catch(function (err) {
            list.forEach(function (x) { x.busy = false; });
            setStatus('Edit error: ' + (err && err.message ? err.message : err), true);
            renderSuggestions();
        });
    }

    function approveAllEdits() {
        approveEdits(pendingSuggestions.filter(function (x) { return x.kind === 'edit'; }));
    }

    // The server changed the open file: show what is on disk now.
    function reloadOpenFileFromDisk(path, editor) {
        return fetch('/ai2/load_file?path=' + encodeURIComponent(path), { credentials: 'same-origin' })
            .then(function (res) { return res.json(); })
            .then(function (d) {
                if (!d || typeof d.content !== 'string') return;
                editor.setValue(d.content, -1);
                editor.clearSelection();
                if (window.AI2Wysiwyg && typeof window.AI2Wysiwyg.refreshFromAce === 'function') window.AI2Wysiwyg.refreshFromAce();
                markClean();
                const saveBtn = document.getElementById('save-btn');
                if (saveBtn) saveBtn.style.display = 'none';
            })
            .catch(function () { /* auto-refresh will pick the change up */ });
    }

    function rejectSuggestion() {
        const s = selectedSuggestion();
        if (!s) { clearSuggestion(); setStatus('Suggestion rejected'); return; }
        if (s.busy) return;
        removeSuggestion(s);
        setStatus('Suggestion rejected: ' + s.path);
    }

    // --- Auto-refresh: poll the on-disk file checksum every 4s and reload
    //     ONLY when the editor has no unsaved changes, so we never clobber
    //     the admin's in-progress edits. Updates the status-bar timestamp. ---
    let _dirty = false;
    let _autoTimer = null;
    let _checksumInFlight = false;
    let _changeWired = false;

    function markDirty() { _dirty = true; }
    function markClean() { _dirty = false; }

    function initAutoRefresh() {
        const filePath = currentFilePath();
        const lastModEl = document.getElementById('last-modified');
        const statusEl = document.getElementById('auto-refresh-status');
        if (_autoTimer) {
            clearInterval(_autoTimer);
            _autoTimer = null;
        }
        if (statusEl) statusEl.textContent = 'Auto-refresh: ON (4s)';
        if (!filePath) {
            if (statusEl) statusEl.textContent = 'Auto-refresh: off (no file)';
            return;
        }

        const editor = getEditor();
        if (editor && !_changeWired) {
            _changeWired = true;
            editor.session.on('change', function () { _dirty = true; });
        }

        _autoTimer = setInterval(function () {
            if (_dirty) return;
            if (_checksumInFlight) return;
            if (typeof document.hidden === 'boolean' && document.hidden) return;
            if (!window.AI2EditorCore || typeof window.AI2EditorCore.getFileMtime !== 'function') return;
            _checksumInFlight = true;
            window.AI2EditorCore.getFileMtime(filePath).then(function (mtime) {
                if (!mtime) return;
                const last = initAutoRefresh._lastMtime || 0;
                initAutoRefresh._lastMtime = mtime;
                if (last && mtime !== last) {
                    return window.AI2EditorCore.loadFileContent(filePath).then(function (data) {
                        if (data && data.content !== undefined) {
                            const ed = getEditor();
                            if (ed) { ed.setValue(data.content, -1); ed.clearSelection(); }
                            if (window.AI2Wysiwyg && typeof window.AI2Wysiwyg.refreshFromAce === 'function') {
                                window.AI2Wysiwyg.refreshFromAce();
                            }
                            if (lastModEl) lastModEl.textContent = 'updated ' + new Date().toLocaleTimeString();
                            setStatus('Reloaded (external change)');
                        }
                    });
                }
                if (!last) {
                    initAutoRefresh._lastMtime = mtime;
                    if (lastModEl) lastModEl.textContent = 'loaded ' + new Date().toLocaleTimeString();
                }
            }).catch(function () {
            }).then(function () {
                _checksumInFlight = false;
            });
        }, 4000);
    }


    function initModelSelect() {
        const modelSel = document.getElementById('model-select');
        if (!modelSel) return;
        function go() {
            if (!(window.ComservChat && ComservChat.modelSelect)) return false;
            ComservChat.modelSelect.init({
                selectEl: modelSel,
                context: 'code',
                pinModel: 'nvidia/nemotron-3.5-lightning:free',
                onReady: function () {
                    console.log('[AI2EditorChat] model-select populated by shared module');
                    if (!modelSel._userPickWired) {
                        modelSel._userPickWired = true;
                        modelSel.addEventListener('change', function () {
                            _userPickedModel = true;
                        });
                    }
                },
                onError: function (e) {
                    console.error('[AI2EditorChat] model-select failed', e);
                    try {
                        modelSel.innerHTML = '';
                        const opt = document.createElement('option');
                        opt.disabled = true;
                        opt.selected = true;
                        opt.textContent = 'Model list unavailable';
                        modelSel.appendChild(opt);
                    } catch (err) { /* ignore */ }
                }
            });
            return true;
        }
        if (go()) return;
        // Defer script order race: retry briefly
        let n = 0;
        const t = setInterval(function () {
            n++;
            if (go() || n >= 40) clearInterval(t);
        }, 100);
    }

    // A failure in ANY init step must be visible to the user and must never stop
    // the chat from working (todo #2739: a slow/failed model list left Send dead
    // with nothing on screen and no POST /ai2/chat).
    function reportWiringError(where, err) {
        var msg = (err && err.message) ? err.message : String(err);
        console.error('[AI2EditorChat] ' + where + ' failed', err);
        try {
            recordMessage('AI', '<span style="color:#f66">⚠ ' + escapeHtml(where) +
                ' failed: ' + escapeHtml(msg) + ' — chat still works, try Send.</span>');
        } catch (e) { /* log below is the fallback */ }
        try {
            if (typeof setStatus === 'function') setStatus(where + ' failed: ' + msg, true);
        } catch (e) { /* ignore */ }
    }

    // Run one wiring step in isolation: its failure is reported, never thrown.
    function guardStep(where, fn) {
        try {
            fn();
        } catch (err) {
            reportWiringError(where, err);
        }
    }

    function wire() {
        // CHAT FIRST. Send + input are bound before anything else is wired so a
        // throw in the model list, resize, detach or the file load can never
        // leave the Send button dead (that was the 2026-11-15 report).
        const sendBtn = document.getElementById('ai-chat-send');
        const input = document.getElementById('ai-chat-input');
        const approve = document.getElementById('ai-approve-btn');
        const reject = document.getElementById('ai-reject-btn');
        const clear = document.getElementById('ai-chat-clear');

        if (sendBtn && input) {
            function fireAttached() {
                const v = (input.value || '').trim();
                if (!v) {
                    if (typeof setStatus === 'function') setStatus('Type a prompt first', true);
                    return;
                }
                input.value = '';
                autosizePrompt(input);
                try {
                    sendPrompt(v);
                } catch (err) {
                    console.error('[AI2EditorChat] send failed', err);
                    setStatus('Send failed: ' + (err && err.message ? err.message : err), true);
                    recordMessage('AI', '<span style="color:#f66">Send failed: ' + escapeHtml(String(err && err.message ? err.message : err)) + '</span>');
                }
            }
            sendBtn.addEventListener('click', fireAttached);
            try { wirePromptBox(input, fireAttached); } catch (err) { reportWiringError('prompt box', err); }
        } else {
            reportWiringError('chat wiring',
                new Error('missing #ai-chat-send / #ai-chat-input in the popup markup'));
        }

        if (approve) guardStep('approve button', function () { approve.addEventListener('click', approveSuggestion); });
        if (reject) guardStep('reject button', function () { reject.addEventListener('click', rejectSuggestion); });
        if (clear && input) {
            guardStep('clear button', function () {
                clear.addEventListener('click', function () {
                    _clarifySession = null;
                    chatLog = [];   // reset the shared log (both views re-render empty)
                    renderChatLog(document.getElementById('chat-messages'));
                    const w = window._aiChatWin;
                    if (w && !w.closed) renderChatLog(w.document.getElementById('chat-messages'));
                    input.value = '';
                    try {
                        const id = pinnedEditorChatId();
                        if (id && window.sessionStorage) sessionStorage.setItem('ai2editor_cleared', String(id));
                    } catch (e) { /* storage blocked */ }
                });
            });
        }

        // Models next (may be slow / may fail — never fatal).
        guardStep('model select', initModelSelect);

        guardStep('chat resize', initResize);
        guardStep('chat detach', initDetach);
        guardStep('chat close', initClose);
        guardStep('chat view state', applyViewState);   // ensure correct initial view (attached by default)

        // "Add Todo" chat feature (shared module) — attaches to the current page's project.
        const todoBtn = document.getElementById('ai-chat-todo');
        if (todoBtn && window.ComservChat && ComservChat.featureTodo) {
            guardStep('add-todo button', function () {
                todoBtn.addEventListener('click', function () {
                    ComservChat.featureTodo.open({
                        pagePath: currentFilePath() || window.location.pathname,
                        pageTitle: (currentFilePath() ? currentFilePath().split('/').pop() : document.title) || '',
                        prefill: lastAiText()
                    });
                });
            });
        }

        // Keep the dirty flag in sync after an Approve applies a suggestion.
        guardStep('editor dirty tracking', function () {
            const editor = getEditor();
            if (editor) {
                editor.session.on('change', function () { _dirty = true; });
            }
        });

        // Apply shared tooltip map to this widget's buttons.
        guardStep('tooltips', function () {
            if (window.ComservChat && ComservChat.tooltips) ComservChat.tooltips.apply(document);
        });


        // Agent + phase controls (minimal analyze → plan → verify → implement UI)
        const agentSel = document.getElementById('ai-editor-agent');
        const phaseSel = document.getElementById('ai-editor-phase');
        const verifyBtn = document.getElementById('ai-editor-verify');
        if (agentSel && !agentSel._wired) {
            agentSel._wired = true;
            agentSel.addEventListener('change', function () {
                _planApproved = false;
                setEditorPhase((agentSel.value === 'documentation' || agentSel.value === 'analyze') ? 'analyze' : currentEditorPhase());
                recordMessage('AI', '<em>Switched agent to ' + escapeHtml(agentSel.value) + '. Flow: analyze → plan → Verify → implement.</em>');
            });
        }
        if (phaseSel && !phaseSel._wired) {
            phaseSel._wired = true;
            phaseSel.addEventListener('change', function () {
                setEditorPhase(phaseSel.value);
            });
            setEditorPhase(phaseSel.value || 'analyze');
        }
        if (verifyBtn && !verifyBtn._wired) {
            verifyBtn._wired = true;
            verifyBtn.addEventListener('click', function () {
                if (verifyBtn.disabled) return;
                _planApproved = true;
                setEditorPhase('implement');
                const plan = approvedPlanText();
                const prompt = 'approve plan. Implement now. Do not restate the plan and do not stop to say you are checking the code. '
                    + 'Apply the approved plan in this turn as SEARCH/REPLACE hunks, each labelled with its file path. '
                    + 'The open buffer is not the work unless the plan names that file.\n\n'
                    + (plan ? ('Approved plan:\n' + plan) : 'Use the plan already in this conversation.');
                sendPrompt(prompt);
            });
        }

        console.log('[AI2EditorChat] chat + suggestion wiring ready');
        guardStep('chat select', wireEditorChatSelect);
        guardStep('prompt seed', seedGuardPrompt);
    }

    function seedGuardPrompt() {
        var params;
        try { params = new URLSearchParams(window.location.search); } catch (e) { return; }
        var prompt = params.get('prompt');
        var line = parseInt(params.get('line') || '0', 10);
        var input = document.getElementById('ai-chat-input');
        if (prompt && input && !input.value) {
            input.value = prompt;
        }
        if (!(line > 0)) { return; }
        var tries = 0;
        var timer = setInterval(function () {
            tries += 1;
            var ed = getEditor();
            if (ed && ed.session && ed.getValue()) {
                ed.gotoLine(line, 0, true);
                clearInterval(timer);
            } else if (tries > 20) {
                clearInterval(timer);
            }
        }, 300);
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', function () { wire(); restoreEditorChat(); initAutoRefresh(); });
    } else {
        wire();
        restoreEditorChat();
        initAutoRefresh();
    }

    console.log('%c[AI2] chat module ready', 'color:#0a0');
    window.AI2Chat = {
        setActiveFile: setActiveFile,
        setClosed: function (v) { _closed = !!v; applyViewState(); },
        isClosed: function () { return !!_closed; },
        isDetached: function () { return !!_detached; },
        reattach: function () {
            _detached = false;
            if (window._aiChatWin && !window._aiChatWin.closed) {
                try { window._aiChatWin.close(); } catch (e) {}
                window._aiChatWin = null;
            }
            applyViewState();
        },
        // Exposed for core.js early preload and external use during AI2 refactor / testing.
        preloadRelatedPipeline: preloadRelatedPipeline,
        // Test/diagnostic hooks for t/ai2_editor_suggestions.test.js
        _prompt: {
            isLongOrStructuredAsk: isLongOrStructuredAsk,
            promptGaps: promptGaps,
            looksVague: looksVague,
            synthesizePrompt: synthesizePrompt,
            implementReplyHasEdit: implementReplyHasEdit,
            implementReplyIsUnusable: implementReplyIsUnusable,
            workPathsForPrompt: workPathsForPrompt,
            historyWithPlan: historyWithPlan,
            turnsWithoutFailedEdits: turnsWithoutFailedEdits
        },
        _suggestions: {
            queueFromReply: queueSuggestionsFromReply,
            approve: approveSuggestion,
            reject: rejectSuggestion,
            approveAll: approveAllEdits,
            list: function () { return pendingSuggestions.slice(); },
            select: function (i) { currentSuggestion = i; renderSuggestions(); }
        }
    };
    window[NS] = window.AI2Chat;
})();
