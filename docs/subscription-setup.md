# Subscription setup: Google Play, RevenueCat and the webhook

This guide sets up the **monthly subscription** (License B): the shop owner pays monthly through Google Play, the shop syncs to their BusyBuddy account, and staff use it on their own phones. It is written for someone new to Google Play and RevenueCat, and builds on two earlier guides:

- [licensing-setup.md](licensing-setup.md): the Google Play developer account, payments profile, the app in Play Console with a build on internal testing, license testers, and the RevenueCat project with its Google Play credentials. Do its steps 1 to 3, 5 and 6 first (step 4, the lifetime product, is optional for this guide).
- [entitlement-setup.md](entitlement-setup.md): the server side of the subscription (`shop_entitlement`, the `powersync-token` function). Do it first for the same environment.

How it works, in short:

- The owner opens **Settings > License > Monthly subscription** in the app, signs in with their email (a one-time code, no password), and picks a plan. Google Play takes the payment.
- **RevenueCat** checks the purchase with Google and sends an event to the server's **webhook** (a Supabase Edge Function, `revenuecat-webhook`). The webhook records the subscription in the `shop_entitlement` table.
- The app waits for that record, then uploads the shop (everything recorded on the phone so far) to the owner's account and starts syncing. Staff can then join with invite codes.
- A shop that was already on the server before subscriptions has a free placeholder grant (2 staff seats). Buying a subscription replaces it: the shop's seats then follow the tier bought. Without a purchase the placeholder keeps working.
- When a payment fails or the owner cancels, the webhook records it, and the server stops syncing the shop once the subscription ends. The owner's phone keeps all its data and can still record for 7 days, then becomes read-only until renewed. Staff phones become read-only at once. The server keeps the shop's data for 90 days after the subscription ended.

What you set up, in order:

