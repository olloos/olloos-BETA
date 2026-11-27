const fs = require('fs');

const url = process.env.SUPABASE_URL || '';
const anonKey = process.env.SUPABASE_ANON_KEY || '';

const content = `// Generato automaticamente in fase di build su Vercel
window.OLLOOS_CONFIG = {
  SUPABASE_URL: ${JSON.stringify(url)},
  SUPABASE_ANON_KEY: ${JSON.stringify(anonKey)}
};
`;

fs.writeFileSync('config.js', content, 'utf8');
console.log('OLLOOS: config.js generato con successo.');
