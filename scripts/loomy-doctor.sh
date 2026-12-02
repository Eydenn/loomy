#!/usr/bin/env bash
# shellcheck disable=SC2034  # UI_* are read by lib/ui.sh
# Environment check for Loomy: minimum and ideal requirements, model availability,
# optional real test of each routed model, and guided fixes. Bash 3.2 compatible.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ui.sh
source "$SCRIPT_DIR/lib/ui.sh"
# shellcheck source=lib/models.sh
source "$SCRIPT_DIR/lib/models.sh"
# shellcheck source=lib/journal.sh
source "$SCRIPT_DIR/lib/journal.sh"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck source=lib/usage.sh
source "$SCRIPT_DIR/lib/usage.sh"
# shellcheck source=lib/repair.sh
source "$SCRIPT_DIR/lib/repair.sh"
# shellcheck source=lib/hooks.sh
source "$SCRIPT_DIR/lib/hooks.sh"
# shellcheck source=lib/project.sh
source "$SCRIPT_DIR/lib/project.sh"
# What stops the managed ignore block from being enough (reason from content-policy.pl retention).
doctor_retention_why() {
  case "$1" in
    negation) t "A ! rule in .gitignore re-includes .loomy: remove it" ;;
    loomy-gitignore) t ".loomy/.gitignore overrides the ignore block: remove it" ;;
    nested) t "A nested .gitignore may re-include .loomy: remove it or ignore .loomy there" ;;
    linked) t ".gitignore is a symlink, Loomy does not edit it: add .loomy/ to its target" ;;
    *) t "Add .loomy/ to .gitignore" ;;
  esac
}
# shellcheck source=lib/privacy.sh
source "$SCRIPT_DIR/lib/privacy.sh"

usage() {
  i18n_lines >&2 <<'EOF'
Usage: loomy-doctor.sh [--root DIR] [--fix] [--live] [--compact]

  --fix       Offers and applies the possible fixes (with confirmation)
  --live      Tests each model of the matrix with a real minimal call (a few cents)
  --compact   Short output (used by the questionnaire)
  --root DIR  Project to check (default: current project)

Exit code: 0 when the minimum is met, 1 otherwise.
EOF
}

ROOT=""; FIX=0; LIVE=0; COMPACT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT="${2:-}"; shift ;;
    --fix) FIX=1 ;;
    --live) LIVE=1 ;;
    --compact) COMPACT=1 ;;
    -h|--help) usage; exit 0 ;;
    *) t "Unknown argument: %s" "$1" >&2; echo >&2; usage; exit 2 ;;
  esac
  shift
done
if [[ -z "$ROOT" ]]; then
  if [[ "$(basename "$(dirname "$SCRIPT_DIR")")" == ".loomy" ]]; then ROOT="$(dirname "$(dirname "$SCRIPT_DIR")")"
  else ROOT="$(ai_project_root)"; fi
fi
ROOT="$(cd "$ROOT" && pwd)"
(( LIVE || FIX )) || AI_QUOTA_READ_ONLY=1

MIN_OK=1          # minimum requirements met
IDEAL_MISSING=""  # missing ideal items, comma separated
FIX_REFUSED=0     # a requested fix that was refused (submodule on disk, quarantine impossible): the exit status says so

missing_ideal() { IDEAL_MISSING="${IDEAL_MISSING:+$IDEAL_MISSING, }$1"; }

# offer_fix <question> <command...>: asks, then runs the command. Returns 0 when it was applied.
offer_fix() {
  local q="$1"; shift
  # Internal fixes (a small shell script) are described by their question, not by their raw command.
  local shown="$*"; [[ "$1" == "sh" && "${2:-}" == "-c" && "${3:-}" == *printf* ]] && shown="$q"
  if (( ! FIX )) || ! ui_is_interactive; then
    if [[ "$shown" == "$q" ]]; then ui_info "$(t "fix: %s" "loomy doctor --fix")"; else ui_info "$(t "fix: %s" "$shown")"; fi
    return 1
  fi
  UI_DESCS=("$(t "Runs: %s" "$shown")" "$(t "No change.")")
  ui_choose "$q" 0 "$(t "Yes")" "$(t "No")"
  if [[ "$UI_INDEX" == "0" ]]; then
    if "$@"; then ui_ok "$(t "Fixed")"; return 0; fi
    ui_err "$(t "The fix failed")" "$*"
  fi
  return 1
}

# install_hint <recommended command> <alternative> <login>: official install commands of a missing CLI.
install_hint() {
  ui_rail "    ${C_DIM}$(t "install:")${C_RESET} ${C_BOLD}$1${C_RESET}"
  ui_rail "    ${C_DIM}$(t "or:     ")${C_RESET} $2"
  ui_rail "    ${C_DIM}$(t "then:   ")${C_RESET} $3"
}

# Check only: normal output; with --fix (questions), Loomy screen.
(( COMPACT )) || (( ! FIX )) || ui_clear
(( COMPACT )) || ui_banner "$(t "Diagnostics")" "$(t "Prerequisites, models and fixes") · $(t "catalog from %s" "$AI_CATALOG_DATE")"

# ---------------------------------------------------------------- installation de Loomy
LOOMY_BIN="$SCRIPT_DIR/../bin/loomy"
if (( ! COMPACT )) && [[ -x "$LOOMY_BIN" ]]; then
  ui_section "$(t "LOOMY")" "$(t "installs found in the PATH")"
  # The installs listing (without its first "loomy x.y.z" line), drawn on this screen.
  while IFS= read -r l; do ui_print "$l"; done < <(LOOMY_NO_CLEAR=1 LOOMY_FORCE_COLOR="$( [[ -n "$C_RESET" ]] && echo 1)" "$LOOMY_BIN" version --all 2>&1 </dev/null | grep -v "^loomy [0-9]")
fi

# ---------------------------------------------------------------- system
ui_section "$(t "SYSTEM")"
ui_ok "bash ${BASH_VERSION%%(*}" "$(uname -s)"
if command -v git >/dev/null 2>&1; then
  ui_ok "git" "$(loomy_git --version | awk '{print $3}')"
  # --no-optional-locks (every Loomy git probe) needs git 2.15; the lazy-fetch guard is only effective from 2.44.
  if loomy_git --version | awk '{split($3, v, "."); exit !(v[1] + 0 < 2 || (v[1] + 0 == 2 && v[2] + 0 < 15))}'; then
    ui_warn "git $(t "too old")" "$(t "Loomy needs git 2.15 or newer (git 2.44+ recommended)")"
  fi
