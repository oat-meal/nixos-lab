# Off-pool backups: sanoid snapshots on each SOURCE, syncoid PULL into an archive TARGET.
#
# The design proven by checks.recovery-drill and, for this module itself, checks.backup:
#   - PULL: the target runs syncoid and logs in to each source, so a source holds no
#     credential for its own backups — a compromised source cannot reach or delete them.
#   - Least privilege on the source: user `zfs-send`, `zfs allow` send,hold,release on the
#     listed datasets only — never destroy. Its key is accepted only from the target's
#     address (`restrict,from=`).
#   - --use-hold keeps the newest replicated snapshot on both sides until the next good
#     run, so an incremental base survives a source being away for days (the laptop).
#   - Retention: sources keep 24 hourly / 3 daily / 1 monthly locally; the archive keeps
#     30 daily / 24 monthly. (This NixOS sanoid module has no weekly tier.)
#   - The archive parent has a quota (backups can never fill what shares the pool) and is
#     readonly + unmounted (nothing writes to a backup by accident; `zfs receive` still can).
#
# Opt-ins are declared HERE: listed datasets also get com.sun:auto-snapshot=false, so the
# older zfs-auto-snapshot path (hand-set properties) does not snapshot them twice.

{ config, options, lib, pkgs, ... }:

let
  cfg = config.lab.backup;
  hk = cfg.source.hostKeys;
  # Datasets the source offers: the listed ones plus, opted in, the host-key copy.
  sourceDatasets = cfg.source.datasets ++ lib.optional hk.enable hk.dataset;
  inherit (lib) mkOption mkEnableOption mkIf mkMerge types;
  zfs = config.boot.zfs.package;
