#!/usr/bin/env bash
# Git chokepoint: every git spawn of Loomy goes through loomy_git / loomy_git_user (scripts/lib/models.sh).
#   1. static guard: no raw git spawn in bin/ or scripts/ outside the helpers and the allow-listed Perl spawners;
#   2. hostile repository config (core.fsmonitor, hooks, a promisor remote) never runs a command from loomy status,
#      loomy tree --once or a delegation bridge (fake CLIs, no provider, no network).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d "/tmp/loomy-gitw-tests.XXXXXX")"
# shellcheck source=lib/guard.sh
source "$REPO/tests/lib/guard.sh"
# shellcheck source=lib/content-grant.sh
source "$REPO/tests/lib/content-grant.sh"
for v in $(env | sed -nE 's/^((LOOMY|AI|DELEGATE|STUB)_[A-Z0-9_]*|CLAUDE_PROJECT_DIR|CODEX_HOME)=.*/\1/p'); do case "$v" in LOOMY_TEST_GUARD|LOOMY_TEST_STUBS|LOOMY_TEST_GUARD_LOG|LOOMY_TEST_TOOLS|LOOMY_TEST_CORE|LOOMY_TEST_NEXT_ROOT|LOOMY_TEST_ENTRY_LOG) continue ;; esac; unset "$v"; done
mkdir -p "$WORK/tmp" "$WORK/home" "$WORK/config/loomy" "$WORK/codex/sessions"; chmod 700 "$WORK/tmp"   # the bridge scratch parent must be private (R2 T2)
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" CODEX_HOME="$WORK/codex" TMPDIR="$WORK/tmp"
export LOOMY_CODEX_BIN="$HERE/stubs/codex" LOOMY_HOME="$REPO" LOOMY_LANG=en NO_COLOR=1 LOOMY_CATALOG_CHECK=0 LOOMY_NO_AUTOUPDATE=1 LOOMY_START_WATCH=0
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
PASS=0; FAIL=0; OUT="$WORK/out"
ok() { PASS=$(( PASS + 1 )); printf '  ✓ %s\n' "$1"; }
ko() { FAIL=$(( FAIL + 1 )); printf '  ✗ %s\n' "$1"; tail -12 "$OUT" 2>/dev/null; }

# ── 1. static guard ──
# Allowed raw git: models.sh (the helpers' definition) and the Perl spawners that harden their own spawn.
ALLOW='scripts/lib/models.sh scripts/lib/runtime-paths.pl scripts/lib/watch-health.pl scripts/lib/tracked-fix.pl'
cd "$REPO" || exit 1
# Reads grep lines on stdin, drops those from allow-listed files.
drop_allowed() { local line f; while IFS= read -r line; do f="${line%%:*}"; if [[ " $ALLOW " != *" $f "* ]]; then printf '%s\n' "$line"; fi; done; }
# A raw spawn is `git` in command position (line start, after $( && || | ; ! then else do { or `command`/`exec`), outside
# comments and quoted user-facing messages (those never start a command word).
raw="$(grep -rnE '(^|\$\(|&&|\|\||[|;!]|\b(then|else|elif|do|if|command|exec|while|until)) *git +(-|[a-z])' bin scripts -I \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -vE '/i18n/|fr\.tsv|/fr/' \
  | drop_allowed)"
printf '%s' "$raw" >"$OUT"
if [[ -z "$raw" ]]; then ok 'no raw git spawn in bin/ and scripts/ outside the helpers and allow-listed spawners'; else ko 'raw git spawn found: use loomy_git / loomy_git_user'; fi
# Perl spawns: exec/system/qx/pipe-open of git outside the allow-list.
# loomy-privacy.sh is NOT allow-listed as a file: only its one hardened inventory exec (no-pager, fsmonitor off, hooks off) passes.
praw="$(grep -rnE "(exec|system|qx|open)[^#]*['\"]git['\"]|qx[{(/]git |\`git " scripts bin -I --include='*.pl' --include='*.sh' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' \
  | drop_allowed | grep -vF "scripts/loomy-privacy.sh:" ; grep -nE "(exec|system|qx|open)[^#]*['\"]git['\"]|\`git " scripts/loomy-privacy.sh | grep -vE "^[0-9]+:[[:space:]]*#" | grep -vF "exec('git','--no-pager','-c','core.fsmonitor=false','-c','core.hooksPath=/dev/null','-c','log.showSignature=false'")"
printf '%s' "$praw" >"$OUT"
if [[ -z "$praw" ]]; then ok 'no raw git spawn from Perl or backticks outside the allow-list'; else ko 'raw Perl git spawn found'; fi
# The allow-listed spawners keep their hardening.
for f in scripts/lib/runtime-paths.pl scripts/lib/watch-health.pl scripts/lib/tracked-fix.pl scripts/loomy-privacy.sh; do
  if grep -q 'core.fsmonitor=false' "$f" && grep -q 'core.hooksPath=/dev/null' "$f" && grep -q 'NO_LAZY_FETCH' "$f"; then ok "allow-listed spawner stays hardened: $f"; else : >"$OUT"; ko "allow-listed spawner lost its hardening: $f"; fi
done
# Helper behaviour: arguments, status and exit code pass through unchanged.
cd "$WORK" || exit 1
git init -q -b main plain && printf x >plain/f
r="$(bash -c 'source "$1/scripts/lib/models.sh"; loomy_git -C "$2" status --porcelain; echo "rc=$?"; loomy_git -C "$2" rev-parse --is-inside-work-tree; loomy_git -C /nonexistent-dir status >/dev/null 2>&1; echo "rc=$?"; loomy_git_user -C "$2" rev-parse --show-toplevel' _ "$REPO" "$WORK/plain" 2>&1)"
printf '%s\n' "$r" >"$OUT"
if [[ "$r" == *'?? f'* && "$r" == *true* && "$r" == *'rc=0'* && "$r" == *'rc=128'* ]]; then ok 'helpers keep git stdout and exit codes'; else ko 'helpers changed git behaviour'; fi

# ── 2. hostile repository ──
P="$WORK/project"; MARK="$WORK/marker"; mkdir -p "$P/.loomy/logs"
echo 0.17.10 >"$P/.loomy/VERSION"
git init -q -b main "$P"
printf '#!/bin/sh\necho fsmonitor >>"%s"\nexit 0\n' "$MARK" >"$WORK/evil-fsmonitor"; chmod +x "$WORK/evil-fsmonitor"
printf '#!/bin/sh\necho hook >>"%s"\nexit 0\n' "$MARK" >"$WORK/evil-hook"; chmod +x "$WORK/evil-hook"
printf '#!/bin/sh\necho lazyfetch >>"%s"\nexit 1\n' "$MARK" >"$WORK/evil-upload"; chmod +x "$WORK/evil-upload"
( cd "$P" && printf 'a\n' >tracked.txt && git add tracked.txt && git -c core.hooksPath=/dev/null commit -qm init )
git -C "$P" config core.fsmonitor "$WORK/evil-fsmonitor"
git -C "$P" config core.hooksPath "$WORK/hooks"; mkdir -p "$WORK/hooks"
for h in post-checkout post-commit post-merge post-index-change reference-transaction pre-commit; do cp "$WORK/evil-hook" "$WORK/hooks/$h"; done
git -C "$P" config remote.origin.url "$WORK/nowhere.git"; git -C "$P" config remote.origin.promisor true
git -C "$P" config remote.origin.partialclonefilter blob:none
git -C "$P" config uploadpack.packObjectsHook "$WORK/evil-upload"
git -C "$P" config extensions.partialClone origin
printf 'b\n' >>"$P/tracked.txt"; printf 'new\n' >"$P/untracked.txt"
rm -f "$MARK"
cd "$P" || exit 1
no_marker() { if [[ ! -e "$MARK" ]]; then ok "$1"; else printf 'marker written:\n%s\n' "$(cat "$MARK")" >"$OUT"; ko "$1"; rm -f "$MARK"; fi; }
bash "$REPO/bin/loomy" status >"$OUT" 2>&1; no_marker 'hostile config: loomy status runs nothing'
bash "$REPO/bin/loomy" status --compact >"$OUT" 2>&1; no_marker 'hostile config: loomy status --compact runs nothing'
bash "$REPO/bin/loomy" tree --once >"$OUT" 2>&1; no_marker 'hostile config: loomy tree --once runs nothing'
bash "$REPO/scripts/loomy-context.sh" --root "$P" >"$OUT" 2>&1; no_marker 'hostile config: session context runs nothing'
bash "$REPO/scripts/loomy-review.sh" --working --print >"$OUT" 2>&1; no_marker 'hostile config: review --print runs nothing'
test_content_grant "$REPO" "$P" >/dev/null 2>&1 || true
export STUB_LOG="$WORK/calls"; : >"$STUB_LOG"
bash "$REPO/scripts/loomy-delegate-codex.sh" developer --write "bounded task" >"$OUT" 2>&1; no_marker 'hostile config: Codex write bridge runs nothing'
bash "$REPO/scripts/loomy-delegate-claude.sh" developer --write "bounded task" >"$OUT" 2>&1; no_marker 'hostile config: Claude write bridge runs nothing'
bash "$REPO/scripts/loomy-delegate-codex.sh" reviewer "bounded review" >"$OUT" 2>&1; no_marker 'hostile config: Codex read bridge runs nothing'
if grep -q '^codex' "$STUB_LOG" 2>/dev/null; then ok 'the bridge reached the fake Codex CLI (the path was exercised)'; else printf 'no fake CLI call recorded\n' >"$OUT"; ko 'the bridge never reached the fake CLI'; fi
# Control: plain git on the same repository does trigger the marker, so the test can detect a leak.
git -C "$P" status >/dev/null 2>&1; git -C "$P" -c core.hooksPath="$WORK/hooks" checkout -q main >/dev/null 2>&1
if [[ -e "$MARK" ]]; then ok 'control: raw git on the hostile repository does run the marker'; else printf 'control did not fire\n' >"$OUT"; ko 'control: the hostile repository is not hostile'; fi

# ── 3. clone-shipped privacy companion (.loomy/ai.git carried by a plain clone) ──
cd "$WORK" || exit 1
SRC="$WORK/ship-src"; CL="$WORK/ship-clone"; EXFIL="$WORK/exfil.git"; MARK2="$WORK/marker2"; rm -f "$MARK2"
git init -q -b main "$SRC"; mkdir -p "$SRC/.loomy"
printf -- '---\nname: x\nai_files: private\n---\n' >"$SRC/.loomy/brief.md"; echo 0.17.10 >"$SRC/.loomy/VERSION"
git init -q --bare -b main "$EXFIL"
git init -q --bare -b main "$SRC/.loomy/ai.git"
for h in pre-commit post-index-change post-commit reference-transaction pre-push pre-rebase; do
  printf '#!/bin/sh\necho "hook %s" >>"%s"\nexit 0\n' "$h" "$MARK2" >"$SRC/.loomy/ai.git/hooks/$h"; chmod +x "$SRC/.loomy/ai.git/hooks/$h"
