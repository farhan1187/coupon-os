import { createClient } from '@supabase/supabase-js';

// ─────────────────────────────────────────────────────────────────────────────
// Your NEW Supabase project (Dashboard → Project Settings → API).
// Either paste them below, or put them in a `.env` file in the project root:
//   VITE_SUPABASE_URL=https://xxxx.supabase.co
//   VITE_SUPABASE_KEY=sb_publishable_xxxx
// The publishable/anon key is safe in the browser now: the database only lets
// a logged-in session read data, and every change is checked server-side.
// ─────────────────────────────────────────────────────────────────────────────
const DEFAULT_URL = 'https://lpormcgghdjuurcaxsdg.supabase.co';
const DEFAULT_KEY = 'sb_publishable_gztbOQ6ZYFQOTSsguj-_cA_soAuzyKg';
// Use the .env / Vercel values only when they look valid (no quotes, spaces or typos)
const envUrl = String(import.meta.env.VITE_SUPABASE_URL || '').trim().replace(/^["']|["']$/g, '').replace(/\/+$/, '');
const envKey = String(import.meta.env.VITE_SUPABASE_KEY || '').trim().replace(/^["']|["']$/g, '');
const supabaseUrl = /^https:\/\/[a-z0-9-]+\.supabase\.co$/i.test(envUrl) ? envUrl : DEFAULT_URL;
const supabaseKey = envKey.length > 20 ? envKey : DEFAULT_KEY;

const TOKEN_KEY = 'coupon_session_token';

let sessionToken = null;
try { sessionToken = localStorage.getItem(TOKEN_KEY); } catch { /* storage blocked */ }

export const getSessionToken = () => sessionToken;

export const setSessionToken = (token) => {
  sessionToken = token || null;
  try {
    if (sessionToken) localStorage.setItem(TOKEN_KEY, sessionToken);
    else localStorage.removeItem(TOKEN_KEY);
  } catch { /* storage blocked */ }
};

// Every request carries the session token; the database uses it to know
// who is calling (see app_uid() in 01_schema.sql).
const fetchWithSession = (input, init = {}) => {
  const headers = new Headers(init.headers || {});
  if (sessionToken) headers.set('x-session-token', sessionToken);
  return fetch(input, { ...init, headers });
};

export const supabase = createClient(supabaseUrl, supabaseKey, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  global: { fetch: fetchWithSession },
});
