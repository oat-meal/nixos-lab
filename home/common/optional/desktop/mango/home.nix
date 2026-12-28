# MangoWM — Home Manager config. Imported by every desktop host.
#
# Design:
#   - Default layout is `scroller` on every tag, for a horizontally-scrollable feel.
#   - SUPER is the primary modifier.
#   - Noctalia is the full shell: bar, notifications, OSDs, launcher, clipboard,
#     lock, session menu, screenshots, brightness/volume — driven via `noctalia
#     msg` IPC (full store path, so binds don't depend on the session PATH).
#
# Notes on mango's tag/dwl model:
#   - column-stacking (consume/expel) has no direct analog in dwl → omitted.
#   - column width -/+10% → scroller set_proportion presets (Mod+R cycles).

{ pkgs, inputs, net, system, ... }:

let
  noctalia = inputs.noctalia.packages.${pkgs.stdenv.hostPlatform.system}.default;
  nc = "${noctalia}/bin/noctalia";

  # Screen recording toggle: first press picks a region (slurp) and starts
  # wl-screenrec (VAAPI hardware encode); second press stops it. Files land in
  # ~/Videos. Notifications render via Noctalia's notification daemon.
  screenrec-toggle = pkgs.writeShellScriptBin "screenrec-toggle" ''
    dir="$HOME/Videos"
    if ${pkgs.procps}/bin/pkill -INT -x wl-screenrec; then
      ${pkgs.libnotify}/bin/notify-send "Screen recording" "Stopped — saved in $dir"
      exit 0
    fi
    mkdir -p "$dir"
    region="$(${pkgs.slurp}/bin/slurp)" || exit 0
    ${pkgs.libnotify}/bin/notify-send "Screen recording" "Recording region to $dir"
    exec ${pkgs.wl-screenrec}/bin/wl-screenrec -g "$region" -f "$dir/rec-$(date +%Y%m%d-%H%M%S).mp4"
  '';

  # Terminal exit log (2026-12-28: Claude sessions' alacritty windows vanished
  # with nothing in any log - Claude shut down cleanly on a hang-up, no OOM,
  # no core). Each window from SUPER Return: its start, and how it ended -
  # exit code or the signal that killed it - in ~/.local/state/term-exits/
  # alacritty.log; alacritty's own messages (a Rust panic with its backtrace)
  # beside it, kept only when there are any. zsh logs its own end in the same
  # place (home/oat/default.nix). Remove both once the cause is found.
  alacritty-logged = pkgs.writeShellScript "alacritty-logged" ''
    dir="$HOME/.local/state/term-exits"
    mkdir -p "$dir"
    err="$dir/alacritty-$(date +%Y%m%d-%H%M%S)-$$.stderr"
    RUST_BACKTRACE=1 alacritty --option 'debug.log_level="Info"' "$@" 2>>"$err" &
    pid=$!
    printf '%s start alacritty=%s args=%s\n' "$(date '+%F %T')" "$pid" "$*" >> "$dir/alacritty.log"
    wait "$pid"; rc=$?
    how="exit $rc"
    [ "$rc" -gt 128 ] && how="killed by SIG$(kill -l $((rc - 128)))"
    printf '%s end alacritty=%s %s after %ss\n' "$(date '+%F %T')" "$pid" "$how" "$SECONDS" >> "$dir/alacritty.log"
    grep -q -v -E 'INFO|^\s*$' "$err" 2>/dev/null || [ "$rc" -ne 0 ] || rm -f "$err"
  '';

  # Lab notification bridge: subscribe to the self-hosted ntfy `lab-alerts` topic
  # (Claude Code hooks + fleet-sentinel + backup checks publish there) and render
  # each message via notify-send → Noctalia's notification center. ntfy sets
  # $message/$title/$priority in the env of the exec'd command.
  ntfy-notify = pkgs.writeShellScript "ntfy-to-noctalia" ''
    urg=normal
    case "''${priority:-3}" in 4|5|max|urgent|high) urg=critical ;; 1|2|min|low) urg=low ;; esac
    exec ${pkgs.libnotify}/bin/notify-send -a "Lab" -u "$urg" -i dialog-information "''${title:-Lab notification}" "''${message:-}"
  '';
  ntfy-bridge = pkgs.writeShellScript "lab-ntfy-bridge" ''
    while :; do
      ${pkgs.ntfy-sh}/bin/ntfy subscribe http://${net.wireguard.meshIPs.server-nixos}:2586/lab-alerts ${ntfy-notify} || true
      sleep 5   # reconnect after a dropped subscription (network blip / server restart)
    done
  '';
  # Mirror Wayland clipboard text into the X11 CLIPBOARD selection. wlroots' xwm
  # refuses selection reads from X clients while a Wayland window has focus, and
  # Wine imports on the change notification (i.e. while the copying app is still
  # focused), caches the refusal as an empty clipboard, and never re-asks — so
  # Ctrl+V in Wine/Proton games pasted nothing. xclip owns the selection as an
  # ordinary X client, which the focus check does not apply to. Trade-off: any
  # X client can read copied text at any time (plain X11 behaviour).
  #
  # Only when X does not already hold the text, and never with nothing. While
  # an X window has focus, wlroots syncs the two selections itself, so mirroring
  # unconditionally echoed: each copy to X came back as a new Wayland selection,
  # which was mirrored again — measured 863 selection changes in 2 s with WoW
  # focused, the text lost in the race (2026-12-23: copying out of WoW reached
  # nothing). The check also makes that native sync the X->Wayland direction.
  clip-mirror = pkgs.writeShellScript "clip-mirror-to-x11" ''
    t=$(mktemp) || exit 0
    trap 'rm -f "$t"' EXIT
    cat > "$t"
    [ -s "$t" ] || exit 0
    if ${pkgs.coreutils}/bin/timeout 2 ${pkgs.xclip}/bin/xclip -o -selection clipboard -t UTF8_STRING 2>/dev/null | ${pkgs.diffutils}/bin/cmp -s - "$t"; then
      exit 0
    fi
    ${pkgs.xclip}/bin/xclip -selection clipboard -silent < "$t"
  '';
  clip-bridge = pkgs.writeShellScript "clip-wayland-to-x11" ''
    export DISPLAY="''${DISPLAY:-:0}"   # autostart can run before mango exports it
    exec ${pkgs.wl-clipboard}/bin/wl-paste --type text --watch ${clip-mirror}
  '';
