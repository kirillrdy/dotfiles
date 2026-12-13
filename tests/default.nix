{ pkgs }:
{
  desktop = import ./desktop-vm.nix { inherit pkgs; };
}
// pkgs.lib.genAttrs [
  "audio"
  "idle"
  "memory"
  "network"
  "output"
  "portal"
  "portal-capture"
  "screenshot"
  "secrets"
  "session"
  "shell"
  "ui"
] (name: import (./. + "/desktop-${name}-fixture.nix") { inherit pkgs; })
