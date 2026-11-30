#!/usr/bin/env bash
# shellcheck disable=SC2034  # library: AI_* and R_* are read by the scripts that source it
# Model catalog and role routing for Loomy.
# To be sourced, not executed. Bash 3.2 compatible.
#
# Catalog checked on 2026-09-23 (see docs/MODEL_CATALOG.md for the analysis and sources).
# When models change, update the AI_CHAIN_* values below and the minimum CLI versions;
# every script, generated agent and routing table follows automatically.
# Each value can be overridden per machine or per call through the environment.

# Numbers in C format (decimal point) whatever the system language: awk and printf read and write
# costs with a point. The rest of the locale (UTF-8, messages) is kept.
# Translated strings (t): the language layer is loaded if the script hasn't done it already.
# shellcheck source=xdg.sh
declare -F loomy_xdg_path >/dev/null 2>&1 || source "$(dirname "${BASH_SOURCE[0]}")/xdg.sh"
if ! declare -F t >/dev/null 2>&1; then
  # shellcheck source=i18n.sh
  source "$(dirname "${BASH_SOURCE[0]}")/i18n.sh"
fi

if [[ -n "${LC_ALL:-}" ]]; then export LC_CTYPE="$LC_ALL"; unset LC_ALL; fi
export LC_NUMERIC=C
# Text: without a UTF-8 locale, bash would split accented characters in two. We pick one if needed.
_ui_probe="é"
if [[ ${#_ui_probe} != 1 ]]; then
  # List read first: with pipefail, "locale -a | grep -q" would fail (grep closes the pipe as soon as it matches).
  _locs="$(locale -a 2>/dev/null || true)"
  for _l in C.UTF-8 en_US.UTF-8 fr_FR.UTF-8; do
    if grep -qixE "${_l/UTF-8/utf-?8}" <<<"$_locs"; then export LC_CTYPE="$_l"; break; fi
  done
fi
unset _ui_probe _l _locs

AI_CATALOG_DATE="2026-11-18"
AI_CATALOG_SOURCE="built-in"
AI_PRICES_EXTRA=""   # downloaded catalog prices: "model=input output cache;…"
AI_PRICES_LONG_EXTRA=""  # downloaded long-prompt prices: "model=threshold input output cache;…"
AI_ROUTE_EXTRA=""    # downloaded catalog routing: "family:role=TIER effort;…"

# Only validated current models are routed; availability failures cross providers or pause.
AI_CHAIN_CLAUDE_TOP="claude-opus-5-5"
AI_CHAIN_CLAUDE_MID="claude-sonnet-5-5"
AI_CHAIN_CLAUDE_FAST="claude-haiku-5-5"
AI_CHAIN_CODEX_TOP="gpt-6.2-sol"
AI_CHAIN_CODEX_MID="gpt-6.2-sol"
AI_CHAIN_CODEX_FAST="gpt-6-luna"
# Premium models validated for explicit use only (--model, AI_MODEL_*, model.<family>.<tier> pin): never in an automatic chain.
AI_ONDEMAND_CODEX="gpt-6.2-astra"
# Announced models are probed daily for availability; catalog validation is required before routing.
# "family:tier:model" entries; the catalog can replace them.
AI_UPCOMING=""

# Uppercase the ASCII routing keys without starting printf/tr subprocesses while this library is sourced.
_ai_ascii_upper() {
  local text="$1" char
  _AI_ASCII_UPPER=""
  while [[ -n "$text" ]]; do
    char="${text:0:1}"
    text="${text:1}"
    case "$char" in
      a) char=A ;; b) char=B ;; c) char=C ;; d) char=D ;; e) char=E ;; f) char=F ;; g) char=G ;; h) char=H ;; i) char=I ;; j) char=J ;; k) char=K ;; l) char=L ;; m) char=M ;;
      n) char=N ;; o) char=O ;; p) char=P ;; q) char=Q ;; r) char=R ;; s) char=S ;; t) char=T ;; u) char=U ;; v) char=V ;; w) char=W ;; x) char=X ;; y) char=Y ;; z) char=Z ;;
    esac
    _AI_ASCII_UPPER="${_AI_ASCII_UPPER}${char}"
  done
}

