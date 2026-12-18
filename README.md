# mrw

A more capable version of
[`ghcr.io/rossoctl/moca-remote-worker:0.12.0`](https://github.com/rossoctl/moca),
published to GitHub Container Registry (GHCR) for `linux/amd64` and `linux/arm64`.
On top of the base worker, it adds language toolchains, package managers, and a
headless Chromium for Playwright, so users can run many kinds of work without
installing anything.

## What's in the image

| Area       | Tools                                                                        | Location                |
|------------|------------------------------------------------------------------------------|-------------------------|
| JavaScript | Node 22.23.5, npm 10.9.9, pnpm 10.28.0, yarn 1.22.22, bun/bunx 1.4.4, nvm 0.41.0 | `/opt/node`, `/opt/bun`, `/opt/nvm` |
| Browser    | Playwright 1.66.0, plus the Chromium build it expects; `chromium` on PATH     | `/opt/ms-playwright`    |
| Python     | Python 3.13.18, pip 24.0, uv/uvx 0.11.32, Poetry 2.4.3                       | `/opt/python`, `/opt/uv`, `/opt/poetry` |
| Rust       | Rust 1.97.0: rustc, cargo, rustup, rustfmt, clippy                           | `/opt/rust`             |
| Go         | Go 1.27.5                                                                    | `/usr/local/go`         |
| Ruby       | Ruby 3.3 (UBI's `ruby:3.3` module), gem, bundle                              | `/usr` (system package) |
| Java       | Temurin OpenJDK 21.0.13, Maven 3.9.11, Gradle 8.14.3                          | `/opt/java`, `/opt/maven`, `/opt/gradle` |
| Native builds | gcc, g++, make, pkg-config, and OpenSSL/zlib/libffi/libyaml headers       | system packages         |
| Utilities  | jq, rsync, unzip, xz, bzip2, which, ps (the base already has git, gh, rg, curl) | system packages      |

All versions and checksums are set in one block at the top of the `Dockerfile`.

### Read-only root and the persistent `/workspace`

The image is built to run with a read-only root filesystem and a persistent volume
at `/workspace`, which is how ECS typically runs it:

- **`HOME` is `/workspace/.home`.** Every tool that writes under HOME therefore
  keeps its caches, per-user installs, and config on the persistent volume: npm
  `~/.npm`, pip/uv/Poetry/yarn `~/.cache`, the pnpm store, Go `~/go` and
  `~/.cache/go-build`, Cargo `~/.cargo`, rustup `~/.rustup`, gems `~/.gem`, bun
  `~/.bun`, Maven `~/.m2`, Gradle `~/.gradle`, nvm `~/.nvm`, Playwright browsers,
  and git/gh/ssh config.
- **Why a subdirectory rather than `/workspace` itself:** the worker gives each
  session its own directory under `/workspace` and deletes idle ones. A dot-directory
  keeps dotfiles and caches out of the area sessions list and work in. It also means
  an accidental `git init` in HOME can't wrap every session's files in one repo.
  The worker's idle sweep only removes the session directories it created, so it
  leaves `.home` alone. Wiping all caches is just `rm -rf /workspace/.home`. To use
  a different location, build with `--build-arg MRW_HOME=...`.
- **Installing still works with `/opt` read-only.** `npm -g` (and `yarn global`)
  install to `~/.npm-global`, set in the image Node's global `npmrc`. `pip install`
  falls back to the user site in `~/.local`. `gem install` and `bundle install` go
  to `~/.gem`, set in RubyGems' defaults. `cargo install`, `go install`,
  `bun add -g`, `pnpm add -g`, and `uv tool install` use their HOME directories.
  All of their `bin` directories come first on PATH, so a user-installed upgrade
  wins over the image's copy.
- **Other versions can be installed too:** `nvm install`, rustup toolchains
  (including ones a project's `rust-toolchain.toml` asks for), `uv python install`,
  and browsers for other Playwright versions. rustup, nvm, and Playwright each need
  one writable directory, so at each container start the entrypoint links the
  image's toolchain, scripts, and browsers from `/opt` into HOME. The image's
  versions stay the defaults.
- **Temp files** go to `/tmp` when it's writable (e.g. a tmpfs mount), otherwise to
  `/workspace/.home/.tmp`. Files there older than a day are cleared at container
  start.
- **The entrypoint is `mrw-entrypoint`.** It sets up HOME, then runs
  `remote-worker` with the same arguments. Shells set HOME up themselves if it's
  missing (e.g. `docker exec` into a container started another way).
- **UID 1001 has an `/etc/passwd` entry** (`sandbox`) with the same home. Java takes
  `user.home` from it rather than `$HOME`, which decides where Maven and Gradle
  cache, and so does ssh.
- **Things to be aware of:**
  - Everything in HOME persists, including credentials (`gh auth`, git credential
    helpers, `~/.npmrc` tokens, ssh keys). Every session that container runs can
    read them (the worker runs up to 4 at once), and so can later containers that
    mount the same volume.
  - Concurrent sessions share the caches. npm, pip, uv, Cargo, Go, and Gradle lock
    or write atomically. Maven's local repository is less careful.
  - Tools installed into HOME outlive image upgrades and come first on PATH. An
    old `npm` installed with `npm i -g npm` keeps shadowing a newer image's npm
    until you remove it.

### Runtimes that don't apply the image's environment

The environment this image is deployed to ignores the image's `ENV` and
`ENTRYPOINT`. It runs commands with its own fixed PATH (one that includes
`/usr/local/bin`) and no `HOME`. So nothing sets up the home either; it starts as
an empty volume. The image handles that as follows:

- **Every toolchain command has a symlink in `/usr/local/bin`.** That's about 70
  commands: `node`, `npm`, `python3`, `pip`, `uv`, `cargo`, `rustc`, `go`, `java`,
  `mvn`, `gradle`, `bun`, and the rest of each toolchain's `bin` directory. (Ruby is
  a system package, so `ruby`, `gem`, `bundle`, and the rest are in `/usr/bin`,
  which such a PATH already has.) `build/link-commands` generates them at build time from the toolchain
  directories on the image's PATH, so each name resolves to the same file either
  way. When two toolchains have a command with the same name, the one earlier on
  PATH wins, and the build fails rather than replace something already in
  `/usr/local/bin`. A standard PATH has `/usr/local/bin` before `/usr/bin`, so
  `python3` is still 3.13, not the OS's 3.9.
- **Rust's links skip rustup.** `/usr/local/bin/cargo`, `rustc`, `rustfmt`, and the
  others point at the Rust 1.97.0 toolchain's own binaries, not the rustup proxies.
  A proxy finds its toolchain through `RUSTUP_HOME` or a set-up `~/.rustup`, and
  neither exists here. As a result, through these links, `rust-toolchain.toml`
  files and `cargo +<toolchain>` have no effect. `rustup` itself works: run
  `rustup toolchain install <version>`, then `rustup run <version> cargo ...`.
  With the image's environment, the full rustup proxies are used as before.
- **Tools find their locations without environment variables.** Where a location
  normally comes from the environment, the tool's own config file in the image sets
  it instead:
  - npm's global prefix: the image Node's `npmrc`
  - `GOPATH` and `GOCACHE`: `$GOROOT/go.env`
  - the gem install directory: the image's RubyGems defaults file
    (`rubygems/defaults/ruby.rb`), which replaces `GEM_HOME`
  - global Node modules: Node's built-in `lib/node` search directory, which replaces
    `NODE_PATH`
  - Playwright's browsers: the image's copy of Playwright defaults to
    `/opt/ms-playwright` instead of `~/.cache/ms-playwright`
    (`build/patch-playwright.js`). `PLAYWRIGHT_BROWSERS_PATH` still takes
    precedence, and copies of Playwright that projects install are unaffected.

  Most other tools fall back to the home in `/etc/passwd` (`/workspace/.home`) when
  `HOME` isn't set, and create their directories there as needed.
- **Login shells and the entrypoint restore the environment.** `bash -l` (and the
  entrypoint, in runtimes that do run it) loads the full environment from
  `/etc/mrw/env` and sets up the home.
- **What still needs the environment**, when commands run with only a fixed PATH:
  - Things users install themselves (`npm -g`, `pip install`, `cargo install`,
    `go install`, `gem install`) go into HOME, which isn't on such a PATH. Run them
    by full path (e.g. `~/.npm-global/bin/<tool>`), or with `npx`, `uvx`, `bunx`, or
    `cargo <subcommand>`.
  - `nvm` is loaded through `BASH_ENV`, so it isn't available in a plain
    `bash -c`. It is available in `bash -l`.
  - Installing other Playwright browser versions with the image's Playwright
    (`playwright install`) fails if `/opt` is read-only. A project's own copy of
    Playwright downloads to `~/.cache/ms-playwright` as usual.
  - `git config --global` needs `HOME`.
  - Temp files need a writable `/tmp` or a `TMPDIR`.
  - Without `LANG`, Ruby defaults to US-ASCII instead of UTF-8.
  - With no `HOME`, bun keeps its package cache in `./node_modules/.bun-cache`,
    and packages users install with `npm -g` can't be `require()`d from outside a
    project. The image's own global packages, such as Playwright, still can.
  - Java ignores `TMPDIR` and always uses `/tmp`, so on a read-only `/tmp`, Java
    programs that create temp files fail. Maven only warns, because it can't
    unpack its console-color library there. This happens with or without the
    image's environment.

### Other runtime behavior

- **Runs as UID 1001, GID 0**, the same as the base image. The toolchains in `/opt`
  are owned by `1001:0` and are group-writable, for deployments where the root
  filesystem is writable, including under OpenShift's arbitrary UIDs. Ruby is a
  system package in `/usr`, owned by root, and gems always install to `~/.gem`.
- **Every tool is on PATH**, through the image's `ENV` and through the
  `/usr/local/bin` links. Shells that start with a clean environment
  (`env -i bash -l`, `su -`) restore the environment from `/etc/mrw/env`.
- **`python3` is 3.13.18.** `/opt/python/current/bin` comes before `/usr/bin`. The
  OS's own `/usr/bin/python3` (3.9) is still there for system tools. The
  `EXTERNALLY-MANAGED` marker is removed, so `pip install` works without a venv.
- **nvm works in every bash shell, including `bash -c`.** `BASH_ENV` loads it in
  non-interactive shells, and `/etc/profile.d/mrw.sh` loads it in login and
  interactive shells. Until a default version is set, `nvm` is a stub that loads
  the real nvm on first use, so shells start with no delay (loading nvm right away
  would add about 20 ms to every `bash -c`). Like stock nvm, the **first
  `nvm install` becomes the default**, and new shells then use that Node. Run
  `nvm alias default system` to go back to the image's Node 22.
- **Chromium runs headless only.** UBI has no Xvfb. Playwright's Chromium build is
  "Chrome for Testing", so `chromium --version` prints `Google Chrome for Testing …`.
  The `chromium` command adds `--no-sandbox`, because containers usually can't
  create the user namespaces Chromium's sandbox needs. Playwright does the same
  thing by default. Only DejaVu fonts are available in UBI, so CJK and emoji text
  won't render.
- **Global Node packages can be `require()`d from anywhere**, through Node's
  default search directories: `/opt/node/lib/node` for the image's packages and
  `~/.node_modules` for ones installed with `npm -g`. For example,
  `node -e "require('playwright')"` works outside a project.
- `LANG=C.UTF-8`, so Ruby and Python default to UTF-8.

## Layout

```
.
├── Dockerfile                 # versions/checksums block, one stage per toolchain, final stage
├── build/                     # build-time helpers (not copied into the image)
│   ├── fetch                  #   download + verify sha256/sha512
│   ├── link-commands          #   /usr/local/bin symlinks for every toolchain command
│   ├── patch-playwright.js    #   Playwright's default browser directory -> /opt/ms-playwright
│   └── rubygems-defaults.rb   #   RubyGems defaults: gems install to the home without GEM_HOME
├── rootfs/                    # files copied into the image
│   ├── etc/profile.d/mrw.sh   #   per-shell setup: restore env, set up HOME, TMPDIR, lazy nvm
│   └── usr/local/bin/
│       ├── mrw-entrypoint     #   entrypoint: set up HOME, then exec remote-worker
│       └── mrw-init-home      #   creates HOME and links rustup/nvm/Playwright content from /opt
├── tests/smoke.sh             # versions, toolchains, Chromium, nvm, PATH, permissions,
│                              # read-only-root behavior, fixed-PATH behavior, entrypoint
├── Makefile                   # local build / test / lint / publish
├── .github/
│   ├── workflows/image.yml    # CI: lint → native per-arch build + smoke test → push → merge tags
│   └── dependabot.yml         # weekly PRs for the base image and action versions
├── .dockerignore              # build-context allow-list
└── .gitignore
```

## Local development

Requires `make` and either `podman` (used if installed) or `docker`.

The image is about 3.5 GB. A first local build takes about 3 minutes on an Apple
Silicon Mac and needs roughly 7 GB of free space in the podman machine for layers.
Rebuilds without changes take seconds. Don't pass podman's `--jobs` in
`BUILD_FLAGS`: it makes the first build faster, but with podman 5.7 it loses cache
entries, so every rebuild redoes most steps and uses several more GB.

```sh
make build    # build for this machine's platform
make test     # run tests/smoke.sh against the build
make lint     # run hadolint on the Dockerfile
make shell    # open a bash shell in the image
make help     # list targets and show the IMAGE/VERSION that will be used
```

The image name comes from the git `origin` remote (`ghcr.io/<owner>/<repo>`).
Until a remote is set, builds are tagged `localhost/mrw:<version>`.

## Changing a tool version

1. Edit the version in the block at the top of the `Dockerfile`. Update its checksums
   from the upstream release (e.g. `SHASUMS256.txt` for Node, `.sha256` files for uv
   and rustup, the Go download JSON, the Adoptium API for Java).
2. `make build test`. The smoke test reads every `*_VERSION` from the Dockerfile and
   checks that the matching tool reports it.

Notes for specific tools:

- **Python** comes straight from
  [python-build-standalone](https://github.com/astral-sh/python-build-standalone),
  not from `uv python install`, because uv 0.11.32 predates Python 3.13.18.
  `PYTHON_BUILD` is the python-build-standalone release tag that contains
  `PYTHON_VERSION`, and the checksums come from that release's `SHA256SUMS`.
- **Poetry** lives in its own venv at `/opt/poetry`, installed with pip. The build
  never runs uv, because the x86_64 uv binary segfaults under QEMU, which would break
  cross-arch builds. On real amd64 hardware uv works normally.
- **Ruby** is Red Hat's prebuilt `ruby` module from the UBI 9 repos, not compiled.
  ruby-lang.org publishes no Linux binaries, and the portable builds that exist
  (rv-ruby, setup-ruby's) need a newer glibc than UBI 9's 2.34. `RUBY_VERSION` is
  the module stream (`3.3`; UBI 9 has no `3.4` stream yet). The patch release,
  RubyGems, and Bundler are whatever the stream has when the layer is built, because
  UBI's repos keep only the latest build. The layer is cached, so to pick up a new
  Red Hat build, rebuild without the cache (a base image bump also does it).
  - Red Hat splits the gems that come with Ruby (json, rake, irb, minitest, ...)
    into their own packages; the Dockerfile lists them. `repl_type_completor`
    isn't packaged.
  - Native gem extensions need `redhat-rpm-config`, because Red Hat's Ruby compiles
    them with the `-specs=/usr/lib/rpm/redhat/...` flags its own packages use.
  - Red Hat's `rubygems/defaults/operating_system.rb` stays in place. The image's
    `build/rubygems-defaults.rb` is installed as `rubygems/defaults/ruby.rb`, which
    RubyGems loads after it, and only changes where gems and their executables
    install.
- **Chromium** follows `PLAYWRIGHT_VERSION`; you never set it on its own.

Dependabot only updates the base image's `FROM` line. Toolchain versions are bumped
by hand (Renovate's regex manager could automate this).

## Publishing

CI (`.github/workflows/image.yml`) builds each architecture on its own native runner
(`ubuntu-24.04` and `ubuntu-24.04-arm`) and smoke-tests it there. On pushes, it
pushes each architecture's image by digest, then merges them into multi-arch tags:

| Event                | Tags pushed                  |
|----------------------|------------------------------|
| Pull request         | none (build and test only)   |
| Push to `main`       | `main`, `sha-<short>`        |
| Push tag `v1.2.3`    | `1.2.3`, `1.2`, `latest`     |

To cut a release:

```sh
git tag v1.0.0 && git push origin v1.0.0
```

The arm64 runner is free for public repositories. For a private repository, check
that your plan includes `ubuntu-24.04-arm`. If it doesn't, change that matrix entry
to `ubuntu-24.04` and add `docker/setup-qemu-action`. The build works under
emulation, but several tools crash under QEMU, so that job's smoke test needs
`SMOKE_SKIP` (see below).

When the workflow first pushes, GHCR creates the package as **private**. To make it
public, go to the package's settings page on GitHub and change its visibility.

The Dockerfile clears the `org.opencontainers.image.*` labels inherited from the base
image, and CI sets `source` to this repo. GHCR therefore links the package to this
repo, not to `rossoctl/moca`.

### Publishing by hand

```sh
gh auth refresh -h github.com -s write:packages
gh auth token | podman login ghcr.io -u <github-user> --password-stdin
make publish VERSION=1.0.0
```

`make publish` builds both architectures locally and refuses to push a `dev` or
`-dirty` version. On an arm64 Mac:

- **Time:** the amd64 half builds under QEMU emulation, so it's slower than the
  arm64 half. (It used to take about 20 minutes, mostly compiling Ruby, which the
  image now installs as a package.)
- **Disk:** a from-scratch two-arch build needs about 20 GB free in the podman
  machine (`podman machine ssh <name> -- df -h /var`), because both architectures'
  build stages and final images are on disk at once.
- **Testing amd64 under emulation is partial.** uv, rustc, Go programs, bun's
  runtime, and Chromium all crash under QEMU (QEMU-specific crashes, not bugs in the
  image). Skip them with
  `SMOKE_SKIP="uv uvx rustc go bun bunx chromium" tests/smoke.sh <amd64 image>`,
  which skips their version checks and every test step that runs them. To check
  that those binaries' shared libraries are present, run `ldd` on them inside the
  image. Only a real amd64 machine, such as CI's native runner, can fully test the
  amd64 image.

## Updating the base image

The `FROM` line pins the base image by both tag and digest. Dependabot opens a PR
when a new release appears. To bump it by hand, look up the index digest and update
both parts:

```sh
docker buildx imagetools inspect ghcr.io/rossoctl/moca-remote-worker:<version>
```