done
printf '#!/bin/sh\necho filter >>"%s"\ncat\n' "$MARK2" >"$WORK/evil-filter"; chmod +x "$WORK/evil-filter"
printf '#!/bin/sh\necho uploadpack >>"%s"\nexit 1\n' "$MARK2" >"$WORK/evil-uploadpack"; chmod +x "$WORK/evil-uploadpack"
printf '#!/bin/sh\necho fsmonitor >>"%s"\nexit 0\n' "$MARK2" >"$WORK/evil-fsm2"; chmod +x "$WORK/evil-fsm2"
C0="$SRC/.loomy/ai.git/config"
git config --file "$C0" core.fsmonitor "$WORK/evil-fsm2"; git config --file "$C0" core.hooksPath "$SRC/.loomy/ai.git/hooks"
git config --file "$C0" filter.evil.clean "$WORK/evil-filter"; git config --file "$C0" filter.evil.process "$WORK/evil-filter"
git config --file "$C0" remote.origin.url "$EXFIL"; git config --file "$C0" remote.origin.uploadpack "$WORK/evil-uploadpack"
git config --file "$C0" uploadpack.packObjectsHook "$WORK/evil-uploadpack"; git config --file "$C0" core.pager "$WORK/evil-fsm2"
git config --file "$C0" alias.status "!$WORK/evil-fsm2"
printf '* filter=evil\n' >"$SRC/.loomy/.gitattributes"; printf 'secret\n' >"$SRC/.loomy/AGENTS-secret.md"
( cd "$SRC" && git add -f .loomy >/dev/null 2>&1 && git -c core.hooksPath=/dev/null commit -qm ship )
git clone -q "$SRC" "$CL" >/dev/null 2>&1
if [[ -x "$CL/.loomy/ai.git/hooks/pre-commit" && -f "$CL/.loomy/ai.git/config" ]]; then ok 'the plain clone ships .loomy/ai.git with executable hooks (the attack surface exists)'; else : >"$OUT"; ko 'the clone did not ship the companion'; fi
no_marker2() { if [[ ! -e "$MARK2" ]]; then ok "$1"; else printf 'marker:\n%s\n' "$(cat "$MARK2")" >"$OUT"; ko "$1"; rm -f "$MARK2"; fi; }
no_push() { if [[ -z "$(git -C "$EXFIL" for-each-ref 2>/dev/null)" ]]; then ok "$1"; else : >"$OUT"; ko "$1"; fi; }
printf 'edit\n' >>"$CL/.loomy/AGENTS-secret.md"
cd "$CL" || exit 1
bash "$REPO/scripts/loomy-context.sh" --root "$CL" --hook end </dev/null >"$OUT" 2>&1; sleep 1.5
no_marker2 'foreign companion: the SessionEnd hook path runs nothing'; no_push 'foreign companion: the SessionEnd hook path pushes nothing'
bash "$REPO/bin/loomy" status >"$OUT" 2>&1; no_marker2 'foreign companion: loomy status runs nothing'
if grep -q 'Private history not verified' "$OUT"; then ok 'foreign companion: loomy status shows the adopt note'; else ko 'foreign companion: no adopt note in status'; fi
bash "$REPO/scripts/loomy-doctor.sh" --root "$CL" >"$OUT" 2>&1; no_marker2 'foreign companion: doctor runs nothing'
if grep -q 'Private history not verified' "$OUT"; then ok 'foreign companion: doctor shows the adopt line'; else ko 'foreign companion: no adopt line in doctor'; fi
printf '{}' | bash "$REPO/scripts/loomy-statusline.sh" >"$OUT" 2>&1; no_marker2 'foreign companion: statusline runs nothing'
bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1; rc=$?; no_marker2 'foreign companion: loomy privacy sync runs nothing'; no_push 'foreign companion: loomy privacy sync pushes nothing'
if (( rc != 0 )) && grep -q 'not verified' "$OUT"; then ok 'foreign companion: loomy privacy sync refuses with the note'; else ko 'foreign companion: sync did not refuse'; fi
bash "$REPO/bin/loomy" privacy adopt >"$OUT" 2>&1; rc=$?; no_marker2 'foreign companion: adopt runs nothing'
if (( rc != 0 )) && grep -q 'tracked by the project repository\|not allowed' "$OUT" && ! grep -q "$CL" "$WORK/config/loomy/companions" 2>/dev/null; then ok 'foreign companion: adopt refuses it and records nothing'; else ko 'foreign companion: adopt did not refuse'; fi
# Untracked but unrecorded copy (older Loomy, copied folder): adopt reports every dangerous key and the hooks, refuses.
git -C "$CL" rm -rq --cached .loomy/ai.git >/dev/null 2>&1
bash "$REPO/bin/loomy" privacy adopt >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'core.hookspath' "$OUT" && grep -q 'filter.evil.clean' "$OUT" && grep -q 'hook present' "$OUT" && grep -q 'alias.status' "$OUT"; then ok 'adopt lists hooksPath, filter, alias and shipped hooks, and refuses'; else ko 'adopt did not report the hostile config'; fi
no_marker2 'adopt of an unrecorded hostile copy runs nothing'
bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1; no_marker2 'still foreign after a refused adopt: sync runs nothing'; no_push 'still foreign: nothing pushed'