else
  ui_err "git" "$(t "required — https://git-scm.com/downloads")"; MIN_OK=0
fi

# Source symlinks are deliberately not followed by the collectors.
loomy_doctor_tracking() {
  local kind path detail fix_out fix_kind fix_n fix_names
  # Owner facts come from a pure inspection: doctor never elects, creates or repairs a runtime file.
  local o_status o_reason o_file o_state o_build o_pid o_boot o_birth o_epoch o_scope unknown
  while IFS=$'\t' read -r kind path detail; do
    case "$kind" in
      owner)
        # Empty fields arrive as "-" (tab-separated, so empties would otherwise collapse).
        IFS=$'\t' read -r o_status o_reason o_file o_state o_build o_pid o_boot o_birth o_epoch o_scope <<<"$path"$'\t'"$detail"
        o_status="${o_status#-}"; o_reason="${o_reason#-}"; o_file="${o_file#-}"; o_state="${o_state#-}"; o_build="${o_build#-}"
        o_pid="${o_pid#-}"; o_boot="${o_boot#-}"; o_birth="${o_birth#-}"; o_epoch="${o_epoch#-}"
        tv unknown unknown
        AI_OWNER_LONG=1 ai_owner_note owner "$o_status" "$o_reason" "$o_file" "$o_state" "" ""
        if [[ "$o_status:$o_reason" == busy:bootstrap-busy ]]; then
          ui_info "$(t 'Live tracking owner check was busy; run loomy doctor again.')"
        elif [[ "$AI_OWNER_KIND" == problem ]]; then
          ui_warn "$AI_OWNER_NOTE"
        elif [[ "$o_status:$o_reason" == busy:locked && -n "$o_state" ]]; then
          # Only a held lock proves a live owner; a stale record of a crashed or released owner does not.
          case "$o_state" in collecting) tv o_state collecting ;; draining) tv o_state draining ;; esac
          o_epoch="${o_epoch:0:12}"
          ui_info "$(t 'Live tracking owner: %s · build %s · pid %s · boot %s · birth %s · epoch %s' "$o_state" "${o_build:-$unknown}" "${o_pid:-$unknown}" "${o_boot:-$unknown}" "${o_birth:-$unknown}" "${o_epoch:-$unknown}")"
        else
          ui_info "$(t 'No live tracking owner.')"
        fi ;;
      checkpoint)
        ai_owner_note owner owned owned "" "" "" "${path#-}"
        ui_warn "$AI_OWNER_NOTE" ;;
      committed) ui_warn "$(t 'Files committed under .loomy/logs (%s): %s' "$path" "$detail")" "$(t 'runtime files belong outside Git')" ;;
      index)
        if [[ "$path" == timeout ]]; then ui_warn "$(t 'Git is not answering')" "$(t 'run git status here, then loomy doctor again')"
        else ui_warn "$(t 'Git cannot read this index')" "$(t 'run git status here, fix what it reports, then loomy doctor again')"; fi ;;
      shipped)
        if [[ "$path" == "-" ]]; then ui_warn ".loomy/logs" "$(t 'a tracked file is shipped with this clone')"
        else ui_warn "$path" "$(t 'tracked by Git (shipped with this clone)')"
        fi
        if (( FIX )); then
          # Only what the gate itself reports leaves the index (raw paths as argv, files stay on disk).
          fix_out="$(perl "$SCRIPT_DIR/lib/tracked-fix.pl" "$ROOT" 2>/dev/null </dev/null)" || true
          IFS=$'\t' read -r fix_kind fix_n fix_names fix_q <<<"$fix_out"
          case "$fix_kind" in
            removed)
              if [[ -n "${fix_q:-}" && "$fix_q" != "-" ]]; then
                ui_ok "$(t '%s tracked runtime file(s) removed from the Git index' "$fix_n")" "${fix_names:+$fix_names · }$(t 'copies kept in %s · commit, then reopen live tracking' "$fix_q")"
              else
                ui_ok "$(t '%s tracked runtime file(s) removed from the Git index' "$fix_n")" "${fix_names:+$fix_names · }$(t 'files stay on disk; commit, then reopen live tracking')"
              fi ;;
            none) ui_info "$(t 'No tracked runtime file left.')" ;;
            error) FIX_REFUSED=1
              if [[ "$fix_n" == gitlink ]]; then ui_warn "$(t '%s is a Git submodule' "${fix_names:-.loomy/logs}")" "$(t 'delete it, then run loomy doctor --fix')"
              elif [[ "$fix_n" == quarantine ]]; then
                fix_state="$(loomy_xdg_base state)" && fix_state="$(_privacy_cpl esc "$fix_state")" || fix_state=""
                if [[ -n "$fix_state" ]]; then ui_warn "$(t 'Could not move the shipped files out of the project')" "$(t 'check %s is writable and private, then loomy doctor --fix again' "$fix_state")"
                else ui_warn "$(t 'Could not move the shipped files out of the project')" "$(t 'set HOME or XDG_STATE_HOME, then loomy doctor --fix again')"; fi
              else ui_warn "$(t 'Could not remove them from the Git index')" "$(t 'run git status here, then loomy doctor --fix again')"; fi ;;
            *) ui_warn "$(t 'Could not remove them from the Git index')" "$(t 'run git status here, then loomy doctor --fix again')" ;;
          esac
        else
          ui_info "$(t "fix: %s" "loomy doctor --fix")  ($(t "git rm --cached, files kept on disk"))"
        fi ;;
      symlink) ui_warn "$path" "$(t 'symlink: live tracking disabled for this source')" ;;
      bounds) ui_warn "$path" "$(t 'tracking file exceeds its bound (%s bytes)' "$detail")" ;;
      quarantine) ui_info "$(t 'damaged tracking checkpoints (files / bytes): %s' "$detail")" ;;
      error) ui_warn "$(t 'Recent watch error')" "$detail" ;;
    esac
  done < <(perl "$SCRIPT_DIR/lib/watch-health.pl" "$ROOT" "${CODEX_HOME:-$HOME/.codex}" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" 2>/dev/null)
}
loomy_doctor_tracking

