#!/usr/bin/env bash
# Assessment of an existing project, without AI: stack, structure, commands, tests, CI, conventions, docs,
# Git history, sensitive areas, debt and risks. Bash 3.2 compatible.
#   loomy-assess.sh                 writes .loomy/assessment.md and prints a summary
#   loomy-assess.sh --print         prints the assessment without writing it
#   loomy-assess.sh --quiet         writes it, prints one summary line (used by the questionnaire)
#   loomy-assess.sh --root <dir>    works on another project folder
# The lead agent reads it before the interview: facts to confirm by reading the code, not conclusions.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ui.sh
source "$SCRIPT_DIR/lib/ui.sh"
# shellcheck source=lib/models.sh
source "$SCRIPT_DIR/lib/models.sh"

ROOT=""; MODE="write"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT="${2:-}"; shift ;;
    --print) MODE="print" ;;
    --quiet) MODE="quiet" ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//; s/loomy-assess.sh/loomy assess/' | i18n_lines; exit 0 ;;
    *) t "Unknown argument: %s (loomy assess --help)" "$1" >&2; echo >&2; exit 2 ;;
  esac
  shift
done
[[ -n "$ROOT" ]] || ROOT="$(ai_project_root)"
[[ -d "$ROOT" ]] || { t "Error: folder not found: %s" "$ROOT" >&2; echo >&2; exit 1; }
ROOT="$(cd "$ROOT" && pwd -P)"
cd "$ROOT" || exit 1

