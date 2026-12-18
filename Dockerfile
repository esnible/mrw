# A more capable moca remote worker: adds language toolchains, package
# managers, and a headless Chromium for Playwright.
#
# What the base image (0.12.0) provides:
#   - Red Hat UBI 9 minimal (RHEL 9.9); the package manager is microdnf
#   - runs as UID 1001, GID 0 (works with OpenShift's arbitrary UIDs)
#   - HOME=/home/sandbox, WORKDIR=/workspace
#   - ENTRYPOINT ["/usr/local/bin/remote-worker"]
#
# How this file is laid out:
#   - All versions and checksums are in the block below. To bump a tool,
#     change its version and checksums there; tests/smoke.sh reads the
#     *_VERSION values from this file to check the result.
#   - Each toolchain is installed in its own stage under /opt (Go goes in
#     /usr/local/go). Stages are cached separately, and BuildKit builds
#     them in parallel.
#   - The final stage installs system packages, including Ruby (Red Hat's
#     ruby module from the UBI repos), and copies each toolchain in.
#
# Runtime layout:
#   - The image works with a read-only root filesystem and a persistent
#     /workspace volume. HOME is /workspace/.home, so package caches and
#     per-user installs (`npm -g`, `pip install`, `cargo install`,
#     `gem install`, `nvm install`, rustup toolchains) persist there. The
#     entrypoint (rootfs/usr/local/bin/mrw-entrypoint) sets HOME up at
#     start, then runs the worker.
#   - The image also works where its ENV isn't applied, e.g. a runtime that
#     starts processes with its own fixed PATH. Every toolchain command has a
#     symlink in /usr/local/bin, and the tools' own config files in the image
#     (npmrc, go.env, RubyGems defaults, pip.conf) point at the same
#     locations as the ENV does.
#   - Toolchains stay in /opt, owned by 1001:0 and group-writable for
#     deployments where the root filesystem is writable. Ruby is a system
#     package in /usr, owned by root; gems install to HOME either way.

# --- Runtime home ---------------------------------------------------------------
# Persistent home for the runtime user (see "Runtime home and environment"
# below). The tool config files written in the stages use it too.
ARG MRW_HOME=/workspace/.home

# --- Versions and checksums --------------------------------------------------
ARG NODE_VERSION=22.23.5
ARG NODE_SHA256_AMD64=cdeb8670a0c81f51b4dc4ac61919f9b1ad917b304bf8221eb939570663d240f8
ARG NODE_SHA256_ARM64=2babb9eb5264860d540849f4b064a6fbdebcdc323657d9d382ce23d313fd5e09
ARG NPM_VERSION=10.9.9
ARG PNPM_VERSION=10.28.0
ARG YARN_VERSION=1.22.22
ARG PLAYWRIGHT_VERSION=1.66.0

ARG BUN_VERSION=1.4.4
ARG BUN_SHA256_AMD64=bf8ccbfb2b0b80159e0f9a6d15c55317add8077534dbc6130a3edb52fccb395c
ARG BUN_SHA256_ARM64=baa6bb36f51d6e58561e02bbea825038a9df454f673d6d776e8bbf86f8c7850e

ARG NVM_VERSION=0.41.0
ARG NVM_SHA256=532560c9ecc6ef484279fcc1c600e9346537bc7913b891ffd0ec0caca5072694

ARG PYTHON_VERSION=3.13.18
# python-build-standalone release that contains PYTHON_VERSION. (uv 0.11.32
# predates Python 3.13.18, so `uv python install` can't fetch it.)
ARG PYTHON_BUILD=20261201
ARG PYTHON_SHA256_AMD64=6b9a3ca15bd1a14613d89ad374d7bd2e020e7a5ac7df2ad0159fd10d8605a182
ARG PYTHON_SHA256_ARM64=13df21530cd9a7b6eb08dc9ee3d8a20ddfc68bf4ab8b06c209d026d59a893291
ARG PIP_VERSION=24.0
ARG POETRY_VERSION=2.4.3
ARG UV_VERSION=0.11.32
ARG UV_SHA256_AMD64=aab924fd522efd06f1c5f3b93a243864fc453132c94b2dc49f1371b528a4b967
ARG UV_SHA256_ARM64=4d4fa08d95b06642e5800df6a22bd71455f23f988269e18da2847971d8c0bf31

