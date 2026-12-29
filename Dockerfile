# syntax=docker/dockerfile:1
#
# Builds pinchflat (https://github.com/kieraneglin/pinchflat, "your next YouTube
# media manager") into a container image, mirroring the upstream
# docker/selfhosted.Dockerfile with three deliberate changes:
#
#   1. the pinchflat source is cloned here at PINCHFLAT_REF (a branch or a tag)
#      instead of being expected as the build context, so CI can build any
#      upstream ref (see .github/workflows/);
#   2. the runtime stage runs `apt-get upgrade` right after `apt-get update`,
#      so the bookworm rootfs packages (perl-base, zlib1g, libgnutls30, ...)
#      and every package installed below carry the current bookworm /
#      bookworm-security versions. The upstream image
#      (ghcr.io/kieraneglin/pinchflat) ships older Debian packages and has no
#      release that fixes the CVEs found in it, so this rebuild picks up the
#      Debian security updates (libssl3, libbrotli1, libgnutls30, perl-base,
#      openssh-client, zlib1g) and a current certifi in the apprise venv.
#   3. the tailwind/esbuild binaries for `mix assets.deploy` are pre-staged
#      with curl, because the pinned Elixir tailwind/esbuild libraries validate
#      TLS with a hardcoded depth limit that the current github.com /
#      registry.npmjs.org certificate chains exceed (see the Dockerfile).
#
# The pinchflat application code itself is unchanged - it is built from the
# upstream source at the requested ref.

ARG ELIXIR_VERSION=1.18.4
ARG OTP_VERSION=27.2.4
ARG DEBIAN_VERSION=bookworm-20250428-slim

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="debian:${DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} AS builder

ARG TARGETPLATFORM
RUN echo "Building for ${TARGETPLATFORM:?}"

ARG PINCHFLAT_REPO=https://github.com/kieraneglin/pinchflat.git
ARG PINCHFLAT_REF=master

