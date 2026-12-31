# pinchflat-docker

Builds [pinchflat](https://github.com/kieraneglin/pinchflat) — "your next YouTube media
manager" — as a Docker image and publishes it to the GitHub Container Registry:

```
ghcr.io/nobert/pinchflat-docker:latest
```

## Why this repo exists

The upstream image (`ghcr.io/kieraneglin/pinchflat`) ships Debian bookworm packages
with known CVEs, and no upstream release fixes them yet. This image is a rebuild of
the same pinchflat release with the current bookworm / bookworm-security package
versions: the runtime stage runs `apt-get upgrade` before installing its packages, so
the rootfs packages (perl-base, zlib1g, libgnutls30, ...), the installed ones
(libssl3, libbrotli1, openssh-client, ...) and the `certifi` in the apprise venv all
land at their current archive versions. The pinchflat application code is unchanged —
it is built from the upstream source at the release tag.

## What the workflow does

`.github/workflows/build-image.yml` builds `Dockerfile` with Docker Buildx and pushes
to GHCR using the workflow's `GITHUB_TOKEN` (no extra secrets needed — the repo needs
`packages: write`, which the workflow grants itself):

| Trigger | Result |
| --- | --- |
| push to `main` | publishes `:main`, `:sha-<commit>` |
| push of a `v*.*.*` tag | publishes `:v1.2.3`-style semver tags + `:1.2`, `:1` |
| pull request | builds only (no push), to verify a ref bump |
| manual dispatch (`workflow_dispatch`) | builds any `pinchflat_ref` (branch or tag) on demand |

`.github/workflows/release-image.yml` polls the **latest published pinchflat release**
via the GitHub API every 24 hours and can also be run manually (`workflow_dispatch`).
It builds an image from that exact tag, publishing it as
`ghcr.io/nobert/pinchflat-docker:<version>` (the release tag's leading `v` stripped, e.g.
`2025.9.26`) with matching OCI version/source labels — and moves **`:latest` to it**.
Scheduled runs skip the build when that version tag already exists in GHCR; a manual
dispatch forces a rebuild. So stable images track pinchflat releases automatically;
the `:main` and `:sha-*` tags from build-image.yml keep tracking the `master` branch.

The image follows the upstream `docker/selfhosted.Dockerfile` (Debian bookworm base,
Elixir/OTP builder, ffmpeg, Deno, yt-dlp, apprise via pipx). The two stages are:

1. **builder** — clones `https://github.com/kieraneglin/pinchflat.git` at the
   requested ref and runs `mix release` (assets compiled with yarn).
2. **runtime** — `debian:bookworm-*` slim with `apt-get upgrade` applied, the pinchflat
   release in `/app`, plus ffmpeg/ffprobe, Deno, yt-dlp and apprise.

The app listens on port 8945 and keeps its config in `/config` (see the upstream
README for the runtime configuration).

### FFmpeg pin

The bundled ffmpeg comes from a pinned `yt-dlp/FFmpeg-Builds` monthly autobuild
(`autobuild-2026-11-29-21-54`, ffmpeg N-129398). Upstream pinned
`autobuild-2024-07-30-14-10` as a workaround for SIGILL crashes on pre-2013
CPUs ([kieraneglin/pinchflat#347](https://github.com/kieraneglin/pinchflat/issues/347)),
but that release has since been deleted from the project, so this repo pins the
latest monthly autobuild that still exists; the pre-2013 CPU concern does not
apply to the cluster nodes running pinchflat. `yt-dlp/FFmpeg-Builds` only keeps
about a year of monthly autobuilds — when the pin 404s, bump it to the newest
monthly `autobuild-*` release (see `Dockerfile`).

### Asset build binaries

`mix assets.deploy` compiles the frontend with the `tailwind` and `esbuild`
Elixir libraries, which each download a CLI binary at build time. The pinned
versions (tailwind 0.2.2, esbuild 0.10.0 — per pinchflat's `mix.lock`) validate
TLS with a hardcoded `depth: 2`, which fails against the depth-3 certificate
chains `github.com` and `registry.npmjs.org` currently serve
([phoenixframework/tailwind#144](https://github.com/phoenixframework/tailwind/issues/144)).
The Dockerfile therefore pre-stages `tailwindcss` v3.4.3 and `esbuild` 0.17.11
(the versions pinchflat's `config.exs` configures) with `curl` into `_build/`,
where the mix tasks pick them up and skip their own downloads. When building a
pinchflat ref whose `config.exs` pins different versions, bump both in the
Dockerfile's pre-stage step.

## Building a different pinchflat ref

```bash
gh workflow run build-image.yml -f pinchflat_ref=<branch-or-tag>
```

or override the source directly when building by hand:

```bash
docker build \
  --build-arg PINCHFLAT_REPO=https://github.com/kieraneglin/pinchflat.git \
  --build-arg PINCHFLAT_REF=<branch-or-tag> \
  -t pinchflat .
```

## Deployment

The casapup cluster deployment (`git.pup.best/casapup/media-apps`,
`apps/pinchflat/statefulset.yaml`) consumes `ghcr.io/nobert/pinchflat-docker`
untagged — i.e. `:latest`, the same pinning style as the upstream image it
replaced. `:latest` is owned by `release-image.yml` and tracks pinchflat releases;
the daily poll updates it automatically, and the workflow can also be re-run manually.