ARG RUST_VERSION=1.97.0
ARG RUSTUP_VERSION=1.29.3
ARG RUSTUP_SHA256_AMD64=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55
ARG RUSTUP_SHA256_ARM64=9f608c142e0e38a78957d0661ba1dfaf0b6fb37184cfaa4b9a0aa57af6184282

ARG GO_VERSION=1.27.5
ARG GO_SHA256_AMD64=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
ARG GO_SHA256_ARM64=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb

# Red Hat's ruby module stream in UBI 9 (installed in the final stage). The
# patch release, RubyGems, and Bundler are whatever the stream has when the
# layer is built; UBI's repos keep only the latest build, so they can't be
# pinned exactly.
ARG RUBY_VERSION=3.3

# Eclipse Temurin. The release tag is jdk-${JAVA_VERSION}+${JAVA_BUILD}.
ARG JAVA_VERSION=21.0.13
ARG JAVA_BUILD=9
ARG JAVA_SHA256_AMD64=d7f5d5cf865a2902b70ff549b97586a7d3f234e016f041ab447ea740c7d66d1c
ARG JAVA_SHA256_ARM64=e3522e707fc7dbe2a72c30746b1e7068301a0213ecd213d4491f35a14eb55578
ARG MAVEN_VERSION=3.9.11
ARG MAVEN_SHA512=bcfe4fe305c962ace56ac7b5fc7a08b87d5abd8b7e89027ab251069faebee516b0ded8961445d6d91ec1985dfe30f8153268843c89aa392733d1a3ec956c9978
ARG GRADLE_VERSION=8.14.3
ARG GRADLE_SHA256=bd71102213493060956ec229d946beee57158dbd89d0e62b91bca0fa2c5f3531

# --- Base ---------------------------------------------------------------------
# Pinned by tag and digest. Dependabot opens PRs that update both.
FROM ghcr.io/rossoctl/moca-remote-worker:0.13.0@sha256:1103ee4d86586ad57d0692aa7c508283875e98c3c135e6bfe8e35be7fa28ae4b AS base

# --- Shared download stage ----------------------------------------------------
FROM base AS fetch
# Build stages run as root; the final stage switches back to 1001.
# hadolint ignore=DL3002
USER 0
# hadolint ignore=DL3041
RUN microdnf install -y --nodocs --setopt=install_weak_deps=0 xz unzip \
 && microdnf clean all
COPY build/fetch /usr/local/bin/fetch

# --- Node.js, npm, pnpm, yarn, Playwright --------------------------------------
FROM fetch AS node
ARG TARGETARCH
ARG NODE_VERSION
ARG NODE_SHA256_AMD64
ARG NODE_SHA256_ARM64
ARG NPM_VERSION
ARG PNPM_VERSION
ARG YARN_VERSION
ARG PLAYWRIGHT_VERSION
ARG MRW_HOME
RUN case "$TARGETARCH" in \
      amd64) arch=x64   sum="$NODE_SHA256_AMD64" ;; \
      arm64) arch=arm64 sum="$NODE_SHA256_ARM64" ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && fetch "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${arch}.tar.xz" "$sum" /tmp/node.tar.xz \
 && mkdir -p /opt/node \
 && tar -xJf /tmp/node.tar.xz -C /opt/node --strip-components=1 --no-same-owner