# install build dependencies (as upstream)
RUN apt-get update -y && \
    # System packages
    apt-get install -y \
      build-essential \
      git \
      curl && \
    # Node.js and Yarn
    curl -sL https://deb.nodesource.com/setup_20.x -o nodesource_setup.sh && \
    bash nodesource_setup.sh && \
    apt-get install -y nodejs && \
    npm install -g yarn && \
    # Hex and Rebar
    mix local.hex --force && \
    mix local.rebar --force && \
    # FFmpeg. Upstream pins yt-dlp/FFmpeg-Builds autobuild-2024-07-30-14-10
    # (the last build without the SIGILL regressions for pre-2013 CPUs,
    # kieraneglin/pinchflat#347), but that release has since been deleted from
    # yt-dlp/FFmpeg-Builds (404). Pin the latest monthly autobuild that still
    # exists instead - the #347 concern does not apply to the 2023-and-later
    # x86_64 nodes running pinchflat. yt-dlp/FFmpeg-Builds only retains about
    # a year of monthly autobuilds, so this pin needs a bump when it 404s.
    export FFMPEG_DOWNLOAD=$(case ${TARGETPLATFORM:-linux/amd64} in \
    "linux/amd64")   echo "https://github.com/yt-dlp/FFmpeg-Builds/releases/download/autobuild-2026-11-29-21-54/ffmpeg-N-129398-gbfce5ca571-linux64-gpl.tar.xz"   ;; \
    "linux/arm64")   echo "https://github.com/yt-dlp/FFmpeg-Builds/releases/download/autobuild-2026-11-29-21-54/ffmpeg-N-129398-gbfce5ca571-linuxarm64-gpl.tar.xz" ;; \
    *)               echo ""        ;; esac) && \
    curl -L ${FFMPEG_DOWNLOAD} --output /tmp/ffmpeg.tar.xz && \
    tar -xf /tmp/ffmpeg.tar.xz --strip-components=2 --no-anchored -C /usr/local/bin/ "ffmpeg" && \
    tar -xf /tmp/ffmpeg.tar.xz --strip-components=2 --no-anchored -C /usr/local/bin/ "ffprobe" && \
    # Cleanup
    apt-get clean && \
    rm -f /var/lib/apt/lists/*_*

# pinchflat source at the requested ref (a branch or a tag - --depth 1 --branch)
RUN git clone --depth 1 --branch "${PINCHFLAT_REF}" "${PINCHFLAT_REPO}" /src

WORKDIR /src

# set build ENV
ENV MIX_ENV="prod"
ENV ERL_FLAGS="+JPperf true"

# install mix dependencies. The clone already carries config/, priv/, lib/,
# assets/ and rel/, so there is nothing to COPY from the build context; the
# compile-time config files are in place before deps.compile, as upstream.
RUN mix deps.get --only $MIX_ENV
RUN mix deps.compile

# Pre-stage the tailwind/esbuild binaries that `mix assets.deploy` would
# otherwise download itself. The pinned tailwind 0.2.2 / esbuild 0.10.0
# libraries validate TLS with a hardcoded `depth: 2`, which fails against
# the depth-3 certificate chains github.com and registry.npmjs.org serve
# (phoenixframework/tailwind#144); curl validates them fine. Both mix tasks
# skip their download when the binary is already present in _build. The
# versions match config.exs at the pinchflat refs built here (tailwind
# 3.4.3, esbuild 0.17.11) - bump both when building a ref that pins
# different versions.
RUN set -eux; \
    case "${TARGETPLATFORM:-linux/amd64}" in \
      linux/amd64) asset_target=linux-x64;   esbuild_pkg=@esbuild/linux-x64 ;; \
      linux/arm64) asset_target=linux-arm64; esbuild_pkg=@esbuild/linux-arm64 ;; \
      *) echo "unsupported TARGETPLATFORM: ${TARGETPLATFORM}" >&2; exit 1 ;; \
    esac; \
    mkdir -p /src/_build; \
    curl -sSL "https://github.com/tailwindlabs/tailwindcss/releases/download/v3.4.3/tailwindcss-${asset_target}" \
      -o "/src/_build/tailwind-${asset_target}"; \
    chmod 0755 "/src/_build/tailwind-${asset_target}"; \
    curl -sSL "https://registry.npmjs.org/${esbuild_pkg}/-/${asset_target}-0.17.11.tgz" \
      -o /tmp/esbuild.tgz; \
    tar -xzf /tmp/esbuild.tgz -C /tmp package/bin/esbuild; \
    install -m 0755 /tmp/package/bin/esbuild "/src/_build/esbuild-${asset_target}"

# Compile assets
RUN yarn --cwd assets install && mix assets.deploy && mix compile

RUN mix release

## -- Release Stage --

FROM ${RUNNER_IMAGE}

ARG PORT=8945

COPY --from=builder ./usr/local/bin/ffmpeg /usr/bin/ffmpeg
COPY --from=builder ./usr/local/bin/ffprobe /usr/bin/ffprobe

RUN apt-get update -y && \
    # CVE remediation: upgrade the bookworm rootfs packages (perl-base,
    # zlib1g, libgnutls30, ...) to the current bookworm/bookworm-security
    # versions before the packages below are installed on top of them
    apt-get -y upgrade && \
    # System packages
    apt-get install -y \
      libstdc++6 \
      openssl \
      libncurses5 \
      locales \
      ca-certificates \
      python3-mutagen \
      curl \
      zip \
      openssh-client \
      nano \
      python3 \
      pipx \
      jq \
      # unzip is needed for Deno
      unzip \
      procps && \
    # Install Deno - required for YouTube downloads (See yt-dlp#14404)
    curl -fsSL https://deno.land/install.sh | DENO_INSTALL=/usr/local sh -s -- -y --no-modify-path && \
    # Apprise
    export PIPX_HOME=/opt/pipx && \
    export PIPX_BIN_DIR=/usr/local/bin && \
    pipx install apprise && \
    # CVE remediation evidence: record the certifi version that landed in the
    # apprise venv (the upstream image ships an old certifi). pipx 1.1.0
    # creates the venv with --without-pip, so query through the venv python
    # rather than a pip binary.
    /opt/pipx/venvs/apprise/bin/python -c "import certifi; print('certifi', certifi.__version__)" && \
    # yt-dlp
    curl -L https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_linux -o /usr/local/bin/yt-dlp && \
    chmod a+rx /usr/local/bin/yt-dlp && \
    yt-dlp -U && \
    # Set the locale
    sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen && \
    # Clean up
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# More locale setup
ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"

# Set up data volumes
RUN mkdir -p /config /downloads /etc/elixir_tzdata_data /etc/yt-dlp/plugins && \
  chmod ugo+rw /etc/elixir_tzdata_data /etc/yt-dlp /etc/yt-dlp/plugins /usr/local/bin /usr/local/bin/yt-dlp

# set runner ENV
ENV MIX_ENV="prod"
ENV PORT=${PORT}
ENV RUN_CONTEXT="selfhosted"
ENV UMASK=022
EXPOSE ${PORT}

# Only copy the final release from the build stage
COPY --from=builder /src/_build/${MIX_ENV}/rel/pinchflat ./

HEALTHCHECK --interval=30s --start-period=15s \
  CMD curl --fail http://localhost:${PORT}/healthcheck || exit 1

# Start the app
CMD ["/app/bin/docker_start"]