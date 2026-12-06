# Google Drive backup setup

This guide sets up the Google Drive backup of a shop that is kept only on the phone (a trial, read-only, or the one-time license). It is written for someone who has never used Google Cloud.

How it works, in short:

- The owner taps **Settings > Google Drive backup > Connect Google Drive and back up**. Google shows its own screen: choose a Google account, then allow BusyBuddy to use its own folder in that account's Drive. This is not a BusyBuddy login and not a Google sign-in of the app: it only allows Drive access.
- The app asks for one permission (a *scope*): `https://www.googleapis.com/auth/drive.appdata`. It gives the app a hidden folder in the owner's Drive (the *app data folder*). The app cannot see any other file in Drive, and the owner does not see the backup files in the Drive file list. Google classes this scope as **non-sensitive**, so Google does not have to review (verify) the app before it can use it.
- Each backup uploads a compressed copy of the shop database, a small description file (the *manifest*) and the product pictures that are not in Drive yet. The last 2 backups of each shop are kept.
- After the first connection, the app backs up once a day by itself, when the phone is on Wi-Fi and charging. If Google stops giving access without asking the owner (for example, the owner removed BusyBuddy's access in their Google account), Settings shows **Needs attention** and the owner taps **Reconnect and back up**.
- On a new phone, the owner first restores the lifetime license (Settings > License > Restore purchase, see the [licensing setup](licensing-setup.md)), then taps **Restore from Google Drive** on the start screen, before creating a shop. A restore can also be started from Settings > Google Drive backup; it then replaces the data on the phone, after a confirmation.

What you set up, in order:

1. [A Google Cloud project](#1-create-a-google-cloud-project)
2. [The Google Drive API](#2-turn-on-the-google-drive-api)
3. [The consent screen](#3-set-up-the-consent-screen) that Google shows the owner
4. [The SHA-1 fingerprints of your signing keys](#4-find-the-sha-1-fingerprints)
5. [An Android OAuth client for each app and key](#5-create-the-android-oauth-clients)
6. [A test](#6-test-it)
7. [The Play Console data safety form and the privacy policy](#7-play-console-data-safety-and-privacy-policy)

You need no API key, no client secret and no file in the repository. The app finds its Google setup by its package name and the fingerprint of the key it is signed with (see [step 5](#where-does-the-client-id-go)).

## Names used by the app

| What | Value |
|---|---|
| Scope | `https://www.googleapis.com/auth/drive.appdata` |
| Package name, `prd` flavor | `io.github.mrinalsardar.busybuddy` |
| Package name, `qa` flavor | `io.github.mrinalsardar.busybuddy.qa` |
| Package name, `dev` flavor | `io.github.mrinalsardar.busybuddy.dev` |

The package names come from `android/app/build.gradle.kts` (`applicationId` plus each flavor's `applicationIdSuffix`).

## 1. Create a Google Cloud project

A *project* is Google Cloud's container for the app's Google settings. One project serves all three flavors.

1. Go to <https://console.cloud.google.com/> and sign in with the Google account that should own the app's Google setup. Use the same business account as for Google Play if you can.
2. If Google asks, accept the terms of service. You do not need to enter a credit card: the Drive API is free to use for this.
3. At the top of the page, click the project picker (next to the Google Cloud logo), then **New project**.
4. Project name: `BusyBuddy`. Leave *Location* as it is. Click **Create**.
5. Wait for the notification that the project is created, then select it in the project picker. Check that the top bar shows **BusyBuddy** before each of the next steps.

## 2. Turn on the Google Drive API

1. In the search bar at the top, type `Google Drive API` and open it (it is listed under *Marketplace* or *APIs & Services*).
2. Click **Enable**.

Without this, a backup fails with an error that mentions `accessNotConfigured` or "Google Drive API has not been used in project".

## 3. Set up the consent screen

The consent screen is what Google shows the owner the first time: the app's name, logo and what it asks for. Google Cloud calls this area **Google Auth Platform** (older pages call it **OAuth consent screen**).

1. Open the menu (top left, three lines) > **APIs & Services** > **OAuth consent screen**. If the project has no consent screen yet, click **Get started**.
2. **App information**: App name `BusyBuddy`. User support email: your support address (the owner sees it on Google's screen).
3. **Audience**: choose **External** (anyone with a Google account can use it).
4. **Contact information**: your email, for Google's messages about the project.
5. Accept the user data policy and click **Create**.
6. Open **Data access** (in the left menu of Google Auth Platform) > **Add or remove scopes**. Search for `drive.appdata`, tick `.../auth/drive.appdata` ("See, create, and delete its own configuration data in your Google Drive"), click **Update**, then **Save**. It is listed under *Your non-sensitive scopes*. Do not add any other Drive scope: the others are sensitive or restricted and would need Google's review.
7. Open **Branding** and fill in:
   - **App home page**: a page about BusyBuddy (it can be a simple web page or the Play Store listing).
   - **Privacy policy link**: the app's privacy policy (see [step 7](#7-play-console-data-safety-and-privacy-policy)).
   - **Authorized domains**: the domain of those two links (for example `example.com`).
   - **App logo** (optional). With a logo, Google asks for a short *brand verification* before it shows the logo. Without a logo, the screen shows the app name and nothing needs checking. You can add the logo later.
8. Open **Audience**. A new project is in **Testing**: only the Google accounts listed under **Test users** can connect, and Google may end their access after 7 days. Add your own Google account as a test user now, so you can try it.
9. Before the release, click **Publish app** under *Publishing status* to move it to **In production**. Because the app asks only for a non-sensitive scope, Google does not review it before it can be used by everyone. If Google asks you to verify the brand (name, logo, domains), follow its steps; it is a light check, not a security review.

## 4. Find the SHA-1 fingerprints

Every Android app is signed with a key. Google recognises the app by its package name together with the **SHA-1 fingerprint** of that key: a code like `DA:39:A3:EE:5E:6B:4B:0D:32:55:BF:EF:95:60:18:90:AF:D8:07:09`. Different builds are signed with different keys, so you need several fingerprints:

| Build | Signed with | Where to find the SHA-1 |
|---|---|---|
| `flutter run` and debug APKs on your computer | the **debug key** of that computer | `keytool` or `gradlew signingReport`, below |
| Release builds you install yourself (for now, see the note below) | the key in `android/app/build.gradle.kts` | the same commands |
| Builds people install from Google Play | Google's **app signing key** | Play Console, below |
| Builds you upload to Google Play | your **upload key** | Play Console, below |

**The debug key.** Each computer has its own, created by Android Studio or the Android SDK. On the computer you build on, run (on Windows, in PowerShell, the keystore is `$env:USERPROFILE\.android\debug.keystore`):

```
keytool -list -v -keystore ~/.android/debug.keystore -alias androiddebugkey -storepass android -keypass android
```

Copy the line that starts with `SHA1:`. Alternatively, from the project, run `cd android` and then `./gradlew signingReport` (Windows: `gradlew signingReport`) and copy the `SHA1` of each variant. `keytool` comes with Java (Android Studio has it in `jbr/bin`). Another developer's computer, or a CI runner, has a different debug key: add a client for its SHA-1 too (step 5).

**Note:** `android/app/build.gradle.kts` currently signs release builds with the debug key too (`signingConfig = signingConfigs.getByName("debug")`). When a real release key replaces it, add that key's SHA-1 as well.

**Google Play (needs a build in Play).** Once a build is uploaded to Play Console (internal testing is enough, see the [licensing setup](licensing-setup.md#3-create-the-app-and-upload-a-first-build)):

1. In Play Console, open the app > **Test and release** > **App integrity** (older menus: **Setup** > **App signing**).
2. Under **App signing key certificate**, copy the **SHA-1 certificate fingerprint**. This is the key Google signs every Play download with. Without a client for it, the backup works in your own builds but fails for everyone who installs from Play.
3. Under **Upload key certificate**, copy that SHA-1 too, if you ever install an uploaded build outside Play.

## 5. Create the Android OAuth clients

An *OAuth client* tells Google "this package name, signed with this key, is BusyBuddy". You need one Android client per pair of package name and SHA-1.

1. In Google Cloud, open **APIs & Services** > **Credentials** (or Google Auth Platform > **Clients**).
2. Click **Create credentials** > **OAuth client ID** (or **Create client**).
3. Application type: **Android**.
4. Name: something you will recognise, for example `BusyBuddy dev - my laptop debug key`.
5. Package name and SHA-1: one pair from the table below.
6. Click **Create**. Repeat for each pair.

| Client | Package name | SHA-1 |
|---|---|---|
| dev, your computer | `io.github.mrinalsardar.busybuddy.dev` | your debug key |
| qa, your computer | `io.github.mrinalsardar.busybuddy.qa` | your debug key |
| prd, your computer (release builds you install yourself) | `io.github.mrinalsardar.busybuddy` | your debug key (or the release key, once there is one) |
| prd, Google Play | `io.github.mrinalsardar.busybuddy` | Play's app signing key |
| prd, uploaded build installed outside Play (optional) | `io.github.mrinalsardar.busybuddy` | your upload key |

Add rows for other computers or CI runners that build and test the app.

Google may take a few minutes (sometimes longer) before a new client works.

### Where does the client ID go?

Nowhere. Each Android client gets a *client ID* (ending in `.apps.googleusercontent.com`), but the app does not need it: on Android, Google finds the client from the app's package name and signing key. There is no `google-services.json`, no `--dart-define` and no Web client for this feature. (A Web client ID is only needed for a Google *sign-in*, which BusyBuddy does not do.)

## 6. Test it

1. Make sure the Google account you will use is a test user (step 3.8) while the app is in Testing.
2. Run the app on a phone or emulator that has Google Play services and a Google account (an emulator image with *Google Play* or *Google APIs*): `flutter run --flavor dev`.
3. Create a shop (or use one), then open **Settings > Google Drive backup** and tap **Connect Google Drive and back up**.
4. Choose your account and allow access. Settings then shows the last backup's time and size.
5. To try a restore: uninstall the app, install it again, and tap **Restore from Google Drive** on the start screen.

If it does not work:

- **Google's screen closes at once, or the app says access was not allowed, without you cancelling:** the package name or SHA-1 of the build does not match any Android client. Check which flavor you built and which key signed it (step 4), and that the client exists (step 5). Wait a few minutes after creating a client.
- **"Access blocked: BusyBuddy has not completed the Google verification process"** or **"app is being tested"**: the app is in Testing and the account is not a test user. Add it (step 3.8), or publish the app (step 3.9).
- **An error about `accessNotConfigured` or the Drive API not being enabled:** do step 2.
- **Settings shows "Needs attention"** after some days in Testing: Google may end a test user's access after 7 days. Tap **Reconnect and back up**. This limit does not apply in production.

The owner can see and remove BusyBuddy's access at <https://myaccount.google.com/connections>. To delete the backups themselves: in Google Drive on the web, **Settings** (gear) > **Manage apps** > **BusyBuddy** > **Options** > **Delete hidden app data**.

## 7. Play Console data safety and privacy policy

Google Play asks every app what user data it collects and shares (**App content** > **Data safety**). The backup sends the shop's data (products, stock, sales, customers' names, phone numbers and emails, suppliers, expenses, product pictures) to the owner's own Google Drive, over HTTPS. It never reaches a BusyBuddy server, and the developer cannot read it.

- Read Google's current guidance on what counts as data *collected* when it leaves the device for a service the user chose (<https://support.google.com/googleplay/android-developer/answer/10787469>), and answer the form for the backup accordingly. If in doubt, declare it: under-declaring is what Google acts against.
- If you declare it: data is encrypted in transit (yes); users can ask for the data to be deleted (they delete it themselves, see the end of step 6); the purpose is *App functionality* (backup).
- The **privacy policy** (linked from the consent screen and the Play listing) must say: what is backed up, that it goes to the user's own Google Drive in a hidden app folder, that only the `drive.appdata` scope is used, that the developer has no access to it, how to delete it, and that use of Google data follows the [Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy), including its Limited Use requirements.

## Notes for developers

- **Android Auto Backup** stays off for the shop data: `android/app/src/main/res/xml/backup_rules.xml` and `data_extraction_rules.xml` exclude `busybuddy.db*` and `product_images/`, so a reinstall never brings back an old copy behind the app's back. The Drive backup does not depend on Auto Backup and does not conflict with it: its link to the Google account is a table in the database (excluded with it), and its temporary snapshot files are in the app's cache directory, which Auto Backup never includes.
- **What a backup holds:** a `VACUUM INTO` copy of the open database, so it includes the PowerSync upload queue (`ps_crud`, `ps_updated_rows`) and the local-only tables. The queue is what would later carry the shop to a subscription account, so it must not be lost.
- **What a restore does not trust:** the restored license row. The phone keeps its own license kind and purchase (the app checks the purchase with Google Play at startup), and the earlier trial start of the two, so a restore never extends a trial. The Drive link becomes the account the restore came from. A backup of an account database (an account owns the data, the license is a subscription or staff, or it has synced) is never restored onto a local device.
- **Code:** `lib/core/backup/` (`drive_backup.dart` the backup and restore, `backup_drive.dart` the Drive and Google calls, `backup_schedule.dart` the daily run). Tests use a fake Drive (`test/drive_backup_test.dart`); no test calls Google.
- **Background runs and Google access:** the daily run asks Google for a token for the linked account without any screen. Google gives one as long as the owner's earlier consent stands. Whether that also holds on every Android version and Play services release in a background job could not be checked from the documentation alone; check it on a real phone after the setup above (connect, then wait for or force the daily run, see below). If it fails, Settings shows *Needs attention* and nothing else breaks.
- The daily run is an Android WorkManager periodic task (`busybuddy-daily-drive-backup`); Android picks the exact time once its conditions hold. To inspect or trigger it on a test phone, see Android's [WorkManager debugging guide](https://developer.android.com/develop/background-work/background-tasks/testing/persistent/debug).
