#!/usr/bin/env bash
# Retention hint: in a Git project whose .loomy/logs is not ignored no project identity can be pinned, so a delegation's
# private result is not kept. The bridge says so once (stderr, EN/FR) with the remedy, and loomy doctor names the
# condition; an ignored runtime folder or a folder without .loomy stays silent. Stub claude, no provider, no quota.
# shellcheck disable=SC2016,SC1112
set -uo pipefail
umask 077
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d /tmp/loomy-content-retain-hint.XXXXXX)"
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
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); printf 'ok %s\n' "$1"; }
ko() { FAIL=$((FAIL+1)); printf 'not ok %s\n' "$1"; }
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1 (expected [$2]; got [$3])"; fi; }
count_of() { local n; n="$(grep -c -- "$2" "$1" || true)"; printf '%s' "$n"; }
project() { # <name> bare|open|ignored : a Git project; "bare" has no .loomy
  P="$WORK/$1"; mkdir -p "$P"; git -C "$P" init -q .
  [[ "$2" != ignored ]] || printf '.loomy/\n' >"$P/.gitignore"
  [[ "$2" == bare ]] || { mkdir -p "$P/.loomy/logs"; chmod 0755 "$P/.loomy"; chmod 0700 "$P/.loomy/logs"
    printf '%s\n' '---' 'ai_mode: SOLO' 'ai_lead: codex' 'budget: equilibre' '---' >"$P/.loomy/brief.md"; }
}
run() { # <lang> : the bridge in $P; results in $WORK/out and $WORK/err
  export LOOMY_LANG="$1" LOOMY_UI_LANG="$1"
  ( cd "$P" && bash "$REPO/scripts/loomy-delegate-claude.sh" reviewer --model haiku --effort low \
      "Reply with the single word OK. CANARY-RETAIN-4412" >"$WORK/out" 2>"$WORK/err" )
  RC=$?
}
stored() { cat "$P"/.loomy/memory/private-results-v1/[!.]*.json 2>/dev/null | perl -MJSON::PP -MEncode=encode -ne 'print encode("UTF-8",decode_json($_)->{result}//"")'; }
printf 'STATUS: done\nSUMMARY: kept answer\nFINDINGS:\n- none\nNEXT: rien' >"$WORK/answer.txt"
export STUB_RESULT_FILE="$WORK/answer.txt"
notice_en='private result not kept: .loomy/logs is not ignored by Git · run loomy doctor --fix'
notice_fr='résultat privé non conservé : .loomy/logs n’est pas ignoré par Git · lance loomy doctor --fix'
for lang in en fr; do
  notice="$notice_en"; [[ "$lang" == en ]] || notice="$notice_fr"
  # Not ignored: the notice, once, no content; retention unchanged (the result stays empty, as before).
  project "open-$lang" open; test_content_grant "$REPO" "$P" >/dev/null
  run "$lang"
  expect "open/$lang: exit status" 0 "$RC"
  expect "open/$lang: notice exactly once" 1 "$(count_of "$WORK/err" "$notice")"
  if grep -q 'CANARY-RETAIN-4412\|kept answer' "$WORK/err"; then ko "open/$lang: notice exposes no content"; else ok "open/$lang: notice exposes no content"; fi
  expect "open/$lang: stored result unchanged (empty)" '' "$(stored)"
  expect "open/$lang: answer still delivered" 1 "$(count_of "$WORK/out" 'kept answer')"
  # The doctor names the condition and its remedy.
  ( cd "$P" && bash "$REPO/scripts/loomy-doctor.sh" --root "$P" >"$WORK/doc" 2>&1 ) || true
  dtext="Private results not kept: .loomy/logs is not ignored by Git"
  [[ "$lang" == en ]] || dtext='Résultats privés non conservés : .loomy/logs n’est pas ignoré par Git'
  expect "open/$lang: doctor names it" 1 "$(count_of "$WORK/doc" "$dtext")"
  # Ignored runtime folder: no notice, the result is kept.
  project "ignored-$lang" ignored; test_content_grant "$REPO" "$P" >/dev/null
  run "$lang"
  expect "ignored/$lang: no notice" 0 "$(count_of "$WORK/err" "$notice")"
  case "$(stored)" in *'kept answer'*) ok "ignored/$lang: result kept";; *) ko "ignored/$lang: result kept";; esac
  ( cd "$P" && bash "$REPO/scripts/loomy-doctor.sh" --root "$P" >"$WORK/doc" 2>&1 ) || true
  expect "ignored/$lang: doctor silent" 0 "$(count_of "$WORK/doc" "$dtext")"
  # No .loomy: nothing at all.
  project "bare-$lang" bare
  run "$lang"
  expect "bare/$lang: no notice" 0 "$(count_of "$WORK/err" "$notice")"
  expect "bare/$lang: no .loomy created" 0 "$([[ -e "$P/.loomy" ]] && echo 1 || echo 0)"
done
# --fix writes the managed ignore block: the remedy the notice names works.
project fix open; test_content_grant "$REPO" "$P" >/dev/null
export LOOMY_LANG=en LOOMY_UI_LANG=en
( cd "$P" && bash "$REPO/scripts/loomy-doctor.sh" --fix --root "$P" >"$WORK/doc" 2>&1 ) || true
if grep -q '\.loomy/logs' "$P/.gitignore" 2>/dev/null; then ok "fix: managed ignore block written"; else ko "fix: managed ignore block written"; fi
( cd "$P" && bash "$REPO/scripts/loomy-doctor.sh" --root "$P" >"$WORK/doc" 2>&1 ) || true
expect "fix: doctor no longer names it" 0 "$(count_of "$WORK/doc" 'Private results not kept')"
printf '# Retain hint cases: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
