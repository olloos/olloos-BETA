/* ==========================================================================
 * OLLOOS · Supabase bridge (no SDK, fetch-based)
 * Caricare dopo config.js e prima dello script inline di index.html.
 * Usa solo SUPABASE_URL e SUPABASE_ANON_KEY: nessuna service role nel client.
 * ========================================================================== */
(function () {
  'use strict';

  var SESSION_KEY = 'olloos_supabase_session_v1';
  var refreshing = null;

  function cfg() {
    return window.OLLOOS_CONFIG || {};
  }

  function cleanUrl() {
    return String(cfg().SUPABASE_URL || '').replace(/\/+$/, '');
  }

  function anonKey() {
    return String(cfg().SUPABASE_ANON_KEY || '');
  }

  function configured() {
    return !!(cleanUrl() && anonKey() && !/YOUR-PROJECT|YOUR-SUPABASE/i.test(anonKey()));
  }

  function readSession() {
    try {
      var raw = localStorage.getItem(SESSION_KEY);
      if (!raw) return null;
      var s = JSON.parse(raw);
      if (!s || !s.access_token) return null;
      return s;
    } catch (e) {
      return null;
    }
  }

  function writeSession(s) {
    try {
      if (s) localStorage.setItem(SESSION_KEY, JSON.stringify(s));
      else localStorage.removeItem(SESSION_KEY);
    } catch (e) {}
    return s || null;
  }

  function normalizeSession(data) {
    var s = (data && data.session) ? data.session : data;
    if (!s || !s.access_token) return null;
    var seconds = Number(s.expires_in || 3600);
    var expiresAt = Number(s.expires_at || 0);
    if (expiresAt > 0 && expiresAt < 10000000000) expiresAt *= 1000;
    return {
      access_token: s.access_token,
      refresh_token: s.refresh_token || '',
      token_type: s.token_type || 'bearer',
      expires_in: seconds,
      expires_at: expiresAt > 0 ? expiresAt : Date.now() + seconds * 1000,
      user: (data && data.user) || s.user || null
    };
  }

  function session() {
    return readSession();
  }

  function userId(s) {
    s = s || readSession();
    if (s && s.user && s.user.id) return s.user.id;
    return null;
  }

  function headers(auth, extra) {
    var h = {
      'apikey': anonKey(),
      'Accept': 'application/json'
    };
    if (auth && readSession()) {
      h['Authorization'] = 'Bearer ' + readSession().access_token;
    }
    if (extra) {
      Object.keys(extra).forEach(function (k) { h[k] = extra[k]; });
    }
    return h;
  }

  function parseBody(res) {
    return res.text().then(function (text) {
      if (!text) return null;
      try { return JSON.parse(text); } catch (e) { return { raw: text }; }
    });
  }

  function makeError(res, body) {
    var msg = (body && (body.msg || body.message || body.error_description || body.error)) || ('Richiesta non riuscita (' + res.status + ')');
    var err = new Error(typeof msg === 'string' ? msg : JSON.stringify(msg));
    err.status = res.status;
    err.body = body;
    return err;
  }

  function request(path, options) {
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    options = options || {};
    var init = {
      method: options.method || 'GET',
      headers: headers(options.auth !== false, options.headers),
      credentials: 'omit'
    };
    if (options.body !== undefined) {
      init.body = typeof options.body === 'string' ? options.body : JSON.stringify(options.body);
    }
    return fetch(cleanUrl() + path, init).then(function (res) {
      return parseBody(res).then(function (body) {
        if (!res.ok) throw makeError(res, body);
        return body;
      });
    });
  }

  function refreshSession() {
    var current = readSession();
    if (!current || !current.refresh_token) return Promise.resolve(current);
    if (refreshing) return refreshing;

    refreshing = request('/auth/v1/token?grant_type=refresh_token', {
      method: 'POST',
      auth: false,
      headers: { 'Content-Type': 'application/json' },
      body: { refresh_token: current.refresh_token }
    }).then(function (data) {
      var next = normalizeSession(data);
      if (!next) throw new Error('Impossibile rinnovare la sessione.');
      if (!next.refresh_token) next.refresh_token = current.refresh_token;
      if (!next.user) next.user = current.user || null;
      return writeSession(next);
    }).catch(function (err) {
      /* Un'altra scheda puo' aver gia' rinnovato la sessione. */
      var latest = readSession();
      if (latest && latest.access_token && latest.access_token !== current.access_token
          && (!latest.expires_at || latest.expires_at > Date.now() + 30000)) {
        return latest;
      }
      /* Non cancellare l'accesso per un errore di rete o un timeout:
         il token precedente puo' essere ancora valido o rinnovabile. */
      if (err && (err.status === 400 || err.status === 401)) writeSession(null);
      throw err;
    }).then(function (value) {
      refreshing = null;
      return value;
    }, function (err) {
      refreshing = null;
      throw err;
    });
    return refreshing;
  }

  function ensureSession() {
    var s = readSession();
    if (!s) return Promise.resolve(null);
    var soon = s.expires_at ? s.expires_at - Date.now() < 60000 : true;
    if (soon && s.refresh_token) {
      return refreshSession().catch(function (err) {
        /* Se il rinnovo fallisce per rete/5xx, prova comunque a usare
           la sessione corrente invece di buttare fuori l'utente. */
        if (err && (err.status === 400 || err.status === 401)) throw err;
        return readSession() || s;
      });
    }
    return Promise.resolve(s);
  }

  function authError() {
    var err = new Error('Sessione scaduta. Accedi di nuovo.');
    err.status = 401;
    err.code = 'auth_required';
    return err;
  }

  function authedRequest(path, options, retried) {
    return ensureSession().then(function (s) {
      if (!s || !s.access_token) throw authError();
      return request(path, options).catch(function (err) {
        if (retried || !err || err.status !== 401) throw err;
        var latest = readSession();
        if (!latest || !latest.refresh_token) throw authError();
        return refreshSession().then(function (next) {
          if (!next || !next.access_token) throw authError();
          return authedRequest(path, options, true);
        });
      });
    });
  }

  function signUp(payload) {
    payload = payload || {};
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    if (!payload.email || !payload.password) return Promise.reject(new Error('Email e password sono obbligatorie.'));

    var body = {
      email: payload.email,
      password: payload.password,
      data: payload.metadata || {}
    };
    /* Torna al sito dopo la conferma email (stessa origine dell'app). */
    try {
      if (window.location && /^https?:$/.test(window.location.protocol)) {
        body.redirect_to = window.location.origin + '/';
      }
    } catch (e) {}

    return request('/auth/v1/signup', {
      method: 'POST',
      auth: false,
      headers: { 'Content-Type': 'application/json' },
      body: body
    }).then(function (data) {
      var s = normalizeSession(data);
      if (s) writeSession(s);
      return {
        session: s,
        user: (data && data.user) || (s && s.user) || null,
        needsConfirmation: !s
      };
    });
  }

  function signIn(email, password) {
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    return request('/auth/v1/token?grant_type=password', {
      method: 'POST',
      auth: false,
      headers: { 'Content-Type': 'application/json' },
      body: { email: email, password: password }
    }).then(function (data) {
      var s = normalizeSession(data);
      if (!s) throw new Error('Accesso non riuscito.');
      return writeSession(s);
    });
  }

  /* ==========================================================================
   * VERIFICA TELEFONO (OTP SMS) con Supabase Auth
   * Richiede il provider Phone attivo nel progetto Supabase (Twilio/Vonage…).
   * Il numero viene inviato in formato E.164, es. +393331234567.
   * ========================================================================== */

  var phoneSettings = null;

  function phoneAuthEnabled() {
    if (phoneSettings !== null) return Promise.resolve(phoneSettings);
    if (!configured()) return Promise.resolve(false);
    return request('/auth/v1/settings', { auth: false }).then(function (data) {
      phoneSettings = !!(data && data.external && data.external.phone === true);
      return phoneSettings;
    }).catch(function () {
      phoneSettings = false;
      return false;
    });
  }

  function phoneError(err, fallbackCode) {
    var body = (err && err.body) || {};
    var raw = String((body && (body.error_code || body.code)) || (err && err.code) || '');
    var msg = String((body && (body.msg || body.message)) || (err && err.message) || '');
    var code = raw || fallbackCode || 'phone_error';
    if (/provider.*(disabled|not enabled)|phone.*(disabled|not enabled)/i.test(msg)) {
      code = 'phone_provider_disabled';
    } else if (/expired|invalid.*token|token.*invalid|otp/i.test(msg) && /expired|invalid/i.test(msg)) {
      code = 'otp_invalid';
    } else if (/rate|too many|security/i.test(msg)) {
      code = 'otp_rate_limited';
    }
    var out = new Error(msg || 'Verifica del numero non riuscita.');
    out.code = code;
    out.status = err && err.status;
    out.body = body;
    return out;
  }

  /* Invia (o invia di nuovo) il codice SMS al numero indicato. */
  function requestPhoneOtp(phone) {
    var p = String(phone == null ? '' : phone).trim();
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    if (!p) return Promise.reject(new Error('Numero di telefono mancante.'));
    return authedRequest('/auth/v1/user', {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: { phone: p }
    }).then(function (data) {
      /* Aggiorna l'utente nella sessione salvata, se presente. */
      var s = readSession();
      var u = (data && data.user) || data;
      if (s && u && u.id) {
        s.user = u;
        writeSession(s);
      }
      return data;
    }).catch(function (err) {
      throw phoneError(err, 'phone_send_failed');
    });
  }

  /* Conferma il codice SMS ricevuto sul nuovo numero. */
  function verifyPhoneOtp(phone, token) {
    var p = String(phone == null ? '' : phone).trim();
    var t = String(token == null ? '' : token).replace(/\D/g, '');
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    if (!p || !t) return Promise.reject(new Error('Numero o codice mancante.'));
    return request('/auth/v1/verify', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { type: 'phone_change', phone: p, token: t }
    }).then(function (data) {
      var s = normalizeSession(data);
      if (s) {
        var prev = readSession();
        if (!s.refresh_token && prev) s.refresh_token = prev.refresh_token;
        if (!s.user && prev) s.user = prev.user;
        writeSession(s);
      }
      return (data && data.user) || (s && s.user) || data;
    }).catch(function (err) {
      throw phoneError(err, 'otp_invalid');
    });
  }

  function signOut() {
    var s = readSession();
    writeSession(null);
    if (!s || !configured()) return Promise.resolve(true);
    return request('/auth/v1/logout', {
      method: 'POST',
      auth: false,
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer ' + s.access_token
      },
      body: {}
    }).catch(function () { return null; }).then(function () { return true; });
  }

  function user() {
    return authedRequest('/auth/v1/user', {}).then(function (data) {
      var u = (data && data.user) ? data.user : data;
      var s = readSession();
      /* Recupera anche sessioni salvate senza profilo utente (es. link
         di recupero o versioni precedenti): userId() deve restare valido. */
      if (s && u && u.id && (!s.user || s.user.id !== u.id)) {
        s.user = u;
        writeSession(s);
      }
      return data;
    });
  }

  function getProfile() {
    var id = userId();
    if (!id) return Promise.resolve(null);
    return authedRequest('/rest/v1/profiles?id=eq.' + encodeURIComponent(id) + '&select=*', { method: 'GET' })
      .then(function (rows) { return rows && rows[0] ? rows[0] : null; });
  }

  function upsertProfile(patch) {
    var id = userId();
    if (!id) return Promise.reject(new Error('Sessione non valida.'));
    var body = Object.assign({}, patch || {}, {
      id: id,
      updated_at: new Date().toISOString()
    });
    return authedRequest('/rest/v1/profiles', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'Prefer': 'resolution=merge-duplicates,return=representation' },
      body: body
    }).then(function (rows) { return rows && rows[0] ? rows[0] : body; });
  }

  function loadState() {
    var id = userId();
    if (!id) return Promise.resolve(null);
    return authedRequest('/rest/v1/user_states?user_id=eq.' + encodeURIComponent(id) + '&select=state', { method: 'GET' })
      .then(function (rows) { return rows && rows[0] && rows[0].state ? rows[0].state : null; });
  }

  function saveState(state) {
    var id = userId();
    if (!id) return Promise.reject(new Error('Sessione non valida.'));
    return authedRequest('/rest/v1/user_states', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'Prefer': 'resolution=merge-duplicates,return=minimal' },
      body: {
        user_id: id,
        state: state,
        updated_at: new Date().toISOString()
      }
    });
  }

  function saveSalonState(state) {
    return authedRequest('/rest/v1/rpc/save_salon_state', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { p_state: state }
    }).then(function (data) {
      var result = Array.isArray(data) ? data[0] : data;
      if (!result || result.error) {
        var err = new Error('Salvataggio stato salone non riuscito.');
        err.code = (result && result.error) || 'unknown';
        throw err;
      }
      return result;
    });
  }

  function getSalonByCode(code) {
    var clean = String(code == null ? '' : code).trim();
    if (!clean) return Promise.reject(new Error('Codice salone mancante.'));
    return authedRequest('/rest/v1/rpc/get_salon_by_code', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { p_code: clean }
    }).then(function (data) {
      var result = Array.isArray(data) ? data[0] : data;
      if (!result || result.error) {
        var notFound = result && result.error === 'not_found';
        var err = new Error(notFound
          ? 'Nessun salone trovato con questo codice.'
          : 'Impossibile leggere la scheda del salone.');
        err.code = (result && result.error) || 'unknown';
        throw err;
      }
      if (!result.name) {
        var e = new Error('Il salone non ha ancora compilato il profilo.');
        e.code = 'incomplete';
        throw e;
      }
      return result;
    });
  }

  function getSalonAvailability(code) {
    var clean = String(code == null ? '' : code).trim();
    if (!clean) return Promise.reject(new Error('Codice salone mancante.'));
    return authedRequest('/rest/v1/rpc/get_salon_availability', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { p_code: clean }
    }).then(function (data) {
      var result = Array.isArray(data) ? data[0] : data;
      if (!result || result.error) {
        var err = new Error('Impossibile leggere la disponibilità del salone.');
        err.code = (result && result.error) || 'unknown';
        throw err;
      }
      return result;
    });
  }

  function pushAppointment(code, appointment, client) {
    var clean = String(code == null ? '' : code).trim();
    if (!clean) return Promise.reject(new Error('Codice salone mancante.'));
    if (!appointment || !appointment.id) return Promise.reject(new Error('Appuntamento non valido.'));
    return authedRequest('/rest/v1/rpc/push_appointment_to_salon', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { p_salon_code: clean, p_appointment: appointment, p_client: client || null }
    }).then(function (data) {
      var result = Array.isArray(data) ? data[0] : data;
      if (!result || result.error) {
        var err = new Error('Impossibile inviare la prenotazione al salone.');
        err.code = (result && result.error) || 'unknown';
        throw err;
      }
      return result;
    });
  }

  function cancelAppointment(code, appointmentId) {
    var clean = String(code == null ? '' : code).trim();
    var id = String(appointmentId == null ? '' : appointmentId).trim();
    if (!clean || !id) return Promise.reject(new Error('Dati prenotazione mancanti.'));
    return authedRequest('/rest/v1/rpc/cancel_appointment_for_salon', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { p_salon_code: clean, p_appointment_id: id }
    }).then(function (data) {
      var result = Array.isArray(data) ? data[0] : data;
      if (!result || result.error) {
        var err = new Error('Impossibile aggiornare la prenotazione del salone.');
        err.code = (result && result.error) || 'unknown';
        throw err;
      }
      return result;
    });
  }

  function syncAppointmentStatus(code, appointmentId, status) {
    var clean = String(code == null ? '' : code).trim();
    var id = String(appointmentId == null ? '' : appointmentId).trim();
    var st = String(status == null ? '' : status).trim().toLowerCase();
    if (!clean || !id || !st) return Promise.reject(new Error('Dati appuntamento mancanti.'));
    return authedRequest('/rest/v1/rpc/sync_appointment_status', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { p_salon_code: clean, p_appointment_id: id, p_status: st }
    }).then(function (data) {
      var result = Array.isArray(data) ? data[0] : data;
      if (!result || result.error) {
        var err = new Error('Aggiornamento stato non riuscito.');
        err.code = (result && result.error) || 'unknown';
        throw err;
      }
      return result;
    });
  }

  /* Chiamata RPC generica con gestione dell'errore restituito in JSON. */
  function rpc(name, body, failMsg) {
    return authedRequest('/rest/v1/rpc/' + name, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: body || {}
    }).then(function (data) {
      var result = Array.isArray(data) ? data[0] : data;
      if (!result || result.error) {
        var err = new Error(failMsg || 'Operazione non riuscita.');
        err.code = (result && result.error) || 'unknown';
        throw err;
      }
      return result;
    });
  }

  /* Salva lo stato del cliente unendo i messaggi/notifiche arrivati dal salone. */
  function saveClientState(state) {
    return rpc('save_client_state', { p_state: state }, 'Salvataggio stato cliente non riuscito.');
  }

  /* Propaga nome/telefono/foto del cliente nello stato del salone collegato. */
  function syncClientProfile(code, profile) {
    var clean = String(code == null ? '' : code).trim();
    if (!clean) return Promise.reject(new Error('Codice salone mancante.'));
    return rpc('sync_client_profile_to_salon', {
      p_salon_code: clean,
      p_profile: profile || {}
    }, 'Aggiornamento profilo al salone non riuscito.');
  }

  /* Chat: il cliente invia un messaggio al salone. */
  function pushChatMessage(code, message) {
    var clean = String(code == null ? '' : code).trim();
    if (!clean || !message || !message.id) return Promise.reject(new Error('Messaggio non valido.'));
    return rpc('push_chat_message', {
      p_salon_code: clean,
      p_message: message
    }, 'Invio messaggio al salone non riuscito.');
  }

  /* Chat: il salone risponde al cliente. */
  function pushChatReply(code, clientId, message) {
    var clean = String(code == null ? '' : code).trim();
    var cid = String(clientId == null ? '' : clientId).trim();
    if (!clean || !cid || !message || !message.id) return Promise.reject(new Error('Messaggio non valido.'));
    return rpc('push_chat_reply', {
      p_salon_code: clean,
      p_client_id: cid,
      p_message: message
    }, 'Invio risposta al cliente non riuscito.');
  }

  /* Chat: sincronizza le conferme di lettura (client/salon). */
  function syncChatRead(code, clientId, side) {
    var clean = String(code == null ? '' : code).trim();
    if (!clean) return Promise.reject(new Error('Codice salone mancante.'));
    return rpc('sync_chat_read', {
      p_salon_code: clean,
      p_client_id: String(clientId || ''),
      p_side: String(side || 'client')
    }, 'Conferma lettura non riuscita.');
  }

  /* AI Agent: inoltra una domanda all'edge function "ai".
     Il contesto lo costruisce il server leggendo solo lo stato dell'utente. */
  function askAi(message, history) {
    var text = String(message == null ? '' : message).trim().slice(0, 500);
    if (!text) return Promise.reject(new Error('Domanda vuota.'));
    if (!configured() || !readSession()) return Promise.reject(new Error('Sessione non valida.'));
    var lang = 'it';
    try { if (window.I18N && typeof I18N.getLang === 'function') lang = I18N.getLang(); } catch (e) {}
    var turns = [];
    if (Array.isArray(history)) {
      turns = history.slice(-10).map(function (h) {
        return {
          role: (h && (h.role === 'assistant' || h.role === 'model')) ? 'assistant' : 'user',
          text: String((h && h.text) || '').slice(0, 500)
        };
      }).filter(function (h) { return h.text; });
    }
    return authedRequest('/functions/v1/ai', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { message: text, lang: String(lang || 'it').slice(0, 8), history: turns }
    }).then(function (res) {
      if (!res || !res.reply) {
        var err = new Error('Risposta AI non disponibile.');
        err.code = (res && res.error) || 'empty';
        throw err;
      }
      return res;
    });
  }

  /* Web Push: salva/cancella l'iscrizione del dispositivo dell'utente. */
  function savePushSubscription(sub, userAgent) {
    var id = userId();
    if (!id) return Promise.reject(new Error('Sessione non valida.'));
    if (!sub || !sub.endpoint || !sub.keys || !sub.keys.p256dh || !sub.keys.auth) {
      return Promise.reject(new Error('Iscrizione push non valida.'));
    }
    return authedRequest('/rest/v1/push_subscriptions', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Prefer': 'resolution=merge-duplicates,return=minimal'
      },
      body: {
        user_id: id,
        endpoint: String(sub.endpoint),
        p256dh: String(sub.keys.p256dh),
        auth: String(sub.keys.auth),
        user_agent: String(userAgent || '').slice(0, 300),
        updated_at: new Date().toISOString()
      }
    });
  }

  function deletePushSubscription(endpoint) {
    var ep = String(endpoint == null ? '' : endpoint);
    if (!ep) return Promise.resolve(true);
    return authedRequest('/rest/v1/push_subscriptions?endpoint=eq.' + encodeURIComponent(ep), {
      method: 'DELETE'
    });
  }

  /* Avvisa l'altra parte (push/email) tramite edge function.
     Non blocca mai l'azione principale: se la funzione non è configurata
     l'app continua a funzionare con notifiche interne. */
  function sendNotify(payload) {
    if (!configured() || !readSession()) return Promise.resolve(false);
    var p = payload || {};
    var body = {
      title: String(p.title || 'OLLOOS').slice(0, 120),
      body: String(p.body || '').slice(0, 500)
    };
    if (p.to) body.to = String(p.to);
    if (p.salonCode) body.salon_code = String(p.salonCode);
    if (p.url) body.url = String(p.url).slice(0, 300);
    if (p.kind) body.kind = String(p.kind).slice(0, 40);
    return authedRequest('/functions/v1/notify', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: body
    }).then(function (res) {
      return !!(res && res.ok);
    }).catch(function (err) {
      console.warn('OLLOOS · invio push/email non disponibile', err && err.message);
      return false;
    });
  }

  /* Recupero password: link inviato via email, poi nuova password impostata
     direttamente nell'app quando il link viene riaperto. */
  function recoveryRedirect() {
    try {
      return String(window.location.origin || '') + String(window.location.pathname || '/');
    } catch (e) {
      return 'https://olloosbeta.vercel.app/';
    }
  }

  function resetPassword(email, redirectTo) {
    var mail = String(email == null ? '' : email).trim();
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    if (!mail) return Promise.reject(new Error('Inserisci la tua email.'));
    return request('/auth/v1/recover', {
      method: 'POST',
      auth: false,
      headers: { 'Content-Type': 'application/json' },
      body: { email: mail, redirect_to: String(redirectTo || recoveryRedirect()) }
    });
  }

  /* Supabase ritorna al sito con #access_token=...&type=<evento> (implicit flow)
     oppure con ?code=... (PKCE). Gestiamo conferma email, recupero password e
     magic link. Il tipo viene restituito per distinguere i flussi. */
  var lastAuthEvent = '';

  function consumeAuthParams() {
    var hash = String(window.location.hash || '').replace(/^#/, '');
    var qs = String(window.location.search || '').replace(/^\?/, '');
    var fromHash = new URLSearchParams(hash);
    var fromQuery = new URLSearchParams(qs);
    var get = function (k) { return fromHash.get(k) || fromQuery.get(k) || ''; };
    var type = (get('type') || '').toLowerCase();
    var token = get('access_token');
    var code = get('code');
    var allowed = { recovery: 1, signup: 1, email_change: 1, invite: 1, magiclink: 1 };
    if ((!allowed[type] && !(!type && code)) || (!token && !code)) {
      lastAuthEvent = '';
      return false;
    }

    lastAuthEvent = type || 'signup';
    var applied = false;
    if (token) {
      var s = normalizeSession({
        access_token: token,
        refresh_token: get('refresh_token'),
        token_type: get('token_type') || 'bearer',
        expires_in: Number(get('expires_in') || 3600),
        user: null
      });
      if (s) { writeSession(s); applied = true; }
    } else if (code) {
      /* PKCE: il codice viene scambiato lato client senza secret. */
      var verifier = null;
      try { verifier = localStorage.getItem('olloos_pkce_verifier'); } catch (e) {}
      applied = request('/auth/v1/token?grant_type=pkce', {
        method: 'POST',
        auth: false,
        headers: { 'Content-Type': 'application/json' },
        body: { auth_code: code, code_verifier: verifier || '' }
      }).then(function (data) {
        var next = normalizeSession(data);
        if (next) { writeSession(next); return true; }
        return false;
      }).catch(function () { return false; });
    }
    try {
      history.replaceState(null, '', String(window.location.pathname || '/'));
    } catch (e) {}
    return applied;
  }

  /* Compatibilità: il boot usa questa funzione per il recupero password.
     Per la conferma email restituisce false ma la sessione è già salvata,
     così il ripristino account parte subito dopo. */
  function consumeRecoveryParams() {
    var result = consumeAuthParams();
    var isRecovery = lastAuthEvent === 'recovery';
    if (result && typeof result.then === 'function') {
      return result.then(function (ok) { return !!ok && isRecovery; });
    }
    return !!result && isRecovery;
  }

  function authEventType() {
    return lastAuthEvent;
  }

  function updatePassword(password) {
    var pwd = String(password == null ? '' : password);
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    if (pwd.length < 6) return Promise.reject(new Error('La password deve avere almeno 6 caratteri.'));
    if (!readSession()) return Promise.reject(new Error('Link di recupero non valido o scaduto.'));
    return authedRequest('/auth/v1/user', {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: { password: pwd }
    });
  }

  function clearSession() {
    return writeSession(null);
  }

  window.OLLOOS_SUPABASE = {
    configured: configured,
    session: session,
    userId: userId,
    signUp: signUp,
    signIn: signIn,
    signOut: signOut,
    phoneAuthEnabled: phoneAuthEnabled,
    requestPhoneOtp: requestPhoneOtp,
    verifyPhoneOtp: verifyPhoneOtp,
    consumeAuthParams: consumeAuthParams,
    authEventType: authEventType,
    user: user,
    getProfile: getProfile,
    upsertProfile: upsertProfile,
    loadState: loadState,
    saveState: saveState,
    saveSalonState: saveSalonState,
    saveClientState: saveClientState,
    getSalonByCode: getSalonByCode,
    getSalonAvailability: getSalonAvailability,
    pushAppointment: pushAppointment,
    cancelAppointment: cancelAppointment,
    syncAppointmentStatus: syncAppointmentStatus,
    syncClientProfile: syncClientProfile,
    pushChatMessage: pushChatMessage,
    pushChatReply: pushChatReply,
    syncChatRead: syncChatRead,
    askAi: askAi,
    savePushSubscription: savePushSubscription,
    deletePushSubscription: deletePushSubscription,
    sendNotify: sendNotify,
    resetPassword: resetPassword,
    consumeRecoveryParams: consumeRecoveryParams,
    updatePassword: updatePassword,
    clearSession: clearSession,
    refreshSession: refreshSession
  };
})();