# All readiness decisions come from H1's exact catalog; command text stays private.
DOCTOR_HOOKS_RETRY=0; DOCTOR_HOOKS_DONE=()
loomy_doctor_hooks() {
  local provider="$1" label file facts rows kind event state ready=0 code="" issues="" amb=0 other=0
  if [[ "$provider" == claude ]]; then
    label="$(t "Claude Code hooks")"; file=".claude/settings.json"
  else
    label="$(t "Codex hooks")"; file=".codex/hooks.json"
  fi
  facts="$(loomy_hooks_inspect "$ROOT" "$provider" 2>/dev/null)" || true
  if ! rows="$(printf '%s' "$facts" | perl -MJSON::PP -e '
    local $/; my $r=eval {decode_json(<STDIN>)};
    exit 1 unless ref($r) eq "HASH";
    unless ($r->{ok}) {
      my $code=$r->{code}//"operation_failed";
      $code="operation_failed" unless $code =~ /\A[a-z_]+\z/;
      print "error\t$code\n"; exit;
    }
    my $f=$r->{facts}; exit 1 unless ref($f) eq "HASH" && ref($f->{slots}) eq "ARRAY";
    print "ready\t",($f->{ready} ? 1 : 0),"\n";
    for my $s (@{$f->{slots}}, $f->{status_line} ? ($f->{status_line}) : ()) {
      next if $s->{owned} && !$s->{ambiguous};
      next if !exists($s->{event}) && $s->{state} eq "custom" && !$s->{ambiguous};
      my $event=$s->{event}//"statusLine"; my $state=$s->{state}//"invalid";
      exit 1 unless $event =~ /\A[A-Za-z]+\z/ && $state =~ /\A(?:shell|native|mixed|custom|missing|invalid|ambiguous)\z/;
      print "slot\t$event\t$state\n";
    }
  ' 2>/dev/null)"; then
    code="operation_failed"
  else
    while IFS=$'\t' read -r kind event state; do
      case "$kind" in
        ready) ready="$event" ;;
        error) code="$event" ;;
        slot) issues="${issues:+$issues, }$event ($(t "$state"))"
              if [[ "$state" == ambiguous ]]; then amb=1; else other=1; fi ;;
      esac
    done <<<"$rows"
  fi
  if [[ -n "$code" ]]; then
    case "$code" in
      unsafe_project|unsafe_parent)
        state="$(t 'Hook settings are unsafe; check ownership, directory permissions and symlinks.')" ;;
      invalid_settings)
        state="$(t 'Invalid hook settings; fix the JSON object before retrying.')" ;;
      unsupported_number)
        state="$(t 'Hook settings contain unsupported JSON numbers; edit them before retrying.')" ;;
      *) state="$(t 'Hook settings could not be inspected; run loomy hooks status.')" ;;
    esac
    ui_warn "$label" "$file · $state"
    ui_info "$(t "fix: %s" "loomy hooks status")"
  elif [[ "$ready" != 1 ]]; then
    # --fix repairs what Loomy owns before reporting, so a fixed provider shows no stale gap or fix line.
    if (( FIX && other && ! DOCTOR_HOOKS_RETRY )) && _lp_hooks_repair "$ROOT" "$provider" 2>/dev/null; then
      DOCTOR_HOOKS_RETRY=1
      if loomy_doctor_hooks "$provider"; then DOCTOR_HOOKS_RETRY=0; DOCTOR_HOOKS_DONE+=("hooks: $file"); return 0; fi
      DOCTOR_HOOKS_RETRY=0
      return 1
    fi
    ui_warn "$(t 'Loomy hooks need attention in %s' "$file")" "$issues"
    # Repair keeps conflicting registrations: an ambiguous event can only be resolved by editing the file.
    if (( amb )); then ui_info "$(t 'fix: edit the conflicting events in %s by hand (loomy hooks status lists them)' "$file")"; fi
    if (( other || ! amb )); then ui_info "$(t "fix: %s" "loomy hooks repair")"; fi
  else
    if [[ "$provider" == claude ]]; then ui_ok "$label" "$(t "in .claude/settings.json")"
    else ui_ok "$label" "$(t "in .codex/hooks.json")"; fi
    return 0
  fi
  missing_ideal "$label"; p_gaps=$(( p_gaps + 1 ))
  return 1
}

