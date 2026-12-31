# Daily watch for upstream kernel fixes we are waiting on (deterministic, read-only).
#
# Runs ai-lab/kernel-fix-watch/kernel_fix_watch.py: for each watch in watches.json it
# scans every new kernel.org ChangeLog in the watched longterm series for the fix's
# patch subject and pings the ntfy hub when it ships (plus a once-per-line "candidate"
# alert for related subjects). Each watch names the workaround it lets us remove, so
# the alert is the removal trigger. Imported by hosts/server (always on, so the timer fires).

{ pkgs, net, ... }:

let
  src = ../../../../ai-lab/kernel-fix-watch;
  watch = pkgs.writeShellScriptBin "kernel-fix-watch" ''
    exec ${pkgs.python3}/bin/python ${src}/kernel_fix_watch.py "$@"
  '';
in
{
  environment.systemPackages = [ watch ];   # also runnable on demand

  users.users.kernel-fix-watch = { isSystemUser = true; group = "kernel-fix-watch"; };
  users.groups.kernel-fix-watch = { };

  systemd.services.kernel-fix-watch = {
    description = "Watch kernel.org changelogs for awaited upstream fixes";
    # After the network, but never `wants` it: a timer-driven monitor must not pull
    # network-online.target into the boot transaction (see update-advisor.nix).
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      # A fixed system user, not DynamicUser: DynamicUser puts the state directory under
      # the root-only /var/lib/private, which made latest.md unreadable to oat.
      User = "kernel-fix-watch";
      Group = "kernel-fix-watch";
      StateDirectory = "kernel-fix-watch";
      StateDirectoryMode = "0755";   # latest.md and state.json are readable reports
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictSUIDSGID = true;
      RestrictRealtime = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
      CapabilityBoundingSet = "";
      TimeoutStartSec = "600";
      Environment = [
        "WATCHES=${src}/watches.json"
        "STATE_DIR=/var/lib/kernel-fix-watch"
        "NTFY_URL=http://${net.wireguard.meshIPs.server-nixos}:2586/lab-alerts"
      ];
      ExecStart = "${watch}/bin/kernel-fix-watch";
    };
  };

  systemd.timers.kernel-fix-watch = {
    description = "Daily kernel-fix watch";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };
}
