# OLLOOS — piattaforma operativa

OLLOOS è una PWA statica (Landing + Control Room Salone + Portale Cliente) con:

- **Demo cliente** e **Demo salone** separate, senza registrazione;
- **Accesso/registrazione reale** con **email + password** su Supabase Auth;
- profilo unico con ruolo `client` o `salon`;
- sincronizzazione dello stato applicativo reale su Supabase;
- interfaccia localizzata in IT, EN, FR, ES, PT, DE, AR (RTL);
- prezzi base in EUR con conversione visuale fissa `1 EUR = 1.08 USD`.

Nessuna service role key viene mai usata nel browser: il client usa solo `SUPABASE_URL` e `SUPABASE_ANON_KEY` con RLS.

---

## Struttura

| File | Ruolo |
| --- | --- |
| `index.html` | Applicazione, router, demo e flussi auth |
| `i18n/*.js` | Cataloghi di traduzione e motore i18n |
| `config.js` | Config generata da `build.js` (non versionare) |
| `config.example.js` | Esempio di configurazione locale |
| `supabase-client.js` | Bridge Supabase via REST/Auth (`fetch`, senza SDK) |
| `supabase/schema.sql` | Tabelle, trigger, RLS e RPC |
| `build.js` | Genera `config.js` dalle env vars |
| `vercel.json` | Build statica, rewrite `/s/:code`, header di sicurezza |
| `.env.example` | Nomi delle variabili d’ambiente |

---

## 1. Preparare il repository GitHub

1. Crea un repository GitHub vuoto, ad esempio `olloos`.
2. Carica tutti i file di questa cartella nella root del repository.
3. Non committare `config.js`, `.env.local` o `node_modules` (già in `.gitignore`).

---

## 2. Configurare Supabase

1. Crea un progetto Supabase.
2. Vai su **SQL Editor** ed esegui l’intero contenuto di `supabase/schema.sql`.
   Lo script crea:
   - `profiles` con ruolo `client`/`salon`, trigger automatico su `auth.users`;
   - `user_states` per il salvataggio remoto dello stato reale;
   - tabelle di dominio (saloni, clienti, appuntamenti, chat, notifiche…);
   - policy RLS “solo il proprietario”;
   - funzioni RPC per prenotazioni e coda live.
3. Vai su **Project Settings → API** e copia:
   - **Project URL** → `SUPABASE_URL`
   - **anon public** key → `SUPABASE_ANON_KEY`
4. In **Authentication → Providers → Email** verifica che Email sia abilitato.

### Conferma email

Per una demo immediata puoi disattivare **Confirm email** in **Authentication → Providers → Email**.

Se la conferma resta attiva, dopo la registrazione Supabase non restituisce una sessione: l’app mostra un messaggio che invita a confermare la mail e poi ad accedere con email + password.

---

## 3. Sviluppo locale

```bash
copy .env.example .env.local
npm run build
npm run check
```

Incolla i tuoi valori reali in `.env.local`, poi esegui `npm run build`: verrà generato `config.js`.

Servi la cartella con un qualsiasi static server (es. `npx serve .` o l’anteprima `ANTEPRIMA.html`). Se le variabili mancano, la demo locale continua a funzionare ma gli accessi reali restano disabilitati con un messaggio esplicito.

---

## 4. Deploy su Vercel

1. Su **Vercel** fai **Add New → Project** e importa il repository GitHub.
2. In **Settings → Environment Variables** aggiungi:
   - `SUPABASE_URL` = Project URL di Supabase
   - `SUPABASE_ANON_KEY` = anon public key
3. Fai **Deploy**. Vercel eseguirà `npm run build`, generando `config.js`.
4. Il rewrite `/s/:code` in `vercel.json` serve ai link privati QR.

---

## 5. Come funzionano demo e accessi reali

### Demo

- **Demo cliente** apre subito Chiara Rossi con il dataset dimostrativo.
- **Demo salone** apre subito Atelier Brera Milano.
- Nessuna registrazione: le demo aprono direttamente il portale scelto, senza OTP o SMS.
- Stato demo: `localStorage.olloos_demo_v5`.
- “Ripristina dati demo” tocca solo questo dataset.

### Reale

- **Registrati cliente** e **Registrati salone** usano email + password.
- Il ruolo viene salvato in `profiles.role` e non è modificabile dal browser.
- Dopo il login l’app carica il profilo e lo stato remoto da `user_states`.
- Ogni modifica dello stato reale viene sincronizzata in `user_states` con un debounce.
- Stato reale locale: `localStorage.olloos_real_v1`; sessione Supabase: `olloos_supabase_session_v1`.
- Badge nella appbar: **DEMO** oppure **REALE**.

Supabase gestisce una sessione per browser: uscendo da un account reale vengono chiusi tutti gli accessi reali salvati e l’app torna alla demo. Per usare cliente e salone con account diversi, accedi con uno alla volta.

---

## 6. Verifica post-deploy

1. Apri la landing:devono essere presenti “Demo cliente”, “Demo salone”, “Accedi”, “Registrati cliente”, “Registrati salone”.
2. Prova le due demo: devono aprirsi senza modali e mostrare il badge **DEMO**.
3. Registra un cliente reale con email + password: il salone demo deve restare Atelier Brera Milano.
4. Registra un salone reale con un’altra email: il badge diventa **REALE** e il profilo riporta la ragione sociale inserita.
5. Ricarica la pagina: la sessione reale e i dati sincronizzati devono essere ripristinati.
6. Esci: la sessione Supabase viene revocata e torna la demo.

---

## Note di sicurezza

- Usa sempre la chiave **anon public**, mai `service_role`.
- Le policy RLS limitano ogni tabella all’utente autenticato proprietario.
- Il bridge Supabase non invia password a server terzi: parla direttamente con il tuo progetto.
- Per SMS reali o magic link serve un provider aggiuntivo; questa versione usa solo email + password.