ENV PATH=/opt/node/bin:$PATH
# - The npmrc line sends `npm -g` (and `yarn global`) to a writable prefix in
#   the home, because /opt may be read-only at runtime. The path is absolute,
#   not ${HOME}, because npm leaves an unset ${HOME} unexpanded. It's in this
#   Node's own global npmrc, not ~/.npmrc, so nvm-installed Node versions
#   (nvm requires them to have no prefix setting) aren't affected.
# - lib/node is one of the directories Node searches by default. Linking it
#   to the global node_modules lets `require("playwright")` work from any
#   directory, without NODE_PATH.
RUN npm install --global --no-fund --no-audit \
      "npm@${NPM_VERSION}" "pnpm@${PNPM_VERSION}" "yarn@${YARN_VERSION}" "playwright@${PLAYWRIGHT_VERSION}" \
 && mkdir -p /opt/node/etc \
 && printf 'prefix=%s/.npm-global\n' "$MRW_HOME" > /opt/node/etc/npmrc \
 && ln -s node_modules /opt/node/lib/node \
 && chmod -R g=u /opt/node
# Without PLAYWRIGHT_BROWSERS_PATH, the image's Playwright looks for browsers
# in /opt/ms-playwright (installed in the next stage), not in
# ~/.cache/ms-playwright, which nothing sets up when the image's ENV and
# entrypoint aren't used. See the script for details.
COPY build/patch-playwright.js /tmp/patch-playwright.js
RUN node /tmp/patch-playwright.js /opt/node/lib/node_modules/playwright /opt/ms-playwright

# --- Chromium, at the revision this Playwright version expects ----------------
FROM node AS playwright
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
RUN playwright install chromium \
 && chmod -R g=u /opt/ms-playwright
# Put a `chromium` command on PATH. Containers usually can't create the user
# namespaces Chromium's own sandbox needs; the container is the sandbox.
RUN set -- /opt/ms-playwright/chromium-*/chrome-linux*/chrome \
 && test -x "$1" \
 && printf '#!/bin/sh\nexec %s --no-sandbox "$@"\n' "$1" > /usr/local/bin/chromium \
 && chmod 0755 /usr/local/bin/chromium

# --- Bun -----------------------------------------------------------------------
FROM fetch AS bun
ARG TARGETARCH
ARG BUN_VERSION
ARG BUN_SHA256_AMD64
ARG BUN_SHA256_ARM64
RUN case "$TARGETARCH" in \
      amd64) arch=x64     sum="$BUN_SHA256_AMD64" ;; \
      arm64) arch=aarch64 sum="$BUN_SHA256_ARM64" ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && fetch "https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-${arch}.zip" "$sum" /tmp/bun.zip \
 && unzip -q /tmp/bun.zip -d /tmp \
 && install -D -m 0755 "/tmp/bun-linux-${arch}/bun" /opt/bun/bin/bun \
 && ln -s bun /opt/bun/bin/bunx \
 && chmod -R g=u /opt/bun

# --- nvm -----------------------------------------------------------------------
FROM fetch AS nvm
ARG NVM_VERSION
ARG NVM_SHA256
RUN fetch "https://github.com/nvm-sh/nvm/archive/refs/tags/v${NVM_VERSION}.tar.gz" "$NVM_SHA256" /tmp/nvm.tar.gz \
 && mkdir -p /opt/nvm \
 && tar -xzf /tmp/nvm.tar.gz -C /opt/nvm --strip-components=1 --no-same-owner \
 && rm -rf /opt/nvm/test /opt/nvm/.github \
 && chmod -R g=u /opt/nvm

# --- Python, pip, uv/uvx, Poetry -----------------------------------------------
# Python comes from python-build-standalone, installed by uv.
FROM fetch AS python
ARG TARGETARCH
ARG UV_VERSION
ARG UV_SHA256_AMD64
ARG UV_SHA256_ARM64
ARG PYTHON_VERSION
ARG PYTHON_BUILD
ARG PYTHON_SHA256_AMD64
ARG PYTHON_SHA256_ARM64
ARG PIP_VERSION
ARG POETRY_VERSION
ENV PATH=/opt/python/current/bin:/opt/uv/bin:$PATH
RUN case "$TARGETARCH" in \
      amd64) arch=x86_64  sum="$UV_SHA256_AMD64" ;; \
      arm64) arch=aarch64 sum="$UV_SHA256_ARM64" ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && fetch "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${arch}-unknown-linux-gnu.tar.gz" "$sum" /tmp/uv.tar.gz \
 && mkdir -p /opt/uv/bin \
 && tar -xzf /tmp/uv.tar.gz -C /opt/uv/bin --strip-components=1 --no-same-owner
