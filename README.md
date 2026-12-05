# base-images

[![Quality Gate Status](https://sonarcloud.io/api/project_badges/measure?project=AzAvalon_base-images2&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=AzAvalon_base-images2)
[![Security Rating](https://sonarcloud.io/api/project_badges/measure?project=AzAvalon_base-images2&metric=security_rating)](https://sonarcloud.io/summary/new_code?id=AzAvalon_base-images2)
[![Reliability Rating](https://sonarcloud.io/api/project_badges/measure?project=AzAvalon_base-images2&metric=reliability_rating)](https://sonarcloud.io/summary/new_code?id=AzAvalon_base-images2)
[![Maintainability Rating](https://sonarcloud.io/api/project_badges/measure?project=AzAvalon_base-images2&metric=sqale_rating)](https://sonarcloud.io/summary/new_code?id=AzAvalon_base-images2)

Base images for Rust and Python projects, built for `linux/amd64` and
`linux/arm64` and pushed to the GitHub Container Registry as
`ghcr.io/azavalon/base`.

| Dockerfile                                 | Image tags                                                       |
| ------------------------------------------ | ---------------------------------------------------------------- |
| `dockerfiles/rust-debian.Dockerfile`       | `<version>-rust-debian`, `<version>-rust-debian-dev`             |
| `dockerfiles/python3.14-debian.Dockerfile` | `<version>-python3.14-debian`, `<version>-python3.14-debian-dev` |
| `dockerfiles/lamelle-debian.Dockerfile`    | `<version>-lamelle-debian`, `<version>-lamelle-debian-dev`       |

Each Dockerfile has two stages:

- The plain tag (`base` stage) is the runtime image: CA certificates and
  an `app` user (uid 1001).
- The `-dev` tag (`dev` stage) is the build image. It runs as `app`.

`rust-debian` starts from `debian:trixie-slim`. Its build image adds the
Rust toolchain, clang, cargo-llvm-cov, cargo-nextest, cargo-sweep, uv, gh
and crane.

`python3.14-debian` starts from `python:3.15-slim-trixie`. Its build image
adds build-essential, pkg-config, git, git-lfs, jq, curl, unzip,
gettext, the AWS CLI, uv and crane.

`lamelle-debian` is the CI image of lamelle, a whole-slide image library
compared with OpenSlide and fastslide. It starts from `debian:trixie-slim`
and builds OpenSlide 4.0.1 and the fastslide C API from their upstream
sources, pinned by tag and commit. Its runtime image adds their shared
libraries (`libfastslide_c.so` in `/usr/local/lib/fastslide`,
`FASTSLIDE_PREFIX=/usr/local`). Its build image adds their headers,
pkg-config files (`openslide`, `fastslide_c`), OpenSlide's tools and the
fastslide Python package; Rust stable, lamelle's MSRV and a pinned nightly
(`nightly-2026-12-01`, Miri, sanitizers) with the wasm32 and i686 targets;
cargo-nextest, cargo-llvm-cov, cargo-hack, cargo-semver-checks, cargo-fuzz
(its glibc build), cargo-about, maturin and wasm-bindgen-cli; clang, cmake,
nasm, the i686 multilib (amd64 only), valgrind, Node.js, Firefox ESR,
geckodriver, gh, uv and the AWS CLI.

## How it is built

`docker-bake.hcl` defines the `base` and `dev` targets. The workflows
come from [AzAvalon/workflows](https://github.com/AzAvalon/workflows):

- `build-push.yml` builds the Dockerfile on every pull request (images
  tagged `pr-<number>.<sha>-<file>`) and on every release.
- `pr-cleanup.yml` deletes a pull request's `pr-<number>.*` images once
  it closes, merged or not.
- `release.yml` runs semantic-release on `main`; the GitHub release it
  creates triggers the build of the release images.
- `ci.yml` runs the pre-commit hooks. SonarCloud analyses the repository
  on its own (automatic analysis), with no CI job.

Renovate updates the base image digests, the Rust version, the cargo
tools, the Python packages, uv, crane, Node.js, geckodriver, OpenSlide,
fastslide, the actions and the workflow refs. The sha256 sums of the
downloads, lamelle's MSRV, the nightly and wasm-bindgen-cli (it follows
lamelle's `Cargo.lock`) are bumped by hand.

## Repository settings

- Variable `CI_APP_CLIENT_ID` and secret `CI_APP_PRIVATE_KEY`: the
  GitHub App used by all workflows (see AzAvalon/workflows).

Both are set once at AzAvalon organization level. Images are pushed with
the job's `GITHUB_TOKEN`, so no registry secret is needed.
