# Subscription entitlement and the sync token (qa and prd)

How to switch a hosted backend to the subscription gate: the server stops syncing and refuses changes for a shop whose monthly subscription is not active, and the shop's devices keep their data.

Do every step once for `qa`, check it there, then do it for `prd`. Never share a key between `qa` and `prd`.

## What changes

- **The `shop_entitlement` table** records each shop's subscription: its status (`active`, `grace`, `on_hold`, `paused`, `expired`, `revoked`) and when it expires. Only the service role writes it: the billing webhook ([subscription-setup.md](subscription-setup.md)), or you, with the SQL below. A shop is *entitled* while its status is `active` or `grace` and it has not expired (with one hour of slack).
- **Writes:** a member's change to a shop that is not entitled is refused (error code `PT402`). The app keeps the change in its upload queue and sends it again once the subscription is renewed. Reading stays possible, so the owner can always see and export the data.
- **New shops:** creating a shop on the server needs an unused subscription of the signed-in account (a `shop_entitlement` row with no shop). A subscription bought in the app gives one ([subscription-setup.md](subscription-setup.md)); for testing without a purchase, give one with the SQL in [Test on qa](#test-on-qa).
- **Sync:** the app gets its PowerSync token from the new Edge Function `powersync-token` instead of handing PowerSync the Supabase sign-in token. The function refuses the token (HTTP 402, `{"reason": "not_entitled"}`) when every shop of the user has lapsed. A user with no shop at all still gets one, so a new account can join a shop and a removed staff member's device can sync its empty shop list.
- **Existing shops keep working.** The migration gives every shop that exists when it runs an active subscription that expires on 2099-12-31 (source `manual`). Nothing is locked on deploy. Revoke one by hand if you want to test (below).
- **On the phone**, when the server refuses the shop's subscription, the app stops syncing (it tries again at the next hourly sign-in refresh or the next start), keeps all its data and queued changes, and shows **No active subscription** on the License screen (Settings, License):
  - the owner's device can keep recording for 7 days, then it becomes read-only;
  - a staff device becomes read-only at once.
  A token issued while every shop of the user is entitled clears this.

## Order matters

PowerSync must accept **both** kinds of token while phones update: the Supabase token (old app versions) and the function's token (new versions). Only when every phone runs the new version do you remove the Supabase key. Removing it earlier stops sync on every old phone (their data stays, but nothing syncs until they update).

1. Deploy the database migration (step 1).
2. Make a signing key and store it as Supabase secrets (steps 2 and 3).
3. Deploy the function (step 4).
4. Add the function's key list to PowerSync, **next to** the Supabase key (step 5).
5. Release the app version that calls the function (step 6).
6. Later, remove the Supabase key from PowerSync (step 7).

Until step 7, a modified app could still sync a lapsed shop with its raw Supabase token. Changes are refused by the database from step 1 on, whatever the app.

The app also works when the function is not set up yet: if the backend answers "function not found" (404) or `not_configured` (no key), it syncs with the Supabase token, as before. That keeps `dev` and a half-set-up `qa` working, and it is no way around the gate: after step 7 PowerSync refuses the Supabase token.

## You need

- The [Supabase CLI](https://supabase.com/docs/guides/local-development/cli/getting-started), signed in: `supabase login`.
- `openssl`. On Windows, use **Git Bash**, which includes it.
- The project ref of the environment: the part before `.supabase.co` in its `SUPABASE_URL`.
- Its `POWERSYNC_URL`, exactly as in `env/qa.json` or `env/prd.json`.

Run the commands from the repository's top folder.

## 1. Deploy the migration

Run the **Deploy backend** workflow as in [hosted-setup.md, step 4](hosted-setup.md#4-run-the-first-deploy). It applies `supabase/migrations/20261207000000_shop_entitlement.sql`. Check in the Supabase SQL editor that every shop got its subscription:

```sql
select b.id, b.name, e.status, e.expires_at, e.source
from business_profile b
left join shop_entitlement e on e.profile_id = b.id
order by b.name;
```

Every row should show `active`, `2099-12-31` and `manual`.

## 2. Make the signing key

```bash
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out powersync-token-qa.pem
```

This file is the **private key**: anyone who has it can sync any shop. Copy its whole text (including the `-----BEGIN PRIVATE KEY-----` and `-----END PRIVATE KEY-----` lines) into a new password-manager entry, "PowerSync token key (qa)", then delete the file after step 3. Never commit it or paste it anywhere else. Use a new key for `prd`.

## 3. Store the secrets in Supabase

```bash
supabase secrets set --project-ref <project-ref> \
  POWERSYNC_URL=<POWERSYNC_URL> \
  POWERSYNC_JWT_PRIVATE_KEY="$(cat powersync-token-qa.pem)"
```

Check with `supabase secrets list --project-ref <project-ref>`: both names are listed (the values are not shown). Then delete `powersync-token-qa.pem`.

If you prefer the dashboard (**Edge Functions, Secrets**), paste the key's whole text as the value. Newlines may also be written as `\n`.

## 4. Deploy the function

```bash
supabase functions deploy powersync-token --project-ref <project-ref> --no-verify-jwt
```

`--no-verify-jwt` is required (and set in `supabase/config.toml` too): PowerSync reads the key list without a sign-in, and the function checks the user's token itself.

Open `https://<project-ref>.supabase.co/functions/v1/powersync-token/jwks.json` in a browser. You should see one key: `{"keys":[{"kty":"EC","crv":"P-256",...,"kid":"...","alg":"ES256","use":"sig"}]}`. If you see `{"reason":"not_configured"}`, a secret is missing: redo step 3, then step 4.

## 5. Add the key list to PowerSync (keep the Supabase key)

In the PowerSync dashboard, open the instance of the same environment, then **Client auth**:

1. Leave **Use Supabase Auth** on, with its JWKS URI `<SUPABASE_URL>/auth/v1/.well-known/jwks.json` and audience `authenticated`.
2. Add a JWKS URI: `https://<project-ref>.supabase.co/functions/v1/powersync-token/jwks.json`.
3. Add a JWT audience: your `POWERSYNC_URL`, exactly as in step 3 (the function puts it in each token's `aud`).
4. Save and deploy.

PowerSync now accepts both tokens. Nothing changes for the phones yet.

## 6. Release the app

Build and release the app version with this change. Its PowerSync token now comes from the function. In the Supabase dashboard (**Edge Functions, powersync-token, Logs/Invocations**) you should see calls from it, about two per phone per hour.

## 7. Later: remove the Supabase key from PowerSync

When every phone that should sync runs the new version (check the Play Console's version statistics), go back to **Client auth** and turn off **Use Supabase Auth** (remove the Supabase JWKS URI and the `authenticated` audience if you added them by hand). Keep the function's JWKS URI and audience. Save and deploy.

From now on only the function's tokens work, so a lapsed shop cannot sync. Phones still on an old version stop syncing until they update; their data stays on the phone.

## Test on qa

Run these in the **qa** Supabase SQL editor (it runs as `postgres`, which may write `shop_entitlement`; the app and its users never can). This is for testing and support only, not an app feature: the billing webhook writes these rows for real purchases.

Find the shop and its owner:

```sql
select b.id, b.name, u.email as owner, e.status, e.expires_at
from business_profile b
join shop_member m on m.profile_id = b.id and m.role = 'owner'
join auth.users u on u.id = m.user_id
left join shop_entitlement e on e.profile_id = b.id
order by b.name;
```

**Lapse a shop** (as if the subscription ended):

```sql
update shop_entitlement set status = 'expired' where profile_id = '<shop id>';
```

What to expect:

- Any change from a phone to this shop is refused at once and waits in the phone's upload queue. It does not appear under Settings, "Not saved online", which lists only changes refused for good.
- Within 30 minutes (the token's lifetime), or at once after closing and reopening the app, the phone stops syncing. License screen: **No active subscription**. The owner's phone can still record for 7 days, a staff phone is read-only at once (red banner).
- Nothing is deleted from the phones.

To see the 7-day limit without waiting, use a `dev` or `qa` debug build with `--dart-define=LICENSE_TRIAL_SHIFT_DAYS=8`, which moves the app's clock 8 days ahead.

**Renew it:**

```sql
update shop_entitlement
set status = 'active', expires_at = now() + interval '30 days'
where profile_id = '<shop id>';
```

Reopen the app: it syncs again, the queued changes upload, and the License screen no longer shows the lapse.

**Let a new account create a shop** (an unused subscription, taken by the account's next new shop):

```sql
insert into shop_entitlement (owner_user_id, status, expires_at, source)
select id, 'active', now() + interval '30 days', 'manual'
from auth.users where email = '<owner email>';
```

Without it, a new account's shop stays on its phone: creating it on the server is refused and waits, like a lapsed shop.

**See all subscriptions:**

```sql
select e.profile_id, b.name, u.email as owner, e.status, e.expires_at, e.source, e.updated_at
from shop_entitlement e
left join business_profile b on b.id = e.profile_id
left join auth.users u on u.id = e.owner_user_id
order by e.updated_at desc;
```

## Local development

The local stack (`dev/up.sh`) does not run Edge Functions, and `supabase start` runs this one without a key, so the app falls back to the Supabase token there and sync is not gated. The database gate works locally as on `qa`: the migration runs, and the SQL above works with any Postgres client on `127.0.0.1:54322` (user `postgres`, password `postgres`).

The function's own tests run without a backend: `deno test --no-lock supabase/functions` (CI runs them too).

## Replacing the key

If the private key leaks, or to rotate it: make a new key (step 2), set it (step 3) and deploy the function again (step 4). The key id changes with the key. Tokens signed with the old key fail when PowerSync next checks them, and the app fetches a new one; PowerSync reads the new key list itself.

## Troubleshooting

| What you see | Cause and fix |
|---|---|
| `jwks.json` shows `{"reason":"not_configured"}` | `POWERSYNC_JWT_PRIVATE_KEY` or `POWERSYNC_URL` is missing or not a P-256 PKCS#8 key. Redo steps 2 to 4. |
| A phone on the new version stops syncing for every shop, function logs show 200 | PowerSync does not accept the function's tokens: check the JWKS URI and that the audience equals `POWERSYNC_URL` exactly (no trailing slash difference). |
| Function logs show 401 | The phone's Supabase session expired or was revoked; signing in again fixes it. |
| Function logs show 503 | The function could not reach the database (`sync_entitlement`); the phone retries on its own. |
| A shop is refused although it should be active | Check its row with the "see all subscriptions" query: status `active` or `grace`, and `expires_at` in the future. |
