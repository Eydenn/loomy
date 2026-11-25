#!/usr/bin/env bash
# shellcheck disable=SC2034  # library sourced by other scripts
# Temporary lead relay: when the lead tool's subscription quota runs out, the other tool leads until the first one has
# room again. The lead set in the brief (the "master") never changes; the relay is a state file. To be sourced.
# Bash 3.2 compatible; nothing here fails its caller.
#
# State: <root>/.loomy/failover, closed key=value lines: master, acting, since (ISO UTC), reason_code,
# quota_window, used_percent, resume_at (epoch, may be empty), manual (1 for a user-selected relay).
# Settings: loomy config lead_failover (auto|off), quota_switch (95: hand over), quota_room (80: master takes back below).
if ! declare -F t >/dev/null 2>&1; then source "$(dirname "${BASH_SOURCE[0]}")/i18n.sh"; fi
if ! declare -F ai_quota >/dev/null 2>&1; then source "$(dirname "${BASH_SOURCE[0]}")/usage.sh"; fi
if ! declare -F ai_journal_write >/dev/null 2>&1; then source "$(dirname "${BASH_SOURCE[0]}")/journal.sh"; fi

lf_file() { echo "$1/.loomy/failover"; }

# Legacy prose is read only for local display or recognition of these finite quota facts.
# No legacy text is passed to an external formatter, exported or copied into a replacement file.
_lf_legacy_reason() {
  local reason="${1:0:200}" window percent
  export -n reason
  reason="${reason//[[:cntrl:]]/}"
  _LF_PARSED_CODE=unknown; _LF_PARSED_WINDOW=unknown; _LF_PARSED_PERCENT=null
  case "$reason" in
    manual|manuel) _LF_PARSED_CODE=manual; return 0 ;;
    'limit reached'|'limite atteinte') _LF_PARSED_CODE=quota; return 0 ;;
  esac
  if [[ "$reason" =~ ^(5\ h|7\ d|week|semaine|day|jour|daily|weekly|session)\ ([0-9]{1,3})\ %$ ]]; then
    window="${BASH_REMATCH[1]}"; percent="$((10#${BASH_REMATCH[2]}))"
    (( percent <= 100 )) || return 0
    case "$window" in
      '5 h') _LF_PARSED_WINDOW=5h ;;
      '7 d'|week|semaine) _LF_PARSED_WINDOW=7d ;;
      day|jour|daily) _LF_PARSED_WINDOW=daily ;;
      weekly|session) _LF_PARSED_WINDOW="$window" ;;
    esac
    _LF_PARSED_CODE=quota; _LF_PARSED_PERCENT="$percent"
  fi
  return 0
}

_lf_state_reset() {
  _LF_MASTER=""; _LF_ACTING=""; _LF_SINCE=""; _LF_REASON_CODE=""
  _LF_QUOTA_WINDOW=unknown; _LF_USED_PERCENT=null; _LF_RESUME_AT=""; _LF_MANUAL=0
  _LF_LEGACY_REASON=""; _LF_LEGACY_FALLBACK=0
  export -n _LF_MASTER _LF_ACTING _LF_SINCE _LF_REASON_CODE _LF_QUOTA_WINDOW _LF_USED_PERCENT _LF_RESUME_AT _LF_MANUAL _LF_LEGACY_REASON _LF_LEGACY_FALLBACK
}

