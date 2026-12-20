browser.storage.local.get({ current: null, history: [], needsLogin: null }).then(function (st) {
    var now = document.getElementById('now');
    var when = document.getElementById('when');
    var hist = document.getElementById('hist');
    var last = '';
    if (st.current) {
        last = 'Build ' + st.current.build + '% | Chat ' + st.current.chat + '%' + (st.current.bot != null ? ' | Bot ' + st.current.bot + '%' : '');
        when.textContent = (st.current.at || '') + (st.current.reason ? (' | ' + st.current.reason) : '');
    }
    if (st.needsLogin && st.needsLogin.at) {
        now.textContent = 'Please log in to grok.com.' + (last ? ' Last reading kept: ' + last : '');
    } else if (last) {
        now.textContent = last;
    }
    (st.history || []).slice(-8).reverse().forEach(function (row) {
        var li = document.createElement('li');
        li.textContent = 'Build ' + row.build + '% | Chat ' + row.chat + '% | ' + (row.at || '');
        hist.appendChild(li);
    });
});
