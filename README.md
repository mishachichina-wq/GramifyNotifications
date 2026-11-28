# GramifyNotifications 0.0.5 — daemon stage 1

For Gramify 0.3.21, rootful jailbroken iOS 9 on iPhone SE (arm64 SpringBoard, armv7 Shutter). Source only, not compiled or tested on iOS. The normal Direct path is based on the working 0.0.3, with a persistent, account-scoped sender name cache (max 1024 entries, batched writes; no credentials or message text in the cache). The failed ECO background-fetch code is removed. Real Direct notifications still stop at the normal background expiry.

## Build
Replace the files in the root of the existing GitHub repository; also upload the `layout` folder with its nested LaunchDaemons plist. Keep the existing `.github/workflows/build.yml`. The Makefile keeps the proven iOS 10.3 SDK with iOS 9.0 deployment and builds the app tweak for armv7 and the bridge and test tool for arm64. Run the existing workflow.

## Device test
1. Install the resulting DEB over 0.0.4 and respring (do not reboot a tethered downgrade). Keep SBAppUsesLocalNotifications=YES in Shutter's Info.plist. UIBackgroundModes=fetch is not used by this release; remove only the fetch entry if it was added for 0.0.4.
2. Open Gramify, load Direct, and let a real Direct notification arrive while Gramify is backgrounded; this also gives the bridge a chance to observe the existing BBServer. Then force-close Gramify.
3. In a root terminal or root SSH session, run:

   ```sh
   launchctl load /Library/LaunchDaemons/com.gramifynotifications.stage1.plist
   launchctl start com.gramifynotifications.stage1
   ```

   Lock the screen. The job starts an unprivileged mobile-user process, waits 30 seconds of available runtime, posts one fixed local test event, then exits. No KeepAlive, RunAtLoad, recurring timer, power assertion, network connection or Instagram session access. Deep sleep can defer this timer or delivery. A test message should read `Daemon test 0.0.5 — Gramify is closed` if the private SpringBoard bridge works. It is not a real Instagram notification and tests only the independent delivery path. Sound and badges are not tested by this probe.
4. Logs: `/var/mobile/GramifyDaemon.log`, `/var/mobile/GramifyBridge.log`, and `/var/mobile/GramifyNotifications.log`. If BBServer is unavailable, the bridge logs the failure instead of guessing. If the device is stable but the first test did not show, send one normal Direct notification with Gramify open then backgrounded, force-close Gramify again and retry the launchctl start command.
5. After the test, run `launchctl unload /Library/LaunchDaemons/com.gramifynotifications.stage1.plist`. Unload before uninstalling or downgrading. If the bridge causes a SpringBoard crash or Safe Mode, uninstall GramifyNotifications or remove only GramifyBridge.dylib and GramifyBridge.plist via SSH and respring. Keep the working 0.0.3 DEB for recovery.

## Limitations
This is stage 1 only: it does not implement a standalone Instagram MQTT/TLS client, account authorization, reconnect, or sleep/wake keepalives. The bridge calls private BulletinBoard APIs and is not guaranteed to work on iOS 9.3. The test is explicitly requested and uses only a fixed message; it does not establish that all user notification preferences are honored by this bridge. Do not enable automatic scheduling or network handling until these are validated. Actual battery impact is unmeasured. Do not copy session secrets into source files, logs, or a public GitHub repository.

References for design: https://theapplewiki.com/wiki/Dev:BulletinBoard.framework and https://github.com/ObscureMosquito/Skyglow-Notifications-Client (architecture reference only, no code copied).
