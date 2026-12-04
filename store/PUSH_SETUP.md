# BellForge push notifications: one-time setup (about 20 minutes)

Push sends "Tony challenged you", friend requests, "accepted your request" and "joined your challenge"
to phones even when BellForge is closed. Daily reminders and the icon badge work without any of this.

Never paste the .p8 file, the Firebase service account file or the webhook secret into chat or the repo.
They only go into the Supabase dashboard.

## 1. Supabase database (2 min)
1. Supabase > SQL Editor > New query.
2. Paste all of `supabase/migrate-1.0.25.sql` > Run.
3. The result shows one value, `push_webhook_secret`. Keep the tab open; you paste it in step 4.

## 2. Firebase, for Android (5 min)
You can use the Firebase project you already have. You don't need a new one.
1. Go to https://console.firebase.google.com and open your existing project.
2. Gear icon > **Project settings** > **General** > **Your apps** > **Add app** > Android.
   - Android package name: `com.quants.bellforge`
   - Register app > **Download google-services.json**.
   - Move that file to `C:\Users\Brigs LLC\Bellforge-App\android\app\google-services.json`.
     (It is in .gitignore, so it stays on your PC. Release builds stop with a clear message if it is missing.)
   - Skip the remaining "add SDK" steps; Capacitor already does them.
3. The push function needs that project's service account key (a .json file). If you already have one for this
   project from your other apps, reuse it. If not: **Project settings** > **Service accounts** > **Generate new private key**.
   Keep it out of the repo.

## 3. Apple, for iOS (5 min)
If you already have an APNs key (.p8) from your other apps, reuse it with its Key ID and skip to step 2.
It works for every app on your team, unless it was limited to one app or to Sandbox only when it was made.
To make a new one instead:
1. https://developer.apple.com/account > **Certificates, IDs & Profiles** > **Keys** > **+**.
   - Key name: `BellForge Push`. Tick **Apple Push Notifications service (APNs)**. If asked, choose **Sandbox & Production**.
   - Continue > Register > **Download** the `AuthKey_XXXXXXXXXX.p8` file (Apple lets you download it only once).
   - Note the **Key ID** (10 characters) shown on that page.
   - Your **Team ID** is in the top right of the developer site (also under Membership).
2. **Identifiers** > `com.quants.bellforge` > tick **Push Notifications** > Save > Confirm.

## 4. Supabase push function (5 min)
1. Supabase > **Edge Functions** > **Deploy a new function** > **Via Editor**.
   - Name it exactly `push`.
   - Replace the sample code with all of `supabase/functions/push/index.ts` > **Deploy function**.
2. Open the `push` function > **Details** (or Settings) > turn **Enforce JWT verification** (Verify JWT) **off** > Save.
   The function checks its own secret instead, because the database calls it, not a signed-in user.
3. Edge Functions > **Secrets** > add each name and value:

| Name | Value |
|---|---|
| `PUSH_WEBHOOK_SECRET` | the value from step 1 |
| `FCM_SERVICE_ACCOUNT` | open the Firebase service account .json in Notepad, copy everything |
| `APNS_KEY` | open the .p8 in Notepad, copy everything including the BEGIN and END lines |
| `APNS_KEY_ID` | the 10-character Key ID |
| `APNS_TEAM_ID` | your 10-character Team ID |

## 5. Build 1.0.25
In PowerShell, one line at a time:
```
cd "C:\Users\Brigs LLC\Bellforge-App"
npm install
npx cap sync
```
Commit `package.json` and `package-lock.json` with the rest (the iOS workflow runs `npm ci`, which needs the lock file).

- **Android:** build the signed AAB in Android Studio as usual (version code 26).
- **iOS:** GitHub > Actions > iOS Build + TestFlight > Run workflow.
  - The **first time only**, tick **refresh_profile**, so the signing profile includes push.
  - Leave **push_enabled** ticked. (Untick it only to build without push.)

## 6. Test
1. On two phones with 1.0.25, sign in as two accounts and tap **Turn on** on the Today card (or Settings > Notifications).
2. From phone A, send phone B a friend request. Phone B should get a notification within a few seconds, even with the app closed.
3. Accept it on B. A gets "accepted your friend request". Then challenge B from A.

If nothing arrives: Supabase > Edge Functions > `push` > **Logs** shows each send and Apple's or Google's reply.
"forbidden" means the PUSH_WEBHOOK_SECRET doesn't match step 1. No log lines at all means the SQL from step 1 didn't run.
