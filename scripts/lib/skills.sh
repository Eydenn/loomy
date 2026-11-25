#!/usr/bin/env bash
# shellcheck disable=SC2034  # library sourced by other scripts
# Official agent skills for a Loomy project (catalog/skills.conf): chosen from the brief at init, suggested from the
# text of each task, analysed before installation, installed from their source at a pinned commit, recorded in
# .loomy/skills.lock (versioned) while the skill folders stay out of Git (they are fetched again on each machine,
# at the commit of the lock). Only the two official sources: github.com/anthropics/skills and github.com/openai/skills.
# Skills under a proprietary licence are never installed on their own, only for Claude, after the user asks.
# Policy: loomy config set skills auto|ask|off (auto: official skills installed on their own, each one announced).
# Bash 3.2. Every public function returns normally and never stops its caller (set -e / set -u callers).

# shellcheck source=xdg.sh
declare -F loomy_xdg_path >/dev/null 2>&1 || source "$(dirname "${BASH_SOURCE[0]}")/xdg.sh"
SKILLS_REPO_anthropic="anthropics/skills"
SKILLS_REPO_openai="openai/skills"
SKILLS_CACHE="$(loomy_xdg_path cache "loomy/skills")"
# Each installation is logged (loomy watch, the agent tree): the log library is loaded when the caller hasn't.
# shellcheck source=journal.sh
declare -F ai_journal_write >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/journal.sh" 2>/dev/null || true
SK_LAST=""   # what the last call did, one line, for the caller to announce

# skills_catalog: the catalog file (the one fetched by loomy update --catalog when newer, otherwise the installed one).
skills_catalog() {
  local base="${LOOMY_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}" u
  u="$(loomy_xdg_path config "loomy/skills.conf")"
  if [[ -f "$u" && ! -L "$u" ]] && [[ "$(sed -n 's/^date=//p' "$u" | head -1)" > "$(sed -n 's/^date=//p' "$base/catalog/skills.conf" 2>/dev/null | head -1)" ]]; then
    echo "$u"; else echo "$base/catalog/skills.conf"; fi
}

# skills_policy: auto, ask or off.
skills_policy() { local p; p="$(loomy_config_get skills 2>/dev/null || true)"; case "$p" in ask|off) echo "$p" ;; *) echo auto ;; esac; }

# _sk_valid <name>: a plain skill name (letters, digits, dashes), nothing that could be a path.
_sk_valid() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]]; }

# _sk_source_ok <source>: one of the two official sources, by exact name (never used to build a variable name otherwise).
_sk_source_ok() { case "$1" in anthropic|openai) return 0 ;; *) return 1 ;; esac; }

# _sk_row_ok <line> [lock]: a well-formed catalog or lock row (name|source|path|commit|license|…): valid name, official
# source, plain path, hex commit, plain licence and, for a lock row, an ISO date. The lock is versioned (a cloned
# repository controls it): nothing of an invalid row is ever used, no fetch, no command.
_sk_row_ok() {
  local n s p c l d
  IFS='|' read -r n s p c l d _ <<<"$1"
  _sk_valid "$n" && _sk_source_ok "$s" || return 1
  [[ "$p" =~ ^[A-Za-z0-9._/-]+$ && "$p" != *..* && "$c" =~ ^[0-9a-f]{7,40}$ && "$l" =~ ^[A-Za-z0-9.+-]{0,40}$ ]] || return 1
  [[ -z "${2:-}" ]] || [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]
}

# _sk_clean <text>: the text without control characters (lock fields reach terminals and agent context).
_sk_clean() { printf '%s' "$1" | ai_ctl_strip; }

# skills_line <name>: the catalog line of a skill (name|source|path|commit|license|auto|keywords|summary).
skills_line() { _sk_valid "$1" || return 0; grep -v '^#' "$(skills_catalog)" | grep -v '^date=' | awk -F'|' -v n="$1" '$1 == n { print; exit }'; }

# skills_lock_line <root> <name>: a locally readable lock row, without migration.
# New rows: name|source|path|commit|license|date|reason_code|analysis_code|script_count|network|deletes|commands|credentials.
# Reason: user, project[:<closed type>], task:<positive ID>, legacy, unknown. Analysis: scanned, legacy, unknown.
# Counts are unsigned decimal or unknown; capability flags are yes, no, unknown. The first six columns stay stable.
skills_lock_line() { _sk_valid "$2" || return 0; _sk_lock_read "$1" "$2"; }

# skills_installed <root> <name>: true when the lock holds it.
skills_installed() { [[ -n "$(skills_lock_line "$1" "$2")" ]]; }

# _sk_brief <root> <key>: a value of the project's brief.
_sk_brief() { sed -n "s/^$2: *//p" "$1/.loomy/brief.md" 2>/dev/null | head -1 | tr -d '"'; }

