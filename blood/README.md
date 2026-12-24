# JioJoin Blood

A Metal phone for Apple silicon running macOS 15 or later. Blood owns the window, call state, device selection, gateway discovery, Keychain access and local history. The same native engine as Desktop handles SIP, media and CoreAudio.

<img src="../docs/screenshots/blood-dialpad.png" width="48%" alt="Dialpad in simulation mode"> <img src="../docs/screenshots/blood-waiting.png" width="48%" alt="Second call waiting in simulation mode">

## Use an existing Desktop sign-in

1. Download the Desktop DMG and Blood ZIP from the **same** [release](https://github.com/Pruthvirajcodes/jiojoin-desktop/releases). Drag both apps into Applications. Leave Blood closed.
2. Open Desktop and sign in if necessary. Select **JioJoin → Copy sign-in to JioJoin Blood…** and confirm. Allow Keychain access if prompted. This overwrites any existing Blood sign-in.
3. Disable Desktop’s launch at login and quit it with Command-Q. Open JioJoin Blood. Wait for **Connected** before calling. Add Blood to Login Items in System Settings if desired.

Desktop verifies the release executable’s SHA-256 digest and sends the existing device identifier over a private pipe. Blood stores it in Keychain. No additional pairing slot is needed. Signing out with slot removal in Desktop revokes that shared identity. Blood has no OTP screen. Run one client at a time.

A macOS update or new ad-hoc build may prompt for Keychain access again. Run `"/Applications/JioJoin Blood.app/Contents/MacOS/JioJoin" --check-sign-in` to check the saved identifier before quitting the old client. Exit 0 means it is readable. This check never opens a line.

The first run imports Desktop’s audio preferences. The last 100 calls and device choices live in `~/Library/Application Support/JioJoin Blood/state.json`. Treat that file as private. Selecting a recent call fills the field. Only **Call** starts dialing. The gateway must be reachable over local IPv4 and match the pinned public key. Router firmware with a different key may be unsupported.

## Logs and diagnostics

Structured, privacy-redacted app and engine logs (`app`, `router`, `line`, `audio`, `call`, and `jiojoin-engine` PJSIP/CoreAudio diagnostics) are written to `~/Library/Logs/JioJoin Blood/app.log` (mode `0600`, rotated at 1 MiB to `app.log.1`). Phone numbers, SIP usernames, device IDs, UUIDs, regional IMS domains, IPv6 addresses, home paths, and secrets are scrubbed before hitting disk or the UI. Open **Diagnostics** in the sidebar to inspect live router/audio state and recent logs, reveal `app.log` in Finder, or save a shareable redacted diagnostics report.

## Build and test

Install Blood 0.0.19. From the repository root run `bun run engine:build`, then run these commands.

```sh
cd blood
blood pkg fetch
blood check
blood test --show-output
blood lint app/*.blood core/*.blood
sh scripts/check-models.sh
sh scripts/build-mac.sh
"./JioJoin Blood.app/Contents/MacOS/JioJoin" --simulate
```

The simulator uses fixture calls and runs without the engine, account or router. For local builds run `JIOJOIN_BLOOD_SHA256="$(shasum -a 256 'blood/JioJoin Blood.app/Contents/MacOS/JioJoin' | cut -d' ' -f1)" bun run package:mac` from the root to enable the matching Desktop transfer menu. Release CI sets this value automatically.

The finite models cover dialog ownership, routing decisions and line recovery. Mutation checks exercise the invariants. Hardware behavior, carrier interoperability and audible speech need separate tests. On Debian 13 x86-64 use `sh scripts/test-debian.sh` for the headless suite.
