// The logic of the revenuecat-webhook Edge Function, free of Deno.env and the
// network so tests can drive it (webhook_test.ts). index.ts wires it up.
//
// RevenueCat POSTs each subscription event here, with the Authorization
// header set in its dashboard (docs/subscription-setup.md):
//   200 {outcome}                     applied, duplicate, stale or ignored: ...
//   401 {reason: "unauthorized"}      wrong or missing Authorization header
//   400 {reason: "bad_request"}       not a RevenueCat event
//   503 {reason: "not_configured"}    no REVENUECAT_WEBHOOK_AUTH secret
//   500 {reason: "failed"}            the database call failed
// RevenueCat retries a delivery that does not get a 2xx answer, so only a
// failure worth retrying answers 500. The mapping of an event to the shop's
// subscription is in the database (public.apply_revenuecat_event, in
// supabase/migrations/20261209000000_subscription_billing.sql), which also
// de-duplicates events by id and skips out-of-order ones.

/** Applies one RevenueCat event; resolves with the database's outcome. */
export type ApplyEvent = (event: Record<string, unknown>) => Promise<string>;

export interface WebhookOptions {
  /** The Authorization header value set in RevenueCat; empty: not configured. */
  secret: string | undefined;
  applyEvent: ApplyEvent;
}

const encoder = new TextEncoder();

/** Compares in time that does not depend on where the values differ. */
export async function sameSecret(given: string, expected: string): Promise<boolean> {
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(given)),
    crypto.subtle.digest("SHA-256", encoder.encode(expected)),
  ]);
  const x = new Uint8Array(a);
  const y = new Uint8Array(b);
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

/**
 * Whether the request carries the secret: the Authorization header is the
 * secret itself (as RevenueCat sends the value typed in its dashboard), or
 * "Bearer " and the secret.
 */
export async function authorized(header: string | null, secret: string): Promise<boolean> {
  if (!header) return false;
  const value = header.trim();
  const bare = value.toLowerCase().startsWith("bearer ") ? value.slice(7).trim() : value;
  // Both forms are compared, so the time does not tell which one matched.
  const [plain, bearer] = await Promise.all([sameSecret(value, secret), sameSecret(bare, secret)]);
  return plain || bearer;
}

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

export function createWebhookHandler(options: WebhookOptions): (req: Request) => Promise<Response> {
  return async (req) => {
    if (req.method !== "POST") return json(405, { reason: "method_not_allowed" });
    const secret = options.secret ?? "";
    if (!secret) {
      await req.body?.cancel();
      return json(503, { reason: "not_configured" });
    }
    if (!(await authorized(req.headers.get("Authorization"), secret))) {
      await req.body?.cancel();
      return json(401, { reason: "unauthorized" });
    }
    let event: unknown;
    try {
      event = (await req.json())?.event;
    } catch {
      return json(400, { reason: "bad_request" });
    }
    if (
      typeof event !== "object" || event === null || Array.isArray(event) ||
      typeof (event as Record<string, unknown>).id !== "string" ||
      typeof (event as Record<string, unknown>).type !== "string"
    ) {
      return json(400, { reason: "bad_request" });
    }
    try {
      const outcome = await options.applyEvent(event as Record<string, unknown>);
      return json(200, { outcome });
    } catch (e) {
      console.error("apply_revenuecat_event failed:", e instanceof Error ? e.message : e);
      return json(500, { reason: "failed" });
    }
  };
}

/** [ApplyEvent] through PostgREST, with the service role key. */
export function postgrestApplyEvent(
  supabaseUrl: string,
  serviceRoleKey: string,
  fetchFn: typeof fetch = fetch,
): ApplyEvent {
  return async (event) => {
    const res = await fetchFn(`${supabaseUrl}/rest/v1/rpc/apply_revenuecat_event`, {
      method: "POST",
      headers: {
        apikey: serviceRoleKey,
        Authorization: `Bearer ${serviceRoleKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ event }),
    });
    if (!res.ok) throw new Error(`apply_revenuecat_event: ${res.status} ${await res.text()}`);
    const body = await res.json();
    if (typeof body?.outcome !== "string") throw new Error("apply_revenuecat_event returned no outcome");
    return body.outcome;
  };
}