# skills_auto_for_values <type> <traits CSV> <detail1 CSV>: matching names in catalog order, without a brief.
# NUL-framed stdin preserves literal newlines/backslashes and keeps arbitrary values out of external argv/scratch.
skills_auto_for_values() {
  builtin printf '%s\0' "${1:-}" "${2:-}" "${3:-}" | perl -e '
    my @input;
    { local $/="\0";
      @input=map { my $v=<STDIN>; exit unless defined($v) && $v =~ s/\0\z//; $v } 1..3;
    }
    my ($type,$traits,$detail1)=@input;
    my %traits=map {$_=>1} split /,/,$traits;
    my %detail1=map {$_=>1} split /,/,$detail1;
    open my $catalog,"<",$ARGV[0] or exit;
    while (my $row=<$catalog>) {
      next if $row =~ /\A(?:#|date=)/;
      chomp $row; my @fields=split /\|/,$row,-1;
      next if !length($fields[5]//"") || $fields[5] eq "no" || ($fields[4]//"") eq "proprietary";
      my $ok=1;
      for my $clause (split /;/,$fields[5],-1) {
        my ($key,$values)=split /=/,$clause,-1; my $hit=0;
        for my $value (split /,/,$values//"") {
          $hit=1 if $key eq "type" && $value eq $type;
          $hit=1 if $key eq "trait" && $traits{$value};
          $hit=1 if $key eq "detail1" && $detail1{$value};
        }
        $ok=0 unless $hit;
      }
      print "$fields[0]\n" if $ok;
    }' "$(skills_catalog)"
  return 0
}

# skills_auto_for <root>: compatibility wrapper for an existing brief, including the legacy traits fallback.
skills_auto_for() {
  local r="$1" type traits d1
  export -n type traits d1
  type="$(_sk_brief "$r" type)"; traits="$(_sk_brief "$r" traits)"; [[ -n "$traits" ]] || traits="$(_sk_brief "$r" sensitive)"
  d1="$(_sk_brief "$r" detail1)"
  skills_auto_for_values "$type" "$traits" "$d1"
  return 0
}

# skills_suggest <root> <text> [max]: skills whose keywords appear in the text as whole words, best first, not
# installed yet.
skills_suggest() {
  local r="$1" txt max="${3:-2}"
  export -n txt
  # Lower case; every character that isn't a letter, a digit or . + # becomes a space: keywords match whole words.
  txt="$(builtin printf '%s' "$2" | tr '[:upper:]' '[:lower:]' | sed 's/[^[:alnum:]àâäçéèêëîïôöùûüÿœ.+#]/ /g')"
  builtin printf '%s\0' " $txt " | perl -e '
    my $text;
    { local $/="\0"; $text=<STDIN>; exit unless defined($text) && $text =~ s/\0\z// }
    open my $catalog,"<",$ARGV[0] or exit;
    while (my $row=<$catalog>) {
      next if $row =~ /\A(?:#|date=)/;
      chomp $row; my @fields=split /\|/,$row,-1; my $score=0;
      for my $keyword (split /,/,$fields[6]//"") {
        $keyword =~ s/^ +| +$//g;
        $score+=(index($keyword," ")>=0 ? 2 : 1) if length($keyword)>=2 && index($text," $keyword ")>=0;
      }
      print "$score|$fields[0]\n" if $score>0;
    }' "$(skills_catalog)" | sort -t'|' -k1,1nr | cut -d'|' -f2 | while IFS= read -r n; do
        skills_installed "$r" "$n" || echo "$n"
      done | head -n "$max"
  return 0
}

# _sk_dirs <root> <license>: the folders the agents of this project read (.claude/skills for Claude, .agents/skills
# for Codex). A proprietary skill only goes to Claude's folder.
_sk_dirs() {
  local mode lead; mode="$(_sk_brief "$1" ai_mode)"; lead="$(_sk_brief "$1" ai_lead)"
  if [[ "${2:-}" == proprietary ]]; then echo ".claude/skills"; return 0; fi
  if [[ "$mode" == "SOLO" ]]; then
    if [[ "$lead" == codex ]]; then echo ".agents/skills"; else echo ".claude/skills"; fi
  else echo ".claude/skills"; echo ".agents/skills"; fi
}

# _sk_safe_dir <root> <relative path>: true when no part of the path is a symbolic link (writes stay in the project).
_sk_safe_dir() {
  local p="$1" part rest="$2"
  [[ -L "$p" ]] && return 1
  while [[ -n "$rest" ]]; do
    part="${rest%%/*}"; if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    p="$p/$part"; [[ -L "$p" ]] && return 1
  done
  return 0
}

# _sk_archive_ok <archive>: a readable gzip tar with no absolute path, no "..", no link.
_sk_archive_ok() {
  local list
  list="$(tar -tzvf "$1" 2>/dev/null)" || return 1
  [[ -n "$list" ]] || return 1
  printf '%s\n' "$list" | grep -qE '^[lh]' && return 1
  tar -tzf "$1" 2>/dev/null | grep -qE '(^/|(^|/)\.\.(/|$))' && return 1
  return 0
}

# _sk_fetch <source> <path> <commit> <dest>: the skill folder at that commit, from the cached archive of its
# repository (codeload, or gh). LOOMY_SKILLS_FIXTURES=<dir> serves <dir>/<source>/<path> (tests).
_sk_fetch() {
  local src="$1" path="$2" commit="$3" dest="$4" repo arch top part
  _sk_source_ok "$src" || return 1
  [[ "$commit" =~ ^[0-9a-f]{7,40}$ && "$path" =~ ^[A-Za-z0-9._/-]+$ && "$path" != *..* ]] || return 1
  if [[ -n "${LOOMY_SKILLS_FIXTURES:-}" ]]; then
    [[ -d "$LOOMY_SKILLS_FIXTURES/$src/$path" ]] || return 1
    mkdir -p "$dest" && cp -R "$LOOMY_SKILLS_FIXTURES/$src/$path/." "$dest/"; return $?
  fi
  repo="SKILLS_REPO_$src"; repo="${!repo:-}"; [[ -n "$repo" ]] || return 1
  [[ -L "$SKILLS_CACHE" ]] && return 1
  loomy_mkdir_private "$SKILLS_CACHE" || return 1
  arch="$SKILLS_CACHE/${repo//\//-}-$commit.tar.gz"
  [[ -L "$arch" ]] && return 1
  # A cached archive that doesn't check out is fetched again.
  if [[ -s "$arch" ]] && ! _sk_archive_ok "$arch"; then rm -f "$arch"; fi
  if [[ ! -s "$arch" ]]; then
    part="$(mktemp "$SKILLS_CACHE/.download.XXXXXX")" || return 1
    if ! curl -fsSL "https://codeload.github.com/$repo/tar.gz/$commit" -o "$part" 2>/dev/null \
       && ! { command -v gh >/dev/null 2>&1 && gh api "repos/$repo/tarball/$commit" >"$part" 2>/dev/null; }; then
      rm -f "$part"; return 1
    fi
    _sk_archive_ok "$part" || { rm -f "$part"; return 1; }
    mv -f "$part" "$arch" || { rm -f "$part"; return 1; }
  fi
  top="$(tar -tzf "$arch" 2>/dev/null | head -1 | cut -d/ -f1)"; [[ -n "$top" ]] || return 1
  mkdir -p "$dest" || return 1
  if ! tar -xzf "$arch" -C "$dest" --strip-components="$(( $(printf '%s' "$path" | tr -cd '/' | wc -c) + 2 ))" "$top/$path" 2>/dev/null; then
    rm -f "$arch"; return 1
  fi
  return 0
}

# _sk_analyse_values <folder>: typed facts about shipped code, never generated analysis prose.
_sk_analyse_values() {
  local d="$1" n net=no del=no run=no cred=no files
  export -n files
  files="$(find "$d" -type f \( -name '*.py' -o -name '*.sh' -o -name '*.js' -o -name '*.ts' -o -name '*.mjs' -o -name '*.rb' \) 2>/dev/null)"
  n="$(printf '%s' "$files" | grep -c . || true)"
  if [[ -n "$files" ]]; then
    printf '%s\n' "$files" | tr '\n' '\0' | xargs -0 grep -qsE 'curl |wget |requests\.(get|post)|urllib|fetch\(|http\.client|axios' && net=yes
    printf '%s\n' "$files" | tr '\n' '\0' | xargs -0 grep -qsE 'rm -rf|shutil\.rmtree|os\.remove|unlink\(|fs\.rm' && del=yes
    printf '%s\n' "$files" | tr '\n' '\0' | xargs -0 grep -qsE 'subprocess|child_process|os\.system|eval\(|exec\(' && run=yes
  fi
  # Credentials the skill asks the user for (an environment variable such as SENTRY_AUTH_TOKEN), read in its
  # instructions only: its reference documents quote keys as examples.
  grep -qsE '(^|[^A-Za-z0-9_])[A-Z][A-Z0-9]*_(AUTH_TOKEN|API_KEY|ACCESS_TOKEN|API_TOKEN)([^A-Za-z0-9_]|$)' "$d/SKILL.md" && cred=yes
  builtin printf 'scanned|%s|%s|%s|%s|%s' "$n" "$net" "$del" "$run" "$cred"
}

# _sk_t: libraries also work when the caller has not loaded the interface translator.
_sk_t() { if declare -F t >/dev/null; then t "$@"; else builtin printf -- "$@"; fi; }

# _sk_project <reason|read|validated|display|rewrite> [file] [name]: raw values enter only through stdin.
# Rewrite projects every retained row before it reaches the atomic sibling, including old prose rows.
_sk_project() {
  local rc=0
  perl -e '
    use strict;
    use warnings;
    use Cwd qw(abs_path);
    use Encode qw(decode encode);
    use Fcntl qw(:DEFAULT :mode O_NOFOLLOW O_NONBLOCK);
    use IO::Handle;
    use Time::HiRes qw(stat lstat);
    my ($max_bytes,$max_line,$max_lines)=(262144,4096,1024);
    sub invalid { die "SKILLS_LOCK_ERROR:$_[0]\n" }
    sub rows {
      my ($raw)=@_;
      invalid(66) if length($raw)>$max_bytes;
      my @rows=split /\n/,$raw,-1; pop @rows if @rows && $rows[-1] eq "";
      invalid(68) if @rows>$max_lines;
      invalid(67) if grep {length($_)>$max_line} @rows;
      return @rows;
    }
    sub reason {
      my ($value)=@_; $value //= "";
      return $value if $value =~ /\A(?:user|project|legacy|unknown|task:[1-9][0-9]{0,17}|project:(?:web|site|api|data|ai|mobile|desktop|cli|emails|custom))\z/;
      return "user" if $value eq "added by the user" || $value eq "ajoutée par l\x27utilisateur";
      return "task:$1" if $value =~ /\Atask #([1-9][0-9]{0,17}): /;
      return "task:$1" if $value =~ /\Atâche #([1-9][0-9]{0,17}) : /;
      return "project:$1" if $value =~ /\Aproject (web|site|api|data|ai|mobile|desktop|cli|emails|custom): /;
      return "project:$1" if $value =~ /\Aprojet (web|site|api|data|ai|mobile|desktop|cli|emails|custom) : /;
      return length($value) ? "legacy" : "unknown";
    }
    sub uint {
      my ($value)=@_; return "unknown" unless defined($value) && $value =~ /\A[0-9]{1,10}\z/;
      $value =~ s/\A0+(?=[0-9])//; return $value;
    }
    sub flag { return defined($_[0]) && $_[0] =~ /\A(?:yes|no|unknown)\z/ ? $_[0] : "unknown" }
    sub project {
      my ($row)=@_; $row =~ s/\r?\n\z//;
      return "" if $row eq "";
      my @f=split /\|/,$row,-1;
      invalid(65) unless @f>=6
        && $f[0] =~ /\A[a-z0-9][a-z0-9-]{0,63}\z/
        && $f[1] =~ /\A(?:anthropic|openai)\z/
        && length($f[2])<=256 && $f[2] =~ /\A[A-Za-z0-9._\/-]+\z/ && $f[2] !~ /\.\./ && $f[2] !~ m{\A/}
        && $f[3] =~ /\A[0-9a-f]{7,40}\z/
        && $f[4] =~ /\A[A-Za-z0-9][A-Za-z0-9.+-]{0,63}\z/
        && $f[5] =~ /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/;
      my @facts=("legacy",("unknown")x5);
      if (@f==13 && $f[7] =~ /\A(?:scanned|legacy|unknown)\z/) {
        @facts=($f[7],uint($f[8]),map {flag($_)} @f[9..12]);
      } elsif (@f==8 && $f[7] =~ /\A([0-9]{1,10}) script\(s\) · network (yes|no) · deletes files (yes|no) · runs commands (yes|no)( · credentials)?\z/) {
        my @old=($1,$2,$3,$4,defined($5) ? "yes" : "no");
        @facts=("legacy",uint($old[0]),@old[1..4]);
      }
      return join("|",@f[0..5],reason($f[6]),@facts)."\n";
    }
    sub same {
      my ($a,$b)=@_; return !@$a && !@$b if !@$a || !@$b;
      return !grep {$a->[$_] != $b->[$_]} (0,1,2,3,4,7,9,10);
    }
    sub regular {
      my ($path)=@_; my @s=lstat($path); return \@s unless @s;
      die "Unsafe skills lock file.\n" unless S_ISREG($s[2]) && $s[3]==1 && $s[4]==$< && !($s[2]&0002);
      invalid(66) if $s[7]>$max_bytes;
      return \@s;
    }
    sub read_lock {
      my ($lock,$before)=@_; my $raw="";
      while (length($raw)<=$max_bytes) {
        my $n=sysread($lock,my $chunk,$max_bytes+1-length($raw));
        die "Skills lock read failed.\n" unless defined($n);
        last unless $n; $raw.=$chunk;
      }
      rows($raw);
      die "Skills lock changed.\n" unless same($before,[stat($lock)]);
      return $raw;
    }
    sub directory {
      my ($path,$expected)=@_; my @s=lstat($path);
      die "Unsafe skills lock directory.\n" unless @s && S_ISDIR($s[2]) && $s[4]==$< && !($s[2]&0002);
      die "Skills lock directory changed.\n" if $expected && ($s[0]!=$expected->[0] || $s[1]!=$expected->[1]);
      return \@s;
    }
    my $complete=eval {
    my $mode=shift @ARGV;
    my $input;
    { local $/="\0"; $input=<STDIN> }
    die "Invalid skills lock input.\n" unless defined($input) && $input =~ s/\0\z//;
    if ($mode eq "reason") { print reason($input) or die "Skills reason output failed.\n"; exit }
    if ($mode =~ /\A(?:read|validated|display)\z/) {
      my ($file,$name)=@ARGV; $name //= "";
      die "Invalid skills lock name.\n" unless $name eq "" || $name =~ /\A[a-z0-9][a-z0-9-]{0,63}\z/;
      my $before=regular($file); exit 0 unless @$before;
      sysopen my $lock,$file,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or die "Skills lock read failed.\n";
      die "Skills lock changed.\n" unless same($before,[stat($lock)]);
      my $raw=read_lock($lock,$before);
      die "Skills lock changed.\n" unless same($before,regular($file));
      close $lock or die "Skills lock close failed.\n";
      my @rows=rows($raw);
      project($_) for $mode eq "validated" ? @rows : ();
      @rows=grep {(split /\|/,$_,2)[0] eq $name} @rows if length($name);
      @rows=($rows[0]) if length($name) && @rows;
      for my $row (@rows) {
        if ($mode eq "display") {
          $row=decode("UTF-8",$row,sub {join "",map {$_>=0x80 && $_<=0x9f ? "" : "\x{fffd}"} @_});
          $row =~ s/[\x00-\x1f\x7f-\x9f]//g;
          $row=encode("UTF-8",$row);
        }
        print "$row\n" or die "Skills lock output failed.\n";
      }
      exit 0;
    }
    die "Invalid skills lock operation.\n" unless $mode eq "rewrite";
    my ($file,$name)=@ARGV;
    die "Invalid skills lock name.\n" unless $name eq "" || $name =~ /\A[a-z0-9][a-z0-9-]{0,63}\z/;
    my $replacement=length($input) ? project($input) : "";
    die "Invalid skills lock replacement.\n" if length($replacement) && (split /\|/,$replacement,2)[0] ne $name;
    my $dir=$file; $dir =~ s{/skills\.lock\z}{} or die "Invalid skills lock path.\n";
    my $parent=directory($dir);
    $dir=abs_path($dir) // die "Skills lock directory unavailable.\n";
    directory($dir,$parent);
    sysopen my $dh,$dir,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or die "Skills lock directory unavailable.\n";
    my @opened=stat($dh);
    die "Skills lock directory changed.\n" unless @opened && $opened[0]==$parent->[0] && $opened[1]==$parent->[1];
    chdir $dh or die "Skills lock directory unavailable.\n";
    directory($dir,$parent);
    my $before=regular("skills.lock"); my $lock;
    if (@$before) {
      sysopen $lock,"skills.lock",O_RDONLY|O_NOFOLLOW|O_NONBLOCK or die "Skills lock read failed.\n";
      die "Skills lock changed.\n" unless same($before,[stat($lock)]);
    }
    my $result=""; my $count=0;
    for my $row ($lock ? rows(read_lock($lock,$before)) : ()) {
      next if length($name) && (split /\|/,$row,2)[0] eq $name;
      $result.=project($row); ++$count if length($row);
      invalid(66) if length($result)>$max_bytes;
    }
    $result.=$replacement; ++$count if length($replacement);
    invalid(66) if length($result)>$max_bytes;
    invalid(68) if $count>$max_lines;
    sysopen my $random,"/dev/urandom",O_RDONLY|O_NOFOLLOW or die "Skills lock random source unavailable.\n";
    my $nonce="";
    while (length($nonce)<12) {
      my $n=sysread($random,my $bytes,12-length($nonce)); die "Skills lock random source unavailable.\n" unless defined($n) && $n>0;
      $nonce.=$bytes;
    }
    close $random or die "Skills lock random source unavailable.\n";
    my $tmp=".skills.lock.".unpack("H*",$nonce); my $mask=umask 0077;
    my $created=sysopen(my $out,$tmp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600); umask $mask;
    die "Skills lock write failed.\n" unless $created;
    my $owned=[stat($out)];
    my $ok=eval {
      die "Unsafe skills lock file.\n" unless @$owned && S_ISREG($owned->[2]) && $owned->[3]==1 && $owned->[4]==$< && ($owned->[2]&0777)==0600;
      if ($lock) {
        die "Skills lock changed.\n" unless same($before,[stat($lock)]) && same($before,regular("skills.lock"));
        close $lock or die "Skills lock close failed.\n";
      }
      print {$out} $result or die "Skills lock write failed.\n";
      $out->flush && $out->sync or die "Skills lock write failed.\n";
      my $written=[stat($out)]; close $out or die "Skills lock close failed.\n";
      directory($dir,$parent);
      die "Skills lock changed.\n" unless same($written,regular($tmp)) && same($before,regular("skills.lock"));
      rename $tmp,"skills.lock" or die "Skills lock write failed.\n";
      $dh->sync or invalid(69);
      1;
    }; my $error=$@;
    close $out if defined(fileno($out));
    if (!$ok) {
      my @remaining=lstat($tmp);
      unlink $tmp if @remaining && $remaining[0]==$owned->[0] && $remaining[1]==$owned->[1];
      die $error;
    }
    1;
    }; my $error=$@;
    if (!$complete) { exit $1 if $error =~ /\ASKILLS_LOCK_ERROR:([0-9]+)\n\z/; die $error }
  ' "$@" || rc=$?
  case "$rc" in
    65) _sk_t "Invalid skills lock row. Correct or remove invalid rows in .loomy/skills.lock, then retry." >&2; builtin printf '\n' >&2 ;;
    66) _sk_t "Skills lock exceeds 256 KiB. Reduce .loomy/skills.lock, then retry." >&2; builtin printf '\n' >&2 ;;
    67) _sk_t "Skills lock has a line longer than 4096 bytes. Shorten that line in .loomy/skills.lock, then retry." >&2; builtin printf '\n' >&2 ;;
    68) _sk_t "Skills lock exceeds 1024 lines. Reduce .loomy/skills.lock, then retry." >&2; builtin printf '\n' >&2 ;;
    69) _sk_t "Skills lock was replaced, but its directory could not be synchronized." >&2; builtin printf '\n' >&2 ;;
  esac
  return "$rc"
}