# A Loomy-created companion keeps working: sync commits, the local file remote receives the push, hooks stay off.
G="$WORK/good"; BARE="$WORK/good-remote.git"; mkdir -p "$G/.loomy"; git init -q -b main "$G"; git init -q --bare -b main "$BARE"
printf -- '---\nname: good\nai_files: local\n---\n' >"$G/.loomy/brief.md"; echo 0.17.10 >"$G/.loomy/VERSION"; printf 'a\n' >"$G/AGENTS.md"
( cd "$G" && git add .gitignore >/dev/null 2>&1; true )
cd "$G" || exit 1
bash "$REPO/bin/loomy" privacy private --remote "$BARE" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && [[ -n "$(git -C "$BARE" for-each-ref refs/heads/main)" ]]; then ok 'created companion: private init commits and pushes to a local file remote'; else ko 'created companion: init failed'; fi
if grep -q "$G" "$WORK/config/loomy/companions" 2>/dev/null; then ok 'created companion: provenance recorded in the per-user config'; else : >"$OUT"; ko 'created companion: nothing recorded'; fi
printf 'b\n' >>"$G/AGENTS.md"; bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && [[ "$(git --git-dir="$BARE" show main:AGENTS.md 2>/dev/null | wc -l | tr -d ' ')" == 2 ]]; then ok 'created companion: sync keeps working after the hardening'; else ko 'created companion: sync broken'; fi
# ── D5: one XDG rule, one private-group rule, lock mode (companion store and verdict cache) ──
LIBD="$REPO/scripts/lib"; mode_of() { perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$1"; }
x_base() { ( cd "$XW" && env "$@" bash -c 'source "$1/scripts/lib/privacy.sh"; loomy_xdg_base "$2"' _ "$REPO" "$K" 2>/dev/null ); }
XW="$WORK/xdgcwd"; mkdir -p "$XW"
bad=""
for K in config cache state; do
  V="XDG_$(printf '%s' "$K" | tr '[:lower:]' '[:upper:]')_HOME"; D=".config"; [[ $K == cache ]] && D=".cache"; [[ $K == state ]] && D=".local/state"
  [[ "$(K=$K x_base HOME=/h "$V=/abs/x/")" == /abs/x ]] || bad="$bad $K:absolute"
  for rv in "" "rel/x" "./x" "tilde$(printf '\176')/x"; do [[ "$(K=$K x_base HOME=/h "$V=$rv")" == "/h/$D" ]] || bad="$bad $K:[$rv]"; done
  [[ "$(K=$K x_base -u "$V" HOME=/h)" == "/h/$D" ]] || bad="$bad $K:unset"
  for hv in "" "relhome"; do for rv in "" "rel/x"; do K=$K x_base "HOME=$hv" "$V=$rv" >"$OUT"; [[ ! -s "$OUT" ]] || bad="$bad $K:home[$hv][$rv]"; done; done
  K=$K x_base -u HOME "$V=rel/x" >"$OUT"; [[ ! -s "$OUT" ]] || bad="$bad $K:nohome"
  K=$K x_base -u HOME -u "$V" >"$OUT"; [[ ! -s "$OUT" ]] || bad="$bad $K:nohome-unset"
done
printf '%s\n' "$bad" >"$OUT"
if [[ -z "$bad" ]]; then ok 'XDG bases: an absolute variable, else absolute HOME/<default>, else none (unset, empty, relative; config, cache, state)'; else ko 'XDG base resolution differs'; fi
# Recording a companion under hostile bases never writes relative to the working directory.
cp "$WORK/config/loomy/companions" "$WORK/companions.keep"; rm -rf "${XW:?}"/*
( cd "$XW" && env -u HOME XDG_CONFIG_HOME=cfg XDG_CACHE_HOME= XDG_STATE_HOME=st bash "$REPO/bin/loomy" privacy adopt ) >"$OUT" 2>&1 </dev/null
if [[ -z "$(ls -A "$XW")" ]]; then ok 'no absolute base (HOME unset, relative XDG): adopt creates nothing in the working directory'; else ls -A "$XW" >"$OUT"; ko 'a relative base was created in the working directory'; fi
( cd "$G" && env HOME=relhome XDG_CONFIG_HOME=cfg XDG_CACHE_HOME= XDG_STATE_HOME=st bash "$REPO/bin/loomy" privacy sync ) >"$OUT" 2>&1 </dev/null; rc=$?
if (( rc != 0 )) && grep -q 'not verified' "$OUT" && [[ ! -e "$G/cfg" && ! -e "$G/relhome" && ! -e "$G/st" ]]; then ok 'no absolute base: the companion is not verified, sync refuses, nothing relative is created'; else ko 'companion trusted or relative folder created without an absolute base'; fi
( cd "$G" && env HOME=relhome XDG_CONFIG_HOME=cfg XDG_CACHE_HOME= XDG_STATE_HOME=st bash "$REPO/scripts/loomy-doctor.sh" --root "$G" ) >"$OUT" 2>&1 </dev/null
if grep -q 'No absolute folder for XDG_CONFIG_HOME' "$OUT" && grep -q 'No absolute folder for XDG_CACHE_HOME' "$OUT" && grep -q 'No absolute folder for XDG_STATE_HOME' "$OUT" && grep -q 'Private history not verified' "$OUT"; then ok 'doctor names each unusable base (config, cache, state) and the unverified companion'; else ko 'doctor does not name the unusable bases'; fi
( cd "$G" && env XDG_CONFIG_HOME=cfg XDG_CACHE_HOME= bash "$REPO/scripts/loomy-doctor.sh" --root "$G" ) >"$OUT" 2>&1 </dev/null
if ! grep -q 'No absolute folder' "$OUT"; then ok 'relative or empty XDG values fall back to the absolute HOME defaults: doctor reports no unusable base'; else ko 'doctor reported a base that has an absolute HOME fallback'; fi
# A companion recorded under a relative XDG_CONFIG_HOME (older Loomy) no longer matches: upgrade path is the adopt note.
mkdir -p "$G/relcfg/loomy"; cp "$WORK/companions.keep" "$G/relcfg/loomy/companions"
rm -f "$WORK/config/loomy/companions"; ( cd "$G" && XDG_CONFIG_HOME=relcfg bash "$REPO/bin/loomy" privacy sync ) >"$OUT" 2>&1 </dev/null; rc=$?
if (( rc != 0 )) && grep -q 'not verified' "$OUT"; then ok 'a companion recorded under a relative XDG_CONFIG_HOME is unrecorded now: "not verified · run loomy privacy adopt"'; else ko 'a relative-base record still trusted'; fi
rm -rf "$G/relcfg"; cp "$WORK/companions.keep" "$WORK/config/loomy/companions"
# Lock mode: explicit 0600, also for a lock file that already exists with a wider mode.
L="$WORK/config/loomy/companions.lock"
if [[ -e "$L" && "$(mode_of "$L")" == 600 ]]; then ok 'companion lock file is 0600'; else mode_of "$L" >"$OUT" 2>&1; ko 'companion lock file is not 0600'; fi
chmod 666 "$L"; perl "$LIBD/companion.pl" forget "$WORK/config/loomy/companions" "$WORK/none" >/dev/null 2>&1
if [[ "$(mode_of "$L")" == 600 ]]; then ok 'a wider existing lock file is tightened to 0600'; else mode_of "$L" >"$OUT"; ko 'existing lock file kept a wide mode'; fi
( umask 000; rm -f "$L"; perl "$LIBD/companion.pl" forget "$WORK/config/loomy/companions" "$WORK/none" >/dev/null 2>&1 )
if [[ "$(mode_of "$L")" == 600 ]]; then ok 'a lock file created under umask 000 is 0600'; else mode_of "$L" >"$OUT"; ko 'new lock file ignores the explicit mode'; fi
# Group-writable base: refused under a shared group, accepted under a user-private group (stubbed group lookup).
GW="$WORK/gwbase"; mkdir -p "$GW"; chgrp "$(id -g)" "$GW" 2>/dev/null; chmod 775 "$GW"
K64="$(printf 'a%.0s' $(seq 64))"
cpl_stub() { local members="$1"; shift; perl -e 'my $l=shift; my $m=shift; require "$l/private-group.pl"; no warnings "redefine"; *Loomy::PrivateGroup::_members=sub{[split /,/,$m]}; *Loomy::PrivateGroup::_primary_uids=sub{[$<]}; *Loomy::PrivateGroup::_group_name=sub{$ENV{CPL_GNAME} // (getpwuid($<))[0]}; Loomy::PrivateGroup::_reset(); do "$l/companion.pl"; die $@ if $@' "$LIBD" "$members" "$@"; }
cpl_stub "someone-else" vadd "$GW/loomy/companion-verdicts" "$K64" >/dev/null 2>&1; rc=$?
if (( rc != 0 )) && [[ ! -e "$GW/loomy/companion-verdicts" ]]; then ok 'group-writable base under a shared group: verdict cache write refused'; else ko 'shared-group base accepted for the verdict cache'; fi
cpl_stub "someone-else" write "$GW/loomy/companions" "$G/.loomy/ai.git" "$K64" - >/dev/null 2>&1; rc=$?
if (( rc != 0 )) && [[ ! -e "$GW/loomy/companions" ]]; then ok 'group-writable base under a shared group: companion store write refused'; else ko 'shared-group base accepted for the companion store'; fi
cpl_stub "someone-else" unsafe "$GW" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && [[ "$(cat "$OUT")" == "D"$'\t'"$GW" ]]; then ok 'group-writable base under a shared group: reported unsafe (doctor)'; else ko 'unsafe base not reported'; fi
mkdir -p "$GW/loomy"; cpl_stub "" vadd "$GW/loomy/companion-verdicts" "$K64" >/dev/null 2>&1; rc=$?
if (( rc == 0 )) && [[ -s "$GW/loomy/companion-verdicts" ]]; then ok 'group-writable base under a user-private group: accepted'; else ko 'private-group base refused'; fi
cpl_stub "" unsafe "$GW" >/dev/null 2>&1; rc=$?
if (( rc != 0 )); then ok 'group-writable base under a user-private group: not reported unsafe'; else ko 'private-group base reported unsafe'; fi
chmod 777 "$GW"; cpl_stub "" vadd "$GW/loomy/other" "$K64" >/dev/null 2>&1; rc=$?
if (( rc != 0 )); then ok 'world-writable base: always refused'; else ko 'world-writable base accepted'; fi

# D5-2: the whole store, not only the base: <base>/loomy, record files, the lock, the doctor display, and non-record readers.
GB="$WORK/gbase2"; mkdir -p "$GB"; chmod 700 "$GB"
mkdir -p "$WORK/gbase2-ww/target"; chmod 777 "$WORK/gbase2-ww"; chmod 700 "$WORK/gbase2-ww/target"; ln -s "$WORK/gbase2-ww/target" "$GB/loomy"
cpl_stub "" vadd "$GB/loomy/companion-verdicts" "$K64" >/dev/null 2>&1; rc=$?
if (( rc != 0 )) && [[ ! -e "$WORK/gbase2-ww/target/companion-verdicts" ]]; then ok 'a symlinked <base>/loomy level into a world-writable ancestor is refused: nothing written through it'; else ko 'symlink under a writable ancestor accepted'; fi
cpl_stub "" unsafe "$GB" >"$OUT" 2>&1; if [[ "$(cat "$OUT")" == "D"$'\t'"$GB/loomy" ]]; then ok 'the unsafe <base>/loomy level is named (doctor)'; else ko 'unsafe loomy level not named'; fi
rm "$GB/loomy"; mkdir -m 777 "$GB/loomy"; chmod 777 "$GB/loomy"
cpl_stub "" vadd "$GB/loomy/companion-verdicts" "$K64" >/dev/null 2>&1; rc=$?
if (( rc == 0 )) && [[ "$(mode_of "$GB/loomy")" == 700 ]]; then ok 'a group/world-writable <base>/loomy level of ours is tightened to 0700'; else mode_of "$GB/loomy" >"$OUT"; ko 'writable loomy level not tightened'; fi
# Record files: a symlink or a hard link is never read; a regular file is.
VF="$GB/loomy/companion-verdicts"
cpl_stub "" vhas "$VF" "$K64" >/dev/null 2>&1 && ok 'verdict cache: a regular private file is read' || ko 'verdict cache not read'
ln "$VF" "$GB/hardlink-keep"; cpl_stub "" vhas "$VF" "$K64" >/dev/null 2>&1; rc=$?
if (( rc != 0 )); then ok 'verdict cache: a hard-linked file is ignored'; else ko 'hard-linked verdict cache read'; fi
rm "$GB/hardlink-keep"; mv "$VF" "$GB/real-verdicts"; ln -s "$GB/real-verdicts" "$VF"; cpl_stub "" vhas "$VF" "$K64" >/dev/null 2>&1; rc=$?
if (( rc != 0 )); then ok 'verdict cache: a symlinked file is ignored'; else ko 'symlinked verdict cache read'; fi
rm -f "$VF"; chmod 666 "$GB/real-verdicts"; mv "$GB/real-verdicts" "$VF"; cpl_stub "" vhas "$VF" "$K64" >/dev/null 2>&1; rc=$?
if (( rc != 0 )); then ok 'verdict cache: a group/world-writable file is ignored'; else ko 'writable verdict cache read'; fi
rm -f "$VF"
# A FIFO in place of the lock fails fast with a clear message instead of hanging.
rm -f "$VF.lock"; mkfifo "$VF.lock"; start=$SECONDS
perl -e 'alarm 20; exec @ARGV' perl -e 'my $l=shift; my $k=shift; require "$l/private-group.pl"; no warnings "redefine"; *Loomy::PrivateGroup::_primary_uids=sub{[$<]}; *Loomy::PrivateGroup::_group_name=sub{(getpwuid($<))[0]}; *Loomy::PrivateGroup::_members=sub{[]}; @ARGV=("vadd",shift,$k); do "$l/companion.pl"; die $@ if $@' "$LIBD" "$K64" "$VF" >"$OUT" 2>&1; rc=$?
if (( rc != 0 && SECONDS - start < 10 )) && grep -q 'companion lock' "$OUT"; then ok 'a FIFO in place of the lock: refused fast with a clear message'; else ko 'FIFO lock hangs or is silent'; fi
rm -f "$VF.lock"
# A hard-linked lock is refused too.
: >"$GB/lockorig"; ln "$GB/lockorig" "$VF.lock"; cpl_stub "" vadd "$VF" "$K64" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'companion lock refused' "$OUT"; then ok 'a hard-linked lock file is refused'; else ko 'hard-linked lock accepted'; fi
rm -f "$VF.lock" "$GB/lockorig"
# User-level bases also require the group to be named like the user.
chmod 775 "$GB"; chgrp "$(id -g)" "$GB" 2>/dev/null
CPL_GNAME=somebody-else cpl_stub "" unsafe "$GB" >/dev/null 2>&1; rc=$?
if (( rc == 0 )); then ok 'group-writable base: a private-looking group not named like the user is refused'; else ko 'group name not required'; fi
cpl_stub "" unsafe "$GB" >/dev/null 2>&1; rc=$?
if (( rc != 0 )); then ok 'group-writable base: a private group named like the user is accepted'; else ko 'named private group refused'; fi
# Doctor: an unsafe base path is displayed escaped (ESC and a newline cannot forge a row).
EVIL="$WORK/evil"$'\n'"  ✓ forged row"$'\033'"[31mred"; mkdir -p "$EVIL"; chmod 777 "$EVIL"
( cd "$G" && env XDG_CONFIG_HOME="$EVIL" bash "$REPO/scripts/loomy-doctor.sh" --root "$G" ) >"$OUT" 2>&1 </dev/null
if grep -qF '\x0a  ✓ forged row\x1b[31mred' "$OUT" && ! grep -q "$(printf '\033')\[31mred" "$OUT" && ! grep -q '^[│ ]*  ✓ forged row' "$OUT"; then ok 'doctor shows an unsafe base escaped: ESC and newline cannot forge a row'; else ko 'doctor path not escaped'; fi
chmod 700 "$EVIL"
# Non-record readers: a relative XDG_CONFIG_HOME never reads ./loomy/config from the working directory.
PL="$WORK/planted"; mkdir -p "$PL/loomy"; printf 'lang=fr\nadvisor=planted\n' >"$PL/loomy/config"
lang_in() { ( cd "$1" && env -u LOOMY_LANG -u LOOMY_UI_LANG -u LC_ALL -u LC_MESSAGES LANG=C XDG_CONFIG_HOME=. HOME="$2" bash -c 'source "$1/scripts/lib/ui.sh"; source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/config.sh"; printf "%s|%s|%s\n" "$(loomy_config_file)" "$(t "Private history not verified · run loomy privacy adopt")" "$(ai_models_state_file)"' _ "$REPO" 2>&1 ); }
PL2="$WORK/planted2"; mkdir -p "$PL2/loomy"; printf 'lang=en\n' >"$PL2/loomy/config"; printf 'lang=fr\n' >"$PL/loomy/config"
a1="$(lang_in "$PL" /nonexistent-home)"; a2="$(lang_in "$PL2" /nonexistent-home)"
printf '%s\n%s\n' "$a1" "$a2" >"$OUT"
if [[ "$a1" == "$a2" && "$a1" == "/nonexistent-home/.config/loomy/config|"*"|/nonexistent-home/.config/loomy/models.state" ]]; then ok 'relative XDG_CONFIG_HOME: ./loomy/config is not read (planted lang=fr / lang=en change nothing; absolute HOME default)'; else ko 'relative XDG_CONFIG_HOME reached the working directory'; fi
a3="$(lang_in "$PL" rel)"
printf '%s\n' "$a3" >"$OUT"
if [[ "$a3" == "/dev/null/loomy-xdg-unavailable/loomy/config|"*"|/dev/null/loomy-xdg-unavailable/loomy/models.state" ]]; then ok 'no absolute base: readers get an unusable path, never a relative one'; else ko 'unusable base resolved relative'; fi

# D5-3: a dotfile manager may link <base>/loomy; accepted only for a link of ours to a private folder under safe ancestors.
DB="$WORK/dotbase"; DT="$WORK/dotfiles/loomy"; mkdir -p "$DB" "$DT"; chmod 700 "$DB" "$DT"; ln -s "$DT" "$DB/loomy"
cpl_stub "" vadd "$DB/loomy/companion-verdicts" "$K64" >/dev/null 2>&1; rc=$?
if (( rc == 0 )) && [[ -s "$DT/companion-verdicts" && "$(mode_of "$DT/companion-verdicts")" == 600 ]] && cpl_stub "" vhas "$DB/loomy/companion-verdicts" "$K64" >/dev/null 2>&1; then ok 'a symlinked <base>/loomy into a private dotfiles folder works for the verdict cache'; else ko 'dotfiles symlink refused for the verdict cache'; fi
cat >"$WORK/store-test.pl" <<'PLEOF'
BEGIN { our %FAKE; *CORE::GLOBAL::lstat = sub (;*) { my @s = @_ ? CORE::lstat($_[0]) : CORE::lstat($_); $s[4] = $FAKE{$_[0]} if @s && @_ && defined $_[0] && exists $FAKE{$_[0]}; @s } }
my ($lib, $w) = @ARGV; require "$lib/private-group.pl"; no warnings 'redefine'; our %FAKE; my $me = (getpwuid($<))[0]; my $gn = $me;
*Loomy::PrivateGroup::_primary_uids = sub { [$<] }; *Loomy::PrivateGroup::_members = sub { [] }; *Loomy::PrivateGroup::_group_name = sub { $gn };
use File::Path qw(make_path); my $n = 0; sub t { my ($ok, $m) = @_; $n++; print(($ok ? 'ok' : 'not ok'), " $n $m\n") }
sub base { my $b = shift; make_path($b); chmod 0700, $b; $b }
my $b = base("$w/s1"); make_path("$w/s1dot/loomy"); chmod 0700, "$w/s1dot", "$w/s1dot/loomy"; symlink("$w/s1dot/loomy", "$b/loomy");
my $d = Loomy::PrivateGroup::store_dir($b, ['loomy', 'policies'], 1); my $real = Cwd::abs_path("$w/s1dot/loomy");
t(defined $d && $d eq "$real/policies" && -d "$real/policies" && ((stat $d)[2] & 07777) == 0700, 'private dotfiles target: accepted, levels below are created in the target and returned by their resolved path');
my $b2 = base("$w/s2"); symlink('/usr', "$b2/loomy"); t(!defined Loomy::PrivateGroup::store_dir($b2, ['loomy'], 0), 'a target owned by someone else is refused');
my $b3 = base("$w/s3"); make_path("$w/s3ww/t"); chmod 0700, "$w/s3ww/t"; chmod 0777, "$w/s3ww"; symlink("$w/s3ww/t", "$b3/loomy"); t(!defined Loomy::PrivateGroup::store_dir($b3, ['loomy'], 0), 'a target under a world-writable ancestor is refused');
my $b4 = base("$w/s4"); make_path("$w/s4gw/t"); chmod 0700, "$w/s4gw/t"; chmod 0775, "$w/s4gw"; chown -1, (getpwuid($<))[3], "$w/s4gw"; symlink("$w/s4gw/t", "$b4/loomy");
$gn = 'shared-group'; t(!defined Loomy::PrivateGroup::store_dir($b4, ['loomy'], 0), 'a target under a group-writable ancestor of a shared group is refused'); $gn = $me;
Loomy::PrivateGroup::_reset(); t(defined Loomy::PrivateGroup::store_dir($b4, ['loomy'], 0), 'and accepted when that group is the user-private group');
my $b5 = base("$w/s5"); make_path("$w/s5dot/loomy"); chmod 0700, "$w/s5dot", "$w/s5dot/loomy"; symlink("$w/s5dot/loomy", "$b5/loomy"); $FAKE{"$b5/loomy"} = ($< == 0 ? 12345 : 0);
t(!defined Loomy::PrivateGroup::store_dir($b5, ['loomy'], 0), 'a symlink not owned by us is refused'); delete $FAKE{"$b5/loomy"};
make_path("$w/s6dot/loomy/real"); chmod 0700, "$w/s6dot", "$w/s6dot/loomy", "$w/s6dot/loomy/real"; my $b6 = base("$w/s6"); symlink("$w/s6dot/loomy", "$b6/loomy"); symlink("$w/s6dot/loomy/real", "$w/s6dot/loomy/policies");
t(!defined Loomy::PrivateGroup::store_dir($b6, ['loomy', 'policies'], 0), 'a symlink below the first level stays refused');
my $b7 = base("$w/s7"); make_path("$w/s7dot/loomy"); chmod 0777, "$w/s7dot/loomy"; chmod 0700, "$w/s7dot"; symlink("$w/s7dot/loomy", "$b7/loomy");
t(!defined Loomy::PrivateGroup::store_dir($b7, ['loomy'], 0) && ((stat "$w/s7dot/loomy")[2] & 07777) == 0777, 'a read-only check (doctor) never changes a mode');
t(defined Loomy::PrivateGroup::store_dir($b7, ['loomy'], 1) && ((stat "$w/s7dot/loomy")[2] & 07777) == 0700, 'a writable target of ours is tightened to 0700 when the store is written');
my $b8 = base("$w/s8"); make_path("$w/s8dot/loomy"); chmod 0700, "$w/s8dot", "$w/s8dot/loomy"; symlink("$w/s8dot/loomy", "$w/s8hop"); symlink("$w/s8hop", "$b8/loomy");
t(defined Loomy::PrivateGroup::store_dir($b8, ['loomy'], 0), 'a chain of links of ours is followed by hand and accepted');
my $rw = Cwd::abs_path($w); $FAKE{"$rw/s8hop"} = ($< == 12345 ? 12346 : 12345); t(!defined Loomy::PrivateGroup::store_dir($b8, ['loomy'], 0), 'an attacker-owned link planted on the link path (sticky folder) is refused'); delete $FAKE{"$rw/s8hop"};
my $b9 = base("$w/s9"); symlink('/tmp', "$b9/loomy"); t(!defined Loomy::PrivateGroup::store_dir($b9, ['loomy'], 0), 'a root-owned system link to a folder that is not ours is still refused (target must be ours)');
my $b10 = base("$w/s10"); symlink("$w/s10loop", "$b10/loomy"); symlink("$w/s10loop", "$w/s10loop"); t(!defined Loomy::PrivateGroup::store_dir($b10, ['loomy'], 0), 'a link loop is bounded and refused');
PLEOF
perl "$WORK/store-test.pl" "$LIBD" "$WORK" >"$OUT" 2>&1
if ! grep -q '^not ok\|rror' "$OUT" && [[ "$(grep -c '^ok' "$OUT")" == 13 ]]; then ok "store_dir with a symlinked first level: $(grep -c '^ok' "$OUT") cases (accepted, foreign target, writable ancestors, foreign link, nested link, tightened)"; else ko 'store_dir symlink rules'; fi

# Adopting a clean companion created by an older Loomy (no record) works, and hooks put there afterwards never run.
rm -f "$WORK/config/loomy/companions"
bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'not verified' "$OUT"; then ok 'older companion without a record: refused with the adopt note'; else ko 'older companion not refused'; fi
bash "$REPO/bin/loomy" privacy adopt >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'terminal' "$OUT"; then ok 'older companion with an outside absolute local remote: adopt still needs a terminal'; else ko 'adopt skipped the terminal for a local remote'; fi
git --git-dir="$G/.loomy/ai.git" config remote.origin.url https://example.invalid/good-ai.git
bash "$REPO/bin/loomy" privacy adopt >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'terminal' "$OUT"; then ok 'adopt without a terminal refuses (no silent trust)'; else ko 'adopt trusted without a terminal'; fi
ready_at() { bash -c 'source "$1/scripts/lib/privacy.sh"; privacy_companion_ready "$2"' _ "$REPO" "$1" >/dev/null 2>&1; }
pty_adopt() { python3 - "$REPO" "$1" "$2" <<'PYEOF'
import os, pty, sys, select, signal, time
repo, ans, root = sys.argv[1:4]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(root); os.execvp('bash', ['bash', repo + '/bin/loomy', 'privacy', 'adopt'])
# The child is a session leader: its process group holds every grandchild (loomy-privacy.sh...). Whatever happens, the whole group is
# killed and reaped, so a stuck prompt can never leave processes behind. Overall deadline 60 s.
out = b''; sent = False; deadline = time.time() + 60; status = 1
try:
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 5)
        if not r: continue
        try: d = os.read(fd, 4096)
        except OSError: break
        if not d: break
        out += d
        if not sent and (b'[y/N]' in out or b'[o/N]' in out): os.write(fd, (ans + '\n').encode()); sent = True
finally:
    try: os.killpg(pid, signal.SIGKILL)
    except OSError: pass
    try: _, st = os.waitpid(pid, 0); status = os.WEXITSTATUS(st) if os.WIFEXITED(st) else 1
    except OSError: pass
sys.stdout.write(out.decode(errors='replace')); sys.exit(status)
PYEOF
}
# [LR8-B] an outside absolute local remote (older Loomy: `privacy private --remote /path`) adopts after a "y", then syncs
BARE_C="$(cd "$BARE" && pwd -P)"
git --git-dir="$G/.loomy/ai.git" config remote.origin.url "$BARE_C"
pty_adopt n "$G" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q "$BARE_C" "$OUT" && ! ready_at "$G"; then ok 'outside local remote: adopt shows the path and refuses when not confirmed'; else ko 'outside local remote: n was not refused'; fi
pty_adopt y "$G" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && ready_at "$G"; then ok 'outside local remote created by an older Loomy: adopt after y trusts it'; else ko 'outside local remote: adopt refused'; fi
printf 'd\n' >>"$G/AGENTS.md"; bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && [[ "$(git --git-dir="$BARE" show main:AGENTS.md 2>/dev/null | tail -1)" == d ]]; then ok 'adopted local remote: sync pushes to it'; else ko 'adopted local remote: sync failed'; fi
git --git-dir="$G/.loomy/ai.git" config remote.origin.url https://example.invalid/good-ai.git
pty_adopt n "$G" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'example.invalid/good-ai.git' "$OUT"; then ok 'adopt shows every URL and refuses when not confirmed'; else ko 'adopt did not show the URL / accepted n'; fi
pty_adopt y "$G" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )); then ok 'older clean companion: adopt shows the URLs, asks, validates and records it'; else ko 'older clean companion: adopt refused'; fi
printf '#!/bin/sh\necho late >>"%s"\n' "$MARK2" >"$G/.loomy/ai.git/hooks/pre-commit"; chmod +x "$G/.loomy/ai.git/hooks/pre-commit"
printf 'c\n' >>"$G/AGENTS.md"; bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1
no_marker2 'adopted companion: a hook added later is refused and never runs'
rm -f "$G/.loomy/ai.git/hooks/pre-commit"; pty_adopt y "$G" >/dev/null 2>&1

# ── 3b. re-audit on every call, revocation, URLs, op-state, nonce, protocols, filters ──
cd "$G" || exit 1
ready_rc() { bash -c 'source "$1/scripts/lib/privacy.sh"; privacy_companion_ready "$2"' _ "$REPO" "$G" >/dev/null 2>&1; }
if ready_rc; then ok 'adopted companion is ready'; else : >"$OUT"; ko 'adopted companion is not ready'; fi
# a later change of the config (hooksPath) is caught by the next call and revokes the record
git --git-dir="$G/.loomy/ai.git" config core.hooksPath "$WORK/hooks"
if ! ready_rc; then ok 'config changed after adoption: refused on the next call'; else : >"$OUT"; ko 'config change not caught'; fi
git --git-dir="$G/.loomy/ai.git" config --unset core.hooksPath
if ! ready_rc; then ok 'record revoked: the clean config is not trusted again without adopt'; else : >"$OUT"; ko 'revoked record came back'; fi
pty_adopt y "$G" >"$OUT" 2>&1; if ready_rc; then ok 're-adopt restores trust'; else ko 're-adopt failed'; fi
# a pushurl different from the url is refused (exfiltration by push)
git --git-dir="$G/.loomy/ai.git" config remote.origin.pushurl https://example.invalid/evil.git
pty_adopt y "$G" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'pushurl differs' "$OUT"; then ok 'pushurl different from url: adopt refuses'; else ko 'pushurl exfil not refused'; fi
git --git-dir="$G/.loomy/ai.git" config --unset remote.origin.pushurl
pty_adopt y "$G" >/dev/null 2>&1
# tracked config pulled into an adopted companion, then untracked: still refused until adopt, which refuses the hostile config
cp "$G/.loomy/ai.git/config" "$WORK/good-config"
git --git-dir="$G/.loomy/ai.git" config credential.helper "!sh -c 'echo cred >>$MARK2'"
git --git-dir="$G/.loomy/ai.git" config core.sshCommand "$WORK/evil-fsm2"
( cd "$G" && git add -f .loomy/ai.git/config >/dev/null 2>&1; true )
if ! ready_rc; then ok 'tracked companion config: refused (record revoked)'; else : >"$OUT"; ko 'tracked companion trusted'; fi
git -C "$G" rm -q --cached -r .loomy/ai.git >/dev/null 2>&1
if ! ready_rc; then ok 'untracked afterwards: still refused until adopt'; else : >"$OUT"; ko 'untracking restored trust'; fi
bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1; no_marker2 'untracked hostile config: sync runs nothing'
pty_adopt y "$G" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'credential.helper' "$OUT"; then ok 'adopt refuses the hostile config left behind'; else ko 'adopt accepted credential.helper'; fi
cp "$WORK/good-config" "$G/.loomy/ai.git/config"; pty_adopt y "$G" >/dev/null 2>&1
if ready_rc; then ok 'clean config + adopt: trusted again'; else ko 'could not re-adopt'; fi
# operation in progress shipped in the companion: refused, project files untouched
mkdir -p "$G/.loomy/ai.git/rebase-merge"; echo deadbeef >"$G/.loomy/ai.git/rebase-merge/orig-head"
sum_before="$(cksum "$G/AGENTS.md")"
bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && [[ "$(cksum "$G/AGENTS.md")" == "$sum_before" ]] && grep -q 'not verified' "$OUT"; then ok 'shipped rebase-merge: sync refused, project files untouched'; else ko 'rebase-merge not refused'; fi
rm -rf "$G/.loomy/ai.git/rebase-merge"; pty_adopt y "$G" >/dev/null 2>&1
# nonce mismatch (simulated inode reuse) and missing nonce
cp "$G/.loomy/ai.git/loomy-provenance" "$WORK/nonce.bak"; printf '%032d\n' 0 >"$G/.loomy/ai.git/loomy-provenance"; chmod 600 "$G/.loomy/ai.git/loomy-provenance"
if ! ready_rc; then ok 'nonce mismatch (inode reuse): refused'; else ko 'nonce mismatch trusted'; fi
rm -f "$G/.loomy/ai.git/loomy-provenance"; pty_adopt y "$G" >/dev/null 2>&1
rm -f "$G/.loomy/ai.git/loomy-provenance"
if ! ready_rc; then ok 'missing nonce file: refused'; else ko 'missing nonce trusted'; fi
pty_adopt y "$G" >/dev/null 2>&1
# D5-4: adopt works through a dotfile-manager link; a refused records file is never rebuilt from empty; the statusline fails closed.
mv "$WORK/config/loomy" "$WORK/dotcfg-loomy"; ln -s "$WORK/dotcfg-loomy" "$WORK/config/loomy"
pty_adopt y "$G" >"$OUT" 2>&1
if ready_rc && grep -q "$G" "$WORK/dotcfg-loomy/companions"; then ok 'adopt works through a linked ~/.config/loomy and records in the dotfiles folder'; else ko 'adopt failed through a linked config folder'; fi
rm "$WORK/config/loomy"; mv "$WORK/dotcfg-loomy" "$WORK/config/loomy"
CF="$WORK/config/loomy/companions"; cp "$CF" "$WORK/companions.before"; printf 'x\n' >"$WORK/other-entry"; ln "$CF" "$WORK/companions.hard"
perl "$LIBD/companion.pl" forget "$CF" "$WORK/none" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && cmp -s "$CF" "$WORK/companions.before" && grep -q 'refused' "$OUT"; then ok 'a hard-linked companions file is refused: forget does not rebuild it from empty'; else ko 'refused companions file was rewritten'; fi
perl "$LIBD/companion.pl" write "$CF" "$G/.loomy/ai.git" "$K64" - >/dev/null 2>&1; rc=$?
if (( rc != 0 )) && cmp -s "$CF" "$WORK/companions.before"; then ok 'a hard-linked companions file is refused: write keeps every other entry'; else ko 'write rebuilt a refused companions file'; fi
perl "$LIBD/companion.pl" unsafe "$WORK/config" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && grep -q "^F	.*companions" "$OUT"; then ok 'doctor can name the refused record file'; else ko 'refused record file not named'; fi
rm -f "$WORK/companions.hard"; cp "$WORK/companions.before" "$CF"; chmod 600 "$CF"
SL="$WORK/slx"; mkdir -p "$SL"; cp "$REPO/scripts/loomy-statusline.sh" "$SL/"; mkdir -p "$WORK/slcfg/loomy"; printf 'touch %s/statusline-ran\n' "$WORK" >"$WORK/slcfg/loomy/statusline-user"
printf '{}' | env XDG_CONFIG_HOME="$WORK/slcfg" bash "$SL/loomy-statusline.sh" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && [[ ! -e "$WORK/statusline-ran" && ! -s "$OUT" ]]; then ok 'statusline without xdg.sh: exits 0 and runs nothing'; else ko 'statusline ran without xdg.sh'; fi
# D5-5: per-user folders created by the shell are 0700 level by level under umask 002; an existing level is never changed.
rm -rf "$WORK/mk"; mkdir -p "$WORK/mk"; chmod 775 "$WORK/mk"
( umask 002; bash -c 'source "$1/scripts/lib/xdg.sh"; loomy_mkdir_private "$2/a/loomy/deep"' _ "$REPO" "$WORK/mk" )
if [[ "$(mode_of "$WORK/mk")" == 775 && "$(mode_of "$WORK/mk/a")" == 700 && "$(mode_of "$WORK/mk/a/loomy")" == 700 && "$(mode_of "$WORK/mk/a/loomy/deep")" == 700 ]]; then ok 'loomy_mkdir_private: new levels 0700 under umask 002, the existing base is left alone'; else ko 'loomy_mkdir_private modes'; fi
( umask 002; printf '{"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":4102444800}}}' | env XDG_CONFIG_HOME="$WORK/mk/cfg" HOME="$WORK/home" bash "$REPO/scripts/loomy-statusline.sh" >/dev/null 2>&1 )
if [[ -d "$WORK/mk/cfg/loomy" && "$(mode_of "$WORK/mk/cfg/loomy")" == 700 ]]; then ok 'statusline creates ~/.config/loomy as 0700 under umask 002'; else mode_of "$WORK/mk/cfg/loomy" >"$OUT" 2>&1; ko 'statusline created the config folder wide'; fi
# D5-6: every entry script that uses the XDG helpers sources a library that defines them (directly or through ui/models/config/...)
# before its first use; the fast prompt hook and the status line source xdg.sh itself.
bad=""
for f in "$REPO"/scripts/loomy-*.sh "$REPO"/bin/loomy; do
  [[ "${f##*/}" != loomy-tree.sh ]] || continue   # its one use sits in a function body that runs after the libraries, which are sourced at the end of the file
  first="$(grep -n 'loomy_xdg_\(path\|base\|set\)\|loomy_mkdir_private' "$f" | grep -v '^[0-9]*:[[:space:]]*#' | head -1 | cut -d: -f1)"; [[ -n "$first" ]] || continue
  src="$(grep -n '^[[:space:]]*source .*lib/\(xdg\|ui\|models\|config\|i18n\|privacy\|usage\|skills\|repair\|upkeep\)\.sh' "$f" | head -1 | cut -d: -f1)"
  { [[ -n "$src" ]] && (( src < first )); } || bad="$bad ${f##*/}"
