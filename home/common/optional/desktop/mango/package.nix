# mango, with one local patch. Used by both the NixOS module
# (hosts/common/optional/desktop/mango) and the Home Manager one (home.nix),
# so the compositor that runs and the one that checks the config are the same.
#
# nounfullscreen.patch adds the windowrule `nounfullscreen:1`: the window's own
# request to leave fullscreen is ignored, and only togglefullscreen takes it
# out. Wine games (WoW) drop fullscreen 8 ms after every focus loss; each
# round trip resized them twice, and a few hours of that ran out WoW's D3D12
# descriptors (device-reset loop, recorded 2026-12-19). mango has no rule for
# this upstream; drop the patch if one appears. Made against rev 8f409fb.
{ inputs, system }:
inputs.mango.packages.${system}.mango.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [ ./nounfullscreen.patch ];
})