# _sk_lock_read <root> [name] [read|validated|display]: bounded, read-only lock access.
_sk_lock_read() {
  [[ -L "$1/.loomy" || -L "$1/.loomy/skills.lock" ]] && return 1
  builtin printf '\0' | _sk_project "${3:-read}" "$1/.loomy/skills.lock" "${2:-}"
}

# skills_reason_code <reason>: only the installation origin and a structural task ID survive.
skills_reason_code() { local reason="${1:-}"; export -n reason; builtin printf '%s\0' "$reason" | _sk_project reason; }

# skills_reason_display <code>: local translated display, with legacy text readable until an explicit rewrite.
skills_reason_display() {
  case "${1:-}" in
    user) _sk_t "added by the user" ;;
    project) _sk_t "project setup" ;;
    project:*) local type="${1#project:}"; case "$type" in web|site|api|data|ai|mobile|desktop|cli|emails|custom) _sk_t "project %s" "$type" ;; *) _sk_t "unknown installation reason" ;; esac ;;
    task:*) local id="${1#task:}"; if [[ "$id" =~ ^[1-9][0-9]{0,17}$ ]]; then _sk_t "task #%s" "$id"; else _sk_t "unknown installation reason"; fi ;;
    legacy) _sk_t "legacy installation" ;;
    unknown|"") _sk_t "unknown installation reason" ;;
    *) _sk_t "unknown installation reason" ;;
  esac
}