# Unpack Python under the directory name uv uses for managed installs, so uv
# also sees it as a managed Python. /opt/python/current points at it.
RUN case "$TARGETARCH" in \
      amd64) arch=x86_64  sum="$PYTHON_SHA256_AMD64" ;; \
      arm64) arch=aarch64 sum="$PYTHON_SHA256_ARM64" ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && fetch "https://github.com/astral-sh/python-build-standalone/releases/download/${PYTHON_BUILD}/cpython-${PYTHON_VERSION}+${PYTHON_BUILD}-${arch}-unknown-linux-gnu-install_only_stripped.tar.gz" "$sum" /tmp/python.tar.gz \
 && mkdir -p "/opt/python/cpython-${PYTHON_VERSION}-linux-${arch}-gnu" \
 && tar -xzf /tmp/python.tar.gz -C "/opt/python/cpython-${PYTHON_VERSION}-linux-${arch}-gnu" --strip-components=1 --no-same-owner \
 && ln -s "cpython-${PYTHON_VERSION}-linux-${arch}-gnu" /opt/python/current
# The marker file EXTERNALLY-MANAGED is removed so `pip install` works without
# a venv. The OS still uses its own /usr/bin/python3, so nothing system-level
# depends on this interpreter.
# pip.conf in the interpreter's prefix turns off pip's "new version available"
# check, which would otherwise query PyPI on every run.
RUN rm -f /opt/python/current/lib/python3.*/EXTERNALLY-MANAGED \
 && { python3 -m pip --version >/dev/null 2>&1 || python3 -m ensurepip; } \
 && python3 -m pip install --no-cache-dir --root-user-action=ignore "pip==${PIP_VERSION}" \
 && { [ -e /opt/python/current/bin/python ] || ln -s python3 /opt/python/current/bin/python; } \
 && printf '[global]\ndisable-pip-version-check = true\n' > /opt/python/current/pip.conf \
 && chmod -R g=u /opt/python /opt/uv
# Poetry gets its own venv, as Poetry recommends. It's installed with pip, not
# `uv tool install`: uv segfaults under QEMU, which would break cross-arch
# builds (e.g. `make publish` on an arm64 Mac). Only `poetry` goes on PATH, so
# the venv's python/pip don't shadow the main ones.
RUN python3 -m venv /opt/poetry \
 && /opt/poetry/bin/pip install --no-cache-dir "poetry==${POETRY_VERSION}" \
 && chmod -R g=u /opt/poetry

# --- Rust (rustup, rustc, cargo, rustfmt, clippy) --------------------------------
FROM fetch AS rust
ARG TARGETARCH
ARG RUST_VERSION
ARG RUSTUP_VERSION
ARG RUSTUP_SHA256_AMD64
ARG RUSTUP_SHA256_ARM64
ENV RUSTUP_HOME=/opt/rust/rustup \
    CARGO_HOME=/opt/rust/cargo
RUN case "$TARGETARCH" in \
      amd64) arch=x86_64  sum="$RUSTUP_SHA256_AMD64" ;; \
      arm64) arch=aarch64 sum="$RUSTUP_SHA256_ARM64" ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && fetch "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/${arch}-unknown-linux-gnu/rustup-init" "$sum" /tmp/rustup-init \
 && chmod +x /tmp/rustup-init \
 && HOME=/root /tmp/rustup-init -y --no-modify-path --profile minimal \
      --default-toolchain "$RUST_VERSION" --component rustfmt,clippy \
 && chmod -R g=u /opt/rust

