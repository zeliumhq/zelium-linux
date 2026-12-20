# Packaging image: AppImage (appimagetool), .deb (debbuild), stripping and signing.
# From helium-linux's docker/package.Dockerfile; appimagetool is fetched from its fixed release URL
# instead of through the GitHub API, which rate-limits shared runner IPs. The base is pinned like
# build.Dockerfile's, without an apt upgrade.
FROM debian:trixie-slim@sha256:353279db7fe205451ab3aaf24621c31ce51c344b72fc8a1e9e8003dc03833747

ARG UID=1000
ARG GID=$UID

## Set deb to non-interactive mode; a download that fails is tried 5 times
RUN echo 'debconf debconf/frontend select Noninteractive' | debconf-set-selections && export DEBIAN_FRONTEND=noninteractive
RUN echo 'Acquire::Retries "5";' > /etc/apt/apt.conf.d/80retries
RUN apt -y update

## Install system dependencies
RUN apt -y install binutils elfutils desktop-file-utils dpkg dpkg-dev fakeroot file git imagemagick wget xz-utils pv curl jq python3 zip zsync gnupg perl make liblocale-gettext-perl

## Install Chromium runtime libraries for debbuild resolution
RUN apt -y install --no-install-recommends \
    libasound2t64 libatk-bridge2.0-0 libatk1.0-0 libatspi2.0-0 \
    libcairo2 libcups2t64 libdbus-1-3 libdrm2 libexpat1 libgbm1 \
    libglib2.0-0t64 libgtk-3-0t64 libnspr4 libnss3 libpango-1.0-0 \
    libudev1 libvulkan1 libx11-6 libxcb1 libxcomposite1 libxdamage1 \
    libxext6 libxfixes3 libxkbcommon0 libxrandr2

# debbuild discovers libraries in filesystem order. Sort only auto-detected dependencies
# before it writes DEBIAN/control. Keep the spec's explicit dependencies in their given order.
COPY debbuild-sort.patch /tmp/debbuild-sort.patch
RUN for attempt in 1 2 3 4 5; do \
        git clone --depth 1 --branch 24.12.0 https://github.com/debbuild/debbuild.git /tmp/debbuild \
            && break; \
        rm -rf /tmp/debbuild; \
        [ "$attempt" -lt 5 ] || exit 1; \
        sleep $((attempt * 10)); \
    done \
    && cd /tmp/debbuild \
    && git checkout 65c140bf902aa4860709a899a0f197fd7aa05e56 \
    && git apply /tmp/debbuild-sort.patch \
    && perl configure --prefix=/usr \
    && make \
    && make install \
    && rm -rf /tmp/debbuild

ARG APPIMAGETOOL_VERSION=1.9.0

RUN curl --fail --location --retry 5 --retry-all-errors --retry-delay 10 \
    -o /usr/bin/appimagetool-$(uname -m).AppImage \
    https://github.com/AppImage/appimagetool/releases/download/${APPIMAGETOOL_VERSION}/appimagetool-$(uname -m).AppImage

RUN cat <<EOF | (cd /usr/bin; sha256sum -c --strict --ignore-missing)
    46fdd785094c7f6e545b61afcfb0f3d98d8eab243f644b4b17698c01d06083d1  appimagetool-x86_64.AppImage
    04f45ea45b5aa07bb2b071aed9dbf7a5185d3953b11b47358c1311f11ea94a96  appimagetool-aarch64.AppImage
EOF

RUN mv /usr/bin/appimagetool-$(uname -m).AppImage /usr/bin/appimagetool

RUN chmod +x /usr/bin/appimagetool

## appimagetool downloads the AppImage runtime from GitHub each time it runs, without retrying, at
## the very end of a day-long build, and takes whatever type2-runtime's moving "continuous" release
## holds. Fetch a dated release here instead (docker-package.sh retries the image build), for both
## architectures, and check each file's SHA-256 (the release's own digests, and its files verify
## against type2-runtime's signing key); scripts/package.sh hands it over with --runtime-file.
ARG TYPE2_RUNTIME_RELEASE=20251108
RUN mkdir -p /opt/appimage-runtime && for arch in x86_64 aarch64; do \
        curl --fail --location --retry 5 --retry-all-errors --retry-delay 10 \
            -o /opt/appimage-runtime/runtime-$arch \
            https://github.com/AppImage/type2-runtime/releases/download/${TYPE2_RUNTIME_RELEASE}/runtime-$arch \
        || exit 1; \
    done
RUN cat <<EOF | (cd /opt/appimage-runtime; sha256sum -c --strict)
    2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d  runtime-x86_64
    00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444  runtime-aarch64
EOF

# create builder user
RUN if ! getent group "${GID}" >/dev/null; then \
        groupadd -g "${GID}" builder; \
    fi && \
    useradd -d /home/builder -g "${GID}" -u "${UID}" -m builder

USER builder

## Create and set WORKDIR to mount in docker build
WORKDIR /repo
