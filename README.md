# Keep Awake Lock

A small macOS menu-bar utility. It prevents display sleep as soon as it launches; choose **Stop keeping awake** to turn that off. **Gently nudge cursor while active** (on by default) moves the pointer by two pixels every 45 seconds. After the selected delay it shows a lock-style overlay (nudging continues while the overlay is visible); clicking the overlay dismisses it and locks the Mac with the real macOS lock screen. Keep-awake stays on, and the overlay returns after the next delay.

The overlay is not a secure login screen and does not collect input. It is a visual cue; the actual lock is performed by macOS. The lock uses `SACLockScreenImmediate`, a private call in `login.framework` (the old `CGSession -suspend` command no longer ships with macOS); if that call is unavailable it falls back to `pmset displaysleepnow`, which locks only when a password is required immediately after display sleep. Cursor nudging is on by default, can be turned off in the menu, and keeps running while the overlay is showing. Each nudge is a real mouse-move event, so it resets the system idle timer; that needs the Accessibility permission (System Settings > Privacy & Security > Accessibility). macOS asks for it on first launch, and the menu shows a reminder until it is granted. Without the permission the pointer still moves, but the Mac does not count it as activity.

## Run

Requires macOS 14 or later and Swift 6:

```sh
swift run
```

Use the sun icon in the menu bar to enable/disable the assertion and choose a delay. Changing the delay restarts the countdown with the new value; **Never** keeps the Mac awake without showing the overlay automatically (**Show lock-style screen now** still works).

## Build the app

```sh
./build-app.sh            # writes dist/KeepAwakeLock.app and dist/KeepAwakeLock-macOS-arm64.zip
```

Copy `KeepAwakeLock.app` to `/Applications`. The build is ad-hoc signed by default, so macOS asks for the Accessibility permission again after each rebuild. To keep it, sign with your own certificate: `SIGN_IDENTITY="<certificate name or SHA-1>" ./build-app.sh`.

## Updates

Published copies check `http://192.168.200.32:8080/` shortly after launch and every six hours, and install a later build by themselves: the app reopens with the same settings, and waits if the lock-style screen is showing. Turn this off with **Update automatically**, or use **Check for updates now**. macOS asks once for the Local Network permission, which checking needs. The server is plain HTTP, so an update is installed only if it is signed by the developer's team. Ad-hoc and `swift run` builds do not update.

To publish, raise `CFBundleVersion` in `Info.plist` and run `./publish.sh`.

## License

MIT, see [LICENSE](LICENSE).

The app registers itself as a login item the first time it runs from an Applications folder, so it starts at login. Use **Launch at login** in the menu (or System Settings > General > Login Items) to turn that off.