# --- Go --------------------------------------------------------------------------
FROM fetch AS go
ARG TARGETARCH
ARG GO_VERSION
ARG GO_SHA256_AMD64
ARG GO_SHA256_ARM64
ARG MRW_HOME
# GOPATH and GOCACHE go in $GOROOT/go.env, the defaults file Go reads with no
# environment at all. Normally they come from $HOME (~/go and
# ~/.cache/go-build), so without HOME `go build` would fail.
RUN case "$TARGETARCH" in \
      amd64) sum="$GO_SHA256_AMD64" ;; \
      arm64) sum="$GO_SHA256_ARM64" ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && fetch "https://go.dev/dl/go${GO_VERSION}.linux-${TARGETARCH}.tar.gz" "$sum" /tmp/go.tar.gz \
 && tar -xzf /tmp/go.tar.gz -C /usr/local --no-same-owner \
 && printf '\n# Added for this image: per-user Go data on the persistent volume.\nGOPATH=%s/go\nGOCACHE=%s/.cache/go-build\n' \
      "$MRW_HOME" "$MRW_HOME" >> /usr/local/go/go.env

# --- Java (Temurin JDK) --------------------------------------------------------------
FROM fetch AS java
ARG TARGETARCH
ARG JAVA_VERSION
ARG JAVA_BUILD
ARG JAVA_SHA256_AMD64
ARG JAVA_SHA256_ARM64
RUN case "$TARGETARCH" in \
      amd64) arch=x64     sum="$JAVA_SHA256_AMD64" ;; \
      arm64) arch=aarch64 sum="$JAVA_SHA256_ARM64" ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && major="${JAVA_VERSION%%.*}" \
 && fetch "https://github.com/adoptium/temurin${major}-binaries/releases/download/jdk-${JAVA_VERSION}%2B${JAVA_BUILD}/OpenJDK${major}U-jdk_${arch}_linux_hotspot_${JAVA_VERSION}_${JAVA_BUILD}.tar.gz" "$sum" /tmp/jdk.tar.gz \
 && mkdir -p /opt/java \
 && tar -xzf /tmp/jdk.tar.gz -C /opt/java --strip-components=1 --no-same-owner

# --- Maven ---------------------------------------------------------------------------
FROM fetch AS maven
ARG MAVEN_VERSION
ARG MAVEN_SHA512
RUN fetch "https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries/apache-maven-${MAVEN_VERSION}-bin.tar.gz" "$MAVEN_SHA512" /tmp/maven.tar.gz \
 && mkdir -p /opt/maven \
 && tar -xzf /tmp/maven.tar.gz -C /opt/maven --strip-components=1 --no-same-owner

# --- Gradle --------------------------------------------------------------------------
FROM fetch AS gradle
ARG GRADLE_VERSION
ARG GRADLE_SHA256
RUN fetch "https://services.gradle.org/distributions/gradle-${GRADLE_VERSION}-bin.zip" "$GRADLE_SHA256" /tmp/gradle.zip \
 && unzip -q /tmp/gradle.zip -d /tmp \
 && mv "/tmp/gradle-${GRADLE_VERSION}" /opt/gradle

# --- Final image -----------------------------------------------------------------------
FROM base
USER 0

# System packages:
#   - compilers and headers for native extensions (cargo, pip, gem, node-gyp)
#   - small CLI utilities the base image lacks
#   - the shared libraries and fonts Chromium needs (UBI has no Xvfb, so
#     Chromium runs headless only)
# hadolint ignore=DL3041
RUN microdnf install -y --nodocs --setopt=install_weak_deps=0 \
      gcc gcc-c++ make pkgconf-pkg-config \
      openssl-devel zlib-devel libffi-devel libyaml-devel \
      xz unzip bzip2 which procps-ng jq rsync \
      alsa-lib at-spi2-atk at-spi2-core atk cairo cups-libs dbus-libs libdrm \
      mesa-libgbm nspr nss pango libX11 libxcb libXcomposite libXdamage libXext \
      libXfixes libxkbcommon libXrandr \
      fontconfig dejavu-sans-fonts dejavu-sans-mono-fonts dejavu-serif-fonts \
 && microdnf clean all