1. [The plans in Play Console](#1-create-the-subscription-and-its-plans)
2. [The offer for lifetime license owners](#2-the-offer-for-lifetime-license-owners) (optional)
3. [The products, entitlement and offering in RevenueCat](#3-set-up-revenuecat)
4. [The server: migration, webhook function and secret](#4-set-up-the-server)
5. [The webhook in RevenueCat](#5-connect-revenuecat-to-the-webhook)
6. [A test with a license tester](#6-test-with-a-license-tester)

## Names used by the app

These values are in the code (`lib/core/billing/subscription.dart`) and in the server's mapping (`supabase/migrations/20261209000000_subscription_billing.sql`). Use them exactly as written.

| What | Value | Where you type it |
|---|---|---|
| Subscription product ID | `busybuddy_shop` | Play Console (step 1) |
| Base plan IDs (one per plan) | `team-2`, `team-5`, `team-10`, `team-20` | Play Console (step 1) |
| Product IDs in RevenueCat | `busybuddy_shop:team-2`, `busybuddy_shop:team-5`, `busybuddy_shop:team-10`, `busybuddy_shop:team-20` | RevenueCat (step 3; shown after import) |
| Entitlement identifier | `shop` | RevenueCat (step 3) |
| Offering identifier | `shop` | RevenueCat (step 3) |
| Offer tags (lifetime owners) | `lifetime-owner` and `rc-ignore-offer` | Play Console (step 2) |
| Webhook function | `revenuecat-webhook` | Supabase (step 4), RevenueCat (step 5) |
| Webhook secret name | `REVENUECAT_WEBHOOK_AUTH` | Supabase (step 4) |

The number in a base plan ID is the number of **staff** the plan includes, besides the owner: `team-5` is "you + 5 staff". The server reads the staff seats from it, so a plan named differently gives no seats. The four plans are owner + 2, + 5, + 10 and + 20.

**Prices are not in the code.** You set them in Play Console; the app shows what Google Play returns, in the buyer's currency.

## 1. Create the subscription and its plans

**Needs a build in Play** (licensing-setup.md, step 3).

A Play *subscription* is a product with one or more *base plans*. Each base plan has its own billing period and price. BusyBuddy uses one subscription with four monthly base plans, one per plan size, so the owner can move between them: a bigger plan applies at once, a smaller one from the next renewal.

1. In Play Console, open the app, then **Monetize with Play** > **Products** > **Subscriptions**.
2. Choose **Create subscription**.
   - **Product ID:** `busybuddy_shop`. It cannot be changed or reused later.
   - **Name:** what buyers see, for example *BusyBuddy shop*.
3. Open the subscription. Fill in the **Subscription details** (a description and benefits, for example "Sync your shop to your account", "Staff use it on their own phones") and save.
4. Choose **Add base plan**, and fill it in:
   - **Base plan ID:** `team-2`.
   - **Type:** **Auto-renewing**.
   - **Billing period:** **Monthly**.
   - **Grace period:** for example 7 days. While Google retries a failed payment in this period, the shop keeps working.
   - **Account hold:** leave Google's default. During an account hold the shop is not entitled: it stops syncing, and the owner's phone counts its 7 days.
   - **Resubscribe:** allow.
   - **Tags:** none needed.
   - **Price:** choose **Set prices**, enter your price, and let Google convert it for other countries (you can adjust each).
   - Save, then **Activate** the base plan.
5. Repeat step 4 for `team-5`, `team-10` and `team-20`, each with its own price.
6. Check that the subscription and all four base plans show as **Active**.

## 2. The offer for lifetime license owners

Owners who bought the one-time (lifetime) license and later move to the subscription get a discount (decision D1). Google Play cannot know who bought the lifetime license, so this uses a *developer-determined offer*: Google shows it only when the app asks for it, and the app asks only on a phone that has the lifetime license. You decide the discount; the app shows whatever the offer says.

Skip this step if you do not want a discount yet: everyone then pays the normal price.

For **each** of the four base plans:

1. Open the subscription `busybuddy_shop`, then the base plan (for example `team-2`), and choose **Add offer**.
2. **Offer ID:** for example `lifetime-owner-2` (it must be unique; use the plan's number).
3. **Eligibility criteria:** **Developer determined**.
4. **Tags:** add both `lifetime-owner` and `rc-ignore-offer`. The first tells the app this is the lifetime owners' offer. The second stops RevenueCat from ever giving this offer to everyone else by default.
5. **Phases:** add one discounted phase, for example *Single payment* or *Discounted recurring payment* for a few months, with the price you want. After the phase, the base plan's normal price applies.
6. Save and **Activate** the offer.

In the app, a lifetime license owner then sees, for example, "Lifetime license owners: ₹149.00 for the first 3 months, then ₹299.00 a month". The offer is only for a *new* subscription, not for a change of plan. Like the lifetime license itself, this relies on the honour system: the phone says it has the lifetime license.

## 3. Set up RevenueCat

Use the same RevenueCat project and Google Play app as the lifetime license (licensing-setup.md, step 6). The service account credentials and real-time developer notifications set up there also cover subscriptions.

### Import the products

1. Open **Product catalog** > **Products** > **Import** (or **New**) for the Google Play app.
2. Import the four base plans of `busybuddy_shop`. RevenueCat lists them as `busybuddy_shop:team-2`, `busybuddy_shop:team-5`, `busybuddy_shop:team-10` and `busybuddy_shop:team-20`.

New products can take a few hours to appear after you create them in Play Console.

### Create the entitlement

1. Open **Product catalog** > **Entitlements** > **New**.
2. **Identifier:** `shop`. Description: *Shop subscription*.
3. Open it and **Attach** all four products.

Keep the lifetime product attached to its own entitlement, `lifetime`, only.

### Create the offering

1. Open **Product catalog** > **Offerings** > **New**. **Identifier:** `shop`, description: *Shop subscription plans*.
2. Add four **packages**, one per plan, with a custom identifier each (for example `team_2`, `team_5`, `team_10`, `team_20`), and choose the matching product for Google Play.
3. Do **not** make this offering the current one: the `default` offering of the lifetime license stays current. The app finds the plans by the offering's identifier, `shop`.

### Restore behavior

Leave **Project settings** > **Restore behavior** at **Transfer to new App User ID**, as the lifetime license needs it. The app makes the owner's account RevenueCat's user before every subscription purchase, so the subscription belongs to the account. If a subscription ever moves to another user (for example someone restores purchases on a phone signed in to another account), the server ends it for the old account and gives it back when it moves back.

## 4. Set up the server

Run the commands from the repository's top folder, with the [Supabase CLI](https://supabase.com/docs/guides/local-development/cli/getting-started) signed in (`supabase login`). Do this for `qa` first, then for `prd`. Never share the secret between them.

### Deploy the migration and sync rules

Run the **Deploy backend** workflow as in [hosted-setup.md, step 4](hosted-setup.md#4-run-the-first-deploy). It applies `supabase/migrations/20261209000000_subscription_billing.sql` (seats, suspended staff, the webhook's mapping) and the updated `powersync/sync-rules.yaml` (suspended staff stop syncing the shop).

### Make the webhook secret

The secret is a long random value that RevenueCat sends with every event, so the webhook knows the event is real:

```bash
openssl rand -hex 32
```

Copy the output into a new password-manager entry, "RevenueCat webhook secret (qa)". Anyone who has it can send fake purchases to your server: never commit it or paste it anywhere else. On Windows, run the command in **Git Bash**.

### Store it in Supabase and deploy the function

```bash
supabase secrets set --project-ref <project-ref> REVENUECAT_WEBHOOK_AUTH=<the secret>
supabase functions deploy revenuecat-webhook --project-ref <project-ref> --no-verify-jwt
```

`<project-ref>` is the part before `.supabase.co` in the environment's `SUPABASE_URL`. `--no-verify-jwt` is required (and set in `supabase/config.toml` too): RevenueCat does not sign in to Supabase; the function checks the secret instead.

Check with `supabase secrets list --project-ref <project-ref>`: `REVENUECAT_WEBHOOK_AUTH` is listed (the value is not shown).

The webhook's URL is:

```
https://<project-ref>.supabase.co/functions/v1/revenuecat-webhook
```

## 5. Connect RevenueCat to the webhook

1. In RevenueCat, open the project, then **Integrations** > **Webhooks** > **Add** (or **New webhook**).
2. **Webhook URL:** the URL from step 4.
3. **Authorization header value:** the secret from step 4, exactly as stored (the function also accepts it with `Bearer ` in front).
4. **Environment:** **Both production and sandbox** while you test. License testers' purchases are *sandbox* purchases. Before launch, decide whether the production backend should also take sandbox events (they make test shops entitled); choose **Production only** if not.
5. **Events:** all events.
6. Save, then **Send test event**. RevenueCat should show the answer **200**. The function's logs (Supabase dashboard, **Edge Functions** > **revenuecat-webhook** > **Logs**) show the call; a test event is answered `{"outcome": "ignored: not the shop subscription"}`.

The subscription only works in the `prd` build (application ID `io.github.mrinalsardar.busybuddy`), like the lifetime license, so the webhook that matters for purchases is the one of the backend the `prd` app uses. A RevenueCat project sends its events to the URL set here: point it at the backend you are testing.

What the webhook answers:

| Answer | Meaning |
|---|---|
| 200 `applied` | The subscription was updated. |
| 200 `duplicate` | The same event came again (RevenueCat retries); nothing changed. |
| 200 `stale` | An older event arrived after a newer one; nothing changed. |
| 200 `ignored: ...` | Not about the shop subscription (the lifetime license, a test event), or for no BusyBuddy account. |
| 401 | The Authorization header does not match `REVENUECAT_WEBHOOK_AUTH`. |
| 503 `not_configured` | The secret is not set. Redo step 4. |
| 500 | The database call failed; RevenueCat retries later. |

## 6. Test with a license tester

**Needs a build in Play** with the RevenueCat key (licensing-setup.md, step 7), installed from the internal testing link, on a phone signed in to Google Play with a license tester account.

License testers are not charged, and their subscriptions run fast: a monthly plan renews about every **5 minutes** and ends after 6 renewals. A cancelled or failed subscription ends within minutes too. That makes renewals, downgrades and lapses quick to see.

### Subscribe a trial shop

1. Install the app fresh, create a shop (it starts the trial) and record a few sales.
2. Open **Settings** > **License** > **Monthly subscription**.
3. Enter an email you can read, tap **Send code**, and enter the code from the email.
4. The plans show with their prices from Google Play. Tap **You + 2 staff** and pay with **Test card, always approves**.
5. The app shows **Starting your subscription...**, then **Uploading your shop** with the number of changes left, then **Your shop is online**.
6. The License screen shows **Monthly subscription**.

Check on the server (Supabase SQL editor):

```sql
select e.profile_id, b.name, u.email as owner, e.status, e.staff_seats, e.product_id,
       e.expires_at, e.pending_staff_seats, e.pending_from, e.retain_until
from shop_entitlement e
left join business_profile b on b.id = e.profile_id
left join auth.users u on u.id = e.owner_user_id
where e.source = 'revenuecat'
order by e.updated_at desc;
```

The shop has `active`, 2 staff seats and `busybuddy_shop:team-2`. The events received:

```sql
select received_at, type, outcome, app_user_id from billing_event order by received_at desc limit 20;
```

### Seats

1. **Settings** > **Staff**: the top shows **0 of 2 seats used** and **Add seats**.
2. Create two invite codes (**Settings** > **Invite staff**): the counter shows **2 of 2 seats used**. A third invite is refused: "All staff seats of the shop are in use".
3. Have two other test accounts join with the codes (on other phones: **Have an invite code?**).
4. **Add seats** > **You + 5 staff** > **Add seats**: Google Play charges the difference, and the counter shows **2 of 5 seats used** at once.

### A smaller plan and who stays

1. With three staff on **You + 5 staff**, open **Monthly subscription** again and choose **You + 2 staff**. The app warns that the plan changes at the next renewal and that you have 3 staff.
2. The Staff screen shows "From <date> you have 2 seats; 3 staff". Tap **Choose who stays** and pick two.
3. After the next renewal (about 5 minutes for a tester), the staff member not chosen loses access: their phone loses the shop at its next sync. The Staff screen marks them "no seat, cannot use the shop". Without a choice, the most recently joined staff lose access.
4. Choose **You + 5 staff** again: the suspended member gets their seat back without a new invite.

### A lapse and renewal

1. Cancel the subscription in the Play Store app (**Payments & subscriptions** > **Subscriptions**), or let a tester subscription run out.
2. When it ends, the shop stops syncing (within 30 minutes, or at once after restarting the app). The owner's phone shows "Your subscription has ended. You can record until <date>" (7 days), then becomes read-only. A staff phone becomes read-only at once and says to ask the owner.
3. On the server, the row shows `expired` (or `on_hold`) and `retain_until` 90 days after the end.
4. On the owner's phone, tap **Renew subscription** (License screen, or the banner) and buy again. The shop syncs again, and queued changes upload. A staff phone can tap **Check again** on its License screen.

To see the 7 days pass without waiting, use a `qa` debug build with `--dart-define=LICENSE_TRIAL_SHIFT_DAYS=8` (see entitlement-setup.md).

### The lifetime owners' offer

1. On a fresh install, buy the lifetime license (licensing-setup.md, step 8), then open **Monthly subscription**.
2. Each plan with an offer shows "Lifetime license owners: <offer price> ..., then <price> a month", and the purchase sheet shows the offer price.

## Troubleshooting

| What you see | Likely cause |
|---|---|
| *Subscriptions are not available in this version of the app* | The build has no `REVENUECAT_API_KEY` or no backend values, or it is not Android. |
| *Could not load the plans from Google Play* | The base plans are not active, not imported into RevenueCat, or not in the offering `shop`; or no connection. New products can take a few hours. |
| *No plans are available right now* | The offering `shop` has no packages whose products are `busybuddy_shop:team-<number>`. |
| The app stays at *Starting your subscription...*, then offers **Check again** | The webhook did not reach the server: check RevenueCat's webhook delivery log and the function's logs (401: the secret does not match; 503: it is not set; nothing: the URL is wrong). |
| *... already owns or works in a shop online* | One subscription covers one shop. The email belongs to an account that already owns or works in another shop: use another email for this shop. |
| *This shop's data belongs to ...* | The phone's data was synced with another account before. Sign in with that account. |
| A plan shows no seats on the Staff screen | Its base plan ID is not `team-<number>`. |
| Staff keep access after a smaller plan | The smaller plan starts at the next renewal. Check `pending_staff_seats` and `pending_from` with the query above. |
