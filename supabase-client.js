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
    return {
      access_token: s.access_token,
      refresh_token: s.refresh_token || '',
      token_type: s.token_type || 'bearer',
      expires_in: seconds,
      expires_at: Date.now() + seconds * 1000,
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
    if (!current || !current.refresh_token) return Promise.resolve(null);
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
      return writeSession(next);
    }).catch(function (err) {
      writeSession(null);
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
    if (soon && s.refresh_token) return refreshSession();
    return Promise.resolve(s);
  }

  function authRequest(path, body) {
    return ensureSession().then(function () {
      return request(path, {
        method: 'POST',
        auth: false,
        headers: { 'Content-Type': 'application/json' },
        body: body
      });
    });
  }

  function signUp(payload) {
    payload = payload || {};
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    if (!payload.email || !payload.password) return Promise.reject(new Error('Email e password sono obbligatorie.'));

    return request('/auth/v1/signup', {
      method: 'POST',
      auth: false,
      headers: { 'Content-Type': 'application/json' },
      body: {
        email: payload.email,
        password: payload.password,
        data: payload.metadata || {}
      }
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
    return ensureSession().then(function () {
      return authRequest('/auth/v1/user', {});
    });
  }

  function getProfile() {
    return ensureSession().then(function () {
      var id = userId();
      if (!id) return null;
      return request('/rest/v1/profiles?id=eq.' + encodeURIComponent(id) + '&select=*', { method: 'GET' })
        .then(function (rows) { return rows && rows[0] ? rows[0] : null; });
    });
  }

  function upsertProfile(patch) {
    return ensureSession().then(function () {
      var id = userId();
      if (!id) throw new Error('Sessione non valida.');
      var body = Object.assign({}, patch || {}, {
        id: id,
        updated_at: new Date().toISOString()
      });
      return request('/rest/v1/profiles', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Prefer': 'resolution=merge-duplicates,return=representation' },
        body: body
      }).then(function (rows) { return rows && rows[0] ? rows[0] : body; });
    });
  }

  function loadState() {
    return ensureSession().then(function () {
      var id = userId();
      if (!id) return null;
      return request('/rest/v1/user_states?user_id=eq.' + encodeURIComponent(id) + '&select=state', { method: 'GET' })
        .then(function (rows) { return rows && rows[0] && rows[0].state ? rows[0].state : null; });
    });
  }

  function saveState(state) {
    return ensureSession().then(function () {
      var id = userId();
      if (!id) throw new Error('Sessione non valida.');
      return request('/rest/v1/user_states', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Prefer': 'resolution=merge-duplicates,return=minimal' },
        body: {
          user_id: id,
          state: state,
          updated_at: new Date().toISOString()
        }
      });
    });
  }

  function saveSalonState(state) {
    return ensureSession().then(function () {
      return request('/rest/v1/rpc/save_salon_state', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: { p_state: state }
      });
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
    return ensureSession().then(function () {
      return request('/rest/v1/rpc/get_salon_by_code', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: { p_code: clean }
      });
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

  function pushAppointment(code, appointment, client) {
    var clean = String(code == null ? '' : code).trim();
    if (!clean) return Promise.reject(new Error('Codice salone mancante.'));
    if (!appointment || !appointment.id) return Promise.reject(new Error('Appuntamento non valido.'));
    return ensureSession().then(function () {
      return request('/rest/v1/rpc/push_appointment_to_salon', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: { p_salon_code: clean, p_appointment: appointment, p_client: client || null }
      });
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
    return ensureSession().then(function () {
      return request('/rest/v1/rpc/cancel_appointment_for_salon', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: { p_salon_code: clean, p_appointment_id: id }
      });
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
    return ensureSession().then(function () {
      return request('/rest/v1/rpc/sync_appointment_status', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: { p_salon_code: clean, p_appointment_id: id, p_status: st }
      });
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

  /* Supabase ritorna al sito con #access_token=...&type=recovery (implicit flow)
     oppure con ?code=... (PKCE). Qui leggiamo entrambi i casi. */
  function consumeRecoveryParams() {
    var hash = String(window.location.hash || '').replace(/^#/, '');
    var qs = String(window.location.search || '').replace(/^\?/, '');
    var fromHash = new URLSearchParams(hash);
    var fromQuery = new URLSearchParams(qs);
    var get = function (k) { return fromHash.get(k) || fromQuery.get(k) || ''; };
    var type = (get('type') || '').toLowerCase();
    var token = get('access_token');
    var code = get('code');
    if (type !== 'recovery' || (!token && !code)) return false;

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

  function updatePassword(password) {
    var pwd = String(password == null ? '' : password);
    if (!configured()) return Promise.reject(new Error('Supabase non configurato.'));
    if (pwd.length < 6) return Promise.reject(new Error('La password deve avere almeno 6 caratteri.'));
    return ensureSession().then(function () {
      if (!readSession()) throw new Error('Link di recupero non valido o scaduto.');
      return request('/auth/v1/user', {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: { password: pwd }
      });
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
    user: user,
    getProfile: getProfile,
    upsertProfile: upsertProfile,
    loadState: loadState,
    saveState: saveState,
    getSalonByCode: getSalonByCode,
    saveSalonState: saveSalonState,
    pushAppointment: pushAppointment,
    cancelAppointment: cancelAppointment,
    syncAppointmentStatus: syncAppointmentStatus,
    resetPassword: resetPassword,
    consumeRecoveryParams: consumeRecoveryParams,
    updatePassword: updatePassword,
    clearSession: clearSession,
    refreshSession: refreshSession
  };
})();
