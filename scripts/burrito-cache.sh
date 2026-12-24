#!/bin/sh
# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0
#
# Remove the extracted Burrito runtime payload for gitspace, using Burrito's
# own `maintenance uninstall` command when the installed binary is available.
# If a running beam.smp is currently executing from that cache (for example
# `gitspace run install` is the outer caller), deletion is deferred until the
# process exits so lazy module loading cannot crash it.

set -eu

mode=${1:-}
case "$mode" in
  clean|wait-clean|auto) ;;
  *)
    echo "usage: $0 {auto|clean|wait-clean} [dir-or-bin] [bin-or-cache] [xdg-data-home]" >&2
    exit 2
    ;;
esac

bin=${2:-}
cache_or_dir=${3:-}
xdg_data_home=${4:-${XDG_DATA_HOME:-}}

busy() {
  dir=$1
  bin_path=$2

  for proc in /proc/[0-9]*; do
    [ -r "$proc/comm" ] || continue

    if [ "$(cat "$proc/comm" 2>/dev/null)" = "beam.smp" ] &&
       grep -Fqxz -- "$dir" "$proc/cmdline" 2>/dev/null; then
      return 0
    fi

    # Also catch the native Burrito wrapper before it execs BEAM.
    if [ -n "$bin_path" ] && [ -r "$proc/exe" ]; then
      exe=$(readlink "$proc/exe" 2>/dev/null || true)
      case "$exe" in
        "$bin_path"|"$bin_path (deleted)") return 0 ;;
      esac
    fi
  done

  return 1
}

clean_one() {
  dir=$1
  bin_path=${2:-}
  [ -n "$dir" ] && [ -d "$dir" ] || return 0

  if busy "$dir" "$bin_path"; then
    return 1
  fi

  # Move the payload cache out of the way atomically first, so a concurrently
  # starting wrapper sees a missing cache and extracts the fresh payload
  # instead of launching BEAM from a half-deleted tree.
  backup="${dir}.uninstall.$$"
  if mv "$dir" "$backup" 2>/dev/null; then
    # A wrapper can start in the gap between the busy check and the mv. Check
    # both paths after the move; if anything started, restore the cache and
    # let the caller defer/retry instead of deleting a live runtime.
    if busy "$dir" "$bin_path" || busy "$backup" "$bin_path"; then
      mv "$backup" "$dir" 2>/dev/null || true
      return 1
    fi
    rm -rf "$backup"
    return 0
  fi

  return 1
}

if [ "$mode" = "clean" ]; then
  clean_one "$bin" || true
  exit 0
fi

if [ "$mode" = "wait-clean" ]; then
  dir=$bin
  bin_path=$cache_or_dir

  # Wait until the user's gitspace command has exited, then require a quiet
  # interval and re-check both BEAM and the wrapper process. Retry if a
  # wrapper races the atomic move.
  while :; do
    while busy "$dir" "$bin_path"; do
      sleep 0.2
    done
    sleep 1
    if busy "$dir" "$bin_path"; then
      continue
    fi
    clean_one "$dir" "$bin_path" && exit 0
  done
fi

# auto: resolve the installed wrapper's cache directory (or fall back to glob)
if [ -n "$bin" ] && [ -x "$bin" ]; then
  dir=$(XDG_DATA_HOME="$xdg_data_home" "$bin" maintenance directory 2>/dev/null | tail -n 1 || true)
else
  dir=""
fi

if [ -n "$dir" ]; then
  [ -d "$dir" ] || exit 0

  if busy "$dir" "$bin"; then
    echo "Burrito payload cache in use; deferring refresh until gitspace exits: $dir"
    nohup "$0" wait-clean "$dir" "$bin" "$xdg_data_home" </dev/null >/dev/null 2>&1 &
  elif ! clean_one "$dir" "$bin"; then
    echo "Burrito payload cache became busy; deferring refresh until gitspace exits: $dir"
    nohup "$0" wait-clean "$dir" "$bin" "$xdg_data_home" </dev/null >/dev/null 2>&1 &
  fi
  exit 0
fi

# Fallback when no installed binary exists (e.g. staged uninstall): clean the
# known cache pattern. Only used when `maintenance directory` was unavailable.
base=${cache_or_dir:-}
if [ -n "$base" ] && [ -d "$base" ]; then
  for dir in "$base"/gitspace_erts-*; do
    [ -d "$dir" ] || continue
    if busy "$dir" ""; then
      nohup "$0" wait-clean "$dir" "" "$xdg_data_home" </dev/null >/dev/null 2>&1 &
    elif ! clean_one "$dir" ""; then
      nohup "$0" wait-clean "$dir" "" "$xdg_data_home" </dev/null >/dev/null 2>&1 &
    fi
  done
fi
