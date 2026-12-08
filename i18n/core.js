/* ============================================================================
   OLLOOS · i18n + currency engine
   ----------------------------------------------------------------------------
   Translations are keyed by the Italian source string. Each catalog file
   (landing.js, salon.js, client.js, dynamic.js, legal.js) adds entries to
   window.OLLOOS_TR:

     "Testo italiano": { en:"...", fr:"...", es:"...", pt:"...", de:"...", ar:"..." }

   The engine walks the DOM and translates text nodes/attributes in place.
   It remembers the Italian source for every node, so switching language
   does not require a page reload.
   ========================================================================== */
(function () {
  'use strict';

  var TR = window.OLLOOS_TR = window.OLLOOS_TR || {};
  var LANGS = ['it', 'en', 'fr', 'es', 'pt', 'de', 'ar'];
  var LANG_NAMES = {
    it: 'Italiano', en: 'English', fr: 'Français', es: 'Español',
    pt: 'Português', de: 'Deutsch', ar: 'العربية'
  };
  var RTL = { ar: true };
  var SYMBOL = { EUR: '€', USD: '$' };
  var FX = { EUR: 1, USD: 1.08 }; // indicative: 1 EUR = 1.08 USD

  // Countries treated as "Europe" for the EUR / USD rule.
  var EUROPE = [
    'IT','FR','DE','ES','PT','NL','BE','LU','IE','AT','FI','GR','CY','MT',
    'EE','LV','LT','SK','SI','HR','RO','BG','HU','PL','CZ','DK','SE','NO',
    'CH','GB','IS','LI','MC','SM','VA','AD','RS','BA','ME','MK','AL','XK',
    'MD','UA'
  ];
  var EUROPE_SET = {};
  EUROPE.forEach(function (c) { EUROPE_SET[c] = true; });

  var WORLD = [
    'US','CA','MX','BR','AR','CL','CO','PE','UY','PY','BO','EC','VE',
    'AU','NZ','JP','CN','KR','IN','SG','AE','SA','QA','KW','BH','OM',
    'EG','ZA','NG','KE','MA','TN','DZ','IL','TR'
  ];

  var STORE_LANG = 'olloos_lang';
  var STORE_COUNTRY = 'olloos_country';

  var lang = 'it';
  var country = 'IT';
  var currency = 'EUR';

  var maps = {};
  var nodeRecords = new WeakMap();
  var attrRecords = new WeakMap();
  var fieldRecords = new WeakMap();
  var docSrc = { title: null, desc: null, ogt: null, ogd: null };
  var applying = false;
  var scheduled = false;
  var observed = false;

  function normalize(s) {
    return String(s == null ? '' : s)
      .replace(/[\u2018\u2019]/g, "'")
      .replace(/[\u201C\u201D]/g, '"')
      .replace(/\u00A0/g, ' ')
      .replace(/\u2212/g, '-')
      .replace(/\u2026/g, '...')
      .replace(/\uFE0F/g, '')
      .replace(/\s+/g, ' ')
      .trim();
  }

  function buildMap(l) {
    if (maps[l]) return maps[l];
    var m = new Map();
    for (var k in TR) {
      if (!Object.prototype.hasOwnProperty.call(TR, k)) continue;
      var v = TR[k] && TR[k][l];
      if (v != null && v !== '') m.set(normalize(k), v);
    }
    maps[l] = m;
    return m;
  }

  function interpolate(s, vars) {
    if (!vars) return s;
    return String(s).replace(/\{(\w+)\}/g, function (_, k) {
      return vars[k] != null ? String(vars[k]) : '{' + k + '}';
    });
  }

  function t(s, vars) {
    if (s == null) return '';
    var out = String(s);
    if (lang !== 'it') {
      var v = buildMap(lang).get(normalize(out));
      if (v != null) out = v;
    }
    return interpolate(out, vars);
  }

  function translateText(src) {
    if (lang === 'it') return src;
    var v = buildMap(lang).get(normalize(src));
    if (v == null) return src;
    var lead = (src.match(/^\s*/) || [''])[0];
    var trail = (src.match(/\s*$/) || [''])[0];
    return lead + v + trail;
  }

  function skipEl(el) {
    if (!el) return false;
    var tag = el.nodeName;
    if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEXTAREA') return true;
    if (el.closest && el.closest('[data-i18n-skip]')) return true;
    return false;
  }

  function applyTextNode(node) {
    var parent = node.parentNode;
    if (!parent || skipEl(parent)) return;
    var rec = nodeRecords.get(node);
    var cur = node.nodeValue;
    if (!rec) { rec = { src: cur, out: null }; nodeRecords.set(node, rec); }
    else if (cur !== rec.out) { rec.src = cur; }
    var out = translateText(rec.src);
    if (out !== cur) node.nodeValue = out;
    rec.out = out;
  }

  var ATTRS = ['placeholder', 'aria-label', 'title', 'alt'];
  function applyAttrs(el) {
    if (!el || !el.getAttribute || skipEl(el)) return;
    var rec = attrRecords.get(el);
    if (!rec) { rec = {}; attrRecords.set(el, rec); }
    for (var i = 0; i < ATTRS.length; i++) {
      var a = ATTRS[i];
      if (!el.hasAttribute(a)) continue;
      var cur = el.getAttribute(a);
      var r = rec[a];
      if (!r) { r = { src: cur, out: null }; rec[a] = r; }
      else if (cur !== r.out) { r.src = cur; }
      var out = translateText(r.src);
      if (out !== cur) el.setAttribute(a, out);
      r.out = out;
    }
  }

  function applyFields(root) {
    var fields = (root || document).querySelectorAll('textarea, input[type="text"]');
    for (var i = 0; i < fields.length; i++) {
      var f = fields[i];
      if (f.closest && f.closest('[data-i18n-skip]')) continue;
      if (document.activeElement === f) continue;
      var val = f.value;
      if (!val) continue;
      var rec = fieldRecords.get(f);
      if (!rec) { rec = { src: val, out: null }; fieldRecords.set(f, rec); }
      else if (val !== rec.out) { rec.src = val; }
      var out = translateText(rec.src);
      if (out !== val) {
        f.value = out;
        if (f.tagName === 'TEXTAREA') f.defaultValue = out;
      }
      rec.out = out;
    }
  }

  function applyDoc() {
    if (document.title) {
      var curTitle = document.title;
      if (docSrc.title == null) docSrc.title = curTitle;
      else if (curTitle !== docSrc.titleOut) docSrc.title = curTitle;
      var outTitle = translateText(docSrc.title);
      if (outTitle !== curTitle) document.title = outTitle;
      docSrc.titleOut = outTitle;
    }
    var md = document.querySelector('meta[name="description"]');
    if (md) {
      if (docSrc.desc == null) docSrc.desc = md.getAttribute('content') || '';
      md.setAttribute('content', translateText(docSrc.desc));
    }
    var ogt = document.querySelector('meta[property="og:title"]');
    if (ogt) {
      if (docSrc.ogt == null) docSrc.ogt = ogt.getAttribute('content') || '';
      ogt.setAttribute('content', translateText(docSrc.ogt));
    }
    var ogd = document.querySelector('meta[property="og:description"]');
    if (ogd) {
      if (docSrc.ogd == null) docSrc.ogd = ogd.getAttribute('content') || '';
      ogd.setAttribute('content', translateText(docSrc.ogd));
    }
  }

  function walk(root) {
    if (!root) return;
    if (root.nodeType === 3) { applyTextNode(root); return; }
    if (root.nodeType !== 1 && root.nodeType !== 9 && root.nodeType !== 11) return;
    if (root.nodeType === 1 && skipEl(root)) return;
    var tw = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, null);
    var n;
    while ((n = tw.nextNode())) applyTextNode(n);
    if (root.querySelectorAll) {
      var els = root.querySelectorAll('[placeholder],[aria-label],[title],[alt]');
      for (var i = 0; i < els.length; i++) applyAttrs(els[i]);
    }
    if (root.nodeType === 1) applyAttrs(root);
  }

  function apply(root) {
    if (applying) return;
    applying = true;
    try {
      walk(root || document.body);
      applyFields(root || document);
      applyDoc();
    } finally {
      applying = false;
    }
  }

  function scheduleApply() {
    if (scheduled) return;
    scheduled = true;
    /* setTimeout instead of requestAnimationFrame: rAF is paused in
       background tabs, which left freshly rendered strings untranslated. */
    setTimeout(function () { scheduled = false; apply(document.body); }, 16);
  }

  function observe() {
    if (observed || !window.MutationObserver) return;
    observed = true;
    var mo = new MutationObserver(function (muts) {
      if (applying) return;
      for (var i = 0; i < muts.length; i++) {
        var m = muts[i];
        if (m.type === 'characterData' || m.type === 'attributes' ||
            (m.addedNodes && m.addedNodes.length)) {
          scheduleApply();
          return;
        }
      }
    });
    mo.observe(document.body, {
      childList: true, subtree: true, characterData: true,
      attributes: true, attributeFilter: ATTRS
    });
  }

  function localeTag() {
    if (lang === 'pt') return 'pt-PT';
    if (lang === 'en') return 'en-GB';
    return lang;
  }

  function parseDate(s) {
    var p = String(s || '').split('-');
    return new Date(+p[0], (+p[1] || 1) - 1, +p[2] || 1);
  }

  function date(s, style) {
    var d = parseDate(s);
    if (isNaN(d.getTime())) return String(s || '');
    var opts;
    if (style === 'md') opts = { day: 'numeric', month: 'short' };
    else if (style === 'long') opts = { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' };
    else if (style === 'weekday') opts = { weekday: 'long' };
    else opts = { weekday: 'short', day: 'numeric', month: 'short' };
    try {
      return new Intl.DateTimeFormat(localeTag(), opts).format(d);
    } catch (e) {
      return String(s || '');
    }
  }

  function weekdayFull(dow) {
    var d = new Date(2024, 0, 7); // Sunday
    d.setDate(d.getDate() + (Number(dow) || 0));
    try {
      return new Intl.DateTimeFormat(localeTag(), { weekday: 'long' }).format(d);
    } catch (e) {
      return ['Domenica','Lunedì','Martedì','Mercoledì','Giovedì','Venerdì','Sabato'][dow] || '';
    }
  }

  function weekdayShort(dow) {
    var d = new Date(2024, 0, 7);
    d.setDate(d.getDate() + (Number(dow) || 0));
    try {
      return new Intl.DateTimeFormat(localeTag(), { weekday: 'short' }).format(d);
    } catch (e) {
      return ['Dom','Lun','Mar','Mer','Gio','Ven','Sab'][dow] || '';
    }
  }

  function convert(eur) {
    var n = Number(eur) || 0;
    return currency === 'USD' ? n * FX.USD : n;
  }

  function number(n) {
    try {
      return new Intl.NumberFormat(localeTag(), { maximumFractionDigits: 0 }).format(Math.round(Number(n) || 0));
    } catch (e) {
      return String(Math.round(Number(n) || 0));
    }
  }

  function money(eur) {
    return SYMBOL[currency] + number(convert(eur));
  }

  function currencyFor(c) {
    return EUROPE_SET[String(c || '').toUpperCase()] ? 'EUR' : 'USD';
  }

  function detectLang() {
    var n = String(navigator.language || 'it').slice(0, 2).toLowerCase();
    return LANGS.indexOf(n) >= 0 ? n : 'it';
  }

  function detectCountry() {
    var nav = String(navigator.language || '');
    var m = nav.match(/[-_]([A-Za-z]{2})$/);
    if (m) return m[1].toUpperCase();
    var fallback = { it: 'IT', en: 'US', fr: 'FR', es: 'ES', pt: 'PT', de: 'DE', ar: 'AE' };
    return fallback[lang] || 'IT';
  }

  function countryName(code) {
    try {
      if (window.Intl && Intl.DisplayNames) {
        var dn = new Intl.DisplayNames([localeTag()], { type: 'region' });
        return dn.of(code) || code;
      }
    } catch (e) {}
    return code;
  }

  function setHtmlLocale() {
    document.documentElement.lang = lang;
    document.documentElement.dir = RTL[lang] ? 'rtl' : 'ltr';
    document.documentElement.classList.toggle('rtl', !!RTL[lang]);
  }

  function emit() {
    document.dispatchEvent(new CustomEvent('olloos:locale', {
      detail: { lang: lang, country: country, currency: currency }
    }));
  }

  function setLang(l) {
    if (LANGS.indexOf(l) < 0) l = 'it';
    lang = l;
    try { localStorage.setItem(STORE_LANG, l); } catch (e) {}
    setHtmlLocale();
    apply(document.body);
    emit();
  }

  function setCountry(c) {
    c = String(c || '').toUpperCase();
    if (!/^[A-Z]{2}$/.test(c)) c = 'IT';
    country = c;
    currency = currencyFor(c);
    try { localStorage.setItem(STORE_COUNTRY, c); } catch (e) {}
    emit();
  }

  function init() {
    var savedLang = null, savedCountry = null;
    try {
      savedLang = localStorage.getItem(STORE_LANG);
      savedCountry = localStorage.getItem(STORE_COUNTRY);
    } catch (e) {}
    lang = savedLang && LANGS.indexOf(savedLang) >= 0 ? savedLang : detectLang();
    country = savedCountry && /^[A-Za-z]{2}$/.test(savedCountry) ? savedCountry.toUpperCase() : detectCountry();
    currency = currencyFor(country);
    setHtmlLocale();
    apply(document.body);
    observe();
  }

  var I18N = window.I18N = {
    t: t,
    apply: apply,
    normalize: normalize,
    setLang: setLang,
    setCountry: setCountry,
    getLang: function () { return lang; },
    getCountry: function () { return country; },
    getCurrency: function () { return currency; },
    symbol: function () { return SYMBOL[currency]; },
    rate: function () { return FX[currency]; },
    convert: convert,
    number: number,
    money: money,
    date: date,
    weekdayFull: weekdayFull,
    weekdayShort: weekdayShort,
    countryName: countryName,
    currencyFor: currencyFor,
    isRtl: function () { return !!RTL[lang]; },
    langs: function () { return LANGS.slice(); },
    langName: function (l) { return LANG_NAMES[l] || l; },
    langNames: function () { return LANG_NAMES; },
    countries: function () { return { europe: EUROPE.slice(), world: WORLD.slice() }; },
    isEurope: function (c) { return !!EUROPE_SET[String(c || '').toUpperCase()]; }
  };

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
})();
