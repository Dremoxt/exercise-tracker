# iCloud Sync (CloudKit)

Reps, categories, settings and weekday goals sync between iPhones signed into
the same Apple ID, through the user's private iCloud database. There's no
sign-in screen and nothing leaves Apple's ecosystem: on iPhone, Firebase is
not started at all.

- Sync runs in **production** builds on **iPhone (iOS 15+)**. QA builds and
  the web app stay as they were.
- The app always saves locally first, so it works offline and syncs when
  back online.

## How it works

| Piece | File |
|-------|------|
| Sync logic (Dart) | `lib/services/cloudkit_sync_service.dart` |
| CloudKit bridge (Swift) | `ios/Runner/CloudKitSyncPlugin.swift` |
| Registration | `ios/Runner/AppDelegate.swift` |
| Tests (two simulated phones) | `test/cloudkit_sync_service_test.dart` |

- Each phone uploads **only its own share** of a day's count for each
  category. The count shown is the sum of all phones' shares, capped at the
  day's target. Reps added on two phones while offline are therefore both
  kept.
- Categories, settings and weekday goals use last-write-wins: the newest
  change wins.
- When another phone saves, iCloud sends a silent push and the app fetches
  the change. It also fetches whenever the app comes to the foreground.

### First sync on a phone that already has data

- **Reps:** for a day + category that both iCloud and the phone have, the
  **higher count wins**. Days only the phone has are uploaded. Nothing is
  added twice, so two phones with copies of the same workouts don't double up.
- **Settings, weekday goals and categories:** whatever iCloud already has
  (from the first phone that synced) wins. Categories only this phone has
  are added.

## One-time Xcode setup

You need a paid Apple Developer Program membership for CloudKit.

1. **Add the Swift file to the app.** In Xcode, drag
   `ios/Runner/CloudKitSyncPlugin.swift` into the **Runner** folder in the
   left sidebar, and tick the **Runner** target.
2. **Register it.** In `ios/Runner/AppDelegate.swift`, add this line after
   `GeneratedPluginRegistrant.register(with: self)`:
   ```swift
   CloudKitSyncPlugin.register(with: registrar(forPlugin: "CloudKitSyncPlugin")!)
   ```
3. **Turn on iCloud.** Select the **Runner** target → **Signing &
   Capabilities** → **+ Capability** → **iCloud**. Tick **CloudKit**, then
   under *Containers* click **+** and add `iCloud.<your bundle id>`, for
   example `iCloud.com.yourname.stackrep`.
   Do this step before running: without it, the app crashes the first time it
   talks to iCloud.
4. **+ Capability → Push Notifications.**
5. **+ Capability → Background Modes** → tick **Remote notifications**.
6. Make sure the deployment target is iOS 15 or later (Runner target →
   General → Minimum Deployments). On older iOS versions the app still runs,
   just without sync.

Production builds no longer need any `--dart-define` values on iPhone, so
Xcode's Run and Archive buttons work as they are.

## Testing on two iPhones

Use real iPhones signed into the **same Apple ID** with iCloud on. The
Simulator doesn't receive the silent pushes, so there changes only show up
when you reopen the app.

1. Install the app on both phones and open it on both.
2. Settings → Cloud Sync should say **iCloud Sync is on**.
3. Add a rep on phone A. It should appear on phone B within a few seconds.
4. Put both phones in Airplane Mode, add a rep on each, then turn Airplane
   Mode off and open the app on both. Both reps should be counted on both
   phones.

## Before releasing to the App Store

Debug builds from Xcode use CloudKit's **Development** environment, which
creates the record types automatically. TestFlight and App Store builds use
**Production**, which doesn't. Before submitting:

1. Run the app from Xcode at least once and add a rep, so every record type
   exists (`RepCount`, `Category`, `Settings`, `WeekdayGoals`).
2. Open the CloudKit Console (icloud.developer.apple.com), select the
   container, and choose **Deploy Schema Changes** to Production.

Development and Production data are separate, so reps added in debug builds
won't show up in the App Store version.
