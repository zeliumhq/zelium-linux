# Builder image: Debian trixie with what a Chromium build and Helium's tools need.
# From helium-linux's docker/build.Dockerfile; zelium adds `patch` (scripts/sync_patches.py)
# explicitly instead of relying on dpkg-dev to pull it in, and leaves out sccache: on
# GitHub-hosted runners the Actions cache it would use holds a fraction of a Chromium build's
# objects, and in zelium's chained builds it never got a single hit.
#
# The base is pinned to the digest of the multi-arch image index (amd64 and arm64 resolve from it);
# Dependabot proposes new digests for both Dockerfiles together. There is no apt-get upgrade:
# the base's packages are the pinned ones, and apt-get install brings in newer dependencies where
# a package needs them.
FROM debian:trixie-slim@sha256:353279db7fe205451ab3aaf24621c31ce51c344b72fc8a1e9e8003dc03833747

ARG UID=1000
ARG GID=$UID

# set deb to non-interactive mode; a download that fails is tried 5 times
RUN echo 'debconf debconf/frontend select Noninteractive' | debconf-set-selections && export DEBIAN_FRONTEND=noninteractive
RUN echo 'Acquire::Retries "5";' > /etc/apt/apt.conf.d/80retries
RUN apt-get -y update

# install all needed distro packages
RUN apt-get -y install bison ca-certificates curl debhelper desktop-file-utils flex gsettings-desktop-schemas-dev imagemagick \
  libasound2-dev libavcodec-dev libavformat-dev libavutil-dev libcap-dev libcups2-dev libcurl4-openssl-dev libdrm-dev \
  libegl1-mesa-dev libelf-dev libevent-dev libexif-dev libflac-dev libgbm-dev libgcrypt20-dev libgl1-mesa-dev libgles2-mesa-dev \
  libglew-dev libglib2.0-dev libglu1-mesa-dev libgtk-3-dev libhunspell-dev libjpeg-dev libjs-jquery-flot libjsoncpp-dev \
  libkrb5-dev liblcms2-dev libminizip-dev libmodpbase64-dev libnspr4-dev libnss3-dev libopenjp2-7-dev libopus-dev libpam0g-dev \
  libpci-dev libpipewire-0.3-dev libpng-dev libpulse-dev libre2-dev libsnappy-dev libspeechd-dev libudev-dev libusb-1.0-0-dev \
  libva-dev libvpx-dev libwebp-dev libx11-xcb-dev libxcb-dri3-dev libxshmfence-dev libxslt1-dev libxss-dev libxt-dev libxtst-dev\
  mesa-common-dev pkg-config python3-jinja2 python3-setuptools python3-xcbgen python-is-python3 qtbase5-dev \
  uuid-dev valgrind wdiff x11-apps xcb-proto xfonts-base xvfb xz-utils yasm zstd

RUN apt-get -y install git patch python3-pillow python3-requests rsync sudo vim

# create builder user
RUN if ! getent group "${GID}" >/dev/null; then \
        groupadd -g "${GID}" builder; \
    fi && \
    useradd -d /home/builder -g "${GID}" -u "${UID}" -m builder

ENV GOPATH=/tmp/go
ENV GOCACHE=/tmp/go-build-cache
ENV HOME=/tmp/home

USER builder
WORKDIR /repo
