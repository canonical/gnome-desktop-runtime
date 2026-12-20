# GNOME desktop content snap

This snap stages the GNOME desktop package manifest extracted from
`core-base-desktop` and exports it through the `gnome-desktop-runtime`
content slot. The GNOME session snap consumes it under its own snap
namespace rather than inheriting a custom desktop base.

The package list is based on the Stage 2.3 manifest. GDM and its greeter
runtime are supplied here, while the host systemd unit, `/etc/gdm3`, PAM
definitions, and required host integrations remain owned by core. The
cleanup image has booted with GDM and its workers executing from this
snap, unconfined as intended for this milestone. The GNOME Shell session
continues to run from `ubuntu-desktop-session` under its enforced
AppArmor profile, and the cleanup boot has no failed system or user units.
Core fallbacks for the moved runtime have been removed. Password login,
logout, and a second login were verified before the cleanup stage.
On the final cleanup image, logout returns to a stable GDM user chooser
running GNOME Shell from this snap in `gdm` mode; restarting GDM restores
the confined user session.

The final packed core plus content size is 614,305,792 bytes, which is
1,945,600 bytes below the historical pre-split core. Exact measurements
and runtime verification are recorded in
`~chrb/git/notes/done/20260930-move-gdm-to-the-gnome-content-snap.txt`.

The Ubuntu wallpaper assets are included in the content mount at
`/usr/share/backgrounds`, matching the absolute paths used by GNOME's
background settings. The schema defaults use
`warty-final-ubuntu.png` for light mode and `ubuntu-wallpaper-d.png` for
dark mode.

`fonts-ubuntu` is staged in the content snap so confined applications can
resolve Ubuntu's default `Ubuntu Sans Mono` terminal font.

`rust-coreutils` is staged so terminal shells resolve commands such as
`dircolors` from the content mount using the same implementation as Ubuntu
26.04, instead of falling through to inaccessible host paths. The content
snap primes the same `/usr/bin/dircolors` symlink as the Ubuntu system.

The portal frontend is rebuilt from the staged Ubuntu source with the
project's deferred-backend-activation patch. This keeps the content-snap
session from reintroducing the portal startup delay fixed in
`core-base-desktop`; keep the patch synchronized between the two projects.

The GNOME Terminal default profile runs `/snap/distrobox/current/bin/toolbox-shell`,
and the media-keys Ctrl+Alt+T default terminal command is set to the same
path, through the content snap's GSettings overrides. The toolbox-shell
client connects to the distrobox snap's per-user `toolboxd` daemon via the
session snap's `toolbox` plug. Explicit terminal commands such as
`gnome-terminal -- /usr/bin/admin-console` still run on the host because
gnome-terminal gives a command-line command precedence over the profile's
custom command.

The snap also runs the user-scoped PipeWire daemon and WirePlumber session
manager. It exports the PipeWire socket through the `pipewire` slot, and the
desktop session connects its portal and screencast services to that slot.
WirePlumber connects to the desktop session's portal permission store.

## Upstream-stable branch

`desktop/upstream-stable` builds the GNOME 51 shell stack from upstream
sources pinned by the `gnome-build-meta` 51.2 lockfile: wayland,
wayland-protocols, glib, gsettings-desktop-schemas, pango, gtk4,
libadwaita, dconf, gjs, gnome-desktop, gexiv2, tecla, accountsservice,
gnome-settings-daemon, mutter, gnome-shell, gnome-session,
gnome-control-center, gvfs, tinysparql, localsearch, nautilus,
gnome-terminal, the xdg-desktop-portal stack and gdm, plus gnome-keyring,
gcr4, libsecret, evolution-data-server, gnome-online-accounts, msgraph,
libgweather and gweather-locations, gnome-bluetooth, gnome-autoar, libsoup
and libnotify. `scripts/build-upstream-gnome.sh`
drives the build; `upstream/` (copied into the staged project by
`build-snap.sh`) holds the lockfile and is not committed.
`gnome-shell-ubuntu-extensions` 51 comes from Ubuntu Tenacious source.
Remaining non-GNOME support packages are extracted from Resolute through
a filtered deb closure (`scripts/stage-resolute-debs.py`); old GNOME 50
debs are excluded and source-built files win.

Nautilus 51.2 and gnome-terminal 3.60.0 are built from the lockfile with
no Ubuntu patches. Nautilus uses the lockfile's pinned `subprojects/libgxdp`
checkout and is also the GNOME FileChooser portal backend:
`xdg-desktop-portal-gnome` delegates FileChooser to `org.gnome.Nautilus`,
and the session snap's confined `nautilus-service` provides that name.
The runtime snap removes `org.gnome.Nautilus.service` and
`org.gnome.Terminal.service` because the session snap owns their D-Bus
activation; `gnome.portal` and `gnome-portals.conf` route FileChooser to
the GNOME backend. gnome-terminal links the Resolute VTE 2.91, libhandy
and GTK3 runtime libraries, and its Resolute deb is no longer staged.
The Debian `unified-menu=false` GSettings override is kept in
`files/gsettings/`.

The build carries the patches needed to keep the Ubuntu session and
desktop integration working: `ubuntu-sessions.patch` and
`ignore_gsettings_region.patch` for gnome-session, the Ubuntu lock-on-
suspend schema patch, the gnome-shell session-mode patch (GDM theme and
icons resources, debugFlags, GDM alternatives), the gjs low-memory GC
thread patch rebased to 1.90.2, the xdg-desktop-portal permissions-ID
patch series from Ubuntu (PR #1764) plus the
defer-backend-activation patch adapted to 1.22.1, mutter's snapd
application-ID lookup patch with the non-desktop snap fallback, and the
gnome-settings-daemon media-keys terminal shortcut and snap calculator
desktop-name patches. The Ubuntu gsettings overrides for
gsettings-desktop-schemas and gnome-shell are installed as well (mutter
51 removed the old experimental-features override).

The upstream-stable runtime uses upstream Adwaita defaults instead of
Yaru: `ubuntu.json` and `initial-setup.json` carry no theme overrides,
the GDM theme/icon resource symlinks point at the upstream
`gnome-shell-theme.gresource` and `gnome-shell-icons.gresource`, and a
late-sorting `99_ubuntu-core-desktop-upstream-theme.gschema.override`
sets the base, `:ubuntu` and `:GNOME-Greeter` interface themes to
Adwaita, accent-color to blue and the sound theme to freedesktop.
`yaru-theme-gtk`, `yaru-theme-gnome-shell` and `yaru-theme-icon` are
removed from the Resolute roots and excluded from the support closure;
`ubuntu-session` still declares a hard Depends on
`yaru-theme-gnome-shell`, so the closure filter drops it explicitly.

Limitations: most other Ubuntu patches are not carried, so Ubuntu-only
behaviour is lost unless it is in the upstream release or the few patches
above. In particular gnome-shell's authd/Yaru patches and gnome-control-
center's telemetry/insights/whoopsie panels/options do not exist upstream,
gnome-settings-daemon's Ubuntu locale patches and glib's desktop-file
fallbacks are not ported, and gdm carries only the auth-config-debian hook
(plus Ubuntu path configuration) rather than the full Ubuntu gdm patch
series. libaccountsservice0 and libgexiv2-2 from Resolute are kept
alongside the new libraries so Resolute malcontent and extension modules
keep loading.

Build locally with `./go-build`.
