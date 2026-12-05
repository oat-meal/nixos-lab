# Gaming module
# Imports all gaming-related configuration

{ ... }:

{
  imports = [
    ./steam.nix
    ./steam-split-lock-fix.nix
    ./steam-pad-bridge.nix
    ./gamemode.nix
    ./graphics.nix
    ./launchers.nix
  ];
}