# Downloaded catalog (loomy update --catalog): used when newer than the one shipped with Loomy.
# Read line by line, never executed. Recognised lines (see catalog/models.conf and docs/MODEL_CATALOG.md):
#   model.<claude|codex>.<top|mid|fast>=<model>[, <fallback>…]
#   price.<model>=<input> <output> <cache-read>
#   price_long.<model>=<prompt tokens> <input> <output> <cache-read>   (prices of a request whose prompt is longer)
#   route.<claude|codex>.<role>=<TOP|MID|FAST> <effort>
ai_catalog_file() { loomy_xdg_path config "loomy/catalog.conf"; }
_ai_catalog_load() {
  local f="$1" line k v d up_new="" od_new=""
  [[ -f "$f" ]] || return 0
  d="$(sed -n 's/^date=\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\)$/\1/p' "$f" | head -1)"
  [[ -n "$d" && "$d" > "$AI_CATALOG_DATE" ]] || return 0
  AI_CATALOG_DATE="$d"; AI_CATALOG_SOURCE="downloaded"
  while IFS= read -r line; do
    if [[ "$line" =~ ^model\.(claude|codex)\.(top|mid|fast)=([A-Za-z0-9][A-Za-z0-9._,\ -]*)$ ]]; then
      _ai_ascii_upper "${BASH_REMATCH[1]}_${BASH_REMATCH[2]}"; k="$_AI_ASCII_UPPER"
      v="$(printf '%s' "${BASH_REMATCH[3]}" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
      # Every model id starts with a letter or digit (never an option for the CLIs).
      [[ " $v" == *" -"* ]] && continue
      [[ -n "$v" ]] && eval "AI_CHAIN_${k}=\"\$v\""
    elif [[ "$line" =~ ^ondemand\.codex=([A-Za-z0-9][A-Za-z0-9._\ -]*)$ ]]; then
      v="$(printf '%s' "${BASH_REMATCH[1]}" | tr -s ' ' | sed 's/^ //; s/ $//')"
      # Same guard as model lines: never an option-like token.
      [[ " $v" == *" -"* ]] && continue
      od_new="$v"
    elif [[ "$line" =~ ^upcoming\.(claude|codex)\.(top|mid|fast)=([A-Za-z0-9][A-Za-z0-9._-]*)$ ]]; then
      up_new="${up_new:+$up_new }${BASH_REMATCH[1]}:${BASH_REMATCH[2]}:${BASH_REMATCH[3]}"
    elif [[ "$line" =~ ^price\.([A-Za-z0-9][A-Za-z0-9._-]*)=([0-9.]+\ [0-9.]+\ [0-9.]+)$ ]]; then
      AI_PRICES_EXTRA="${AI_PRICES_EXTRA}${BASH_REMATCH[1]}=${BASH_REMATCH[2]};"
    elif [[ "$line" =~ ^price_long\.([A-Za-z0-9][A-Za-z0-9._-]*)=([0-9]+\ [0-9.]+\ [0-9.]+\ [0-9.]+)$ ]]; then
      AI_PRICES_LONG_EXTRA="${AI_PRICES_LONG_EXTRA}${BASH_REMATCH[1]}=${BASH_REMATCH[2]};"
    elif [[ "$line" =~ ^route\.(claude|codex)\.([a-z]+)=(TOP|MID|FAST)\ (low|medium|high|xhigh|max)$ ]]; then
      AI_ROUTE_EXTRA="${AI_ROUTE_EXTRA}${BASH_REMATCH[1]}:${BASH_REMATCH[2]}=${BASH_REMATCH[3]} ${BASH_REMATCH[4]};"
    fi
  done <"$f"
  # A newer catalog lists the announced models itself (none when it has no upcoming line).
  AI_UPCOMING="$up_new"
  # The newer catalog is authoritative for on-demand models too (no line, or an invalid one: none).
  AI_ONDEMAND_CODEX="$od_new"
}
_ai_catalog_load "$(ai_catalog_file)"
# Validate against the catalog before local overrides are loaded.
ai_chain_valid() {
  local family="$1" tier="$2" value="$3" k chain m
  local -a ids
  _ai_ascii_upper "${family}_${tier}"; k="$_AI_ASCII_UPPER"
  eval "chain=\"\$AI_VALIDATED_${k}\""
  # Split without pathname expansion (a bare * must never expand to file names) and compare as literal text.
  IFS=', ' read -r -a ids <<<"$value"
  for m in ${ids[@]+"${ids[@]}"}; do
    [[ "$m" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { t "Model %s is not validated for %s.%s." "$m" "$family" "$tier" >&2; echo >&2; return 2; }
    if [[ "$family" == codex && " $AI_ONDEMAND_CODEX " == *" $m "* ]]; then
      t "%s is on-demand only, never in a chain: use --model or model.codex.top." "$m" >&2; echo >&2; return 2
    fi
    [[ " $chain " == *" $m "* ]] || { t "Model %s is not validated for %s.%s." "$m" "$family" "$tier" >&2; echo >&2; return 2; }
  done
}

# Chain set on this machine (loomy models, or loomy config set chain.<family>.<tier> "new, fallback, fallback"):
# reorders only validated catalog entries for that tier. Up to three model ids.
_ai_local_chains() {
  local f line k v chain m current; f="$(loomy_xdg_path config "loomy/config")"
  [[ -f "$f" ]] || return 0
  while IFS= read -r line; do
    if [[ "$line" =~ ^chain\.(claude|codex)\.(top|mid|fast)=([A-Za-z0-9][A-Za-z0-9._,\ -]*)$ ]]; then
      _ai_ascii_upper "${BASH_REMATCH[1]}_${BASH_REMATCH[2]}"; k="$_AI_ASCII_UPPER"
      v="$(printf '%s' "${BASH_REMATCH[3]}" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//' | cut -d' ' -f1-3)"
      [[ " $v" == *" -"* || -z "$v" ]] && continue
      eval "current=\"\$AI_CHAIN_${k}\""
      chain=""
      for m in $v; do
        case " $current " in *" $m "*) chain="${chain:+$chain }$m" ;; esac
      done
      [[ -z "$chain" ]] || eval "AI_CHAIN_${k}=\"\$chain\""
    fi
  done <"$f"
}
for _key in CLAUDE_TOP CLAUDE_MID CLAUDE_FAST CODEX_TOP CODEX_MID CODEX_FAST; do
  eval "AI_VALIDATED_${_key}=\"\$AI_CHAIN_${_key}\""
done
unset _key
# On-demand premium models are valid for explicit selection only; the chains above are untouched.
[[ -z "$AI_ONDEMAND_CODEX" ]] || AI_VALIDATED_CODEX_TOP="${AI_VALIDATED_CODEX_TOP:+$AI_VALIDATED_CODEX_TOP }$AI_ONDEMAND_CODEX"
_ai_local_chains
# Announced models are probed for availability; routing promotion requires catalog validation.

# A refusal of a model is temporary; quota and transport failures never poison this cache.
ai_models_state_file() { loomy_xdg_path config "loomy/models.state"; }
# Error classification accepts a bounded stdin window; raw text never enters matcher argv.
ai_model_error_class_stdin() {
  perl -e '
    my $text="";
    while (1) { my $n=sysread(STDIN,my $chunk,65536); die "error input unavailable\n" unless defined $n; last unless $n;
      $text.=substr($chunk,0,65536-length($text)) if length($text)<65536;
    }
    if ($text =~ /workspace_member_credits_depleted|credits?[_ -]*(?:depleted|exhausted)|insufficient[_ -]*(?:credits|quota)|quota.*(?:exceeded|exhausted|reached)|usage[_ -]*limit|rate[_ -]*limit|plan.*(?:exhausted|limit)|hit your (?:session )?limit|5[- ]hour limit reached|weekly limit reached|credit balance is too low|out of.*credits|too many requests/i) { print "saturated\n" }
    elsif ($text =~ /unknown model|model_not_found|model.*(?:not found|does not exist)|model.*may not exist|model.*not have access|not have access.*model|no access.*model|model.*no access|does not support this model|invalid model|not_found_error/i) { print "model\n" }
    else { print "other\n" }
  '
}
ai_model_error_class() { printf '%s' "$1" | ai_model_error_class_stdin; }

ai_model_mark() {
  local f tmp value="$2"; f="$(ai_models_state_file)"
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  [[ "$value" != "ko" ]] || value="ko:$(date +%s)"
  tmp="$(mktemp "$f.XXXXXX")" || return 0
  { awk -F= -v m="$1" '$1 != m' "$f" 2>/dev/null || true; echo "$1=$value"; } >"$tmp"
  mv "$tmp" "$f"
}
ai_models_expire() {
  local f now tmp expired
  f="$(ai_models_state_file)"; [[ -f "$f" ]] || return 0
  now="$(date +%s)"
  expired="$(awk -F'[=:]' -v now="$now" '$2 == "ko" && (NF < 3 || now - $3 >= 3600) {print $1}' "$f")"
  [[ -n "$expired" ]] || return 0
  printf '%s\n' "$expired" >>"$f.reprobe"
  tmp="$(mktemp "$f.XXXXXX")" || return 0
  awk -F'[=:]' -v now="$now" '!($2 == "ko" && (NF < 3 || now - $3 >= 3600))' "$f" >"$tmp"
  mv "$tmp" "$f"
}
ai_model_usable() {
  local m="$1" fam="$2" state cache="${CODEX_HOME:-$HOME/.codex}/models_cache.json"
  state="$(ai_models_state_file)"
  if [[ -f "$state" ]]; then
    awk -F'[=:]' -v m="$m" -v now="$(date +%s)" '$1 == m && $2 == "ko" && NF == 3 && now - $3 < 3600 {hit=1} END {exit !hit}' "$state" 2>/dev/null && return 1
  fi
  if [[ "$fam" == "codex" && -f "$cache" ]] && ! grep -qF "\"$m\"" "$cache"; then
    t "%s missing from Codex's local catalog" "$m" >&2; echo >&2
  fi
  return 0
}
# ai_model_pick <family> <tier>: the validated chain head, even when a probe is needed.
# Refused models cross providers in the bridges; selecting a weaker sibling is never automatic.
ai_model_pick() {
  local chain k
  _ai_ascii_upper "${1}_${2}"; k="$_AI_ASCII_UPPER"
  eval "chain=\"\${AI_CHAIN_${k}:-}\""
  echo "${chain%% *}"
}
# Compatibility for callers asking for a fallback: provider-level handover replaces model retries.
ai_model_next() { return 0; }

# Model of each tier: AI_MODEL_* environment variable, otherwise the pinned model (loomy config set
# model.<family>.<tier> <model>), otherwise the first available model of the chain.
_ai_pin() {
  local f; f="$(loomy_xdg_path config "loomy/config")"
  [[ -f "$f" ]] || return 0
  sed -n "s/^model\\.$1\\.$2=\\([A-Za-z0-9][A-Za-z0-9._-]*\\)$/\\1/p" "$f" 2>/dev/null | head -1 || true
}
for _f in claude codex; do
  for _t in top mid fast; do
    _ai_ascii_upper "${_f}_${_t}"; _k="$_AI_ASCII_UPPER"
    eval "_cur=\"\${AI_MODEL_${_k}:-}\""
    [[ -z "$_cur" ]] && _cur="$(_ai_pin "$_f" "$_t")"
    [[ -z "$_cur" ]] && _cur="$(ai_model_pick "$_f" "$_t")"
    eval "AI_MODEL_${_k}=\"\$_cur\""
  done
done
unset _f _t _k _cur

AI_MIN_CLAUDE_VERSION="2.1.293"  # first Claude Code version knowing claude-haiku-5-5 (list price, 1M context)
AI_MIN_CLAUDE_FOR="claude-haiku-5-5"  # the model that sets this minimum (named by loomy doctor)
AI_MIN_CODEX_VERSION="0.155.0"   # Codex CLI version checked with the gpt-6-* models

# Public prices in $ per million tokens: "input output cache-read" (checked on 2026-10-08).
# Used to estimate the cost when the tool doesn't report it (Codex).
ai_price() {
  # Downloaded catalog prices first (model prefix, as below).
  local e
  local IFS=';'
  for e in $AI_PRICES_EXTRA; do
    [[ -n "$e" && "$1" == "${e%%=*}"* ]] && { echo "${e#*=}"; return 0; }
  done
  case "$1" in
    claude-opus-5-5*) echo "4 20 0.20" ;;
    claude-sonnet-5-5*) echo "2 10 0.10" ;;
    claude-sonnet-5*) echo "2 10 0.20" ;;
    claude-haiku-4-5*) echo "1 5 0.10" ;;
    claude-haiku-5-5*) echo "0.10 0.50 0.01" ;;   # prompts up to 100K tokens (ai_price_long beyond)
    gpt-6-astra*) echo "10 50 1.00" ;;
    gpt-6.2-sol*) echo "2 10 0.10" ;;   # published rate (2026-11-18); long context and Fast tier not expressible here
    gpt-6.2-astra*) echo "8 40 0.40" ;;   # published rate, on-demand model (2026-11-18)
    gpt-6.1-sol*) echo "2 10 0.10" ;;
    gpt-6-sol*) echo "2 10 0.20" ;;
    gpt-6-luna*) echo "0.10 0.50 0.01" ;;
    *) echo "" ;;
  esac
}

