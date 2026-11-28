GramifyNotifications 0.0.4 ECO — experimental source only

Replace Tweak.m and control in your existing Theos GitHub project. Keep the known-good SDK 10.3, armv7, deployment 9.0.
On the phone, back up /Applications/Shutter.app/Info.plist and add UIBackgroundModes (Array) containing the String fetch; retain SBAppUsesLocalNotifications=YES. If the array already exists, append fetch rather than replacing it. Respring, open Gramify, verify Background App Refresh is enabled for the system and app if listed.
The original 3-minute realtime window remains. Later iOS may wake the app for an inbox refresh; 300 seconds is a requested minimum, NOT a timer or guarantee. On iOS 9 jailbreak system-installed apps may not be scheduled at all. The new fetch covers the latest message of up to 20 inbox threads, not all messages; it skips old/read/own items and cannot guarantee delivery.
Log: ECO registered; ECO fetch started by iOS; ECO fetch completed; ECO fetch failed or timed out. No message bodies or credentials in logs. No always-on assertions, no audio/GPS tricks, no external service. No measured battery impact and no device/compile testing.
Rollback: reinstall 0.0.3, remove only fetch from UIBackgroundModes if you added it, respring. Keep SBAppUsesLocalNotifications=YES.
