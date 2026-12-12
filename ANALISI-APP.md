# OLLOOS — Analisi funzionale e tecnica

Data: 12/12/2026 · Commit analizzato: `6b34c8d` · Live: https://olloosbeta.vercel.app

> **Stato Fase 1 (12/12/2026):** implementate validazione server-side delle
> prenotazioni, override nella scheda pubblica, disponibilità per saloni
> normalizzati, PWA installabile (manifest + icone) e nota beta sui prezzi.
> Restano da applicare le istruzioni SQL di `supabase/phase1.sql` su Supabase.
>
> **Stato Fase 2 (12/12/2026):** implementata la verifica una tantum del
> cellulare cliente via OTP SMS Supabase, con badge **Cliente verificato**
> lato cliente e salone. `profiles.phone_verified` è derivato lato server da
> `auth.users.phone_confirmed_at`. Il gate si attiva solo con provider Phone
> abilitato (`external.phone = true`). Eseguire `supabase/phase2.sql` e
> configurare Twilio per inviare SMS reali.

---

## 1. Fotografia tecnica

| Voce | Valore |
| --- | --- |
| Architettura | SPA statica, un solo `index.html` (~436 KB), nessun framework/bundler |
| Viste | 3: Landing pubblica, Control Room Salone, Portale Cliente |
| Pannelli UI | 17 |
| Azioni UI | 125 |
| Lingue | IT, EN, FR, ES, PT, DE, AR (RTL) — 1134 chiavi, 0 mancanti |
| Backend | Supabase (Postgres + Auth + RLS) |
| Tabelle | 13 |
| Policy RLS | 37 |
| Funzioni SQL | 20 |
| Edge Function | 2: `ai` (Gemini), `notify` (Web Push + Resend opzionale) |
| Hosting | Vercel, deploy da GitHub `main` |
| Service Worker | Solo push, nessuna cache/offline |

---

## 2. Cosa c'è (funzionalità presenti)

### 2.1 Salone — Control Room

- **Agenda & Turni**: vista giornaliera, filtri per operatore, stati `pending/confirmed/inprogress/completed/archived/cancelled`, azioni avanti/elimina, chiusura giornata, export CSV/JSON, preset viste, ordinamenti, KPI.
- **Team**: operatori con ruolo, turno inizio/fine, attivo/disattivo, ferie, override per singolo giorno (mattina/pomeriggio/off).
- **Orari & Ferie**: fasce mattina/pomeriggio configurabili per ogni giorno della settimana, chiusure singole e annuali.
- **Clienti**: anagrafica, flag VIP, storico appuntamenti, chat diretta.
- **Servizi**: nome, durata, prezzo, colore.
- **Archivio**: appuntamenti archiviati, filtri, ripristino.
- **QR salone**: codice immutabile `OLLOOS-XXXXXX`, download PNG/SVG/poster, stampa, link `/s/CODICE`.
- **Profilo salone**: dati, foto, social, P.IVA, contatti, orari.
- **Chat clienti**: thread, risposte, read receipt, timestamp server, azioni bulk.
- **AI agent salone**: risponde su attività del profilo e funzionamento OLLOOS.
- **Notifiche push** al salone su nuove prenotazioni/messaggi.
- **Demo salone** separata e completa, senza registrazione.

### 2.2 Cliente — Portale

- **Scansione QR**: fotocamera, foto, codice manuale, deep link `/s/CODE` e varianti.
- **Scheda salone pubblica**: servizi, operatori, orari, chiusure, contatti (senza dati interni).
- **Prenotazione**: generazione slot, slot occupati nascosti, nota opzionale (max 500, visibile solo al salone), anti doppia prenotazione atomico.
- **I miei saloni**: saloni collegati, preferiti, rimozione.
- **I miei appuntamenti**: elenco, stati, dettagli, nota.
- **Timer banner** live sull'appuntamento in corso/ prossimo.
- **Notifiche** push.
- **Chat con il salone**.
- **Profilo cliente**: dati, foto, badge **Cliente verificato**, numero verificato bloccato in modifica.
- **AI agent cliente** gratuito.
- **Demo cliente** separata, senza registrazione né OTP.

### 2.3 Piattaforma / sicurezza

- Auth email+password Supabase, verifica email, recupero password, ruoli `client`/`salon` immutabili.
- Verifica una tantum del cellulare cliente via OTP SMS; `phone_verified` derivato lato server, badge condiviso cliente/salone.
- Isolamento account via RLS (37 policy): un cliente non vede dati di altri clienti.
- Sync stato su cloud, RPC atomiche per prenotazioni, chat, stato salone.
- Codice salone preservato ad ogni update (`save_salon_state`).
- AI con chiave Gemini solo lato server, JWT obbligatorio.
- Web Push via service worker; email transazionale opzionale via Resend.
- Pagine legali (Privacy, Termini, Cookie) e copy GDPR.
- Header di sicurezza (nosniff, X-Frame-Options, Referrer-Policy, Permissions-Policy).
- i18n completo con supporto RTL.

---

## 3. Cosa manca

### 3.1 Priorità P0 — bloccanti per vendita reale