# ---------------------------------------------------------------- filename census
# Stream Git's view or a filtered walk once. Paths never enter a regular scratch file or an external argv.
# Keep fixed counters, 12 sensitive/8 secret samples, and a bounded top-level directory map; overflow makes the
# assessment unavailable, rather than silently recommending a team from a partial census.
IS_GIT=0; loomy_git rev-parse --is-inside-work-tree >/dev/null 2>&1 && [[ "$(cd "$(loomy_git rev-parse --show-toplevel)" && pwd -P)" == "$ROOT" ]] && IS_GIT=1
_assess_file_names() {
  if (( IS_GIT )); then
    loomy_git ls-files -coz --exclude-standard 2>/dev/null
  else
    find . -type f ! -path './.git/*' ! -path '*/node_modules/*' ! -path '*/.venv/*' ! -path '*/vendor/*' \
      ! -path '*/dist/*' ! -path '*/build/*' ! -path '*/target/*' -print0 2>/dev/null
  fi
}
_assess_census() {
  perl -MJSON::PP -MEncode -MI18N::Langinfo=langinfo,CODESET -e '
    my $is_git=shift;
    my ($path_cap,$dir_cap,$dir_bytes_cap,$counter_cap)=(4096,4096,262144,2147483647);
    my (%dirs,%langs,@sensitive,@secrets); my ($dir_bytes,$bad)=(0,0);
    my %out=(N_FILES=>0,N_TESTS=>0,N_DOCS=>0,ADRS=>0,N_SENS=>0,PAYMENTS=>0,TODO_N=>0);
    my %language=(ts=>"TypeScript",tsx=>"TypeScript",js=>"JavaScript",jsx=>"JavaScript",mjs=>"JavaScript",cjs=>"JavaScript",
      py=>"Python",rb=>"Ruby",go=>"Go",rs=>"Rust",java=>"Java",kt=>"Kotlin",kts=>"Kotlin",swift=>"Swift",
      m=>"Objective-C",mm=>"Objective-C",c=>"C",h=>"C",cc=>"C++",cpp=>"C++",cxx=>"C++",hpp=>"C++",cs=>"C#",
      php=>"PHP",dart=>"Dart",scala=>"Scala",ex=>"Elixir",exs=>"Elixir",sh=>"Shell",bash=>"Shell",zsh=>"Shell",
      vue=>"Vue",svelte=>"Svelte",lua=>"Lua",sql=>"SQL",css=>"CSS",scss=>"CSS",sass=>"CSS",less=>"CSS",html=>"HTML",htm=>"HTML");
    my $sensitive=qr/(auth|login|session|passw|payment|billing|stripe|checkout|secret|crypt|token|oauth|jwt|migration|admin|permission|rbac|acl)/i;
    my $encoding=langinfo(CODESET); $encoding="UTF-8" unless Encode::find_encoding($encoding);

    # grep -Ihc -w -E parity: count each matching line once, defer the count until EOF, discard a whole binary
    # file, and retain only a six-character word sentinel across 64 Ki-character reads (including huge lines).
    sub todo_lines {
      my ($path)=@_; open my $source,"<:encoding($encoding)",$path or return 0;
      my ($count,$hit,$word,$binary)=(0,0,"",0);
      { no warnings "utf8";
        while (1) {
          my $n=read($source,my $chunk,65536); last unless defined($n) && $n;
          $binary=1 if index($chunk,"\0")>=0;
          for my $part (split /([^[:alnum:]_]+)/,$chunk) {
            if ($part =~ /\A[[:alnum:]_]/) { $word=substr($word.$part,0,6); next }
            $hit=1 if $word =~ /\A(?:TODO|FIXME|HACK|XXX)\z/; $word="";
            if (index($part,"\n")>=0) { $count+=$hit; $hit=0 }
          }
          if ($count>$counter_cap) { $bad=1; last }
        }
      }
      close $source;
      $hit=1 if $word =~ /\A(?:TODO|FIXME|HACK|XXX)\z/;
      return $binary ? 0 : $count+$hit;
    }
    sub accept_path {
      my ($path)=@_; $path =~ s{\A\./}{};
      return if $path =~ m{\A(?:\.loomy/|START\.md\z|\.claude/settings\.json\z|\.codex/hooks\.json\z)};
      $out{N_FILES}++;
      $out{N_TESTS}++ if $path =~ m{(^|/)(tests?|__tests__|spec)/|[._-](test|spec)\.[a-z]+\z|_test\.(go|py)\z|\Atest_.*\.py\z|/test_[^/]*\.py\z};
      $out{N_DOCS}++ if $path =~ m{\Adocs?/.*\.(md|mdx|rst|txt)\z};
      $out{ADRS}++ if $path =~ m{(adr|decisions?)/.*\.md\z};
      if ($path =~ /\.([A-Za-z0-9]*)\z/) { my $lang=$language{lc $1}; $langs{$lang}++ if defined $lang }
      if ($path =~ m{\A([^/]+)/}) {
        my $dir=$1;
        if (!exists $dirs{$dir}) {
          $dir_bytes+=length($dir);
          if (keys(%dirs)>=$dir_cap || $dir_bytes>$dir_bytes_cap) { $bad=1; return }
        }
        $dirs{$dir}++;
      }
      if ($path =~ $sensitive) {
        $out{N_SENS}++;
        push @sensitive,$path if @sensitive<12 && $path !~ /\.(png|jpe?g|gif|svg|lock)\z/;
      }
      if ($path =~ m{(^|/)(\.env(\..+)?|.*\.pem|id_rsa|id_ed25519|.*\.p12|.*\.key|credentials\.json|secrets?\.(ya?ml|json))\z}
          && $path !~ /\.env\.(example|sample|template)\z/) { push @secrets,$path if @secrets<8 }
      $out{PAYMENTS}=1 if $path =~ /(payment|billing|stripe|checkout)/i;
      $out{TODO_N}+=todo_lines($path) unless $is_git;
      $bad=1 if grep {$_>$counter_cap} values %out;
    }
    my $pending="";
    while (1) {
      my $n=sysread(STDIN,my $chunk,65536); exit 91 unless defined $n; last unless $n;
      next if $bad;
      $pending.=$chunk;
      while ((my $end=index($pending,"\0"))>=0) {
        if ($end>$path_cap) { $bad=1; last }
        my $path=substr($pending,0,$end,""); substr($pending,0,1,"");
        accept_path($path); last if $bad;
      }
      $bad=1 if length($pending)>$path_cap;
      $pending="" if $bad;
    }
    exit 90 if $bad || length($pending);
    my @langs=sort {$langs{$b}<=>$langs{$a} || $b cmp $a} keys %langs; splice @langs,6 if @langs>6;
    $out{LANGS}=join("\n",map {"$langs{$_} $_"} @langs);
    $out{SENS}=join(", ",map {"`$_`"} @sensitive); $out{SECRETS}=join(", ",map {"`$_`"} @secrets);
    my @dirs=sort {$dirs{$b}<=>$dirs{$a} || $b cmp $a} keys %dirs; splice @dirs,12 if @dirs>12;
    $out{STRUCTURE}=join("\n",map {"$dirs{$_} $_/"} @dirs);
    # ASCII JSON preserves filename bytes through Bash, including non-ASCII names, without passing them in argv.
    my $json=JSON::PP->new->canonical->ascii->encode(\%out); exit 90 if length($json)>1048576;
    print $json or exit 91;
  ' "$IS_GIT"
}
_assess_value() {
  builtin printf '%s' "$1" | perl -MJSON::PP -e 'local $/; my $data=decode_json(<STDIN>); print $data->{$ARGV[0]}//""' "$2"
}
_assess_census_value() { _assess_value "$CENSUS" "$1"; }