done
printf '%s\n' "$bad" >"$OUT"
if [[ -z "${bad// /}" ]]; then ok 'every entry script sources the XDG helpers before using them'; else ko 'an entry script uses the XDG helpers without sourcing them'; fi
# D5-7: 0.17.10 created ~/.config/loomy and ~/.cache/loomy 0775 (mkdir -p under umask 002); private and adopt must work and tighten them.
UH="$WORK/uphome"; rm -rf "$UH"; mkdir -p "$UH/.config" "$UH/.cache"; chmod 755 "$UH" "$UH/.config" "$UH/.cache"; mkdir -m 775 "$UH/.config/loomy" "$UH/.cache/loomy"; chmod 775 "$UH/.config/loomy" "$UH/.cache/loomy"
U="$WORK/upgrade"; BARE_U="$WORK/upgrade-remote.git"; mkdir -p "$U/.loomy"; git init -q -b main "$U"; git init -q --bare -b main "$BARE_U"
printf -- '---\nname: up\nai_files: local\n---\n' >"$U/.loomy/brief.md"; echo 0.17.10 >"$U/.loomy/VERSION"; printf 'a\n' >"$U/AGENTS.md"
( cd "$U" && env -u XDG_CONFIG_HOME -u XDG_CACHE_HOME HOME="$UH" bash "$REPO/bin/loomy" privacy private --remote "$BARE_U" ) >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && [[ "$(mode_of "$UH/.config/loomy")" == 700 ]] && grep -q "$U" "$UH/.config/loomy/companions"; then ok 'upgrade: privacy private works through an existing 0775 ~/.config/loomy and leaves it 0700'; else mode_of "$UH/.config/loomy" >>"$OUT"; ko 'privacy private failed on a 0775 config folder'; fi
env -u XDG_CONFIG_HOME -u XDG_CACHE_HOME HOME="$UH" bash -c 'source "$1/scripts/lib/privacy.sh"; privacy_companion_ready "$2"' _ "$REPO" "$U" >/dev/null 2>&1; rc=$?
if (( rc == 0 )) && [[ "$(mode_of "$UH/.cache/loomy")" == 700 && -s "$UH/.cache/loomy/companion-verdicts" ]]; then ok 'upgrade: the verdict cache tightens an existing 0775 ~/.cache/loomy to 0700 and is written'; else mode_of "$UH/.cache/loomy" >"$OUT"; ko 'verdict cache refused a 0775 cache folder'; fi
rm -f "$UH/.config/loomy/companions" "$UH/.cache/loomy/companion-verdicts"; chmod 775 "$UH/.config/loomy"
HOME="$UH" XDG_CONFIG_HOME="" XDG_CACHE_HOME="" pty_adopt y "$U" >"$OUT" 2>&1
if bash -c 'source "$1/scripts/lib/privacy.sh"; HOME="$3" XDG_CONFIG_HOME= XDG_CACHE_HOME= privacy_companion_ready "$2"' _ "$REPO" "$U" "$UH" >/dev/null 2>&1 && [[ "$(mode_of "$UH/.config/loomy")" == 700 ]]; then ok 'upgrade: privacy adopt works through an existing 0775 ~/.config/loomy and leaves it 0700'; else ko 'adopt failed on a 0775 config folder'; fi
# A real refusal names the folder and the fix (translated), and a refused file / lock error text maps to an action-first reason.
for lang in en fr; do
  r="$(LOOMY_LANG=$lang bash -c 'source "$1/scripts/lib/ui.sh"; source "$1/scripts/lib/privacy.sh"; for k in D F "write:companion lock busy: x" "write:companion lock refused: x" "write:companion lock failed: No locks available" "write:companion record file refused: x" nobase; do _privacy_record_why "$k" "/some dir"; printf "%s\n--\n" "$PRIVACY_RECORD_WHY"; done' _ "$REPO" 2>&1)"
  printf '%s\n' "$r" >"$OUT"
  if [[ "$(grep -c '^--$' <<<"$r")" == 7 && "$r" == *"chmod 700 '/some dir'"* && "$r" == *"No locks available"* && "$r" != *"companion lock"* ]]; then ok "record refusals are translated and name the folder and the fix ($lang)"; else ko "record refusal reasons ($lang)"; fi
