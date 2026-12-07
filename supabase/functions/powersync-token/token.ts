// The logic of the powersync-token Edge Function, free of Deno.env and the
// network so tests can drive it (token_test.ts). index.ts wires it up.
//
// POST <function url>            with the caller's Supabase access token:
//   200 {token, expires_at, user_id, not_entitled}   a PowerSync token
//   401 {reason: "unauthorized"}                     no valid Supabase token
//   402 {reason: "not_entitled", not_entitled}       every shop of the user has
//                                                     lapsed (see sync_entitlement)
// GET  <function url>/jwks.json  the public key, for PowerSync to verify tokens.

/** How long a PowerSync token lasts: also how late a lapse stops sync. At most 60 minutes. */
export const tokenLifetimeSeconds = 30 * 60;

/** What public.sync_entitlement() says about the caller. */
export interface AccessCheck {
  userId: string;
  allowed: boolean;
  notEntitled: string[];
}

/** Checks the caller's `Authorization` header. Null: not a valid signed-in user. */
export type CheckAccess = (authorization: string) => Promise<AccessCheck | null>;

/** The signing key: an ES256 (P-256) private key and its public JWK. */
export interface SigningKey {
  kid: string;
  privateKey: CryptoKey;
  publicJwk: JsonWebKey & { kid: string; alg: "ES256"; use: "sig" };
}

const encoder = new TextEncoder();

function base64url(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/**
 * Reads a PKCS#8 PEM P-256 private key ("-----BEGIN PRIVATE KEY-----", as
 * `openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256` writes it).
 * Newlines may be written as `\n`. The key id is the public key's JWK
 * thumbprint (RFC 7638), so it changes with the key and needs no setting.
 */
export async function loadSigningKey(pem: string): Promise<SigningKey> {
  const body = pem
    .replace(/\\n/g, "\n")
    .replace(/-----(BEGIN|END) PRIVATE KEY-----/g, "")
    .replace(/\s+/g, "");
  if (!body) throw new Error("POWERSYNC_JWT_PRIVATE_KEY is empty");
  const der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
  const privateKey = await crypto.subtle.importKey(
    "pkcs8",
    der,
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign"],
  );
  const jwk = await crypto.subtle.exportKey("jwk", privateKey);
  const { crv, x, y } = jwk;
  if (crv !== "P-256" || !x || !y) throw new Error("POWERSYNC_JWT_PRIVATE_KEY is not a P-256 key");
  // Members in lexicographic order, as RFC 7638 requires.
  const thumbprint = await crypto.subtle.digest(
    "SHA-256",
    encoder.encode(JSON.stringify({ crv, kty: "EC", x, y })),
  );
  const kid = base64url(new Uint8Array(thumbprint));
  return { kid, privateKey, publicJwk: { kty: "EC", crv, x, y, kid, alg: "ES256", use: "sig" } };
}

/** A compact ES256 JWT of [claims], with the key's kid in its header. */
export async function signToken(key: SigningKey, claims: Record<string, unknown>): Promise<string> {
  const part = (value: unknown) => base64url(encoder.encode(JSON.stringify(value)));
  const input = `${part({ alg: "ES256", typ: "JWT", kid: key.kid })}.${part(claims)}`;
  // WebCrypto gives the raw r||s signature that JWS uses for ES256.
  const signature = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key.privateKey,
    encoder.encode(input),
  );
  return `${input}.${base64url(new Uint8Array(signature))}`;
}

/**
 * The access check through PostgREST: calls public.sync_entitlement() with
 * the caller's own token, so PostgREST verifies the token (signature and
 * expiry) and the database answers for that user only.
 */
export function postgrestAccessCheck(
  supabaseUrl: string,
  apiKey: string,
  fetchFn: typeof fetch = fetch,
): CheckAccess {
  return async (authorization) => {
    const res = await fetchFn(`${supabaseUrl}/rest/v1/rpc/sync_entitlement`, {
      method: "POST",
      headers: { apikey: apiKey, Authorization: authorization, "Content-Type": "application/json" },
      body: "{}",
    });
    // 401: a bad or expired token. 403: a valid token without a user (42501).
    if (res.status === 401 || res.status === 403) {
      await res.body?.cancel();
      return null;
    }
    if (!res.ok) throw new Error(`sync_entitlement failed: ${res.status} ${await res.text()}`);
    const body = await res.json();
    if (typeof body?.user_id !== "string") throw new Error("sync_entitlement returned no user");
    return {
      userId: body.user_id,
      allowed: body.allowed === true,
      notEntitled: Array.isArray(body.not_entitled) ? body.not_entitled : [],
    };
  };
}

export interface HandlerOptions {
  checkAccess: CheckAccess;
  /** The signing key; rejects when the function is not configured. */
  signingKey: () => Promise<SigningKey>;
  /** The PowerSync instance URL, the tokens' `aud`. */
  audience: string | undefined;
  now?: () => number;
}

function json(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...headers },
  });
}

export function createHandler(options: HandlerOptions): (req: Request) => Promise<Response> {
  const now = options.now ?? Date.now;
  return async (req) => {
    const path = new URL(req.url).pathname;
    if (path.endsWith("/jwks.json")) {
      if (req.method !== "GET") return json(405, { reason: "method_not_allowed" });
      try {
        const key = await options.signingKey();
        return json(200, { keys: [key.publicJwk] }, { "Cache-Control": "public, max-age=300" });
      } catch (e) {
        console.error("powersync-token: no signing key:", e);
        return json(500, { reason: "not_configured" });
      }
    }
    if (req.method !== "POST") return json(405, { reason: "method_not_allowed" });

    const authorization = req.headers.get("Authorization") ?? "";
    if (!/^Bearer \S+$/.test(authorization)) return json(401, { reason: "unauthorized" });

    let key: SigningKey;
    const audience = options.audience;
    try {
      if (!audience) throw new Error("POWERSYNC_URL is not set");
      key = await options.signingKey();
    } catch (e) {
      console.error("powersync-token: not configured:", e);
      return json(500, { reason: "not_configured" });
    }

    let access: AccessCheck | null;
    try {
      access = await options.checkAccess(authorization);
    } catch (e) {
      console.error("powersync-token: access check failed:", e);
      return json(503, { reason: "unavailable" });
    }
    if (access == null) return json(401, { reason: "unauthorized" });
    if (!access.allowed) {
      return json(402, { reason: "not_entitled", not_entitled: access.notEntitled });
    }

    const iat = Math.floor(now() / 1000);
    const exp = iat + tokenLifetimeSeconds;
    const token = await signToken(key, { sub: access.userId, aud: audience, iat, exp });
    return json(200, {
      token,
      expires_at: exp,
      user_id: access.userId,
      not_entitled: access.notEntitled,
    });
  };
}