# Read policy/health without _context so that the unsafe-directory cause stays visible. Reuse its
# directory/file checks and closed parser; never create identities, locks or stores (effective_policy
# derives the project identity without storing it), and never read label/result bodies for diagnostics.
loomy_doctor_content() {
  local facts state path journal labels results generation health
  ui_section "$(t 'CONTENT POLICY')" "$(t 'stored project grants')"
  if ! facts="$(perl -e '
    use strict; use warnings;
    require $ARGV[0];
    my $root=Cwd::abs_path($ARGV[1]) // die "content project unavailable\n";
    my $path="$root/.loomy/logs/content-policy.conf";
    my ($state,$policy,$health)=("default",Loomy::ContentPolicy::defaults(),"ok");
    my $ok=eval {
      die "unsafe content project\n" if $root =~ /[\x00-\x1f\x7f]/;
      if (-l "$root/.loomy") {
        $root=Loomy::ContentPolicy::_shared_owner($root,".loomy");
      } elsif (-l "$root/.loomy/logs") {
        Loomy::ContentPolicy::_dir("$root/.loomy");
        $root=Loomy::ContentPolicy::_shared_owner($root,".loomy/logs");
      }
      die "unsafe content project\n" if $root =~ /[\x00-\x1f\x7f]/;
      $path="$root/.loomy/logs/content-policy.conf";
      if (lstat("$root/.loomy")) {
        my ($loomy,$ls)=Loomy::ContentPolicy::_dir("$root/.loomy");
        chdir $loomy or die "content directory unavailable\n";
        if (lstat("logs")) {
          my ($logs,$ds)=Loomy::ContentPolicy::_dir("logs","$root/.loomy/logs");
          chdir $logs or die "content directory unavailable\n";
          my $stored=Loomy::ContentPolicy::_stored({logs=>$logs,root=>$root});
          ($state,$policy)=@{$stored}{qw(source policy)}; $state="gated" if $stored->{gated}; $state="unverified" if $stored->{unverified};   # grants ignored while the logs are tracked
          $health=eval {
            my ($raw)=Loomy::ContentPolicy::_read("display-context-full",128);
            defined($raw) ? "full" : "ok";
          } // "unavailable";
          Loomy::ContentPolicy::_assert_context({root=>$root,ls=>$ls,ds=>$ds});
        }
      }
      1;
    };
    unless ($ok) {
      # An unsafe directory is the cause, not the policy file: report the directory.
      my ($unsafe)=$@ =~ /\Aunsafe directory: (.+) \(group\/world writable\)\n\z/s;
      ($state,$policy,$health)=(defined($unsafe) ? "unsafe" : "invalid",Loomy::ContentPolicy::defaults(),"unavailable");
      $path=$unsafe if defined $unsafe;
    }
    if (my $bad=Loomy::PolicyRecord::unsafe_base()) { ($state,$policy,$path)=("unsafe",Loomy::ContentPolicy::defaults(),$bad) }   # the consent record folder is not private: no policy is trusted
    my $display=Loomy::ContentPolicy::display_path($path);
    $display=Loomy::ContentPolicy::_encode_utf8($display) if utf8::is_utf8($display);
    print join("\t",$state,$display,@{$policy}{qw(journal_content label_sources private_results policy_generation)},$health),"\n";
  ' "$SCRIPT_DIR/lib/content-policy.pl" "$ROOT" 2>/dev/null)"; then
    ui_warn "$(t 'Content policy health unavailable')"
    missing_ideal "$(t 'Content policy health')"
    return 0
  fi
  IFS=$'\t' read -r state path journal labels results generation health <<<"$facts"
  case "$state" in
    project) ui_ok "$(t 'Content policy valid')" "$path" ;;
    default) ui_info "$(t 'No content policy file; structural defaults apply: %s' "$path")" ;;
    unverified) ui_warn "$(t 'Policy file not written by Loomy on this machine: ignored')" "$(t 'run loomy privacy labels recommended')" ;;
    gated) ui_warn "$(t 'Stored grants ignored: task history is tracked by Git')" "$(t 'run loomy doctor --fix')" ;;
    invalid)
      ui_warn "$(t 'Invalid content policy')" "$path"
      missing_ideal "$(t 'Content policy health')"
      ;;
    unsafe)
      ui_warn "$(t 'Unsafe content directory (group or world writable)')" "$path"
      ui_info "$(t 'Fix: chmod g-w,o-w %s (it must belong to you and not be group or world writable)' "$(ui_shell_quote "$path")")"
      missing_ideal "$(t 'Content policy health')"
      ;;
  esac
  case "$journal" in
    structural) journal="$(t 'structure only')" ;;
    legacy-excerpts) journal="$(t 'legacy excerpts (project scope)')" ;;
  esac
  [[ "$labels" != none ]] || labels="$(t 'none selected')"
  if [[ "$state" == invalid || "$state" == unsafe || "$state" == gated || "$state" == unverified ]]; then
    ui_info "$(t 'Safe defaults — journal: %s · label sources: %s · private results: %s' "$journal" "$labels" "$(t "$results")")"
  else
    ui_info "$(t 'Stored grants — journal: %s · label sources: %s · private results: %s' "$journal" "$labels" "$(t "$results")")"
    [[ "$state" != project ]] || ui_info "$(t 'Policy source: %s · scope: project · generation: %s' "$(t 'project policy file')" "$generation")"
  fi
  case "$health" in
    full)
      ui_warn "$(t 'Label store full')" "$(t 'display context full; label not saved')"
      missing_ideal "$(t 'Label store full')"
      ;;
    unavailable)
      ui_warn "$(t 'Label store health unavailable')" "${path%/*}/display-context-full"
      missing_ideal "$(t 'Label store health')"
      ;;
  esac
}
# Only inside a Loomy project: elsewhere the section would show a policy path that does not exist.
if [[ -d "$ROOT/.loomy" ]]; then loomy_doctor_content; fi

# The user-level folders for consent, companion, cache and quarantine records: an absolute XDG value or an absolute HOME only.
# Silent when every base is usable.
loomy_doctor_folders() {
  local rows kind cause dir var
  rows="$(privacy_xdg_problems 2>/dev/null || true)"
  [[ -n "$rows" ]] || return 0
  ui_section "$(t 'USER FOLDERS')" "$(t 'where consent, companion, cache and quarantine records are kept')"
  while IFS=$'\t' read -r kind cause dir; do
    [[ -n "$kind" ]] || continue
    var="XDG_$(printf '%s' "$kind" | tr '[:lower:]' '[:upper:]')_HOME"
    if [[ "$cause" == none ]]; then
      ui_warn "$(t 'No absolute folder for %s: records are not saved' "$var")" "$(t 'set HOME to an absolute path, or %s to an absolute path' "$var")"
    elif [[ "$cause" == file ]]; then
      ui_warn "$(t 'Record file not usable (linked, not yours, writable or too large)')" "$dir"
      ui_info "$(t 'Fix: move it aside, then run loomy privacy adopt again')"
    else
      ui_warn "$(t 'Unsafe content directory (group or world writable)')" "$dir"
      ui_info "$(t 'Fix: chmod g-w,o-w %s (it must belong to you and not be group or world writable)' "$(ui_shell_quote "$dir")")"
    fi
  done <<<"$rows"
}
loomy_doctor_folders

# ---------------------------------------------------------------- CLI IA
ui_section "$(t "AI CLIS")" "$(t "at least one required; ideal: both, for hybrid mode")"
HAS_C=0; HAS_X=0
if ai_has_claude; then
  ui_wait "$(t "Checking Claude Code")"; v="$(ai_claude_version)"; ui_wait_end
  # Several copies in the PATH: the first one runs, whatever the others are (a frequent cause of "the update changed nothing").
  n_c="$(ai_tool_paths claude | wc -l | tr -d ' ')"
  if (( n_c > 1 )); then
    ui_info "$(t "%s copies of claude in the PATH, the first one runs: %s" "$n_c" "$(ai_tool_paths claude | while IFS= read -r p; do printf '%s (%s, %s) ' "${p/#$HOME/~}" "$(ai_tool_method claude "$p")" "$(ai_tool_version_of claude "$p")"; done)")"
  fi
  if ai_version_ge "${v:-0.0.0}" "$AI_MIN_CLAUDE_VERSION"; then
    HAS_C=1; ui_ok "claude $v" "Claude Code · $(command -v claude | sed "s|^$HOME|~|")"
  else
    ui_warn "claude $v" "$(t "too old for %s (≥ %s)" "$AI_MIN_CLAUDE_FOR" "$AI_MIN_CLAUDE_VERSION")"
    HAS_C=1
    if (( FIX )) && ai_repair_tool claude; then ui_ok "claude $(ai_tool_state claude | cut -d' ' -f2)" "$(t "repaired")"
    else (( FIX )) || ui_info "$(t "fix: %s" "loomy doctor --fix")"; missing_ideal "$(t "Claude Code up to date")"; fi
  fi
