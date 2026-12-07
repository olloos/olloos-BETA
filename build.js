const fs = require('fs');
const path = require('path');
const configFile = path.join(__dirname, 'config.js');

function loadEnvFile(file) {
  if (!fs.existsSync(file)) return;
  fs.readFileSync(file, 'utf8').split(/\r?\n/).forEach(function (line) {
    const clean = line.trim();
    if (!clean || clean.charAt(0) === '#') return;
    const match = clean.match(/^([A-Z0-9_]+)\s*=\s*(.*)$/i);
    if (!match) return;
    const key = match[1];
    if (process.env[key]) return;
    let value = match[2].trim();
    if ((value.charAt(0) === '"' && value.slice(-1) === '"') ||
        (value.charAt(0) === "'" && value.slice(-1) === "'")) {
      value = value.slice(1, -1);
    }
    process.env[key] = value;
  });
}

loadEnvFile(path.join(__dirname, '.env.local'));
loadEnvFile(path.join(__dirname, '.env'));

const url = (process.env.SUPABASE_URL || '').trim().replace(/\/+$/, '');
const anonKey = (process.env.SUPABASE_ANON_KEY || '').trim();
const hasEnv = Boolean(url && anonKey);
/* La chiave VAPID pubblica non è un segreto: può restare come default così
   il Web Push funziona anche se la variabile non è impostata su Vercel. */
const vapidPublic = (process.env.VAPID_PUBLIC_KEY
  || 'BFZhFIo24p2y_J3fUHH04TiUtTYDMzixOUxAROcNhSvZrtDYIxv_9odkMyTxPY-ewdOMmCUWWnPpy7tdWFEKHnM').trim();

if (!hasEnv && fs.existsSync(configFile)) {
  const current = fs.readFileSync(configFile, 'utf8');
  const alreadyConfigured = /SUPABASE_URL\s*:\s*["']https?:\/\//.test(current)
    && !/YOUR-PROJECT|YOUR-SUPABASE/.test(current);
  if (alreadyConfigured) {
    console.warn('OLLOOS: env Supabase assenti, mantengo config.js esistente.');
    process.exit(0);
  }
}

if (!hasEnv) {
  console.warn('OLLOOS: SUPABASE_URL o SUPABASE_ANON_KEY mancanti. La demo locale resta attiva, gli accessi reali saranno disabilitati.');
}

const content = `// Generato automaticamente da build.js. Non modificare a mano.
window.OLLOOS_CONFIG = {
  SUPABASE_URL: ${JSON.stringify(url)},
  SUPABASE_ANON_KEY: ${JSON.stringify(anonKey)},
  VAPID_PUBLIC_KEY: ${JSON.stringify(vapidPublic)}
};
`;

fs.writeFileSync(configFile, content, 'utf8');
console.log('OLLOOS: config.js generato con successo.');
