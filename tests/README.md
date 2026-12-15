Desktop tests
=============

`zig build test` runs unit, ABI, protocol metadata and offscreen rendering
checks. It needs the development dependencies from `nix develop`, but no running
compositor or D-Bus session. The desktop package runs these checks during its
build. Tests marked `integration:` are skipped in this suite.

One NixOS VM covers everything else, with no mock services:

```sh
nix build -L .#checks.x86_64-linux.desktop
```

`tests/desktop-vm.nix` boots the production module, logs in at the greeter and
uses the desktop as a person would, with a keyboard, a mouse and real programs,
until a critical battery powers the machine off. Its battery, sound card and
Wi-Fi access point are simulated below the kernel interfaces the desktop uses.
`tests/portal-client.py` is the application that asks the portal for files and
the screen. The result holds a screenshot of most steps.

Tests that inspect private implementation state stay beside the implementation.
Prefix their names with `integration:` and guard them with
`options.integration_tests` if they need a compositor or D-Bus; the VM runs those
inside its desktop session.
