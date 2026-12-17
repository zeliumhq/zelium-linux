# A template: package/mkdeb.sh fills in the package version (0.23.0.1+z1, no dashes allowed)
# and zelium's version (0.23.0.1-z1, as in the tarball's name). Adapted from helium-linux's
# helium-bin.spec.
%define version @PACKAGE_VERSION@
%define zelium_version @ZELIUM_VERSION@
%global debug_package %{nil}

Name:    zelium-bin
Summary: A native, sidebar-first web browser
Version: %{version}
Release: 1%{?dist}
Group:   web
License: GPL-3.0
URL:     https://github.com/zeliumhq/zelium
Source0: zelium-%{zelium_version}-x86_64_linux.tar.xz
Source1: zelium-%{zelium_version}-arm64_linux.tar.xz
Source2: io.github.zeliumhq.zelium.metainfo.xml

%if 0%{?debbuild}
Packager: The Zelium Authors <noreply@zelium.invalid>
Provides: www-browser
%endif

# Based on chrome/installer/linux/{debian,rpm}/additional_deps
# We do not recommend libgtk* because we don't use it by default.
# If the user wants GTK, they can install the relevant lib
# (and they already likely have them installed by default on a desktop install anyways).
Recommends: ca-certificates, xdg-utils
%if 0%{?debbuild}
Recommends: fonts-liberation, libvulkan1
%else
Recommends: liberation-fonts, vulkan-loader
%endif

%description
A native, sidebar-first web browser: Zen's and Arc's way of browsing on Helium,
built in Chromium's own native interface.

%prep
%ifarch x86_64 amd64
%setup -q -n zelium-%{zelium_version}-x86_64_linux
%endif

%ifarch aarch64 arm64
%setup -q -T -b 1 -n zelium-%{zelium_version}-arm64_linux
%endif

%build
# We are using prebuilt binaries

%install
%define zelium_base /opt/zelium
%define zeliumdir %{buildroot}%{zelium_base}

mkdir -p %{zeliumdir} \
         %{buildroot}%{_bindir} \
         %{buildroot}%{_datadir}/applications \
         %{buildroot}%{_datadir}/metainfo

cp -a . %{zeliumdir}

%if 0%{?debbuild}
sed -Ei "s/(CHROME_VERSION_EXTRA=).*/\1deb/" \
    %{zeliumdir}/zelium-wrapper
%else
sed -Ei "s/(CHROME_VERSION_EXTRA=).*/\1rpm/" \
    %{zeliumdir}/zelium-wrapper
%endif

# The icon in every size the tarball has (product_logo_<size>.png, 16 to 256 px with 22 px; the
# build's 256 px one alone from a zelium without its own logo), so a panel takes the one drawn for
# its size.
for icon in product_logo_*.png; do
    size=$(basename "$icon" .png)
    size=${size#product_logo_}
    case "$size" in
        ''|*[!0-9]*) continue ;;
    esac
    install -D -m 644 "$icon" \
        %{buildroot}%{_datadir}/icons/hicolor/${size}x${size}/apps/zelium.png
done

install -m 644 %{zeliumdir}/zelium.desktop \
    %{buildroot}%{_datadir}/applications/

install -m 644 %{SOURCE2} \
    %{buildroot}%{_datadir}/metainfo/io.github.zeliumhq.zelium.metainfo.xml

ln -sf %{zelium_base}/zelium-wrapper \
    %{buildroot}%{_bindir}/zelium

%files
%defattr(-,root,root,-)
%{zelium_base}/
%{_bindir}/zelium
%{_datadir}/applications/zelium.desktop
%{_datadir}/metainfo/io.github.zeliumhq.zelium.metainfo.xml
%{_datadir}/icons/hicolor/*/apps/zelium.png

%post
# Refresh icon cache and update desktop database
/usr/bin/update-desktop-database > /dev/null 2>&1 || :
/bin/touch --no-create %{_datadir}/icons/hicolor > /dev/null 2>&1 || :

if command -v apparmor_parser > /dev/null 2>&1 && [ -d /etc/apparmor.d ]; then
    cp %{zelium_base}/apparmor.cfg /etc/apparmor.d/zelium-bin
    apparmor_parser -r -W -T /etc/apparmor.d/zelium-bin || :
fi

%postun
# Refresh icon cache and update desktop database
/usr/bin/update-desktop-database > /dev/null 2>&1 || :
case "$1" in
    0|remove|purge)
        /bin/touch --no-create %{_datadir}/icons/hicolor > /dev/null 2>&1
        /usr/bin/gtk-update-icon-cache %{_datadir}/icons/hicolor > /dev/null 2>&1 || :

        if [ -f /etc/apparmor.d/zelium-bin ]; then
            if command -v apparmor_parser > /dev/null 2>&1; then
                apparmor_parser -R /etc/apparmor.d/zelium-bin || :
            fi
            rm -f /etc/apparmor.d/zelium-bin
        fi
        ;;
esac

%posttrans
/usr/bin/gtk-update-icon-cache %{_datadir}/icons/hicolor > /dev/null 2>&1 || :

%changelog
%if "%{_vendor}" != "debbuild"
%autochangelog
%endif
