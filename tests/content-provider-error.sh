#!/usr/bin/env bash
# R2 real-check regression: a provider authentication failure (the Claude envelope with is_error true,
# subtype "success", terminal_reason api_error) and a non-ASCII success, through the bridge with a stub
# claude, in English and French, with and without a .loomy folder. No provider, no quota.
# shellcheck disable=SC2016,SC1112
set -uo pipefail
umask 077
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d /tmp/loomy-content-provider-error.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
trap '[[ -n "${KEEP:-}" ]] || rm -rf "$WORK"' EXIT
# shellcheck source=lib/guard.sh
source "$HERE/lib/guard.sh"
# shellcheck source=lib/content-grant.sh
source "$HERE/lib/content-grant.sh"
for v in $(env | sed -nE 's/^((LOOMY|AI|DELEGATE|STUB)_[A-Z0-9_]*|CLAUDE_PROJECT_DIR|CODEX_HOME)=.*/\1/p'); do
  case "$v" in LOOMY_TEST_* ) continue ;; esac
  unset "$v"
done
unset LOOMY_NATIVE_NOW
mkdir -p "$WORK/home" "$WORK/config/loomy" "$WORK/state" "$WORK/cache" "$WORK/runtime" "$WORK/tmp" "$WORK/codex" "$WORK/claude"
chmod 0700 "$WORK/runtime" "$WORK/tmp"
printf 'plan_claude=pro\nplan_codex=business\n' >"$WORK/config/loomy/config"
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state" XDG_CACHE_HOME="$WORK/cache"
export XDG_RUNTIME_DIR="$WORK/runtime" TMPDIR="$WORK/tmp" CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude"
export LOOMY_HOME="$REPO" NO_COLOR=1 LOOMY_CATALOG_CHECK=0 LOOMY_NO_AUTOUPDATE=1 LOOMY_NO_REPAIR=1 LOOMY_START_WATCH=0
export PATH="$REPO/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
ENVELOPE="$HERE/fixtures/claude-auth-failure-envelope.json"
PASS=0; FAIL=0; ROLE=explorer
ok() { PASS=$((PASS+1)); printf 'ok %s\n' "$1"; }
ko() { FAIL=$((FAIL+1)); printf 'not ok %s\n' "$1"; }
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (expected [$2]; got [$3])"; fi; }
count_of() { local n; n="$(grep -c -- "$2" "$1" || true)"; printf '%s' "$n"; }
lacks() { if grep -q -- "$3" "$2"; then ko "$1"; else ok "$1"; fi; }
project() { # <name> bare|loomy
  P="$WORK/$1"; mkdir -p "$P"; [[ "$2" == loomy ]] || git -C "$P" init -q .
  [[ "$2" != loomy ]] || { mkdir -p "$P/.loomy/logs"; chmod 0755 "$P/.loomy"; chmod 0700 "$P/.loomy/logs"
    printf '%s\n' '---' 'ai_mode: SOLO' 'ai_lead: codex' 'budget: equilibre' '---' >"$P/.loomy/brief.md"; }
}
run() { # <lang> -- runs the bridge in $P; results in $WORK/out $WORK/err and $RC
  export LOOMY_LANG="$1" LOOMY_UI_LANG="$1"
  ( cd "$P" && bash "$REPO/scripts/loomy-delegate-claude.sh" "$ROLE" --model haiku --effort low \
      "Reply with the single word OK and nothing else. CANARY-R2-7731" >"$WORK/out" 2>"$WORK/err" )
  RC=$?
}
bad_text() { # no warning and no content failure, in any language
  lacks "$1: no Wide character warning" "$WORK/err" 'Wide character'
  lacks "$1: no content operation failure" "$WORK/err" 'Content operation failed\|Échec de l’opération sur le contenu'
  lacks "$1: no result-not-saved notice" "$WORK/err" 'result not saved\|résultat non enregistré'
}
for mode in bare loomy; do
  for lang in en fr; do
    label="auth failure $lang/$mode"
    project "auth-$lang-$mode" "$mode"
    [[ "$mode" != loomy ]] || test_content_grant "$REPO" "$P" >/dev/null
    STUB_CLAUDE_RAW="$(cat "$ENVELOPE")"; export STUB_CLAUDE_RAW; export STUB_CLAUDE_RAW_EXIT=1
    run "$lang"
    unset STUB_CLAUDE_RAW STUB_CLAUDE_RAW_EXIT
    expect "$label: exit status as on main" 1 "$RC"
    bad_text "$label"
    expect "$label: one provider error line" 1 "$(count_of "$WORK/err" 'Failed to authenticate: OAuth session expired')"
    expect "$label: bounded envelope on stdout, unchanged" "$(cat "$ENVELOPE")" "$(cat "$WORK/out")"
    expect "$label: TMPDIR clean" '' "$(ls -A "$TMPDIR")"
    expect "$label: no scratch left in the project" '' "$(cd "$P" && find . -path ./.git -prune -o -name '*scratch*' -print)"
    if [[ -d "$P/.loomy" ]]; then
      if grep -rqa 'CANARY-R2-7731' "$P/.loomy/logs" 2>/dev/null; then
        # The private result store may hold the task by the user's grant; the journal and checkpoints never do.
        hits="$(grep -rla 'CANARY-R2-7731' "$P/.loomy" | grep -v '/memory/' || true)"
        expect "$label: no canary in journal or checkpoints" '' "$hits"
      else ok "$label: no canary in journal or checkpoints"; fi
    fi
  done
done
for lang in en fr; do
  label="non-ASCII success $lang"
  ROLE=reviewer
  project "ok-$lang" loomy; test_content_grant "$REPO" "$P" >/dev/null
  printf 'STATUS: done\nSUMMARY: Réponse: é, 日本\nFINDINGS:\n- none\nFILES:\n- none\nCHECKS:\n- none\nRISKS:\n- none\nNEXT: rien' >"$WORK/answer.txt"; export STUB_RESULT_FILE="$WORK/answer.txt"
  run "$lang"
  unset STUB_RESULT_FILE
  expect "$label: exit status" 0 "$RC"
  bad_text "$label"
  if grep -q 'Réponse: é, 日本' "$WORK/out"; then ok "$label: stdout keeps the text"; else ko "$label: stdout lost the text"; fi
  stored="$(cat "$P"/.loomy/memory/private-results-v1/[!.]*.json 2>/dev/null | perl -MJSON::PP -MEncode=encode -ne 'print encode("UTF-8",decode_json($_)->{result}//"")')"
  if [[ "$stored" == *'Réponse: é, 日本'* ]]; then ok "$label: stored result keeps the text"; else ko "$label: stored result lost the text"; fi
ROLE=explorer
done
printf '# Provider error cases: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