# ai_price_long <model>: "<prompt tokens> input output cache-read" when the model has a dearer rate for a request
# whose prompt (input + cache writes + cache reads) is longer than that; empty otherwise. The whole request pays it.
ai_price_long() {
  local e
  local IFS=';'
  for e in $AI_PRICES_LONG_EXTRA; do
    [[ -n "$e" && "$1" == "${e%%=*}"* ]] && { echo "${e#*=}"; return 0; }
  done
  case "$1" in
    claude-haiku-5-5*) echo "100000 0.50 2.50 0.05" ;;
    *) echo "" ;;
  esac
}
# ai_price_long_list: "model=prompt-tokens …" for every model with a long-prompt rate (read by the usage counter).
ai_price_long_list() {
  local e out=""
  local IFS=';'
  for e in $AI_PRICES_LONG_EXTRA claude-haiku-5-5=100000; do
    [[ -n "$e" ]] && out="$out ${e%%=*}=$(echo "${e#*=}" | cut -d' ' -f1)"
  done
  echo "${out# }"
}

AI_ROLES="lead architect debugger security reviewer developer executor explorer documenter"
AI_EFFORTS="low medium high xhigh max ultra"

ai_role_label() {
  case "$1" in
    lead) t "Lead agent"; echo ;; architect) t "Architect"; echo ;; debugger) t "Debugger"; echo ;;
    security) t "Security"; echo ;; reviewer) t "Reviewer"; echo ;; developer) t "Developer"; echo ;;
    executor) t "Executor"; echo ;; explorer) t "Explorer"; echo ;; documenter) t "Documenter"; echo ;;
    *) echo "$1" ;;
  esac
}

ai_role_scope() {
  case "$1" in
    lead) t "plan, breakdown, delegation, decisions, integration, final check"; echo ;;
    architect) t "architecture, specs, ADRs, trade-offs"; echo ;;
    debugger) t "hard bugs, long terminal tasks, migrations"; echo ;;
    security) t "targeted security review (auth, payments, data, secrets)"; echo ;;
    reviewer) t "diff review: regressions, edge cases, missing tests"; echo ;;
    developer) t "everyday features and fixes within a given scope"; echo ;;
    executor) t "precise, bounded tickets, tests, bulk changes"; echo ;;
    explorer) t "code search, mapping, summaries, logs"; echo ;;
    documenter) t "README, docs, changelogs"; echo ;;
  esac
}

# Roles that modify files when delegated (the others are read-only).
ai_role_writes() {
  case "$1" in executor|developer|documenter) return 0 ;; *) return 1 ;; esac
}

# ---------------------------------------------------------------- outils

# Resolves symlinks so that the helper programs next to the real binary stay reachable (bash 3.2, no readlink -f).
_ai_realpath() {
  local p="$1" link
  while [[ -L "$p" ]]; do
    link="$(readlink "$p")"
    case "$link" in /*) p="$link" ;; *) p="$(dirname "$p")/$link" ;; esac
  done
  echo "$p"
}

# Launch API is lazy-loaded: model catalog reads remain free of provider launches.
_loomy_launch_load() {
  declare -F loomy_cli_run >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/launch.sh"
}
# Compatibility with projects installed before the single launch point.
loomy_guard_real_cli() { _loomy_launch_load; _loomy_cli_test_guard "$@"; }

# Codex CLI: the PATH first (links resolved), then the binaries shipped with the desktop apps.
ai_codex_bin() {
  # LOOMY_CODEX_BIN: explicit Codex CLI path (unusual install); if it isn't executable, Codex is considered missing.
  if [[ -n "${LOOMY_CODEX_BIN:-}" ]]; then
    if [[ -x "$LOOMY_CODEX_BIN" ]]; then echo "$LOOMY_CODEX_BIN"; return 0; fi
    return 1
  fi
  local c
  c="$(command -v codex 2>/dev/null || true)"
  if [[ -n "$c" ]] && _ai_wrapper_ok "$c"; then _ai_realpath "$c"; return 0; fi
  _ai_bundled_codex
}

# _ai_wrapper_ok <path>: false for a small "exec <target>" script whose target is gone (for instance after a desktop app
# update moved its bundled CLI); true for anything else.
_ai_wrapper_ok() {
  local f="$1" target
  [[ -f "$f" && ! -L "$f" ]] || return 0
  (( $(wc -c <"$f") < 2048 )) || return 0
  [[ "$(head -c 2 "$f")" == "#!" ]] || return 0
  target="$(sed -n 's/^exec "\([^"]*\)".*/\1/p' "$f" | head -1)"
  [[ -z "$target" || -x "$target" ]]
}

# _ai_bundled_codex: the Codex CLI shipped with the Codex or ChatGPT desktop app. Current layout: codex-cli/ with a
# codex-package.json naming its entry point; older layout: Resources/codex.
_ai_bundled_codex() {
  local app res entry
  # LOOMY_CODEX_APPS: the app bundles to look into (tests, unusual installs).
  for app in ${LOOMY_CODEX_APPS:-/Applications/Codex.app /Applications/ChatGPT.app "$HOME/Applications/Codex.app" "$HOME/Applications/ChatGPT.app"}; do
    res="$app/Contents/Resources"
    if [[ -f "$res/codex-cli/codex-package.json" ]]; then
      entry="$(sed -n 's/.*"entrypoint"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$res/codex-cli/codex-package.json" | head -1)"
      if [[ -x "$res/codex-cli/${entry:-bin/codex}" ]]; then echo "$res/codex-cli/${entry:-bin/codex}"; return 0; fi
    fi
    if [[ -x "$res/codex" ]]; then echo "$res/codex"; return 0; fi
  done
  return 1
}

ai_has_claude() { command -v claude >/dev/null 2>&1; }
ai_has_codex() { ai_codex_bin >/dev/null 2>&1; }

ai_claude_version() { _loomy_launch_load; loomy_cli_meta claude --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true; }
ai_codex_version() { _loomy_launch_load; loomy_cli_meta codex --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true; }

# ai_version_ge <a> <b>: true when version a >= b (numeric x.y.z).
ai_version_ge() {
  local a="$1" b="$2" i x y
  local IFS=.
  # shellcheck disable=SC2206
  local va=($a) vb=($b)
  for i in 0 1 2; do
    x="${va[$i]:-0}"; y="${vb[$i]:-0}"
    if (( 10#$x > 10#$y )); then return 0; fi
    if (( 10#$x < 10#$y )); then return 1; fi
  done
  return 0
}

# Explicit model ids are required: aliases on old CLIs can select an unvalidated model.

# ---------------------------------------------------------------- routage

# ai_effort_shift <effort> <delta> <cap>
ai_effort_shift() {
  local effort="$1" delta="$2" cap="$3" idx=0 capidx=5 i=0 e
  for e in $AI_EFFORTS; do
    [[ "$e" == "$effort" ]] && idx=$i
    [[ "$e" == "$cap" ]] && capidx=$i
    i=$(( i + 1 ))
  done
  idx=$(( idx + delta ))
  (( idx < 0 )) && idx=0
  (( idx > capidx )) && idx=$capidx
  i=0
  for e in $AI_EFFORTS; do
    if (( i == idx )); then echo "$e"; return 0; fi
    i=$(( i + 1 ))
  done
}

# Tool family running a role in a given environment.
#   claude | codex                   : single tool, everything runs on it
#   hybrid-claude | hybrid-codex     : both tools, the main tool is named after "hybrid-"
ai_family_for_role() {
  local role="$1" env="$2" lead other
  case "$env" in
    claude|codex) echo "$env"; return 0 ;;
  esac
  lead="${env#hybrid-}"
  other="claude"; [[ "$lead" == "claude" ]] && other="codex"
  case "$role" in
    lead|explorer|developer|documenter) echo "$lead" ;;       # on the main tool: no bridge cost
    architect|security|debugger) echo "claude" ;;             # Opus 5.5 leads on reasoning, terminal and office work
    executor) echo "codex" ;;                                 # GPT-6-Luna max: best quality/price on bounded code tasks
    reviewer) echo "$other" ;;                                # cross-family review, for independence
  esac
}