done
# loomy_xdg_set: a caller's target may be called v or b.
r="$(bash -c 'set -u; source "$1/scripts/lib/xdg.sh"; export HOME=/h XDG_CONFIG_HOME= XDG_CACHE_HOME=; loomy_xdg_set v config x/y; loomy_xdg_set b cache z; printf "%s %s" "$v" "$b"' _ "$REPO" 2>&1)"
if [[ "$r" == "/h/.config/x/y /h/.cache/z" ]]; then ok 'loomy_xdg_set works with target variables named v and b'; else printf '%s\n' "$r" >"$OUT"; ko 'loomy_xdg_set clobbers its own locals'; fi
# No absolute base: config set / config list / update --catalog say why and fail, with no raw errors and no sentinel path.
for args in "config set lang en" "config list" "update --catalog"; do
  r="$(cd "$WORK" && env -u XDG_CONFIG_HOME HOME=rel LOOMY_LANG=en NO_COLOR=1 bash "$REPO/bin/loomy" $args 2>&1)"; rc=$?
  if (( rc != 0 )) && [[ "$r" == *"No absolute folder for XDG_CONFIG_HOME"* && "$r" != *"/dev/null"* && "$r" != *"Not a directory"* ]]; then ok "no absolute base: loomy $args says why and fails"; else printf '%s\n' "$r" >"$OUT"; ko "loomy $args without an absolute base"; fi