_lf_state_validate() {
  case "$_LF_MASTER" in claude|codex) ;; *) _LF_MASTER="" ;; esac
  case "$_LF_ACTING" in claude|codex) ;; *) _LF_ACTING="" ;; esac
  [[ "$_LF_SINCE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || _LF_SINCE=""
  case "$_LF_REASON_CODE" in manual|quota|unknown) ;; *) _LF_REASON_CODE="" ;; esac
  case "$_LF_QUOTA_WINDOW" in 5h|7d|daily|weekly|session|unknown) ;; *) _LF_QUOTA_WINDOW=unknown ;; esac
  if [[ "$_LF_USED_PERCENT" =~ ^[0-9]{1,3}$ ]] && (( 10#$_LF_USED_PERCENT <= 100 )); then
    _LF_USED_PERCENT="$((10#$_LF_USED_PERCENT))"
  else _LF_USED_PERCENT=null; fi
  if [[ "$_LF_RESUME_AT" =~ ^[0-9]{1,12}$ ]]; then _LF_RESUME_AT="$((10#$_LF_RESUME_AT))"
  else _LF_RESUME_AT=""; fi
  [[ "$_LF_MANUAL" == 1 ]] || _LF_MANUAL=0
  return 0
}

# Bound legacy reads before shell allocation and pin no-follow descriptors for state replacement.
# The shared-worktree path uses the public, noncreating registration reader only.
_lf_state_io() {
  perl -e '
    use strict; use warnings;
    use Fcntl qw(:DEFAULT :mode :flock O_NOFOLLOW O_NONBLOCK);
    use Cwd qw(abs_path);
    use IO::Handle;
    use Time::HiRes qw(stat lstat);
    my ($mode,$root,$lib)=@ARGV;
    sub same {
      my ($a,$b)=@_; return !@$a && !@$b unless @$a && @$b;
      for (0,1,2,3,4,7,9,10) {return 0 if $a->[$_]!=$b->[$_]}; return 1;
    }
    sub file_stat {
      my ($name)=@_; my @s=lstat($name); return \@s unless @s;
      die unless S_ISREG($s[2]) && $s[3]==1 && $s[4]==$< && !($s[2]&002);
      return \@s;
    }
    sub typed_state {
      return $_[0] =~ /\Amaster=(?:claude|codex)\nacting=(?:claude|codex)\nsince=(?:\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)?\nreason_code=(?:quota|manual|unknown)\nquota_window=(?:5h|7d|daily|weekly|session|unknown)\nused_percent=(?:100|[1-9]?\d|null)\nresume_at=\d{0,12}\nmanual=[01]\n\z/;
    }
    sub temp_stat {
      my ($name)=@_; my @s=lstat($name);
      return [] unless @s && S_ISREG($s[2]) && $s[3]==1 && $s[4]==$< && ($s[2]&07777)==0600
        && $s[7]<=1024 && time-$s[9]>300;
      return \@s;
    }
    my $ok=eval {
      $root=abs_path($root)//die;
      my $original="$root/.loomy"; my @link=lstat($original);
      if (@link && S_ISLNK($link[2])) {
        require $lib;
        my $p=Loomy::ContentPolicy::policy_snapshot($root);
        $root=abs_path($p->{project}//die)//die;
      }
      my $dir="$root/.loomy"; my @ds=lstat($dir);
      die unless @ds && S_ISDIR($ds[2]) && $ds[4]==$< && !($ds[2]&002);
      sysopen my $dh,$dir,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or die;
      my @opened=stat($dh); die unless same(\@ds,\@opened);
      chdir $dh or die;
      my $location=sub {
        my @now=lstat($dir); die unless @now && S_ISDIR($now[2]) && $now[0]==$ds[0]
          && $now[1]==$ds[1] && $now[4]==$< && !($now[2]&002);
        if (@link && S_ISLNK($link[2])) {die unless same(\@link,[lstat($original)])}
      };
      my $before=file_stat("failover");
      if ($mode eq "read") {
        die unless @$before && $before->[7]<=65536;
        sysopen my $h,"failover",O_RDONLY|O_NOFOLLOW|O_NONBLOCK or die;
        die unless same($before,[stat($h)]);
        my $raw="";
        while (length($raw)<=65536) {
          my $n=sysread($h,my $chunk,65537-length($raw)); die unless defined $n;
          last unless $n; $raw.=$chunk;
        }
        die if length($raw)>65536 || !same($before,[stat($h)]) || !same($before,file_stat("failover"));
        close $h or die; $location->();
        print $raw or die; close STDOUT or die;
      } elsif ($mode eq "write") {
        my $raw="";
        while (length($raw)<=1024) {
          my $n=sysread(STDIN,my $chunk,1025-length($raw)); die unless defined $n;
          last unless $n; $raw.=$chunk;
        }
        die unless typed_state($raw);
        # An idle lock plus exact private typed bytes identifies our stale crash siblings.
        opendir my $entries,"." or die;
        my @temps=grep {/\Afailover\.[0-9a-f]{32}\z/} readdir($entries);
        closedir $entries or die;
        my $reaped=0;
        for my $name (@temps) {
          my $old=temp_stat($name); next unless @$old;
          sysopen my $stale,$name,O_RDWR|O_NOFOLLOW|O_NONBLOCK or next;
          next unless flock($stale,LOCK_EX|LOCK_NB) && same($old,[stat($stale)]);
          my $bytes=""; my $read_ok=1;
          while (length($bytes)<=1024) {
            my $n=sysread($stale,my $chunk,1025-length($bytes));
            unless (defined $n) {$read_ok=0; last}
            last unless $n;
            $bytes.=$chunk;
          }
          next unless $read_ok && length($bytes)==$old->[7] && typed_state($bytes)
            && same($old,[stat($stale)]) && same($old,temp_stat($name));
          $location->();
          $reaped=1 if unlink $name;
        }
        $dh->sync or die if $reaped;
        sysopen my $random,"/dev/urandom",O_RDONLY|O_NOFOLLOW or die;
        my $n=sysread($random,my $bytes,16); die unless defined($n) && $n==16;
        close $random or die;
        my $tmp="failover.".unpack("H*",$bytes);
        sysopen my $h,$tmp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or die;
        my $created=[stat($h)];
        my $written=eval {
          flock($h,LOCK_EX|LOCK_NB) or die;
          my $offset=0;
          while ($offset<length($raw)) {
            my $count=syswrite($h,$raw,length($raw)-$offset,$offset);
            die unless defined($count) && $count>0; $offset+=$count;
          }
          $h->flush && $h->sync or die;
          my $final=[stat($h)];
          $location->();
          die unless same($final,file_stat($tmp)) && same($before,file_stat("failover"));
          rename $tmp,"failover" or die;
          $dh->sync or die;
          close $h or die; 1;
        };
        unless ($written) {
          close $h if defined(fileno($h));
          my @left=lstat($tmp);
          unlink $tmp if @left && $left[0]==$created->[0] && $left[1]==$created->[1];
          die;
        }
      } else {die}
      1;
    };
    exit($ok ? 0 : 1);
  ' "$1" "$2" "$(dirname "${BASH_SOURCE[0]}")/content-policy.pl" 2>/dev/null
}

# Read without mutation. First occurrences retain the old lf_get semantics; unknown fields never leave this reader.
_lf_state_read() {
  local data line key value seen=:
  export -n data line value
  _lf_state_reset
  data="$(_lf_state_io read "$1")" || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"; value="${line#*=}"
    case "$key" in master|acting|since|reason_code|quota_window|used_percent|resume_at|manual|reason) ;; *) continue ;; esac
    [[ "$seen" != *":$key:"* ]] || continue
    seen="$seen$key:"
    case "$key" in
      master) _LF_MASTER="$value" ;; acting) _LF_ACTING="$value" ;; since) _LF_SINCE="$value" ;;
      reason_code) _LF_REASON_CODE="$value" ;; quota_window) _LF_QUOTA_WINDOW="$value" ;;
      used_percent) _LF_USED_PERCENT="$value" ;; resume_at) _LF_RESUME_AT="$value" ;; manual) _LF_MANUAL="$value" ;;
      reason) _LF_LEGACY_REASON="${value:0:200}"; _LF_LEGACY_REASON="${_LF_LEGACY_REASON//[[:cntrl:]]/}" ;;
    esac
  done < <(printf '%s\n' "$data")
  _lf_state_validate
  if [[ -z "$_LF_REASON_CODE" ]]; then
    _lf_legacy_reason "$_LF_LEGACY_REASON"
    _LF_REASON_CODE="$_LF_PARSED_CODE"
    if [[ "$_LF_QUOTA_WINDOW" != unknown || "$_LF_USED_PERCENT" != null ]]; then _LF_REASON_CODE=quota; fi
    [[ "$_LF_QUOTA_WINDOW" != unknown ]] || _LF_QUOTA_WINDOW="$_LF_PARSED_WINDOW"
    [[ "$_LF_USED_PERCENT" != null ]] || _LF_USED_PERCENT="$_LF_PARSED_PERCENT"
    [[ "$_LF_REASON_CODE" != unknown ]] || _LF_LEGACY_FALLBACK=1
  fi
  return 0
}