in
{
  imports = [ inputs.mango.hmModules.mango ];

  # Also on PATH for manual use (e.g. full-screen: wl-screenrec -f out.mp4)
  home.packages = [ screenrec-toggle ];

  wayland.windowManager.mango = {
    enable = true;
    package = import ./package.nix { inherit inputs system; };

    # Import graphical-session env into systemd/D-Bus (portals, etc.).
    systemd.enable = true;

    # Startup: wallpaper (video on AC / static on battery) + the Noctalia shell.
    # Noctalia provides the polkit agent, network/bluetooth controls and clipboard,
    # so lxqt-policykit / nm-applet / cliphist are no longer launched here.
    autostart_sh = ''
      "$HOME/.local/bin/wallpaper-power-switch" &
      ${nc} -d &
      ${ntfy-bridge} &
      ${clip-bridge} &
    '';

    # Full config in mango's native format. See https://mangowm.github.io/docs
    extraConfig = ''
      # ================= KEYBIND CHEATSHEET =================
      # Derived from the binds below on 2026-09-15. It is a COPY, not the source
      # of truth -- if you change a bind, change this table in the same edit or
      # it becomes a confidently-wrong cached verdict. Every line here is
      # restated verbatim further down the file.
      #
      # Mod = SUPER. Layout is `scroller` on all 9 tags, so tiled "resize" means
      # setting a window's PROPORTION of the screen, not dragging a split.
      #
      #   Window size -- tiled (scroller)
      #     SUPER r                cycle proportion presets
      #     SUPER minus            set proportion 0.5  (half width)
      #     SUPER equal            set proportion 1.0  (full width)
      #
      #   Window size/pos -- floating
      #     SUPER + drag LMB       move
      #     SUPER + drag RMB       resize
      #     CTRL+SHIFT arrows      move  in 50px steps  (works under a pointer grab)
      #     CTRL+ALT   arrows      resize in 50px steps (works under a pointer grab)
      #
      #   Window state
      #     SUPER q                close window
      #     SUPER f                maximize to screen
      #     SUPER+SHIFT f          true fullscreen
      #     SUPER space            toggle floating
      #     SUPER t                layout -> deck
      #     SUPER+SHIFT space      cycle layouts
      #     SUPER o                overview
      #
      #   Focus / arrangement
      #     SUPER h j k l          focus left/down/up/right  (arrows also work)
      #     SUPER+SHIFT h j k l    swap window in that direction (arrows also work)
      #     SUPER Tab              focus next in stack
      #
      #   Tags (workspaces)
      #     SUPER 1..9             view tag
      #     SUPER+SHIFT 1..9       send window to tag
      #     SUPER PgUp / PgDn      prev / next tag
      #     SUPER+SHIFT PgUp/PgDn  take window to prev / next tag
      #     SUPER scroll up/down   prev / next tag THAT HAS WINDOWS
      #
      #   Launchers
      #     SUPER d                launcher          SUPER Return   alacritty
      #     SUPER e                yazi              SUPER b        librewolf
      #
      #   Shell / session
      #     SUPER+SHIFT r          RELOAD THIS CONFIG
      #     SUPER c                control center    SUPER v        clipboard
      #     SUPER Escape           lock              SUPER+SHIFT p  session panel
      #     SUPER+SHIFT c          caffeine toggle   SUPER+SHIFT e  quit mango
      #
      #   Capture
      #     Print                  screenshot fullscreen
      #     SUPER+SHIFT s          screenshot region
      #     SUPER+CTRL s           screen record toggle (region; stop w/ same key)
      #
      #   Media / hardware keys (no modifier)
      #     XF86Audio Raise/Lower/Mute, MicMute, Play, Next, Prev
      #     XF86MonBrightness Up/Down
      # ======================================================

      # ---------------- Displays (HiDPI scaling) ----------------
      # Framework 13 internal panel is 2880x1920 on a 13.5" screen (~250 PPI);
      # at scale 1.0 everything renders tiny. Scale 2.0 → logical 1440x960 — a small
      # workspace, but 1.5 (logical 1920x1280) was still too small to read comfortably
      # at this PPI (raised 2026-08-16). 2.0 is also an INTEGER scale, so it avoids the
      # fractional-scaling blur that 1.5 inflicts on Xwayland clients.
      # Anchored to ^eDP-1$ so it's a no-op on hosts without that output.
      monitorrule=name:^eDP-1$,scale:2.0

      # Workstation LG UltraGear is 3840x2160 on a ~48" panel (~92 PPI); scale 1.0 →
      # logical 3840x2160, i.e. 1:1 with the panel.
      #
      # History: 2.0 (logical 1920x1080) until 2026-08-16, chosen to give the Sunshine
      # 1080p stream a 1:1 capture; then 1.25 (logical 3072x1728) once that proved to
      # trade away most of the desktop's real estate on a panel whose PPI does not need
      # that much scaling.
      #
      # ⚠️ Dropped to 1.0 on 2026-10-07: FRACTIONAL SCALING HIDES THE NATIVE MODE FROM
      # FULLSCREEN XWAYLAND CLIENTS. The compositor reports the LOGICAL size, and a game
      # cannot offer a mode it was never told about. Measured in WoW's own gx.log:
      #   Monitor 0 "Display1" Size(3072x1728) Pos(0, 0) Refresh Rate(120Hz)
      # 3840/1.25 = 3072 and 2160/1.25 = 1728 exactly, so 3840x2160 never appeared in
      # the game's resolution list. It also cost performance rather than saving it — the
      # client was supersampling 1.4x of 3072x1728 (~4301x2419, MORE pixels than native
      # 4K) only to be downsampled and then scaled back up by the compositor.
      # At ~92 PPI, 1.0 is ordinary desktop density (96 DPI reference), not "tiny".
      #
      # Streaming still downscales; if the softer stream ever becomes the bigger
      # annoyance, fix it with a Sunshine-specific mode rather than by shaping the whole
      # desktop around the capture. Anchored to ^DP-1$.
      monitorrule=name:^DP-1$,scale:1.0

      # ---------------- Appearance ----------------
      gappih=8
      gappiv=8
      gappoh=8
      gappov=8
      borderpx=2
      rootcolor=0x24273aff
      bordercolor=0x494d64ff
      focuscolor=0xc6a0f6ff
      border_radius=6

      # ---------------- Animations ----------------
      animations=1
      animation_type_open=slide
      animation_type_close=slide

      # ---------------- Keyboard ----------------
      xkb_rules_layout=us
      repeat_rate=50
      repeat_delay=300

      # ---------------- Pointer / touchpad ----------------
      sloppyfocus=1
      warpcursor=0
      tap_to_click=1
      trackpad_natural_scrolling=1
      # Renamed upstream 2026-07/08: the bare disable_while_typing is now only
      # valid inside an inputrule block; the global option carries the
      # trackpad_ prefix. Same semantics, same default source.
      trackpad_disable_while_typing=1

      # ---------------- Default layout per tag: scroller ----------------
      tagrule=id:1,layout_name:scroller
      tagrule=id:2,layout_name:scroller
      tagrule=id:3,layout_name:scroller
      tagrule=id:4,layout_name:scroller
      tagrule=id:5,layout_name:scroller
      tagrule=id:6,layout_name:scroller
      tagrule=id:7,layout_name:scroller
      tagrule=id:8,layout_name:scroller
      tagrule=id:9,layout_name:scroller

      # ---------------- Launchers ----------------
      bind=SUPER,d,spawn,${nc} msg panel-toggle launcher
      bind=SUPER,Return,spawn,${alacritty-logged}
      bind=SUPER,e,spawn,${alacritty-logged} -e yazi
      bind=SUPER,b,spawn,librewolf

      # ---------------- Window management ----------------
      bind=SUPER,q,killclient,
      bind=SUPER,f,togglemaximizescreen,
      bind=SUPER+SHIFT,f,togglefullscreen,
      bind=SUPER,space,togglefloating,
      bind=SUPER,t,setlayout,deck

      # ---------------- Focus (vim + arrows) ----------------
      bind=SUPER,h,focusdir,left
      bind=SUPER,j,focusdir,down
      bind=SUPER,k,focusdir,up
      bind=SUPER,l,focusdir,right
      bind=SUPER,Left,focusdir,left
      bind=SUPER,Down,focusdir,down
      bind=SUPER,Up,focusdir,up
      bind=SUPER,Right,focusdir,right

      # ---------------- Move window (swap) ----------------
      bind=SUPER+SHIFT,h,exchange_client,left
      bind=SUPER+SHIFT,j,exchange_client,down
      bind=SUPER+SHIFT,k,exchange_client,up
      bind=SUPER+SHIFT,l,exchange_client,right
      bind=SUPER+SHIFT,Left,exchange_client,left
      bind=SUPER+SHIFT,Down,exchange_client,down
      bind=SUPER+SHIFT,Up,exchange_client,up
      bind=SUPER+SHIFT,Right,exchange_client,right

      # ---------------- Floating windows: mouse drag / resize ----------------
      # mango ships these in its own /etc/mango/config.conf, but extraConfig
      # writes a COMPLETE replacement config rather than an overlay, so every
      # default it does not restate is simply absent. Measured 2026-09-11: a Zen
      # Picture-in-Picture window matched the float rule below (mmsg reported
      # is_floating:true at 701,410 1670x941) and still could not be moved,
      # because no mousebind existed in the session at all. A floating window is
      # not a movable window; the binding is what makes it one.
      # Upstream's comment: btn_left and btn_right cannot bind the none modifier.
      mousebind=SUPER,btn_left,moveresize,curmove
      mousebind=SUPER,btn_right,moveresize,curresize

      # Keyboard equivalents, in 50px steps. These are the path that still works
      # when a fullscreen game holds a pointer grab and SUPER+drag never reaches
      # the compositor — the case this was added for (PiP over Valheim).
      # CTRL+SHIFT / CTRL+ALT are free here; SUPER+SHIFT+arrows is exchange_client.
      bind=CTRL+SHIFT,Left,movewin,-50,+0
      bind=CTRL+SHIFT,Right,movewin,+50,+0
      bind=CTRL+SHIFT,Up,movewin,+0,-50
      bind=CTRL+SHIFT,Down,movewin,+0,+50
      bind=CTRL+ALT,Left,resizewin,-50,+0
      bind=CTRL+ALT,Right,resizewin,+50,+0
      bind=CTRL+ALT,Up,resizewin,+0,-50
      bind=CTRL+ALT,Down,resizewin,+0,+50

      # ---------------- Tags (workspaces) ----------------
      bind=SUPER,1,view,1,0
      bind=SUPER,2,view,2,0
      bind=SUPER,3,view,3,0
      bind=SUPER,4,view,4,0
      bind=SUPER,5,view,5,0
      bind=SUPER,6,view,6,0
      bind=SUPER,7,view,7,0
      bind=SUPER,8,view,8,0
      bind=SUPER,9,view,9,0
      bind=SUPER+SHIFT,1,tag,1,0
      bind=SUPER+SHIFT,2,tag,2,0
      bind=SUPER+SHIFT,3,tag,3,0
      bind=SUPER+SHIFT,4,tag,4,0
      bind=SUPER+SHIFT,5,tag,5,0
      bind=SUPER+SHIFT,6,tag,6,0
      bind=SUPER+SHIFT,7,tag,7,0
      bind=SUPER+SHIFT,8,tag,8,0
      bind=SUPER+SHIFT,9,tag,9,0

      # ---------------- Tag navigation ----------------
      bind=SUPER,Tab,focusstack,next
      bind=SUPER,Page_Down,viewtoright,0
      bind=SUPER,Page_Up,viewtoleft,0
      bind=SUPER+SHIFT,Page_Down,tagtoright,0
      bind=SUPER+SHIFT,Page_Up,tagtoleft,0

      # ---------------- Scroller proportion (preset widths) ----------------
      bind=SUPER,r,switch_proportion_preset,
      bind=SUPER,minus,set_proportion,0.5
      bind=SUPER,equal,set_proportion,1.0

      # ---------------- Overview / layout ----------------
      bind=SUPER,o,toggleoverview,
      bind=SUPER+SHIFT,space,switch_layout,

      # ---------------- Wheel: tag navigation (Mod+scroll) ----------------
      axisbind=SUPER,DOWN,viewtoright_have_client
      axisbind=SUPER,UP,viewtoleft_have_client

      # ---------------- Shell: Noctalia panels ----------------
      bind=SUPER,v,spawn,${nc} msg panel-toggle clipboard
      bind=SUPER,c,spawn,${nc} msg panel-toggle control-center

      # ---------------- Screenshots (Noctalia) ----------------
      bind=none,Print,spawn,${nc} msg screenshot-fullscreen
      bind=SUPER+SHIFT,s,spawn,${nc} msg screenshot-region

      # ---------------- Screen recording (region toggle: start / stop) ----------------
      bind=SUPER+CTRL,s,spawn,${screenrec-toggle}/bin/screenrec-toggle

      # ---------------- Caffeine (idle inhibit toggle) ----------------
      bind=SUPER+SHIFT,c,spawn,${nc} msg caffeine-toggle

      # ---------------- Lock / session / power ----------------
      bind=SUPER,Escape,spawn,${nc} msg session lock
      bind=SUPER+SHIFT,e,quit,
      bind=SUPER+SHIFT,p,spawn,${nc} msg panel-toggle session

      # ---------------- Reload mango config ----------------
      bind=SUPER+SHIFT,r,reload_config

      # ---------------- Volume / mic / media (Noctalia OSD; work while locked) ----------------
      bindl=none,XF86AudioRaiseVolume,spawn,${nc} msg volume-up
      bindl=none,XF86AudioLowerVolume,spawn,${nc} msg volume-down
      bindl=none,XF86AudioMute,spawn,${nc} msg volume-mute
      bindl=none,XF86AudioMicMute,spawn,${nc} msg mic-mute
      bind=none,XF86AudioPlay,spawn,${nc} msg media toggle
      bind=none,XF86AudioNext,spawn,${nc} msg media next
      bind=none,XF86AudioPrev,spawn,${nc} msg media previous

      # ---------------- Brightness (Noctalia OSD) ----------------
      bindl=none,XF86MonBrightnessUp,spawn,${nc} msg brightness-up
      bindl=none,XF86MonBrightnessDown,spawn,${nc} msg brightness-down

      # ---------------- Window rules (float dialogs / launchers / PiP) ----------------
      # Default: NOTHING floats unless a rule below opts it in (oat, 2026-11-25).
      # Clients that float on their own sat on top of the tiled layout.
      # Read from mango 0.16.1 src/manage/client.h applyrules(): before any rule,
      # c->isfloating = client_is_float_type(c) || parent, so dialogs and
      # transient children float by default; rules then apply IN FILE ORDER and
      # each sets isfloating only when it names it (APPLY_INT_PROP, rule value
      # >= 0). So this catch-all must stay FIRST: it tiles everything, including
      # file pickers and other parented dialogs, and every isfloating:1 rule
      # after it overrides it. An appid-only rule matches when its PCRE matches;
      # .* matches every appid, including the "broken" placeholder used when a
      # client has none.
      windowrule=isfloating:0,appid:.*
      # Steam: the main window tiles like any other client. Only its transient
      # popups float — a blanket appid:steam float also caught the main window,
      # which then sat on top of the layout instead of joining it.
      # Startup window (shows sign-in / update progress before the main window
      # exists, ~4.8s-6.5s in). Distinct title from the main window's "Steam",
      # so floating it does not disturb the tiled layout on launch.
      windowrule=isfloating:1,appid:steam,title:Sign in to Steam
      windowrule=isfloating:1,appid:steam,title:Friends List
      windowrule=isfloating:1,appid:steam,title:Steam Settings
      windowrule=isfloating:1,appid:steam,title:Special Offers
      windowrule=isfloating:1,appid:lutris
      windowrule=isfloating:1,appid:heroic
      windowrule=isfloating:1,appid:pavucontrol
      windowrule=isfloating:1,appid:nm-connection-editor
      windowrule=isfloating:1,appid:blueman-manager
      # Browser Picture-in-Picture, parked in the upper-left corner so it can
      # overlay a fullscreen game without landing on the middle of the screen.
      # offsetx/offsety are PERCENTAGES FROM SCREEN CENTRE, not pixels, and
      # -100/+100 is the edge including the outer gap -- so -100,-100 is flush
      # upper-left. Measured 2026-09-11 on DP-1 when it was 3072x1728 logical
      # (gappo 8): a probe window with this rule landed at x=8, y=42, i.e. exactly
      # the outer gap on the left and clear of the Noctalia bar on top.
      # ⚠️ DP-1 became 3840x2160 logical on 2026-10-07 (scale 1.25 -> 1.0). The
      # offsets are PERCENTAGES from centre, so the rule still parks flush
      # upper-left; the measured x=8,y=42 pair above has NOT been re-derived.
      # no_force_center is deliberately NOT set: the offsets are applied
      # relative to centre and took effect on their own, so it is not needed.
      # Anchored for the same reason the Aurora rule below is -- matching is
      # PCRE, and a bare title:Picture-in-Picture is an unanchored regex that
      # would also float and corner-park an ordinary browsing window whose page
      # title merely contains the phrase. Zen's PiP titles the window exactly
      # "Picture-in-Picture" (verified via mmsg). Left appid-agnostic on
      # purpose: Firefox and its forks all use this title, and the appid does
      # not (zen-beta here).
      # Size is left to the client. This build DOES honour width/height in a
      # windowrule -- verified on the same probe, which came up 800x450 -- so
      # add them here if the default PiP size ever wants pinning.
      windowrule=isfloating:1,title:^Picture-in-Picture$,offsetx:-100,offsety:-100
      # Aurora, launched into a game's Proton prefix via PROTON_REMOTE_DEBUG_CMD.
      # Tiled, the scroller layout forces its Xwayland window to the tile
      # geometry (2721x1678) after it maps, and its input and its rendering then
      # disagree: fields had to be clicked ABOVE where they were drawn, and
      # fullscreen ran off the top of the screen. Floating it fixes both.
      # The forced resize is the trigger, not the window's position — floating
      # moved it from y=42 to y=119 and the offset went away rather than
      # growing, which rules out a fixed positional offset. Consistent with wine
      # keeping the coordinate space of the size it asked for while the
      # compositor resizes the surface underneath it; a virtual desktop does NOT
      # help, because the tiling override applies to that window too (asked for
      # 1600x900, got 2721x1678). Measured 2026-09-11 against Valheim (892970).
      # Anchored: rule matching is PCRE (mango links pcre2_match_8), so a bare
      # title:Aurora is an unanchored regex that also catches unrelated windows
      # with "Aurora" anywhere in the title, e.g. a terminal's session name.
      # Title-scoped rather than appid-scoped on purpose: the appid is
      # steam_app_<gameid> and differs per game, but the window is always
      # "Aurora", so this holds for whatever game it is attached to.
      windowrule=isfloating:1,title:^Aurora$
      # WoW Forever (Battle.net non-Steam shortcut) — fullscreen, never tiled.
      # Tiled, the client (GxMaximize=1) and the scroller fought over its size:
      # WoW resized to 3840x2160, D3D12 failed `AllocDescriptors` on the new
      # render targets (2.3 of 11.6 GB used, so not real VRAM pressure), the
      # device-recovery remap was re-tiled to 3408x2106, and WoW maximized again.
      # 37 device losses in 40 s on 2026-11-24 (gx.log 21:13:44-21:14:23), seen
      # as the window closing and reopening; set off by a focus change or resize.
      # Title is anchored and required: Battle.net and its helper windows share
      # appid steam_app_2192966000 (the shortcut's id, verified via mmsg).
      # nounfullscreen (local patch, ./package.nix): WoW/Wine drops its own
      # fullscreen 8 ms after every focus loss, so each switch away and back
      # cost two resizes, and after ~4 h D3D12 ran out again (31 device losses
      # in 15 s, 2026-12-19 21:24). Mango now ignores that request; Super+Shift+F
      # still takes WoW out of fullscreen.
      windowrule=isfullscreen:1,nounfullscreen:1,appid:^steam_app_2192966000$,title:^World of Warcraft$
      # Battle.net and its Wine helper windows stay on the tag they opened on and
      # must not pull the view there. With focus_on_activate=1 (mango's default),
      # an X11 activate request from a client on another tag switches to that tag
      # (activatex11 -> view_in_mon in mango 0.16.1 src/mango.c); clicking in WoW
      # on tag 2 bounced the view to Battle.net on tag 1 a few times (2026-11-25).
      # istagsilent:1 makes such a request only mark the client urgent. WoW itself
      # is excluded so it still takes focus when it opens.
      # isopensilent:1: Battle.net hides its window when WoW launches and maps
      # it again, as a NEW toplevel, every few minutes with nothing in its own
      # log (ids 526/527/528 at 09:04:26, 09:05:28, 09:12:37 on 2026-12-20).
      # Same tag as WoW, so istagsilent did not apply and each one took focus
      # from fullscreen WoW. Now it opens without focus; click it to use it.
      windowrule=istagsilent:1,isopensilent:1,appid:^steam_app_2192966000$,title:^(?!World of Warcraft$)
    '';
  };
}