# Ruby, RubyGems, Bundler: Red Hat's prebuilt ruby module, in /usr.
# - Red Hat splits the gems that come with upstream Ruby into their own
#   packages. The list adds them back (json, bigdecimal, irb, rdoc, rake,
#   minitest, ...); ruby-bundled-gems has the rest. repl_type_completor
#   isn't packaged.
# - Native extensions: ruby-devel has the headers. Red Hat's Ruby builds
#   extensions with the -specs=/usr/lib/rpm/redhat/... compiler flags its
#   own packages use, and redhat-rpm-config provides those files.
# - Gems install to the home by default, with or without GEM_HOME (see
#   build/rubygems-defaults.rb). The check runs Ruby with an empty
#   environment; json is an RPM gem with a C extension, so loading it also
#   checks that Red Hat's gem directories still work.
ARG RUBY_VERSION
ARG MRW_HOME
# hadolint ignore=DL3041
RUN --mount=type=bind,source=build/rubygems-defaults.rb,target=/tmp/rubygems-defaults.rb \
    microdnf module enable -y "ruby:${RUBY_VERSION}" \
 && microdnf install -y --nodocs --setopt=install_weak_deps=0 \
      ruby ruby-devel rubygems rubygem-bundler ruby-default-gems ruby-bundled-gems \
      rubygem-bigdecimal rubygem-io-console rubygem-irb rubygem-json rubygem-minitest \
      rubygem-power_assert rubygem-psych rubygem-racc rubygem-rake rubygem-rbs \
      rubygem-rdoc rubygem-rexml rubygem-rss rubygem-test-unit rubygem-typeprof \
      redhat-rpm-config \
 && microdnf clean all \
 && d="$(ruby -e 'print RbConfig::CONFIG["sitelibdir"]')/rubygems/defaults" \
 && mkdir -p "$d" \
 && sed "s|@MRW_HOME@|${MRW_HOME}|g" /tmp/rubygems-defaults.rb > "$d/ruby.rb" \
 && env -i /usr/bin/ruby -e 'want = ARGV[0] + "/.gem"; abort "Gem.dir is #{Gem.dir}, expected #{want}" unless Gem.dir == want; require "bundler"; require "json"' "$MRW_HOME"

# Read-only toolchains
COPY --from=java   /opt/java      /opt/java
COPY --from=maven  /opt/maven     /opt/maven
COPY --from=gradle /opt/gradle    /opt/gradle
COPY --from=go     /usr/local/go  /usr/local/go

# Toolchains the runtime user can install into
COPY --from=rust       --chown=1001:0 /opt/rust          /opt/rust
COPY --from=python     --chown=1001:0 /opt/python        /opt/python
COPY --from=python     --chown=1001:0 /opt/uv            /opt/uv
COPY --from=python     --chown=1001:0 /opt/poetry        /opt/poetry
COPY --from=node       --chown=1001:0 /opt/node          /opt/node
COPY --from=bun        --chown=1001:0 /opt/bun           /opt/bun
COPY --from=nvm        --chown=1001:0 /opt/nvm           /opt/nvm
COPY --from=playwright --chown=1001:0 /opt/ms-playwright /opt/ms-playwright
COPY --from=playwright /usr/local/bin/chromium /usr/local/bin/chromium
# COPY creates each destination directory as 0755. Their contents already
# have g=u from their stages, so only the top-level directories need it.
RUN chmod g=u /opt/rust /opt/python /opt/uv /opt/poetry /opt/node /opt/bun /opt/nvm /opt/ms-playwright \
 && ln -s /opt/poetry/bin/poetry /usr/local/bin/poetry

# Entrypoint wrapper, home setup, and shell setup (see the files in rootfs/).
COPY rootfs/ /

# --- Runtime home and environment ---------------------------------------------
# The root filesystem may be read-only at runtime, and /workspace persists.
# HOME is a subdirectory of /workspace, so everything tools write under HOME
# (package caches, per-user installs, config) lands on persistent storage
# without needing every tool configured separately. It's a dot-directory
# beside the worker's per-session workspace directories, which the worker's
# idle sweep leaves alone.
ARG MRW_HOME
ENV HOME=${MRW_HOME}