in
{
  options.lab.backup = {
    source = {
      enable = mkEnableOption "this host as a backup source (sanoid + send-only user)";
      datasets = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Datasets sanoid snapshots and the target may pull.";
      };
      targetAddress = mkOption {
        type = types.str;
        description = "Address the target connects from; zfs-send's key is accepted only from it.";
      };
      targetKey = mkOption {
        type = types.str;
        description = "Public key of the target's syncoid user.";
      };
      # A rebuilt host gets new SSH host keys unless the old ones come back, and a new key
      # means a sops re-key plus new pins everywhere (docs/bare-metal-rebuild.md step 4).
      # Restoring the old key makes that step a copy. Off by default because it puts this
      # host's private keys on the archive: whoever holds root on the archive host (or its
      # syncoid key) can then impersonate this host over ssh. sops is no worse off — any
      # one host key already decrypts all of secrets/secrets.yaml.
      hostKeys = {
        enable = mkEnableOption "copying /etc/ssh host keys (and the initrd key) into a backed-up dataset";
        dataset = mkOption {
          type = types.str;
          default = "rpool/lab-hostkeys";
          description = "Dataset created for the copy; added to the pulled datasets.";
        };
        mountpoint = mkOption {
          type = types.str;
          default = "/var/lib/lab-hostkeys";
        };
      };
    };

    target = {
      enable = mkEnableOption "this host as the backup archive (syncoid pull + sanoid prune)";
      parent = mkOption {
        type = types.str;
        example = "media/backups";
        description = "Dataset every pull lands under; created readonly, unmounted, with a quota.";
      };
      quota = mkOption {
        type = types.str;
        default = "2T";
        description = "Quota on the parent, so backups can never fill the pool they share.";
      };
      sshKey = mkOption {
        type = types.str;
        default = "/var/lib/syncoid/id_ed25519";
        description = "Private key syncoid logs in to sources with (created once, not in git).";
      };
      pulls = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            host = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Source address; null = a dataset on this host (local pull, no ssh).";
            };
            dataset = mkOption { type = types.str; };
            hostKey = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Source's ssh host public key, pinned in known_hosts (required for remote pulls).";
            };
            maxAgeMinutes = mkOption {
              type = types.ints.positive;
              default = cfg.target.alerts.maxAgeMinutes;
              description = "Alert when this pull's newest snapshot on the archive is older than this.";
            };
          };
        });
        default = { };
        description = "One syncoid job per entry; lands in <parent>/<name>.";
      };
      alerts = {
        enable = mkEnableOption "ntfy alerts when a backup goes stale or the archive nears its quota";
        url = mkOption {
          type = types.str;
          example = "http://10.100.0.2:2586/lab-alerts";
          description = "ntfy topic URL the check posts to.";
        };
        maxAgeMinutes = mkOption {
          type = types.ints.positive;
          default = 25 * 60;
          description = ''
            Default staleness limit per pull. A day and an hour: a source that is switched off
            overnight does not alert, a backup broken for a day does.
          '';
        };
        quotaPercent = mkOption {
          type = types.ints.between 1 100;
          default = 90;
          description = "Alert when the parent's used space reaches this share of its quota.";
        };
      };
    };
  };

  config = mkMerge [
    (mkIf cfg.source.enable {
      users.groups.zfs-send = { };
      users.users.zfs-send = {
        isSystemUser = true;
        group = "zfs-send";
        home = "/var/lib/zfs-send";
        createHome = true;
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = [
          ''restrict,from="${cfg.source.targetAddress}" ${cfg.source.targetKey}''
        ];
      };

      # zfs allow and the auto-snapshot opt-out are runtime dataset state; applied from
      # config at boot and on every switch, so they cannot drift.
      systemd.services.lab-backup-source = {
        description = "Backup source: delegate send,hold,release; opt out of zfs-auto-snapshot";
        wantedBy = [ "multi-user.target" ];
        after = [ "zfs.target" ];
        restartTriggers = [ (builtins.toJSON sourceDatasets) ];
        path = [ zfs pkgs.util-linux pkgs.diffutils ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        # Host keys: copied only when they differ, so an unchanged key adds nothing to the
        # snapshots. Root-only; zfs send carries the modes to the archive.
        script = lib.optionalString hk.enable ''
          ds=${lib.escapeShellArg hk.dataset}; mp=${lib.escapeShellArg hk.mountpoint}
          zfs list -H "$ds" >/dev/null 2>&1 || zfs create -o mountpoint="$mp" "$ds"
          mountpoint -q "$mp" || zfs mount "$ds"
          chown root:root "$mp"; chmod 0700 "$mp"
          copy() { cmp -s "$1" "$2" 2>/dev/null || install -D -p -m "$3" "$1" "$2"; }
          for k in /etc/ssh/ssh_host_*_key; do
            [ -f "$k" ] || continue
            copy "$k" "$mp/ssh/''${k##*/}" 0600
            [ -f "$k.pub" ] && copy "$k.pub" "$mp/ssh/''${k##*/}.pub" 0644
          done
          [ -f /etc/secrets/initrd/ssh_host_ed25519_key ] && \
            copy /etc/secrets/initrd/ssh_host_ed25519_key "$mp/initrd/ssh_host_ed25519_key" 0600
        '' + lib.concatMapStrings (ds: ''
          zfs allow -u zfs-send send,hold,release ${lib.escapeShellArg ds}
          zfs set com.sun:auto-snapshot=false ${lib.escapeShellArg ds}
        '') sourceDatasets;
      };

      services.sanoid = {
        enable = true;
        templates.lab-source = {
          hourly = 24; daily = 3; monthly = 1; yearly = 0;
          autosnap = true; autoprune = true;
        };
        datasets = lib.genAttrs sourceDatasets (_: { useTemplate = [ "lab-source" ]; });
      };
    })

    (mkIf cfg.target.enable {
      # Remote pulls connect with strict host-key checking against keys pinned here — no
      # trust-on-first-use. Found by checks.backup: without it, syncoid's first connection
      # fails "Host key verification failed", on the real server exactly as in the VM.
      assertions = lib.mapAttrsToList (n: p: {
        assertion = p.host == null || p.hostKey != null;
        message = "lab.backup.target.pulls.${n}: a remote pull needs hostKey (the source's ssh host public key).";
      }) cfg.target.pulls;
      programs.ssh.knownHosts = lib.mapAttrs' (n: p: lib.nameValuePair "backup-source-${n}" {
        hostNames = [ p.host ];
        publicKey = p.hostKey;
      }) (lib.filterAttrs (_: p: p.host != null) cfg.target.pulls);

      systemd.services.lab-backup-target = {
        description = "Backup target: parent dataset readonly, unmounted, with a quota";
        wantedBy = [ "multi-user.target" ];
        after = [ "zfs.target" ];
        before = map (n: "syncoid-${n}.service") (lib.attrNames cfg.target.pulls);
        restartTriggers = [ cfg.target.parent cfg.target.quota ];
        path = [ zfs ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          p=${lib.escapeShellArg cfg.target.parent}
          zfs list -H "$p" >/dev/null 2>&1 || zfs create -p -o mountpoint=none -o canmount=off "$p"
          zfs set readonly=on "$p"
          zfs set quota=${lib.escapeShellArg cfg.target.quota} "$p"
        '';
      };

      services.syncoid = {
        enable = true;
        sshKey = cfg.target.sshKey;
        commands = lib.mapAttrs (name: p: {
          source = if p.host == null then p.dataset else "zfs-send@${p.host}:${p.dataset}";
          target = "${cfg.target.parent}/${name}";
          extraArgs = [ "--no-sync-snap" "--use-hold" ]
            ++ lib.optionals (p.host != null) [ "--no-privilege-elevation" "--sshoption=StrictHostKeyChecking=yes" ];
          # Local pulls only: the module's default grant on the SOURCE includes snapshot,
          # destroy and mount. --no-sync-snap needs none of them — same rule as zfs-send.
          localSourceAllow = [ "send" "hold" "release" ];
          # --use-hold also holds on the TARGET; the module's default target grant has no
          # hold/release, and syncoid then logs "cannot hold: permission denied" and carries
          # on — the guarantee silently gone. Found by checks.backup.
          localTargetAllow = options.services.syncoid.localTargetAllow.default ++ [ "hold" "release" ];
        }) cfg.target.pulls;
      };

      services.sanoid = {
        enable = true;
        templates.lab-archive = {
          hourly = 0; daily = 30; monthly = 24; yearly = 0;
          autosnap = false; autoprune = true;
        };
        datasets.${cfg.target.parent} = {
          useTemplate = [ "lab-archive" ];
          recursive = true;
          process_children_only = true;
        };
      };
    })

    (mkIf cfg.target.enable {
      # ONE timer, pulls IN SEQUENCE. The syncoid module grants `zfs allow` on the target's
      # PARENT for a dataset that does not exist yet, and every unit's ExecStopPost revokes
      # it there again. Two pulls overlapping (they all shared one hourly timer) meant one
      # finishing revoked the parent grant under another's first full receive: "cannot
      # receive new filesystem stream: permission denied", then syncoid hung. Found by
      # checks.backup in CI on 2026-10-10 — the test started the next pull while the last
      # was still in ExecStopPost. Sequential pulls cannot overlap.
      services.syncoid.interval = [ ];
      systemd.services = lib.mapAttrs' (n: _: lib.nameValuePair "syncoid-${n}" {
        serviceConfig = {
          Type = "oneshot";
          # A first full send of a large dataset takes hours; a hang must not block every
          # later pull forever (oneshot has no start timeout by default).
          TimeoutStartSec = "8h";
        };
      }) cfg.target.pulls // {
        lab-backup-pull = {
          description = "Backup target: run every syncoid pull, one at a time";
          after = [ "lab-backup-target.service" ];
          requires = [ "lab-backup-target.service" ];
          path = [ config.systemd.package ];
          serviceConfig.Type = "oneshot";
          script = ''
            ok=0; total=0; failed=""
            for n in ${lib.escapeShellArgs (lib.attrNames cfg.target.pulls)}; do
              total=$((total + 1))
              u="syncoid-$n.service"
              systemctl start "$u" || true
              # Wait for the unit to be fully down (ExecStopPost included) before the next.
              while :; do
                st=$(systemctl show -p ActiveState --value "$u")
                [ "$st" = inactive ] || [ "$st" = failed ] && break
                sleep 1
              done
              if [ "$(systemctl show -p Result --value "$u")" = success ]; then
                ok=$((ok + 1))
              else
                failed="$failed $n"
              fi
            done
            echo "pulls: $ok/$total ok''${failed:+; failed:$failed}"
            [ "$ok" -eq "$total" ]
          '';
        };
      };
      systemd.timers.lab-backup-pull = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "hourly";
      };
    })

    (mkIf (cfg.target.enable && cfg.target.alerts.enable) {
      # Judges the RESULT, not the runner: the age of the newest snapshot each pull has
      # landed, so a broken key, a full quota, a hung pull and a timer that never fires all
      # read the same way. Its own timer, so it still runs if lab-backup-pull does not.
      # One alert when a pull goes stale, a reminder every 24 h while it stays stale, one
      # when it recovers. A failed post leaves the state unchanged, so the next run retries.
      systemd.services.lab-backup-check = {
        description = "Backup target: alert when a pull is stale or the archive nears its quota";
        after = [ "lab-backup-target.service" ];
        path = [ zfs pkgs.curl pkgs.coreutils config.systemd.package ];
        serviceConfig = (import ../../sandbox.nix) // {
          Type = "oneshot";
          DynamicUser = true;            # zfs list/get need no privilege, only /dev/zfs
          StateDirectory = "lab-backup-check";
          PrivateDevices = false;
          DevicePolicy = "closed";
          DeviceAllow = [ "/dev/zfs rw" ];
        };
        script = ''
          set -u
          state="$STATE_DIRECTORY"; url=${lib.escapeShellArg cfg.target.alerts.url}
          parent=${lib.escapeShellArg cfg.target.parent}; host=${config.networking.hostName}
          now=$(date +%s); checked=0; bad=0; postfail=0

          post() {  # title priority tags body
            curl -fsS --max-time 10 -H "Title: $1" -H "Priority: $2" -H "Tags: $3" -d "$4" "$url" >/dev/null
          }
          # verdict <key> <0 ok|1 bad> <problem title> <body>
          verdict() {
            local f="$state/$1" prev="" last=0
            [ -r "$f" ] && read -r prev last < "$f"
            checked=$((checked + 1))
            if [ "$2" -eq 1 ]; then
              bad=$((bad + 1)); echo "BAD  $1: $4"
              if [ "$prev" != bad ] || [ $((now - ''${last:-0})) -ge 86400 ]; then
                if post "$3" high warning "$4"; then echo "bad $now" > "$f"; else postfail=$((postfail + 1)); fi
              fi
            else
              echo "ok   $1: $4"
              if [ "$prev" = bad ]; then
                if post "Recovered on $host: $1" default white_check_mark "$4"; then echo ok > "$f"; else postfail=$((postfail + 1)); fi
              elif [ "$prev" != ok ]; then echo ok > "$f"; fi
            fi
          }

          for pm in ${lib.concatStringsSep " " (lib.mapAttrsToList (n: p: "${n}:${toString p.maxAgeMinutes}") cfg.target.pulls)}; do
            n=''${pm%:*}; max=''${pm##*:}
            newest=$(zfs list -Hp -t snapshot -o creation -s creation -d 1 "$parent/$n" 2>/dev/null | tail -n 1)
            if [ -z "$newest" ]; then
              verdict "pull-$n" 1 "Backup missing on $host: $n" \
                "$parent/$n has no snapshots. Check: journalctl -u syncoid-$n -n 50"
            else
              age=$(( (now - newest) / 60 ))
              msg="newest snapshot of $parent/$n is $((age / 60))h$((age % 60))m old (limit $((max / 60))h$((max % 60))m)"
              if [ $((now - newest)) -gt $((max * 60)) ]; then
                verdict "pull-$n" 1 "Backup stale on $host: $n" \
                  "$msg; last pull: $(systemctl show -p Result --value syncoid-$n.service 2>/dev/null || echo unknown). Check: journalctl -u syncoid-$n -n 50"
              else
                verdict "pull-$n" 0 "" "$msg"
              fi
            fi
          done

          used=$(zfs get -Hp -o value used "$parent"); quota=$(zfs get -Hp -o value quota "$parent")
          if [ "$quota" -gt 0 ]; then
            pct=$((used * 100 / quota))
            verdict quota "$([ "$pct" -ge ${toString cfg.target.alerts.quotaPercent} ] && echo 1 || echo 0)" \
              "Backup archive nearly full on $host" \
              "$parent uses $pct% of its quota (alert at ${toString cfg.target.alerts.quotaPercent}%); pulls fail when it is full"
          fi

          echo "backup-check: $checked checked, $bad bad, $postfail alert posts failed"
          [ "$postfail" -eq 0 ]
        '';
      };
      systemd.timers.lab-backup-check = {
        wantedBy = [ "timers.target" ];
        timerConfig = { OnCalendar = "*:30"; Persistent = true; };   # half past: between pulls
      };
    })
  ];
}
