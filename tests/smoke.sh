#!/usr/bin/env bash
# Smoke-test a built image. It checks:
#   1. the image runs as the expected user
#   2. each tool reports the version pinned in the Dockerfile
#   3. compilers, interpreters, and native stdlib modules actually work
#   4. Playwright can drive Chromium, and `chromium` works on its own
#   5. nvm loads in non-interactive bash, and every tool is on PATH even in a
#      login shell that starts with a clean environment
#   6. an arbitrary UID in group 0 (OpenShift-style) can write to the toolchains
#   7. with a read-only root, no writable /tmp, and a fresh /workspace volume
#      (roughly how ECS runs it), the entrypoint sets up HOME and starts the worker
#   8. in that container, every tool keeps its caches and installs under
#      /workspace, and the tools that used to fail there now work
#   9. without the image's ENV or ENTRYPOINT (only a fixed PATH, no HOME, a
#      home that was never set up): every toolchain command resolves through
#      /usr/local/bin, and the tools still work and use /workspace. Also, the
#      entrypoint started without the ENV gives the worker the image's
#      environment
# Nothing here needs network access.
#
# Usage: tests/smoke.sh IMAGE     (set ENGINE=docker|podman to choose an engine)
set -euo pipefail

IMAGE="${1:?usage: $0 IMAGE}"
ENGINE="${ENGINE:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}"
EXPECTED_UID="${EXPECTED_UID:-1001}"
# Tools to skip, space-separated: their version checks, plus the steps below
# that run them (go, rustc, bun, chromium, uv). For an amd64 image under QEMU
# on an arm64 host, where these crash, use
#   SMOKE_SKIP="uv uvx rustc go bun bunx chromium"
SKIP=" ${SMOKE_SKIP:-} "
skipped() { [[ "$SKIP" == *" $1 "* ]]; }
DOCKERFILE="$(cd "$(dirname "$0")/.." && pwd)/Dockerfile"

fail() { echo "FAIL  $*" >&2; exit 1; }
pass() { echo "ok    $*"; }
run()  { "$ENGINE" run --rm --entrypoint /bin/bash "$@"; }

# The *_VERSION ARGs in the Dockerfile are the source of truth.
while IFS='=' read -r key value; do
  printf -v "$key" '%s' "$value"
done < <(sed -nE 's/^ARG ([A-Z0-9_]+_VERSION)=(.+)$/\1=\2/p' "$DOCKERFILE")

echo "==> smoke testing $IMAGE with $ENGINE"

# --- 1. User -----------------------------------------------------------------
uid="$("$ENGINE" run --rm --entrypoint id "$IMAGE" -u)"
[[ "$uid" == "$EXPECTED_UID" ]] || fail "runs as uid $uid, expected $EXPECTED_UID"
pass "runs as uid $uid"

# --- 2. Versions -------------------------------------------------------------
# label | command run in the image | text the output must contain
CHECKS=(
  "node|node --version|v${NODE_VERSION}"
  "npm|npm --version|${NPM_VERSION}"
  "pnpm|pnpm --version|${PNPM_VERSION}"
  "yarn|yarn --version|${YARN_VERSION}"
  "bun|bun --version|${BUN_VERSION}"
  "bunx|bunx --version|${BUN_VERSION}"
  "nvm|nvm --version|${NVM_VERSION}"
  "playwright|playwright --version|Version ${PLAYWRIGHT_VERSION}"
  "python|python --version|Python ${PYTHON_VERSION}"
  "python3|python3 --version|Python ${PYTHON_VERSION}"
  "pip|pip --version|pip ${PIP_VERSION} "
  "pip3|pip3 --version|pip ${PIP_VERSION} "
  "uv|uv --version|uv ${UV_VERSION}"
  "uvx|uvx --version|${UV_VERSION}"
  "poetry|poetry --version|version ${POETRY_VERSION}"
  "rustc|rustc --version|rustc ${RUST_VERSION} "
  "cargo|cargo --version|cargo ${RUST_VERSION} "
  "rustup|rustup --version|rustup ${RUSTUP_VERSION} "
  "go|go version|go${GO_VERSION} "
  # RUBY_VERSION is a module stream (e.g. 3.3); RubyGems comes with it.
  "ruby|ruby --version|ruby ${RUBY_VERSION}."
  "gem|gem env|RUBY VERSION: ${RUBY_VERSION}."
  "bundle|bundle --version|Bundler version"
  "java|java -version|\"${JAVA_VERSION}\""
  "javac|javac -version|javac ${JAVA_VERSION}"
  "mvn|mvn --version|Apache Maven ${MAVEN_VERSION} "
  "gradle|gradle --version --offline|Gradle ${GRADLE_VERSION}"
  # Playwright's Chromium is a "Chromium" or "Chrome for Testing" build.
  "chromium|chromium --version|Chrom"
  "rsync|rsync --version|rsync  version"
)