_lf_reason_typed() {
  local label=""
  case "$_LF_REASON_CODE" in
    manual) t "manual"; return 0 ;;
    quota)
      case "$_LF_QUOTA_WINDOW" in
        5h) label="$(_ai_window_label 300)" ;; 7d|weekly) label="$(_ai_window_label 10080)" ;;
        daily) label="$(_ai_window_label 1440)" ;; session) label="$(t "session")" ;;
      esac
      if [[ "$_LF_USED_PERCENT" != null ]]; then
        [[ -n "$label" ]] || label="$(t "unknown")"
        printf '%s %s %%' "$label" "$_LF_USED_PERCENT"
      else t "limit reached"; fi
      ;;
    *) t "unknown" ;;
  esac
}

_lf_reason_display() {
  if [[ "$_LF_LEGACY_FALLBACK" == 1 && -n "$_LF_LEGACY_REASON" ]]; then printf '%s' "$_LF_LEGACY_REASON"
  else _lf_reason_typed; fi
}

# lf_get <root> <key>: reason is local display only; reason_typed is safe for provider context.
lf_get() {
  _lf_state_read "$1" || return 0
  case "$2" in
    master) printf '%s\n' "$_LF_MASTER" ;; acting) printf '%s\n' "$_LF_ACTING" ;; since) printf '%s\n' "$_LF_SINCE" ;;
    reason_code) printf '%s\n' "$_LF_REASON_CODE" ;; quota_window) printf '%s\n' "$_LF_QUOTA_WINDOW" ;;
    used_percent) printf '%s\n' "$_LF_USED_PERCENT" ;; resume_at) printf '%s\n' "$_LF_RESUME_AT" ;;
    manual) printf '%s\n' "$_LF_MANUAL" ;; reason) _lf_reason_display; printf '\n' ;;
    reason_typed) _lf_reason_typed; printf '\n' ;;
  esac
  return 0
}