# Git history/debt names use the same pipe-only boundary as the live census. External sort may spill text to
# disk; retain an exact bounded map instead, and refuse the assessment on overflow rather than rank a prefix.
# NUL-delimited keys preserve colons/newlines in paths. TODO counts follow each key as a decimal plus newline.
_assess_ranked_names() {
  perl -MJSON::PP -e '
    my $mode=shift; exit 2 unless $mode =~ /\A(?:authors|hot|todo)\z/;
    my ($name_cap,$key_cap,$key_bytes_cap,$counter_cap)=(4096,65536,4194304,2147483647);
    my (%counts,$key,$bad); my ($pending,$key_bytes,$total)=("",0,0);
    sub record_name {
      my ($name,$count)=@_; return unless length $name;
      return if $mode eq "hot" && $name =~ m{\A(?:\.loomy/|START\.md\z)};
      if (!exists $counts{$name}) {
        if (keys(%counts)>=$key_cap || $key_bytes+length($name)>$key_bytes_cap) { $bad=90; return }
        $key_bytes+=length($name);
      }
      $counts{$name}+=$count;
      $total+=$count;
      $bad=90 if $counts{$name}>$counter_cap || $total>$counter_cap;
    }
    while (1) {
      my $n=sysread(STDIN,my $chunk,65536); exit 91 unless defined $n; last unless $n;
      next if $bad; $pending.=$chunk;
      while ((my $end=index($pending,defined($key) ? "\n" : "\0"))>=0) {
        my $part=substr($pending,0,$end,""); substr($pending,0,1,"");
        if (defined $key) {
          if ($part !~ /\A[0-9]{1,10}\z/) { $bad=91; last }
          if ($part>$counter_cap) { $bad=90; last }
          record_name($key,0+$part); undef $key;
        } else {
          if (length($part)>$name_cap) { $bad=90; last }
          if ($mode eq "todo") { $key=$part }
          else { record_name($part,1) }
        }
        last if $bad;
      }
      $bad=90 if length($pending)>(defined($key) ? 10 : $name_cap);
      $pending="" if $bad;
    }
    exit $bad if $bad; exit 91 if length($pending) || defined($key);
    my %out;
    if ($mode eq "authors") { $out{AUTHORS}=scalar keys %counts }
    else {
      my @ranked=sort {$counts{$b}<=>$counts{$a} || $b cmp $a} keys %counts;
      my $limit=$mode eq "hot" ? 8 : 5; splice @ranked,$limit if @ranked>$limit;
      $out{TOP}=join(", ",map {"`$_` ($counts{$_})"} @ranked);
      $out{TOTAL}=$total;
    }
    my $json=JSON::PP->new->canonical->ascii->encode(\%out); exit 90 if length($json)>1048576;
    print $json or exit 91; close STDOUT or exit 91;
  ' "$1"
}
_assess_metadata_failure() {
  if (( $1 == 90 )); then t "Assessment unavailable: project metadata exceeds its in-memory limits." >&2
  else t "Assessment unavailable: project metadata could not be read." >&2; fi
  echo >&2; exit 1
}
_assess_todo_rows() {
  local rc=0
  loomy_git grep -I -c -z -w -E 'TODO|FIXME|HACK|XXX' -- . ':!.loomy' ':!START.md' 2>/dev/null || rc=$?
  # Git grep uses 1 for a successful search without matches, 2+ for a read/usage failure.
  (( rc == 0 || rc == 1 ))
}
CENSUS=""; census_rc=0
CENSUS="$(_assess_file_names | _assess_census)" || census_rc=$?
if (( census_rc )); then
  if (( census_rc == 90 )); then t "Assessment unavailable: filename census exceeds its in-memory limits." >&2
  else t "Assessment unavailable: filename census could not be read." >&2; fi
  echo >&2; exit 1
