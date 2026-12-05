/* Queue Start Print. Opens the file selection on the page.
   Does not start a print. The dialog's own confirm box does that. */
(function () {
  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c];
    });
  }

  function showModal(title) {
    var modal = document.getElementById('printer-files-modal');
    var backdrop = document.getElementById('modal-backdrop');
    var content = document.getElementById('modal-content');
    var titleEl = document.getElementById('modal-printer-title');
    if (!modal || !backdrop || !content) return null;
    document.body.appendChild(backdrop);
    document.body.appendChild(modal);
    modal.style.zIndex = '1200';
    backdrop.style.zIndex = '1199';
    modal.style.display = 'block';
    backdrop.style.display = 'block';
    if (titleEl) titleEl.textContent = title || 'Start Print';
    return content;
  }

  function listHtml(files, info, args) {
    var printerId = args[0];
    var modelId = args[4];
    var jobId = args[7];
    var all = ((files && files.local) || []).concat((files && files.udisk) || []).filter(function (f) {
      return f && !f.is_dir;
    });
    var lib = (info && info.library) || [];
    var h = '<form method="post" action="/3d/printer_lan/command" class="app-form">';
    h += '<input type="hidden" name="printer_id" value="' + esc(printerId) + '">';
    h += '<input type="hidden" name="cmd" value="start_print">';
    h += '<input type="hidden" name="path" value="/">';
    h += '<input type="hidden" name="model_id" value="' + esc(modelId) + '">';
    if (jobId) h += '<input type="hidden" name="job_id" value="' + esc(jobId) + '">';
    h += '<input type="hidden" name="filename" id="sp-filename">';
    h += '<input type="hidden" name="storage" id="sp-storage" value="local">';
    h += '<input type="hidden" name="file_source" id="sp-source">';
    h += '<input type="hidden" name="library_file" id="sp-libfile">';
    h += '<p><strong>Step 1 — which file</strong></p>';
    if (!all.length && !lib.length) {
      h += '<p>The printer returned no files, and this job has no sliced library file.</p></form>';
      return h;
    }
    var first = true;
    function radio(val, label) {
      var r = '<label style="display:block;"><input type="radio" name="sp_pick" value="' + esc(val) + '"' + (first ? ' checked' : '') + '> ' + label + '</label>';
      first = false;
      return r;
    }
    for (var i = 0; i < all.length && i < 12; i++) {
      h += radio('p:' + (all[i].storage || 'local') + ':' + all[i].name, 'On the printer: <code>' + esc(all[i].name) + '</code>');
    }
    for (var j = 0; j < lib.length && j < 6; j++) {
      h += radio('l:' + lib[j].path, 'Send from library: <code>' + esc(lib[j].name) + '</code>' + (lib[j].own ? ' (this job)' : ''));
    }
    h += '<p style="margin-top:0.6em;"><label><input type="checkbox" name="confirm_start" value="1" required> I checked the file — start this file</label></p>';
    h += '<button type="submit" class="btn">Start print</button></form>';
    return h;
  }

  function wireSimple(content) {
    var form = content.querySelector('form');
    if (!form) return;
    form.addEventListener('submit', function () {
      var pick = form.querySelector('input[name="sp_pick"]:checked');
      var val = pick ? pick.value : '';
      var file = document.getElementById('sp-filename');
      var storage = document.getElementById('sp-storage');
      var source = document.getElementById('sp-source');
      var lib = document.getElementById('sp-libfile');
      if (val.indexOf('l:') === 0) {
        if (source) source.value = 'upload';
        if (lib) lib.value = val.slice(2);
        if (file) file.value = val.slice(2).split('/').pop();
      } else if (val.indexOf('p:') === 0) {
        var rest = val.slice(2);
        var colon = rest.indexOf(':');
        if (source) source.value = 'existing';
        if (storage) storage.value = colon >= 0 ? rest.slice(0, colon) : 'local';
        if (file) file.value = colon >= 0 ? rest.slice(colon + 1) : rest;
      }
    });
  }

  function simpleList(content, args) {
    var printerId = args[0];
    var modelId = args[4];
    var libraryFile = args[6];
    var fu = '/3d/printer_lan/files?printer_id=' + encodeURIComponent(printerId) + '&model_id=' + encodeURIComponent(modelId);
    var ju = '/3d/printer_lan/job_info?printer_id=' + encodeURIComponent(printerId) + '&model_id=' + encodeURIComponent(modelId);
    if (libraryFile) ju += '&library_file=' + encodeURIComponent(libraryFile);
    Promise.all([
      fetch(fu, { credentials: 'same-origin' }).then(function (r) { return r.json(); }),
      fetch(ju, { credentials: 'same-origin' }).then(function (r) { return r.json(); })
    ]).then(function (res) {
      content.innerHTML = listHtml(res[0], res[1], args);
      wireSimple(content);
    }).catch(function (e) {
      content.innerHTML = '<p>Could not load the file list. ' + esc(e) + '</p>';
    });
  }

  function openSelection(btn) {
    var jobModel = btn.getAttribute('data-job-model') || '';
    var content = showModal(jobModel ? 'Start Print — ' + jobModel : 'Start Print');
    if (!content) {
      window.alert('Print selection is missing on this page. Reload /3d/queue and try Start Print again.');
      return;
    }
    content.innerHTML = '<p>Reading the job file and the printer...</p>';
    var args = [
      btn.getAttribute('data-printer-id') || '',
      btn.getAttribute('data-printer-name') || '',
      jobModel,
      btn.getAttribute('data-item-sku') || '',
      btn.getAttribute('data-model-id') || '0',
      btn.getAttribute('data-item-name') || '',
      btn.getAttribute('data-library-file') || '',
      btn.getAttribute('data-job-id') || ''
    ];
    if (typeof window.showPrinterFiles === 'function') {
      window.showPrinterFiles.apply(window, args);
      return;
    }
    simpleList(content, args);
  }

  document.addEventListener('click', function (e) {
    var btn = e.target.closest('[data-action="start-print"]');
    if (!btn) return;
    e.preventDefault();
    openSelection(btn);
  });

  var NAME_HEX = {
    red: '#E10600', white: '#F4F4F4', black: '#1A1A1A', blue: '#0057B8',
    green: '#009639', yellow: '#FFD100', orange: '#FF6A00', clear: '#E8E8E8',
    transparent: '#E8E8E8', grey: '#808080', gray: '#808080', pink: '#FF69B4',
    purple: '#6B3FA0', brown: '#8B4513'
  };

  function hexForName(name) {
    var n = String(name || '').toLowerCase();
    if (/^#[0-9a-f]{6}$/i.test(n)) return n;
    var keys = Object.keys(NAME_HEX).sort(function (a, b) { return b.length - a.length; });
    for (var i = 0; i < keys.length; i++) {
      if (n.indexOf(keys[i]) >= 0) return NAME_HEX[keys[i]];
    }
    return '';
  }

  function colourDist(aHex, bHex) {
    var a = String(aHex || '').replace('#', '');
    var b = String(bHex || '').replace('#', '');
    if (a.length !== 6 || b.length !== 6) return 999;
    var ar = parseInt(a.slice(0, 2), 16), ag = parseInt(a.slice(2, 4), 16), ab = parseInt(a.slice(4, 6), 16);
    var br = parseInt(b.slice(0, 2), 16), bg = parseInt(b.slice(2, 4), 16), bb = parseInt(b.slice(4, 6), 16);
    return Math.sqrt(Math.pow(ar - br, 2) + Math.pow(ag - bg, 2) + Math.pow(ab - bb, 2));
  }

  function syncAms(sel) {
    if (!sel || !sel.name) return;
    var n = sel.name.replace('ams_slot_', '');
    var box = document.getElementById('ps-colours');
    if (!box) return;
    var hid = box.querySelector('[name="ams_color_' + n + '"]');
    var opt = sel.options[sel.selectedIndex];
    if (hid) hid.value = (opt && opt.getAttribute('data-hex')) || '';
    var warn = sel.parentNode ? sel.parentNode.querySelector('.ps-warn') : null;
    if (!warn) return;
    var color = box.querySelector('[name="paint_color_' + n + '"]');
    var slotHex = opt ? (opt.getAttribute('data-hex') || '') : '';
    warn.textContent = (sel.value !== '' && slotHex && color && colourDist(color.value, slotHex) > 80) ? 'colour differs' : '';
  }

  function applyFilament(sel) {
    var row = sel.getAttribute('data-row');
    var box = document.getElementById('ps-colours');
    if (!box || row == null) return;
    var opt = sel.options[sel.selectedIndex];
    if (!opt || !opt.value) return;
    var hex = hexForName(opt.getAttribute('data-color') || opt.text);
    var color = box.querySelector('[name="paint_color_' + row + '"]');
    var typ = box.querySelector('[name="material_type_' + row + '"]');
    if (color && hex) color.value = hex;
    var t = opt.getAttribute('data-type') || '';
    if (typ && t) typ.value = t;
    var slot = box.querySelector('[name="ams_slot_' + row + '"]');
    if (slot) syncAms(slot);
  }

  function labelSlots(slots) {
    var box = document.getElementById('ps-colours');
    if (!box) return;
    var selects = box.querySelectorAll('select[name^="ams_slot_"]');
    for (var i = 0; i < selects.length; i++) {
      var sel = selects[i];
      var keep = sel.value;
      for (var o = 0; o < sel.options.length; o++) {
        var opt = sel.options[o];
        if (opt.value === '') continue;
        var sl = slots[opt.value] || {};
        opt.setAttribute('data-hex', sl.hex || '');
        var label = 'Slot ' + (Number(opt.value) + 1);
        if (sl.hex || sl.type) label += ' ' + (sl.hex || '') + (sl.type ? ' ' + sl.type : '');
        opt.text = label;
      }
      if (keep) sel.value = keep;
    }
  }

  function fillColours(job, slots) {
    var box = document.getElementById('ps-colours');
    if (!box) return;
    slots = slots || [];
    labelSlots(slots);
    var cols = (job && job.colours) || [];
    var used = {};
    for (var c = 0; c < cols.length && c < 4; c++) {
      var col = cols[c];
      var color = box.querySelector('[name="paint_color_' + c + '"]');
      var idx = box.querySelector('[name="paint_index_' + c + '"]');
      var typ = box.querySelector('[name="material_type_' + c + '"]');
      var grams = document.getElementById('ps-grams-' + c);
      var sel = box.querySelector('[name="ams_slot_' + c + '"]');
      if (color && /^#[0-9a-fA-F]{6}$/.test(col.hex || '')) color.value = col.hex;
      if (idx && col.paint_index != null && String(col.paint_index) !== '') idx.value = col.paint_index;
      if (typ && col.type) typ.value = col.type;
      if (grams) grams.textContent = (col.type ? col.type + ' ' : '') + (col.grams ? col.grams + ' g' : '');
      if (sel && slots.length) {
        var best = -1;
        var bestD = 1e9;
        for (var k = 0; k < slots.length && k < 4; k++) {
          if (used[k]) continue;
          var d = colourDist(col.hex, slots[k].hex);
          if ((slots[k].type || '').toUpperCase() !== (col.type || '').toUpperCase()) d += 200;
          if (d < bestD) { bestD = d; best = k; }
        }
        if (best >= 0 && bestD < 120) {
          sel.value = String(best);
          used[best] = 1;
        }
        syncAms(sel);
      }
    }
    if (!box.getAttribute('data-wired')) {
      box.setAttribute('data-wired', '1');
      box.addEventListener('change', function (e) {
        var t = e.target;
        if (!t) return;
        if (t.name && t.name.indexOf('ams_slot_') === 0) syncAms(t);
        if (t.classList && t.classList.contains('ps-filament')) applyFilament(t);
      });
    }
  }

  function fillSetup() {
    var box = document.getElementById('print-setup');
    var form = document.getElementById('print-setup-form');
    var sel = document.getElementById('ps-files');
    if (!box || !form || !sel) return;
    fillColours({}, []);
    var q = new URLSearchParams(window.location.search);
    var printerId = q.get('printer_id') || '';
    var modelId = q.get('model_id') || '';
    var jobId = q.get('job_id') || '';
    var jobEl = document.getElementById('ps-job');
    var modelEl = document.getElementById('ps-model');
    var status = document.getElementById('ps-status');
    if (jobEl) jobEl.value = jobId;
    if (modelEl) modelEl.value = modelId;
    form.addEventListener('submit', function () {
      var v = sel.value || '';
      if (v.indexOf('library:') === 0) {
        var path = v.slice(8);
        var source = document.getElementById('ps-source');
        var lib = document.getElementById('ps-libfile');
        if (source) source.value = 'upload';
        if (lib) lib.value = path;
        var hid = document.getElementById('ps-filename');
        if (!hid) {
          hid = document.createElement('input');
          hid.type = 'hidden';
          hid.id = 'ps-filename';
          hid.name = 'filename';
          form.appendChild(hid);
        }
        hid.value = path.split('/').pop();
        sel.removeAttribute('name');
      }
    });
    if (!printerId) return;
    if (status) status.textContent = 'Reading the job file and the printer file list...';
    var fu = '/3d/printer_lan/files?printer_id=' + encodeURIComponent(printerId);
    var ju = '/3d/printer_lan/job_info?printer_id=' + encodeURIComponent(printerId) + '&model_id=' + encodeURIComponent(modelId);
    Promise.all([
      fetch(fu, { credentials: 'same-origin' }).then(function (r) { return r.json(); }),
      modelId ? fetch(ju, { credentials: 'same-origin' }).then(function (r) { return r.json(); }) : Promise.resolve({})
    ]).then(function (res) {
      var files = res[0] || {};
      var info = res[1] || {};
      var all = ((files.local) || []).concat(files.udisk || []).filter(function (f) { return f && !f.is_dir; });
      var lib = (info.library) || [];
      var html = '';
      for (var i = 0; i < lib.length; i++) {
        html += '<option value="library:' + esc(lib[i].path) + '">Send from library: ' + esc(lib[i].name) + (lib[i].own ? ' (this job)' : '') + '</option>';
      }
      for (var j = 0; j < all.length; j++) {
        html += '<option value="' + esc(all[j].name) + '">' + esc(all[j].name) + '</option>';
      }
      if (html) sel.innerHTML = html;
      if (lib.length) sel.value = 'library:' + lib[0].path;
      var slots = [];
      var printers = info.printers || [];
      for (var p = 0; p < printers.length; p++) {
        if (String(printers[p].id) === String(printerId)) slots = printers[p].ace_slots || [];
      }
      fillColours(info.job, slots);
      if (status) {
        status.textContent = (all.length ? all.length + ' printer files. ' : 'No printer files. ')
          + (lib.length ? 'Job file is at the top of the list. ' : '')
          + 'Set each colour and its ACE slot. Not used keeps the colour already in the file. Then tick start.';
      }
    }).catch(function (e) {
      if (status) status.textContent = 'Could not add the job file. The printer list above is still usable. ' + String(e);
    });
  }

  fillSetup();

  if (typeof window.closePrinterFilesModal !== 'function') {
    window.closePrinterFilesModal = function () {
      var modal = document.getElementById('printer-files-modal');
      var backdrop = document.getElementById('modal-backdrop');
      if (modal) modal.style.display = 'none';
      if (backdrop) backdrop.style.display = 'none';
    };
  }
})();