# Serialize only the validated projection, including on a legacy state's explicit rewrite.
_lf_state_write() {
  _lf_state_validate
  [[ -n "$_LF_MASTER" && -n "$_LF_ACTING" && -n "$_LF_REASON_CODE" ]] || return 1
  printf 'master=%s\nacting=%s\nsince=%s\nreason_code=%s\nquota_window=%s\nused_percent=%s\nresume_at=%s\nmanual=%s\n' \
    "$_LF_MASTER" "$_LF_ACTING" "$_LF_SINCE" "$_LF_REASON_CODE" "$_LF_QUOTA_WINDOW" "$_LF_USED_PERCENT" "$_LF_RESUME_AT" "$_LF_MANUAL" | _lf_state_io write "$1"
}

# lf_active <root>: a relay is running (state present, acting tool differs from the master).
lf_active() {
  local m a
  [[ -f "$(lf_file "$1")" ]] || return 1
  m="$(lf_get "$1" master)"; a="$(lf_get "$1" acting)"
  [[ -n "$m" && -n "$a" && "$a" != "$m" ]]
}

# lf_enabled: lead_failover is not off and LOOMY_NO_SWITCH is not 1.
lf_enabled() {
  [[ "${LOOMY_NO_SWITCH:-}" != "1" ]] || return 1
  [[ "$(loomy_config_get lead_failover 2>/dev/null || true)" != "off" ]]
}

# lf_room_threshold: share below which a tool counts as having room (quota_room, 80 by default).
lf_room_threshold() {
  local v; v="$(loomy_config_get quota_room 2>/dev/null || true)"
  [[ "$v" =~ ^[0-9]+$ ]] && (( v >= 1 && v <= 100 )) || v=80
  echo "$v"
}

# lf_prepare_threshold: the share from which the relay is announced (switch threshold minus 5); empty when switching is off.
lf_prepare_threshold() {
  local s; s="$(ai_switch_threshold)"
  [[ -n "$s" ]] || return 0
  echo $(( s > 5 ? s - 5 : 1 ))
}

# lf_has_room <tool>: on a subscription, below quota_room (no reading counts as room, a reached limit does not);
# a tool used through the API always has room.
lf_has_room() {
  local q m room
  loomy_on_plan "$1" || return 0
  q="$(ai_quota "$1")"
  if printf '%s\n' "$q" | grep -q '^reached'; then return 1; fi
  m="$(ai_quota_max "$1")"
  [[ -n "$m" ]] || return 0
  room="$(lf_room_threshold)"
  (( m < room ))
}

# _lf_other <tool> / _lf_installed <tool>
_lf_other() { if [[ "$1" == "codex" ]]; then echo claude; else echo codex; fi; }
_lf_installed() { if [[ "$1" == "claude" ]]; then ai_has_claude; else ai_has_codex; fi; }

# _lf_reason <tool>: sets typed LF_REASON ("5 h 96 %" for the highest window at or above the threshold, or "limit reached")
# and LF_RESUME_AT (reset of the latest saturated window: all must reset; empty when unknown).
_lf_reason() {
  local th w p r bw="" bp=0 reset="" reached=0
  th="$(ai_switch_threshold)"; th="${th:-95}"
  while read -r w p r; do
    [[ -n "$w" ]] || continue
    if [[ "$w" == "reached" ]]; then reached=1; continue; fi
    ai_uint p; ai_uint r
    if (( p >= th )); then
      if [[ -z "$bw" ]] || (( p > bp )); then bw="$w"; bp="$p"; fi
      if [[ -z "$reset" ]] || (( r > reset )); then reset="$r"; fi
    fi
  done < <(ai_quota "$1")
  LF_RESUME_AT="$reset"
  LF_QUOTA_WINDOW=unknown; LF_USED_PERCENT=null
  case "$bw" in 300) LF_QUOTA_WINDOW=5h ;; 10080) LF_QUOTA_WINDOW=7d ;; 1440) LF_QUOTA_WINDOW=daily ;; esac
  [[ -z "$bw" ]] || LF_USED_PERCENT="$bp"
  if (( ! reached )) && [[ -n "$bw" ]]; then LF_REASON="$(_ai_window_label "$bw") $bp %"
  else
    LF_REASON="$(t "limit reached")"
    # Reached without a saturated window: the latest running reset is when it can end.
    if [[ -z "$reset" ]]; then LF_RESUME_AT="$(ai_quota "$1" | awk '$1 != "reached" { if ($3 > m) m = $3 } END { if (m) print m }')"; fi
  fi
  LF_DISPLAY_REASON="$LF_REASON"
  export -n LF_DISPLAY_REASON
}

