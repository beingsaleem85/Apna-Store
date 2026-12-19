// Shared HTTP helpers for edge functions.
//
// CORS: optionally set the ALLOWED_ORIGINS secret to a comma-separated list, e.g.
//   supabase secrets set ALLOWED_ORIGINS="https://your-domain.com,https://apna-store.vercel.app"
// Requests from other origins get no Access-Control-Allow-Origin header.
// If the secret is not set, the production site and local dev origins are allowed.

const DEFAULT_ORIGINS = [
  'https://apna-store-sigma.vercel.app',
  'http://localhost:8080',
  'http://127.0.0.1:8080',
  'http://localhost:3000',
];

function allowedOrigins(): string[] {
  const raw = Deno.env.get('ALLOWED_ORIGINS') ?? '';
  const list = raw.split(',').map((o) => o.trim()).filter((o) => o.length > 0);
  return list.length > 0 ? list : DEFAULT_ORIGINS;
}

export function corsHeaders(req: Request): Record<string, string> {
  const origin = req.headers.get('Origin') ?? '';
  const headers: Record<string, string> = {
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Content-Type': 'application/json',
    'Vary': 'Origin',
  };
  if (allowedOrigins().includes(origin)) {
    headers['Access-Control-Allow-Origin'] = origin;
  }
  return headers;
}

export function json(req: Request, status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: corsHeaders(req) });
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isUuid(value: unknown): value is string {
  return typeof value === 'string' && UUID_RE.test(value);
}

export function cleanReason(value: unknown, fallback: string): string {
  if (typeof value !== 'string' || value.trim() === '') return fallback;
  return value.trim().slice(0, 500);
}
