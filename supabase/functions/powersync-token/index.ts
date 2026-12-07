// powersync-token: issues the PowerSync token for a signed-in user whose shop
// subscription is in force, and serves the public key PowerSync checks it
// with. Setup: docs/entitlement-setup.md. Logic and responses: token.ts.
//
// Secrets (supabase secrets set ...):
//   POWERSYNC_JWT_PRIVATE_KEY  PKCS#8 PEM P-256 private key
//   POWERSYNC_URL              the PowerSync instance URL (the tokens' audience)
// SUPABASE_URL and SUPABASE_ANON_KEY are set by Supabase.
//
// Deployed with verify_jwt = false (supabase/config.toml): PowerSync reads the
// public key without a token, and the token request is checked here, by
// PostgREST, against the caller's own Supabase token.

import { createHandler, loadSigningKey, postgrestAccessCheck, type SigningKey } from "./token.ts";

let key: Promise<SigningKey> | undefined;

function signingKey(): Promise<SigningKey> {
  key ??= loadSigningKey(Deno.env.get("POWERSYNC_JWT_PRIVATE_KEY") ?? "");
  key.catch(() => (key = undefined));
  return key;
}

Deno.serve(createHandler({
  checkAccess: postgrestAccessCheck(
    Deno.env.get("SUPABASE_URL") ?? "",
    Deno.env.get("SUPABASE_ANON_KEY") ?? "",
  ),
  signingKey,
  audience: Deno.env.get("POWERSYNC_URL"),
}));