# Only tools whose default location isn't under HOME (or that keep their
# baked files in /opt) need a variable here. Everything else uses its
# default under HOME: npm ~/.npm, pip/uv/poetry/yarn ~/.cache, Maven ~/.m2,
# Gradle ~/.gradle, uv tools ~/.local. Go, npm's global prefix, and gems are
# set in the tools' own config files (see their stages and the Ruby step),
# so they don't depend on this ENV.
ENV LANG=C.UTF-8 \
    JAVA_HOME=/opt/java \
    MAVEN_HOME=/opt/maven \
    GRADLE_HOME=/opt/gradle \
    RUSTUP_HOME=${HOME}/.rustup \
    CARGO_HOME=${HOME}/.cargo \
    BUN_INSTALL=${HOME}/.bun \
    PNPM_HOME=${HOME}/.local/share/pnpm \
    NVM_DIR=${HOME}/.nvm \
    PLAYWRIGHT_BROWSERS_PATH=${HOME}/.cache/ms-playwright \
    BASH_ENV=/etc/profile.d/mrw.sh

# Per-user install locations come first, so a user-installed upgrade
# (e.g. `npm i -g npm@11`) wins over the image's copy.
ENV PATH=${HOME}/.local/bin:${HOME}/.npm-global/bin:${PNPM_HOME}:${BUN_INSTALL}/bin:${CARGO_HOME}/bin:${HOME}/go/bin:${HOME}/.gem/bin:/opt/python/current/bin:/opt/uv/bin:/opt/node/bin:/opt/bun/bin:/opt/rust/cargo/bin:/usr/local/go/bin:/opt/java/bin:/opt/maven/bin:/opt/gradle/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# - /usr/local/bin symlinks: some runtimes don't apply the image's ENV or run
#   its ENTRYPOINT, and start processes with their own fixed PATH, such as
#   /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin, and no
#   HOME. So every command in the toolchain directories on PATH above gets a
#   symlink in /usr/local/bin (build/link-commands has the details, including
#   why Rust's links skip the rustup proxies).
# - /etc/mrw/env: the variables above. The entrypoint and shells restore them
#   when they start without them (`env -i bash -l`, `su -`, or a runtime
#   that ignores the image's ENV).
# - /etc/passwd: an entry for UID 1001 with the same home. Java takes
#   user.home (and so Maven's ~/.m2 and Gradle's ~/.gradle) from here,
#   not from $HOME, and so does ssh. Most tools also fall back to it when
#   HOME isn't set. podman adds an entry at runtime when one is missing;
#   docker and ECS don't.
RUN --mount=type=bind,source=build,target=/tmp/build \
    sh /tmp/build/link-commands \
 && mkdir -p /etc/mrw \
 && for v in HOME PATH LANG JAVA_HOME MAVEN_HOME GRADLE_HOME RUSTUP_HOME CARGO_HOME \
             BUN_INSTALL PNPM_HOME NVM_DIR PLAYWRIGHT_BROWSERS_PATH BASH_ENV; do \
      printf "export %s='%s'\n" "$v" "$(printenv "$v")"; \
    done > /etc/mrw/env \
 && { grep -q '^[^:]*:[^:]*:1001:' /etc/passwd \
      || echo "sandbox:x:1001:0:sandbox:${MRW_HOME}:/bin/bash" >> /etc/passwd; }

USER 1001
ENTRYPOINT ["/usr/local/bin/mrw-entrypoint"]

# --- Metadata ----------------------------------------------------------------
# The base image's org.opencontainers.image.* labels point at rossoctl/moca.
# Clear them here so they don't carry over. Otherwise GHCR would link this
# package to the upstream repo. The Makefile and CI fill in real values with
# --label at build time.
LABEL org.opencontainers.image.title="mrw" \
      org.opencontainers.image.description="moca remote worker with Node, Python, Rust, Go, Ruby, Java toolchains and Playwright Chromium" \
      org.opencontainers.image.source="" \
      org.opencontainers.image.url="" \
      org.opencontainers.image.revision="" \
      org.opencontainers.image.version="" \
      org.opencontainers.image.created=""
