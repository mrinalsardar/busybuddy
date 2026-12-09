# BusyBuddy server (Supabase + PowerSync)

Server side of the offline-first backend. Each device keeps a local SQLite copy
and syncs it with this Postgres database through PowerSync. Several devices or
staff can share one shop.

- `migrations/`: schema, row-level security, server functions, the
  `powersync` publication, and the product image bucket.
- `tests/`: pgTAP tests.
- `functions/powersync-token/`: the Edge Function that issues PowerSync
  tokens to users whose shop subscription is in force (see "Subscription
  entitlement"), with its Deno tests.
- `functions/revenuecat-webhook/`: the Edge Function that receives
  RevenueCat's subscription events and records them in `shop_entitlement`
  (see "Subscription billing"), with its Deno tests.
- `../powersync/sync-rules.yaml`: PowerSync sync rules, with buckets per shop.

## Running locally

The quickest way is the container environment in `../dev/`, which needs only
Docker: `dev/up.sh` starts Postgres with these migrations, Auth, the REST API,
the mail inbox and PowerSync. See "Run the backend locally" in the
[top-level README](../README.md#run-the-backend-locally).

To use the [Supabase CLI](https://supabase.com/docs/guides/local-development)
instead (it is also what runs the pgTAP tests), see
[Alternative: the Supabase CLI](../README.md#alternative-the-supabase-cli).

```
supabase start        # local stack; applies migrations on first start
supabase db reset     # re-create the database from migrations/
supabase test db      # run tests/*.sql with pg_prove
supabase stop
```

Product images need the Storage service. `supabase start` runs it, and so does
the container environment in `../dev/` (`dev/up.sh` starts Storage at
http://127.0.0.1:54321/storage/v1, and applies the migrations only once Storage
has created its schema). The bucket and its policies are created only where the
`storage` schema exists, so `supabase db start` (Postgres only) skips them, and
`tests/product_images_test.sql` skips its checks there.

Each test file runs in a transaction that it rolls back. The tests insert their
own `auth.users` rows, and unused subscriptions for them (`shop_entitlement`),
since `create_shop` needs one. They act as a user with
`set local role authenticated` plus `set local request.jwt.claims = '{"sub":"<uuid>"}'`.

For the hosted `qa` and `prd` backends, follow the
[hosted setup guide](../docs/hosted-setup.md).

## Auth

The app signs in with an emailed one-time code (`signInWithOtp` and
`verifyOTP`), not a link. The `magic_link` and `confirmation` email templates
must show `{{ .Token }}`: a new user gets `confirmation`, a known user
`magic_link`. `templates/` and `config.toml` set this for the local stack (read
the codes in Mailpit at http://127.0.0.1:54324). A hosted project needs the
same templates in the dashboard (Authentication, Email Templates).

A new user has no shop. The app then calls `create_shop` (through the upload
connector) or `join_shop` with an invite code from `create_invite`.

## PowerSync

For hosted `qa` and `prd`, use the SQL and connection steps in the
[hosted setup guide](../docs/hosted-setup.md#5-create-the-powersync-database-role)
instead of the three steps below.

1. Create a database role for PowerSync. The migration does not create it,
   because the role needs a password. Run the two statements separately: a
   multi-statement `psql -c` is one transaction, and creating a database
   (the next point) cannot run inside one.
   ```sql
   create role powersync_role with replication bypassrls login password '<secret>';
   grant select on all tables in schema public to powersync_role;
   ```
2. If the service keeps its bucket storage in Postgres (no MongoDB), create a
   database for it: `create database powersync_storage;`
3. Point the PowerSync instance at the database and deploy
   `powersync/sync-rules.yaml`. Client auth: the tokens of the
   `powersync-token` function (JWKS `<api-url>/functions/v1/powersync-token/jwks.json`,
   audience the PowerSync URL, JWT `sub` is `request.user_id()`). While app
   versions from before the function are in use, also accept Supabase Auth
   tokens (JWKS `<api-url>/auth/v1/.well-known/jwks.json`, audience
   `authenticated`); see [entitlement-setup.md](../docs/entitlement-setup.md).

For the local stack, `powersync/config.local.yaml` does all of this: `dev/up.sh`
creates the role and storage database and runs the service with it (the
top-level README also shows the manual steps for the Supabase CLI). It holds the local default passwords, so use it for local
development only.

Sync rules: buckets per shop. The `shop` bucket's parameter is each
`profile_id` the user has in `shop_member`. It holds that shop's
`business_profile`, `shop_member`, `product_variant`, `customer`, `sale`,
`expense`, `supplier`, `stock_movement`, `stock_alert` and `code_conflict` rows.
`product` and `sale_item` rows come from a bucket for the user's role in the
shop, because cost prices are for the owner only: `shop_owner` sends every
column, `shop_staff` sends them without `cost_price_minor` (the app reads a
missing cost as 0). `shop_staff` lists its columns, so a new column of these
tables must be added there too. `shop_invite` is not synced.
`shop_member` has no single-column key, so it syncs with
`id = profile_id || ':' || user_id`.

PowerSync Service now marks `bucket_definitions` (Sync Rules) as deprecated in
favour of Sync Streams. These rules still pass the PowerSync validator.
Moving to Sync Streams is a later change.

## Data conventions

These match the on-device schema (`lib/core/db/schema.dart`):

- Ids are `text` UUID strings generated by the app. The exceptions are
  `stock_alert.id` and `code_conflict.id`, which the server generates, and
  the `sale` movements of `record_sale`, whose id is `'sale:' || sale_item.id`.
- Money is `bigint` minor units (`*_minor`). Flags are `smallint` 0/1.
- Timestamps are `text`, UTC ISO-8601 with milliseconds and a `Z`, e.g.
  `2026-11-10T08:30:00.123Z`. This is the format of `toDbTime`.
  `public.to_db_time(timestamptz)` gives the same format, and column defaults use it.
  Calendar dates (`expense.date`, `product.expiry_date`) are `YYYY-MM-DD`.
  The client always sets `expense.date`.
- Every shop table has `profile_id`. That includes `product_variant` and
  `sale_item`.
- Child rows reference parents through composite `(id, profile_id)` foreign
  keys, so a row cannot reference another shop's data.
- `backup_log` and `business_profile.google_account_id` are not ported.

## Access rules

All tables use row-level security. `anon` has no table access and cannot run
any of the functions below.

| Table | Members (owner or staff) | Owner only | Functions only |
|---|---|---|---|
| `business_profile` | select | update | insert (`create_shop`) |
| `shop_member` | select | | insert (`create_shop`, `join_shop`), delete (`remove_member`), `suspended_at` (seats, see "Subscription billing") |
| `shop_invite` | | | all (`create_invite`, `join_shop`, `list_invites`, `revoke_invite`) |
| `product` | select, insert, update | delete, setting `cost_price_minor` | |
| `sale`, `sale_item` | select | insert, update, delete | insert (`record_sale`, for staff) |
| `expense` | select, insert, update | delete | |
| `product_variant`, `customer`, `supplier`, `stock_alert`, `code_conflict` | select, insert, update, delete | | |
| `stock_movement` | select, insert (not `sale`) | | insert `sale` (`record_sale`) |
| `shop_entitlement` | | select (own rows) | written by the service role only (the billing webhook), and `claim_subscription`, `choose_staff_to_keep` |
| `billing_event` | | | service role only |

Every write in this table also needs the shop's subscription to be in force
(see "Subscription entitlement"). Reads do not.

A direct update of `business_profile` still goes through the currency lock
(see `update_profile`).

"Staff" below is a member who is not the shop's owner, calling the API (role
`authenticated`). Writes made inside server functions and foreign-key actions
are not limited: `record_sale` writes sale lines, and deleting a customer
clears it from its sales. The rules are in
`migrations/20261204000000_staff_permissions.sql`:

- A refused staff write raises `42501`, also for an update or delete, which
  row-level security alone would let match no row. So the app records a
  change that an older version queued as refused (the "Not saved online"
  screen) instead of dropping it.
- Cost prices are the owner's. A staff write of `product.cost_price_minor` is
  ignored rather than refused, like `stock_qty`, so the rest of the edit
  applies: a product staff add starts at 0, an edit keeps the cost. Staff
  sale lines take their cost from the product (see `record_sale`).
  `sale_item.cost_price_minor` cannot be read through the API by anyone (the
  owner's devices get it through sync). `product.cost_price_minor` is still
  readable through the API: the app's earlier versions upload a new product
  with an upsert, which reads the existing row's cost, so hiding the column
  waits until every device runs a version that uploads with an insert and an
  update. The sync rules already keep both cost columns off staff devices.
- Stock movements: see "Stock ledger" for `created_by` and staff times.
- Product images: see "Product images".

## Subscription entitlement

A shop syncs and takes changes only while its subscription is in force. The
rules are in `migrations/20261207000000_shop_entitlement.sql`, and the hosted
setup in [entitlement-setup.md](../docs/entitlement-setup.md).

- `shop_entitlement` holds one row per subscription: `profile_id` (null for an
  unused one, which the owner's next `create_shop` takes; one shop per
  subscription), `owner_user_id`, `status`
  (`active|grace|on_hold|paused|expired|revoked`), `staff_seats`,
  `expires_at`, `source` (`play|revenuecat|app_store|manual`),
  `purchase_token`, `updated_at`. Only the service role writes it; an owner
  reads their own rows.
- `private.shop_entitled(profile_id)`: status `active` or `grace` and
  `expires_at` less than an hour ago or later (`private.entitlement_buffer()`,
  for a renewal reported late).
- **Writes.** A member's insert, update or delete through the API on a shop
  that is not entitled fails with SQLSTATE `PT402` (HTTP 402) and hint
  `not_entitled`: a trigger (`entitlement_gate`) on every shop table, and a
  check in `record_sale`, `update_profile`, `create_invite` and `join_shop`.
  `create_shop` fails the same way without an unused subscription. Not
  `42501` or a class 22/23 code, which the app treats as refused for good:
  the change must wait in the device's queue until the subscription is
  renewed. That is also why it is a trigger, not a row-level security
  condition: a policy refuses an insert with `42501`, and makes an update or
  delete match no row. A non-member still gets `42501` from row-level
  security. The service role and foreign-key actions are not checked.
  Product image files (Storage) are not gated: Storage reports a policy
  refusal as one that is final.
- **Reads** stay member-based, so the owner can always read and export.
- **Sync.** `public.sync_entitlement()` returns, for the caller only,
  `{"user_id", "allowed", "not_entitled": [profile ids]}`. `allowed`: the
  user has a membership in an entitled shop, or no membership at all (a new
  account can join or create a shop, and a removed staff device syncs its
  empty shop list). The `powersync-token` function calls it with the
  caller's own token and issues a PowerSync token (ES256, `aud` = the
  PowerSync URL, 30 minutes) only when `allowed`; otherwise it answers 402
  `{"reason": "not_entitled"}`. Sync rules cannot do this: dropping a shop's
  bucket deletes its rows from the devices.
- Shops that existed when the migration ran got an active subscription that
  expires on 2099-12-31 (`source` `manual`,
  `private.grant_existing_shops_entitlement()`).

## Subscription billing

The monthly subscription is sold through Google Play with RevenueCat. The
rules are in `migrations/20261209000000_subscription_billing.sql`, and the
store and webhook setup in [subscription-setup.md](../docs/subscription-setup.md).

- **Tiers.** One Play subscription, `busybuddy_shop`, with a monthly base plan
  per tier: `team-2`, `team-5`, `team-10`, `team-20` (owner + that many
  staff). RevenueCat names a tier `busybuddy_shop:team-5`, and
  `private.tier_staff_seats` turns it into `staff_seats`. The RevenueCat
  entitlement is `shop`.
- **Webhook.** The `revenuecat-webhook` function checks the `Authorization`
  header against the secret `REVENUECAT_WEBHOOK_AUTH` and passes the event to
  `public.apply_revenuecat_event(event jsonb)` (service role only), which
  returns `{"outcome": "applied" | "duplicate" | "stale" | "ignored: ..."}`.
  Every event is recorded by id in `billing_event`: a repeated id changes
  nothing (`duplicate`), and an event older than the last one applied to the
  subscription (`event_timestamp_ms`) changes nothing (`stale`). The app user
  id (or an alias) is the owner's Supabase user id; an anonymous RevenueCat
  user (the one-time license) and other products are ignored. Each owner has
  one row with `source` `revenuecat`; it stays unused (no `profile_id`) until
  `create_shop` takes it or `claim_subscription` attaches it.
- **Event mapping.** A purchase, renewal, uncancellation, extension,
  temporary grant or reversed refund: `active`, `expires_at` from the event,
  `staff_seats` from its tier. `PRODUCT_CHANGE` to a larger tier: the new
  seats at once; to a smaller one: `pending_staff_seats` and `pending_from`
  (the end of the period), applied by the renewal that bills the smaller tier.
  `CANCELLATION`: `will_renew` false, still `active` until `expires_at`;
  with `cancel_reason` `CUSTOMER_SUPPORT` (a refund) `revoked`.
  `BILLING_ISSUE`: `grace` until the grace period's end (still entitled),
  else `on_hold`. `EXPIRATION`: `paused`, `on_hold` (`BILLING_ERROR`) or
  `expired`. `TRANSFER`: the subscription of each account it left ends
  (`ended_reason` `transfer`); an account it moves back to gets it back.
- **Retention.** When a subscription stops being in force, `retain_until` is
  set 90 days after it ended (`private.retention_period()`), and cleared when
  it is in force again. Nothing deletes data yet.
- **Seats.** `staff_seats` staff hold a seat; an unused, unexpired invite
  code holds one too. `create_invite` and `join_shop` refuse with `22023` and
  hint `seat_limit` when the seats are full (both are called by the app
  directly, not through its upload queue).
- **Suspended staff.** `shop_member.suspended_at` marks a staff member with
  no seat. A suspended member is not a member for row-level security
  (`private.my_shop_ids()`, `private.is_shop_member()`), for
  `sync_entitlement` (a user who is only suspended gets a token, like one with
  no membership) and for the sync rules, so their devices lose the shop as
  after `remove_member`, and their unsent changes come back refused (`42501`).
  `private.apply_seat_limit(profile_id)` runs when the seats change and when
  the owner chooses: the staff the owner chose (`keep_staff`) keep their
  seats first, then those not suspended, then the longest joined; the others
  are suspended, and suspended staff within the seats get their seat back
  (no new invite needed). So a downgrade suspends the most recently joined
  staff unless the owner chose. A lapse suspends no one.

## Client write contract

The PowerSync upload connector should map local changes as follows:

- **Sales**: upload a new local `sale` together with its `sale_item` rows as
  one `record_sale` call. Do not insert them directly. A direct insert does
  not change stock.
- **Stock changes**: only `stock_movement` inserts (see below), uploaded
  with `insert ... on conflict (id) do nothing` (supabase-js:
  `upsert(rows, {ignoreDuplicates: true})`). The server ignores any
  `stock_qty` the client writes to `product` or `product_variant`: an insert
  starts at 0, and an update keeps the server's value. So the connector may
  upload whole rows, and its stock is simply not applied.
- **Variant stock total**: for a product with variants, the server keeps
  `product.stock_qty` equal to the sum of its variants' `stock_qty`. The
  `product_variant_stock` trigger recomputes it on every variant insert,
  delete, `stock_qty` change, or move to another product (both products).
  The client may insert, update and delete `product_variant` rows directly.
- **Opening stock**: insert the product or variant first, then an `initial`
  movement with its stock, later in the same upload batch.
- **Variant product to plain product**: deleting a product's last variant
  sets its `product.stock_qty` to 0, the sum of no variants, whatever the
  order of the deletes. In the same upload batch, after the deletes, insert a
  `conversion` movement with the stock the user entered as `delta`, even
  when it is 0 (see "Stock ledger": only the first conversion applies).
- **Stock count**: a `correction` movement with the counted stock in
  `counted_qty`, and the difference from the device's copy in `delta`.
- **Profile**: `update_profile`, or a direct update by the owner.
- **Products**: a new product as an insert that ignores an existing id
  (`insert ... on conflict (id) do nothing`), then, if it existed, an update.
  Not an upsert: that reads the existing row's `cost_price_minor`, which the
  API is to hide from everyone (see "Access rules"). Edits are updates.
  Archive products (`archived = 1`) rather than deleting them: a product used
  in a sale cannot be deleted, and only the owner deletes one.
- **Variants, customers, expenses, suppliers**: direct insert/update/delete.
  Only the owner deletes an expense.

## Stock ledger

Every stock change is one row in `stock_movement`, and stock is never set any
other way. A row is never updated or deleted.

| Column | |
|---|---|
| `id` | Client-generated UUID. A retried upload of the same id changes nothing. |
| `profile_id`, `product_id` | The shop and product. |
| `variant_id` | The variant whose stock changes, or null for a product without variants. |
| `delta` | Relative change: positive adds stock, negative removes it. On a count, the difference from the device's copy; on a conversion, the stock entered. |
| `counted_qty` | On a count (`correction`): the counted stock. Null otherwise, and on corrections from older app versions. Only a `correction` may set it. |
| `reason` | `initial`, `restock`, `correction`, `sale` or `conversion`. |
| `sale_id` | Set on `sale` movements written by `record_sale`. |
| `applied` | Set by the server: 1 if the movement changed stock when it was recorded, 0 if not (see below). Rows from before this column are 1. |
| `created_by` | Set by the server: always the caller, whatever the client sends. |
| `created_at` | The movement's time (see below). Defaults to now. |

The `stock_movement_apply` trigger applies each new row once, before it is
inserted (a retried id applies nothing). With a `variant_id`, it changes that
variant, and the product's total follows. Without one, it changes a product
that has no variants. Stock may go below zero.

Devices work offline, so each movement is applied by its kind, not by the
order it reaches the server:

- **Relative** movements (`initial`, `restock`, `sale`, and a `correction`
  without `counted_qty`, as older app versions send) add `delta`.
- A **count** (a `correction` with `counted_qty`) sets the stock to
  `counted_qty` plus the relative movements recorded at or after its time.
  Two devices that count the same shelf at 8 end at 8, and a sale recorded
  elsewhere after the count still comes off it.
- A **conversion** sets the stock to its `delta` (plus later relative
  movements), once each time the product loses its last variant: removing
  the last variant makes the product due one conversion (the private
  `conversion_due` table). The same conversion sent by a second device
  changes nothing.
- A count, or a relative movement, older than the latest applied count or
  conversion of the same variant or plain product changes nothing: the count
  already includes it. A sale made before a count and uploaded after it is
  not taken off twice.

A movement that changes nothing for these reasons is kept with `applied = 0`
and raises no `stock_alert`. So the stock of a variant, or of a plain product
since its last conversion, is always the latest applied count or conversion
plus the applied relative movements recorded at or after it.

Only `record_sale` writes `sale` movements: a direct insert of one is refused
(`42501`), for the owner too.

Times: a movement's time is its `created_at`, which the device sets. A
`sale` movement from `record_sale` takes its sale's `created_at`. A time later
than the moment the server receives the movement is stored as that moment,
so a device whose clock is ahead cannot make its count hide sales that
reached the server after it. A staff member's movement (and sale) cannot be
dated earlier than the back-date window, 7 days before the server receives
it (`private.staff_backdate_window()`, one constant), nor before the member
joined the shop: an earlier time is stored as that limit, not refused, so the
upload queue never blocks. Within the window, offline staff work keeps its
device time. The owner's times are not limited. A clock that is behind cannot be detected: its
movements look older than they are. Its count then has a sale made just
before it taken off again, and its sale can be skipped as already counted by
a count made just after it on another device.

A movement is never rejected for stock reasons, so a change queued offline
can never block a device's upload queue:

- If the variant is not the product's (another device deleted it, or the
  product is now plain), or the movement has no variant but the product has
  variants, nothing changes. A `stock_alert` row is added with `variant_id`
  null and `stock_after` set to the product's unchanged stock. This happens
  whatever `allow_oversell` is.
- If the product is not in the movement's shop, nothing changes, and no alert
  is added.
- If the shop's `allow_oversell = 0` and the movement leaves stock below
  zero, it is applied, and a `stock_alert` row is added for that variant
  (`variant_id` set) or product (`variant_id` null), with `stock_after`.

Each `stock_alert` row has the `movement_id` that caused it and, for a sale,
its `sale_id`.

## Duplicate SKUs and barcodes

Devices create products offline, so two devices can give two active
products of one shop the same SKU or barcode. The server accepts the
duplicate. A rejected upload would block every later upload from that
device, sales included. Instead, the server flags the duplicate in
`code_conflict`:

- The `product_code_conflicts` trigger runs on product insert, and on any
  update of `sku`, `barcode` or `archived`. It adds one row for each other
  active product of the shop with the same non-null code. The row holds
  `product_id` (the product whose write made the duplicate),
  `other_product_id`, `field` (`sku` or `barcode`) and `value`.
- An open conflict (`resolved_at` null) is resolved automatically when either
  product is archived or its code changes. Un-archiving a product flags any
  duplicates again. Members may also set `resolved_at` themselves.
- Archived products never conflict. The same code in another shop is not a
  conflict.

The client keeps its own local duplicate check for instant feedback. It
shows open `code_conflict` rows to the owner.

## Product images

PowerSync syncs rows, not files, so a product's picture travels through
Supabase Storage. `product.image_path` holds the object path
`<profile_id>/<product_id>/<uuid>.jpg` in the private `product-images`
bucket. Each picture gets a new path, so a replaced picture is never served
from a cache.

- **Limits.** The bucket accepts only `image/jpeg`, 1 MiB at most. The app
  resizes to 1024 px on the longest side and encodes JPEG quality 80
  (`lib/core/images/image_processor.dart`), about 100-200 KB.
- **Access.** Members of a shop read and add the objects whose first path
  segment is that shop's `profile_id` (policies on `storage.objects`, using
  `private.my_shop_ids()`). The owner deletes any of them; staff delete only
  an object that no product's `image_path` names any more, which is what the
  app deletes after a picture is replaced or removed or its product archived
  (the row change uploads first). There is no update policy and no `anon`
  access.
- **Upload and cleanup are the device's job.** Storage does not allow deleting
  objects with SQL. A device uploads the file after its rows (a new shop
  must exist before its files pass the access policy), with a 15 s limit per
  request. A Storage failure leaves the file queued, never holds back the
  rows, and is retried on a timer; until then another device may find no file
  for a path and shows a placeholder. It deletes the old
  file after a picture is replaced or removed or the product is archived or
  deleted. A device keeps these jobs in the local `image_queue` table, so a
  picture added offline uploads later. A device that never comes back online
  can leave a file behind.
- **Reading.** A device shows the local copy and otherwise downloads the file
  on demand (signed in, with the shop's access), and keeps it.

## Server functions

All are `security definer` and callable by `authenticated` users, e.g.
`supabase.rpc('record_sale', {sale: {...}, items: [...]})`. Errors use these
SQLSTATEs:

- `42501`: not signed in, or not a member/owner.
- `PT402` (hint `not_entitled`): the shop's subscription is not in force, or
  `create_shop` found no unused subscription. Retry after renewal; see
  "Subscription entitlement".
- `22023`: bad argument, or an invalid invite. With hint `seat_limit`: every
  staff seat of the shop's subscription is taken.
- `23514`: currency or decimals changed after the shop was created, or a CHECK failed.
- `23505`: unique conflict on an id.
- `23503`: foreign key, e.g. another shop's product.

### `create_shop(profile jsonb) returns business_profile`

Inserts a `business_profile` row and makes the caller its `owner`.

- `profile` needs `id`, `name` and `type`. Other columns are optional and take
  their defaults when omitted (`currency` `INR`, `currency_decimals` 2, and so on).
- If the caller already owns a shop with this id, the call returns that shop
  and changes nothing, so retries are safe.
- If another user owns the id, the call fails with `23505`.
- A new shop takes one of the caller's unused subscriptions
  (`shop_entitlement` with no `profile_id`). Without one it fails with
  `PT402`.

### `record_sale(sale jsonb, items jsonb) returns jsonb`

Records a sale that already happened on a device. In one transaction it
inserts the sale and its items, then one `sale` movement per item, with
`delta = -qty` and `id = 'sale:' || <sale_item id>`. A device that already
uploaded a movement under that id does not get it applied twice.

Arguments:

- `sale`: `sale` columns. `id` and `profile_id` are required. A missing
  `created_at` defaults to now.
- `items`: an array of `sale_item` columns (`id`, `product_id`,
  `product_name`, `variant_id`, `qty`, `unit_price_minor`, `cost_price_minor`).
  Each item's `sale_id` and `profile_id` come from `sale`.

For a staff caller (a member who is not the owner), each item's
`cost_price_minor` is the product's cost on the server, whatever was sent
(staff devices do not have it), and the sale's `created_at` is limited like a
staff stock movement's time (see "Stock ledger"): not later than now, not
earlier than the back-date window or the member's joining.

Behaviour:

- **Idempotent on `sale.id`.** If the sale already exists, the call changes
  nothing and returns `duplicate: true`. A retried upload never counts twice.
- **Never rejected for stock.** Each item's movement goes through the
  stock ledger rules above: oversells and lines that change no stock add
  `stock_alert` rows with the sale's `sale_id`.
- **Missing references do not fail the sale.** Another device may have
  deleted the customer or variant. In that case, the sale is stored with
  `customer_id` or `variant_id` null, as `ON DELETE SET NULL` would have done.
  The same applies to a customer of another shop, or a variant that does not
  belong to the item's product. An item whose variant was dropped then
  changes no stock and is flagged if its product still has variants, and
  decrements the product if it has none.
- **Fails as a whole** only if an item's product is not in the shop
  (`23503`). Products are archived, not deleted, so this means a bad id.
- Sales of one shop are serialised on the shop's `business_profile` row.

Returns `{"sale_id": "...", "duplicate": false, "stock_alerts": 0}`, where
`stock_alerts` counts every `stock_alert` row the call added.

### `update_profile(profile jsonb) returns business_profile`

Owner only. `profile` holds `id` plus the columns to change. Omitted columns
keep their value, and `id` and `created_at` are ignored.

A change to `currency` or `currency_decimals` fails (`23514`, "Currency is
fixed once the shop is created"), whether or not the shop has products or
sales: they are set only by `create_shop`. Sending the current values is
allowed. This mirrors `ActiveProfileNotifier.updateProfile`. A trigger
enforces the same lock, so it also holds for direct updates by any role.

### `create_invite(profile_id text) returns text`

Owner only. Returns a 10-character single-use code, valid for 7 days. The
code uses `A-Z` and `2-9` without `0`, `O`, `1` or `I`. Fails with `22023`
and hint `seat_limit` when the staff with a seat plus the unused, unexpired
codes already fill the shop's `staff_seats`.

### `join_shop(code text) returns text`

Adds the caller to the code's shop as `staff`, marks the invite used, and
returns the shop's `profile_id`.

- Case and surrounding spaces in `code` are ignored.
- An unknown, used or expired code fails with `22023`.
- A valid code of a shop whose subscription is not in force fails with
  `PT402`, and the code stays unused.
- When every staff seat is taken it fails with `22023` and hint `seat_limit`,
  and the code stays unused. A suspended member who joins again with a code
  gets their seat back if one is free.
- A caller who is already a member of that shop gets the `profile_id` back,
  and the invite is not used up.

### `list_members(profile_id text) returns table (user_id, email, role, created_at, suspended_at)`

Owner only. The shop's members with their sign-in emails, oldest first. The
synced `shop_member` rows have no emails. `suspended_at` is set for staff
without a seat.

### `shop_seats(profile_id text) returns jsonb`

Owner only. `{"staff_seats", "staff" (with a seat), "suspended", "invites"
(unused, unexpired), "pending_staff_seats", "pending_from", "keep_staff",
"status", "expires_at", "will_renew", "product_id"}`, for the Staff screen.

### `choose_staff_to_keep(profile_id text, user_ids uuid[]) returns void`

Owner only. The staff who keep their seats when the seats run short, at most
the smaller of the current and the pending seats (`22023`, hint
`seat_limit`, otherwise); every id must be staff of the shop (`22023`).
Applied at once: a chosen member without a seat gets one, and another gives
way. Kept for the next downgrade.

### `claim_subscription(profile_id text) returns jsonb`

For the app's subscribe flow. `{"status", "other_shop"}`: `entitled` (the
shop has a subscription in force), `claimed` (the shop is on the server and
just took the caller's unused subscription; its old row is kept, unused),
`ready` (the shop is not on the server yet and the caller has an unused
subscription, which `create_shop` takes), `manual` (the shop is on a manual
grant, e.g. the phase-8 backfill, and the caller has nothing unused: still
entitled, nothing bought), or `none`. A purchase supersedes a manual grant:
with an unused subscription, `claimed` also covers a shop on an in-force
manual row, which is retired (`expired`, `ended_reason` `superseded`) and the
shop's seats follow the purchased tier. A shop's RevenueCat subscription is
never superseded. `other_shop`: the caller
is a member of another shop. A shop that exists and is not the caller's
fails with `42501`.

### `list_invites(profile_id text) returns table (code, expires_at)`

Owner only. The shop's invite codes that are not used and not expired.

### `remove_member(profile_id text, user_id uuid) returns void`

Owner only. Removes a staff member from the shop.

- The owner cannot be removed (`22023`), so a shop always keeps its owner.
- A user who is not a member of that shop is left alone and the call does
  nothing, so a retry is safe. Another shop's members cannot be removed: the
  caller must own the shop named by `profile_id`.
- The removed user's devices lose the shop at their next sync: the sync rules
  pick a user's buckets from `shop_member`, so the shop's bucket is dropped,
  and the device deletes its copy of the shop. Row-level security refuses
  their reads and writes from then on. Their inserts and `record_sale` calls
  fail with `42501`. Their updates and deletes match no row and change
  nothing, so the client checks its membership when one changes no row (see
  `SupabaseConnector`), and keeps the change as refused.

### `revoke_invite(profile_id text, code text) returns void`

Owner only. Deletes an unused invite code of the shop, so nobody can join with
it. Case and surrounding spaces in `code` are ignored.

- A used code fails with `22023`. Remove the member who used it instead.
- A code that is not that shop's, or was already revoked, is left alone and
  the call does nothing.
