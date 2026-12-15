# shellcheck shell=sh disable=SC1091  # sourced by sh and bash; sourced files exist only in the image
# Shell setup for the image. This file is read by:
#   - login shells, via /etc/profile
#   - interactive shells, via ~/.bashrc -> /etc/bashrc
#   - non-interactive bash (`bash -c ...`), via BASH_ENV set in the image
# The common path uses only shell builtins, so `bash -c` stays fast.

# 1. Restore the image's environment (PATH, HOME, toolchain variables) if this
#    shell started without it, e.g. `env -i bash -l` or `su -`.
case ":${PATH:-}:" in
  *:/opt/node/bin:*) ;;
  *) . /etc/mrw/env ;;
esac

# 2. Set up the persistent home if the entrypoint hasn't, e.g. in
#    `docker exec` or a container started with a different entrypoint.
if [ ! -e "$HOME/.mrw-home" ]; then
  /usr/local/bin/mrw-init-home >/dev/null 2>&1 || true
fi

# 3. Temp files: /tmp when it's writable, otherwise a directory in HOME.
if [ -z "${TMPDIR:-}" ] && [ ! -w /tmp ]; then
  export TMPDIR="$HOME/.tmp"
fi

# 4. nvm is a shell function, so every shell has to load it. Loading nvm.sh
#    costs about 20 ms, so it's deferred:
#    - With no default version set, `nvm` is a stub that loads nvm.sh on
#      first use, and the image's own Node stays on PATH.
#    - Once a default is set (the first `nvm install` sets one, as does
#      `nvm alias default <version>`), nvm.sh loads right away so that
#      version is on PATH in every shell. `nvm alias default system`
#      switches back.
if [ -s "$NVM_DIR/nvm.sh" ] && ! command -v nvm >/dev/null 2>&1; then
  if [ -e "$NVM_DIR/alias/default" ]; then
    . "$NVM_DIR/nvm.sh"
  else
    nvm() {
      unset -f nvm
      . "$NVM_DIR/nvm.sh"
      nvm "$@"
    }
  fi
fi

case "$-" in
  *i*)
    if [ -n "${BASH_VERSION:-}" ] && [ -s "$NVM_DIR/bash_completion" ]; then
      . "$NVM_DIR/bash_completion"
    fi
    ;;
esac
