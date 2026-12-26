# Reverse-engineering toolchain — the analysis back-ends for REA (rea.tools).
#
# REA itself is NOT installed here. It is an npm package that updates on its own
# cadence, pinned per-user in ~/.local/share/rea and launched by ~/.local/bin/rea,
# which is the MCP command Claude Code and Claude Desktop register. This module
# supplies only the tools REA drives, plus /etc/rea/env, which that launcher
# sources so the MCP server sees the same store paths whatever started it.
#
# `rea doctor` reports `unsupported_host` on NixOS and that is EXPECTED: the
# check only asks whether apt/dnf/pacman exist, for REA's automated Hopper
# install. No runtime capability is gated on it. Do not spoof /etc/os-release to
# silence it — REA would then try to drive a package manager that is not there.
#
# Ghidra comes from unstable on purpose. REA's bridge accepts only the 12.1.x
# line (verified on 12.1.4); 26.05 ships 12.0.4, which it rejects as
# `unsupported_version`. unstable's ghidra-bin is 12.1.2, accepted as
# "compatible" — measured 2026-10-20 with every Ghidra doctor check passing
# from the read-only store path. Move it back to stable once stable reaches 12.1.
#
# Not provided, because REA needs caller-supplied proprietary or unpackaged
# pieces: Hopper, IDA, JEB, Kuna, and the jadx-headless-mcp JAR (REA_JADX_MCP_JAR).

{ pkgs, ... }:

let
  ghidra = pkgs.unstable.ghidra-bin;
  jdk = pkgs.jdk21;  # Ghidra 12.1 declares application.java.min=21
  pwntoolsPython = pkgs.python3.withPackages (ps: [ ps.pwntools ]);
in
{
  environment.systemPackages = with pkgs; [
    ghidra
    jdk

    # Native: debuggers, disassembly, objdump
    gdb
    rizin
    binutils

    # Firmware
    binwalk
    # unstable: stable 26.05's 26.3.30 is not in the binary cache, and building it
    # locally fails two upstream tests (tar GNU-timestamp prefix, non-POSIX paths).
    unstable.unblob

    # Captures and protocols: tshark/capinfos, mitmdump, sigrok
    wireshark-cli
    mitmproxy
    sigrok-cli

    # Managed, WebAssembly and Android
    ilspycmd
    wabt
    apktool
    android-tools  # adb

    # Chrome-family browser for REA's Playwright-driven web observation
    chromium

    pwntoolsPython
  ];

  # Stable paths for REA, because the MCP registrations in ~/.claude.json and
  # claude_desktop_config.json carry them in their `env`. Raw store paths there
  # would go stale on every bump and break silently once garbage-collected; these
  # symlinks move with the system generation instead. env is the same set for the
  # interactive launcher, ~/.local/bin/rea.
  #
  # Why the registration is `<node> <rea.mjs> mcp` + env and not a wrapper
  # script: `rea doctor` counts a registration as current only when it is that
  # exact form (or a pinned npx command) — anything else reads as stale forever.
  environment.etc = {
    "rea/ghidra".source = "${ghidra}/lib/ghidra";
    "rea/jdk".source = "${jdk}/lib/openjdk";
    "rea/chromium".source = "${pkgs.chromium}/bin/chromium";
    "rea/python".source = "${pwntoolsPython}/bin/python3";
    "rea/wabt".source = "${pkgs.wabt}/bin";
    "rea/env".text = ''
      export GHIDRA_INSTALL_DIR=/etc/rea/ghidra
      export JAVA_HOME=/etc/rea/jdk
      export REA_BROWSER_EXECUTABLE=/etc/rea/chromium
      export REA_PWNTOOLS_PYTHON=/etc/rea/python
      export REA_WABT_BIN_DIRECTORY=/etc/rea/wabt
    '';
  };
}
