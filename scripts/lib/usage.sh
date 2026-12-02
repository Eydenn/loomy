#!/usr/bin/env bash
# shellcheck disable=SC2034  # library sourced by other scripts
# Subscription quotas and usage display for Loomy. To be sourced. Bash 3.2 compatible.
#
# With a subscription (plan other than "api" in loomy config), a dollar cost means little: Loomy shows the share of the
# plan's quota in use instead, and tokens for each piece of work. With the API, the real cost stays.
#
# Where the quotas come from (no network, no credentials read):
#   Codex   the "rate_limits" events Codex writes into its own session logs (${CODEX_HOME:-~/.codex}/sessions)
#   Claude  the documented "rate_limits" field Claude Code gives the status line command; Loomy's status line
#           (scripts/loomy-statusline.sh) saves it to ${XDG_CONFIG_HOME:-~/.config}/loomy/claude-limits
# shellcheck source=xdg.sh
declare -F loomy_xdg_path >/dev/null 2>&1 || source "$(dirname "${BASH_SOURCE[0]}")/xdg.sh"
if ! declare -F t >/dev/null 2>&1; then source "$(dirname "${BASH_SOURCE[0]}")/i18n.sh"; fi
if ! declare -F loomy_plan >/dev/null 2>&1; then source "$(dirname "${BASH_SOURCE[0]}")/config.sh"; fi

# loomy_on_plan <claude|codex>: true when that tool is used through a subscription.
loomy_on_plan() { [[ "$(loomy_plan "$1")" != "api" ]]; }

ai_claude_limits_file() { loomy_xdg_path config "loomy/claude-limits"; }

# ai_quota <claude|codex>: one line per quota window still running: "<window_minutes> <used_percent> <resets_at epoch>",
# then possibly "reached <reason>" when the tool reports the limit as reached. Nothing when no reading exists yet.
ai_quota() {
  local now; now="$(date +%s)"
  case "$1" in
    claude)
      local f; f="$(ai_claude_limits_file)"
      [[ -f "$f" ]] || return 0
      awk -F= -v now="$now" '
        # Only whole numbers leave this reader: the file is data, and its numbers reach Bash arithmetic.
        /^(five_hour|seven_day)_pct=[0-9]+$/ { split($1, a, "_pct"); pct[a[1]] = $2 }
        /^(five_hour|seven_day)_reset=[0-9]+$/ { split($1, a, "_reset"); rst[a[1]] = $2 }
        END { if (("five_hour" in pct) && rst["five_hour"] > now) print 300, pct["five_hour"], rst["five_hour"]
              if (("seven_day" in pct) && rst["seven_day"] > now) print 10080, pct["seven_day"], rst["seven_day"] }' "$f"
      ;;
    codex)
      local dir="${CODEX_HOME:-$HOME/.codex}/sessions" f mt cache line
      [[ -d "$dir" ]] || return 0
      # Discovery has its own 15-second cache, including a negative result.
      cache="$(loomy_xdg_path config "loomy/codex-limits")"
      if [[ "${AI_QUOTA_READ_ONLY:-0}" != 1 ]]; then loomy_mkdir_private "${cache%/*}" 2>/dev/null || true; fi
      f="$(perl "${BASH_SOURCE[0]%/*}/quota-source.pl" "$dir" "$cache.source" "$now" "${AI_QUOTA_READ_ONLY:-0}" 2>/dev/null)"
      [[ -n "$f" ]] || return 0
      mt="${f%%$'\t'*}"; f="${f#*$'\t'}"
      if [[ "$(head -1 "$cache" 2>/dev/null)" == "$mt $f" ]]; then line="$(sed -n '2p' "$cache")"
      else
        # Only the end of the log: readings are frequent, logs can be large.
        line="$(tail -c 400000 "$f" 2>/dev/null | grep -o '"rate_limits":{[^{}]*\({[^{}]*}[^{}]*\)*}' | tail -1 || true)"
        if [[ "${AI_QUOTA_READ_ONLY:-0}" != 1 ]]; then
          loomy_mkdir_private "${cache%/*}" 2>/dev/null && printf '%s\n%s\n' "$mt $f" "$line" >"$cache" 2>/dev/null || true
        fi
      fi
      [[ -n "$line" ]] || return 0
      printf '%s\n' "$line" | awk -v now="$now" -v fresh="${mt%% *}" '
        function win(name,   s, w, p, r) {
          if (!match($0, "\"" name "\":\\{[^}]*\\}")) return
          s = substr($0, RSTART, RLENGTH)
          w = s; sub(/.*"window_minutes":/, "", w); sub(/[,}].*/, "", w)
          p = s; sub(/.*"used_percent":/, "", p); sub(/[,}].*/, "", p)
          r = s; sub(/.*"resets_at":/, "", r); sub(/[,}].*/, "", r)
          rst[name] = r + 0; if (r + 0 > 0) known_reset = 1
          if (r + 0 > now) active = 1
          if (r + 0 > now) printf "%d %d %d\n", w, p + 0, r }
        { win("primary"); win("secondary")
          if (match($0, /"rate_limit_reached_type":"[a-z_]+"/)) {
            reason=substr($0, RSTART + 27, RLENGTH - 28)
            if (rst[reason] > now || (reason != "primary" && reason != "secondary" && active) || (!known_reset && now-fresh < 300)) print "reached", reason } }'
      ;;
  esac
}

# _ai_window_label <minutes>: "5 h", "week", "N h" or "N d".
_ai_window_label() {
  case "$1" in
    300) t "5 h" ;; 10080) t "week" ;; 1440) t "day" ;;
    *) if (( $1 % 1440 == 0 )); then printf '%s d' "$(( $1 / 1440 ))"; else printf '%s h' "$(( $1 / 60 ))"; fi ;;
  esac
}

# _ai_reset_label <epoch>: local time today, otherwise weekday and time.
_ai_reset_label() {
  local now; now="$(date +%s)"
  local hm dow
  hm="$(date -r "$1" +%H:%M 2>/dev/null || date -d "@$1" +%H:%M)"
  if (( $1 - now < 86400 )); then printf '%s' "$hm"; return 0; fi
  # Weekday through the dictionary (the system locale may not match the interface language).
  dow="$(date -r "$1" +%u 2>/dev/null || date -d "@$1" +%u)"
  case "$dow" in 1) t "Mon" ;; 2) t "Tue" ;; 3) t "Wed" ;; 4) t "Thu" ;; 5) t "Fri" ;; 6) t "Sat" ;; *) t "Sun" ;; esac
  printf ' %s' "$hm"
}