# Matrice de base (profil "equilibre") : "<NIVEAU> <effort>".
_ai_base() {
  # Downloaded catalog routing first (rebalancing without a new Loomy version).
  local e
  local IFS=';'
  for e in $AI_ROUTE_EXTRA; do [[ "${e%%=*}" == "$1:$2" ]] && { echo "${e#*=}"; return 0; }; done
  case "$1:$2" in
    claude:lead|claude:architect|claude:debugger|claude:security) echo "TOP high" ;;
    claude:reviewer) echo "MID high" ;;
    claude:developer) echo "MID medium" ;;
    # Haiku 5.5 (2026-10-07): AA index 38 at high, like Luna at max, and 33% on Terminal-Bench (Luna 13%), for about
    # $0.08 per task; bounded tickets leave Sonnet. On Haiku 4.5 the executor stays on Sonnet (see ai_route).
    claude:executor) echo "FAST high" ;;
    claude:explorer) echo "FAST medium" ;;
    claude:documenter) echo "MID low" ;;
    codex:lead|codex:architect|codex:security) echo "TOP high" ;;
    codex:debugger) echo "MID xhigh" ;;
    codex:reviewer|codex:developer) echo "MID high" ;;
    codex:executor) echo "FAST max" ;;
    codex:explorer) echo "FAST low" ;;
    codex:documenter) echo "MID low" ;;
  esac
}

# ai_route <role> <family> <profile>
# Sets R_FAMILY R_TIER R_MODEL R_EFFORT for a role on a given tool family.
ai_route() {
  local role="$1" family="$2" profile="${3:-equilibre}" base tier effort cap
  base="$(_ai_base "$family" "$role")"
  tier="${base%% *}"; effort="${base##* }"
  case "$profile" in
    econome)
      case "$role" in
        # Claude lead: Sonnet 5.5 medium (same result as Opus 5.5 medium for half the cost in the 2026-09-29 test,
        # docs/MODEL_CATALOG.md); the hard roles stay on Opus.
        lead) if [[ "$family" == "claude" ]]; then tier="MID"; effort="medium"; else effort="$(ai_effort_shift "$effort" -1 max)"; fi ;;
        architect|security|debugger) effort="$(ai_effort_shift "$effort" -1 max)" ;;
        reviewer|developer) [[ "$effort" == "high" || "$effort" == "xhigh" ]] && effort="$(ai_effort_shift "$effort" -1 max)" ;;
      esac ;;
    qualite)
      case "$role" in
        lead|architect|security) effort="$(ai_effort_shift "$effort" 1 max)" ;;
        debugger)
          if [[ "$family" == "codex" ]]; then tier="TOP"; effort="xhigh"
          else effort="$(ai_effort_shift "$effort" 1 max)"; fi ;;
        reviewer) tier="TOP"; effort="high" ;;
        developer)
          if [[ "$family" == "claude" ]]; then tier="TOP"; effort="medium"
          else effort="$(ai_effort_shift "$effort" 1 max)"; fi ;;
        executor) tier="MID"; effort="high" ;;
        explorer) effort="high" ;;
      esac ;;
  esac
  cap="max"
  effort="$(ai_effort_shift "$effort" 0 "$cap")"
  # Effort set for this project (loomy effort): takes priority over the profile.
  R_EFFORT_SET=0
  local o
  for o in ${AI_OVERRIDES:-}; do
    if [[ "${o%%=*}" == "$role" ]]; then effort="${o#*=}"; R_EFFORT_SET=1; fi
  done
  case "$family:$tier" in
    claude:TOP) R_MODEL="$AI_MODEL_CLAUDE_TOP" ;;
    claude:MID) R_MODEL="$AI_MODEL_CLAUDE_MID" ;;
    claude:FAST) R_MODEL="$AI_MODEL_CLAUDE_FAST" ;;
    codex:TOP) R_MODEL="$AI_MODEL_CODEX_TOP" ;;
    codex:MID) R_MODEL="$AI_MODEL_CODEX_MID" ;;
    codex:FAST) R_MODEL="$AI_MODEL_CODEX_FAST" ;;
  esac
  R_FAMILY="$family"; R_TIER="$tier"; R_EFFORT="$effort"
}

# ai_resolve <role> <env> <profile>: routes a role in an environment. Also sets R_VIA.
ai_resolve() {
  local role="$1" env="$2" profile="$3" family lead
  [[ -z "${AI_SESSION_ONLY:-}" ]] || env="$AI_SESSION_ONLY"
  family="$(ai_family_for_role "$role" "$env")"
  ai_route "$role" "$family" "$profile"
  lead="${env#hybrid-}"
  if [[ "$role" == "lead" ]]; then
    R_VIA="$(t "main session")"
  elif [[ "$family" == "claude" && "$lead" == "claude" ]]; then
    R_VIA="$(t "subagent %s" ".claude/agents/$role.md")"
  elif [[ "$family" == "claude" ]]; then
    R_VIA="loomy-delegate-claude.sh $role"
  else
    R_VIA="loomy-delegate-codex.sh $role"
  fi
}

# Session routing is inherited by descendants, with a process birth identity against PID reuse.
ai_process_stamp() { LC_ALL=C ps -p "$1" -o lstart= 2>/dev/null | tr -cd 'A-Za-z0-9'; }
ai_session_only_read() {
  local root="$1" mode="${2:-}" line tool="" pid="" stamp="" current="" file="${LOOMY_SESSION_ONLY:-}" legacy="$1/.loomy/session-only"
  AI_SESSION_ONLY=""
  # Old releases left one project-global marker; ignore live owners, clean only dead ones.
  if [[ -f "$legacy" && ! -L "$legacy" && "$mode" != readonly ]]; then
    pid="$(sed -n 's/^owner_pid=//p' "$legacy")"
    if [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )) && ! kill -0 "$pid" 2>/dev/null; then rm -f "$legacy"; fi
  fi
  case "$file" in "$root/.loomy/session-only-"*) ;; *) return 0 ;; esac
  [[ -f "$file" && ! -L "$file" ]] || return 0
  while IFS= read -r line; do
    case "$line" in tool=*) tool="${line#*=}" ;; owner_pid=*) pid="${line#*=}" ;; owner_start=*) stamp="${line#*=}" ;; esac
  done <"$file"
  case "$tool" in codex|claude) ;; *) return 0 ;; esac
  [[ "$pid" =~ ^[0-9]+$ && "$stamp" =~ ^[A-Za-z0-9]+$ && "$file" == "$root/.loomy/session-only-$pid-$stamp" ]] || return 0
  if (( pid > 1 )) && kill -0 "$pid" 2>/dev/null; then
    current="$(ai_process_stamp "$pid")" || return 0
    [[ -n "$current" ]] || return 0
    if [[ "$current" != "$stamp" ]]; then
      [[ "$mode" == readonly ]] || rm -f "$file" 2>/dev/null || true
      return 0
    fi
    # An inherited token alone must not let an unrelated terminal adopt another session.
    local ancestor="$$" depth=0
    while [[ "$ancestor" =~ ^[0-9]+$ ]] && (( ancestor > 1 && depth < 128 )); do
      if [[ "$ancestor" == "$pid" ]]; then AI_SESSION_ONLY="$tool"; break; fi
      ancestor="$(ps -p "$ancestor" -o ppid= 2>/dev/null | tr -d ' ')" || return 0
      depth=$((depth+1))
    done
  elif [[ "$mode" != readonly ]]; then
    rm -f "$file" 2>/dev/null || true
  fi
}

ai_session_only_label() {
  [[ -z "${AI_SESSION_ONLY:-}" ]] || t "lead %s · only" "$AI_SESSION_ONLY"
  return 0
}

