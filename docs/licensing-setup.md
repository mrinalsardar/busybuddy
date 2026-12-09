# Licensing setup: Google Play and RevenueCat

This guide sets up the one-time (lifetime) license, so that a shop owner can buy it in the app after the free trial. It is written for someone who has never set up Google Play billing.

The monthly subscription builds on this guide: after steps 1 to 3, 5 and 6 here, continue with [subscription-setup.md](subscription-setup.md).

How it works, in short:

- The owner pays once through **Google Play**. There is no BusyBuddy account and no sign-in. The purchase belongs to the Google account that is signed in to Google Play on the phone.
- **RevenueCat** sits between the app and Google Play. It checks each purchase with Google and tells the app whether the license (the *entitlement*) is active. The app talks only to RevenueCat's SDK (`purchases_flutter`).
- On a new phone, the owner signs in to Google Play with the same Google account and taps **Restore purchase** (Settings > License).
- A purchase works on every phone of the same Google account. The license is meant for one device, but this is not enforced (honour system).

What you set up, in order:

1. [A Google Play developer account](#1-create-a-google-play-developer-account)
2. [A payments profile](#2-set-up-the-payments-profile), so Google can pay you
3. [The app in Play Console, with a first build on internal testing](#3-create-the-app-and-upload-a-first-build)
4. [The in-app product](#4-create-the-in-app-product)
5. [License testers](#5-add-license-testers), who can buy without being charged
6. [A RevenueCat project, app, entitlement and offering](#6-set-up-revenuecat)
7. [The SDK key in the build](#7-put-the-sdk-key-in-the-build)
8. [A test purchase](#8-test-a-purchase)

Steps marked **needs a build in Play** cannot be finished until a build of the app has been uploaded to Play Console (internal testing is enough, see step 3). Nothing has to be published to the public.

## Names used by the app

These values are in the code (`lib/core/billing/billing.dart`). Use them exactly as written. If you want different ones, change the constants in the code too.

| What | Value | Where you type it |
|---|---|---|
| Product ID | `busybuddy_lifetime` | Play Console (step 4), RevenueCat (step 6) |
| Entitlement identifier | `lifetime` | RevenueCat (step 6) |
| Application ID (package name) | `io.github.mrinalsardar.busybuddy` | Play Console (step 3), RevenueCat (step 6) |

The price is **not** in the code. You set it in Play Console, and the app shows the price that Google Play returns, in the buyer's currency.

## 1. Create a Google Play developer account

1. Go to <https://play.google.com/console/signup> and sign in with the Google account that should own the app. Use an account you will keep. A separate account just for the business is a good idea.
2. Choose the account type:
   - **Yourself** (personal account), or
   - **An organization or business**. This needs a D-U-N-S number for the business.
3. Pay the one-time registration fee (US$25 at the time of writing).
4. Complete identity verification. Google may ask for an ID document, and for an organization, business documents. This can take a few days.
5. Verify the contact email and phone number when asked.

**Important for a new personal account:** Google requires new personal accounts to run a *closed test* with at least 12 testers for at least 14 days before the app can be published to everyone (production). Internal testing (used in this guide) does not have this rule, so you can build and test billing right away. Plan the closed test before your launch date. Check Play Console's dashboard for the current requirement.

## 2. Set up the payments profile

Google needs a payments profile (a *merchant account*) before you can sell anything.

1. In Play Console, open **Settings** (the gear in the left menu, at the account level, not inside an app) > **Payments profile**.
2. Choose **Create payments profile** and fill in the legal name, address and contact details. These appear on buyers' receipts.
3. Add a bank account for payouts and complete any tax information Google asks for for your country. Google may make a small test deposit to confirm the bank account.

Until the payments profile is complete, the **Monetize** pages of your app show a message asking you to set it up, and you cannot create products.

## 3. Create the app and upload a first build

**Needs a build in Play.** Google only lets you create in-app products after a build that uses Google Play Billing has been uploaded. The app's build includes it already (RevenueCat's SDK adds the `com.android.vending.BILLING` permission).

### Create the app

1. In Play Console, choose **Create app**.
2. Enter the app name (BusyBuddy), default language, **App** (not game), **Free** (the app is free to download; the license is an in-app purchase), and accept the declarations.
3. Work through the **Dashboard** tasks under *Set up your app* as far as Google requires for internal testing (app access, ads, content rating, target audience, data safety and so on). Most can be completed later, before you publish to production.

### Build the app

Purchases only work in a build whose application ID matches the app in Play Console. That is the `prd` flavor (`io.github.mrinalsardar.busybuddy`). The `dev` and `qa` flavors have other application IDs (`.dev`, `.qa`), so Google Play does not find the product for them unless you create separate Play apps for them too.

1. Set up release signing for the app if you have not already. Play Console offers **Play App Signing**: you upload with your own *upload key*, and Google signs the copies it delivers. See Flutter's guide <https://docs.flutter.dev/deployment/android#sign-the-app>.
2. Build the app bundle (the SDK key can be added later, in step 7; the first upload works without it):

   ```
   flutter build appbundle --release --flavor prd --dart-define-from-file=env/prd.json
   ```

   The file is `build/app/outputs/bundle/prdRelease/app-prd-release.aab`.

### Upload it to internal testing

1. In the app, open **Test and release** > **Testing** > **Internal testing**.
2. Choose **Create new release**, upload the `.aab` file, add a release name and notes, and **Save**, then **Review release** > **Start rollout to Internal testing**.
3. On the **Testers** tab, create an email list with your own Google account and any other testers, and save.
4. Copy the **opt-in link** (*Join on the web*) from the Testers tab. Open it on the phone, signed in with a tester account, and accept. Then install the app from the Play Store link on that page.

Each new upload needs a higher version code. Raise the number after the `+` in `version:` in `pubspec.yaml` (for example `1.0.0+2`).

## 4. Create the in-app product

**Needs a build in Play** (step 3).

1. In the app, open **Monetize with Play** > **Products** > **One-time products**.
2. Choose **Create one-time product**.
3. **Product ID:** `busybuddy_lifetime`. This cannot be changed later, and it can never be reused, even if you delete the product.
4. **Name** and **Description:** what buyers see in the Google Play purchase sheet, for example *BusyBuddy lifetime license* and *Use BusyBuddy on this phone with no time limit.*
5. Add a **purchase option** of type **Buy** (Play Console may create one for you). Set the **price** in your currency. Google converts it into the other countries' currencies; you can adjust each one.
6. Save, and make sure both the product and its purchase option are **Active**.

The product is *non-consumable*: each Google account buys it once and keeps it. RevenueCat handles this (it never "consumes" the purchase when you mark it non-consumable in step 6).

## 5. Add license testers

License testers can buy the product with test payment methods, without being charged.

1. Go back to the account level (leave the app), open **Settings** > **License testing**.
2. Add the Google accounts of the testers (your own, too), and save. These must be the accounts signed in to the Play Store on the test phones.
3. The testers must also have joined the internal test (step 3).

When a license tester buys, the Google Play purchase sheet shows test cards, for example:

- **Test card, always approves**: the purchase completes.
- **Test card, always declines**: the purchase fails.
- **Slow test card, approves after a few minutes**: the payment is *pending* first. Use it to check that the app unlocks nothing until the payment completes.

Changes to license testers can take a little while to apply.

## 6. Set up RevenueCat

RevenueCat's free plan is enough to start. Check its current pricing at <https://www.revenuecat.com/pricing>.

### Create the project and the app

1. Sign up at <https://app.revenuecat.com>.
2. Create a **project** called BusyBuddy.
3. In the project, add an app: **Google Play Store**. Enter the package name `io.github.mrinalsardar.busybuddy`.

### Give RevenueCat access to Google Play

RevenueCat needs a Google *service account* to check purchases with Google. RevenueCat's guide shows each screen: <https://www.revenuecat.com/docs/service-credentials/creating-play-service-credentials>. In short:

1. In the Google Cloud Console (<https://console.cloud.google.com>), create a project (or use one), and enable the **Google Play Android Developer API** and the **Google Play Developer Reporting API**.
2. Create a **service account** in that project and create a **JSON key** for it. Download the JSON file. Keep it private; never commit it.
3. In Play Console, at the account level, open **Users and permissions** > **Invite new users**, enter the service account's email address, and give it these app permissions: **View app information and download bulk reports**, **View financial data, orders and cancellation survey responses**, and **Manage orders and subscriptions**. Send the invitation.
4. In RevenueCat, open the Google Play app's settings and upload the JSON file under **Service account credentials JSON**.

It can take up to 36 hours before Google accepts the new credentials. Until then RevenueCat shows an error for them and purchases may fail to validate. This is normal; wait and check again.

### Turn on real-time notifications (recommended)

These tell RevenueCat at once about refunds and other changes, instead of later.

1. In RevenueCat, in the Google Play app's settings, find **Google developer notifications** and follow the steps to connect a Google Cloud Pub/Sub topic. RevenueCat shows the topic name.
2. In Play Console, open the app > **Monetize with Play** > **Monetization setup**, paste the topic name under **Real-time developer notifications**, and save. Use **Send test notification** to check it.

### Import the product

**Needs a build in Play** (the product from step 4 must exist).

1. In RevenueCat, open **Product catalog** > **Products** > **New** (or **Import**) for the Google Play app.
2. Choose `busybuddy_lifetime`, and mark it as a **non-consumable** if RevenueCat asks for the type.

### Create the entitlement

1. Open **Product catalog** > **Entitlements** > **New**.
2. **Identifier:** `lifetime`. The description can be *Lifetime license*.
3. Open the entitlement and **Attach** the product `busybuddy_lifetime`.

### Create the offering

1. Open **Product catalog** > **Offerings** > **New**. Identifier: `default`, description: *Lifetime license*.
2. In the offering, add a **package** with the identifier **Lifetime** (`$rc_lifetime`), and choose the product `busybuddy_lifetime` for Google Play.
3. Make sure this offering is the **current** (default) offering.

The app looks for the lifetime package in the current offering, and asks Google Play for `busybuddy_lifetime` directly if the offering does not list it.

### Restore behavior

Leave **Project settings** > **Restore behavior** at its default, **Transfer to new App User ID**. The app uses RevenueCat's anonymous user ids (one per install, no sign-in), and a restore on a new phone moves the purchase to that install. The old phone keeps its license: the app only takes a license away when RevenueCat reports the entitlement as *inactive*, such as after a refund.

### Get the SDK key

1. Open **Project settings** > **API keys**.
2. Copy the **public app-specific API key** of the Google Play app. It starts with `goog_`.

This key is public: it is meant to be built into the app. Do not use a *secret* key (starting with `sk_`) in the app.

## 7. Put the SDK key in the build

The app reads the key at build time from `REVENUECAT_API_KEY`, in the same `env/<env>.json` file as the backend values (see the README's *Backend configuration*). Git ignores these files; only `env/example.json` is committed, with the key left empty.

1. Add the key to `env/prd.json`:

   ```json
   {
     "SUPABASE_URL": "...",
     "SUPABASE_ANON_KEY": "...",
     "POWERSYNC_URL": "...",
     "REVENUECAT_API_KEY": "goog_..."
   }
   ```

2. Raise the version code in `pubspec.yaml`, build again, and upload the new bundle to internal testing (step 3):

   ```
   flutter build appbundle --release --flavor prd --dart-define-from-file=env/prd.json
   ```

Without the key (empty or missing), or on a platform other than Android, the License screen shows the lifetime license as *not available* and everything else works as before.

## 8. Test a purchase

**Needs a build in Play** with the key (step 7), installed from the internal testing link, on a phone signed in to Google Play with a license tester account.

1. Open the app. During the trial or after it, go to **Settings** > **License**. *Buy lifetime license* shows the price from Google Play. If it says the price could not be loaded, check that the product is active (step 4), imported and in the current offering (step 6), and that the phone has a connection. New products can take a few hours to appear.
2. Tap **Buy lifetime license**, choose **Test card, always approves**, and confirm. The License screen shows *One-time license*, and the app is writable even after the trial.
3. **Pending:** on a second test account (or after a refund), buy with **Slow test card, approves after a few minutes**. The app says the payment is pending and stays as it was. When the payment completes, the license unlocks by itself while the app is open, or at the next start.
4. **Cancel:** open the purchase sheet and close it. The app says nothing was charged.
5. **Restore:** uninstall the app (or use another phone with the same Google account), install it again from the testing link, and tap **Restore purchase**. The license unlocks without paying again.
6. **Refund:** in Play Console, open **Order management**, find the test order, and choose **Refund** with **Remove entitlement** (or refund it from the customer's page in RevenueCat). RevenueCat can take up to a day to see a refund made in Play Console; refunds made in RevenueCat apply at once. At its next start after RevenueCat reports the entitlement inactive, the app goes back to its trial, so a device whose trial has ended becomes read-only again. Try this once with a test order before launch, to confirm RevenueCat reports the refunded license as inactive.

RevenueCat's dashboard (**Customers**) lists each test purchase, which helps when something does not work.

## Troubleshooting

| What you see | Likely cause |
|---|---|
| *Not available in this version of the app* | The build has no `REVENUECAT_API_KEY`, or it is not Android. |
| *Could not load the price from Google Play* | The product is not active or not in the current offering, the app was not installed from Play with the `prd` application ID, or there is no connection. |
| The purchase sheet says the item is not available | The tester account has not joined the internal test, or is not signed in to the Play Store on the phone. |
| A purchase completes but RevenueCat shows a credentials error | The service account credentials are not active yet (up to 36 hours) or lack a permission (step 6). |
| *No lifetime license was found* on restore | The Play Store on the phone uses a different Google account than the one that bought it. |