# ai_quota_line <claude|codex>: "5 h 42 % (resets 14:30) · week 18 % (resets Mon 09:00)", coloured from 80 % on;
# empty when there is no reading yet.
ai_quota_line() {
  local out="" w p r c
  ai_quota "$1" | { while read -r w p r; do
    [[ -n "$w" ]] || continue
    if [[ "$w" == "reached" ]]; then out="${out:+$out · }${C_RED}$(t "limit reached (%s)" "$p")${C_RESET}"; continue; fi
    ai_uint w; ai_uint p; ai_uint r
    c=""; (( p >= 80 )) && c="$C_YELLOW"; (( p >= 95 )) && c="$C_RED"
    out="${out:+$out · }$(_ai_window_label "$w") ${c}${C_BOLD}${p} %${C_RESET} ${C_DIM}($(t "resets %s" "$(_ai_reset_label "$r")"))${C_RESET}"
  done
  printf '%s' "$out"; }
}

# ai_quota_max <claude|codex>: highest share in use across the running windows (empty without a reading).
ai_quota_max() { ai_quota "$1" | awk '$1 != "reached" { if ($2 > m) m = $2; seen = 1 } END { if (seen) print m + 0 }'; }

# ai_tokens_label <n>: 950, 12.3k, 4.1M.
ai_tokens_label() { awk -v n="${1:-0}" 'BEGIN { if (n >= 1e6) printf "%.1fM", n / 1e6; else if (n >= 1e3) printf "%.1fk", n / 1e3; else printf "%d", n }'; }

# ai_quota_hint <claude|codex>: why there is no reading yet.
ai_quota_hint() {
  case "$1" in
    claude) t "quota shown once a Claude Code session has answered in a Loomy project (status line)" ;;
    codex) t "quota shown once a Codex session has run on this machine" ;;
  esac
}

# ---------------------------------------------------------------- quota failover
# Close to the end of a subscription quota, work moves to the other tool when it is installed and has room left.
# Threshold: loomy config set quota_switch <percent> (95 by default), or "off" to never switch.

# ai_switch_threshold: the percentage from which a quota counts as nearly exhausted (empty when switching is off).
ai_switch_threshold() {
  local v; v="$(loomy_config_get quota_switch 2>/dev/null || true)"
  [[ "$v" == "off" ]] && return 0
  [[ "$v" =~ ^[0-9]+$ ]] && (( v >= 1 && v <= 100 )) || v=95
  echo "$v"
}

# Proactive lead relay keeps its configured threshold; it is not evidence for pausing a bridge.
ai_quota_saturated() {
  ai_provider_refused "$1" && return 0
  local th q; th="$(ai_switch_threshold)"
  [[ -n "$th" ]] || return 1
  loomy_on_plan "$1" || return 1
  q="$(ai_quota "$1")"; [[ -n "$q" ]] || return 1
  printf '%s\n' "$q" | awk -v th="$th" '$1 == "reached" || $2 + 0 >= th {hit=1} END {exit !hit}'
}

# Delegations may still serve at 95-99 percent: pause only on a refusal or exhausted quota.
ai_provider_saturated() {
  ai_provider_refused "$1" && return 0
  loomy_on_plan "$1" || return 1
  ai_quota "$1" | awk '$1 == "reached" || $2 + 0 >= 100 {hit=1} END {exit !hit}'
}

# ai_switch_family <claude|codex>: the tool to use instead when this one is saturated (installed, not saturated
# itself); empty otherwise.
ai_switch_family() {
  local other="codex" check=ai_quota_saturated; [[ "${2:-}" != strict ]] || check=ai_provider_saturated
  [[ "$1" == "codex" ]] && other="claude"
  "$check" "$1" || return 0
  if [[ "$other" == "claude" ]]; then ai_has_claude || return 0; else ai_has_codex || return 0; fi
  "$check" "$other" && return 0
  echo "$other"
}

# ai_quota_state <claude|codex>: "limit reached" or "N %" for messages.
ai_quota_state() {
  local q; q="$(ai_quota "$1")"
  if printf '%s\n' "$q" | grep -q '^reached'; then t "limit reached"; else printf '%s %%' "$(ai_quota_max "$1")"; fi
}

