// deno test supabase/functions
// No network: the access check and the key are fakes or made here.
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import {
  type AccessCheck,
  createHandler,
  loadSigningKey,
  postgrestAccessCheck,
  type SigningKey,
  tokenLifetimeSeconds,
} from "./token.ts";

const audience = "https://example.powersync.test";

async function newPem(): Promise<string> {
  const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, [
    "sign",
    "verify",
  ]);
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
  const b64 = btoa(String.fromCharCode(...der)).match(/.{1,64}/g)!.join("\n");
  return `-----BEGIN PRIVATE KEY-----\n${b64}\n-----END PRIVATE KEY-----\n`;
}

function decode(part: string): Record<string, unknown> {
  const b64 = part.replace(/-/g, "+").replace(/_/g, "/");
  return JSON.parse(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)));
}

function bytes(part: string): Uint8Array<ArrayBuffer> {
  const b64 = part.replace(/-/g, "+").replace(/_/g, "/");
  return Uint8Array.from(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)), (c) => c.charCodeAt(0));
}

/** Verifies a compact ES256 JWT with a public JWK, as PowerSync does. */
async function verify(token: string, jwk: JsonWebKey): Promise<boolean> {
  const [h, p, s] = token.split(".");
  const key = await crypto.subtle.importKey("jwk", jwk, { name: "ECDSA", namedCurve: "P-256" }, false, [
    "verify",
  ]);
  return crypto.subtle.verify(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    bytes(s),
    new TextEncoder().encode(`${h}.${p}`),
  );
}

const member: AccessCheck = { userId: "user-1", allowed: true, notEntitled: [] };

async function setup(
  check: (auth: string) => Promise<AccessCheck | null> = () => Promise.resolve(member),
  options: { audience?: string; key?: () => Promise<SigningKey> } = {},
) {
  const key = await loadSigningKey(await newPem());
  const seen: string[] = [];
  const handler = createHandler({
    checkAccess: (auth) => {
      seen.push(auth);
      return check(auth);
    },
    signingKey: options.key ?? (() => Promise.resolve(key)),
    audience: "audience" in options ? options.audience : audience,
    now: () => 1_800_000_000_000,
  });
  return { key, handler, seen };
}

const tokenRequest = (auth = "Bearer supabase-token") =>
  new Request("http://functions.test/powersync-token", {
    method: "POST",
    headers: auth ? { Authorization: auth } : {},
  });

Deno.test("issues a PowerSync token that verifies with the served JWKS", async () => {
  const { handler, seen } = await setup();
  const res = await handler(tokenRequest());
  assertEquals(res.status, 200);
  const body = await res.json();
  assertEquals(seen, ["Bearer supabase-token"]);
  assertEquals(body.user_id, "user-1");
  assertEquals(body.not_entitled, []);

  const jwks = await handler(new Request("http://functions.test/powersync-token/jwks.json"));
  assertEquals(jwks.status, 200);
  const { keys } = await jwks.json();
  assertEquals(keys.length, 1);
  assertEquals(keys[0].alg, "ES256");
  assertEquals(keys[0].d, undefined, "the private part is never served");

  const [h, p] = body.token.split(".");
  const header = decode(h);
  const claims = decode(p);
  assertEquals(header.alg, "ES256");
  assertEquals(header.kid, keys[0].kid);
  assertEquals(claims.sub, "user-1");
  assertEquals(claims.aud, audience);
  assertEquals(claims.iat, 1_800_000_000);
  assertEquals(claims.exp, 1_800_000_000 + tokenLifetimeSeconds);
  assertEquals(body.expires_at, claims.exp);
  assert(tokenLifetimeSeconds <= 60 * 60, "PowerSync accepts tokens of at most 60 minutes");
  assert(await verify(body.token, keys[0]), "signature verifies with the served key");
});

Deno.test("refuses a user whose every shop lapsed with 402 not_entitled", async () => {
  const { handler } = await setup(() =>
    Promise.resolve({ userId: "user-1", allowed: false, notEntitled: ["shop-l"] })
  );
  const res = await handler(tokenRequest());
  assertEquals(res.status, 402);
  assertEquals(await res.json(), { reason: "not_entitled", not_entitled: ["shop-l"] });
});