# lf_start <root> <master> <acting> <reason> <resume_at> [manual]: records the relay and journals it.
lf_start() {
  local manual="${6:-0}" extra="" resume=null m a reason_code quota_window used_percent
  [[ -d "$1/.loomy" ]] || return 0
  _lf_state_reset
  _LF_MASTER="$2"; _LF_ACTING="$3"; _LF_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  _LF_REASON_CODE=quota; _LF_RESUME_AT="${5:-}"; _LF_MANUAL="$manual"
  if [[ "$manual" == 1 ]]; then _LF_REASON_CODE=manual; extra=',"manual":true'
  else
    _LF_QUOTA_WINDOW="${LF_QUOTA_WINDOW:-unknown}"; _LF_USED_PERCENT="${LF_USED_PERCENT:-null}"
    _lf_state_validate
    _lf_legacy_reason "$4"
    if [[ "$_LF_PARSED_CODE" == quota && "$_LF_PARSED_WINDOW" != unknown ]]; then
      _LF_QUOTA_WINDOW="$_LF_PARSED_WINDOW"; _LF_USED_PERCENT="$_LF_PARSED_PERCENT"
    fi
  fi
  _lf_state_write "$1" || return 0
  [[ -z "$_LF_RESUME_AT" ]] || resume="$_LF_RESUME_AT"
  m="$_LF_MASTER"; a="$_LF_ACTING"; reason_code="$_LF_REASON_CODE"
  quota_window="$_LF_QUOTA_WINDOW"; used_percent="$_LF_USED_PERCENT"
  ai_journal_write "$1" "\"type\":\"lead_failover\",\"master\":\"$m\",\"acting\":\"$a\",\"reason_code\":\"$reason_code\",\"quota_window\":\"$quota_window\",\"used_percent\":$used_percent,\"resume_at\":$resume$extra" || true
  return 0
}

# lf_clear <root>: removes the state, no event.
lf_clear() { rm -f "$(lf_file "$1")" 2>/dev/null || true; return 0; }

# lf_mark_manual <root>: marks an existing relay as user-selected without journaling another handover.
lf_mark_manual() {
  _lf_state_read "$1" || return 0
  _LF_MANUAL=1
  _lf_state_write "$1" || true
  return 0
}

# lf_end <root> [manual]: the master takes the lead back: journals lead_return with the duration, then clears the state.
lf_end() {
  local m a s since_ep dur=0 extra="" reason_code=available quota_window used_percent
  _lf_state_read "$1" || return 0
  [[ "${2:-$_LF_MANUAL}" != 1 ]] || extra=',"manual":true'
  [[ -z "$extra" ]] || reason_code=manual
  m="$_LF_MASTER"; a="$_LF_ACTING"; s="$_LF_SINCE"
  quota_window="$_LF_QUOTA_WINDOW"; used_percent="$_LF_USED_PERCENT"
  # Tool names only (the state may come from a cloned repository): they are written into a JSON event.
  [[ -n "$m" ]] || m=unknown; [[ -n "$a" ]] || a=unknown
  since_ep="$(ai_ts_epoch "$s")"
  [[ -n "$since_ep" ]] && dur=$(( $(date +%s) - since_ep ))
  ai_journal_write "$1" "\"type\":\"lead_return\",\"master\":\"$m\",\"acting\":\"$a\",\"duration_s\":$dur,\"reason_code\":\"$reason_code\",\"quota_window\":\"$quota_window\",\"used_percent\":$used_percent$extra" || true
  lf_clear "$1"
}

# lf_master_ready <root>: the master has room again, or its saturated window has reset.
lf_master_ready() {
  local m r now
  m="$(lf_get "$1" master)"; r="$(lf_get "$1" resume_at)"; now="$(date +%s)"
  [[ -n "$m" ]] || return 0
  if [[ "$r" =~ ^[0-9]+$ ]] && (( now >= r )); then return 0; fi
  lf_has_room "$m"
}

# lf_time <epoch>: HH:MM local.
lf_time() { date -r "$1" +%H:%M 2>/dev/null || date -d "@$1" +%H:%M 2>/dev/null || true; }

