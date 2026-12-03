import { existsSync, writeFileSync } from 'node:fs';

if (existsSync('.env')) process.loadEnvFile('.env');
const url = process.env.SUPABASE_URL?.trim() ?? '';
const key = process.env.SUPABASE_PUBLISHABLE_KEY?.trim() ?? '';

if (!url || !key || url.includes('YOUR_PROJECT') || key.includes('YOUR_KEY')) {
  if (process.env.VERCEL_ENV === 'production') {
    throw new Error('Configura SUPABASE_URL y SUPABASE_PUBLISHABLE_KEY en Vercel.');
  }
  writeFileSync('src/config.generated.ts', 'export const config = { url: "", key: "" };\n');
} else {
  const endpoint = new URL(url);
  const local = ['localhost', '127.0.0.1'].includes(endpoint.hostname);
  if (endpoint.protocol !== 'https:' && !(local && endpoint.protocol === 'http:')) {
    throw new Error('SUPABASE_URL debe usar HTTPS.');
  }
  if (key.startsWith('sb_secret_')) {
    throw new Error('Usa la clave pública de Supabase.');
  }
  if (!key.startsWith('sb_publishable_')) {
    let role;
    try {
      role = JSON.parse(Buffer.from(key.split('.')[1], 'base64url')).role;
    } catch {
      throw new Error('SUPABASE_PUBLISHABLE_KEY debe ser una clave pública.');
    }
    if (role !== 'anon') throw new Error('La clave JWT debe tener el rol anon.');
  }
  writeFileSync('src/config.generated.ts', 'export const config = ' + JSON.stringify({ url, key }) + ';\n');
}