| Gap | Stato | Impatto |
| --- | --- | --- |
| **Pagamenti / abbonamenti** | Assenti. Nessun checkout, piano attivo, fattura, disdetta. La pagina prezzi promette “30 giorni gratis” e disdetta dalla Control Room. | Non si può monetizzare né rispettare quanto promesso. |
| **Promemoria automatici** | Assenti. Nessun cron/scheduler: le notifiche partono solo su eventi. | No-show elevati, clienti dimenticano gli appuntamenti. |
| **Validazione prenotazione lato server** | Implementata in `phase1.sql`: `push_appointment_to_salon` verifica data passata, giorno chiuso, chiusure/ferie, turni e override operatore, orari salone, lead time e sovrapposizione. **Da applicare su Supabase.** | Finché lo script non è eseguito, le regole restano solo lato interfaccia. |
| **Ruoli staff / permessi** | Solo owner. Nessun account receptionist/operatore con permessi limitati. Nessun audit log. | Non utilizzabile da saloni con più persone. |
| **Gestione account** | Manca cancellazione account self-service (diritto all'oblio), export completo dati, cambio email/password in-app. | Rischio GDPR e supporto manuale. |
| **PWA installabile** | Implementata: `manifest.json`, icone 192/512/maskable/apple-touch, prompt install. | — |
| **Verifica cellulare cliente** | Implementata lato app (gate OTP Supabase, badge, numero bloccato). Richiede provider Phone/Twilio attivo e `supabase/phase2.sql`. | Con provider spento il gate resta disattivato: nessun blocco ma nessuna verifica reale. |
| **Realtime** | Polling ogni 4 secondi. | Chat/agenda non istantanee, carico API. |
| **Consegna reale push/email** | Mai verificata su dispositivi reali e dominio Resend non verificato. | Notifiche potenzialmente mute in produzione. |

### 3.2 Priorità P1 — importanti per competitività

- **Recensioni** post-appuntamento, moderazione, rating pubblico.
- **Lista d'attesa** e riempimento slot liberati.
- **No-show**: gestione, deposito/caparra, politica di cancellazione configurabile.
- **Calendario esterno**: feed ICS, download `.ics`, Google Calendar.
- **SMS / WhatsApp Business API** (oggi solo verifica OTP via SMS + push + email).
- **Analytics salone**: occupazione, no-show rate, fatturato, servizi top, retention. Oggi solo KPI base.
- **Backup / export periodico** e restore.
- **Email brandizzate** con dominio verificato.
- **Rate limiting / CAPTCHA** su auth e AI (protezione costi e abusi).
- **2FA** opzionale per saloni.

### 3.3 Priorità P2 — crescita

- Fedeltà a punti, coupon, gift card, pacchetti/abbonamenti cliente.
- Magazzino prodotti.
- Multi-sede.
- Pagamenti in cassa/POS, scontrini, fatturazione elettronica.
- Marketing automation (campagne, compleanni, win-back).
- Galleria lavori/video.

---

## 4. Rischi tecnici puntuali trovati nel codice

1. **`get_salon_by_code` — ramo normalizzato**: risolto in `phase1.sql` (override e social inclusi); da applicare su Supabase.
2. **`get_salon_availability`**: risolto in `phase1.sql` con fallback per saloni normalizzati; da applicare su Supabase.
3. **Prenotazione non validata sugli orari**: risolto in `phase1.sql` (validazione server-side completa); da applicare su Supabase.
4. **Doppia fonte di verità** stato JSON vs tabelle normalizzate: rischio divergenza tra Control Room, scheda pubblica e disponibilità.
5. **Timer solo client-side**: se l'app è chiusa non esiste promemoria.
6. **CORS `*`** sulle edge function: mitigato dal JWT, ma restringibile al dominio.
7. **Chiavi esposte**: chiave Gemini e management token Supabase da revocare/ruotare. L'anon key pubblica è normale, ma le RLS vanno riviste periodicamente.
8. **QR già stampati** con `https://olloos.app` sono morti (dominio senza DNS). Il codice salone resta valido, ma i QR vanno rigenerati.
9. **Verifica telefono**: con provider Phone spento il gate non si attiva (scelta voluta per non bloccare le iscrizioni), quindi la verifica non è ancora reale finché Twilio non è configurato e `phase2.sql` applicato.
10. **`index.html` monolitico** 436 KB: manutenzione e cache-busting difficili.
11. **Nessun test automatico nel repo** (test solo locali) e **nessun error tracking** (Sentry o simile).

---

## 5. Roadmap consigliata

**Fase 1 — robustezza (1–2 settimane)** — *implementata, SQL da applicare*
1. Validazione server-side completa della prenotazione (orari, chiusure, ferie, override, lead time).
2. Fix `get_salon_availability` e `get_salon_by_code` per il ramo normalizzato (override inclusi).
3. `manifest.json` + icone + apple-touch-icon + prompt install.
4. Allineare pagina prezzi: nota beta, accesso gratuito, nessuna carta.
5. Rotazione chiavi esposte e cancellazione account self-service.

**Fase 2 — monetizzazione e operations (2–4 settimane)**
1. Stripe Checkout + webhook + tabella abbonamenti + gating + fatture.
2. Promemoria automatici con cron (24h/2h) via email/push.
3. Ruoli staff e permessi.
4. Realtime su chat/agenda.
5. Resend con dominio verificato + template brandizzati.
6. Analytics base.

**Fase 3 — crescita (1–2 mesi)**
Recensioni, lista d'attesa, depositi/no-show, ICS/Google Calendar, fedeltà, multi-sede.

---

## 6. Verdetto

| Dimensione | Voto |
| --- | --- |
| Demo / pilot con saloni amici | 8/10 |
| Uso quotidiano da parte di un salone reale | 7/10 (manca validazione orari e promemoria) |
| Vendita self-service su larga scala | 5/10 (mancano billing, ruoli, promemoria, PWA) |