fi
N_FILES="$(_assess_census_value N_FILES)"

has() { [[ -e "$ROOT/$1" ]]; }
bullet() { printf -- '- %s\n' "$*"; }

# ---------------------------------------------------------------- languages
LANGS="$(_assess_census_value LANGS)"
LANG_LINE="$(printf '%s\n' "$LANGS" | awk 'NF { printf "%s%s (%s)", (NR > 1 ? ", " : ""), $2, $1 }')"
MAIN_LANG="$(printf '%s\n' "$LANGS" | awk 'NF { print $2; exit }')"

# ---------------------------------------------------------------- stack, dependencies, commands
STACK=(); DEPS=(); CMDS=(); CONV=()
json_keys() {   # json_keys <file> <section>: keys of a top-level object in a package.json (no jq needed)
  awk -v sec="\"$2\"" '
    $0 ~ sec"[[:space:]]*:[[:space:]]*\\{" { on = 1; if ($0 ~ /\}/) on = 0; next }
    on && /^[[:space:]]*\}/ { on = 0 }
    on && match($0, /"[^"]+"[[:space:]]*:/) { k = substr($0, RSTART + 1, RLENGTH - 1); sub(/"[[:space:]]*:$/, "", k); print k }' "$1"
}
if has package.json; then
  deps="$(json_keys package.json dependencies)"; dev="$(json_keys package.json devDependencies)"
  DEPS+=("package.json: $(printf '%s\n' "$deps" | grep -c . | tr -d ' ') dependencies, $(printf '%s\n' "$dev" | grep -c . | tr -d ' ') devDependencies")
  for fw in next react vue svelte @angular/core nuxt astro express fastify @nestjs/core hono vite webpack typescript \
            jest vitest mocha playwright cypress eslint prettier @biomejs/biome tailwindcss prisma drizzle-orm electron @tauri-apps/api react-native expo; do
    printf '%s\n%s\n' "$deps" "$dev" | grep -qx "$fw" && STACK+=("$fw")
  done
  while IFS= read -r s; do
    case "$s" in test|test:*|lint|lint:*|build|typecheck|type-check|check|format|dev|start|e2e)
      CMDS+=("\`$(if has pnpm-lock.yaml; then echo pnpm; elif has yarn.lock; then echo yarn; elif has bun.lockb || has bun.lock; then echo bun; else echo npm; fi) run $s\`") ;;
    esac
  done < <(json_keys package.json scripts)
fi
for f in pyproject.toml requirements.txt setup.py Pipfile; do
  if has "$f"; then
    for fw in django flask fastapi pydantic sqlalchemy pytest ruff black mypy poetry uv; do grep -qi "\b$fw\b" "$f" 2>/dev/null && STACK+=("$fw"); done
    DEPS+=("$f")
  fi
