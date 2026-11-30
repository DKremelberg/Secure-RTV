#!/usr/bin/env bash
# Build/download sandboxes. Source this file; do not execute it directly.

_sr_build_base() {
  local root="$1" cache="$2"; shift 2
  local -a args=(
    --die-with-parent --new-session
    --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try
    --disable-userns --cap-drop ALL --clearenv
    --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --tmpfs /home
    --dir /home/build
    --ro-bind /usr /usr
    --ro-bind-try /bin /bin --ro-bind-try /sbin /sbin
    --ro-bind-try /lib /lib --ro-bind-try /lib64 /lib64
    --ro-bind /etc /etc
    --ro-bind "$root" /app
    --bind "$cache" /cache
    --setenv HOME /home/build
    --setenv USER build
    --setenv LOGNAME build
    --setenv LANG C.UTF-8
    --setenv PATH /tools/bin:/usr/local/bin:/usr/bin:/bin
    --setenv PYTHONNOUSERSITE 1
    --setenv PYTHONDONTWRITEBYTECODE 1
    --setenv PIP_DISABLE_PIP_VERSION_CHECK 1
    --setenv PIP_CACHE_DIR /cache/pip
    --setenv UV_CACHE_DIR /cache/uv
    --setenv HF_HOME /cache/huggingface
    --setenv XDG_CACHE_HOME /cache
    --chdir /app
  )
  bwrap "${args[@]}" "$@"
}

tools_bootstrap_sandbox() {
  local root="$1" tools="$2" cache="$3"; shift 3
  _sr_build_base "$root" "$cache" --bind "$tools" /tools "$@"
}

build_sandbox_base() {
  local root="$1" tools="$2" cache="$3"; shift 3
  _sr_build_base "$root" "$cache" --ro-bind "$tools" /tools "$@"
}

source_checkout_sandbox() {
  local root="$1" tools="$2" cache="$3" vendor="$4"; shift 4
  _sr_build_base "$root" "$cache" \
    --ro-bind "$tools" /tools \
    --bind "$vendor" /vendor \
    "$@"
}

backend_build_sandbox() {
  local root="$1" tools="$2" cache="$3" backend="$4"; shift 4
  [[ -d "$backend/.venv" ]] || { echo "Backend environment mount is missing" >&2; return 1; }
  _sr_build_base "$root" "$cache" \
    --ro-bind "$tools" /tools \
    --ro-bind "$backend" /src \
    --bind "$backend/.venv" /src/.venv \
    --chdir /src \
    "$@"
}

model_download_sandbox() {
  local root="$1" tools="$2" cache="$3" backend="$4" models="$5"; shift 5
  local -a token_args=()
  if [[ -n "${HF_TOKEN:-}" ]]; then
    token_args+=(--setenv HF_TOKEN "$HF_TOKEN")
  fi
  _sr_build_base "$root" "$cache" \
    --ro-bind "$tools" /tools \
    --ro-bind "$backend" /src \
    --bind "$models" /models \
    "${token_args[@]}" \
    --chdir /src \
    "$@"
}