# skills_analysis_display <code|count|network|deletes|commands|credentials>: only typed facts are formatted.
skills_analysis_display() {
  local code n net del run cred
  export -n code n net del run cred
  IFS='|' read -r code n net del run cred < <(builtin printf '%s\n' "$1")
  case "$code" in scanned|legacy|unknown) ;; *) _sk_t "analysis unavailable"; return 0 ;; esac
  [[ "$n" =~ ^[0-9]{1,10}$ ]] || n=unknown
  case "$net" in yes|no) ;; *) net=unknown ;; esac
  case "$del" in yes|no) ;; *) del=unknown ;; esac
  case "$run" in yes|no) ;; *) run=unknown ;; esac
  case "$cred" in yes|no) ;; *) cred=unknown ;; esac
  if [[ "$n|$net|$del|$run|$cred" == unknown\|unknown\|unknown\|unknown\|unknown ]]; then _sk_t "analysis unavailable"; return 0; fi
  _sk_t "%s script(s) · network %s · deletes files %s · runs commands %s" "$( _sk_t "$n" )" "$( _sk_t "$net" )" "$( _sk_t "$del" )" "$( _sk_t "$run" )"
  if [[ "$cred" == yes ]]; then _sk_t " · credentials"; elif [[ "$cred" == unknown ]]; then _sk_t " · credentials %s" "$( _sk_t unknown )"; fi
}

