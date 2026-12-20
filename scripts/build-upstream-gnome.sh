#!/bin/bash
# Build the GNOME 51 desktop runtime stack from upstream sources described by
# gnome-build-meta.lock.json, then add the remaining Resolute support packages
# through a filtered deb closure.  Runs inside the snapcraft build instance.
set -euo pipefail

: "${CRAFT_PART_INSTALL:?CRAFT_PART_INSTALL is required}"
: "${CRAFT_PART_BUILD:?CRAFT_PART_BUILD is required}"
: "${CRAFT_PART_SRC:?CRAFT_PART_SRC is required}"

STAGE="$CRAFT_PART_INSTALL"
BUILD="$CRAFT_PART_BUILD"
SRC="$CRAFT_PART_SRC"
PROJECT="${CRAFT_PROJECT_DIR:-$SRC}"
LOCKFILE="$PROJECT/upstream/gnome-build-meta.lock.json"
TRIPLET="${CRAFT_ARCH_TRIPLET_BUILD_FOR:-$(dpkg-architecture -qDEB_HOST_MULTIARCH)}"
PATCHES="$SRC/patches"
FILES="$SRC/files"
CACHE="${UPSTREAM_CACHE:-$BUILD/upstream-cache}"
SRCROOT="$BUILD/upstream-src"
BROOT="$BUILD/upstream-build"
STAMPS="$BUILD/.upstream-built"

if [ ! -f "$LOCKFILE" ]; then
    echo "Missing manifest lockfile: $LOCKFILE" >&2
    exit 1
fi

mkdir -p "$STAGE" "$SRCROOT" "$BROOT" "$CACHE" "$STAMPS" "$BUILD/bin" "$BUILD/toolbin"

# pkg-config files keep prefix=/usr so variables used for runtime paths
# (typelibdir, pkglibdir, gjs, dconf prefix, ...) stay correct.  The wrapper
# redirects -I/-L flags to the staging tree when the staged path exists, and
# rewrites only the girdir variable so g-ir-scanner finds staged GIRs.
cat > "$BUILD/bin/pkg-config" <<EOF
#!/usr/bin/env python3
import os, re, subprocess, sys
stage = "$STAGE"
args = sys.argv[1:]
r = subprocess.run(["/usr/bin/pkg-config"] + args,
                   capture_output=True, text=True)
out = r.stdout
build_vars = {
    "girdir", "pkgdatadir", "interfaces_dir", "glib_mkenums",
    "glib_genmarshal", "glib_compile_resources", "glib_compile_schemas",
    "gio_querymodules", "gdbus_codegen", "wayland_scanner",
}
var_args = [a for a in args if a.startswith("--variable=")]
if var_args:
    if any(a.split("=", 1)[1] in build_vars for a in var_args):
        p = re.sub(r"/+", "/", out.strip())
        cand = stage + p
        if p.startswith("/usr") and os.path.exists(cand):
            out = out.replace(out.strip(), cand)
else:
    tokens = out.split()
    new = []
    for tok in tokens:
        if tok.startswith("-I/usr/"):
            cand = stage + tok[2:]
            if os.path.exists(cand):
                tok = "-I" + cand
        elif tok.startswith("-L/usr/"):
            cand = stage + tok[2:]
            if os.path.exists(cand):
                tok = "-L" + cand
        new.append(tok)
    out = " ".join(new) + ("\n" if out.endswith("\n") else "")
sys.stdout.write(out)
sys.stderr.write(r.stderr)
sys.exit(r.returncode)
EOF
chmod 0755 "$BUILD/bin/pkg-config"

export PKG_CONFIG="$BUILD/bin/pkg-config"
export PKG_CONFIG_PATH="$STAGE/usr/lib/$TRIPLET/pkgconfig:$STAGE/usr/lib/pkgconfig:$STAGE/usr/share/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export LD_LIBRARY_PATH="$STAGE/usr/lib/$TRIPLET:$STAGE/usr/lib:$STAGE/lib/$TRIPLET:$STAGE/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LIBRARY_PATH="$STAGE/usr/lib/$TRIPLET:$STAGE/usr/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
export PATH="$BUILD/bin:$BUILD/toolbin:$PATH"
export GI_TYPELIB_PATH="$STAGE/usr/lib/$TRIPLET/girepository-1.0:$STAGE/usr/lib/girepository-1.0:$STAGE/usr/lib/$TRIPLET/mutter-51:$STAGE/usr/lib/gnome-shell:$STAGE/usr/lib/gnome-shell/girepository-1.0${GI_TYPELIB_PATH:+:$GI_TYPELIB_PATH}"
export XDG_DATA_DIRS="$STAGE/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
export GSETTINGS_SCHEMA_DIR="$STAGE/usr/share/glib-2.0/schemas"
export GIO_USE_VFS=local
# Avoid parallel g-ir-scanner processes racing on the shared user cache
# (and moving files across /tmp and /root filesystems).
export GI_SCANNER_DISABLE_CACHE=1