# Provider refusals outlive a bridge process; an absent reset means a five-minute estimated recheck.
ai_provider_state_file() { loomy_xdg_path config "loomy/$1-availability"; }
ai_provider_reset() {
  local now reset f
  now="$(date +%s)"; f="$(ai_provider_state_file "$1")"
  reset="$(ai_quota "$1" | awk '$1 != "reached" && $2 >= 100 && $3 > r {r=$3} END {if (r) print r}')"
  if [[ -f "$f" ]]; then
    local saved; saved="$(sed -n 's/^resume_at=\([0-9]*\)$/\1/p' "$f")"
    if [[ "$saved" =~ ^[0-9]+$ ]] && (( saved > now && saved > ${reset:-0} )); then reset="$saved"; fi
  fi
  echo "${reset:-$(( now + 300 ))}"
}
# Out of credits is not a timed reset: it needs the user (add credits, switch provider or model).
# An explicit reset time in the same message makes it a timed refusal instead.
ai_credits_error_stdin() {
  perl -e '
    my $text="";
    while (1) { my $n=sysread(STDIN,my $chunk,65536); die "error input unavailable\n" unless defined $n; last unless $n;
      $text.=substr($chunk,0,65536-length($text)) if length($text)<65536;
    }
    exit 1 if $text =~ /retry[_-]?after|resets?_(?:at|in)|resume_at|try again (?:at|in)\b|resets? (?:in|at)\b/i;
    exit 0 if $text =~ /workspace_member_credits_depleted|credits?[_ -]*(?:depleted|exhausted)|insufficient[_ -]*(?:credits?|quota)|exhausted (?:your|the) credits?|out of[ _-]*credits?|(?:run|ran) out of[ _-]*credits?|no (?:more |remaining )credits?|credit balance (?:is )?(?:too low|insufficient|exhausted)|insufficient[_ -]*(?:funds|balance)|payment[_ -]*required|billing[_ -]*(?:hard[_ -]*limit|issue|error|problem|details|required)|\b402\b.*(?:payment|billing|credit)/i;
    exit 1;
  '
}
ai_credits_error() { printf '%s' "$1" | ai_credits_error_stdin; }
ai_provider_refusal() {
  local f reset parsed now tmp
  f="$(ai_provider_state_file "$1")"; now="$(date +%s)"; reset="$(ai_provider_reset "$1")"
  # Prefer a known reset over an estimate, but never shorten an existing refusal.
  parsed="$(printf '%s' "$2" | perl -MTime::Local -e '
    my $now=shift; local $/; my $s=<STDIN>; my $epoch;
    if ($s =~ /(?:resets_at|reset_at|resume_at)["\s:=]+([0-9]{10})/i || $s =~ /\|([0-9]{10})(?:\D|$)/) { $epoch=$1 }
    elsif ($s =~ /(?:retry_after|retry-after|resets_in_seconds)["\s:=]+([0-9]+)/i) { $epoch=$now+$1 }
    elsif ($s =~ /\bin\s+(?=\d)(?:(\d+)\s+days?\s*)?(?:(\d+)\s+hours?\s*)?(?:(\d+)\s+minutes?)?/i && defined($1 // $2 // $3)) { $epoch=$now+($1//0)*86400+($2//0)*3600+($3//0)*60 }
    elsif ($s =~ /try again at\s+(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2}))?(Z|[+-]\d{2}:?\d{2})?)?/i) {
      my ($y,$mo,$d,$h,$mi,$sec,$zone)=($1,$2,$3,$4//0,$5//0,$6//0,$7//"");
      $epoch=eval {length($zone) ? timegm($sec,$mi,$h,$d,$mo-1,$y) : timelocal($sec,$mi,$h,$d,$mo-1,$y)};
      if (defined($epoch) && $zone =~ /([+-])(\d{2}):?(\d{2})/) { $epoch-=($1 eq "+" ? 1 : -1)*($2*3600+$3*60) }
    }
    elsif ($s =~ /(?:resets?|try again at)\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b/i) {
      my ($h,$m,$ap)=($1,$2//0,lc $3); my @t=localtime($now);
      if ($h>=1 && $h<=12 && $m<60) { $h=$h%12+($ap eq "pm" ? 12 : 0); $epoch=eval {timelocal(0,$m,$h,$t[3],$t[4],$t[5])}; $epoch+=86400 if defined($epoch) && $epoch<=$now }
    } elsif ($s =~ /(?:resets?|try again at)\s+(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+(\d{1,2})\b/i) {
      my ($mon,$day)=(lc $1,$2); my %mon=map { (qw(jan feb mar apr may jun jul aug sep oct nov dec))[$_]=>$_ } 0..11;
      my @t=localtime($now); $epoch=eval {timelocal(0,0,0,$day,$mon{$mon},$t[5])};
      $epoch=eval {timelocal(0,0,0,$day,$mon{$mon},$t[5]+1)} if defined($epoch) && $epoch<=$now;
    }
    print $epoch if defined($epoch) && $epoch>$now;
  ' "$now")"
  if [[ "$parsed" =~ ^[0-9]+$ ]]; then
    reset="$parsed"
    local known saved
    known="$(ai_quota "$1" | awk '$1 != "reached" && $2 >= 100 && $3 > r {r=$3} END {if (r) print r}')"
    saved="$(sed -n 's/^resume_at=\([0-9]*\)$/\1/p' "$f" 2>/dev/null || true)"
    [[ ! "$known" =~ ^[0-9]+$ ]] || { (( known <= reset )) || reset="$known"; }
    [[ ! "$saved" =~ ^[0-9]+$ ]] || { (( saved <= reset )) || reset="$saved"; }
  fi
  loomy_mkdir_private "${f%/*}" 2>/dev/null || return 0
  tmp="$(mktemp "$f.XXXXXX")" || return 0
  printf 'reason=provider refusal (quota, credits or rate limit)\nresume_at=%s\n' "$reset" >"$tmp"
  mv "$tmp" "$f"
}
ai_provider_refused() {
  local f reset; f="$(ai_provider_state_file "$1")"
  [[ -f "$f" ]] || return 1
  reset="$(sed -n 's/^resume_at=\([0-9]*\)$/\1/p' "$f")"
  [[ "$reset" =~ ^[0-9]+$ ]] && (( reset > $(date +%s) ))
}
ai_provider_reason() {
  if ai_provider_refused "$1"; then t "provider refusal (quota, credits or rate limit)"
  else ai_quota_state "$1"; fi
}

ai_bridge_stream() { perl "${BASH_SOURCE[0]%/*}/bridge-stream.pl" "$@"; }

# One dirty path is transient at a time. Persist only project-salted source IDs
# and digests, at most 8192 entries / 2 MiB; never raw path arrays.
ai_delegate_file_snapshot() {
  local mode="${1:-snapshot}"
  { if [[ "$mode" == changes ]]; then ai_bridge_stream read "$TMP" before-files || return 1; printf "\0"; fi
    loomy_git -C "$ROOT" status --porcelain=v1 -z --untracked-files=all
  } | perl -MJSON::PP -MDigest::SHA=sha256_hex -MEncode=decode -e '
    my ($lib,$root,$mode)=@ARGV; require $lib;
    my $p=Loomy::ContentPolicy::policy_snapshot($root);
    die "file snapshot identity unavailable\n" unless ($p->{identity_state}//"") eq "present";
    my (%files,$before); my ($buffer,$rename,$entries,$initial)=("",0,0,"");
    if ($mode eq "changes") {
      my $raw="";
      while (index($raw,"\0")<0) {my $n=sysread(STDIN,my $b,65536); die "file snapshot unavailable\n" unless $n;
        $raw.=$b; die "file snapshot oversized\n" if length($raw)>2162688}
      ($raw,$initial)=split /\0/,$raw,2;
      die "file snapshot oversized\n" if length($raw)>2097152;
      $before=decode_json($raw); die "invalid file snapshot\n" unless ref($before) eq "HASH";
      print "FILES:\n";
    }
    sub entry {
      my $entry=shift;
      if ($rename) {$rename=0; return}
      die "invalid dirty path\n" if length($entry)<4 || length($entry)>4100 || ++$entries>8192;
      my $status=substr($entry,0,2); my $path=substr($entry,3); $rename=1 if $status =~ /[RC]/;
      my $hash="missing";
      if (-l "$root/$path") {$hash=sha256_hex(readlink "$root/$path")}
      elsif (-f "$root/$path") {
        open my $h,"<","$root/$path" or die "dirty file unavailable\n"; binmode $h;
        my $sha=Digest::SHA->new(256);
        while (1) {my $n=sysread($h,my $b,65536); die "dirty file unavailable\n" unless defined $n; last unless $n; $sha->add($b)}
        close $h or die "dirty file unavailable\n"; $hash=$sha->hexdigest;
      }
      my $id=sha256_hex($p->{project_id}."\0".$path); my $digest=sha256_hex($status."\0".$hash);
      if ($mode eq "changes") {print "- ",encode_json(decode("UTF-8",$path)),"\n" if ($before->{$id}//"") ne $digest}
      else {$files{$id}=$digest}
    }
    while (1) {
      my ($n,$chunk);
      if (length($initial)) {$chunk=$initial; $initial=""; $n=length($chunk)}
      else {$n=sysread(STDIN,$chunk,65536)}
      die "dirty paths unavailable\n" unless defined $n; last unless $n;
      $buffer.=$chunk;
      while ((my $end=index($buffer,"\0"))>=0) {entry(substr($buffer,0,$end)); $buffer=substr($buffer,$end+1)}
      die "invalid dirty path\n" if length($buffer)>4100;
    }
    die "incomplete dirty paths\n" if length($buffer) || $rename;
    if ($mode ne "changes") {my $raw=encode_json(\%files); die "file snapshot oversized\n" if length($raw)>2097152; print $raw}
  ' "$LOOMY_CONTENT_POLICY_LIB" "$ROOT" "$mode"
}
ai_delegate_changed_files() {
  CHANGED=0
  [[ "${SNAPSHOT_READY:-0}" == 1 ]] || return 0
  ai_delegate_file_snapshot | ai_bridge_stream write "$TMP" after-files || return 1
  CHANGED="$( { ai_bridge_stream read "$TMP" before-files; printf '\0'; ai_bridge_stream read "$TMP" after-files; } | perl -MJSON::PP -e '
    my $raw="";
    while (1) {my $n=sysread(STDIN,my $b,65536); die "file snapshot unavailable\n" unless defined $n; last unless $n;
      die "file snapshots oversized\n" if length($raw)+$n>4194305; $raw.=$b}
    my @raw=split /\0/,$raw,-1; die "invalid file snapshots\n" unless @raw==2;
    my ($before,$after)=map {decode_json($_)} @raw;
    die "invalid file snapshots\n" unless ref($before) eq "HASH" && ref($after) eq "HASH";
    my %ids=(%$before,%$after); my $count=0;
    for (keys %ids) {die "invalid source fingerprint\n" unless /\A[0-9a-f]{64}\z/;
      $count++ if ($before->{$_}//"") ne ($after->{$_}//"")}
    print $count;
  ')" || return 1
}
ai_delegate_changed_file_text() {
  ai_delegate_file_snapshot changes
}

# The inherited open file description keeps the checked lock alive in this
# shell. The single Perl runner owns and reaps the provider group.
ai_delegate_scratch_start() {
  BRIDGE_FAMILY="$1"; TMP=""; SCRATCH_CLAIMED=0; CHILD_PID=""
  BRIDGE_ORIGINAL_TMPDIR_SET="${TMPDIR+x}"; BRIDGE_ORIGINAL_TMPDIR="${TMPDIR:-}"
  FINAL_WRITTEN=0; SNAPSHOT_READY=0; DELEGATE_CRITICAL=0; DELEGATE_PENDING=""
  # An inherited export attribute must not carry these into the provider: TMP would be the
  # scratch (Node falls back to it), TASK and PROMPT are task content.
  export -n TMP TASK PROMPT 2>/dev/null || true
  # The provider gets the user's own TMPDIR (when it had one) through the helper, never the scratch.
  if [[ -n "$BRIDGE_ORIGINAL_TMPDIR_SET" ]]; then export LOOMY_PROVIDER_TMPDIR="$BRIDGE_ORIGINAL_TMPDIR"
  else unset LOOMY_PROVIDER_TMPDIR; fi
  tv LOOMY_BRIDGE_UI_CREATE "Execution scratch could not be created safely; delegation not started."
  tv LOOMY_BRIDGE_UI_CREATE_HINT "Hint: TMPDIR, when set, must be a private (0700), local, ACL-free directory outside the project."
  tv LOOMY_BRIDGE_UI_LEFT "Unverifiable execution scratch was left untouched."
  tv LOOMY_BRIDGE_UI_HOLD "Execution scratch cleanup is pending verified worker quiescence."
  tv LOOMY_BRIDGE_UI_STREAM "Execution stream failed safely."
  tv LOOMY_BRIDGE_UI_CAPTURE_OFF "Private result unavailable: capture was not authorized."
  tv LOOMY_BRIDGE_UI_CAPTURE_LARGE "Private result unavailable: result exceeds the capture limit; complete output was delivered."
  tv LOOMY_BRIDGE_UI_CAPTURE_FAILED "Private result unavailable: capture failed; complete output was delivered."
  export LOOMY_BRIDGE_UI_CREATE LOOMY_BRIDGE_UI_CREATE_HINT LOOMY_BRIDGE_UI_LEFT LOOMY_BRIDGE_UI_HOLD LOOMY_BRIDGE_UI_STREAM
  export LOOMY_BRIDGE_UI_CAPTURE_OFF LOOMY_BRIDGE_UI_CAPTURE_LARGE LOOMY_BRIDGE_UI_CAPTURE_FAILED
  trap '' PIPE XFSZ
  ulimit -c 0 || return 1
  trap 'delegate_finish EXIT "$?"' EXIT
  trap 'delegate_signal INT 130' INT
  trap 'delegate_signal TERM 143' TERM
  trap 'delegate_signal HUP 129' HUP
  trap 'delegate_signal QUIT 131' QUIT
  trap 'delegate_signal ALRM 142' ALRM
  trap 'delegate_signal USR1 "$((128 + $(kill -l USR1)))"' USR1
  trap 'delegate_signal USR2 "$((128 + $(kill -l USR2)))"' USR2
  # The helper prints the localized refusal and its hint on stderr itself.
  if ! TMP="$(ai_bridge_stream create "$ROOT" "$$")" || [[ -z "$TMP" ]]; then
    TMP=""; return 1
  fi
  exec 9<> "$TMP/lock" || return 1
  ai_bridge_stream claim "$TMP" || return 1
  SCRATCH_CLAIMED=1
  # Remove an inherited export attribute; Bash incidental temps stay owned,
  # while provider children never receive this scratch directory as TMPDIR.
  export -n TMPDIR
  TMPDIR="$TMP"
}
# Between the start of the final delivery and the terminal record a signal must not rewrite a
# saved receipt as "interrupted": it is held and acted on once the terminal event is written.
delegate_signal() {
  if (( DELEGATE_CRITICAL )); then DELEGATE_PENDING="$1:$2"; return 0; fi
  delegate_finish "$1" "$2"
}
delegate_release() {
  local pending="$DELEGATE_PENDING"
  DELEGATE_CRITICAL=0; DELEGATE_PENDING=""
  [[ -z "$pending" ]] || delegate_finish "${pending%%:*}" "${pending#*:}"
}
delegate_event_exists() {
  ai_journal_all "$ROOT" | perl -MJSON::PP -e '
    my ($type,$id)=@ARGV; my ($frame,$skip,$found)=("",0,0);
    while (1) {my $n=sysread(STDIN,my $b,65536); die "journal read failed\n" unless defined $n; last unless $n;
      while (length($b)) {my $end=index($b,"\n"); my $take=$end<0 ? length($b) : $end+1;
        my $part=substr($b,0,$take,"");
        if (!$skip) {if (length($frame)+$take>1048576) {$frame=""; $skip=1} else {$frame.=$part}}
        if ($end>=0) {if (!$skip) {my $e=eval {decode_json($frame)};
          $found=1 if ref($e) eq "HASH" && ($e->{type}//"") eq $type && ($e->{id}//"") eq $id}
          $frame=""; $skip=0}
      }
    }
    exit($found ? 0 : 1);
  ' "$1" "$DELEG_ID"
}
delegate_start_exists() { delegate_event_exists delegation_start; }
delegate_final_exists() { delegate_event_exists delegation; }
delegate_stop_child() {
  local signal="${1:-TERM}"
  if [[ -n "$CHILD_PID" ]]; then
    # The helper forwards the signal, escalates if needed and reaps the group.
    kill -"$signal" "$CHILD_PID" 2>/dev/null || true
    wait "$CHILD_PID" 2>/dev/null || true; CHILD_PID=""
  fi
}
delegate_cleanup_scratch() {
  local rc=0
  delegate_stop_child
  if [[ -n "$TMP" && "$SCRATCH_CLAIMED" == 1 ]]; then
    # An already removed directory (cleanup finished, then the helper was interrupted) is clean.
    if [[ -e "$TMP" ]]; then ai_bridge_stream cleanup "$TMP" || rc=1; fi
    exec 9>&-
    SCRATCH_CLAIMED=0
    (( rc != 0 )) || TMP=""
  fi
  if (( rc != 0 )); then
    t "Execution scratch cleanup incomplete; retry cleanup on the next bridge start." >&2; echo >&2
    return 1
  fi
}
delegate_finish() {
  local signal="$1" exit_code="$2" duration signal_json="" source=estimate signal_no
  if [[ "$signal" != EXIT ]]; then
    signal_no="$(kill -l "$signal")"; signal_json=",\"signal\":$signal_no"
  fi
  trap '' INT TERM HUP QUIT ALRM USR1 USR2
  trap - EXIT
  delegate_stop_child "${signal/EXIT/TERM}"
  # Recover bounded accounting after an interrupted provider before removing
  # its scratch. A framing/storage failure never authorizes a provider retry.
  if [[ -n "$TMP" && "$SCRATCH_CLAIMED" == 1 ]]; then
    local provider_status
    if provider_status="$(ai_bridge_stream status "$TMP" 2>/dev/null)"; then
      ai_bridge_stream parse "$BRIDGE_FAMILY" "$TMP" "$provider_status" 2>/dev/null || true
      ai_delegate_stream_facts 2>/dev/null || true
    fi
  fi
  delegate_cleanup_scratch || exit_code=1
  if (( ! FINAL_WRITTEN )) && delegate_start_exists && ! delegate_final_exists; then
    duration=$(( $(date +%s) - STARTED )); (( duration >= 0 )) || duration=0
    [[ "$BRIDGE_FAMILY" != claude ]] || source=reported
    local result=interrupted
    [[ "$signal" != EXIT ]] || result=error
    loomy_cli_end "$ROOT" "\"type\":\"delegation\",\"id\":\"$DELEG_ID\",\"bridge\":\"$BRIDGE_FAMILY\",\"role\":\"$ROLE\",\"family\":\"$BRIDGE_FAMILY\",\"model\":\"$START_MODEL\",\"effort\":\"$EFFORT\",\"profile\":\"$AI_PROFILE\",\"sandbox\":\"$SANDBOX\",\"status\":\"$result\",\"outcome\":\"$result\"$signal_json,\"duration_s\":$duration,\"tokens_in\":${T_IN:-0},\"tokens_cached\":${T_CACHED:-0},\"tokens_out\":${T_OUT:-0},\"cost_usd\":${COST:-0},\"cost_source\":\"$source\",\"files_changed\":${CHANGED:-0}$FAILOVER_JSON$WHY_JSON,\"task\":$(ai_json_str "$(ai_task_excerpt "$TASK")")"
    FINAL_WRITTEN=1
    ai_delegate_memory_record "$result"
  fi
  if (( ! FINAL_WRITTEN && exit_code == 0 )); then exit_code=1; fi
  exit "$exit_code"
}
ai_delegate_run() {
  local family="$1"; shift
  TRANSPORT_FAILED=0; AI_ERROR_TEXT=""; AI_ERROR_FAILED=0
  # $! identifies the actual helper, including on the required Bash 3.2.
  printf '%s\0' "$@" | perl "${BASH_SOURCE[0]%/*}/bridge-stream.pl" run "$family" "$TMP" &
  CHILD_PID=$!
  wait "$CHILD_PID" || TRANSPORT_FAILED=1
  CHILD_PID=""
  STATUS="$(ai_bridge_stream status "$TMP")" || { TRANSPORT_FAILED=1; STATUS=1; }
  (( TRANSPORT_FAILED == 0 )) || STATUS=1
}
# Provider text reaches the terminal only through the controls filter (C0/C1 except \n and \t).
ai_delegate_diag_text() { [[ -z "$1" ]] || printf '%s\n' "$1" | ai_bridge_stream sanitize >&2; }
# Text of the changed-file list kept in scratch, printed on stderr after the answer by `finish`.
ai_delegate_changed_trailer() {
  TRAILER=""
  (( CHANGED > 0 )) || return 0
  { t "$1"; echo; ai_delegate_changed_file_text; } | ai_bridge_stream write "$TMP" output || return 1
  TRAILER=output
}
ai_delegate_stream_facts() {
  local facts values IFS=$'\n'
  facts="$(ai_bridge_stream facts "$TMP" | perl -MJSON::PP -e '
    my $raw="";
    while (1) {my $n=sysread(STDIN,my $b,65536); die "facts unavailable\n" unless defined $n; last unless $n;
      die "facts oversized\n" if length($raw)+$n>65536; $raw.=$b}
    my $v=decode_json($raw);
    my @keys=qw(parse_ok failed is_error tokens_in tokens_cached tokens_cwrite tokens_out cost_usd cost_unknown tokens_w5);
    for my $k (@keys) {
      my $n=$v->{$k}//0;
      die "invalid bridge facts\n" if ref($n) || length($n)>64 || $n!~/\A[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/ || $n>9007199254740991;
      die "invalid bridge facts\n" if $k ne "cost_usd" && int($n)!=$n;
      print $k eq "cost_usd" ? "$n\n" : sprintf("%.0f\n",$n);
    }
  ')" || return 1
  # Each value was normalized and checked above; splitting cannot execute text.
  # shellcheck disable=SC2206
  values=($facts)
  [[ ${#values[@]} == 10 ]] || return 1
  PARSE_OK="${values[0]}"; AI_ERROR_FAILED="${values[1]}"; IS_ERROR="${values[2]}"
  T_IN="${values[3]}"; T_CACHED="${values[4]}"; T_CWRITE="${values[5]}"; T_OUT="${values[6]}"
  COST="${values[7]}"; COST_UNKNOWN="${values[8]}"; T_W5="${values[9]}"
  AI_ERROR_TEXT="$(ai_bridge_stream error "$TMP")" || return 1
}

# Bridge-only display option: preserve the shared model parser's existing API.
ai_delegate_bridge_opts() {
  local family="$1"; shift
  local opts=() bridge_why="" saw_why=0
  O_TASK_LABEL=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task-label)
        if [[ $# -lt 2 || -z "$2" ]]; then
          t "Error: option %s needs a value." "$1" >&2; echo >&2; return 2
        fi
        O_TASK_LABEL="$2"; shift 2 ;;
      --why)
        opts+=("$1"); shift
        if [[ $# -gt 0 ]]; then
          bridge_why="$(printf '%s' "$1" | perl -MEncode=decode,encode -0777 -ne '
            my $s=decode("UTF-8",$_); $s=~s/[\r\n\t]/ /g; print encode("UTF-8",substr($s,0,200));')"
          saw_why=1; opts+=("$bridge_why"); shift
        fi ;;
      --model|--effort)
        opts+=("$1"); shift
        [[ $# -eq 0 ]] || { opts+=("$1"); shift; } ;;
      --write|--read-only) opts+=("$1"); shift ;;
      *) break ;;
    esac
  done
  set -- ${opts[@]+"${opts[@]}"} "$@"
  ai_delegate_opts "$family" "$@" || return $?
  # The shared parser predates Unicode-safe cuts; preserve the bridge's bounded
  # character string even under LC_ALL=C, without changing other callers.
  (( ! saw_why )) || O_WHY="$bridge_why"
  shift "$O_SHIFT"; TASK="${1:-}"
}

# Snapshot effective options before any provider handover. A routed model is
# retained even when it was not explicitly requested. No shell command is saved.
ai_delegate_memory_start() {
  local family="$1" label="" turns="" isolation="" label_status=0 task_ref=""
  if [[ "$family" == claude ]]; then turns="$MAX_TURNS"; isolation="$ISOLATION"; fi
  if [[ -n "${LOOMY_FAILOVER_FROM:-}" && -n "${LOOMY_RESUME_DESCRIPTOR:-}" ]]; then
    RESUME_DESCRIPTOR="$(printf '%s\0' "$LOOMY_RESUME_DESCRIPTOR" "$ROLE" "$LOOMY_FAILOVER_FROM" | _lm_backend descriptor-env "$ROOT" 2>/dev/null)" || RESUME_DESCRIPTOR=""
  else
    RESUME_DESCRIPTOR="$(printf '%s\0' "$ROLE" "$family" "$MODEL" "$EFFORT" "$SANDBOX" "$AI_PROFILE" \
      "$O_WHY" "$O_TASK_LABEL" "$turns" "$isolation" | _lm_backend descriptor "$ROOT")" || RESUME_DESCRIPTOR=""
  fi
  BRIDGE_FAILOVER_FROM="${LOOMY_FAILOVER_FROM:-}"
  LABEL_JSON=""
  if [[ -n "$O_TASK_LABEL" ]]; then
    if label="$(printf '%s\0' "$O_TASK_LABEL" | _lm_backend label "$ROOT" "$DELEG_ID")"; then
      [[ -z "$label" ]] || LABEL_JSON=",\"label_ref\":$label"
    else
      label_status=$?
      if [[ "$label_status" == 3 && -t 2 && -z "${LOOMY_TASK_LABEL_NOTICE_SHOWN:-}" ]]; then
        t "label not recorded (explicit-lead not granted)" >&2; echo >&2
        export LOOMY_TASK_LABEL_NOTICE_SHOWN=1
      fi
    fi
  fi
  TASK_REF_JSON=""
  if [[ -n "${LOOMY_TASK_REF:-}" ]]; then
    task_ref="$(printf '%s\0' "$LOOMY_TASK_REF" | _lm_backend task-ref "$ROOT")" || task_ref=""
    [[ -z "$task_ref" ]] || TASK_REF_JSON=",\"task_ref\":$task_ref"
  fi
  WHY_JSON="$WHY_JSON$LABEL_JSON$TASK_REF_JSON"
  FORMAT_JSON=""; CHANGED=0
  ai_delegate_memory_record running "" 0
  loomy_cli_end "$ROOT" "\"type\":\"delegation_start\",\"id\":\"$DELEG_ID\",\"pid\":$$,\"bridge\":\"$family\",\"family\":\"$family\",\"role\":\"$ROLE\",\"model\":\"$MODEL\",\"effort\":\"$EFFORT\",\"sandbox\":\"$SANDBOX\"$WHY_JSON,\"task\":$(ai_json_str "$(ai_task_excerpt "$TASK")")"
}

# The receipt is a closed structural object. Only the separate private body may
# contain task/result/options. Re-resolve policy on every transition, including 75.
ai_delegate_memory_record() {
  ai_delegate_memory_record_stdin "$1" "${3:-0}" argument "${2:-}"
}
ai_delegate_memory_record_stdin() {
  local state="$1" reset="${2:-0}" input="${3:-stdin}" argument="${4:-}" metadata ref format="${FORMAT_JSON:-}" ended
  # A folder without .loomy has no private store to record into: drain the capture silently, never report a content failure.
  local sink=save; [[ -d "$ROOT/.loomy" ]] || sink=discard
  ended="$(date +%s)"; [[ "$state" != running ]] || ended=0
  metadata="$(printf '%s\0' "$DELEG_ID" "$ROLE" "$MODEL" "$EFFORT" "$SANDBOX" "$state" "$STARTED" "$ended" "$reset" "${CHANGED:-0}" "$format" "${LABEL_JSON:-}${TASK_REF_JSON:-}" \
    | perl -MJSON::PP -0777 -ne '
      my ($id,$role,$model,$effort,$sandbox,$status,$started,$ended,$resume,$changed,$format,$label)=split /\0/;
      my $extra=eval {decode_json("{".($format=~s/^,//r)."}")} || {};
      my $labels=eval {decode_json("{".($label=~s/^,//r)."}")} || {};
      print encode_json({version=>1,id=>$id,attempt_id=>$id,session_key=>undef,role=>$role,model=>$model,effort=>$effort,sandbox=>$sandbox,
        status=>$status,outcome=>($status eq "ok" ? $extra->{outcome}//"ok" : $status eq "running" ? "unknown" : $status eq "paused" ? "waiting_for_reset" : $status),started_at=>0+$started,
        ended_at=>0+$ended,resume_at=>0+$resume,files_changed=>0+$changed,format=>$extra->{format}//"unknown",review=>$extra->{review}//"unknown",%$labels});
    ')"
  if ref="$( { printf '%s\0' "$metadata" "$TASK"
      if [[ "$input" == argument ]]; then printf '%s' "$argument"
      elif [[ "$input" == framed ]]; then
        perl -e '
          use strict; use warnings; $SIG{PIPE}="IGNORE";
          my $left=shift; die "invalid capture frame\n" unless $left=~/\A[0-9]{1,7}\z/ && $left<=1048577;
          while ($left) {my $n=sysread(STDIN,my $b,$left>65536 ? 65536 : $left);
            die "incomplete capture frame\n" unless $n; $left-=$n;
            my $w=syswrite(STDOUT,$b); die "capture transport failed\n" unless defined($w) && $w==$n}
          my $n=sysread(STDIN,my $end,1); die "invalid capture frame\n" unless defined($n) && !$n;
          close STDOUT or die "capture transport close failed\n";
        ' "$argument" || exit 1
      else cat || exit 1; fi
      printf '\0%s\0' "${RESUME_DESCRIPTOR:-}"
    } | if [[ "$sink" == save ]]; then _lm_backend save "$ROOT" "$$"; else cat >/dev/null; fi)"; then
    MEMORY_RESULT_REF="$ref"
  else
    MEMORY_RESULT_REF=""
    t "result not saved / original task required" >&2; echo >&2
  fi
  if [[ "$state" == paused && -z "$MEMORY_RESULT_REF" ]]; then
    t "original task required to resume" >&2; echo >&2
  fi
  return 0
}

# `finish` emits its bounded capture only after checked caller delivery and
# scratch removal. The marker and exact byte count prevent an early EOF from
# turning into an apparently complete private result.
ai_delegate_memory_commit_stdin() {
  local marker size
  IFS= read -r -d '' marker && [[ "$marker" == ok ]] || return 1
  IFS= read -r -d '' size && [[ "$size" =~ ^[0-9]{1,7}$ ]] && (( size <= 1048577 )) || return 1
  ai_delegate_memory_record_stdin "$1" "${2:-0}" framed "$size"
}
ai_delegate_deliver() {
  local member="$1" option="${2:-raw}" state="${3:-ok}" reset="${4:-0}" trailer="${5:-}" statuses
  DELEGATE_CRITICAL=1
  # FD 4 is the caller's real stdout (saved as FD 3 outside the pipeline); the
  # pipe carries only the bounded ok/size/capture frame.
  # Said once per logical delegation: only on the final delivery, never on a handover, pause or credits stop.
  local retain_notice=""; [[ "$state" != ok ]] || retain_notice="$(t "private result not kept: .loomy/logs is not ignored by Git · run loomy doctor")"
  { LOOMY_RETAIN_NOTICE="$retain_notice" ai_bridge_stream finish "$TMP" "$member" "$option" "$trailer" 4>&3 | ai_delegate_memory_commit_stdin "$state" "$reset" 3>&-
    statuses=("${PIPESTATUS[@]}"); } 3>&1
  (( statuses[0] == 0 && statuses[1] == 0 )) || return 1
  exec 9>&-
  SCRATCH_CLAIMED=0; TMP=""
}

# Called after delegation_start: one cross-provider handover, or a final paused event.
# Uses the bridge's task/options and journal fields so signal cleanup cannot report an interruption afterwards.
ai_delegate_provider_guard() {
  local family="$1" reason="${2:-}" other="codex" can_switch=1 resume other_reset id duration model
  [[ "$family" != "codex" ]] || other=claude
  if [[ -z "$reason" ]]; then
    if ai_provider_saturated "$family"; then reason=saturated
    elif ! ai_model_usable "$MODEL" "$family"; then reason=model
    else return 0; fi
  fi
  [[ -z "${LOOMY_FAILOVER_FROM:-${BRIDGE_FAILOVER_FROM:-}}" ]] || can_switch=0
  if [[ "$other" == "claude" ]]; then ai_has_claude || can_switch=0; else ai_has_codex || can_switch=0; fi
  ai_provider_saturated "$other" && can_switch=0
  model="$(ai_route "$ROLE" "$other" "$AI_PROFILE"; printf '%s' "$R_MODEL")"
  ai_model_usable "$model" "$other" || can_switch=0
  duration=$(( $(date +%s) - STARTED ))
  ai_delegate_changed_files || return 1
  # Paths stay out of the structural journal. Show partial writes before leaving
  # this attempt, and retain the same list only in an authorized private result.
  if (( CHANGED > 0 )); then
    ai_delegate_changed_file_text | ai_bridge_stream write "$TMP" result || return 1
    if [[ "$family" == codex ]]; then
      t "loomy-delegate-codex: the working tree changed — review with 'git diff' before accepting:" >&2
    else
      t "loomy-delegate-claude: the working tree changed — review with 'git diff' before accepting:" >&2
    fi
    printf '\n' >&2
    ai_bridge_stream read "$TMP" result >&2 || return 1
  fi
  if (( can_switch )); then
    t "Provider %s unavailable (%s): %s handed to %s once." "$family" "$reason" "$ROLE" "$other" >&2; echo >&2
    (( CHANGED > 0 )) || ai_bridge_stream write "$TMP" result </dev/null || return 1
    ai_delegate_deliver none raw handed_over || return 1
    loomy_cli_end "$ROOT" "\"type\":\"delegation\",\"id\":\"$DELEG_ID\",\"bridge\":\"$family\",\"family\":\"$family\",\"role\":\"$ROLE\",\"model\":\"$MODEL\",\"effort\":\"$EFFORT\",\"profile\":\"$AI_PROFILE\",\"sandbox\":\"$SANDBOX\",\"status\":\"handed_over\",\"outcome\":\"handed_over\",\"files_changed\":$CHANGED,\"duration_s\":$duration$FAILOVER_JSON$WHY_JSON,\"task\":$(ai_json_str "$(ai_task_excerpt "$TASK")")"
    FINAL_WRITTEN=1; delegate_release
    local fwd=()
    [[ -z "$O_EFFORT" ]] || fwd+=(--effort "$O_EFFORT")
    [[ "$SANDBOX" != "workspace-write" ]] || fwd+=(--write)
    [[ "$SANDBOX" != "read-only" ]] || fwd+=(--read-only)
    [[ -z "$O_WHY" ]] || fwd+=(--why "$O_WHY")
    [[ -z "$O_TASK_LABEL" ]] || fwd+=(--task-label "$O_TASK_LABEL")
    # Delivery/capture and cleanup completed before transfer; the destination
    # receives its own attempt, lock and scratch directory.
    trap - EXIT INT TERM HUP QUIT ALRM USR1 USR2
    if [[ "$BRIDGE_ORIGINAL_TMPDIR_SET" == x ]]; then
      TMPDIR="$BRIDGE_ORIGINAL_TMPDIR"; export TMPDIR
    else unset TMPDIR; fi
    LOOMY_RESUME_DESCRIPTOR="$RESUME_DESCRIPTOR" LOOMY_ATTEMPT="" LOOMY_REQUESTED_MODEL="${LOOMY_REQUESTED_MODEL:-$O_MODEL}" LOOMY_FAILOVER_FROM="$family" \
      exec bash "$SCRIPT_DIR/loomy-delegate-$other.sh" "$ROLE" ${fwd[@]+"${fwd[@]}"} "$TASK"
  fi
  resume="$(ai_provider_reset "$family")"
  if [[ "$reason" == credits ]]; then
    id="$DELEG_ID"
    (( CHANGED > 0 )) || ai_bridge_stream write "$TMP" result </dev/null || return 1
    ai_delegate_deliver none raw error || return 1
    loomy_cli_end "$ROOT" "\"type\":\"delegation\",\"id\":\"$id\",\"bridge\":\"$family\",\"family\":\"$family\",\"role\":\"$ROLE\",\"model\":\"$MODEL\",\"effort\":\"$EFFORT\",\"profile\":\"$AI_PROFILE\",\"sandbox\":\"$SANDBOX\",\"status\":\"error\",\"outcome\":\"credits\",\"files_changed\":$CHANGED,\"duration_s\":$duration$FAILOVER_JSON$WHY_JSON,\"task\":$(ai_json_str "$(ai_task_excerpt "$TASK")")"
    FINAL_WRITTEN=1; delegate_release
    t "OUT OF CREDITS: provider %s has no credits left. Add credits or switch provider/model, then relaunch. Do not wait: this is not a timed reset." "$family" >&2; echo >&2
    exit 69
  fi
  [[ "$reason" != "model" ]] || resume=$(( $(date +%s) + 3600 ))
  if ai_provider_saturated "$other"; then
    other_reset="$(ai_provider_reset "$other")"
    (( other_reset >= resume )) || resume="$other_reset"
  fi
  id="$DELEG_ID"
  (( CHANGED > 0 )) || ai_bridge_stream write "$TMP" result </dev/null || return 1
  ai_delegate_deliver none raw paused "$resume" || return 1
  loomy_cli_end "$ROOT" "\"type\":\"delegation\",\"id\":\"$id\",\"bridge\":\"$family\",\"family\":\"$family\",\"role\":\"$ROLE\",\"model\":\"$MODEL\",\"effort\":\"$EFFORT\",\"profile\":\"$AI_PROFILE\",\"sandbox\":\"$SANDBOX\",\"status\":\"paused\",\"outcome\":\"waiting_for_reset\",\"resume_at\":$resume,\"files_changed\":$CHANGED,\"duration_s\":$duration$FAILOVER_JSON$WHY_JSON,\"task\":$(ai_json_str "$(ai_task_excerpt "$TASK")")"
  FINAL_WRITTEN=1; delegate_release
  t "PAUSED: provider %s unavailable (%s); no provider has room. Expected reset/recheck: %s (epoch %s)." "$family" "$reason" "$(_ai_reset_label "$resume")" "$resume" >&2; echo >&2
  exit 75
}
