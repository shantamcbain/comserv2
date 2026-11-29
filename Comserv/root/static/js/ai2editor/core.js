/**
 * core.js
 * AI2 Editor Core - EditorAdapter abstraction + reusable file operations
 * Logging prefix: [AI2Editor]
 *
 * This module provides a swappable editor interface so the underlying
 * editor (Ace, Monaco, etc.) can be changed without touching popup.js.
 */

(function() {
    'use strict';

    const NS = 'AI2Editor';

    /**
     * EditorAdapter
     * Abstract wrapper around the concrete editor implementation.
     * Current implementation uses Ace.
     */
    class EditorAdapter {
        constructor(containerId, options = {}) {
            this.containerId = containerId;
            this.options = Object.assign({
                theme: 'ace/theme/twilight',
                mode: 'ace/mode/perl',
                fontSize: '14px',
                showPrintMargin: false,
                wrap: true,
                enableBasicAutocompletion: true,
                enableLiveAutocompletion: true
            }, options);

            this.editor = null;
            this._init();
        }

        _init() {
            if (typeof ace === 'undefined') {
                console.error(`[${NS}] Ace editor not loaded`);
                return;
            }

            const container = document.getElementById(this.containerId);
            if (!container) {
                console.error(`[${NS}] Container not found: ${this.containerId}`);
                return;
            }

            this.editor = ace.edit(container);
            this.editor.setTheme(this.options.theme);
            this.editor.session.setMode(this.options.mode);
            this.editor.setOptions(this.options);

            console.log(`[${NS}] EditorAdapter initialized with Ace`);
        }

        setValue(content, cursorPos = -1) {
            if (!this.editor) return;
            this.editor.setValue(content || '', cursorPos);
        }

        getValue() {
            return this.editor ? this.editor.getValue() : '';
        }

        setMode(mode) {
            if (this.editor) {
                this.editor.session.setMode(mode);
            }
        }

        setTheme(theme) {
            if (this.editor) {
                this.editor.setTheme(theme);
            }
        }

        focus() {
            if (this.editor) {
                this.editor.focus();
            }
        }

        on(event, handler) {
            if (this.editor) {
                this.editor.session.on(event, handler);
            }
        }

        destroy() {
            if (this.editor) {
                this.editor.destroy();
                this.editor = null;
            }
        }
    }

    /**
     * File operations – reuse existing /ai2/load_file and /ai2/file_checksum
     */
    async function loadFileContent(path) {
        try {
            const res = await fetch(`/ai2/load_file?path=${encodeURIComponent(path)}`);
            if (!res.ok) throw new Error(`HTTP ${res.status}`);
            const data = await res.json();
            console.log(`[${NS}] File loaded: ${path}`);
            return data;
        } catch (err) {
            console.error(`[${NS}] loadFileContent error:`, err);
            throw err;
        }
    }

    async function getFileMtime(path) {
        try {
            const res = await fetch(`/ai2/file_checksum?path=${encodeURIComponent(path)}`);
            if (!res.ok) return null;
            const data = await res.json();
            return data.mtime || null;
        } catch (err) {
            console.error(`[${NS}] getFileMtime error:`, err);
            return null;
        }
    }

    /**
     * openFile — load a file into the active Ace editor on demand (used by the
     * Project panel file tree). Mirrors the popup's inline on-open load: gets
     * the content, sets the Ace value, resets dirty/save state, and updates the
     * tab label + status. Safe to call before Ace is ready (polls briefly).
     *
     * Returns a Promise that resolves to the loaded { path, content } or rejects.
     */
    let _openTries = 0;
    function openFile(path) {
        return new Promise((resolve, reject) => {
            _openTries = 0;
            function tryLoad() {
                if (!(window.ace && ace.edit)) {
                    if (_openTries < 20) { _openTries++; setTimeout(tryLoad, 200); }
                    else reject(new Error('Ace not available'));
                    return;
                }
                loadFileContent(path).then(function (data) {
                    if (!data || data.content === undefined) {
                        reject(new Error('empty or missing content'));
                        return;
                    }
                    const editor = ace.edit('ace-editor');
                    if (typeof editor.setReadOnly === 'function') editor.setReadOnly(false);
                    window.AI2_HANDOFF_OPEN = null;
                    editor.setValue(data.content, -1);
                    editor.clearSelection();
                    if (window.AI2Wysiwyg && typeof window.AI2Wysiwyg.refreshFromAce === 'function') {
                        window.AI2Wysiwyg.refreshFromAce();
                    }
                    editor.session.startNewLine = null;
                    if (typeof editor.session.$resetUndo === 'function') {
                        editor.session.$resetUndo();
                    }
                    const fileName = path.split('/').pop();
                    const tabLabel = document.getElementById('file-tab-label');
                    if (tabLabel) tabLabel.textContent = fileName;
                    const statusEl = document.getElementById('file-status');
                    if (statusEl) {
                        statusEl.textContent = 'Loaded';
                        statusEl.style.color = '#888';
                    }
                    const saveBtn = document.getElementById('save-btn');
                    if (saveBtn) {
                        saveBtn.style.display = 'none';
                        saveBtn.disabled = false;
                        saveBtn.textContent = 'Save';
                    }
                    window.AI2_FILE_TO_LOAD = path;
                    // Let the chat sidebar know which file is active.
                    if (window.AI2EditorPopup && typeof window.AI2EditorPopup.setActiveFile === 'function') {
                        window.AI2EditorPopup.setActiveFile(path);
                    }
                    if (window.AI2Chat && typeof window.AI2Chat.setActiveFile === 'function') {
                        window.AI2Chat.setActiveFile(path);
                    }
                    // Beefed-up: trigger early pipeline preload in chat for auto-related controller knowledge
                    // (handles open-file vs analyzed-page distinction during testing/fixes).
                    if (window.AI2Chat && typeof window.AI2Chat.preloadRelatedPipeline === 'function') {
                        window.AI2Chat.preloadRelatedPipeline(path).catch(() => {});
                    }
                    console.log(`[${NS}] opened file: ${path}`);
                    // The editor area may have just been revealed / resized
                    // (e.g. Project panel opened) — ask Ace to recompute its
                    // layout so the content fills the newly-sized area.
                    resizeEditor();
                    resolve({ path: path, content: data.content });
                }).catch(function (err) {
                    console.error(`[${NS}] openFile error:`, err);
                    reject(err);
                });
            }
            tryLoad();
        });
    }

    /**
     * openHandoff — load a read-only handoff from /ai2/handoffs/open into Ace.
     * Does not use /ai2/load_file (those paths are confined to the worktree).
     * Callers should not offer Save; Send to chat is separate.
     */
    function openHandoff(name) {
        return new Promise((resolve, reject) => {
            if (!name) { reject(new Error('name required')); return; }
            fetch('/ai2/handoffs/open?name=' + encodeURIComponent(name))
                .then(function (r) { return r.json().then(function (data) { return { ok: r.ok, data: data }; }); })
                .then(function (res) {
                    var data = res.data || {};
                    if (!res.ok || !data.success) {
                        reject(new Error((data && data.error) || 'handoff open failed'));
                        return;
                    }
                    if (!(window.ace && ace.edit)) {
                        reject(new Error('Ace not available'));
                        return;
                    }
                    const editor = ace.edit('ace-editor');
                    editor.setValue(data.content || '', -1);
                    editor.clearSelection();
                    if (typeof editor.setReadOnly === 'function') editor.setReadOnly(true);
                    try { if (editor.session && editor.session.setMode) editor.session.setMode('ace/mode/markdown'); } catch (e) { /* optional */ }
                    if (window.AI2Wysiwyg && typeof window.AI2Wysiwyg.refreshFromAce === 'function') {
                        window.AI2Wysiwyg.refreshFromAce();
                    }
                    const tabLabel = document.getElementById('file-tab-label');
                    if (tabLabel) tabLabel.textContent = data.name || name;
                    const statusEl = document.getElementById('file-status');
                    if (statusEl) {
                        statusEl.textContent = 'Read-only handoff';
                        statusEl.style.color = '#9ab';
                    }
                    const saveBtn = document.getElementById('save-btn');
                    if (saveBtn) {
                        saveBtn.style.display = 'none';
                        saveBtn.disabled = true;
                    }
                    window.AI2_FILE_TO_LOAD = null;
                    window.AI2_HANDOFF_OPEN = data.name || name;
                    if (window.AI2EditorPopup && typeof window.AI2EditorPopup.setActiveFile === 'function') {
                        window.AI2EditorPopup.setActiveFile(null);
                    }
                    resizeEditor();
                    resolve({ name: data.name, path: data.path, content: data.content, title: data.title });
                })
                .catch(function (err) { reject(err); });
        });
    }

    /**
     * sendHandoffToChat — put a handoff into the chat box. Does not send it.
     */
    function sendHandoffToChat(name, content, title) {
        var label = title || name || 'handoff';
        var text = 'Handoff "' + label + '" (' + (name || '') + '). Please wait for me to confirm before continuing this work.\n\n' + (content || '');
        var input = document.getElementById('ai-chat-input') || document.getElementById('chat-input');
        if (!input) return false;
        input.value = text;
        input.focus();
        try { input.dispatchEvent(new Event('input', { bubbles: true })); } catch (e) { /* old browsers */ }
        return true;
    }

        /**
     * resizeEditor — force the Ace editor to recompute its layout. Needed when
     * its container is shown / resized (e.g. the Project panel opens, the
     * window resizes) because Ace only auto-sizes on its own init. Safe no-op
     * if Ace isn't ready yet.
     */
    function resizeEditor() {
        try {
            if (typeof ace !== 'undefined' && ace.edit) {
                var el = document.getElementById('ace-editor');
                // Only resize if an Ace instance already exists on the
                // container (Ace adds the 'ace_editor' class). This avoids
                // creating a stray empty editor when the panel is opened
                // before any file is loaded.
                if (el && el.classList.contains('ace_editor')) {
                    var ed = ace.edit('ace-editor');
                    if (ed && typeof ed.resize === 'function') ed.resize();
                }
            }
        } catch (e) { /* non-fatal */ }
    }

    // Keep the editor laid out correctly whenever its container changes size.
    window.addEventListener('resize', resizeEditor);
    document.addEventListener('ai2:panel-open', resizeEditor);
    document.addEventListener('ai2:panel-close', resizeEditor);
    document.addEventListener('ai2:panel-resize', resizeEditor);
    const editors = {
        ace: EditorAdapter
        // richtext is registered by adapters/richtext.js (visual overlay; Ace stays the buffer)
    };

    function registerEditor(name, AdapterClass) {
        editors[name] = AdapterClass;
    }

    function getAvailableEditors() {
        return Object.keys(editors);
    }

    function createEditor(name, containerId, options = {}) {
        const Adapter = editors[name];
        if (!Adapter) {
            console.error(`[${NS}] Unknown editor: ${name}`);
            return null;
        }
        return new Adapter(containerId, options);
    }

    // Expose public API
    window.AI2EditorCore = {
        EditorAdapter,
        loadFileContent,
        getFileMtime,
        openFile,
        openHandoff,
        sendHandoffToChat,
        resizeEditor,
        registerEditor,
        getAvailableEditors,
        createEditor,
        NS
    };

    function initCore() {
        if (document.documentElement.dataset.ai2editorCore) return;
        document.documentElement.dataset.ai2editorCore = '1';
        console.log(`[${NS}] core initialized (idempotent)`);
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', initCore);
    } else {
        initCore();
    }
    document.addEventListener('htmx:afterSwap', initCore);

    // Island bootstrap helper (called from js_load.tt)
    let islandTries = 0;
    function initIslandPopup() {
        const container = document.getElementById('ace-editor');
        if (!container) {
            if (islandTries < 1) {
                islandTries++;
                setTimeout(initIslandPopup, 300);
            }
            return;
        }
        if (container.dataset.initialized === '1') return;
        container.dataset.initialized = '1';

        if (typeof ace === 'undefined') {
            console.warn(`[${NS}] Ace not ready, retrying...`);
            setTimeout(initIslandPopup, 400);
            return;
        }

        // Delegate to popup.js if present
        if (window.AI2EditorPopup && typeof window.AI2EditorPopup.initPopupEditor === 'function') {
            window.AI2EditorPopup.initPopupEditor();
            console.log(`[${NS}] Island popup initialized via popup.js`);
        } else {
            console.log(`[${NS}] popup.js not ready for island init`);
        }
    }

    window.AI2EditorCore.initIslandPopup = initIslandPopup;

    console.log(`[${NS}] core.js loaded`);

})();