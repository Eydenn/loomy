#!/usr/bin/env bash
# One rule for the per-user Loomy folders (config, cache, state). To be sourced. Bash 3.2 compatible.
# The twin of Loomy::PrivateGroup::xdg_base (scripts/lib/private-group.pl).
#   loomy_xdg_base <config|cache|state>   the absolute base folder, or status 1 when none exists
#   loomy_xdg_path <kind> <relative>      "<base>/<relative>"; when no base exists a path under /dev/null, which can
#                                         be neither read nor created, so nothing is ever read or written relative
#                                         to the working directory (a cloned project must not feed ./loomy/config)
# An $XDG_*_HOME value counts only when it is an absolute path; otherwise $HOME/<default> when HOME is absolute;
# otherwise there is no base (nothing is persisted, loomy doctor names the cause). Trailing slashes are dropped.
loomy_xdg_base() {
  local var def v
  case "${1:-}" in
    config) var=XDG_CONFIG_HOME def=.config ;;
    cache) var=XDG_CACHE_HOME def=.cache ;;
    state) var=XDG_STATE_HOME def=.local/state ;;
    *) return 1 ;;
  esac
  v="${!var:-}"
  if [[ "$v" != /* ]]; then
    [[ "${HOME:-}" == /* ]] || return 1
    v="$HOME/$def"
  fi
  while [[ "$v" == */ ]]; do v="${v%/}"; done
  [[ -n "$v" ]] || return 1
  printf '%s\n' "$v"
}
loomy_xdg_path() {
  local b
  if b="$(loomy_xdg_base "$1")"; then printf '%s\n' "$b/$2"; else printf '%s\n' "/dev/null/loomy-xdg-unavailable/$2"; fi
}
# loomy_mkdir_private <dir>: creates the missing levels one at a time with mode 0700 (umask 002 must not leave a 0775 ~/.config/loomy).
# A level that already exists is never touched: it may not be ours. Status 0 when <dir> is a directory afterwards.
loomy_mkdir_private() {
  local d="$1" parent
  [[ -n "$d" ]] || return 1
  [[ -d "$d" ]] && return 0
  parent="$(dirname "$d")"
  [[ "$parent" == "$d" ]] || loomy_mkdir_private "$parent" || return 1
  mkdir -m 700 "$d" 2>/dev/null || [[ -d "$d" ]]
}
# loomy_xdg_set <var> <kind> <relative>: like loomy_xdg_path but assigns to the variable <var> without a subshell (for hot paths
# such as the prompt hook, where a fork per call is measurable).
loomy_xdg_set() {
  local _lx_v _lx_b
  case "${2:-}" in
    config) _lx_v="${XDG_CONFIG_HOME:-}"; _lx_b=.config ;;
    cache) _lx_v="${XDG_CACHE_HOME:-}"; _lx_b=.cache ;;
    state) _lx_v="${XDG_STATE_HOME:-}"; _lx_b=.local/state ;;
    *) printf -v "$1" '%s' "/dev/null/loomy-xdg-unavailable/$3"; return 1 ;;
  esac
  if [[ "$_lx_v" != /* ]]; then
    if [[ "${HOME:-}" == /* ]]; then _lx_v="$HOME/$_lx_b"; else printf -v "$1" '%s' "/dev/null/loomy-xdg-unavailable/$3"; return 1; fi
  fi
  while [[ "$_lx_v" == */ ]]; do _lx_v="${_lx_v%/}"; done
  if [[ -z "$_lx_v" ]]; then printf -v "$1" '%s' "/dev/null/loomy-xdg-unavailable/$3"; return 1; fi
  printf -v "$1" '%s' "$_lx_v/$3"
}
# loomy_xdg_available <kind>: status 0 when a base exists. loomy_xdg_say_unavailable <kind>: the translated one-line cause and the
# fix on stderr (for a command that needs to save something and cannot).
loomy_xdg_available() { loomy_xdg_base "$1" >/dev/null 2>&1; }
loomy_xdg_say_unavailable() {
  local var; var="XDG_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')_HOME"
  if declare -F t >/dev/null 2>&1; then
    { t 'No absolute folder for %s: records are not saved' "$var"; echo; t 'set HOME to an absolute path, or %s to an absolute path' "$var"; echo; } >&2
  else
    printf 'No absolute folder for %s: records are not saved\nset HOME to an absolute path, or %s to an absolute path\n' "$var" "$var" >&2
  fi
}