probe=""
for check in "${CHECKS[@]}"; do
  IFS='|' read -r label cmd _ <<<"$check"
  [[ "$SKIP" == *" $label "* ]] && continue
  probe+="printf '%s|%s\n' '$label' \"\$($cmd 2>&1 | tr '\n' ' ')\";"
done
results="$(run "$IMAGE" -c "$probe")"

bad=0
for check in "${CHECKS[@]}"; do
  IFS='|' read -r label _ want <<<"$check"
  if [[ "$SKIP" == *" $label "* ]]; then echo "skip  $label"; continue; fi
  got="$(grep -m1 "^${label}|" <<<"$results" | cut -d'|' -f2-)"
  if [[ "$got" == *"$want"* ]]; then
    pass "$label: ${got:0:70}"
  else
    echo "FAIL  $label: expected '$want', got '${got:0:200}'" >&2
    bad=1
  fi
done
(( bad == 0 )) || fail "version checks failed"

# --- 3. Toolchains work --------------------------------------------------------
# shellcheck disable=SC2016  # expands inside the container
run -e SMOKE_SKIP="${SMOKE_SKIP:-}" "$IMAGE" -c '
set -euo pipefail
skip() { case " ${SMOKE_SKIP:-} " in *" $1 "*) echo "skip  $1 step" >&2; return 0 ;; esac; return 1; }
cd "$(mktemp -d)"

printf "int main(void){return 0;}\n" > t.c && gcc t.c -o t-c && ./t-c
printf "#include <iostream>\nint main(){std::cout<<\"\";}\n" > t.cpp && g++ t.cpp -o t-cpp && ./t-cpp

printf "package main\nfunc main(){}\n" > t.go
skip go || go run t.go

skip rustc || { cargo new --quiet --vcs none rs && cargo run --quiet --offline --manifest-path rs/Cargo.toml >/dev/null; }

printf "class T{public static void main(String[] a){}}\n" > T.java && javac T.java && java -cp . T

python -c "import ssl, sqlite3, ctypes, zlib, lzma, bz2, readline, venv"
python -m venv v && v/bin/python -c "import sys; assert sys.prefix != sys.base_prefix"

# Red Hat packages many of the gems that come with Ruby separately.
ruby -e "%w(yaml openssl zlib fiddle psych json bigdecimal io/console irb rdoc rake minitest test/unit/assertions rexml/document net/smtp).each { |l| require l }"
# A native extension, as `gem install` builds one (needs ruby-devel and
# redhat-rpm-config).
mkdir rbext
printf "%s\n" "#include <ruby.h>" "void Init_t(void) {}" > rbext/t.c
printf "%s\n" "require \"mkmf\"" "create_makefile(\"t\")" > rbext/extconf.rb
(cd rbext && ruby extconf.rb >/dev/null && make -s >/dev/null) && ruby -I rbext -e "require %q(t)"

node -e "require(\"node:crypto\").createHash(\"sha256\")"
skip bun || bun -e "1"
' || fail "a toolchain failed to compile or run (see output above)"
pass "gcc, g++, go, cargo, javac/java, python stdlib + venv, ruby stdlib + native extension, node, bun all work (minus any skips)"

# --- 4. Chromium ----------------------------------------------------------------
if skipped chromium; then
  echo "skip  Chromium launch"