# Launch command of the main session (lead agent).
# ai_advisor_for <main Claude model> <profile>: advisor model alias for a Claude Code session ("" = none).
# Claude Code's advisor tool: a stronger model the session consults at key moments (before a plan, when an error
# repeats, before declaring a task done); it reads the whole session. Setting: loomy config set advisor
# auto|off|opus|sonnet|fable. auto: Thrifty → Opus advises the Sonnet lead; Max quality → a second Opus; Balanced → none.
# Only pairings Claude Code accepts are returned (an Opus session never gets a Sonnet advisor; Haiku never advises).
ai_advisor_for() {
  local main="$1" profile="$2" a
  [[ "$main" == claude-* ]] || return 0
  [[ "${CLAUDE_CODE_DISABLE_ADVISOR_TOOL:-}" == "1" ]] && return 0
  a="$(sed -n 's/^advisor=//p' "$(loomy_xdg_path config "loomy/config")" 2>/dev/null | tail -1)"
  case "${a:-auto}" in
    off|no|none) return 0 ;;
    opus|sonnet|fable) ;;
    *) case "$profile" in econome) a="opus" ;; qualite) a="opus" ;; *) return 0 ;; esac ;;
  esac
  case "$main:$a" in
    *opus*:sonnet|*fable*:opus|*fable*:sonnet) return 0 ;;
  esac
  echo "$a"
}

ai_lead_command() {
  local env="$1" profile="$2" adv
  ai_resolve lead "$env" "$profile"
  if [[ "$R_FAMILY" == "claude" ]]; then
    adv="$(ai_advisor_for "$R_MODEL" "$profile")"
    echo "claude --model $R_MODEL --effort $R_EFFORT${adv:+ --advisor $adv}"
  else
    echo "codex -m $R_MODEL -c model_reasoning_effort=$R_EFFORT"
  fi
}

# ---------------------------------------------------------------- environment detection

_ai_brief_get() {
  local brief="$1" key="$2"
  [[ -f "$brief" ]] || return 0
  # Control characters removed: a brief can come from a cloned repository, its values must not drive the terminal.
  sed -n '/^---$/,/^---$/p' "$brief" | sed -n "s/^$key:[[:space:]]*//p" | head -1 | sed 's/^"//; s/"$//' | LC_ALL=C tr -d '\000-\010\013-\037\177' | LC_ALL=C sed $'s/\xc2[\x80-\x9f]//g'
}

# ---------------------------------------------------------------- delegation format
# "structured": tasks and results exchanged as fixed fields, no prose (fewer tokens, results the lead agent and the
# bridges can check); "free": each agent answers in its own words. Chosen in the questionnaire (brief:
# delegation_format), overridden by loomy config set delegation_format, or LOOMY_DELEGATION_FORMAT for one call.
# Projects set up before this option keep "free".
ai_delegation_format() {
  local v="${LOOMY_DELEGATION_FORMAT:-}" cfg; cfg="$(loomy_xdg_path config "loomy/config")"
  [[ -z "$v" && -f "$cfg" ]] && v="$(sed -n 's/^delegation_format=//p' "$cfg" 2>/dev/null | tail -1)"
  [[ "$v" == "auto" ]] && v=""
  [[ -z "$v" ]] && v="$(_ai_brief_get "${1:-.}/.loomy/brief.md" delegation_format)"
  case "$v" in structured) echo structured ;; *) echo free ;; esac
}

# Shared review evidence rule for native roles, bridges and lead instructions.
ai_review_tried_rule() {
  t "Reviewer and security roles: when FINDINGS is empty or none, include TRIED immediately after FINDINGS, with 1 to 8 bullet lines, each \"what was attacked → result\" (cases, files, commands, edge inputs); no file dumps. TRIED is optional for other roles; omit it when findings exist. A review with empty or none FINDINGS and no TRIED is incomplete: treat it as STATUS: partial. Pass this rule to native reviewer and security subagents."; echo
}

ai_result_tried_field() {
  printf 'TRIED:\n- %s\n' "$(t "what was attacked → result (only with empty or none FINDINGS; at most 8 bullets; no file dumps; required for reviewer/security, optional for other roles)")"
}

# ai_result_contract: the answer format asked from a delegated role (field names stay in English: the bridges read them).
ai_result_contract() {
  t "Answer with exactly these fields, nothing before or after, one short line per item:"; echo
  printf '%s\n' "STATUS: done | partial | blocked"
  printf 'SUMMARY: %s\n' "$(t "one or two sentences")"
  printf 'FINDINGS:\n- [high|medium|low] path:line — %s\n' "$(t "fact, with its evidence")"
  ai_result_tried_field
  printf 'FILES:\n- path — %s\n' "$(t "what changed (or: none)")"
  printf 'CHECKS:\n- `command` — passed | failed | not run\n'
  printf 'RISKS:\n- %s\n' "$(t "open risk (or: none)")"
  printf 'NEXT: %s\n' "$(t "what the lead agent should do with this result")"
}

# ai_result_outcome <text>: done | partial | blocked when the answer follows the contract, empty otherwise.
ai_result_outcome() {
  printf '%s' "$1" | grep -q 'SUMMARY:' || return 0
  printf '%s' "$1" | grep -oE 'STATUS:[[:space:]]*(done|partial|blocked)' | head -1 | sed 's/.*[[:space:]:]//'
}

# Stream the answer once; metadata keeps at most 4096 normalized bytes per line.
# Full answer bytes are independent of this bounded structural classifier.
ai_result_json_stdin() {
  perl -e '
    my $role=shift; my ($field,$outcome,$summary,$line,$overflow,$scan)=("","",0,"",0,"");
    my (%seen,%content);
    sub finish_line {
      my $s=$line; $line="";
      $summary=1 if $s =~ /SUMMARY:/;
      $outcome=$1 if !length($outcome) && $s =~ /STATUS:[ \t]*(done|partial|blocked)/;
      $s =~ s/^[ \t]*\*\*([A-Z]+)(?::\*\*|\*\*:)/$1:/i;
      if ($s =~ /^[ \t]*(STATUS|SUMMARY|FINDINGS|TRIED|FILES|CHECKS|RISKS|NEXT):[ \t]*(.*)$/i) {
        $field=uc $1; $s=$2; $seen{$field}=1;
      }
      if (length($field)) {
        # Decoded like the former -CS reader: \x{e9} then matches an uppercase accent, and \s the Unicode spaces.
        utf8::decode($s);
        $s =~ s/^[ \t]*[-*](?:[ \t]+|$)//;
        $s =~ s/^[ \t]*(?:(?:none|no[ \t]+findings?|aucun(?:e|[ \t]+d\x{e9}faut)?|rien|n\/a)[.!]?|-)?[ \t]*$//i;
        $s =~ s/\s+//g;
        $content{$field}=1 if length($s) || $overflow;
      }
      $overflow=0; $scan="";
    }
    sub append_part {
      my $part=shift; $part =~ s/[ \t\r]+/ /g;
      # Outcome markers can occur beyond a long prose line; the small rolling
      # scanner preserves the existing matcher without retaining that line.
      my $markers=$scan.$part;
      $summary=1 if $markers =~ /SUMMARY:/;
      $outcome=$1 if !length($outcome) && $markers =~ /STATUS:[ \t]*(done|partial|blocked)/;
      $scan=substr($markers,-64);
      $part =~ s/^ // if $line =~ / $/;
      my $left=4096-length($line);
      $overflow=1 if length($part)>$left && substr($part,$left) =~ /\S/;
      $line.=substr($part,0,$left) if $left>0;
    }
    while (1) {
      my $n=sysread(STDIN,my $chunk,65536); die "result input unavailable\n" unless defined $n; last unless $n;
      while (length($chunk)) {
        my $end=index($chunk,"\n");
        if ($end<0) { append_part($chunk); last }
        append_part(substr($chunk,0,$end)); finish_line(); $chunk=substr($chunk,$end+1);
      }
    }
    finish_line() if length($line) || $overflow;
    $outcome="" unless $summary;
    print qq{,"format":"structured","outcome":"}.(length($outcome) ? $outcome : "unformatted").qq{"};
    if (length($outcome) && $role =~ /\A(?:reviewer|security)\z/ && $seen{FINDINGS} && !$content{FINDINGS} && !$content{TRIED}) {
      print q{,"review":"incomplete"};
    }
  ' "$1"
}