else
  ui_warn "claude" "$(t "Claude Code missing: %s lead agent and hybrid mode unavailable" "$AI_MODEL_CLAUDE_TOP")"
  install_hint "curl -fsSL https://claude.ai/install.sh | bash" "brew install --cask claude-code" "claude  ($(t "log in on first launch"))"
  if (( FIX )) && ai_repair_tool claude; then
    ui_ok "claude $(ai_tool_state claude | cut -d' ' -f2)" "$(t "installed; run claude once to log in")"
  else
    missing_ideal "Claude Code"
  fi
fi

CODEX_BIN="$(ai_codex_bin || true)"
if [[ -n "$CODEX_BIN" ]]; then
  ui_wait "$(t "Checking Codex")"; v="$(ai_codex_version)"; ui_wait_end
  cpath="$(command -v codex 2>/dev/null || true)"
  if [[ -n "$cpath" ]] && _ai_wrapper_ok "$cpath"; then
    ui_ok "codex ${v:-?}" "Codex CLI · $(printf '%s' "$CODEX_BIN" | sed "s|^$HOME|~|")"
  else
    # A ~/.local/bin/codex script pointing to a bundled CLI that moved (desktop app update): Loomy uses the new one,
    # the codex command typed in a terminal is broken until the script is rewritten.
    if [[ -n "$cpath" ]]; then ui_warn "codex ${v:-?}" "$(t "%s points to a Codex CLI that no longer exists (desktop app updated); Loomy uses %s" "$(printf '%s' "$cpath" | sed "s|^$HOME|~|")" "$(printf '%s' "$CODEX_BIN" | sed "s|^$HOME|~|")")"
    else ui_warn "codex ${v:-?}" "$(t "found in %s but not in the PATH" "$CODEX_BIN")"; fi
    mkdir -p "$HOME/.local/bin"
    # A small script, not a link: the shipped CLI looks for its helper programs next to the path it is called by.
    if [[ -z "$cpath" || "$cpath" == "$HOME/.local/bin/codex" ]] && offer_fix "$(t "Make the Codex CLI reachable (small ~/.local/bin/codex script)?")" \
         sh -c 'printf "#!/bin/sh\nexec \"%s\" \"\$@\"\n" "$1" > "$HOME/.local/bin/codex" && chmod +x "$HOME/.local/bin/codex"' _ "$CODEX_BIN"; then
      case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) ui_warn "$(t "%s not in the PATH" "$HOME/.local/bin")" "$(t "add:") export PATH=\"\$HOME/.local/bin:\$PATH\"" ;; esac
    fi
  fi
  HAS_X=1
  if [[ -n "$v" ]] && ! ai_version_ge "$v" "$AI_MIN_CODEX_VERSION"; then
    ui_warn "codex $v" "$(t "older than the validated version (%s)" "$AI_MIN_CODEX_VERSION")"
    if (( FIX )) && ai_repair_tool codex; then ui_ok "codex $(ai_tool_state codex | cut -d' ' -f2)" "$(t "repaired")"
    else (( FIX )) || ui_info "$(t "fix: %s" "loomy doctor --fix")"; missing_ideal "$(t "Codex up to date")"; fi
  fi
  if [[ ! -f "$HOME/.codex/auth.json" ]]; then
    ui_warn "codex" "$(t "not logged in — run: codex login")"; missing_ideal "$(t "Codex logged in")"
  fi
  cache="$HOME/.codex/models_cache.json"
  if [[ -f "$cache" ]]; then
    miss=""
    for m in "$AI_MODEL_CODEX_TOP" "$AI_MODEL_CODEX_MID" "$AI_MODEL_CODEX_FAST"; do
      grep -q "\"$m\"" "$cache" || miss="${miss:+$miss, }$m"
    done
    if [[ -z "$miss" ]]; then ui_ok "$(t "Codex models")" "$(t "%s available" "$AI_MODEL_CODEX_TOP, $AI_MODEL_CODEX_MID, $AI_MODEL_CODEX_FAST")"
    else ui_warn "$(t "Codex models")" "$(t "missing from the local catalog: %s (plan, region or CLI to update)" "$miss")"; missing_ideal "$(t "Codex models")"; fi
  fi
else
  ui_warn "codex" "$(t "Codex CLI missing: %s executor and hybrid mode unavailable" "$AI_MODEL_CODEX_FAST")"
  install_hint "curl -fsSL https://chatgpt.com/codex/install.sh | sh" "brew install --cask codex  ·  npm install -g @openai/codex" "codex  ($(t "log in on first launch"))"
  if (( FIX )) && ai_repair_tool codex; then
    ui_ok "codex $(ai_tool_state codex | cut -d' ' -f2)" "$(t "installed; run codex once to log in")"
  else
    missing_ideal "Codex CLI"
  fi
fi

if (( ! HAS_C && ! HAS_X )); then
  ui_err "$(t "No AI CLI")" "$(t "install Claude Code or Codex (minimum required)")"; MIN_OK=0
fi

# ---------------------------------------------------------------- confort
ui_section "$(t "COMFORT")" "$(t "optional")"
# GitHub: gh installed and logged in (to create the project repositories, send feedback). Optional.
# With --fix, both steps run one after the other.
if ! command -v gh >/dev/null 2>&1; then
  ui_warn "$(t "gh missing")" "$(t "useful to create the project's GitHub repository and send feedback")"
  if command -v brew >/dev/null 2>&1 && offer_fix "$(t "Install gh (brew install gh)?")" ui_external brew install gh; then :; else missing_ideal "gh"; fi
fi
if command -v gh >/dev/null 2>&1; then
  ui_wait "$(t "GitHub login (gh)")"; gh_ok=0; gh auth status >/dev/null 2>&1 && gh_ok=1; ui_wait_end
  if (( ! gh_ok )); then
    ui_warn "gh" "$(t "not logged in to GitHub")"
    offer_fix "$(t "Log in to GitHub now (gh auth login)?")" ui_external gh auth login && gh auth status >/dev/null 2>&1 && gh_ok=1
  fi
  if (( gh_ok )); then ui_ok "gh" "$(t "logged in to GitHub")"; else missing_ideal "$(t "gh logged in")"; fi