Deno.test("passes on the lapsed shops of an allowed user", async () => {
  const { handler } = await setup(() =>
    Promise.resolve({ userId: "user-1", allowed: true, notEntitled: ["shop-l"] })
  );
  const res = await handler(tokenRequest());
  assertEquals(res.status, 200);
  assertEquals((await res.json()).not_entitled, ["shop-l"]);
});

Deno.test("no or bad Supabase token: 401 unauthorized", async () => {
  const { handler, seen } = await setup(() => Promise.resolve(null));
  assertEquals((await handler(tokenRequest(""))).status, 401);
  assertEquals((await handler(tokenRequest("Basic abc"))).status, 401);
  assertEquals(seen, [], "a request without a bearer token is not checked");
  const res = await handler(tokenRequest());
  assertEquals(res.status, 401);
  assertEquals(await res.json(), { reason: "unauthorized" });
});

Deno.test("a failing access check is 503, so the app retries", async () => {
  const { handler } = await setup(() => Promise.reject(new Error("database down")));
  const res = await handler(tokenRequest());
  assertEquals(res.status, 503);
  assertEquals(await res.json(), { reason: "unavailable" });
});

Deno.test("not configured: 500, and no token", async () => {
  const noAudience = await setup(undefined, { audience: undefined });
  assertEquals((await noAudience.handler(tokenRequest())).status, 500);
  const noKey = await setup(undefined, { key: () => loadSigningKey("") });
  const res = await noKey.handler(tokenRequest());
  assertEquals(res.status, 500);
  assertEquals(await res.json(), { reason: "not_configured" });
  assertEquals((await noKey.handler(new Request("http://functions.test/powersync-token/jwks.json"))).status, 500);
});

Deno.test("only POST issues a token and only GET serves the keys", async () => {
  const { handler } = await setup();
  assertEquals((await handler(new Request("http://functions.test/powersync-token"))).status, 405);
  assertEquals(
    (await handler(new Request("http://functions.test/powersync-token/jwks.json", { method: "POST" }))).status,
    405,
  );
});

Deno.test("loads a key written with \\n for newlines; the kid follows the key", async () => {
  const pem = await newPem();
  const a = await loadSigningKey(pem);
  const b = await loadSigningKey(pem.replace(/\n/g, "\\n"));
  assertEquals(a.kid, b.kid);
  const other = await loadSigningKey(await newPem());
  assert(a.kid !== other.kid);
  await assertRejects(() => loadSigningKey("-----BEGIN PRIVATE KEY-----\nnot a key\n-----END PRIVATE KEY-----"));
});

Deno.test("the PostgREST check sends the caller's token to sync_entitlement", async () => {
  const calls: { url: string; init?: RequestInit }[] = [];
  let reply = new Response(
    JSON.stringify({ user_id: "user-1", allowed: false, not_entitled: ["shop-l"] }),
    { status: 200 },
  );
  const fakeFetch = ((url: string, init?: RequestInit) => {
    calls.push({ url, init });
    return Promise.resolve(reply);
  }) as typeof fetch;
  const check = postgrestAccessCheck("http://supabase.test", "anon-key", fakeFetch);

  assertEquals(await check("Bearer t"), { userId: "user-1", allowed: false, notEntitled: ["shop-l"] });
  assertEquals(calls[0].url, "http://supabase.test/rest/v1/rpc/sync_entitlement");
  const headers = calls[0].init?.headers as Record<string, string>;
  assertEquals(headers.Authorization, "Bearer t");
  assertEquals(headers.apikey, "anon-key");

  reply = new Response('{"code":"PGRST301"}', { status: 401 });
  assertEquals(await check("Bearer expired"), null);
  reply = new Response('{"code":"42501"}', { status: 403 });
  assertEquals(await check("Bearer anon"), null);
  reply = new Response("boom", { status: 500 });
  await assertRejects(() => check("Bearer t"));
});
