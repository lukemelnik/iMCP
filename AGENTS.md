# AGENTS.md

Delivery: direct-to-main

This is the owner's fork of [mattt/iMCP](https://github.com/mattt/iMCP) (`upstream`), built and signed for the owner's own Macs.
`origin` is `lukemelnik/iMCP`. The goal is full control of Mail through iMCP, so agents don't need separate AppleScript.

## Fork rules

- Keep fork-only changes small and separate from feature work, so `git merge upstream/main` stays easy.
  The fork-only changes are: the bundle id `com.lukemelnik.iMCP` and team `YZ342Q7QF3`
  (`CLI/LocalSocket.swift`, `Shared/Home/HomeHelperPairing.swift`, the project file and the tests that pin them),
  automatic update checks off in `App/Info.plist`, the `Makefile` and this file.
- Write feature work so it could go upstream later. Don't send pull requests to mattt until the owner decides to.

## Commands

```sh
make build    # signed Release build into .build/DerivedData
make run      # build, install to /Applications/iMCP.app, launch
make update   # git pull --ff-only, then run
make test     # unit tests (unsigned Debug)
```

## Things that will bite

- The Release build has no WeatherKit entitlement (it needs a provisioning profile), so the weather tool fails.
  The Home helper is not built for the same reason.
- Permissions are tied to the bundle id and signature: Calendar, Reminders, Contacts, the Mail and Messages folders
  and client approvals are granted to this build separately from the official app.
- Known test failures that also fail on upstream main in this environment: `ClientCredentialsTests.testServicesNote`,
  `HomeHelperLocatorTests`, `HomeHelperPairingTests` (helper not built; test bundle can't read `Info.plist`).
- The socket path must fit in 104 bytes; the longer bundle id leaves room for user names up to 27 characters.