# Keep the native-hook API; bridges pass answer content directly on stdin.
ai_result_json() {
  local out outcome
  out="$(printf '%s' "$2" | ai_result_json_stdin "$1")" || out=""
  # Optional metadata never aborts a strict caller or leaks a partial object: fall back to the shell-side outcome.
  case "$out" in ,\"format\":*\"outcome\":\"*\") ;; *) outcome="$(ai_result_outcome "$2")"; out=",\"format\":\"structured\",\"outcome\":\"${outcome:-unformatted}\"" ;; esac
  printf '%s' "$out"
}

# ai_env_for <mode> <lead>: works out the environment from the mode, the requested main tool and the installed tools.
# Sets AI_ENV and AI_ENV_NOTE (explanation of the fallback, possibly empty).
ai_env_for() {
  local mode="${1:-SOLO}" lead="$2" has_c=0 has_x=0 other lead_ok other_ok
  ai_has_claude && has_c=1
  ai_has_codex && has_x=1
  if [[ -z "$lead" ]]; then
    if (( has_c )); then lead="claude"; elif (( has_x )); then lead="codex"; else lead="claude"; fi
  fi
  other="codex"; [[ "$lead" == "codex" ]] && other="claude"
  if [[ "$lead" == "claude" ]]; then lead_ok=$has_c; other_ok=$has_x; else lead_ok=$has_x; other_ok=$has_c; fi
  AI_ENV_NOTE=""
  case "$mode" in
    HYBRID|ORCHESTRATED|PARALLEL)
      if (( lead_ok && other_ok )); then AI_ENV="hybrid-$lead"
      elif (( lead_ok )); then AI_ENV="$lead"; AI_ENV_NOTE="$(t "%s mode requested but %s is missing: falling back to full %s" "$mode" "$other" "$lead")"
      elif (( other_ok )); then AI_ENV="$other"; AI_ENV_NOTE="$(t "%s lead missing: falling back to full %s" "$lead" "$other")"
      else AI_ENV="$lead"; AI_ENV_NOTE="$(t "no AI CLI detected: theoretical matrix")"; fi ;;
    *)
      if (( lead_ok )); then AI_ENV="$lead"
      elif (( other_ok )); then AI_ENV="$other"; AI_ENV_NOTE="$(t "%s lead missing: falling back to full %s" "$lead" "$other")"
      else AI_ENV="$lead"; AI_ENV_NOTE="$(t "no AI CLI detected: theoretical matrix")"; fi ;;
  esac
}

# ai_detect_env <racine-du-projet>
# Reads mode, main tool and budget from .loomy/brief.md and sets AI_ENV, AI_ENV_NOTE, AI_PROFILE, AI_MODE, AI_LEAD.
# Honours the AI_ROUTE_ENV / AI_ROUTE_PROFILE overrides. AI_LEAD_MASTER is the brief's lead (AI_LEAD is the acting one
# during a relay).
ai_detect_env() {
  # Resolve session availability after argument parsing; help does not call a provider.
  if [[ "${2:-}" != readonly && "${BASH_SOURCE[1]:-}" == */loomy-start.sh && "${PRINT_ONLY:-0}" == 0 && -z "${AI_SESSION_REPROBED:-}" ]]; then
    AI_SESSION_REPROBED=1
    ai_models_reprobe >/dev/null 2>&1 &
  fi
  local root="$1" brief
  brief="$root/.loomy/brief.md"
  AI_MODE="$(_ai_brief_get "$brief" ai_mode)"; AI_MODE="${AI_MODE:-SOLO}"
  AI_LEAD="$(_ai_brief_get "$brief" ai_lead)"
  AI_LEAD_MASTER="$AI_LEAD"
  # Temporary lead relay (quota): the acting tool leads, so the roles route around it. The brief is unchanged.
  if ! declare -F lf_active >/dev/null 2>&1; then source "$(dirname "${BASH_SOURCE[0]}")/failover.sh" 2>/dev/null || true; fi
  if declare -F lf_active >/dev/null 2>&1 && lf_active "$root"; then AI_LEAD_MASTER="$(lf_get "$root" master)"; AI_LEAD="$(lf_get "$root" acting)"; fi
  AI_PROFILE="${AI_ROUTE_PROFILE:-$(_ai_brief_get "$brief" budget)}"
  AI_PROFILE="${AI_PROFILE:-equilibre}"
  ai_env_for "$AI_MODE" "$AI_LEAD"
  if [[ -n "${AI_ROUTE_ENV:-}" ]]; then AI_ENV="$AI_ROUTE_ENV"; AI_ENV_NOTE=""; fi
  ai_session_only_read "$root" "${2:-}"
  if [[ -n "$AI_SESSION_ONLY" ]]; then AI_ENV="$AI_SESSION_ONLY"; AI_LEAD="$AI_SESSION_ONLY"; AI_ENV_NOTE=""; fi
  # Efforts set for this project (.loomy/efforts, one "role=effort" line): see loomy effort.
  AI_OVERRIDES="$(grep -E '^[a-z]+=(low|medium|high|xhigh|max)$' "$root/.loomy/efforts" 2>/dev/null | tr '\n' ' ' || true)"
}

ai_env_label() {
  case "$1" in
    claude) t "Full Claude Code"; echo ;; codex) t "Full Codex"; echo ;;
    hybrid-claude) t "Hybrid, Claude Code lead"; echo ;; hybrid-codex) t "Hybrid, Codex lead"; echo ;;
    *) echo "$1" ;;
  esac
}

ai_profile_label() {
  case "$1" in econome) t "Thrifty"; echo ;; equilibre) t "Balanced"; echo ;; qualite) t "Max quality"; echo ;; *) echo "$1" ;; esac
}

# ai_start_prompt <mode> <lead>: bootstrap startup prompt for the lead agent (questionnaire and loomy start).
ai_start_prompt() {
  local MODE="${1:-SOLO}" LEAD="${2:-claude}"
  local p
  p="$(t "Set up this project by strictly following START.md. The starting brief is in .loomy/brief.md: use it as answers already given, confirm it and only ask the missing questions. You are the lead agent: delegate each role according to .loomy/scripts/loomy-route.sh. Stay in analysis/plan mode until I approve.")"
  case "$MODE" in
    ORCHESTRATED)
      if [[ "$LEAD" == "codex" ]]; then p="$p $(t "Codex leads; delegate architecture, security and hard debugging to Claude via loomy-delegate-claude.sh, only when it adds real value.")"
      else p="$p $(t "Claude Code leads; delegate bounded execution and cross review to Codex via loomy-delegate-codex.sh.")"; fi ;;
    HYBRID) p="$p $(t "Set up the HYBRID Codex + Claude Code mode without multiplying agents.")" ;;
    PARALLEL) p="$p $(t "Plan the PARALLEL mode with separate worktrees and a clear split of responsibilities.")" ;;
  esac
  printf '%s' "$p"
}