fi
if command -v pbcopy >/dev/null 2>&1 || command -v wl-copy >/dev/null 2>&1 || command -v xclip >/dev/null 2>&1; then
  ui_ok "$(t "clipboard")" "$(t "automatic copy of the start prompt")"
else
  ui_info "$(t "clipboard unavailable (wl-copy or xclip on Linux)")"
fi

# ---------------------------------------------------------------- preferences
ui_section "$(t "PREFERENCES")" "$(t "loomy config")"
for fam in claude codex; do
  name="$(t "Claude plan")"; [[ "$fam" == "codex" ]] && name="$(t "Codex plan")"
  plan="$(loomy_config_get "plan_$fam" "")"
  if [[ -z "$plan" ]]; then ui_kv "$name" "$(t "not set") (loomy config set plan_$fam …)"
  else ui_kv "$name" "$(ai_plan_label "$fam" "$plan")${plan:+ $(p="$(loomy_plan_monthly "$fam")"; [[ -n "$p" ]] && echo "· $p \$/$(t "month")")}"; fi
done

# ---------------------------------------------------------------- routage
ai_detect_env "$ROOT"
# Advisor (Claude Code's advisor tool): it needs feature-flag fetching, which some variables turn off silently.
if (( HAS_C )); then
  ai_resolve lead "$AI_ENV" "$AI_PROFILE"
  adv="$(ai_advisor_for "$R_MODEL" "$AI_PROFILE")"
  if [[ -n "$adv" ]]; then
    blk=""; for vname in DISABLE_TELEMETRY CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC; do [[ -n "${!vname:-}" ]] && blk="${blk:+$blk, }$vname"; done
    if [[ -n "$blk" ]]; then ui_warn "$(t "advisor %s" "$adv")" "$(t "stays off: %s set (it blocks the feature flags the advisor needs)" "$blk")"
    else ui_ok "$(t "advisor %s" "$adv")" "$(t "for the %s lead agent (loomy config set advisor off to turn it off)" "$R_MODEL")"; fi
  fi
fi
ui_section "$(t "CATALOG")" "$(t "models and prices")"
cat_ep="$(ai_ts_epoch "${AI_CATALOG_DATE}T00:00:00Z")"; age=""
[[ -n "$cat_ep" ]] && age=$(( ( $(date +%s) - cat_ep ) / 86400 ))
if [[ -n "$age" ]] && (( age > 60 )); then ui_warn "$(t "catalog from %s" "$AI_CATALOG_DATE") ($(t "$AI_CATALOG_SOURCE"))" "$(t "it's %s days old: loomy update --catalog" "$age")"
else ui_ok "$(t "catalog from %s" "$AI_CATALOG_DATE")" "$(t "$AI_CATALOG_SOURCE")"; fi
newcat="$(bash "$SCRIPT_DIR/loomy-catalog-check.sh" 2>/dev/null || true)"
[[ -n "$newcat" ]] && ui_warn "$(t "catalog from %s published" "$newcat")" "$(t "loomy update --catalog")"
ko="$(awk -F'[=:]' '$2 == "ko" {print $1}' "$(ai_models_state_file)" 2>/dev/null | paste -sd ',' - || true)"
if [[ -n "$ko" ]]; then
  reset="$(awk -F'[=:]' '$2 == "ko" && $3 > last {last=$3} END {print last+3600}' "$(ai_models_state_file)")"
  ui_warn "$(t "Provider model unavailable: %s" "$ko")" "$(t "other provider or pause; recheck within one hour") · $(t "until %s (epoch %s)" "$(_ai_reset_label "$reset")" "$reset")"
fi

ui_section "$(t "ROUTING")"
ui_ok "$(ai_env_label "$AI_ENV")" "$(t "%s profile" "$(ai_profile_label "$AI_PROFILE")")"
[[ -n "$AI_ENV_NOTE" ]] && ui_warn "$(t "Fallback")" "$AI_ENV_NOTE"
ai_resolve lead "$AI_ENV" "$AI_PROFILE"
ui_info "$(t "lead agent: %s (%s) · details: loomy route" "$R_MODEL" "$R_EFFORT")"