done
has Cargo.toml && { STACK+=("Rust (Cargo)"); DEPS+=("Cargo.toml: $(awk '/^\[dependencies\]/{on=1;next} /^\[/{on=0} on && /=/' Cargo.toml | grep -c . | tr -d ' ') dependencies"); CMDS+=("\`cargo test\`" "\`cargo clippy\`"); }
has go.mod && { STACK+=("Go modules"); DEPS+=("go.mod: $(grep -cE '^\s+[a-z].* v[0-9]' go.mod | tr -d ' ') dependencies"); CMDS+=("\`go test ./...\`" "\`go vet ./...\`"); }
has Gemfile && { STACK+=("Ruby (Bundler)"); grep -q "rails" Gemfile && STACK+=("rails"); DEPS+=("Gemfile"); }
has composer.json && { STACK+=("PHP (Composer)"); grep -q "laravel" composer.json && STACK+=("laravel"); DEPS+=("composer.json"); }
{ has pom.xml && { STACK+=("Java (Maven)"); CMDS+=("\`mvn test\`"); }; } || true
{ has build.gradle || has build.gradle.kts; } && { STACK+=("JVM (Gradle)"); CMDS+=("\`./gradlew test\`"); }
has Package.swift && { STACK+=("Swift Package Manager"); CMDS+=("\`swift test\`"); }
has pubspec.yaml && { STACK+=("Dart/Flutter"); CMDS+=("\`flutter test\`"); }
has Dockerfile && STACK+=("Docker")
{ has docker-compose.yml || has compose.yaml || has docker-compose.yaml; } && STACK+=("Docker Compose")
if has Makefile; then
  targets="$(grep -oE '^[a-zA-Z][a-zA-Z0-9_-]*:' Makefile | tr -d ':' | grep -xE 'test|lint|build|check|fmt|format|typecheck|ci|dev|run' | sort -u | tr '\n' ' ')"
  for tg in $targets; do CMDS+=("\`make $tg\`"); done
