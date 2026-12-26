# Kernel and system hardening
# Sysctl parameters, audit logging, and systemd journal persistence

{ lib, ... }:

{
  # Kernel hardening
  boot.kernel.sysctl = {
    # Hide kernel pointers from unprivileged users
    "kernel.kptr_restrict" = 2;

    # Restrict dmesg access to root
    "kernel.dmesg_restrict" = 1;

    # Disable unprivileged eBPF
    "kernel.unprivileged_bpf_disabled" = 1;

    # Restrict ptrace to admin only (scope 2; CAP_SYS_PTRACE required).
    # Workstation overrides to scope 1 (descendants-only) so EasyAntiCheat works.
    "kernel.yama.ptrace_scope" = 2;

    # Magic SysRq: 152 = 128 (reboot) + 16 (sync) + 8 (debug dumps).
    #
    # NOT hardening — a deliberate, documented reduction. The default here was 16
    # (sync only), set by systemd's 50-default.conf and never overridden, which
    # means SysRq+B, +W, +M and +T all silently did NOTHING on all three hosts.
    #
    # Cost of leaving it at 16, measured twice:
    #   2026-08-21  a wedged workstation could only be recovered by holding the
    #               power button; no way to capture why.
    #   2026-09-03  workstation froze at 21:10:23 with the kernel alive (ICMP and
    #               TCP handshakes fine) and every userspace process stalled. No
    #               OOM, no hung_task, no pool error — the journal simply stops.
    #               +W (blocked tasks) and +M (memory) are exactly the probes that
    #               would have named it, and both were no-ops. Root cause is still
    #               unknown because of this.
    #
    # Risk accepted: SysRq requires physical console access, which is already the
    # trust boundary on all three of these machines.
    "kernel.sysrq" = 152;

    # Network hardening
    "net.ipv4.conf.all.rp_filter" = 1;
    "net.ipv4.conf.default.rp_filter" = 1;
    "net.ipv4.conf.all.send_redirects" = 0;
    "net.ipv4.conf.default.send_redirects" = 0;
    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv4.icmp_echo_ignore_broadcasts" = 1;
    "net.ipv4.conf.all.log_martians" = 1;
    "net.ipv6.conf.all.accept_redirects" = 0;
    "net.ipv6.conf.default.accept_redirects" = 0;
  };

  # Strict reverse-path filtering, pinned. 26.11 changed the default to "loose"
  # silently; the server forwards (ip_forward=1, FORWARD ACCEPT), where loose is a
  # real loss of anti-spoofing. Loosening is a separate decision, not an upgrade.
  networking.firewall.checkReversePath = true;

  # Persistent journal with size limits
  services.journald.settings.Journal = {
    Storage = "persistent";
    Compress = true;
    SystemMaxUse = "500M";
    RuntimeMaxUse = "100M";
  };

  # Audit logging
  security.audit.enable = true;

  # Raise the backlog from the 1024 default. When it fills, the kernel drops
  # records — audit_lost=29976703 on 2026-08-20, and audit_lost=4464545 with
  # "kauditd hold queue overflow" repeating in the final seconds before the
  # 2026-09-03 workstation freeze, where the flood crowded the real cause out of
  # the journal against SystemMaxUse=500M and it was never recorded.
  #
  # This reduces loss; it does NOT reduce the record RATE. The source is the
  # access_denied pair below firing on Steam's CGamepadAPITask and Proton's
  # dxvk-submit polling /sys/kernel/debug (root-owned 0700) in a tight loop.
  # Check whether this was enough: `journalctl -k | grep audit_lost | tail -1`.
  security.audit.backlogLimit = 8192;

  # ⚠️ KERNEL AUDIT WITHOUT A DAEMON OVERFLOWS BY CONSTRUCTION. Until 2026-12-23 no
  # host ran auditd, so every record also went to a hold queue that nothing drained:
  # "kauditd hold queue overflow" 1,149–4,518 times per boot on the server across
  # four boots, the journal pinned at SystemMaxUse=500M, and netconsole (the only
  # record of a total freeze) flooded with it. auditd drains the queue and keeps
  # records in its own rotated log (8 MB × 5) instead of the journal.
  security.auditd.enable = true;
  security.auditd.settings = {
    max_log_file = 8;
    num_logs = 5;
    max_log_file_action = "ROTATE";
    # Stated, not defaulted: a full or failing disk stops audit writes and the
    # daemon stays up. HALT/SINGLE are valid values here and must never be.
    space_left_action = "SYSLOG";
    admin_space_left_action = "SUSPEND";
    disk_full_action = "SUSPEND";
    disk_error_action = "SUSPEND";
  };

  security.audit.rules = [
    # Log privilege escalation
    "-a always,exit -F arch=b64 -S execve -F euid=0 -F auid>=1000 -F auid!=-1 -k privilege_escalation"
    # The access_denied open/openat pair was removed 2026-12-23. It produced the
    # 2026-08-20 and 2026-09-03 floods (Steam and Proton polling /sys/kernel/debug)
    # and 1,598 records in 67 min on the server, and nothing ever read it.
  ];
}