# Git chokepoint. EVERY git spawn of Loomy goes through one of these two helpers (guarded by tests/git-chokepoint.sh):
# a repository's own config and hooks are untrusted input, and Loomy runs git on its own (statusline, hooks, delegation bridges).
#   loomy_git       read-only probes and bookkeeping: core.fsmonitor=false, core.hooksPath=/dev/null, no lazy fetch of promisor
#                   objects (GIT_NO_LAZY_FETCH=1, honoured by git >= 2.44), no optional index lock (--no-optional-locks, git >= 2.15,
#                   a no-op outside `status`), no signature verification (log.showSignature=false) and no pager. Inherited
#                   repository-location, config and exec variables (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_OBJECT_DIRECTORY,
#                   GIT_ALTERNATE_OBJECT_DIRECTORIES, GIT_CONFIG_PARAMETERS, GIT_CONFIG_COUNT, GIT_EXEC_PATH, GIT_EXTERNAL_DIFF,
#                   GIT_SSH_COMMAND, GIT_PAGER, GIT_COMMON_DIR, GIT_NAMESPACE, GIT_ASKPASS) are removed for the call, so a probe always describes the folder it was given.
#   loomy_git_user  commands that create commits, branches, checkouts or worktrees on the user's behalf: the user's own hooks
#                   keep running (post-checkout, commit hooks...), only fsmonitor is hardened. Lazy fetch stays on: a partial
#                   (blobless) clone needs it to check out files.
# Both are plain `command git` (loomy_git adds one `env` only when a variable above is actually set): stdout/stderr/exit status
# unchanged. Perl code that spawns git (runtime-paths.pl, watch-health.pl, tracked-fix.pl, the inventory block of
# loomy-privacy.sh) hardens its own spawn the same way and is allow-listed in the guard test. New code must use these helpers,
# never a raw `git`. Residual: a clean/process filter or log.showSignature program set in the project's own .git/config would
# still run on a stat-dirty file; that config cannot arrive with a plain clone (git never fetches .git/config).
loomy_git() {
  if [[ -n "${GIT_DIR+x}${GIT_WORK_TREE+x}${GIT_INDEX_FILE+x}${GIT_OBJECT_DIRECTORY+x}${GIT_ALTERNATE_OBJECT_DIRECTORIES+x}${GIT_CONFIG_PARAMETERS+x}${GIT_CONFIG_COUNT+x}${GIT_EXEC_PATH+x}${GIT_EXTERNAL_DIFF+x}${GIT_SSH_COMMAND+x}${GIT_PAGER+x}${GIT_COMMON_DIR+x}${GIT_NAMESPACE+x}${GIT_ASKPASS+x}" ]]; then
    env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_EXEC_PATH -u GIT_EXTERNAL_DIFF -u GIT_SSH_COMMAND -u GIT_PAGER -u GIT_COMMON_DIR -u GIT_NAMESPACE -u GIT_ASKPASS \
      GIT_NO_LAZY_FETCH=1 git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c log.showSignature=false --no-optional-locks --no-pager "$@"
  else
    GIT_NO_LAZY_FETCH=1 command git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c log.showSignature=false --no-optional-locks --no-pager "$@"
  fi
}
loomy_git_user() { command git -c core.fsmonitor=false "$@"; }

# ai_project_root: root of the nearest Loomy project (folder containing .loomy, walking up from the current folder),
# otherwise the Git root, otherwise the current folder. A Loomy project can thus live in a subfolder of a repository.
ai_project_root() {
  local d
  # Run by a project relay (.loomy/scripts/*.sh): the relay gives the project.
  if [[ -n "${LOOMY_PROJECT_ROOT:-}" && -d "$LOOMY_PROJECT_ROOT/.loomy" ]]; then echo "$LOOMY_PROJECT_ROOT"; return 0; fi
  d="$(pwd -P)"
  while [[ -n "$d" && "$d" != "/" ]]; do
    if [[ -d "$d/.loomy" && ( -f "$d/.loomy/VERSION" || -f "$d/.loomy/brief.md" || -f "$d/.loomy/audit.md" ) ]]; then echo "$d"; return 0; fi
    d="$(dirname "$d")"
  done
  loomy_git rev-parse --show-toplevel 2>/dev/null || pwd
}

# loomy_slug <name>: technical id of the project (lowercase, no accents or spaces). It names the folder
# created by loomy init, the GitHub repository and the private AI files repository: one name everywhere.
loomy_slug() {
  local s=""
  # Accents removed: perl (Unicode::Normalize, shipped with perl), otherwise iconv, otherwise the text as is.
  if command -v perl >/dev/null 2>&1; then
    s="$(printf '%s' "$1" | perl -CS -MUnicode::Normalize -pe '$_ = NFD($_); s/\pM//g' 2>/dev/null || true)"
  fi
  if [[ -z "$s" ]] && command -v iconv >/dev/null 2>&1; then s="$(printf '%s' "$1" | iconv -f UTF-8 -t ASCII//TRANSLIT 2>/dev/null || true)"; fi
  [[ -n "$s" ]] || s="$1"
  s="$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^[-.]+//; s/[-.]+$//')"
  echo "${s:-my-project}"
}

# Bound real probes without depending on GNU timeout (macOS ships Perl).
_ai_probe_run() {
  local tool="$1"
  shift
  _loomy_launch_load
  # The one place that may mark a launch as a bounded model probe (no content, no side effect): a plain function-scoped
  # variable, never the inherited LOOMY_CLI_PROBE, so an environment cannot switch the content admission off.
  local _loomy_cli_probing=1
  LOOMY_CLI_PROBE=1 loomy_cli_run "$tool" probe "" -- "$@"
}

# Parse only provider error payloads. Agent prose and command output are untrusted evidence.
ai_delegate_error() {
  local parsed
  parsed="$(perl -MJSON::PP -MEncode=encode,is_utf8 -e '
    my ($family,$rc)=@ARGV; my ($messages,$plain,$terminal,$failed,$final,$line,$large)=("","","",0,"","",0);
    sub bounded_add { my ($target,$text)=@_; return unless defined($text) && !ref($text);
      $text=encode("UTF-8",$text) if is_utf8($text);
      $$target.=substr($text,0,65536-length($$target)) if length($$target)<65536;
    }
    sub event {
      my ($raw,$oversize)=@_; my $e=$oversize ? undef : eval {decode_json($raw)};
      if (ref($e) ne "HASH") {
        bounded_add(\$plain,$raw) if $rc!=0 && $raw !~ /\A\s*[\{\[]/;
        return;
      }
      if ($family eq "claude") {if ($e->{is_error}) {$failed=1; bounded_add(\$messages,$e->{result})}}
      else {
        my $type=$e->{type}//"";
        if ($type eq "turn.started") {($messages,$plain,$terminal,$final)=("","","","")}
        bounded_add(\$messages,$e->{message}) if $type eq "error";
        if ($type eq "turn.failed" || $type eq "turn.completed") {
          $terminal=$type; $final="";
          bounded_add(\$final,$e->{error}{message}) if $type eq "turn.failed" && ref($e->{error}) eq "HASH";
        }
      }
    }
    while (1) {
      my $n=sysread(STDIN,my $chunk,65536); die "error input unavailable\n" unless defined $n; last unless $n;
      while (length($chunk)) {my $end=index($chunk,"\n"); my $part=$end<0 ? $chunk : substr($chunk,0,$end+1);
        my $left=65536-length($line); $large=1 if length($part)>$left; $line.=substr($part,0,$left) if $left>0;
        last if $end<0; event($line,$large); ($line,$large)=("",0); $chunk=substr($chunk,$end+1);
      }
    }
    event($line,$large) if length($line) || $large;
    $failed=($rc!=0 || ($family eq "codex" ? $terminal eq "turn.failed" : $failed));
    print(($failed ? "1" : "0"),"\n");
    print(length($final) ? $final : length($messages) ? $messages : $plain) if $failed;
  ' "$1" "$3" <"$2")"
  AI_ERROR_FAILED="${parsed%%$'\n'*}"
  AI_ERROR_TEXT="${parsed#*$'\n'}"
  [[ "$parsed" == *$'\n'* ]] || AI_ERROR_TEXT=""
  [[ "$AI_ERROR_FAILED" == 1 ]] || AI_ERROR_TEXT=""
}

# ai_model_probe <claude|codex> <model>: one tiny real call ("OK"), without tools; true when the model answers.
ai_model_probe() {
  local rc=0
  AI_PROBE_STATUS=0
  AI_PROBE_OUTPUT=""
  if [[ "$1" == "claude" ]]; then
    AI_PROBE_OUTPUT="$(cd "${TMPDIR:-/tmp}" && _ai_probe_run claude -p "Reply exactly: OK" --output-format json --max-turns 1 --model "$2" --effort low --tools "" --strict-mcp-config 2>&1 </dev/null)" || rc=$?
    AI_PROBE_STATUS=$rc
    (( rc == 0 )) || return 1
  else
    AI_PROBE_OUTPUT="$(_ai_probe_run codex exec --json -m "$2" -c model_reasoning_effort=low -s read-only --skip-git-repo-check --ephemeral "Reply exactly: OK" </dev/null 2>&1)" || rc=$?
    AI_PROBE_STATUS=$rc
    (( rc == 0 )) || return 1
  fi
  # The launcher retains at most 64 KiB. Incomplete or oversized framing fails
  # closed rather than trusting an incidental OK in progress/error text.
  printf '%s' "$AI_PROBE_OUTPUT" | perl -MJSON::PP -e '
    my $family=shift; my ($answer,$completed,$failed)=(0,0,0);
    while (<STDIN>) {
      my $e=eval {decode_json($_)}; next unless ref($e) eq "HASH";
      if ($family eq "claude") {
        next unless ($e->{type}//"") eq "result";
        $failed=1 if $e->{is_error};
        $answer=1 if !$e->{is_error} && defined($e->{result}) && !ref($e->{result}) && $e->{result}=~/\A\s*OK\s*\z/;
        $completed=1;
      } else {
        my $type=$e->{type}//"";
        $failed=1 if $type eq "turn.failed";
        $completed=1 if $type eq "turn.completed";
        my $item=$e->{item};
        $answer=1 if $type eq "item.completed" && ref($item) eq "HASH"
          && ($item->{type}//"") eq "agent_message" && defined($item->{text}) && !ref($item->{text}) && $item->{text}=~/\A\s*OK\s*\z/;
      }
    }
    exit($answer && $completed && !$failed ? 0 : 1);
  ' "$1"
}
# Re-probe rejected models on session start / doctor, including entries expired at library load.
ai_models_reprobe() {
  local f models m fam pending="" current
  ai_models_expire
  current=" $AI_CHAIN_CLAUDE_TOP $AI_CHAIN_CLAUDE_MID $AI_CHAIN_CLAUDE_FAST $AI_CHAIN_CODEX_TOP $AI_CHAIN_CODEX_MID $AI_CHAIN_CODEX_FAST "
  f="$(ai_models_state_file)"
  models="$( { awk -F'[=:]' '$2 == "ko" {print $1}' "$f" 2>/dev/null; cat "$f.reprobe" 2>/dev/null || true; } | sort -u)"
  for m in $models; do
    case "$current" in *" $m "*) ;; *) continue ;; esac
    case "$m" in claude-*) fam=claude; ai_has_claude || { pending="$pending$m"$'\n'; continue; } ;; gpt-*) fam=codex; ai_has_codex || { pending="$pending$m"$'\n'; continue; } ;; *) continue ;; esac
    if declare -F ai_provider_saturated >/dev/null && ai_provider_saturated "$fam"; then pending="$pending$m"$'\n'; continue; fi
    if ai_model_probe "$fam" "$m"; then ai_model_mark "$m" ok
    else
      case "$(ai_model_error_class "$AI_PROBE_OUTPUT")" in
        model) ai_model_mark "$m" ko ;;
        saturated) declare -F ai_provider_refusal >/dev/null && ai_provider_refusal "$fam" "$AI_PROBE_OUTPUT"; pending="$pending$m"$'\n' ;;
        *) pending="$pending$m"$'\n' ;;
      esac
    fi
  done
  if [[ -f "$f.reprobe" ]]; then printf '%s' "$pending" >"$f.reprobe"; fi
  return 0
}
# ai_upcoming_probe_daily: probes the announced models not available yet, at most once a day, in the background.
# A model that answers is marked ok (models.state); it is not promoted into routing automatically.
ai_upcoming_probe_daily() {
  local f today e fam m
  [[ -n "$AI_UPCOMING" ]] || return 0
  declare -F ai_provider_saturated >/dev/null || source "${BASH_SOURCE[0]%/*}/usage.sh"
  f="$(loomy_xdg_path config "loomy/upcoming.checked")"; today="$(date +%Y-%m-%d)"
  [[ "$(cat "$f" 2>/dev/null)" == "$today" ]] && return 0
  loomy_mkdir_private "$(dirname "$f")" 2>/dev/null && echo "$today" >"$f" 2>/dev/null || return 0
  (
    for e in $AI_UPCOMING; do
      fam="${e%%:*}"; m="${e##*:}"
      ai_provider_saturated "$fam" && continue
      grep -qx "$m=ok" "$(ai_models_state_file)" 2>/dev/null && continue
      if [[ "$fam" == "claude" ]]; then ai_has_claude || continue; else ai_has_codex || continue; fi
      if ai_model_probe "$fam" "$m"; then ai_model_mark "$m" ok; echo "$m" >>"${f%/*}/upcoming.new"; fi
    done
  ) >/dev/null 2>&1 &
  return 0
}