# ---------------------------------------------------------------- project
# A Loomy project whose setup is unfinished (bootstrap abandoned, subagents never generated, hooks missing) works
# silently wrong: the lead agent does the roles' work itself. Each gap is a warning with its fix, and keeps the
# summary from saying "ideal". Not in the questionnaire (--compact): the project is being created there.
if (( ! COMPACT )) && [[ -f "$ROOT/.loomy/brief.md" ]]; then
  ui_section "$(t "PROJECT")" "$(t "setup of %s" "$(_ai_brief_get "$ROOT/.loomy/brief.md" name)")"
  p_gaps=0
  p_phase="$(sed -n 's/^phase=//p' "$ROOT/.loomy/state" 2>/dev/null | head -1 || true)"
  p_since="$(sed -n 's/^updated=//p' "$ROOT/.loomy/state" 2>/dev/null | head -1 || true)"
  p_pending=0; grep -q 'BOOTSTRAP_PENDING' "$ROOT/START.md" 2>/dev/null && p_pending=1
  p_unfinished=0
  if [[ -n "$p_phase" && "$p_phase" != "done" ]] || (( p_pending )); then p_unfinished=1; fi
  if (( p_unfinished )); then
    ui_warn "$(t "bootstrap unfinished")" "$(t "START.md still pending (phase: %s%s)" "${p_phase:-?}" "${p_since:+, $(t "since %s" "$p_since")}")"
    ui_info "$(t "fix: %s" "loomy start")  ($(t "or archive START.md in .loomy/docs/bootstrap/ if the setup is in fact complete"))"
    missing_ideal "$(t "bootstrap finished")"; p_gaps=$(( p_gaps + 1 ))
  else
    ui_ok "$(t "bootstrap finished")" "$(t "START.md archived")"
  fi
  if [[ ! -d "$ROOT/.loomy/docs" && ! -d "$ROOT/.ai" ]]; then
    ui_warn "$(t ".loomy/docs/ folder missing")" "$(t "created by the bootstrap: routing, workflow and orchestration rules")"
    ui_info "$(t "fix: %s" "loomy start")"
    missing_ideal ".loomy/docs/"; p_gaps=$(( p_gaps + 1 ))
  else
    ui_ok ".loomy/docs/" "$(t "present")"
  fi
  if [[ "$(privacy_mode "$ROOT")" == "private" ]] && privacy_companion_present "$ROOT"; then
    if privacy_companion_ready "$ROOT"; then ui_ok ".loomy/ai.git" "$(t "private history verified")"
    else
      ui_warn "$(t "Private history not verified · run loomy privacy adopt")" "$(t "not synced automatically until then")"
      ui_info "$(t "fix: %s" "loomy privacy adopt")"
      [[ "$(privacy_companion_why "$ROOT")" != tracked ]] || ui_info "$(t "the project tracks .loomy/ai.git: untrack it (git rm -r --cached .loomy/ai.git), then run loomy privacy adopt")"
    fi
  fi
  p_lead="${AI_LEAD:-${AI_ENV#hybrid-}}"
  if [[ "$p_lead" == "claude" ]]; then
    # Subagents of the roles the routing keeps on Claude (the same ones loomy-route.sh claude-agents generates).
    p_tpl="$ROOT/.loomy/templates/claude-agents"; [[ -d "$p_tpl" ]] || p_tpl="$SCRIPT_DIR/../templates/claude-agents"
    p_miss=""
    for r in $AI_ROLES; do
      [[ "$r" == "lead" ]] && continue
      ai_resolve "$r" "$AI_ENV" "$AI_PROFILE"
      [[ "$R_FAMILY" == "claude" && -f "$p_tpl/$r.md" ]] || continue
      [[ -f "$ROOT/.claude/agents/$r.md" ]] || p_miss="${p_miss:+$p_miss, }$r"
    done
    if [[ -n "$p_miss" ]]; then
      ui_warn "$(t "subagents missing in .claude/agents/")" "$p_miss"
      ui_info "$(t "fix: %s" ".loomy/scripts/loomy-route.sh claude-agents")"
      missing_ideal "$(t "Claude subagents")"; p_gaps=$(( p_gaps + 1 ))
    else
      ui_ok "$(t "Claude subagents")" "$(t "every routed role has its .claude/agents/ file")"
    fi
  fi
  # Only the providers the project uses (registration file present, or work routed to them).
  for p_prov in claude codex; do
    if loomy_hooks_provider_in_use "$ROOT" "$p_prov"; then loomy_doctor_hooks "$p_prov" || true; fi
  done
  # Orchestration rule where the agents read it (managed block, kept by Loomy).
  if [[ -f "$ROOT/AGENTS.md" || -f "$ROOT/CLAUDE.md" ]]; then
    if grep -qs '<!-- loomy:orchestration:start' "$ROOT/AGENTS.md" "$ROOT/CLAUDE.md"; then ui_ok "$(t "orchestration rule")" "AGENTS.md / CLAUDE.md"
    else ui_warn "$(t "orchestration rule missing")" "AGENTS.md / CLAUDE.md"; missing_ideal "$(t "orchestration rule")"; p_gaps=$(( p_gaps + 1 )); fi
  fi
  # History / work files tracked by Git (committed before the rule): reported, untracked only with --fix.
  # shellcheck source=lib/project.sh
  source "$SCRIPT_DIR/lib/project.sh"
  # Paths under .loomy/logs are runtime state, not history: tracked-fix.pl handles them (quarantine first, then untrack). Untracking
  # them here would leave shipped files in place and trusted when that quarantine fails.
  p_notlogs() { grep -v '^\.loomy/logs\(/\|$\)' || true; }
  p_tracked="$(loomy_history_tracked "$ROOT" | p_notlogs)"
  if [[ -n "$p_tracked" ]]; then
    p_tn="$(printf '%s\n' "$p_tracked" | grep -c . || true)"
    ui_warn "$(t "%s Loomy history file(s) tracked by Git" "$p_tn")" "$(printf '%s\n' "$p_tracked" | head -5 | paste -sd ' ' -)"
    if (( FIX )); then
      loomy_gitignore_sync "$ROOT"
      p_err=""
      # update-index --force-remove drops exactly the listed index entries: no work-tree read (no clean filter on a
      # stat-dirty file), NUL-separated paths from ls-files -z, works on entries modified in the work tree.
      p_err="$(loomy_history_tracked_z "$ROOT" | perl -0ne 'print unless m{\A\.loomy/logs(?:/|\z)}' | loomy_git -C "$ROOT" --literal-pathspecs update-index --force-remove -z --stdin 2>&1 >/dev/null | head -1)" || true
      p_left="$(loomy_history_tracked "$ROOT" | p_notlogs)"
      if [[ -z "$p_left" ]]; then
        ui_ok "$(t "history files untracked")" "$(t "they stay on disk and leave the repository at the next commit")"
      else
        ui_warn "$(t "%s Loomy history file(s) still tracked by Git" "$(printf '%s\n' "$p_left" | grep -c . || true)")" "$(printf '%s\n' "$p_left" | head -5 | paste -sd ' ' -)${p_err:+ · $p_err}"
      fi
    else
      ui_info "$(t "fix: %s" "loomy doctor --fix")  ($(t "git rm --cached, files kept on disk"))"
      missing_ideal "$(t "history files out of Git")"; p_gaps=$(( p_gaps + 1 ))
    fi
  fi
  # Private results need a project identity, which is only stored where Git cannot see it as an untracked file: name that
  # condition (only when a private-results grant is on) and what to change, instead of leaving results silently unkept.
  p_ret="$(perl "$SCRIPT_DIR/lib/content-policy.pl" retention "$ROOT" 2>/dev/null </dev/null)"
  if [[ "$p_ret" == "blocked "* ]]; then
    ui_warn "$(t "Private results not kept: .loomy/logs is not ignored by Git")" "$(t "no project identity can be stored yet")"
    if (( FIX )); then
      loomy_gitignore_sync "$ROOT"   # only the managed ignore block, not the whole project repair
      p_ret="$(perl "$SCRIPT_DIR/lib/content-policy.pl" retention "$ROOT" 2>/dev/null </dev/null)"
      if [[ "$p_ret" == "blocked "* ]]; then ui_warn "$(t "Still not ignored by Git")" "$(doctor_retention_why "${p_ret#blocked }")"
      else ui_ok "$(t "Private results can now be kept")" "$(t "managed ignore block written")"; fi
    else
      [[ "${p_ret#blocked }" == missing ]] || ui_info "$(doctor_retention_why "${p_ret#blocked }")"
      ui_info "$(t "fix: %s" "loomy doctor --fix")"; missing_ideal "$(t "private results kept")"
    fi
  fi
  # --fix: what Loomy owns is completed right away (routing documents, role subagents, orchestration rule).
  if (( FIX && (p_gaps || ${#DOCTOR_HOOKS_DONE[@]}) )); then
    # shellcheck source=lib/project.sh
    source "$SCRIPT_DIR/lib/project.sh"
    LP_DONE=()
    if (( p_gaps )); then loomy_project_repair "$ROOT" 2>/dev/null || true; fi
    if (( ${#DOCTOR_HOOKS_DONE[@]} )); then LP_DONE=("${DOCTOR_HOOKS_DONE[@]}" ${LP_DONE[@]+"${LP_DONE[@]}"}); fi
    if (( ${#LP_DONE[@]} )); then ui_ok "$(t "project completed")" "$(printf '%s · ' "${LP_DONE[@]}" | sed 's/ · $//')"; fi
  fi
fi

# ---------------------------------------------------------------- shell hook (offered once, never installed silently)
if (( FIX )) && ui_is_interactive && [[ -z "$(loomy_config_get shell_hook 2>/dev/null || true)" ]]; then
  UI_LABEL="$(t "Shell hook")"
  UI_DESCS=("$(t "In a Loomy project, claude or codex typed alone (the project's lead tool) goes through loomy start: the session and live tracking side by side, with the project context. Anything else runs the real command. Added to your shell's startup file, between markers.")" \
    "$(t "Nothing is changed; loomy shell-hook install adds it later.")")
  ui_choose "$(t "Always go through Loomy when you type claude or codex in a project?")" 1 "$(t "Yes, add the shell hook")" "$(t "No thanks")"
  if [[ "${UI_INDEX:-1}" == "0" ]]; then bash "$SCRIPT_DIR/loomy-shell-hook.sh" install
  else loomy_config_set shell_hook no 2>/dev/null || true; fi
fi

# ---------------------------------------------------------------- real test
if (( LIVE )); then
  ui_section "$(t "LIVE MODEL TEST")"
  ui_info "$(t "every catalog model for each installed CLI (one low-effort \"OK\" per model)")"
  # Models used by the current routing: a failure there is blocking, elsewhere it's a warning.
  routed=" "
  for r in $AI_ROLES; do ai_resolve "$r" "$AI_ENV" "$AI_PROFILE"; routed="$routed$R_FAMILY:$R_MODEL "; done
  # Every model of the current validated catalog chains; the result is remembered for this machine.
  keys=""
  for m in $AI_CHAIN_CLAUDE_TOP $AI_CHAIN_CLAUDE_MID $AI_CHAIN_CLAUDE_FAST; do keys="$keys claude:$m"; done
  for m in $AI_CHAIN_CODEX_TOP $AI_CHAIN_CODEX_MID $AI_CHAIN_CODEX_FAST; do keys="$keys codex:$m"; done
  keys="$(printf '%s\n' $keys | sort -u)"
  for key in $keys; do
    fam="${key%%:*}"; model="${key#*:}"
    if [[ "$fam" == "claude" ]]; then (( HAS_C )) || continue; else (( HAS_X )) || continue; fi
    ai_provider_saturated "$fam" && continue
    ui_wait "$(t "Testing %s" "$model")"
    ok=0; why=""
    if ai_model_probe "$fam" "$model"; then ok=1; ai_model_mark "$model" ok
    else
      why="$(t "no answer (connection, plan or model name)")"
      case "$(ai_model_error_class "$AI_PROBE_OUTPUT")" in
        model) ai_model_mark "$model" ko ;;
        saturated) ai_provider_refusal "$fam" "$AI_PROBE_OUTPUT"; ui_wait_end; continue ;;
      esac
    fi
    ui_wait_end
    case "$routed" in *" $key "*) used="$(t "used by this project")" ;; *) used="" ;; esac
    if (( ok )); then ui_ok "$model" "$(t "answers")${used:+ · $used}"
    elif [[ "${AI_PROBE_STATUS:-0}" == 124 ]]; then ui_warn "$model" "${why:-$(t "failed")} · $used"
    elif [[ -n "$used" ]]; then ui_err "$model" "${why:-$(t "failed")} · $used"; MIN_OK=0
    else ui_warn "$model" "${why:-$(t "failed")} · $(t "not used by the current routing")"; missing_ideal "$model"; fi
  done
fi

# One availability verdict per provider, including refusals observed by --live.
for fam in claude codex; do
  detail=""; state=""
  if ai_provider_saturated "$fam"; then
    reset="$(ai_provider_reset "$fam")"; other="$(ai_switch_family "$fam" strict)"
    state="$(t "PAUSED")"; [[ -z "$other" ]] || state="$(t "HANDOVER to %s" "$other")"
    detail="$(ai_provider_reason "$fam") · $(t "until %s (epoch %s)" "$(_ai_reset_label "$reset")" "$reset")"
  fi
  for tier in top mid fast; do
    _ai_ascii_upper "${fam}_${tier}"; key="$_AI_ASCII_UPPER"
    chain=""; selected=""
    eval "chain=\"\$AI_CHAIN_${key}\"; selected=\"\$AI_MODEL_${key}\""
    if [[ "$selected" != "${chain%% *}" ]]; then
      [[ -n "$state" ]] || state="$(t "DOWNGRADED")"
      detail="${detail:+$detail · }$tier: ${chain%% *} → $selected"
    fi
  done
  if [[ -n "$state" ]]; then ui_warn "$(t "Provider %s: %s" "$fam" "$state")" "$detail"; missing_ideal "$fam"; fi
done

# ---------------------------------------------------------------- bilan
ui_section "$(t "SUMMARY")"
# In the questionnaire (--compact), it closes the thread.
doctor_end() { (( COMPACT )) || ui_end "$1"; }
if (( MIN_OK )); then
  if [[ -z "$IDEAL_MISSING" ]]; then ui_ok "$(t "Ideal setup")" "$(t "everything is in place")"
  else ui_ok "$(t "Minimum met")" ""; ui_info "$(t "for the ideal: %s" "$IDEAL_MISSING")"; fi
  if (( LIVE )); then doctor_end "$(t "guided fixes: loomy doctor --fix")"
  else doctor_end "$(t "live model test: loomy doctor --live · guided fixes: loomy doctor --fix")"; fi
  exit "$FIX_REFUSED"
fi
ui_err "$(t "Minimum not met")" "$(t "fix the ✗ items above")"
doctor_end "$(t "guided fixes: loomy doctor --fix")"
exit 1
