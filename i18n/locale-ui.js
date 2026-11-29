/* ============================================================================
   OLLOOS · locale UI (language + country/currency picker)
   ========================================================================== */
(function () {
  'use strict';

  var CSS = [
    '.locale-modal{position:fixed;inset:0;z-index:300;display:flex;align-items:center;justify-content:center;padding:1rem;background:rgba(3,8,6,.74);backdrop-filter:blur(8px)}',
    '.locale-card{width:min(560px,100%);max-height:min(88vh,720px);overflow:auto;background:var(--bg1,#0B120F);border:1px solid var(--line,#1E2C26);border-radius:22px;box-shadow:0 30px 80px rgba(0,0,0,.55);padding:1.3rem 1.3rem 1.1rem}',
    '.locale-head{display:flex;align-items:center;justify-content:space-between;gap:1rem;margin-bottom:.9rem}',
    '.locale-head h3{margin:0;font-family:var(--disp,system-ui);font-size:1.15rem;color:var(--txt,#EAF3EE)}',
    '.locale-sub{color:var(--mut,#9BB0A5);font-size:.8rem;margin:.15rem 0 1rem}',
    '.locale-label{display:block;color:var(--mut,#9BB0A5);font-size:.7rem;letter-spacing:.08em;text-transform:uppercase;font-weight:700;margin:1rem 0 .5rem}',
    '.lang-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(132px,1fr));gap:.45rem}',
    '.lang-btn{display:flex;align-items:center;gap:.55rem;padding:.6rem .7rem;border-radius:12px;border:1px solid var(--line,#1E2C26);background:rgba(255,255,255,.03);color:var(--txt,#EAF3EE);font:inherit;font-size:.82rem;cursor:pointer;text-align:start}',
    '.lang-btn:hover{border-color:var(--br2,#5FE3A1)}',
    '.lang-btn.on{border-color:var(--br2,#5FE3A1);background:rgba(95,227,161,.12);box-shadow:0 0 0 1px var(--br2,#5FE3A1) inset}',
    '.lang-btn .lcode{font-size:.62rem;font-weight:800;letter-spacing:.06em;color:var(--br2,#5FE3A1);border:1px solid currentColor;border-radius:6px;padding:.08rem .28rem}',
    '.locale-select{width:100%;padding:.7rem .8rem;border-radius:12px;border:1px solid var(--line,#1E2C26);background:var(--bg0,#07090A);color:var(--txt,#EAF3EE);font:inherit;font-size:.88rem}',
    '.locale-note{margin-top:.9rem;padding:.7rem .8rem;border-radius:12px;background:rgba(95,227,161,.07);border:1px solid rgba(95,227,161,.18);color:var(--mut,#9BB0A5);font-size:.76rem;line-height:1.5}',
    '.locale-note b{color:var(--br2,#5FE3A1)}',
    '.locale-foot{display:flex;justify-content:flex-end;gap:.5rem;margin-top:1.1rem}',
    'html.rtl .chatfab{right:auto;left:22px}',
    'html.rtl .chatwin{right:auto;left:22px}',
    'html.rtl .toast{right:auto;left:50%;transform:translateX(-50%)}',
    'html.rtl .msg .mt{flex-direction:row-reverse}',
    'html.rtl .scrollprog{transform-origin:right}',
    '@media(max-width:520px){.locale-card{padding:1rem}.lang-grid{grid-template-columns:1fr 1fr}}'
  ].join('\n');

  function injectCss() {
    if (document.getElementById('localeCss')) return;
    var st = document.createElement('style');
    st.id = 'localeCss';
    st.textContent = CSS;
    document.head.appendChild(st);
  }

  function el(tag, cls, html) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (html != null) n.innerHTML = html;
    return n;
  }

  function langBtn(code) {
    var b = el('button', 'lang-btn' + (I18N.getLang() === code ? ' on' : ''));
    b.type = 'button';
    b.setAttribute('data-locale-lang', code);
    b.innerHTML = '<span class="lcode">' + code.toUpperCase() + '</span><span>' + I18N.langName(code) + '</span>';
    return b;
  }

  function buildModal() {
    var old = document.getElementById('localeModal');
    if (old) old.remove();

    var modal = el('div', 'locale-modal');
    modal.id = 'localeModal';
    var card = el('div', 'locale-card');

    var head = el('div', 'locale-head');
    head.appendChild(el('div', '', '<h3>' + I18N.t('Lingua e valuta') + '</h3><p class="locale-sub">' + I18N.t('Scegli la lingua e il paese: l’euro in Europa, il dollaro nel resto del mondo.') + '</p>'));
    var close = el('button', 'ibtn', '✕');
    close.type = 'button';
    close.setAttribute('data-locale-close', '1');
    close.setAttribute('aria-label', I18N.t('Chiudi'));
    head.appendChild(close);
    card.appendChild(head);

    card.appendChild(el('span', 'locale-label', I18N.t('Lingua')));
    var grid = el('div', 'lang-grid');
    I18N.langs().forEach(function (code) { grid.appendChild(langBtn(code)); });
    card.appendChild(grid);

    card.appendChild(el('span', 'locale-label', I18N.t('Paese')));
    var sel = document.createElement('select');
    sel.className = 'locale-select';
    sel.id = 'localeCountry';
    var countries = I18N.countries();
    var groups = [
      [I18N.t('Europa'), countries.europe],
      [I18N.t('Resto del mondo'), countries.world]
    ];
    groups.forEach(function (g) {
      var og = document.createElement('optgroup');
      og.label = g[0];
      g[1].forEach(function (code) {
        var o = document.createElement('option');
        o.value = code;
        o.textContent = I18N.countryName(code) + ' · ' + code;
        if (code === I18N.getCountry()) o.selected = true;
        og.appendChild(o);
      });
      sel.appendChild(og);
    });
    card.appendChild(sel);

    var note = el('div', 'locale-note');
    note.id = 'localeNote';
    card.appendChild(note);

    var foot = el('div', 'locale-foot');
    var done = el('button', 'btn btn-brand btn-sm', I18N.t('Fatto'));
    done.type = 'button';
    done.setAttribute('data-locale-close', '1');
    foot.appendChild(done);
    card.appendChild(foot);

    modal.appendChild(card);
    document.body.appendChild(modal);

    function refreshNote() {
      note.innerHTML = I18N.t('Valuta attiva') + ': <b>' + I18N.getCurrency() + ' (' + I18N.symbol() + ')</b> · ' +
        I18N.t('Paese') + ': <b>' + I18N.countryName(I18N.getCountry()) + '</b><br>' +
        I18N.t('Conversione indicativa: 1 EUR = {rate} USD.', { rate: '1.08' });
    }
    refreshNote();

    modal.addEventListener('click', function (e) {
      if (e.target === modal || e.target.closest('[data-locale-close]')) closeModal();
    });
    grid.addEventListener('click', function (e) {
      var b = e.target.closest('[data-locale-lang]');
      if (!b) return;
      I18N.setLang(b.getAttribute('data-locale-lang'));
      buildModal();
    });
    sel.addEventListener('change', function () {
      I18N.setCountry(sel.value);
      refreshNote();
      updateLabels();
    });
  }

  function openModal() {
    injectCss();
    buildModal();
    document.documentElement.classList.add('locale-open');
  }

  function closeModal() {
    var m = document.getElementById('localeModal');
    if (m) m.remove();
    document.documentElement.classList.remove('locale-open');
  }

  function updateLabels() {
    var txt = I18N.getLang().toUpperCase() + ' · ' + I18N.getCurrency();
    var all = document.querySelectorAll('[data-locale-label]');
    for (var i = 0; i < all.length; i++) all[i].textContent = txt;
    var pill = document.getElementById('baseCurrencyPill');
    if (pill) pill.textContent = I18N.t('Listino base: {cur}', { cur: I18N.getCurrency() });
    if (typeof window.renderPrices === 'function') window.renderPrices();
  }

  document.addEventListener('click', function (e) {
    var t = e.target.closest('[data-act="locale-open"]');
    if (!t) return;
    e.preventDefault();
    openModal();
  }, true);

  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape') closeModal();
  });

  document.addEventListener('olloos:locale', function () {
    updateLabels();
    var m = document.getElementById('localeModal');
    if (m) {
      var note = document.getElementById('localeNote');
      if (note) {
        note.innerHTML = I18N.t('Valuta attiva') + ': <b>' + I18N.getCurrency() + ' (' + I18N.symbol() + ')</b> · ' +
          I18N.t('Paese') + ': <b>' + I18N.countryName(I18N.getCountry()) + '</b><br>' +
          I18N.t('Conversione indicativa: 1 EUR = {rate} USD.', { rate: '1.08' });
      }
    }
  });

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', updateLabels);
  else updateLabels();

  window.OLLOOS_LOCALE = { open: openModal, close: closeModal, refresh: updateLabels };
})();
