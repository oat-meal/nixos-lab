# Persistent gamepad for Proton games driven through Steam Input
# Steam removes its virtual "X-Box 360 pad" whenever a controller sleeps and makes a new one on wake, and Wine
# only reads gamepads at start, so a running Proton game loses the controller after the first idle sleep.
# This user service holds one Xbox 360 gamepad for the whole session and copies input into it from Steam's
# current virtual pad, releasing every input when that pad disappears. It also turns the Steam Controller's
# right trackpad into a real virtual mouse: Steam's own mouse emulation uses X11 XTest, which cannot move
# the cursor on a wlroots Wayland desktop. Script: steam-pad-bridge.py.

{ pkgs, ... }:

let
  bridge = pkgs.writers.writePython3 "steam-pad-bridge" {
    libraries = [ pkgs.python3Packages.evdev ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./steam-pad-bridge.py);
in
{
  systemd.user.services.steam-pad-bridge = {
    description = "Persistent gamepad bridged from Steam Input";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    serviceConfig = {
      ExecStart = "${bridge}";
      Restart = "always";
      RestartSec = 2;
    };
  };
}