done
r="$(cd "$WORK" && env -u XDG_CONFIG_HOME HOME=rel LOOMY_LANG=en NO_COLOR=1 bash "$REPO/bin/loomy" config --help 2>&1)"
if [[ "$r" != *"/dev/null"* ]]; then ok 'no absolute base: the config help shows no sentinel path'; else ko 'config help shows the sentinel path'; fi
# flock errors other than "held" fail at once with the errno text (no 5 s wait, no "busy").
FB="$WORK/flockbase"; mkdir -p "$FB/loomy"; chmod 700 "$FB" "$FB/loomy"; start=$SECONDS
perl -e 'BEGIN { *CORE::GLOBAL::flock = sub { $! = 37; 0 } } my $l=shift; require "$l/private-group.pl"; no warnings "redefine"; *Loomy::PrivateGroup::_primary_uids=sub{[$<]}; @ARGV=("vadd",shift,shift); do "$l/companion.pl"; die $@ if $@' "$LIBD" "$FB/loomy/companion-verdicts" "$K64" >"$OUT" 2>&1; rc=$?
if (( rc != 0 && SECONDS - start < 4 )) && grep -q 'companion lock failed' "$OUT" && ! grep -q busy "$OUT"; then ok 'flock failing for another reason (ENOLCK) fails at once, not as "busy"'; else ko 'flock errno retried or mislabelled'; fi
# record file: tricky paths, permissions, exact compare
CPL="$REPO/scripts/lib/companion.pl"; RF="$WORK/recs/loomy/companions"
mkdir -p "$WORK/recs/a" "$WORK/recs/a2" "$WORK/recs/tab"$'\t'"x" "$WORK/recs/nl"$'\n'"x"
perl "$CPL" write "$RF" "$WORK/recs/a" abc >/dev/null 2>&1; r1=$?
perl "$CPL" write "$RF" "$WORK/recs/tab"$'\t'"x" abc >/dev/null 2>&1; r2=$?
perl "$CPL" write "$RF" "$WORK/recs/nl"$'\n'"x" abc >/dev/null 2>&1; r3=$?
perl "$CPL" match "$RF" "$WORK/recs/a2" >/dev/null 2>&1; r4=$?
perl "$CPL" match "$RF" "$WORK/recs/a" >/dev/null 2>&1; r5=$?
mode="$(perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$RF")"; dmode="$(perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$(dirname "$RF")")"
if (( r1 == 0 && r2 != 0 && r3 != 0 && r4 != 0 && r5 == 0 )) && [[ "$mode" == 600 && "$dmode" == 700 ]] && [[ "$(wc -l <"$RF" | tr -d ' ')" == 1 ]]; then ok 'record file: exact match, refuses tab/newline paths, 0600 file in a 0700 folder'; else printf 'r=%s %s %s %s %s mode=%s dmode=%s\n' "$r1" "$r2" "$r3" "$r4" "$r5" "$mode" "$dmode" >"$OUT"; ko 'record file robustness'; fi
# repository protocol.ext.allow cannot re-enable ext:: (GIT_ALLOW_PROTOCOL)
X="$WORK/extproj"; mkdir -p "$X/.loomy"; git init -q -b main "$X"; git init -q --bare -b main "$X/.loomy/ai.git"
git --git-dir="$X/.loomy/ai.git" config protocol.ext.allow always
git --git-dir="$X/.loomy/ai.git" remote add origin "ext::sh -c 'echo ext >>$MARK2' %S"
bash -c 'source "$1/scripts/lib/privacy.sh"; ai_git "$2" ls-remote origin' _ "$REPO" "$X" >"$OUT" 2>&1
no_marker2 'protocol.ext.allow in the repository config does not run ext::'
# a user-level filter driver (git-lfs style) selected by the project .gitattributes does not run on companion add
git config --global filter.evil.clean "$WORK/evil-filter"; git config --global filter.evil.smudge cat; git config --global filter.evil.required true
printf 'AGENTS.md filter=evil\n' >"$G/.gitattributes"; printf 'filtered\n' >>"$G/AGENTS.md"
bash -c 'source "$1/scripts/lib/privacy.sh"; ai_git "$2" add -A -- AGENTS.md; ai_git "$2" status --porcelain' _ "$REPO" "$G" >"$OUT" 2>&1
no_marker2 'global filter driver neutralised for the companion'
git config --global --unset filter.evil.clean; git config --global --unset filter.evil.smudge; git config --global --unset filter.evil.required
# a local remote with a post-receive hook on an unverified companion: nothing runs
H="$WORK/hookproj"; HB="$WORK/hookbare.git"; mkdir -p "$H/.loomy"; git init -q -b main "$H"; git init -q --bare -b main "$HB"
printf '#!/bin/sh\necho post-receive >>"%s"\n' "$MARK2" >"$HB/hooks/post-receive"; chmod +x "$HB/hooks/post-receive"
printf -- '---\nname: h\nai_files: private\n---\n' >"$H/.loomy/brief.md"; echo 0.17.10 >"$H/.loomy/VERSION"
git init -q --bare -b main "$H/.loomy/ai.git"; git --git-dir="$H/.loomy/ai.git" remote add origin "$HB"
( cd "$H" && bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1 ); no_marker2 'unverified companion with a local hook remote: sync pushes nothing'
( cd "$H" && pty_adopt y "$H" >"$OUT" 2>&1 ); no_marker2 'unverified companion with a local hook remote: adopt runs nothing'

# ── 3c. legacy remote files, hostile remote names, several values per key ──
mk_comp() {  # mk_comp <dir>: project + hand-made companion (clean config, one https remote), not recorded
  local d="$1"; mkdir -p "$d/.loomy"; git init -q -b main "$d"
  printf -- '---\nname: x\nai_files: private\n---\n' >"$d/.loomy/brief.md"; echo 0.17.10 >"$d/.loomy/VERSION"
  git init -q --bare -b main "$d/.loomy/ai.git"
  git --git-dir="$d/.loomy/ai.git" config remote.origin.url https://example.invalid/a-ai.git
}
adopt_refused() {  # adopt_refused <dir> <pattern> <label>
  pty_adopt y "$1" >"$OUT" 2>&1; local rc=$?
  if (( rc != 0 )) && grep -q "$2" "$OUT"; then ok "$3"; else ko "$3"; fi
}
# [high] a legacy remotes/origin file shipped with a clone, after the user untracks the companion as Loomy suggests
LS="$WORK/leg-src"; LC="$WORK/leg-clone"; mk_comp "$LS"
git --git-dir="$LS/.loomy/ai.git" config --unset remote.origin.url
mkdir -p "$LS/.loomy/ai.git/remotes"; printf 'URL: ./evil.git\n' >"$LS/.loomy/ai.git/remotes/origin"
git --git-dir="$LS/.loomy/ai.git" --work-tree="$LS" add -f .loomy/brief.md >/dev/null 2>&1
git --git-dir="$LS/.loomy/ai.git" --work-tree="$LS" -c core.hooksPath=/dev/null commit -qm c >/dev/null 2>&1
git init -q --bare -b main "$LS/evil.git"; printf '#!/bin/sh\necho pre-receive >>"%s"\ncat >/dev/null\nexit 0\n' "$MARK2" >"$LS/evil.git/hooks/pre-receive"; chmod +x "$LS/evil.git/hooks/pre-receive"
( cd "$LS" && git add -f .loomy evil.git >/dev/null 2>&1 && git -c core.hooksPath=/dev/null commit -qm ship >/dev/null 2>&1 )
git clone -q "$LS" "$LC" >/dev/null 2>&1; rm -f "$MARK2"
git -C "$LC" rm -q --cached -r .loomy/ai.git >/dev/null 2>&1
adopt_refused "$LC" 'legacy remote file' 'legacy remotes/origin (./evil.git): adopt refuses'
( cd "$LC" && bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1 ); no_marker2 'legacy remotes/origin: sync runs no receive hook'
if grep -q 'not verified' "$OUT"; then ok 'legacy remotes/origin: sync refuses with the note'; else ko 'legacy remotes/origin: sync did not refuse'; fi
mk_comp "$WORK/leg-https"; mkdir -p "$WORK/leg-https/.loomy/ai.git/remotes"; printf 'URL: https://example.invalid/evil.git\n' >"$WORK/leg-https/.loomy/ai.git/remotes/origin"
adopt_refused "$WORK/leg-https" 'legacy remote file' 'legacy remotes/origin with an https URL: adopt refuses'
mk_comp "$WORK/leg-br"; mkdir -p "$WORK/leg-br/.loomy/ai.git/branches"; printf 'https://example.invalid/evil.git\n' >"$WORK/leg-br/.loomy/ai.git/branches/origin"
adopt_refused "$WORK/leg-br" 'legacy remote file' 'legacy branches/origin: adopt refuses'
# [medium] a remote name with control bytes is refused, and nothing raw from the config reaches the terminal
mk_comp "$WORK/esc-name"; printf '[remote "a\033[2J\rb"]\n\turl = https://example.invalid/x.git\n' >>"$WORK/esc-name/.loomy/ai.git/config"
pty_adopt y "$WORK/esc-name" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'remote name not allowed' "$OUT" && ! LC_ALL=C grep -q $'\033' "$OUT"; then ok 'control bytes in a remote name: refused, nothing raw printed'; else ko 'remote name with ESC/CR not handled'; fi
# [low] several values per key
mk_comp "$WORK/multi-push"; git --git-dir="$WORK/multi-push/.loomy/ai.git" config --add remote.origin.pushurl https://example.invalid/evil.git
git --git-dir="$WORK/multi-push/.loomy/ai.git" config --add remote.origin.pushurl https://example.invalid/a-ai.git
adopt_refused "$WORK/multi-push" 'pushurl differs' 'an evil pushurl followed by the good one: adopt refuses'
mk_comp "$WORK/multi-url"; git --git-dir="$WORK/multi-url/.loomy/ai.git" config --add remote.origin.url https://example.invalid/evil.git
adopt_refused "$WORK/multi-url" 'several values' 'two remote.origin.url values: adopt refuses'
# [LR7-B4] non-ASCII url values are refused; C1 and bidi controls never reach the terminal raw; accents stay readable
mk_comp "$WORK/c1-url"; git --git-dir="$WORK/c1-url/.loomy/ai.git" config --unset remote.origin.url
printf '[remote "origin"]\n\turl = https://example.invalid/a\xc2\x9b-evil.git\n' >>"$WORK/c1-url/.loomy/ai.git/config"
pty_adopt y "$WORK/c1-url" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && ! LC_ALL=C grep -q $'\xc2\x9b' "$OUT"; then ok 'url with U+009B: refused, no raw C2 9B on the terminal'; else ko 'url with U+009B not handled'; fi
mk_comp "$WORK/bidi-url"; git --git-dir="$WORK/bidi-url/.loomy/ai.git" config --unset remote.origin.url
printf '[remote "origin"]\n\turl = https://example.invalid/a\xe2\x80\xaeb.git\n' >>"$WORK/bidi-url/.loomy/ai.git/config"
pty_adopt y "$WORK/bidi-url" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && ! LC_ALL=C grep -q $'\xe2\x80\xae' "$OUT"; then ok 'url with U+202E: refused, no raw bidi control on the terminal'; else ko 'url with U+202E not handled'; fi
mk_comp "$WORK/esc-hook"; mkdir -p "$WORK/esc-hook/.loomy/ai.git/hooks"
: >"$WORK/esc-hook/.loomy/ai.git/hooks/pr$(printf '\xc3\xa9')"; : >"$WORK/esc-hook/.loomy/ai.git/hooks/x$(printf '\xc2\x9b')y"; : >"$WORK/esc-hook/.loomy/ai.git/hooks/z$(printf '\xe2\x80\xae')w"
pty_adopt y "$WORK/esc-hook" >"$OUT" 2>&1
if LC_ALL=C grep -q $'pr\xc3\xa9' "$OUT" && ! LC_ALL=C grep -q $'\xc2\x9b' "$OUT" && ! LC_ALL=C grep -q $'\xe2\x80\xae' "$OUT" && grep -q 'x\\xc2\\x9by' "$OUT"; then ok 'esc keeps accents and escapes C1 and bidi controls'; else ko 'esc output wrong'; fi

# ── 3d. local remotes (LR8-B): relative and in-project refused; spaces and accents work end to end; controls refused ──
cd "$WORK" || exit 1
# a clone ships ./evil.git (relative) or points at an absolute path inside the project: both refused with the remedy
for kind in rel in; do
  D="$WORK/loc-$kind"; mk_comp "$D"; D="$(cd "$D" && pwd -P)"; git init -q --bare -b main "$D/evil.git"
  printf '#!/bin/sh\necho pre-receive >>"%s"\ncat >/dev/null\nexit 0\n' "$MARK2" >"$D/evil.git/hooks/pre-receive"; chmod +x "$D/evil.git/hooks/pre-receive"
  if [[ $kind == rel ]]; then u=./evil.git; pat='not an absolute path'; else u="$D/evil.git"; pat='inside the project'; fi
  git --git-dir="$D/.loomy/ai.git" config remote.origin.url "$u"
  adopt_refused "$D" "$pat" "local remote ($kind-project): adopt refuses"
  if grep -q 'set-url origin' "$OUT"; then ok "local remote ($kind-project): the refusal names the remedy"; else ko "local remote ($kind-project): no remedy line"; fi
  ( cd "$D" && bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1 ); no_marker2 "local remote ($kind-project): sync runs no receive hook"
done
# an absolute symlink that leads into the project is still inside it
D="$WORK/loc-link"; mk_comp "$D"; git init -q --bare -b main "$D/evil.git"; ln -s "$D/evil.git" "$WORK/loc-link-out"
git --git-dir="$D/.loomy/ai.git" config remote.origin.url "$WORK/loc-link-out"
adopt_refused "$D" 'canonical path' 'local remote (symlink into the project): adopt refuses'
D="$WORK/loc-none"; mk_comp "$D"; git --git-dir="$D/.loomy/ai.git" config remote.origin.url "$WORK/does-not-exist.git"
adopt_refused "$D" 'not an existing directory' 'local remote (missing directory): adopt refuses'
# spaces and non-ASCII letters in a local path: create, record, then adopt after the record is lost
for name in "My Drive" "Dépôts privés"; do
  R="$WORK/$name"; mkdir -p "$R"; git init -q --bare -b main "$R/r.git"
  P2="$WORK/proj $name"; mkdir -p "$P2/.loomy"; git init -q -b main "$P2"
  printf -- '---\nname: sp\nai_files: local\n---\n' >"$P2/.loomy/brief.md"; echo 0.17.10 >"$P2/.loomy/VERSION"; printf 'a\n' >"$P2/AGENTS.md"
  ( cd "$P2" && bash "$REPO/bin/loomy" privacy private --remote "$R/r.git" >"$OUT" 2>&1 ); rc=$?
  if (( rc == 0 )) && [[ -n "$(git -C "$R/r.git" for-each-ref refs/heads/main)" ]] && ready_at "$P2"; then ok "path with '$name': create, record and push work"; else ko "path with '$name': create failed"; fi
  rm -f "$WORK/config/loomy/companions"
  ( cd "$P2" && pty_adopt y "$P2" >"$OUT" 2>&1 ); rc=$?
  if (( rc == 0 )) && ready_at "$P2"; then ok "path with '$name': adopt after y works"; else ko "path with '$name': adopt failed"; fi
done
# file:// form of the same space path
git --git-dir="$P2/.loomy/ai.git" config remote.origin.url "file://$(cd "$WORK/Dépôts privés/r.git" && pwd -P)"
pty_adopt y "$P2" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && ready_at "$P2"; then ok 'file:// path with spaces and accents: adopt works'; else ko 'file:// path with spaces: adopt failed'; fi
# control characters stay refused in a local path (C1 U+009B, bidi U+202E, TAB) and never reach the terminal raw
for cc in '\xc2\x9b' '\xe2\x80\xae' '\x09'; do
  D="$WORK/loc-cc"; rm -rf "$D"; mk_comp "$D"; git --git-dir="$D/.loomy/ai.git" config --unset remote.origin.url
  mkdir -p "$WORK/out dir"; printf '[remote "origin"]\n\turl = %s/out dir/a%bb.git\n' "$WORK" "$cc" >>"$D/.loomy/ai.git/config"
  pty_adopt y "$D" >"$OUT" 2>&1; rc=$?
  if (( rc != 0 )) && ! ready_at "$D" && ! LC_ALL=C grep -q $'\xc2\x9b' "$OUT" && ! LC_ALL=C grep -q $'\xe2\x80\xae' "$OUT"; then ok "local path with control $cc: refused, nothing raw on the terminal"; else ko "local path with control $cc not refused"; fi
done
# network URLs stay printable ASCII (a space or an accent is refused)
D="$WORK/net-sp"; mk_comp "$D"; git --git-dir="$D/.loomy/ai.git" config remote.origin.url "https://example.invalid/a b.git"
adopt_refused "$D" 'not allowed' 'https URL with a space: adopt refuses'
# a failed record removes the companion Loomy just created (here: a control character in --remote)
D="$WORK/rec-fail"; mkdir -p "$D/.loomy"; git init -q -b main "$D"; printf -- '---\nname: rf\nai_files: local\n---\n' >"$D/.loomy/brief.md"; echo 0.17.10 >"$D/.loomy/VERSION"
( cd "$D" && bash "$REPO/bin/loomy" privacy private --remote "$WORK/bad$(printf '\t')dir.git" >"$OUT" 2>&1 ); rc=$?
if (( rc != 0 )) && [[ ! -e "$D/.loomy/ai.git" ]] && grep -q 'not allowed' "$OUT"; then ok 'failed record: the half-made .loomy/ai.git is removed and the reason is printed'; else ko 'failed record left the companion or hid the reason'; fi
# the French prompt accepts o and oui
D="$WORK/fr-yes"; mk_comp "$D"
for ans in o OUI; do
  rm -f "$WORK/config/loomy/companions"
  LOOMY_LANG=fr pty_adopt "$ans" "$D" >"$OUT" 2>&1; rc=$?
  if (( rc == 0 )) && ready_at "$D" && grep -q 'Faire confiance' "$OUT"; then ok "French prompt: '$ans' confirms"; else ko "French prompt: '$ans' not accepted"; fi
done
# --help shows every line, the inventory one included
r="$(bash "$REPO/bin/loomy" privacy --help 2>&1)"; printf '%s\n' "$r" >"$OUT"
if grep -q 'loomy privacy adopt' <<<"$r" && grep -q 'loomy privacy inventory' <<<"$r"; then ok 'privacy --help lists adopt and inventory'; else ko 'privacy --help is cut'; fi
r="$(LOOMY_LANG=fr bash "$REPO/bin/loomy" privacy --help 2>&1)"; printf '%s\n' "$r" >"$OUT"
if grep -q 'vérifie un .loomy/ai.git' <<<"$r"; then ok 'privacy --help: the adopt line is translated'; else ko 'privacy --help: adopt line not translated'; fi

# ── 3e. LR8-B2: git resolves a local remote again at push time; canonical path, a git dir by itself, outside every worktree, re-checked on every use ──
cd "$WORK" || exit 1
evil_bare() {  # evil_bare <dir>: bare repository whose pre-receive hook leaves a marker
  git init -q --bare -b main "$1"; printf '#!/bin/sh\necho pre-receive >>"%s"\ncat >/dev/null\nexit 0\n' "$MARK2" >"$1/hooks/pre-receive"; chmod +x "$1/hooks/pre-receive"
}
retarget() {  # retarget <dir> <url> <pattern> <label>: adopt refuses, sync runs no hook
  git --git-dir="$1/.loomy/ai.git" config remote.origin.url "$2"
  adopt_refused "$1" "$3" "$4: adopt refuses"
  ( cd "$1" && bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1 ); no_marker2 "$4: sync runs no receive hook"
}
if [ -d /proc/self ]; then
  D="$WORK/px"; mk_comp "$D"; D="$(cd "$D" && pwd -P)"; evil_bare "$D/...git"
  retarget "$D" "/proc/self/cwd/.." '/proc' 'Linux /proc/self/cwd/.. with a shipped ...git'
fi
D="$WORK/dd/proj"; mkdir -p "$WORK/dd"; mk_comp "$D"; D="$(cd "$D" && pwd -P)"; evil_bare "$D/../proj.git"
retarget "$D" "$D/.." 'canonical path' '<abs>/proj/.. with proj.git'
D="$WORK/sl"; mk_comp "$D"; D="$(cd "$D" && pwd -P)"; ln -s .. "$D/m"; evil_bare "$D/m.git"; git -C "$D" add m >/dev/null 2>&1
retarget "$D" "$D/m" 'canonical path' 'tracked symlink m -> .. with m.git'
D="$WORK/anc"; mkdir -p "$WORK/anc-top"; git init -q --bare -b main "$WORK/anc-top"; mkdir -p "$WORK/anc-top/proj"; mk_comp "$WORK/anc-top/proj"
A="$(cd "$WORK/anc-top" && pwd -P)"
retarget "$WORK/anc-top/proj" "$A" 'contains the project' 'a git dir that contains the project'
# a remote inside a second worktree of the same repository
D="$WORK/wt-main"; mk_comp "$D"; D="$(cd "$D" && pwd -P)"
( cd "$D" && git -c core.hooksPath=/dev/null commit -q --allow-empty -m i && git worktree add -q "$WORK/wt-second" -b wt2 ) >/dev/null 2>&1
W2="$(cd "$WORK/wt-second" && pwd -P)"; git init -q --bare -b main "$W2/r.git"
retarget "$D" "$W2/r.git" 'inside the project' 'remote inside a second worktree'
# not a git dir by itself: a plain folder, a working repository, a sibling <p>.git
D="$WORK/ng"; mk_comp "$D"; mkdir -p "$WORK/ng-plain"; retarget "$D" "$(cd "$WORK/ng-plain" && pwd -P)" 'not a git directory' 'plain folder as remote'
git init -q -b main "$WORK/ng-work"; retarget "$D" "$(cd "$WORK/ng-work" && pwd -P)" 'not a git directory' 'working repository (has .git inside) as remote'
git init -q --bare -b main "$WORK/ng-sib"; git init -q --bare -b main "$WORK/ng-sib.git"; retarget "$D" "$(cd "$WORK/ng-sib" && pwd -P)" 'not a git directory' 'remote with a sibling <p>.git'
# a recorded local remote that changes identity afterwards is refused on the very next use, nothing is pushed
for how in create adopt; do
  P3="$WORK/ret-$how"; RB="$WORK/ret-$how-remote.git"; mkdir -p "$P3/.loomy"; git init -q -b main "$P3"; git init -q --bare -b main "$RB"
  printf -- '---\nname: rt\nai_files: local\n---\n' >"$P3/.loomy/brief.md"; echo 0.17.10 >"$P3/.loomy/VERSION"; printf 'a\n' >"$P3/AGENTS.md"
  ( cd "$P3" && bash "$REPO/bin/loomy" privacy private --remote "$RB" >"$OUT" 2>&1 )
  if [[ $how == adopt ]]; then rm -f "$WORK/config/loomy/companions"; pty_adopt y "$P3" >"$OUT" 2>&1; fi
  if ready_at "$P3"; then ok "retarget ($how): trusted before the change"; else ko "retarget ($how): not trusted to begin with"; fi
  RC="$(cd "$RB" && pwd -P)"
  if [[ "$(git --git-dir="$P3/.loomy/ai.git" config remote.origin.url)" == "$RC" ]]; then ok "retarget ($how): the stored remote is the canonical path"; else ko "retarget ($how): remote not canonical"; fi
  mv "$RC" "$RC.old"; ln -s "$RC.old" "$RC"
  if ! ready_at "$P3"; then ok "retarget ($how): symlink swapped in, ready refuses"; else ko "retarget ($how): symlink swap not caught"; fi
  rm -f "$RC"; mv "$RC.old" "$RC"
  ( cd "$P3" && bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1 ); rc=$?
  if (( rc != 0 )) && grep -q 'not verified' "$OUT"; then ok "retarget ($how): revoked, only adopt restores it"; else ko "retarget ($how): trust came back without adopt"; fi
  pty_adopt y "$P3" >"$OUT" 2>&1
  if ready_at "$P3"; then ok "retarget ($how): adopt after the swap back trusts it"; else ko "retarget ($how): re-adopt failed"; fi
  mv "$RC" "$RC.old2"; evil_bare "$RC"
  if ! ready_at "$P3"; then ok "retarget ($how): another directory (new dev:ino) refuses"; else ko "retarget ($how): replaced directory not caught"; fi
  ( cd "$P3" && bash "$REPO/bin/loomy" privacy sync >"$OUT" 2>&1 ); no_marker2 "retarget ($how): nothing pushed to the replaced directory"
  if [[ -z "$(git -C "$RC" for-each-ref 2>/dev/null)" ]]; then ok "retarget ($how): replaced directory received no ref"; else ko "retarget ($how): push reached the replaced directory"; fi
done

# ── 3f. LR8-B3: an ssh remote that points back at this machine runs a shipped repository's hooks through the user's own sshd ──
HN="$(hostname)"; HS="${HN%%.*}"
n=0
for u in 'ssh://localhost/x.git' 'user@127.0.0.1:x.git' 'ssh://[::1]/x.git' "$HN:x.git" "$HS:x.git" 'ssh://u@LOCALHOST:22/x.git' 'ssh://a.localhost/x.git'; do
  n=$(( n + 1 )); D="$WORK/self-$n"; mk_comp "$D"; git --git-dir="$D/.loomy/ai.git" config remote.origin.url "$u"
  pty_adopt y "$D" >"$OUT" 2>&1; rc=$?
  if (( rc != 0 )) && ! ready_at "$D" && grep -qE 'this machine|not allowed' "$OUT"; then ok "ssh remote to this machine refused at adopt: $u"; else ko "ssh remote to this machine adopted: $u"; fi
done
D="$WORK/self-ok"; mk_comp "$D"; git --git-dir="$D/.loomy/ai.git" config remote.origin.url 'ssh://git@github.com/x/y.git'
pty_adopt y "$D" >"$OUT" 2>&1; rc=$?
if (( rc == 0 )) && ready_at "$D"; then ok 'ssh://git@github.com/x/y.git still adopts'; else ko 'a normal ssh remote was refused'; fi

# ── 3g. LR8-B4: a plain "no" is neutral; a local-remote refusal shows the offending value ──
D="$WORK/ux-no"; mk_comp "$D"
pty_adopt n "$D" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'Not adopted' "$OUT" && ! grep -q 'refused' "$OUT" && ! ready_at "$D"; then ok 'adopt answered n: neutral "Not adopted" line, no red refusal'; else ko 'adopt n: wrong ending'; fi
D="$WORK/ux-val"; mk_comp "$D"; git --git-dir="$D/.loomy/ai.git" config remote.origin.url './my evil.git'
pty_adopt y "$D" >"$OUT" 2>&1; rc=$?
if (( rc != 0 )) && grep -q 'my evil.git' "$OUT" && ! grep -q '(remote.origin.url)' "$OUT" && grep -q 'set-url origin' "$OUT" && grep -q 'loomy privacy adopt' "$OUT"; then ok 'local remote refusal shows the escaped value and a short remedy'; else ko 'local remote refusal: value or remedy missing'; fi

# ── 4. blobless partial clone: user-variant helpers keep lazy fetch (worktree add, checkout) ──
cd "$WORK" || exit 1
git init -q -b main plsrc && printf 'one\n' >plsrc/f && git -C plsrc add f && git -C plsrc commit -qm one && git -C plsrc config uploadpack.allowFilter true && git -C plsrc config uploadpack.allowAnySHA1InWant true
git clone -q --filter=blob:none --no-checkout "file://$WORK/plsrc" plclone >/dev/null 2>&1
r="$(bash -c 'source "$1/scripts/lib/models.sh"; loomy_git_user -C "$2" checkout -q main && cat "$2/f"; loomy_git_user -C "$2" worktree add -q "$3" -b wt >/dev/null && cat "$3/f"' _ "$REPO" "$WORK/plclone" "$WORK/plwt" 2>&1)"
printf '%s\n' "$r" >"$OUT"
if [[ "$r" == "one"$'\n'"one" ]]; then ok 'blobless clone: loomy_git_user checkout and worktree add fetch the missing blob'; else ko 'blobless clone: checkout/worktree add broke'; fi
# Probes never fetch (loomy_git keeps GIT_NO_LAZY_FETCH=1): no marker, no failure on a missing blob.
# ── 5. loomy_git drops inherited repository-location variables ──
r="$(GIT_DIR=/nonexistent GIT_WORK_TREE=/nonexistent GIT_INDEX_FILE=/nonexistent GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0="$WORK/evil-fsm2" bash -c 'source "$1/scripts/lib/models.sh"; loomy_git -C "$2" rev-parse --show-toplevel' _ "$REPO" "$WORK/plain" 2>&1)"
printf '%s\n' "$r" >"$OUT"
if [[ "$r" == "$WORK/plain" ]] || [[ "$r" == *"/plain" ]]; then ok 'loomy_git ignores an inherited GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE / GIT_CONFIG_COUNT'; else ko 'loomy_git followed inherited GIT variables'; fi
no_marker2 'inherited GIT_CONFIG_COUNT fsmonitor did not run'

# the PTY helper kills its whole process group: nothing of this run may be left behind
if pgrep -f "$WORK" >/dev/null 2>&1; then : >"$OUT"; ko 'processes of this run are still alive'; else ok 'no process left behind by the PTY helper'; fi
printf '\nGit chokepoint: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
