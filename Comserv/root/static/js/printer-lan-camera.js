// Printer LAN camera. The browser cannot open the printer address, so this
// asks the app to relay a picture and shows that picture in the page.
(function () {
  function setStatus(el, text) {
    if (el) el.textContent = text;
  }

  function boot() {
    var box = document.querySelector('[data-printer-flv]');
    if (!box) return;
    var video = box.querySelector('video');
    var play = box.querySelector('[data-printer-flv-play]');
    var stop = box.querySelector('[data-printer-flv-stop]');
    var status = box.querySelector('[data-printer-flv-status]');
    var printerInput = document.querySelector('input[name="printer_id"]');
    var printerId = printerInput ? printerInput.value : '';
    var timer = null;
    var img = document.createElement('img');
    img.alt = 'Printer camera';
    img.width = 640;
    if (video) video.hidden = true;
    box.insertBefore(img, box.firstChild);

    if (!play || !printerId) return;

    function frameUrl() {
      return '/3d/printer_lan/camera_frame?printer_id=' + encodeURIComponent(printerId) + '&t=' + Date.now();
    }

    play.addEventListener('click', function () {
      setStatus(status, 'Starting camera...');
      fetch('/3d/printer_lan/camera_preview', {
        method: 'POST',
        credentials: 'same-origin',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'printer_id=' + encodeURIComponent(printerId)
      }).then(function (res) {
        return res.json();
      }).then(function (data) {
        if (!data || !data.ok) {
          setStatus(status, (data && data.error) || 'Camera did not start');
          return;
        }
        if (timer) clearInterval(timer);
        function pull() {
          fetch(frameUrl(), { credentials: 'same-origin', cache: 'no-store' }).then(function (res) {
            if (!res || res.status !== 200) return;
            return res.blob();
          }).then(function (blob) {
            if (!blob || !blob.size) return;
            var next = URL.createObjectURL(blob);
            var prev = img.src;
            img.src = next;
            if (prev && prev.indexOf('blob:') === 0) URL.revokeObjectURL(prev);
          }).catch(function () {});
        }
        pull();
        timer = setInterval(pull, 100);
        setStatus(status, 'Showing the picture through this app.');
      }).catch(function () {
        setStatus(status, 'Could not start the camera preview.');
      });
    });

    if (stop) {
      stop.addEventListener('click', function () {
        if (timer) clearInterval(timer);
        timer = null;
        img.removeAttribute('src');
        fetch('/3d/printer_lan/camera_preview_stop', {
          method: 'POST',
          credentials: 'same-origin',
          headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
          body: 'printer_id=' + encodeURIComponent(printerId)
        }).catch(function () {});
        setStatus(status, 'Stopped. The camera connection is free.');
      });
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})();