# skills_analyse <folder>: retain the readable API; persistence uses the typed scanner directly.
skills_analyse() { skills_analysis_display "$(_sk_analyse_values "$1")"; }

# _sk_with_lock <root> <command…>: runs the command with the project's skills lock held (one writer at a time).
_sk_with_lock() {
  local r="$1" l i=0 rc; shift
  l="$r/.loomy/skills.lock.d"
  while ! mkdir "$l" 2>/dev/null; do
    i=$(( i + 1 ))
    if (( i > 50 )); then rm -rf "$l"; mkdir "$l" 2>/dev/null || return 1; break; fi
    sleep 0.1
  done
  if "$@"; then rc=0; else rc=$?; fi
  rmdir "$l" 2>/dev/null
  return $rc
}

# _sk_lock_write <root> <name> [line]: the lock without that skill, plus the new line when given.
_sk_lock_write() {
  local r="$1" name="$2" line="${3:-}" f
  export -n line
  f="$r/.loomy/skills.lock"
  [[ -L "$f" || -L "$r/.loomy" ]] && return 1
  builtin printf '%s\0' "$line" | _sk_project rewrite "$f" "$name"
}

# skills_lock_rewrite <root>: explicit operations adopt old rows; ordinary readers never do.
skills_lock_rewrite() {
  [[ -L "$1/.loomy" || -L "$1/.loomy/skills.lock" ]] && return 1
  [[ -e "$1/.loomy/skills.lock" && ! -f "$1/.loomy/skills.lock" ]] && return 1
  [[ -f "$1/.loomy/skills.lock" ]] || return 0
  _sk_with_lock "$1" _sk_lock_write "$1" ""
}