# lf_decide <root> <master> [--dry] [codex|claude|auto]: prints "<lead tool> <normal|handover|continue|return>" and sets LF_LEAD, LF_KIND,
# LF_MASTER, LF_ACTING, LF_REASON (typed), LF_DISPLAY_REASON (local only), LF_RESUME_AT, LF_SINCE, LF_MANUAL and LF_NOTE
# ("no other tool with room left" when the master is saturated and nothing can take over). Without --dry the decision is recorded.
lf_decide() {
  local root="$1" master="$2" dry="${3:-}" requested="${4:-}" other active=0
  LF_LEAD="$master"; LF_KIND="normal"; LF_MASTER="$master"; LF_ACTING=""; LF_REASON=""; LF_DISPLAY_REASON=""; LF_RESUME_AT=""; LF_SINCE=""; LF_NOTE=""; LF_MANUAL=0
  export -n LF_DISPLAY_REASON
  if lf_active "$root" && [[ "$(lf_get "$root" master)" == "$master" ]]; then
    active=1
    LF_ACTING="$(lf_get "$root" acting)"; LF_REASON="$(lf_get "$root" reason_typed)"; LF_DISPLAY_REASON="$(lf_get "$root" reason)"
    LF_RESUME_AT="$(lf_get "$root" resume_at)"; LF_SINCE="$(lf_get "$root" since)"
    LF_MANUAL="$(lf_get "$root" manual)"; LF_MANUAL="${LF_MANUAL:-0}"
  fi
  # An explicit choice overrides quota decisions for this launch; the chain protects it afterwards.
  if [[ -n "$requested" ]]; then
    [[ "$requested" != auto ]] || requested="$master"
    if [[ "$requested" == "$master" ]]; then
      if (( active )); then
        LF_KIND="return"; LF_MANUAL=1
        [[ "$dry" == "--dry" ]] || lf_end "$root" 1
      elif [[ "$dry" != "--dry" ]]; then lf_clear "$root"; fi
    elif (( active )) && [[ "$requested" == "$LF_ACTING" ]]; then
      LF_KIND="continue"; LF_LEAD="$LF_ACTING"; LF_MANUAL=1
      [[ "$dry" == "--dry" ]] || lf_mark_manual "$root"
    else
      LF_KIND="handover"; LF_LEAD="$requested"; LF_ACTING="$requested"; LF_REASON="manual"; LF_DISPLAY_REASON="$LF_REASON"; LF_RESUME_AT=""; LF_MANUAL=1
      [[ "$dry" == "--dry" ]] || lf_start "$root" "$master" "$requested" manual "" 1
    fi
    echo "$LF_LEAD $LF_KIND"; return 0
  fi
  if (( active )) && { [[ "$LF_MANUAL" == 1 ]] || lf_enabled; }; then
    if { [[ "$LF_MANUAL" != 1 ]] && lf_master_ready "$root"; } ||
      { lf_enabled && ai_quota_saturated "$LF_ACTING" && _lf_installed "$master" && lf_has_room "$master"; }; then
      LF_KIND="return"; LF_LEAD="$master"
      [[ "$dry" == "--dry" ]] || lf_end "$root"
    else LF_KIND="continue"; LF_LEAD="$LF_ACTING"; fi
    echo "$LF_LEAD $LF_KIND"; return 0
  fi
  [[ "$dry" == "--dry" ]] || lf_clear "$root"
  if lf_enabled && ai_quota_saturated "$master"; then
    other="$(_lf_other "$master")"
    if _lf_installed "$other"; then
      if ! loomy_on_plan "$other"; then
        LF_NOTE="$(t "the other tool is on a pay-per-use plan")"
      elif ! ai_quota_saturated "$other" && lf_has_room "$other"; then
        _lf_reason "$master"
        LF_KIND="handover"; LF_LEAD="$other"; LF_ACTING="$other"
        [[ "$dry" == "--dry" ]] || lf_start "$root" "$master" "$other" "$LF_REASON" "$LF_RESUME_AT"
      else LF_NOTE="$(t "no other tool with room left")"; fi
    else LF_NOTE="$(t "no other tool with room left")"; fi
  fi
  echo "$LF_LEAD $LF_KIND"
  return 0
}

# _lf_lock_acquire <path>: wait for the project relay lock, removing a lock older than 30 seconds. Gives up after about
# 40 s (an unwritable .loomy/ must not hang loomy start): the decision then runs unlocked, and the caller removes nothing.
_lf_lock_acquire() {
  local lock="$1" now created mtime age tries=0
  while ! mkdir "$lock" 2>/dev/null; do
    tries=$(( tries + 1 )); (( tries > 40 )) && return 1
    [[ -d "$lock" ]] || { sleep 1 || true; continue; }
    now="$(date +%s)"
    created="$(sed -n '1p' "$lock/created" 2>/dev/null || true)"
    if [[ "$created" =~ ^[0-9]+$ ]]; then age=$(( now - created ))
    else
      mtime="$(date -r "$lock" +%s 2>/dev/null || true)"
      if [[ "$mtime" =~ ^[0-9]+$ ]]; then age=$(( now - mtime )); else age=0; fi
    fi
    if (( age > 30 )); then rm -rf "$lock" 2>/dev/null || true
    else sleep 1 || true; fi
  done
  printf '%s\n' "$(date +%s)" >"$lock/created" 2>/dev/null || true
}