# ---------------------------------------------------------------- delegation options (bridges)

# ai_delegate_opts <claude|codex> [options] "task"
# Parses the options that come before the task text: --model <id>, --effort <level>, --write | --read-only, --why "<reason>".
# Sets O_MODEL O_EFFORT O_SANDBOX (write|read|"") O_WHY and O_SHIFT (arguments consumed; the task is the next one).
# Returns 2 (message on stderr) on an invalid option. Options win over the DELEGATE_* environment variables.
ai_delegate_opts() {
  local tool="$1"; shift
  O_MODEL=""; O_EFFORT=""; O_SANDBOX=""; O_WHY=""; O_SHIFT=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --model|--effort|--why)
        if [[ $# -lt 2 ]]; then t "Error: option %s needs a value." "$1" >&2; echo >&2; return 2; fi
        case "$1" in
          --model)
            if ! [[ "$2" =~ ^[A-Za-z0-9._-]+$ ]]; then t "Error: invalid model '%s' (letters, digits, . _ - only)." "$2" >&2; echo >&2; return 2; fi
            if [[ "$tool" == "claude" ]]; then
              case "$2" in claude-*|opus|sonnet|haiku) ;; *) t "Error: invalid Claude model '%s' (a claude-* id, or opus, sonnet, haiku)." "$2" >&2; echo >&2; return 2 ;; esac
            fi
            O_MODEL="$2" ;;
          --effort)
            case "$2" in low|medium|high|xhigh|max) O_EFFORT="$2" ;;
              *) t "Error: invalid effort '%s' (low, medium, high, xhigh, max)." "$2" >&2; echo >&2; return 2 ;; esac ;;
          --why) O_WHY="$(printf '%s' "$2" | tr '\n\r\t' '   ' | cut -c1-200)" ;;
        esac
        O_SHIFT=$(( O_SHIFT + 2 )); shift 2 ;;
      --write) O_SANDBOX="write"; O_SHIFT=$(( O_SHIFT + 1 )); shift ;;
      --read-only) O_SANDBOX="read"; O_SHIFT=$(( O_SHIFT + 1 )); shift ;;
      --) O_SHIFT=$(( O_SHIFT + 1 )); return 0 ;;
      --*) t "Error: unknown option '%s'." "$1" >&2; echo >&2; return 2 ;;
      *) return 0 ;;
    esac
  done
  return 0
}

# ai_delegate_off_routing <role> <family> <model> <effort> <sandbox> [failover]
# Needs ai_detect_env done. Prints the comma-separated list of what differs from the routing (tool,model,effort,sandbox).
# The tool is not compared during a quota failover (the other tool is the routing's own decision then).
ai_delegate_off_routing() {
  local role="$1" family="$2" model="$3" effort="$4" sandbox="$5" failover="${6:-}" out="" expected
  (
    ai_resolve "$role" "$AI_ENV" "$AI_PROFILE"
    [[ -z "$failover" && "$R_FAMILY" != "$family" ]] && printf 'tool,'
    ai_route "$role" "$family" "$AI_PROFILE"
    [[ "$R_MODEL" != "$model" ]] && printf 'model,'
    [[ "$R_EFFORT" != "$effort" ]] && printf 'effort,'
    expected="read-only"; ai_role_writes "$role" && expected="workspace-write"
    [[ "$expected" != "$sandbox" ]] && printf 'sandbox,'
    true
  ) | { read -r out || true; printf '%s' "${out%,}"; }
}

# ai_delegate_banner_extra <requested 0|1> <why> <off_routing>: the " · requested (why) · off routing: …" tail of the
# bridge's first stderr line (nothing when neither applies).
ai_delegate_banner_extra() {
  if [[ "$1" == "1" ]]; then
    printf ' · '
    if [[ -n "$2" ]]; then t "requested (%s)" "$2"; else t "requested"; fi
  fi
  if [[ -n "$3" ]]; then printf ' · '; t "off routing: %s" "$3"; fi
  return 0
}

# ai_delegate_journal_start <root> <id> <bridge> <role> <family> <model> <effort> <sandbox> <task> <requested 0|1> <off> <why>
# delegation_start event of the bridges: id, pid, bridge, role, family, model, effort, sandbox, then requested / off_routing / why, then task.
ai_delegate_journal_start() { _loomy_launch_load; loomy_cli_bridge_start "$@"; }
