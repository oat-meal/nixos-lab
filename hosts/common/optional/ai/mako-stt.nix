# Mako voice-stack STT — faster-whisper (small.en, CPU int8) on server-nixos.
# Runs as oat's user service (Linger=yes) from /storage/stt/server.py; source of
# truth is ~/projects/mako/stt/ on the workstation (ZFS-replicated to
# media/backups/workstation-projects). wg0-only: the mesh is the trust boundary,
# same posture as Ollama on 11434. Port overridable via MAKO_STT_PORT in the
# service environment; the server.py default is 8991.

{ ... }:

{
  networking.firewall.interfaces."wg0".allowedTCPPorts = [ 8991 ];
}