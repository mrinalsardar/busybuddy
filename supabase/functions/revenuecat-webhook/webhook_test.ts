// deno test supabase/functions
// No network: the database call is a fake that records what it was given, and
// mimics apply_revenuecat_event's de-duplication and ordering (the real
// mapping is tested in supabase/tests/subscription_test.sql).
import { assert, assertEquals, assertFalse } from "jsr:@std/assert@1";
import { authorized, createWebhookHandler, postgrestApplyEvent } from "./webhook.ts";

const secret = "rc-webhook-secret-123";

/** RevenueCat's webhook body for an event. */
function payload(event: Record<string, unknown>) {
  return { api_version: "1.0", event };
}

function event(id: string, type: string, at: number, extra: Record<string, unknown> = {}) {
  return {
    id,
    type,
    app_user_id: "aaaaaaaa-0000-0000-0000-000000000001",
    event_timestamp_ms: at,
    entitlement_ids: ["shop"],
    product_id: "busybuddy_shop:team-2",
    expiration_at_ms: at + 30 * 86_400_000,
    environment: "SANDBOX",
    store: "PLAY_STORE",
    ...extra,
  };
}

/** A fake database: de-duplicates by id and skips events older than the last applied. */
function fakeDatabase() {
  const seen = new Set<string>();
  const applied: Record<string, unknown>[] = [];
  let last = 0;
  return {
    applied,
    applyEvent: (e: Record<string, unknown>) => {
      const id = e.id as string;
      if (seen.has(id)) return Promise.resolve("duplicate");
      seen.add(id);
      const at = e.event_timestamp_ms as number;
      if (at < last) return Promise.resolve("stale");
      last = at;
      applied.push(e);
      return Promise.resolve("applied");
    },
  };
}

function post(body: unknown, auth: string | null = secret): Request {
  return new Request("http://functions.test/revenuecat-webhook", {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(auth === null ? {} : { Authorization: auth }) },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

Deno.test("applies an event sent with the secret", async () => {
  const db = fakeDatabase();
  const handler = createWebhookHandler({ secret, applyEvent: db.applyEvent });
  const res = await handler(post(payload(event("e1", "INITIAL_PURCHASE", 1_000))));
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { outcome: "applied" });
  assertEquals(db.applied.map((e) => e.id), ["e1"]);
  assertEquals(db.applied[0].product_id, "busybuddy_shop:team-2");
});

Deno.test("accepts the secret with a Bearer prefix", async () => {
  const db = fakeDatabase();
  const handler = createWebhookHandler({ secret, applyEvent: db.applyEvent });
  const res = await handler(post(payload(event("e1", "RENEWAL", 1_000)), `Bearer ${secret}`));
  assertEquals(res.status, 200);
});

Deno.test("refuses a wrong or missing secret without touching the database", async () => {
  const db = fakeDatabase();
  const handler = createWebhookHandler({ secret, applyEvent: db.applyEvent });
  for (const auth of [null, "", "wrong", `Bearer wrong`, `${secret}x`, secret.slice(0, -1)]) {
    const res = await handler(post(payload(event("e1", "RENEWAL", 1_000)), auth));
    assertEquals(res.status, 401, `auth ${auth}`);
    assertEquals(await res.json(), { reason: "unauthorized" });
  }
  assertEquals(db.applied, []);
});

Deno.test("is not configured without a secret, and applies nothing", async () => {
  const db = fakeDatabase();
  for (const missing of [undefined, ""]) {
    const handler = createWebhookHandler({ secret: missing, applyEvent: db.applyEvent });
    const res = await handler(post(payload(event("e1", "RENEWAL", 1_000)), ""));
    assertEquals(res.status, 503);
    assertEquals(await res.json(), { reason: "not_configured" });
  }
  assertEquals(db.applied, []);
});

Deno.test("refuses what is not a RevenueCat event", async () => {
  const db = fakeDatabase();
  const handler = createWebhookHandler({ secret, applyEvent: db.applyEvent });
  for (const body of ["not json", {}, { event: null }, { event: [] }, { event: { type: "RENEWAL" } }, {
    event: { id: 3, type: "RENEWAL" },
  }]) {
    const res = await handler(post(body));
    assertEquals(res.status, 400, JSON.stringify(body));
  }
  assertEquals((await handler(new Request("http://functions.test/x", { method: "GET" }))).status, 405);
  assertEquals(db.applied, []);
});

Deno.test("a repeated delivery is answered 200 as a duplicate", async () => {
  const db = fakeDatabase();
  const handler = createWebhookHandler({ secret, applyEvent: db.applyEvent });
  const body = payload(event("e1", "RENEWAL", 1_000));
  assertEquals(await (await handler(post(body))).json(), { outcome: "applied" });
  const again = await handler(post(body));
  assertEquals(again.status, 200, "a duplicate must not make RevenueCat retry");
  assertEquals(await again.json(), { outcome: "duplicate" });
  assertEquals(db.applied.length, 1);
});

Deno.test("an out-of-order event is answered 200 as stale", async () => {
  const db = fakeDatabase();
  const handler = createWebhookHandler({ secret, applyEvent: db.applyEvent });
  await handler(post(payload(event("e2", "EXPIRATION", 2_000))));
  const res = await handler(post(payload(event("e1", "RENEWAL", 1_000))));
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { outcome: "stale" });
  assertEquals(db.applied.map((e) => e.type), ["EXPIRATION"]);
});

Deno.test("a database failure answers 500, so RevenueCat retries", async () => {
  const handler = createWebhookHandler({ secret, applyEvent: () => Promise.reject(new Error("down")) });
  const res = await handler(post(payload(event("e1", "RENEWAL", 1_000))));
  assertEquals(res.status, 500);
  assertEquals(await res.json(), { reason: "failed" });
});

Deno.test("authorized compares the whole value", async () => {
  assert(await authorized(secret, secret));
  assert(await authorized(`  Bearer ${secret} `, secret));
  assert(await authorized(`bearer ${secret}`, secret));
  assertFalse(await authorized(null, secret));
  assertFalse(await authorized(`Bearer`, secret));
  assertFalse(await authorized(`Basic ${secret}`, secret));
});

Deno.test("postgrestApplyEvent calls the database function with the service role", async () => {
  const calls: { url: string; init: RequestInit }[] = [];
  const fakeFetch: typeof fetch = (input, init) => {
    calls.push({ url: String(input), init: init ?? {} });
    return Promise.resolve(new Response(JSON.stringify({ outcome: "applied" }), { status: 200 }));
  };
  const apply = postgrestApplyEvent("https://ref.supabase.test", "service-key", fakeFetch);
  const e = event("e1", "RENEWAL", 1_000);
  assertEquals(await apply(e), "applied");
  assertEquals(calls.length, 1);
  assertEquals(calls[0].url, "https://ref.supabase.test/rest/v1/rpc/apply_revenuecat_event");
  const headers = calls[0].init.headers as Record<string, string>;
  assertEquals(headers.apikey, "service-key");
  assertEquals(headers.Authorization, "Bearer service-key");
  assertEquals(JSON.parse(calls[0].init.body as string), { event: e });
});

Deno.test("postgrestApplyEvent throws on a database error", async () => {
  const fakeFetch: typeof fetch = () =>
    Promise.resolve(new Response('{"code":"22023","message":"The event needs an id"}', { status: 400 }));
  const apply = postgrestApplyEvent("https://ref.supabase.test", "service-key", fakeFetch);
  let threw = false;
  try {
    await apply(event("e1", "RENEWAL", 1_000));
  } catch (e) {
    threw = true;
    assert(String(e).includes("400"));
  }
  assert(threw);
});
