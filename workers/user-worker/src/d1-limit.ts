// D1's free-plan daily limit (R11). Its own module: the owner gate needs it,
// and helpers imports the owner gate.
//
// The text, as Cloudflare's REST API answered on 2026-12-02 (recorded in
// docs/plan/WORKER_V2.md §3c) and as the D1 error list gives it for the Worker
// binding: "Your account has exceeded D1's free tier daily row read limit.
// Upgrade to a paid plan or wait until tomorrow (midnight UTC) to continue."

/** Which daily limit an error's text names ('read' or 'write'), or null. */
export function d1DailyLimit(text: unknown): 'read' | 'write' | null {
  const m = typeof text === 'string' ? /exceeded\b.{0,60}?daily row (read|write) limit/i.exec(text) : null;
  return m ? (m[1].toLowerCase() as 'read' | 'write') : null;
}

/** The answer when the account's daily D1 limit is used up: 503 with a code the
 *  apps tell apart from a failure, and when it resets (midnight UTC). */
export function dailyLimitResponse(kind: 'read' | 'write', now = Date.now()): Response {
  const reset = new Date(now);
  reset.setUTCHours(24, 0, 0, 0);
  const seconds = Math.max(1, Math.ceil((reset.getTime() - now) / 1000));
  return new Response(JSON.stringify({
    message: `This Cloudflare account has used its free daily database ${kind} limit. It resets at midnight UTC.`,
    code: 'd1-daily-limit', limit: kind, retryAt: reset.toISOString(),
  }), { status: 503, headers: { 'Content-Type': 'application/json', 'Retry-After': String(seconds) } });
}