fi
# GitHub Actions single-line run commands are useful clues when no project command is declared elsewhere.
CI_CMD_COUNT=0; RUN_LINE_RE='^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*[^|>]'
for workflow in .github/workflows/*.yml .github/workflows/*.yaml; do
  [[ -f "$workflow" ]] || continue
  while IFS= read -r line || [[ -n "$line" ]]; do
    if (( CI_CMD_COUNT >= 5 )); then break; fi
    [[ "$line" =~ $RUN_LINE_RE ]] || continue
    # Untrusted text written into a Markdown report: secrets references and backticks are left out.
    case "$line" in *'${{ secrets.'*|*'`'*) continue ;; esac
    # Package installs mention tools (shellcheck, jest…) without being project commands.
    case "$line" in *apt-get\ *|*apt\ install*|*brew\ install*|*pip\ install*|*pip3\ install*|*npm\ ci*|*npm\ install*|*yarn\ install*|*bun\ install*|*apk\ add*|*dnf\ install*|*yum\ install*) continue ;; esac
    command="$(printf '%s\n' "$line" | sed -E "s/^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*//; s/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//")"
    case "$command" in
      \"*\") command="${command#\"}"; command="${command%\"}" ;;
      \'*\') command="${command#\'}"; command="${command%\'}" ;;
    esac
    command_lc="$(printf '%s' "$command" | tr '[:upper:]' '[:lower:]')"
    [[ "$command_lc" =~ (test|lint|build|check|shellcheck|pytest|vitest|jest|cargo|go[[:space:]]+vet|make|npm[[:space:]]+run|pnpm|yarn|bun[[:space:]]+run) ]] || continue
    [[ -n "$command" ]] || continue
    ci_entry="\`$command\` (CI)"
    duplicate=0
    for existing in ${CMDS[@]+"${CMDS[@]}"}; do
      [[ "$existing" == "$ci_entry" ]] && duplicate=1
    done
    if [[ "$duplicate" == 0 ]]; then
      CMDS+=("$ci_entry")
      CI_CMD_COUNT=$(( CI_CMD_COUNT + 1 ))
    fi
  done <"$workflow"
done
# Plain test scripts can be the only command documentation in shell projects.
for script in tests/run.sh tests/run-tests.sh tests/test.sh tests/tests.sh \
              test/run.sh test/run-tests.sh test/test.sh test/tests.sh \
              scripts/run.sh scripts/run-tests.sh scripts/test.sh scripts/tests.sh test.sh; do
  [[ -f "$script" ]] || continue
  script_entry="\`bash $script\`"
  ci_script_entry="\`bash $script\` (CI)"
  duplicate=0
  for existing in ${CMDS[@]+"${CMDS[@]}"}; do
    [[ "$existing" == "$script_entry" || "$existing" == "$ci_script_entry" ]] && duplicate=1
  done
  [[ "$duplicate" == 1 ]] || CMDS+=("$script_entry")
done
LOCKS=""; for f in package-lock.json pnpm-lock.yaml yarn.lock bun.lockb bun.lock poetry.lock uv.lock Pipfile.lock Cargo.lock go.sum Gemfile.lock composer.lock; do has "$f" && LOCKS="${LOCKS:+$LOCKS, }$f"; done
for f in .editorconfig tsconfig.json .eslintrc .eslintrc.js .eslintrc.json .eslintrc.cjs eslint.config.js eslint.config.mjs .prettierrc .prettierrc.json prettier.config.js biome.json \
         ruff.toml .ruff.toml setup.cfg .flake8 mypy.ini .pre-commit-config.yaml .commitlintrc .commitlintrc.json rustfmt.toml .golangci.yml .rubocop.yml \
         AGENTS.md CLAUDE.md .cursorrules .github/copilot-instructions.md CONTRIBUTING.md; do
  has "$f" && CONV+=("\`$f\`")
done

# ---------------------------------------------------------------- tests, CI, docs
N_TESTS="$(_assess_census_value N_TESTS)"
CI=""; for f in .github/workflows .gitlab-ci.yml .circleci Jenkinsfile azure-pipelines.yml .travis.yml bitbucket-pipelines.yml; do
  has "$f" && CI="${CI:+$CI, }\`$f\`"
done
[[ -d .github/workflows ]] && CI="$CI ($(find .github/workflows -name '*.y*ml' | wc -l | tr -d ' ') workflow(s))"
README=""; for f in README.md README.rst README.txt README; do has "$f" && { README="\`$f\` ($(wc -l <"$f" | tr -d ' ') lines)"; break; }; done
N_DOCS="$(_assess_census_value N_DOCS)"
ADRS="$(_assess_census_value ADRS)"

# ---------------------------------------------------------------- Git history
GIT_LINES=()
if (( IS_GIT )) && loomy_git rev-parse HEAD >/dev/null 2>&1; then
  n_commits="$(loomy_git rev-list --count HEAD 2>/dev/null)"
  first="$(loomy_git log --reverse --format=%cs 2>/dev/null | head -1)"; last="$(loomy_git log -1 --format=%cs 2>/dev/null)"
  recent="$(loomy_git rev-list --count --since=90.days HEAD 2>/dev/null)"
  metadata_rc=0; metadata="$(loomy_git log -z --format='%aN' 2>/dev/null | _assess_ranked_names authors)" || metadata_rc=$?
  (( metadata_rc == 0 )) || _assess_metadata_failure "$metadata_rc"
  n_authors="$(_assess_value "$metadata" AUTHORS)"
  GIT_LINES+=("$(t "Branch: %s · %s commits, from %s to %s · %s in the last 90 days" "$(loomy_git symbolic-ref --short HEAD 2>/dev/null || t "detached")" "$n_commits" "$first" "$last" "$recent")")
  GIT_LINES+=("$(t "Authors: %s (most active: %s)" "$n_authors" "$(loomy_git shortlog -sn --no-merges HEAD 2>/dev/null | head -5 | awk '{ n = $1; $1 = ""; sub(/^ /, ""); printf "%s%s (%s)", (NR > 1 ? ", " : ""), $0, n }')")")
  remotes="$(loomy_git remote -v 2>/dev/null | awk '$3 == "(fetch)" { printf "%s%s %s", (n++ ? ", " : ""), $1, $2 }')"
  [[ -n "$remotes" ]] && GIT_LINES+=("$(t "Remotes: %s" "$remotes")")
  n_branches="$(loomy_git branch -a 2>/dev/null | grep -vc 'HEAD ->' | tr -d ' ')"
  GIT_LINES+=("$(t "Branches: %s" "$n_branches")")
  conv="$(loomy_git log -200 --format=%s 2>/dev/null | grep -cE '^(feat|fix|chore|docs|refactor|test|ci|build|perf|style)(\(.+\))?!?:' | tr -d ' ')"
  tot="$(loomy_git log -200 --format=%s 2>/dev/null | grep -c . | tr -d ' ')"
  (( tot > 0 )) && GIT_LINES+=("$(t "Conventional commits: %s of the last %s messages" "$conv" "$tot")")
  metadata_rc=0; metadata="$(loomy_git log -z --since=180.days --name-only --format= 2>/dev/null | _assess_ranked_names hot)" || metadata_rc=$?
  (( metadata_rc == 0 )) || _assess_metadata_failure "$metadata_rc"
  HOT="$(_assess_value "$metadata" TOP)"
  [[ -n "$HOT" ]] && GIT_LINES+=("$(t "Most changed files (180 days): %s" "$HOT")")
  DIRTY="$(loomy_git status --porcelain 2>/dev/null | grep -v -E ' (\.loomy/|START\.md|\.gitignore|\.claude/|\.codex/)' | grep -c . | tr -d ' ')"
fi

# ---------------------------------------------------------------- sensitive areas, debt, risks
SENS="$(_assess_census_value SENS)"
N_SENS="$(_assess_census_value N_SENS)"
SECRETS="$(_assess_census_value SECRETS)"
if (( IS_GIT )); then
  metadata_rc=0; metadata="$(_assess_todo_rows | _assess_ranked_names todo)" || metadata_rc=$?
  (( metadata_rc == 0 )) || _assess_metadata_failure "$metadata_rc"
  TODO_N="$(_assess_value "$metadata" TOTAL)"; TODO_TOP="$(_assess_value "$metadata" TOP)"
  # Sizes from Git's index (fast on large repositories, safe with spaces in names).
  BIG="$(loomy_git ls-tree -r -l HEAD 2>/dev/null | awk -F '\t' -v mb="$(t "MB")" '{ split($1, a, " "); if (a[4] + 0 > 1048576) printf "%s`%s` (%.1f %s)", (n++ ? ", " : ""), $2, a[4] / 1048576, mb }' | cut -c1-400)"
else
  TODO_N="$(_assess_census_value TODO_N)"; TODO_TOP=""; BIG=""
fi

SIZE="SMALL"; (( N_FILES > 200 )) && SIZE="MEDIUM"; (( N_FILES > 2000 )) && SIZE="LARGE"
RISK="LOW"; (( N_SENS > 0 )) && RISK="MEDIUM"; [[ -n "$SECRETS" ]] && RISK="HIGH"
[[ "$(_assess_census_value PAYMENTS)" == 1 ]] && RISK="HIGH"

# ---------------------------------------------------------------- report
report() {
  printf '# %s — %s\n\n' "$(t "Assessment of the existing project")" "$(basename "$ROOT")"
  t "Generated by \`loomy assess\` on %s, without AI. Facts gathered from the files and the Git history: confirm them by reading the code before relying on them." "$(date +%Y-%m-%d)"; printf '\n\n'
  printf '## %s\n\n' "$(t "Overview")"
  bullet "$(t "Files: %s · size: %s · estimated risk: %s" "$N_FILES" "$SIZE" "$RISK")"
  bullet "$(t "Languages: %s" "${LANG_LINE:-$(t "none detected")}")"
  printf '\n## %s\n\n' "$(t "Stack and dependencies")"
  if (( ${#STACK[@]} )); then bullet "$(t "Detected: %s" "$(printf '%s, ' "${STACK[@]}" | sed 's/, $//')")"; else bullet "$(t "No known framework detected")"; fi
  for d in ${DEPS[@]+"${DEPS[@]}"}; do bullet "$d"; done
  [[ -n "$LOCKS" ]] && bullet "$(t "Lock files: %s" "$LOCKS")"
  printf '\n## %s\n\n' "$(t "Structure")"
  { _assess_census_value STRUCTURE; builtin printf '\n'; } |
    while read -r n d; do bullet "$(t "\`%s\` (%s file(s))" "$d" "$n")"; done
  printf '\n## %s\n\n' "$(t "Commands found")"
  if (( ${#CMDS[@]} )); then for c in "${CMDS[@]}"; do bullet "$c"; done; else bullet "$(t "None found: ask the user, or read the README and the CI")"; fi
  printf '\n## %s\n\n' "$(t "Tests and CI")"
  bullet "$(t "Test files: %s" "$N_TESTS")"
  bullet "$(t "CI: %s" "${CI:-$(t "none")}")"
  printf '\n## %s\n\n' "$(t "Conventions and existing instructions")"
  if (( ${#CONV[@]} )); then bullet "$(printf '%s, ' "${CONV[@]}" | sed 's/, $//')"; else bullet "$(t "No configuration file found")"; fi
  printf '\n## %s\n\n' "$(t "Documentation")"
  bullet "$(t "README: %s" "${README:-$(t "none")}")"
  bullet "$(t "Documents in docs/: %s · ADRs: %s" "$N_DOCS" "$ADRS")"
  for f in CHANGELOG.md CONTRIBUTING.md LICENSE; do has "$f" && bullet "\`$f\`"; done
  printf '\n## %s\n\n' "$(t "Git history")"
  if (( ${#GIT_LINES[@]} )); then for l in "${GIT_LINES[@]}"; do bullet "$l"; done; else bullet "$(t "No Git history")"; fi
  printf '\n## %s\n\n' "$(t "Sensitive areas")"
  if [[ -n "$SENS" ]]; then bullet "$(t "Paths to review with the security role (%s): %s" "$N_SENS" "$SENS")"; else bullet "$(t "No path suggesting authentication, payments, secrets or migrations")"; fi
  printf '\n## %s\n\n' "$(t "Debt and risks")"
  [[ -n "$SECRETS" ]] && bullet "$(t "Files that look like secrets in the repository: %s — check them first, never copy their content" "$SECRETS")"
  bullet "$(t "TODO / FIXME / HACK markers: %s%s" "$TODO_N" "${TODO_TOP:+ ($TODO_TOP)}")"
  [[ -n "$BIG" ]] && bullet "$(t "Files over 1 MB: %s" "$BIG")"
  [[ "$N_TESTS" == "0" ]] && bullet "$(t "No tests found")"
  [[ -z "$CI" ]] && bullet "$(t "No CI found")"
  [[ -z "$README" ]] && bullet "$(t "No README")"
  [[ "${DIRTY:-0}" != "0" ]] && bullet "$(t "%s uncommitted change(s) were present when Loomy arrived: they belong to the user, never include them in a commit" "$DIRTY")"
  printf '\n## %s\n\n' "$(t "For the lead agent")"
  bullet "$(t "Confirm these facts by reading the code, then rebuild PROJECT.md, ARCHITECTURE.md and the ADRs from what exists.")"
  bullet "$(t "Align AGENTS.md and CLAUDE.md with the commands and conventions above; don't introduce new ones without approval.")"
  bullet "$(t "Size the team, routing and effort to a %s project with %s estimated risk." "$SIZE" "$RISK")"
}

case "$MODE" in
  print) report ;;
  *)
    # shellcheck disable=SC2174 # -m on the final directory only is intended
    mkdir -p -m 0755 "$ROOT/.loomy"
    report >"$ROOT/.loomy/assessment.md"
    summary="$(t "%s files · %s · tests: %s · CI: %s · risk %s" "$N_FILES" "${MAIN_LANG:-?}" "$N_TESTS" "$( [[ -n "$CI" ]] && t "yes" || t "no")" "$RISK")"
    if [[ "$MODE" == "quiet" ]]; then echo "$summary"
    else
      ui_banner "$(t "Assessment")" "$(basename "$ROOT")"
      ui_kv "$(t "Project")" "$summary"
      ui_kv "$(t "Written to")" ".loomy/assessment.md"
      ui_end "$(t "the lead agent reads it before the interview; run it again any time: loomy assess")"
    fi ;;
esac
exit 0