rewrite_pc() {
    :
}

refresh_toolbin() {
    rm -rf "$BUILD/toolbin"
    mkdir -p "$BUILD/toolbin"
    if [ ! -e /usr/bin/gjs ] && [ -x "$STAGE/usr/bin/gjs" ]; then
        ln -s "$STAGE/usr/bin/gjs" /usr/bin/gjs
    fi
    local name target real
    for name in \
        glib-compile-resources glib-compile-schemas glib-mkenums \
        glib-genmarshal gdbus-codegen gio-querymodules \
        gi-compile-repository gi-decompile-typelib gi-inspect-typelib \
        gresource gapplication gdbus gio gsettings wayland-scanner \
        dconf gtk4-update-icon-cache gtk4-builder-tool; do
        if [ -x "$STAGE/usr/lib/$TRIPLET/glib-2.0/$name" ]; then
            ln -sfn "$STAGE/usr/lib/$TRIPLET/glib-2.0/$name" \
                "$BUILD/toolbin/$name"
        elif [ -x "$STAGE/usr/bin/$name" ]; then
            real="$(readlink "$STAGE/usr/bin/$name" || true)"
            case "$real" in
                /usr/*)
                    if [ -e "$STAGE$real" ]; then
                        target="$STAGE$real"
                    else
                        target="$STAGE/usr/bin/$name"
                    fi
                    ;;
                *)
                    target="$STAGE/usr/bin/$name"
                    ;;
            esac
            ln -sfn "$target" "$BUILD/toolbin/$name"
        fi
    done
}

fetch_module() {
    python3 "$SRC/scripts/fetch-upstream-module.py" \
        "$LOCKFILE" "$1" "$SRCROOT/$1" "$CACHE"
}

apply_patch() {
    local module=$1
    local patch=$2
    echo "Applying $(basename "$patch") to $module"
    patch -p1 --batch --forward --directory="$SRCROOT/$module" < "$patch"
}

meson_build() {
    local module=$1
    local libdir=$2
    shift 2
    local src="$SRCROOT/$module"
    local bdir="$BROOT/$module"
    rm -rf "$bdir"
    refresh_toolbin
    meson setup "$bdir" "$src" \
        --prefix=/usr \
        --libdir="$libdir" \
        --libexecdir=libexec \
        --bindir=bin \
        --sbindir=sbin \
        --datadir=share \
        --localedir=share/locale \
        --sysconfdir=/etc \
        --localstatedir=/var \
        --buildtype=release \
        --default-library=shared \
        --wrap-mode=nodownload \
        "$@"
    meson compile -C "$bdir" -j "$(nproc)"
    DESTDIR="$STAGE" meson install -C "$bdir" --no-rebuild
    rewrite_pc
}

cmake_build() {
    local module=$1
    local libdir=$2
    shift 2
    local src="$SRCROOT/$module"
    local bdir="$BROOT/$module"
    rm -rf "$bdir"
    refresh_toolbin
    cmake -S "$src" -B "$bdir" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DLIB_INSTALL_DIR="/usr/$libdir" \
        -DSYSCONF_INSTALL_DIR=/etc \
        "$@"
    cmake --build "$bdir" -j "$(nproc)"
    DESTDIR="$STAGE" cmake --install "$bdir"
    rewrite_pc
}

build_module() {
    local module=$1
    if [ "${UPSTREAM_RESUME:-0}" = 1 ] && [ -f "$STAMPS/$module" ]; then
        echo "==> $module (already built)"
        return 0
    fi
    echo "==> building $module"
    fetch_module "$module"

    # accountsservice's generate-version.sh derives the version from the
    # checkout directory name when there is no .git metadata.
    if [ "$module" = accountsservice ]; then
        rm -rf "$SRCROOT/accountsservice-26.27.3"
        mv "$SRCROOT/accountsservice" "$SRCROOT/accountsservice-26.27.3"
        ln -s accountsservice-26.27.3 "$SRCROOT/accountsservice"
    fi

    case "$module" in
        wayland)
            meson_build wayland "lib/$TRIPLET" \
                -Ddocumentation=false -Dtests=false \
                -Ddocbook_validation=false -Ddtd_validation=false
            ;;
        wayland-protocols)
            meson_build wayland-protocols "lib/$TRIPLET" -Dtests=false
            ;;
        glib)
            meson_build glib "lib/$TRIPLET" \
                -Ddocumentation=false -Dman-pages=disabled \
                -Dtests=false -Dinstalled_tests=false \
                -Dintrospection=enabled -Dselinux=disabled \
                -Ddtrace=disabled -Dsystemtap=disabled \
                -Dsysprof=disabled -Dglib_debug=disabled \
                -Dmultiarch=true -Dgir_dir_prefix="lib/$TRIPLET" \
                -Dlibmount=enabled -Dlibelf=disabled
            ;;
        gsettings-desktop-schemas)
            apply_patch gsettings-desktop-schemas \
                "$PATCHES/gsettings-desktop-schemas-ubuntu-lock-on-suspend.patch"
            apply_patch gsettings-desktop-schemas \
                "$PATCHES/gsettings-desktop-schemas-brown-accent.patch"
            meson_build gsettings-desktop-schemas "lib/$TRIPLET" \
                -Dintrospection=true
            ;;
        pango)
            meson_build pango "lib/$TRIPLET" \
                -Ddocumentation=false -Dman-pages=false \
                -Dbuild-testsuite=false -Dbuild-examples=false \
                -Dintrospection=enabled -Dxft=disabled
            ;;
        glycin)
            # Build the complete glycin 2.2.6 set in one pass: the C
            # libraries, the gtk4 bindings, the image loaders and the
            # thumbnailer.  The lockfile splits these across the glycin,
            # libglycin and libglycin-gtk4 elements; the runtime snap needs
            # all of them and they share one source tree.  libglycin-gtk4
            # links the build-package gtk4 (4.22) and is ABI-compatible
            # with the gtk 4.24.2 built later in this script.
            # Resolute ships libjxl 0.11.1; the jpegxl crates pinned by
            # upstream require 0.11.2 but their 0.13.0/0.12.0 releases
            # target 0.11.1 with identical source.
            apply_patch glycin "$PATCHES/glycin-libjxl-0.11.1.patch"
            meson_build glycin "lib/$TRIPLET" \
                -Dlibglycin=true -Dlibglycin-gtk4=true \
                -Dglycin-loaders=true -Dglycin-thumbnailer=true \
                -Dtests=false -Dintrospection=true -Dvapi=false \
                -Dcapi_docs=false -Dpython_tests=false -Dlto=false
            ;;
        gdk-pixbuf)
            # gdk-pixbuf 2.44.8 with the glycin loader built into
            # libgdk_pixbuf.  No external loader modules are built or
            # installed; the glycin loader uses the libglycin and loaders
            # installed just before this module.
            meson_build gdk-pixbuf "lib/$TRIPLET" \
                -Dbuiltin_loaders=glycin -Dglycin=enabled \
                -Dthumbnailer=disabled \
                -Dpng=disabled -Dtiff=disabled \
                -Djpeg=disabled -Dgif=disabled -Dandroid=disabled \
                -Dothers=disabled -Dlegacy_xpm=disabled \
                -Dtests=false -Dinstalled_tests=false \
                -Ddocumentation=false -Dman=false \
                -Dintrospection=enabled
            ;;
        gtk)
            meson_build gtk "lib/$TRIPLET" \
                -Ddocumentation=false -Dman-pages=false \
                -Dbuild-demos=false -Dbuild-testsuite=false \
                -Dbuild-examples=false -Dbuild-tests=false \
                -Dintrospection=enabled -Dbroadway-backend=false \
                -Dmedia-gstreamer=enabled -Dvulkan=enabled \
                -Dsysprof=disabled -Dcloudproviders=disabled \
                -Dtracker=disabled -Dcolord=disabled \
                -Daccesskit=disabled -Dandroid-runtime=disabled
            ;;
        libadwaita)
            meson_build libadwaita "lib/$TRIPLET" \
                -Ddocumentation=false -Dgtk_doc=false \
                -Dtests=false -Dexamples=false \
                -Dintrospection=enabled -Dvapi=false -Dprofiling=false
            ;;
        dconf)
            meson_build dconf "lib/$TRIPLET" \
                -Dbash_completion=false -Dman=false -Dgtk_doc=false -Dvapi=false
            ;;
        gjs)
            apply_patch gjs "$PATCHES/gjs-low-memory-gc-thread.patch"
            meson_build gjs "lib/$TRIPLET" \
                -Dskip_gtk_tests=true -Dskip_dbus_tests=true \
                -Db_pch=false -Dinstalled_tests=false -Dprofiler=enabled
            # gnome-shell embeds the gjs program path in D-Bus service
            # files.  Make find_program('gjs') resolve to /usr/bin/gjs,
            # not to the staging path.
            if [ ! -e /usr/bin/gjs ] && [ -x "$STAGE/usr/bin/gjs" ]; then
                ln -s "$STAGE/usr/bin/gjs" /usr/bin/gjs
            fi
            ;;
        gnome-desktop)
            meson_build gnome-desktop "lib/$TRIPLET" \
                -Ddesktop_docs=false -Ddebug_tools=false \
                -Dgtk_doc=false -Dinstalled_tests=false \
                -Dintrospection=true -Dudev=enabled -Dsystemd=enabled \
                -Dbuild_gtk4=true -Dqr=enabled -Dlegacy_library=true
            ;;
        gexiv2)
            meson_build gexiv2 "lib/$TRIPLET" \
                -Dtests=false -Dgtk_doc=false -Dintrospection=false \
                -Dvapi=false -Dtools=false -Dpython3=false
            ;;
        tecla)
            meson_build tecla "lib/$TRIPLET" -Dwerror=false
            ;;
        accountsservice)
            meson_build accountsservice "lib/$TRIPLET" \
                -Dgdmconffile=/etc/gdm3/custom.conf \
                -Dadmin_group=sudo \
                -Dextra_admin_groups=adm,cdrom,dip,lpadmin,plugdev,sambashare,libvirtd \
                -Dintrospection=true -Dvapi=false -Ddocbook=false \
                -Dgtk_doc=false -Dtests=false -Dcreate_homed=false
            # The accountsservice provider snap owns the daemon and its
            # Ubuntu D-Bus/systemd integration; the runtime only provides the
            # client library, typelib and data.
            rm -f "$STAGE/usr/libexec/accounts-daemon" \
                "$STAGE/usr/lib/systemd/system/accounts-daemon.service" \
                "$STAGE/usr/share/dbus-1/system-services/org.freedesktop.Accounts.service" \
                "$STAGE/usr/share/dbus-1/system.d/org.freedesktop.Accounts.conf" \
                "$STAGE/usr/share/polkit-1/actions/org.freedesktop.accounts.policy" \
                "$STAGE/usr/lib/sysusers.d/accountsservice.conf" \
                "$STAGE/usr/lib/tmpfiles.d/accountsservice.conf"
            ;;
        gweather-locations)
            meson_build gweather-locations "lib/$TRIPLET"
            ;;
        libnotify)
            meson_build libnotify "lib/$TRIPLET" \
                -Dtests=false -Dman=false -Dgtk_doc=false \
                -Ddocbook_docs=disabled -Dintrospection=enabled
            ;;
        libsecret)
            meson_build libsecret "lib/$TRIPLET" \
                -Dmanpage=false -Dgtk_doc=false -Dintrospection=true \
                -Dvapi=false -Dtest_setup=disabled
            ;;
        libsoup)
            meson_build libsoup "lib/$TRIPLET" \
                -Dautobahn=disabled -Dntlm=disabled \
                -Dtests=false -Dinstalled_tests=false \
                -Ddocs=disabled -Dintrospection=enabled -Dvapi=disabled \
                -Dsysprof=enabled -Dtls_check=false
            ;;
        libgweather)
            meson_build libgweather "lib/$TRIPLET" \
                -Dgtk_doc=false -Dtests=false -Dintrospection=true \
                -Denable_vala=false
            ;;
        gcr)
            # gcr4 4.4.1 from the manifest's sdk/gcr element.  Keep the
            # GTK4 viewer and ssh-agent helper the session uses; skip docs
            # and Vala bindings.
            meson_build gcr "lib/$TRIPLET" \
                -Dgtk_doc=false -Dintrospection=true -Dvapi=false \
                -Dgtk4=true -Dssh_agent=true -Dsystemd=enabled
            ;;
        gnome-keyring)
            # Match the provd-snap build: the runtime session needs the
            # daemon, its stores, schemas and activation files, not PAM,
            # systemd socket activation, SELinux, man pages or ssh-agent.
            meson_build gnome-keyring "lib/$TRIPLET" \
                -Dpam=false -Dsystemd=disabled -Dselinux=disabled \
                -Dmanpage=false -Dssh-agent=false -Dlibcap-ng=disabled
            ;;
        gnome-autoar)
            meson_build gnome-autoar "lib/$TRIPLET" \
                -Dintrospection=enabled -Dvapi=false \
                -Dtests=false -Ddocs=false
            ;;
        gnome-bluetooth)
            meson_build gnome-bluetooth "lib/$TRIPLET" \
                -Dgtk_doc=false -Dintrospection=true -Dsendto=false
            ;;
        gnome-online-accounts)
            meson_build gnome-online-accounts "lib/$TRIPLET" \
                -Ddocumentation=false -Dman=false \
                -Dintrospection=true -Dvapi=false
            ;;
        msgraph)
            meson_build msgraph "lib/$TRIPLET" \
                -Dtests=false -Dgtk_doc=false -Dintrospection=true
            ;;
        evolution-data-server)
            # EDS is CMake-built and 3.62 bumps libcamel and
            # libedataserver SONAMEs.  Keep the introspection typelibs and
            # GSettings schemas, skip docs, tests, examples and the
            # WebKitGTK OAuth2 UI (the snap ships no WebKitGTK and GOA
            # handles OAuth2).  Do not install systemd user units: the
            # content snap did not ship them before and the host user
            # manager cannot exec the unit paths.
            cmake_build evolution-data-server "lib/$TRIPLET" \
                -DENABLE_GTK=ON -DENABLE_GTK4=ON \
                -DENABLE_OAUTH2_WEBKITGTK=OFF \
                -DENABLE_OAUTH2_WEBKITGTK4=OFF \
                -DENABLE_INTROSPECTION=ON \
                -DENABLE_VALA_BINDINGS=OFF \
                -DENABLE_GOA=ON -DENABLE_WEATHER=ON \
                -DWITH_GWEATHER4=ON -DWITH_LIBDB=OFF \
                -DENABLE_SMIME=ON -DENABLE_CANBERRA=ON \
                -DENABLE_TESTS=OFF -DENABLE_INSTALLED_TESTS=OFF \
                -DENABLE_GTK_DOC=OFF -DENABLE_GI_DOCGEN=OFF \
                -DWITH_PRIVATE_DOCS=OFF -DENABLE_EXAMPLES=OFF \
                -DENABLE_MAINTAINER_MODE=OFF \
                -DWITH_SYSTEMDUSERUNITDIR=no
            # EDS 3.62 links the public libraries against libedbus-private.so
            # from its private libdir.  Expose it in the main libdir too so
            # consumers link and the confined session namespace (which only
            # puts the main libdir on LD_LIBRARY_PATH) can load it.
            test -e "$STAGE/usr/lib/$TRIPLET/evolution-data-server/libedbus-private.so"
            ln -sfn evolution-data-server/libedbus-private.so \
                "$STAGE/usr/lib/$TRIPLET/libedbus-private.so"
            ;;
        gnome-settings-daemon)
            apply_patch gnome-settings-daemon \
                "$PATCHES/gnome-settings-daemon-media-keys-terminal.patch"
            apply_patch gnome-settings-daemon \
                "$PATCHES/gnome-settings-daemon-calculator-snap-desktop.patch"
            meson_build gnome-settings-daemon /usr/lib \
                -Dsystemd=true -Dsystemd-units=true \
                -Dgcr3=false -Dcolord=true -Dcups=true \
                -Dnetwork_manager=true -Dsmartcard=true \
                -Dusb-protection=true -Dwwan=true -Dxwayland=true \
                -Drfkill=true -Dalsa=true -Dgudev=true -Delogind=false
            ;;
        mutter)
            apply_patch mutter \
                "$PATCHES/mutter-window-snapd-application-id.patch"
            meson_build mutter "lib/$TRIPLET" \
                -Dxwayland_initfd=enabled -Dprofiler=false \
                -Ddocs=false -Dtests=disabled \
                -Dcogl_tests=false -Dclutter_tests=false \
                -Dmutter_tests=false -Dinstalled_tests=false \
                -Dkvm_tests=false -Ddevkit=disabled \
                -Dintrospection=true -Dremote_desktop=true \
                -Dxwayland=true -Dlibgnome_desktop=true \
                -Dlibwacom=true -Dstartup_notification=true \
                -Dsound_player=true -Dfonts=true -Dbash_completion=false
            ;;
        gnome-shell)
            apply_patch gnome-shell "$PATCHES/gnome-shell-debug-flags.patch"
            apply_patch gnome-shell "$PATCHES/gnome-shell-session-modes.patch"
            (
                cd "$SRCROOT/gnome-shell"
                env MESON_SOURCE_ROOT="$PWD" MESON_DIST_ROOT="$PWD" \
                    python3 build-aux/generate-stylesheets.py
            )
            meson_build gnome-shell /usr/lib \
                -Dportal_helper=false -Dman=false -Dgtk_doc=false \
                -Dtests=false -Dnetworkmanager=true -Dsystemd=true \
                -Dextensions-tool:bash_completion=disabled \
                -Dcamera_monitor=true
            install -D -m 0644 "$PATCHES/ubuntu.json" \
                "$STAGE/usr/share/gnome-shell/modes/ubuntu.json"
            ;;
        gnome-session)
            apply_patch gnome-session "$PATCHES/gnome-session-ubuntu-sessions.patch"
            apply_patch gnome-session "$PATCHES/gnome-session-ignore-gsettings-region.patch"
            meson_build gnome-session "lib/$TRIPLET" \
                -Dmimeapps=false -Ddocbook=false -Dman=false
            ;;
        gnome-control-center)
            meson_build gnome-control-center "lib/$TRIPLET" \
                -Ddocumentation=false -Dtests=false -Dmalcontent=true \
                -Dlocation-services=enabled -Dprivileged_group=sudo \
                -Dsnap=true -Dibus=true -Dssh_socket_activation=false \
                -Ddeprecated-declarations=disabled
            ;;
        gvfs)
            meson_build gvfs "lib/$TRIPLET" \
                -Dgoogle=false -Dprivileged_group=sudo \
                -Dman=false -Dinstalled_tests=false \
                -Dunit_tests=false -Ddevel_utils=false
            ;;
        tinysparql)
            meson_build tinysparql "lib/$TRIPLET" \
                -Davahi=disabled -Dunicode_support=icu -Dstemmer=disabled \
                -Ddocs=false -Dman=false -Dtests=false \
                -Dvapi=disabled -Dintrospection=enabled \
                -Dbash_completion=false
            ;;
        localsearch)
            meson_build localsearch "lib/$TRIPLET" \
                -Diptc=disabled -Dman=false \
                -Dfunctional_tests=false -Dsandbox_tests=false
            ;;
        nautilus)
            # Nautilus 51.2 is also the GNOME FileChooser portal backend.
            # fetch-upstream-module.py places the lockfile's pinned libgxdp
            # subproject in subprojects/libgxdp; no Ubuntu patches.
            meson_build nautilus "lib/$TRIPLET" \
                -Ddocs=false -Dtests=none -Dselinux=disabled \
                -Dcloudproviders=disabled -Dextensions=true \
                -Dintrospection=true
            ;;
        gnome-terminal)
            # Upstream 3.60.0 replaces the Resolute 3.58.0 deb; no Ubuntu
            # patches.  Keep the system VTE 2.91 dependency instead of the
            # bundled subproject, and skip docs/help and the Nautilus
            # extension.
            meson_build gnome-terminal "lib/$TRIPLET" \
                -Dnautilus_extension=false -Ddocs=false \
                -Dsearch_provider=true -Ddbg=false
            ;;
        xdg-desktop-portal)
            while IFS= read -r portal_patch; do
                [ -n "$portal_patch" ] || continue
                case "$portal_patch" in
                    \#*) continue ;;
                esac
                apply_patch xdg-desktop-portal \
                    "$PATCHES/xdg-desktop-portal/$portal_patch"
            done < "$PATCHES/xdg-desktop-portal/series"
            apply_patch xdg-desktop-portal \
                "$PATCHES/xdg-desktop-portal-defer-backend-activation.patch"
            meson_build xdg-desktop-portal "lib/$TRIPLET" \
                -Dtests=disabled -Ddocumentation=disabled \
                -Dman-pages=disabled -Dflatpak-interfaces=enabled \
                -Dflatpak-interfaces-dir=/usr/share/dbus-1/interfaces \
                -Dgeoclue=enabled -Dgudev=enabled -Dsystemd=enabled \
                -Dinstalled-tests=false
            ;;
        xdg-desktop-portal-gnome)
            meson_build xdg-desktop-portal-gnome "lib/$TRIPLET" \
                -Dlibgxdp:tests=false -Dsystemd=enabled
            ;;
        xdg-desktop-portal-gtk)
            meson_build xdg-desktop-portal-gtk "lib/$TRIPLET" \
                -Dappchooser=disabled -Dlockdown=disabled \
                -Dsettings=disabled -Dwallpaper=disabled
            ;;
        gdm)
            apply_patch gdm "$PATCHES/gdm-auth-config-debian.patch"
            meson_build gdm "lib/$TRIPLET" \
                -Ddefault-pam-config=none \
                -Dlibaudit=disabled -Dplymouth=enabled \
                -Dselinux=disabled -Dgroup=gdm \
                -Dsysconfsubdir=gdm3 -Dcustom-conf=/etc/gdm3/custom.conf \
                -Ddmconfdir=/etc/dm \
                -Drun-dir=/run/gdm3 -Dpid-file=/run/gdm3.pid \
                -Dworking-dir=/var/lib/gdm3 -Dlog-dir=/var/log/gdm3 \
                -Ddefaults-conf=/usr/share/gdm/defaults.conf \
                -Dlang-file=/etc/default/locale \
                -Ddistro=debian -Dgdm-xsession=true -Dx11-support=true \
                -Dat-spi-registryd-dir=/usr/lib/at-spi \
                -Ddbus-sys=/usr/share/dbus-1/system.d \
                -Dpam-mod-dir="/usr/lib/$TRIPLET/security"
            # Ubuntu ships the daemon as /usr/sbin/gdm3 and runs the
            # packaging generate-config helper before starting it.
            if [ -f "$STAGE/usr/sbin/gdm" ]; then
                mv "$STAGE/usr/sbin/gdm" "$STAGE/usr/sbin/gdm3"
            fi
            install -D -m 0755 "$FILES/gdm/generate-config" \
                "$STAGE/usr/share/gdm/generate-config"
            install -D -m 0644 "$FILES/gdm/greeter.dconf-defaults" \
                "$STAGE/usr/share/gdm/greeter.dconf-defaults"
            install -D -m 0644 "$FILES/gdm/greeter.dconf-defaults" \
                "$STAGE/usr/share/gdm/dconf/90-debian-settings"
            install -D -m 0644 "$SRCROOT/gdm/data/dconf/defaults/00-upstream-settings" \
                "$STAGE/usr/share/gdm/dconf/00-upstream-settings"
            install -D -m 0644 "$SRCROOT/gdm/data/dconf/defaults/locks/00-upstream-settings-locks" \
                "$STAGE/usr/share/gdm/dconf/locks/00-upstream-settings-locks"
            for unitdir in \
                snap.prompting-client.daemon.service.d \
                snapd.session-agent.socket.d; do
                install -D -m 0644 "$FILES/gdm/70-gdm-skip.conf" \
                    "$STAGE/usr/lib/systemd/user/$unitdir/70-gdm-skip.conf"
            done
            if [ -e "$STAGE/usr/share/dconf/profile/gdm" ]; then
                ln -sfn gdm "$STAGE/usr/share/dconf/profile/Debian-gdm"
            fi
            ;;
        *)
            echo "Unknown module: $module" >&2
            exit 1
            ;;
    esac

    touch "$STAMPS/$module"
    echo "==> built $module"
}

build_ubuntu_extensions() {
    if [ "${UPSTREAM_RESUME:-0}" = 1 ] && [ -f "$STAMPS/gnome-shell-ubuntu-extensions" ]; then
        echo "==> gnome-shell-ubuntu-extensions (already built)"
        return 0
    fi
    echo "==> building gnome-shell-ubuntu-extensions 51 (Tenacious source)"
    local version="51.27.04.1ubuntu"
    local filename="gnome-shell-ubuntu-extensions_${version}.tar.xz"
    local sha256="67066515e7eaea4fe12f2746ab8db5ac99f33da3f6852492fa8cd85b18fd05f7"
    local url="https://archive.ubuntu.com/ubuntu/pool/main/g/gnome-shell-ubuntu-extensions/$filename"
    local tar_dir="$CACHE/tarballs"
    local src="$SRCROOT/gnome-shell-ubuntu-extensions"
    local bdir="$BROOT/gnome-shell-ubuntu-extensions"
    mkdir -p "$tar_dir"
    local tar_path="$tar_dir/$filename"
    if [ ! -f "$tar_path" ] || \
       [ "$(sha256sum "$tar_path" | cut -d' ' -f1)" != "$sha256" ]; then
        curl -fsSL --retry 3 --retry-delay 2 -o "$tar_path" "$url"
    fi
    [ "$(sha256sum "$tar_path" | cut -d' ' -f1)" = "$sha256" ]
    rm -rf "$src"
    mkdir -p "$src"
    tar -xf "$tar_path" -C "$src" --strip-components=1
    rm -rf "$bdir"
    meson setup "$bdir" "$src" \
        --prefix=/usr --libdir="lib/$TRIPLET" --datadir=share \
        --localedir=share/locale --buildtype=release \
        --wrap-mode=nodownload
    meson compile -C "$bdir" -j "$(nproc)"
    DESTDIR="$STAGE" meson install -C "$bdir" --no-rebuild
    rewrite_pc
    touch "$STAMPS/gnome-shell-ubuntu-extensions"
    echo "==> built gnome-shell-ubuntu-extensions"
}

MODULES=(
    wayland
    wayland-protocols
    glib
    gsettings-desktop-schemas
    pango
    glycin
    gdk-pixbuf
    gtk
    libadwaita
    dconf
    gjs
    gnome-desktop
    gexiv2
    tecla
    accountsservice
    gweather-locations
    libnotify
    libsecret
    libsoup
    libgweather
    gcr
    gnome-keyring
    gnome-autoar
    gnome-bluetooth
    gnome-online-accounts
    msgraph
    evolution-data-server
    gnome-settings-daemon
    mutter
    gnome-shell
    gnome-session
    gnome-control-center
    gvfs
    tinysparql
    localsearch
    nautilus
    gnome-terminal
    xdg-desktop-portal
    xdg-desktop-portal-gnome
    xdg-desktop-portal-gtk
    gdm
)

if [ -n "${UPSTREAM_MODULES:-}" ]; then
    read -r -a MODULES <<< "$UPSTREAM_MODULES"
fi

for module in "${MODULES[@]}"; do
    if [ "$module" = gnome-shell-ubuntu-extensions ]; then
        continue
    fi
    build_module "$module"
done

if [ -z "${UPSTREAM_MODULES:-}" ] || \
   [[ " ${UPSTREAM_MODULES:-} " == *" gnome-shell-ubuntu-extensions "* ]] || \
   [ "${UPSTREAM_ALWAYS_EXTENSIONS:-0}" = 1 ]; then
    build_ubuntu_extensions
fi

if [ "${UPSTREAM_SKIP_DEBS:-0}" != 1 ]; then
    echo "==> adding filtered Resolute support package closure"
    python3 "$SRC/scripts/stage-resolute-debs.py" \
        --base-packages-file "$FILES/core26-base-packages.txt" \
        --roots-file "$FILES/resolute-roots.txt" \
        --rebuilt-sources-file "$FILES/rebuilt-source-packages.txt" \
        --explicit-base-roots "fonts-ubuntu,xkb-data,rust-coreutils" \
        --keep-binary-packages "libaccountsservice0,libgexiv2-2" \
        --exclude-binary-packages "heif-gdk-pixbuf,libjxl-gdk-pixbuf,webp-pixbuf-loader,librsvg2-common,heif-thumbnailer" \
        --stage "$STAGE" \
        --work-dir "$BUILD/resolute-debs"
fi

if [ -d "$FILES/gsettings" ]; then
    install -d "$STAGE/usr/share/glib-2.0/schemas"
    install -m 0644 "$FILES"/gsettings/*.gschema.override \
        "$STAGE/usr/share/glib-2.0/schemas/"
fi

echo "==> upstream GNOME stack staged in $STAGE"
