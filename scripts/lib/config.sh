#!/usr/bin/env bash
# shellcheck disable=SC2034  # library sourced by other scripts
# Loomy user configuration: ${XDG_CONFIG_HOME:-~/.config}/loomy/config (key=value lines).
# To be sourced. Bash 3.2 compatible.
#
# Keys:
#   plan_claude        api | pro | max5 | max20 | team | enterprise
#   plan_codex         api | plus | pro100 | pro200 | business | enterprise
#   plan_claude_price  monthly price in $ (replaces the plan's default price)
#   plan_codex_price   same for the ChatGPT/Codex plan

# Translated strings (t): the language layer is loaded if the script hasn't done it already.
# shellcheck source=xdg.sh
declare -F loomy_xdg_path >/dev/null 2>&1 || source "$(dirname "${BASH_SOURCE[0]}")/xdg.sh"
if ! declare -F t >/dev/null 2>&1; then
  # shellcheck source=i18n.sh
  source "$(dirname "${BASH_SOURCE[0]}")/i18n.sh"
fi

loomy_config_file() { loomy_xdg_path config "loomy/config"; }

# loomy_config_get <key> [default]
loomy_config_get() {
  local file v fallback="${2:-}"
  [[ "$1" != max_parallel || -n "$fallback" ]] || fallback=4
  file="$(loomy_config_file)"
  [[ -f "$file" ]] && v="$(sed -n "s/^$1=//p" "$file" | tail -1)"
  echo "${v:-$fallback}"
}

# loomy_config_set <key> <value>
loomy_config_set() {
  local file tmp
  loomy_xdg_available config || { loomy_xdg_say_unavailable config; return 1; }
  file="$(loomy_config_file)"
  loomy_mkdir_private "$(dirname "$file")"
  touch "$file"
  tmp="$file.tmp.$$"
  grep -v "^$1=" "$file" >"$tmp" || true
  # "auto": removes the setting (default value or catalog choice).
  [[ "$2" == "auto" ]] || echo "$1=$2" >>"$tmp"
  mv "$tmp" "$file"
}

# loomy_config_file_shown: the config file for a header, or a translated note when no absolute base exists.
loomy_config_file_shown() { if loomy_xdg_available config; then loomy_config_file; else t 'unavailable (set HOME or XDG_CONFIG_HOME to an absolute path)'; fi; }
loomy_config_list() {
  local file
  file="$(loomy_config_file)"
  [[ -f "$file" ]] && grep -E '^[a-z_.]+=' "$file" || true
}

# Default monthly plan prices in $ (checked on 2026-09-23). Empty = pay as you go or on quote.
ai_plan_price() {
  case "$1" in
    pro|plus) echo "20" ;;
    max5|pro100) echo "100" ;;
    max20|pro200) echo "200" ;;
    team|business) echo "25" ;;
    *) echo "" ;;
  esac
}

ai_plan_label() {
  case "$1:$2" in
    claude:api|codex:api) t "API (pay as you go)"; echo ;;
    claude:pro) t "Claude Pro"; echo ;;
    claude:max5) t "Claude Max 5x"; echo ;;
    claude:max20) t "Claude Max 20x"; echo ;;
    claude:team) t "Claude Team"; echo ;;
    claude:enterprise) t "Claude Enterprise"; echo ;;
    codex:plus) t "ChatGPT Plus"; echo ;;
    codex:pro100) echo "ChatGPT Pro (100 $)" ;;
    codex:pro200) echo "ChatGPT Pro (200 $)" ;;
    codex:business) t "ChatGPT Business"; echo ;;
    codex:enterprise) t "ChatGPT Enterprise"; echo ;;
    *) t "not set"; echo ;;
  esac
}

# loomy_plan <claude|codex>: configured plan (api by default).
loomy_plan() { loomy_config_get "plan_$1" "api"; }

# loomy_plan_monthly <claude|codex>: monthly price used (override, otherwise the plan's default price).
loomy_plan_monthly() {
  local p
  p="$(loomy_config_get "plan_$1_price" "")"
  [[ -n "$p" ]] && { echo "$p"; return 0; }
  ai_plan_price "$(loomy_plan "$1")"
}

# loomy_project_register <root>: remembers a Loomy project on this machine, for loomy report --all (one path per line).
loomy_project_register() {
  local f; f="$(loomy_xdg_path config "loomy/projects")"
  [[ -n "${1:-}" && -d "$1/.loomy" ]] || return 0
  loomy_mkdir_private "$(dirname "$f")" 2>/dev/null || return 0
  grep -qxF "$1" "$f" 2>/dev/null || printf '%s\n' "$1" >>"$f" 2>/dev/null || true
}
