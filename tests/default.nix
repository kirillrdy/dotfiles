{ pkgs }:
{
  desktop = import ./desktop-vm.nix { inherit pkgs; };
}
