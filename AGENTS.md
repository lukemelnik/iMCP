# AGENTS.md

Delivery: direct-to-main

This is the owner's fork of [mattt/iMCP](https://github.com/mattt/iMCP) (`upstream`), built and signed for the owner's own Macs.
`origin` is `lukemelnik/iMCP`. The goal is full control of Mail through iMCP, so agents don't need separate AppleScript.

## Fork rules

- Keep fork-only changes small and separate from feature work, so `git merge upstream/main` stays easy.
  The fork-only changes are: the bundle id `com.lukemelnik.iMCP`, team `YZ342Q7QF3` and the app's provisioning profile name
  (`CLI/LocalSocket.swift`, `Shared/Home/HomeHelperPairing.swift`, the project file and the tests that pin them),
  automatic update checks off in `App/Info.plist`, the `Makefile` and this file.
- Write feature work so it could go upstream later. Don't send pull requests to mattt until the owner decides to.

## Backlog

`BACKLOG.md` lists known gaps that nobody has picked up. This repo is public: keep personal details out of it.

## Commands

```sh
make build    # signed Release build into .build/DerivedData
make run      # build, install to /Applications/iMCP.app, launch
make update   # git pull --ff-only, then run
make test     # unit tests (unsigned Debug)
```

## Things that will bite

- The app is signed with the Mac App Development profile "iMCP Fork Mac Development" (App ID `com.lukemelnik.iMCP`).
  Without a profile macOS refuses keychain writes (-34018), so iMCP can't save trusted clients.
  The profile lists each Mac by its Provisioning UDID (`system_profiler SPHardwareDataType`, not the Hardware UUID);
  to add a Mac, register it and regenerate the profile with `asc`, and install it in
  `~/Library/Developer/Xcode/UserData/Provisioning Profiles` on that Mac. A Mac without it fails `make build`
  and keeps the installed app.
- WeatherKit can't be enabled on the App ID through the App Store Connect API, so the build leaves it out
  and the weather tool fails. The Home helper is not built either (it needs its own profile).
- Permissions are tied to the bundle id and signature: Calendar, Reminders, Contacts, the Mail and Messages folders
  and client approvals are granted to this build separately from the official app.
- Known test failures that also fail on upstream main in this environment: `ClientCredentialsTests.testServicesNote`,
  `HomeHelperLocatorTests`, `HomeHelperPairingTests` (helper not built; test bundle can't read `Info.plist`).
- The socket path must fit in 104 bytes; the longer bundle id leaves room for user names up to 27 characters.