# lf_apply <root> [codex|claude|auto]: serialize and re-run the decision; the lock is removed when this call exits.
lf_apply() {
  local root="$1" master="${LF_MASTER:-}" lock="$1/.loomy/failover.lock"
  [[ -d "$root/.loomy" && -n "$master" ]] || return 0
  if _lf_lock_acquire "$lock"; then
    lf_decide "$root" "$master" "" "${2:-}" >/dev/null
    rm -rf "$lock" 2>/dev/null || true
  else
    lf_decide "$root" "$master" "" "${2:-}" >/dev/null
  fi
  return 0
}

# ---------------------------------------------------------------- notices (hook, session context, display)

# lf_tool_name <tool>: the name shown to the user.
lf_tool_name() { if [[ "$1" == "codex" ]]; then echo "Codex"; else echo "Claude Code"; fi; }

# lf_since_time <root>: HH:MM (local) the active relay started, empty when unknown.
lf_since_time() {
  local e; e="$(ai_ts_epoch "$(lf_get "$1" since)")"
  [[ -n "$e" ]] && lf_time "$e"
  return 0
}

# lf_status_text <root>: one line for loomy status/watch while a relay is active ("" otherwise).
lf_status_text() {
  local m a r at
  lf_active "$1" || return 0
  m="$(lf_get "$1" master)"; a="$(lf_get "$1" acting)"; r="$(lf_get "$1" reason)"; at="$(lf_get "$1" resume_at)"
  if [[ "$(lf_get "$1" manual)" == 1 ]]; then
    t "Lead: %s in place of %s (manual)" "$(lf_tool_name "$a")" "$(lf_tool_name "$m")"
  elif [[ "$at" =~ ^[0-9]+$ ]]; then
    t "Lead: %s in place of %s (quota %s, back around %s)" "$(lf_tool_name "$a")" "$(lf_tool_name "$m")" "$r" "$(lf_time "$at")"
  else
    t "Lead: %s in place of %s (quota %s)" "$(lf_tool_name "$a")" "$(lf_tool_name "$m")" "$r"
  fi
}

# Throttle of the in-session notices: <root>/.loomy/relay.notice, one "<kind> <epoch>" line per kind.
# lf_notice_due <root> <kind>: no notice of that kind in the last 10 minutes.
lf_notice_due() {
  local last now; now="$(date +%s)"
  last="$(awk -v k="$2" '$1 == k { print $2 }' "$1/.loomy/relay.notice" 2>/dev/null | tail -1 || true)"
  [[ "$last" =~ ^[0-9]+$ ]] || return 0
  (( now - last >= 600 ))
}
lf_notice_mark() {
  local f="$1/.loomy/relay.notice" keep=""
  [[ -f "$f" ]] && keep="$(grep -v "^$2 " "$f" 2>/dev/null || true)"
  { [[ -n "$keep" ]] && printf '%s\n' "$keep"; printf '%s %s\n' "$2" "$(date +%s)"; } >"$f" 2>/dev/null || true
  return 0
}

# lf_prompt_notice <root> <tool>: for the prompt hook of <tool> (a message, or nothing). Claude Code only: Codex has no
# per-prompt hook, so its session only learns about the relay at its start (lf_context_lines).
#   prepare  <tool> is the lead and the master, its quota is close to the switch and the other tool can take over
#   return   <tool> is the acting lead and the master has room again
# At most once per 10 minutes per kind and project; never when the tool is used through the API.
lf_prompt_notice() {
  local root="$1" tool="$2" master other max pt name oname
  lf_enabled || return 0
  loomy_on_plan "$tool" || return 0
  name="$(lf_tool_name "$tool")"
  if lf_active "$root"; then
    [[ "$(lf_get "$root" manual)" != 1 ]] || return 0
    [[ "$(lf_get "$root" acting)" == "$tool" ]] || return 0
    lf_master_ready "$root" || return 0
    lf_notice_due "$root" return || return 0
    lf_notice_mark "$root" return
    t "[Loomy] %s has quota again and takes the lead back: finish the current step, write .loomy/docs/HANDOFF.md and update STATE.md for it, commit if allowed, then tell the user to end this session (/exit): Loomy hands back automatically." "$(lf_tool_name "$(lf_get "$root" master)")"
    t " Preserve evidence-backed Dead ends in .loomy/memory/STATE.md and .loomy/memory/DEAD-ENDS.md for the next lead."
    return 0
  fi
  ai_detect_env "$root" 2>/dev/null || true
  ai_resolve lead "${AI_ENV:-}" "${AI_PROFILE:-}" 2>/dev/null || true
  master="${R_FAMILY:-}"
  [[ "$master" == "$tool" ]] || return 0
  pt="$(lf_prepare_threshold)"; [[ -n "$pt" ]] || return 0
  max="$(ai_quota_max "$tool")"; [[ "$max" =~ ^[0-9]+$ ]] || return 0
  (( max >= pt )) || return 0
  other="$(_lf_other "$tool")"; oname="$(lf_tool_name "$other")"
  _lf_installed "$other" && lf_has_room "$other" || return 0
  lf_notice_due "$root" prepare || return 0
  lf_notice_mark "$root" prepare
  t "[Loomy] %s quota at %s %%: finish the current step, write .loomy/docs/HANDOFF.md (From, To, Done, Next) and update .loomy/memory/STATE.md, commit if the brief allows it, then tell the user to end this session (/exit): Loomy continues on %s automatically, and %s takes the lead back once its quota allows." "$name" "$max" "$oname" "$name"
  t " Preserve evidence-backed Dead ends in .loomy/memory/STATE.md and .loomy/memory/DEAD-ENDS.md for the next lead."
  return 0
}