else
out="$(run "$IMAGE" -c '
node -e "
const { chromium } = require(\"playwright\");
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  await page.setContent(\"<h1>playwright-ok</h1>\");
  console.log(await page.textContent(\"h1\"));
  await browser.close();
})().catch((e) => { console.error(e); process.exit(1); });
"
chromium --headless --disable-gpu --dump-dom "data:text/html,<p>chromium-ok</p>" 2>/dev/null
')" || fail "Chromium did not run: $out"
[[ "$out" == *playwright-ok* ]] || fail "Playwright could not drive Chromium: $out"
[[ "$out" == *chromium-ok* ]] || fail "chromium --headless did not render: $out"
pass "Playwright drives Chromium; chromium --headless renders a page"
fi

# --- 5. nvm in non-interactive bash ----------------------------------------------
out="$(run "$IMAGE" -c 'type -t nvm && nvm current')"
[[ "$out" == *function*system* ]] || fail "nvm not loaded in 'bash -c' (got: $out)"
pass "nvm loads in non-interactive bash; image Node is active"

tools="node npm python3 pip uv poetry cargo rustc go ruby gem java mvn gradle bun pnpm yarn chromium rsync"
out="$(run "$IMAGE" -c "env -i /bin/bash -lc 'for t in $tools; do command -v \$t >/dev/null || echo \"missing: \$t\"; done; echo HOME=\$HOME'")"
[[ "$out" != *missing* && "$out" == *HOME=/workspace/* ]] || fail "clean-environment login shell is missing tools or HOME: $out"
pass "all tools on PATH, and HOME set, even in a login shell started with env -i"

# --- 6. Arbitrary UID in group 0 can write to toolchains ---------------------------
# shellcheck disable=SC2016  # expands inside the container
run --user 12345:0 -e HOME=/tmp "$IMAGE" -c '
set -euo pipefail
for d in /opt/node /opt/node/bin /opt/node/lib/node_modules \
         /opt/python /opt/python/current/lib/python3.*/site-packages \
         /opt/uv /opt/uv/bin /opt/poetry /opt/poetry/lib/python3.*/site-packages \
         /opt/rust /opt/rust/cargo/bin /opt/rust/rustup \
         /opt/bun /opt/bun/bin /opt/nvm /opt/ms-playwright; do
  touch "$d/.write-test" && rm "$d/.write-test" || { echo "not writable: $d"; exit 1; }
done
' || fail "toolchain directories are not group-writable"
pass "toolchain directories are writable by an arbitrary UID in group 0"

# --- 7. Read-only root: the entrypoint sets up HOME and starts the worker ---------
# A read-only root, no writable /tmp (podman adds a tmpfs unless told not to;
# docker doesn't), and a fresh volume at /workspace. With no relay available,
# the worker logs its config and keeps retrying, so a startup line plus a
# running container is enough to pass.
vol="mrw-smoke-$$-$RANDOM"
"$ENGINE" volume create "$vol" >/dev/null
ro=(--read-only -v "$vol:/workspace")
[[ "$(basename "$ENGINE")" == podman ]] && ro+=(--read-only-tmpfs=false)
cid="" cid2="" cid3="" vol2=""
cleanup() {
  for c in $cid $cid2 $cid3; do "$ENGINE" rm -f "$c" >/dev/null 2>&1 || true; done
  for v in $vol $vol2; do "$ENGINE" volume rm -f "$v" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT
# wait_for_worker CONTAINER: wait for the worker's startup line, then check
# it's still running.
wait_for_worker() {
  local started=""
  for _ in $(seq 1 30); do
    if grep -q 'worker: relay=' <<<"$("$ENGINE" logs "$1" 2>&1)"; then started=1; break; fi
    sleep 0.5
  done
  [[ -n "$started" ]] || { "$ENGINE" logs "$1" >&2 || true; fail "remote-worker did not log startup"; }
  [[ "$("$ENGINE" inspect -f '{{.State.Running}}' "$1")" == "true" ]] || fail "remote-worker exited"
}
cid="$("$ENGINE" run -d "${ro[@]}" "$IMAGE")"
wait_for_worker "$cid"
pass "entrypoint sets up HOME and starts the worker (read-only root, fresh /workspace volume)"

# --- 8. Read-only root: tools use /workspace -----------------------------------------
# shellcheck disable=SC2016  # expands inside the container
"$ENGINE" exec -e SMOKE_SKIP="${SMOKE_SKIP:-}" "$cid" /bin/bash -c '
set -euo pipefail
skip() { case " ${SMOKE_SKIP:-} " in *" $1 "*) echo "skip  $1 step" >&2; return 0 ;; esac; return 1; }
under() { case "$2" in /workspace/*) ;; *) echo "$1 is \"$2\", not under /workspace"; exit 1 ;; esac; }

[ ! -w / ] || { echo "root filesystem is writable; this check needs a read-only root"; exit 1; }
[ -e "$HOME/.mrw-home" ] || { echo "the entrypoint did not set up $HOME"; exit 1; }
[ "${TMPDIR:-}" = "$HOME/.tmp" ] || { echo "TMPDIR is ${TMPDIR:-unset}, expected $HOME/.tmp"; exit 1; }

under "npm cache" "$(npm config get cache)"
under "npm global prefix" "$(npm config get prefix)"
under "yarn cache" "$(yarn cache dir)"
under "pnpm store" "$(pnpm store path)"
skip bun || under "bun cache" "$(bun pm cache)"
under "pip cache" "$(pip cache dir)"
skip uv || under "uv cache" "$(uv cache dir)"
under "poetry cache" "$(poetry config cache-dir)"
skip go || under "GOPATH" "$(go env GOPATH)"
skip go || under "GOCACHE" "$(go env GOCACHE)"
under "CARGO_HOME" "$CARGO_HOME"
under "RUSTUP_HOME" "$RUSTUP_HOME"
under "gem install dir" "$(gem env gemdir)"
under "Java user.home (Maven, Gradle)" "$(java -XshowSettings:properties -version 2>&1 | sed -n "s/^ *user.home = //p")"
under "nvm" "$NVM_DIR"
under "Playwright browsers" "$PLAYWRIGHT_BROWSERS_PATH"

cd "$(mktemp -d)"
printf "package main\nfunc main(){}\n" > m.go
skip go || go build -o m m.go
skip rustc || { cargo new -q --vcs none rs && cargo build -q --offline --manifest-path rs/Cargo.toml; }
rustup toolchain list | grep -q default
python -m venv v
git config --global user.name smoke && [ -f "$HOME/.gitconfig" ]
gradle --version --offline >/dev/null && [ -d "$HOME/.gradle" ]
touch "$NVM_DIR/.write-test" && rm "$NVM_DIR/.write-test" && nvm --version >/dev/null
skip chromium || node -e "
const { chromium } = require(\"playwright\");
(async () => { const b = await chromium.launch(); await b.close(); })()
  .catch((e) => { console.error(e.message); process.exit(1); });
"
' || fail "a tool wrote outside /workspace or failed on the read-only root (see output above)"
pass "caches, installs, and config all live under /workspace; builds, venvs, git, Gradle, nvm, and Chromium work on a read-only root"

# --- 9. Without the image's environment -------------------------------------------
# Some runtimes ignore the image's ENV and ENTRYPOINT, and run commands with
# only a fixed PATH and no HOME. This starts a container that way, with a
# fresh volume (so the home has never been set up) and a writable /tmp, and
# runs the checks with nothing but that PATH.
FIXED_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
vol2="mrw-smoke-$$-$RANDOM"
"$ENGINE" volume create "$vol2" >/dev/null
ro3=(--read-only -v "$vol2:/workspace")
# podman's --read-only already mounts a tmpfs at /tmp; docker's doesn't.
[[ "$(basename "$ENGINE")" == podman ]] || ro3+=(--tmpfs /tmp)
cid3="$("$ENGINE" run -d "${ro3[@]}" --entrypoint /usr/bin/sleep "$IMAGE" infinity)"
# shellcheck disable=SC2016  # expands inside the container
out="$("$ENGINE" exec "$cid3" env -i PATH="$FIXED_PATH" SMOKE_SKIP="${SMOKE_SKIP:-}" /bin/sh -c '
set -eu
skip() { case " ${SMOKE_SKIP:-} " in *" $1 "*) echo "skip  $1 step" >&2; return 0 ;; esac; return 1; }
under() { case "$2" in /workspace/*) ;; *) echo "$1 is \"$2\", not under /workspace"; exit 1 ;; esac; }
[ -z "${HOME:-}" ] || { echo "HOME is set; this check needs an empty environment"; exit 1; }
[ ! -e /workspace/.home ] || { echo "/workspace/.home exists; this check needs a home that was never set up"; exit 1; }

# Every command in the image PATH toolchain directories resolves through
# /usr/local/bin to the same file it resolves to through the image PATH.
# Rust is the exception: its links point at the toolchain binaries rather
# than the rustup proxies (see build/link-commands).
image_path=$(. /etc/mrw/env && echo "$PATH")
rust_bin=/opt/rust/rustup/toolchains/$(sed -n "s/^default_toolchain = \"\(.*\)\"\$/\1/p" /opt/rust/rustup/settings.toml)/bin
seen=" " count=0
IFS=:
for d in $image_path; do
  case "$d" in /opt/*|/usr/local/go/*) ;; *) continue ;; esac
  for f in "$d"/*; do
    n=${f##*/}
    case "$n" in *.bat|*.cmd) continue ;; esac
    { [ -f "$f" ] && [ -x "$f" ]; } || continue
    case "$seen" in *" $n "*) continue ;; esac
    seen="$seen$n "
    want=$f
    if [ "$d" = /opt/rust/cargo/bin ] && [ "$n" != rustup ]; then
      want=$rust_bin/$n
      [ -x "$want" ] || continue
    fi
    got=$(command -v "$n" || true)
    [ "$got" = "/usr/local/bin/$n" ] || { echo "$n resolves to \"$got\", expected /usr/local/bin/$n"; exit 1; }
    [ "$(readlink -f "$got")" = "$(readlink -f "$want")" ] \
      || { echo "/usr/local/bin/$n is $(readlink -f "$got"), expected $(readlink -f "$want")"; exit 1; }
    count=$((count + 1))
  done
done
unset IFS
[ "$count" -ge 65 ] || { echo "only $count commands found; expected about 70"; exit 1; }

python3 -c "import sys; assert sys.prefix.startswith(\"/opt/python/\"), sys.prefix"
under "npm global prefix" "$(npm config get prefix)"
under "npm cache" "$(npm config get cache)"
node -e "require(\"playwright\")"
under "pip cache" "$(pip cache dir)"
skip go || under "GOPATH" "$(go env GOPATH)"
skip go || under "GOCACHE" "$(go env GOCACHE)"
under "gem install dir" "$(gem env gemdir)"
ruby -e "require %q(bundler)" && gem list -i rake >/dev/null
java -version 2>/dev/null && mvn -v >/dev/null && gradle --version --offline >/dev/null

cd "$(mktemp -d)"
printf "package main\nfunc main(){}\n" > m.go
skip go || go build -o m m.go
skip rustc || { cargo new -q --vcs none rs && cargo build -q --offline --manifest-path rs/Cargo.toml; }
skip bun || bun -e "1"
skip chromium || node -e "
const { chromium } = require(\"playwright\");
(async () => { const b = await chromium.launch(); await b.close(); })()
  .catch((e) => { console.error(e.message); process.exit(1); });
"
echo "$count"
')" || fail "a command failed or wrote outside /workspace without the image's environment: $out"
pass "no ENV, no HOME, no entrypoint, fresh volume: ${out##*$'\n'} commands resolve via /usr/local/bin, and the tools work and use /workspace"

# The entrypoint, started with only a fixed PATH, gives the worker (and so
# the commands it runs) the image's environment.
cid2="$("$ENGINE" run -d "${ro[@]}" --entrypoint /usr/bin/env "$IMAGE" -i PATH="$FIXED_PATH" /usr/local/bin/mrw-entrypoint)"
wait_for_worker "$cid2"
env1="$("$ENGINE" exec "$cid2" sh -c 'tr "\0" "\n" < /proc/1/environ')"
[[ "$env1" == *"HOME=/workspace/.home"* && "$env1" == *"PATH="*/opt/node/bin* ]] \
  || fail "worker started without the image's environment: $env1"
pass "entrypoint started with only a fixed PATH gives the worker the image's environment"

echo "==> all smoke tests passed"
