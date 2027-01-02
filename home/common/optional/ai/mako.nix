# Mako: oat's local agent. OpenCode (MIT) as the harness, the lab's own model on
# server-nixos's Ollama as the brain. Terminal: `mako`. Browser: `mako pair`
# prints a one-time link to the same background service and sessions.
#
# Identity, standing rules and personal context are NOT here: this repository is
# public. They live in the vault (Mako/AGENTS.md) and are loaded by path, with the
# project map and the context index. Each repository's own CLAUDE.md/AGENTS.md is
# read by OpenCode itself (verified 2026-12-30 with a canary in each file).
#
# Measured 2026-12-30: OpenCode's own prompt ~20K tokens, plus ~15K of loaded
# context; edit-and-run and read-sort-write tasks correct; `sudo` and `zfs
# destroy` refused by the permission table before any process ran.

{ pkgs, lib, net, config, ... }:

let
  ollama = "http://${net.wireguard.meshIPs.server-nixos}:11434/v1";
  model = name: { inherit name; limit = { context = 131072; output = 16384; }; };

  opencodeConfig = {
    "$schema" = "https://opencode.ai/config.json";
    provider.lab = {
      npm = "@ai-sdk/openai-compatible";
      name = "Lab (server-nixos Ollama)";
      options.baseURL = ollama;
      models = {
        "qwen4:35b-a3b" = model "qwen4 35B-A3B";
        "gemma4:31b" = model "gemma4 31B";
      };
    };
    model = "lab/qwen4:35b-a3b";
    default_agent = "mako";
    agent.mako = {
      description = "oat's local agent on the lab's own model";
      mode = "primary";
      model = "lab/qwen4:35b-a3b";
    };
    instructions = [
      "/home/oat/Documents/ai-lab-vault/Mako/AGENTS.md"
      "/home/oat/.claude/CLAUDE.md"
      "/home/oat/.claude/projects/-home-oat/memory/MEMORY.md"
    ];

    # Nothing leaves the lab unasked.
    autoupdate = false;
    share = "disabled";

    # Rules that must hold are here, not in the prompt. "deny" refuses before
    # any process runs; "ask" stops for oat. sudo needs oat's password anyway, and
    # a denied attempt is clearer than a hung prompt.
    permission = {
      edit = "allow";
      webfetch = "ask";
      bash = {
        "*" = "allow";
        "sudo *" = "deny";
        "zfs destroy*" = "deny";
        "*pair --remote*" = "deny";   # OpenTunnel: would expose a shell-capable agent to the internet
        "git push*" = "ask";
        "git commit*" = "ask";
        "git reset --hard*" = "ask";
        "rm -rf *" = "ask";
        "nixos-rebuild*" = "ask";
        "*deploy.sh*" = "ask";
      };
    };
  };

  opencode = pkgs.unstable.opencode;

  mako = pkgs.writeShellScriptBin "mako" ''
    # `mako pair --remote` would publish the agent through a third-party tunnel.
    for a in "$@"; do
      if [ "$a" = "--remote" ]; then
        echo "mako: --remote is refused (it exposes a shell-capable agent to the internet)" >&2
        exit 2
      fi
    done
    exec ${opencode}/bin/opencode "$@"
  '';
in
{
  home.packages = [ mako ];
  xdg.configFile."opencode/opencode.json".text = builtins.toJSON opencodeConfig;
  # Lean voice agent for the voice loop (daemon.py MAKO_VOICE_AGENT). Its system
  # prompt replaces OpenCode's base prompt: ctx floor 16.2K -> 7.2K, cold turn
  # 18.9 s -> 8.4 s, warm turns unchanged (measured 2027-01-01). The remaining
  # floor is the global instruction set, which loads for every session. Identity
  # stays in the vault; this only points OpenCode at the agent definition.
  # mkOutOfStoreSymlink because the target is a home path outside the store
  # (pure eval forbids absolute path literals).
  xdg.configFile."opencode/agents/mako-voice.md".source =
    config.lib.file.mkOutOfStoreSymlink "/home/oat/Documents/ai-lab-vault/Mako/voice-agent.md";
}