# lf_context_lines <root> <tool>: lines for the session-start context (hook start, Codex), possibly none.
lf_context_lines() {
  local root="$1" tool="$2" m a r at since ev ts ep J
  if lf_active "$root"; then
    m="$(lf_get "$root" master)"; a="$(lf_get "$root" acting)"; r="$(lf_get "$root" reason_typed)"; at="$(lf_get "$root" resume_at)"
    since="$(lf_since_time "$root")"
    if [[ "$(lf_get "$root" manual)" == 1 ]]; then
      t "- Temporary lead: %s in place of %s (manual). Read .loomy/docs/HANDOFF.md if present and .loomy/memory/STATE.md first. Keep this lead until the user selects --lead auto or --lead %s, or its quota requires a relay." "$(lf_tool_name "$a")" "$(lf_tool_name "$m")" "$m"
    elif [[ "$at" =~ ^[0-9]+$ ]]; then
      t "- Temporary lead: %s in place of %s since %s (quota %s); %s takes the lead back once its quota allows (around %s). Read .loomy/docs/HANDOFF.md first." "$(lf_tool_name "$a")" "$(lf_tool_name "$m")" "${since:-?}" "$r" "$(lf_tool_name "$m")" "$(lf_time "$at")"
    else
      t "- Temporary lead: %s in place of %s since %s (quota %s); %s takes the lead back once its quota allows. Read .loomy/docs/HANDOFF.md first." "$(lf_tool_name "$a")" "$(lf_tool_name "$m")" "${since:-?}" "$r" "$(lf_tool_name "$m")"
    fi
    echo
    t "- Shared relay memory: read .loomy/memory/STATE.md (Dead ends) and .loomy/memory/DEAD-ENDS.md if present; never retry a dead end without stating a new reason."; echo
    return 0
  fi
  # No relay: the master back as lead (the last relay event is a lead_return of the last 10 minutes).
  J="$(ai_journal_file "$root")"
  [[ -s "$J" ]] || return 0
  ev="$(grep -E '"type":"lead_(failover|return)"' "$J" 2>/dev/null | tail -1 || true)"
  case "$ev" in *'"type":"lead_return"'*) ;; *) return 0 ;; esac
  ts="$(printf '%s' "$ev" | sed -n 's/.*"ts":"\([^"]*\)".*/\1/p')"; ep="$(ai_ts_epoch "$ts")"
  [[ -n "$ep" ]] && (( $(date +%s) - ep <= 600 )) || return 0
  m="$(printf '%s' "$ev" | sed -n 's/.*"master":"\([^"]*\)".*/\1/p')"; a="$(printf '%s' "$ev" | sed -n 's/.*"acting":"\([^"]*\)".*/\1/p')"
  [[ "$m" == "$tool" && -n "$a" ]] || return 0
  if [[ "$ev" == *'"manual":true'* ]]; then
    t "- Back as lead agent after a manual relay: %s led; read .loomy/docs/HANDOFF.md and .loomy/memory/STATE.md and check its commits." "$(lf_tool_name "$a")"
    echo
    t "- Shared relay memory: read .loomy/memory/STATE.md (Dead ends) and .loomy/memory/DEAD-ENDS.md if present; never retry a dead end without stating a new reason."
    echo; return 0
  fi
  t "- Back as lead agent: %s led during your quota pause; read .loomy/docs/HANDOFF.md and check its commits." "$(lf_tool_name "$a")"
  echo
  t "- Shared relay memory: read .loomy/memory/STATE.md (Dead ends) and .loomy/memory/DEAD-ENDS.md if present; never retry a dead end without stating a new reason."; echo
  return 0
}
