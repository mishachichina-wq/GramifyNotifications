# GramifyNotifications 0.0.1 (experimental source)

For Gramify 0.3.21, bundle com.samcejko.shutter, 32-bit armv7, iOS 9, rootful MobileSubstrate. The original app is not patched or replaced. Source only: the current environment lacks an armv7 Mach-O linker and Apple SDK; no signed dylib or installable DEB is included. No device testing has been done.

## Build
Use Theos with a toolchain supporting armv7, iOS 9.3 SDK (or override TARGET with 9.2 if that SDK is installed), and ldid. Modern macOS Xcode alone may lack armv7. See https://theos.dev/docs/installation-linux and https://github.com/tpoechtrager/cctools-port. From this folder:

```
make clean package FINALPACKAGE=1
```

The result will be under packages/ if compilation succeeds. Check that the dylib is armv7 and the package architecture is iphoneos-arm. A draft GitHub Actions workflow is provided as an alternate build path; it has not been run and may need a legacy linker or SDK configuration change. Do not install a package that fails to link/sign.

## Test on device
1. Install the newly built DEB with Filza or Cydia. Quit and reopen Gramify (do not reboot a tethered device).
2. Accept notifications. Go to Settings > Notifications > Gramify and enable Lock Screen and sounds if listed.
3. While Gramify is logged in, go Home and lock the phone. Send a new Direct from another account after 10–20 seconds. Repeat after 60 seconds and 5 minutes.
4. Check whether a notification arrives, its badge and text. Own messages and video-call/action events are intentionally skipped. Name is shown only when supplied in the event.
5. If it does not work, inspect device syslog for [GramifyNotifications] lines (e.g. idevicesyslog over USB), without posting unrelated private logs. No message content is logged by the tweak.
6. Remove GramifyNotifications through Cydia to undo; close and reopen Gramify. No replacement app files or persistent daemons are installed.

## Limits
Uses an ordinary UIKit background task, which iOS may expire after a short time and may suspend sooner. This is not Apple Push Notification Service and cannot receive after termination, reboot, or when suspended. Long-term background operation requires a separate, tested approach. Uses a bounded in-memory deduplication set, and only handles live add events with a known sender and ID; payload schema and all permissions must be tested. The unread badge is updated on realtime item and unread-change events; full read/reset sync and reliable sender-name lookup have not been tested. Default notification preview contains message text when available; iOS lock-screen settings govern visibility. No vibration override or call alerts implemented.
