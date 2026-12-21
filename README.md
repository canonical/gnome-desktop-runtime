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

The `cups-pk-helper` app runs `cups-pk-helper-mechanism` as a system-bus
daemon (`org.opensuse.CupsPkHelper.Mechanism`) for the Settings Printers
admin path. Its `cups-pk-helper-dbus` slot provides D-Bus activation and
name ownership, while the custom `cups-pk-helper` interface slot supplies
the daemon's API receive/send AppArmor rules. Its polkit action XML is
delivered through the snap's `polkit` plug
(`meta/polkit/polkit.org.opensuse.cupspkhelper.mechanism.policy`), and its
`cups-control` plug connects it to cupsd, and its `network` plug lets
libcups resolve the IPP service hostname and open its inet socket. The
staged `/usr/share/polkit-1/actions` copy and the deb's D-Bus activation and
system-bus policy files are removed during priming. Behavior delta: snapd's
D-Bus activation runs the helper as confined root instead of the deb's
`User=cups-pk-helper`. The stock policy's
`org.freedesktop.policykit.owner` annotation (`unix-user:cups-pk-helper`) is
kept unchanged; polkitd trusts uid 0 callers anyway, and snapd's policy
validator accepts the annotation.

The runtime also carries `system-config-printer-common`'s D-Bus service
payload (the `cupshelpers`/`cups` Python modules and `scp-dbus-service`)
for the session snap's `org.fedoraproject.Config.Printing` app used by
the Settings Printers add flow, and `libcupsfilters2-common`'s
`/usr/share/cups/data/testprint` used by the Printers panel Test Page.
The staged D-Bus activation and `com.redhat.*` system-bus policy files
are pruned during priming. `scp-dbus-service.py` is patched to wrap
`ppdnamelist` in `list()` before indexing it, guarding against Python 3's
non-subscriptable `dict_keys` when `cupshelpers` cannot load
`preferreddrivers.xml`. `cupspk.py`'s `get_object` call passes
`introspect=False`, avoiding a D-Bus Introspect request to
cups-pk-helper that the confined client's `cups-control` rule (matched on
the well-known name) would deny when dbus-python resolves the unique name.
`asyncpk1.py` gets the same `introspect=False` patch on its `get_object`
calls, and its `DevicesGet` API probe is short-circuited to the new 4-arg
API that cups-pk-helper 0.2.6 provides.

Build locally with `./go-build`.
