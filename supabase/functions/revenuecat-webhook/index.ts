// revenuecat-webhook: receives RevenueCat's subscription events and records
// them in shop_entitlement. Setup: docs/subscription-setup.md. Logic and
// responses: webhook.ts.
//
// Secrets (supabase secrets set ...):
//   REVENUECAT_WEBHOOK_AUTH  the Authorization header value set in RevenueCat
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are set by Supabase.
//
// Deployed with verify_jwt = false (supabase/config.toml): RevenueCat sends
// no Supabase token. The Authorization header is checked here instead.

import { createWebhookHandler, postgrestApplyEvent } from "./webhook.ts";

Deno.serve(createWebhookHandler({
  secret: Deno.env.get("REVENUECAT_WEBHOOK_AUTH"),
  applyEvent: postgrestApplyEvent(
    Deno.env.get("SUPABASE_URL") ?? "",
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "",
  ),
}));