# _sk_gitignore <root> <entry>: the entry in .gitignore once (created when missing, a newline added when needed).
# Inserted before Loomy's managed history block when there is one: the block stays last (the project repair would
# otherwise move it back below, changing .gitignore after every skill install).
_sk_gitignore() {
  local f="$1/.gitignore" tmp
  [[ -L "$f" || -L "$1" ]] && return 0
  grep -qxF "$2" "$f" 2>/dev/null && return 0
  if grep -q '^# >>> Loomy: local history' "$f" 2>/dev/null; then
    # Exclusive, unpredictable name in the same directory: a planted link can never be followed.
    tmp="$(mktemp "$f.XXXXXX")" || return 0
    # Above the blank line that separates the block, so the block keeps its exact layout.
    awk -v e="$2" '
      held { if (!done && /^# >>> Loomy: local history/) { print e; done = 1 } print hl; held = 0 }
      !done && /^$/ { hl = $0; held = 1; next }
      !done && /^# >>> Loomy: local history/ { print e; print ""; done = 1 }
      { print }
      END { if (held) print hl }' "$f" >"$tmp" && mv "$tmp" "$f" && return 0
    rm -f "$tmp"
  fi
  if [[ -s "$f" && -n "$(tail -c1 "$f")" ]]; then printf '\n' >>"$f"; fi
  printf '%s\n' "$2" >>"$f"
}

# skills_install <root> <name> <reason> [force] [lock]: fetches, analyses and installs one skill. "force": asked by the
# user (credentials and proprietary licences accepted); "lock": source, path and commit taken from the lock (sync).
# SK_LAST says what happened. Returns 0 only when the skill is in place in every folder.
skills_install() { local rc=0; SK_LAST=""; _sk_install "$@" || rc=1; return $rc; }
_sk_install() {
  local r="$1" name="$2" reason="$3" force="${4:-}" fromlock="${5:-}" line cline src path commit lic tmp an d n=0 dirs
  export -n reason line an
  _sk_valid "$name" || { SK_LAST="$name: invalid name"; return 1; }
  [[ -d "$r/.loomy" && ! -L "$r/.loomy" ]] || { SK_LAST="$name: not a Loomy project"; return 1; }
  if [[ -n "$fromlock" ]]; then
    # Sync: the source, path and commit of the lock, so another clone gets exactly the same skill.
    line="$(_sk_lock_read "$r" "$name" validated)" || return 1; [[ -n "$line" ]] || return 1
    # Bound to the catalog: source, path and licence must be the catalog's (a claimed licence never lifts a gate). Only the
    # commit may differ, to give another clone the same version. Residual: it may be a commit of a fork of that source.
    cline="$(skills_line "$name")"
    [[ "$(printf '%s' "$line" | cut -d'|' -f2,3,5)" == "$(printf '%s' "$cline" | cut -d'|' -f2,3,5)" && -n "$cline" ]] \
      || { SK_LAST="$name: lock row differs from the catalog"; return 1; }
  else
    line="$(skills_line "$name")"; [[ -n "$line" ]] || { SK_LAST="$name: not in the catalog"; return 1; }
  fi
  IFS='|' read -r _ src path commit lic _ < <(builtin printf '%s\n' "$line")
  reason="$(skills_reason_code "$reason")" || return 1
  if [[ "$lic" == proprietary && -z "$force" ]]; then SK_LAST="$name: proprietary licence, installed only on request (loomy skills add $name)"; return 1; fi
  if skills_installed "$r" "$name" && [[ -z "$force" ]]; then return 0; fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/loomy-skill.XXXXXX")" || return 1
  if ! _sk_fetch "$src" "$path" "$commit" "$tmp/s" || [[ ! -f "$tmp/s/SKILL.md" || -L "$tmp/s/SKILL.md" ]] || [[ -n "$(find "$tmp/s" -type l 2>/dev/null | head -1)" ]]; then
    rm -rf "$tmp"; SK_LAST="$name: download failed or not a valid skill"; return 1
  fi
  an="$(_sk_analyse_values "$tmp/s")"
  if [[ "$an" == *\|yes && -z "$force" ]]; then rm -rf "$tmp"; SK_LAST="$name: needs credentials, installed only on request (loomy skills add $name)"; return 1; fi
  dirs="$(_sk_dirs "$r" "$lic")"
  for d in $dirs; do
    _sk_safe_dir "$r" "$d/$name" || continue
    _sk_safe_dir "$r" "$d/$name.loomy-new" || continue
    mkdir -p "$r/$d" || continue
    rm -rf "${r:?}/$d/${name:?}.loomy-new"
    cp -R "$tmp/s" "$r/$d/$name.loomy-new" || continue
    rm -rf "${r:?}/$d/${name:?}"
    mv "$r/$d/$name.loomy-new" "$r/$d/$name" || continue
    # Out of Git: licences may forbid redistribution; the lock brings them back on another machine.
    _sk_gitignore "$r" "/$d/$name/"
    n=$(( n + 1 ))
  done
  rm -rf "$tmp"
  if [[ "$n" -ne "$(printf '%s\n' "$dirs" | grep -c .)" ]]; then SK_LAST="$name: not written in every skills folder (symbolic link?)"; return 1; fi
  _sk_with_lock "$r" _sk_lock_write "$r" "$name" "$name|$src|$path|$commit|$lic|$(date +%Y-%m-%d)|$reason|$an" || { SK_LAST="$name: lock not written"; return 1; }
  ai_journal_write "$r" "\"type\":\"skill\",\"event\":\"$( [[ -n "$fromlock" ]] && echo restored || echo added)\",\"name\":\"$name\",\"source\":\"$src\",\"reason_code\":\"installed\"" 2>/dev/null || true
  SK_LAST="$name ($src${lic:+, $lic}): $(skills_reason_display "$reason") · $(skills_analysis_display "$an")"
  return 0
}

# skills_remove <root> <name>: only a skill of the lock or the catalog, only in the project's skills folders.
skills_remove() {
  local r="$1" name="$2" d
  SK_LAST=""
  _sk_valid "$name" || { SK_LAST="$name: invalid name"; return 1; }
  if ! skills_installed "$r" "$name" && [[ -z "$(skills_line "$name")" ]]; then SK_LAST="$name: unknown skill"; return 1; fi
  for d in .claude/skills .agents/skills; do
    _sk_safe_dir "$r" "$d/$name" || continue
    if [[ -d "$r/$d/$name" ]]; then rm -rf "${r:?}/$d/${name:?}"; fi
  done
  _sk_with_lock "$r" _sk_lock_write "$r" "$name" || { SK_LAST="$name: lock not written"; return 1; }
  ai_journal_write "$r" "\"type\":\"skill\",\"event\":\"removed\",\"name\":\"$name\",\"reason_code\":\"removed\"" 2>/dev/null || true
  return 0
}

# skills_sync <root>: the skills of the lock missing on this machine (another clone), installed again at their commit.
skills_sync() {
  local r="$1" name lic reason d miss rows rc=0
  export -n name lic reason rows
  rows="$(_sk_lock_read "$r" "" validated)" || return 1
  while IFS='|' read -r name _ _ _ lic _ reason _; do
    _sk_valid "$name" || continue
    miss=0; for d in $(_sk_dirs "$r" "$lic"); do [[ -f "$r/$d/$name/SKILL.md" ]] || miss=1; done
    if (( miss )); then skills_install "$r" "$name" "$reason" force lock >/dev/null 2>&1 || rc=1; fi
  done < <(builtin printf '%s\n' "$rows")
  return $rc
}

# skills_updates <root>: "name old→new" for each installed skill whose catalog commit changed.
skills_updates() {
  local r="$1" name commit line cur rows
  export -n name line commit cur rows
  rows="$(_sk_lock_read "$r" "" validated)" || return 1
  while IFS='|' read -r name _ _ commit _; do
    _sk_valid "$name" || continue
    line="$(skills_line "$name")"; [[ -n "$line" ]] || continue
    cur="$(printf '%s' "$line" | cut -d'|' -f4)"
    if [[ "$cur" != "$commit" ]]; then echo "$name ${commit:0:7}→${cur:0:7}"; fi
  done < <(builtin printf '%s\n' "$rows")
  return 0
}
