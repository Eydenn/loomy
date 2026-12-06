#!/usr/bin/env bash
# Agent tree: the lead agent, its advisor and every routed role with its model, effort and live state, then the session
# log and a status line. Shown by loomy watch (key t); loomy tree prints it once. Bash 3.2 compatible.
#   loomy-tree.sh [--root <dir>]
set -uo pipefail

# Read the native-agent timeout once; malformed values use the two-hour default.
LOOMY_SUBAGENT_MAX_S="${LOOMY_SUBAGENT_MAX_S:-7200}"
if [[ "$LOOMY_SUBAGENT_MAX_S" =~ ^[0-9]+$ ]]; then
  LOOMY_SUBAGENT_MAX_S="$(printf '%s' "$LOOMY_SUBAGENT_MAX_S" | sed 's/^0*//')"
  [[ -n "$LOOMY_SUBAGENT_MAX_S" ]] || LOOMY_SUBAGENT_MAX_S=0
else
  LOOMY_SUBAGENT_MAX_S=7200
fi

# Live reducer: kept in the watch process, updated only from complete new JSON lines.
loomy_live_init() {
  LV_SELECTION=""; LV_SELECTED_SEQ=0; LV_ROLE_WIDTH=12; LV_OFFSET=0; LV_FILE_KEY=""; LV_SEQ=0; LV_SESSION_SEQ=0; LV_SESSION=""; LV_SESSION_PID=0; LV_SESSION_TOOL=""; LV_SESSION_OPEN=0; LV_ACTIVITY=0; LV_USAGE=0; LV_SESSION_MODEL=""; LV_SESSION_EFFORT=""; LV_META_READY=0
  LV_TOOL=(); LV_BRIDGE=(); LV_REQUESTED=(); LV_OFF=(); LV_LABEL=(); LV_BAR=(); LV_WORD=(); LV_MODELSHORT=(); LV_FLAGS=(); LV_ID=(); LV_ROLE=(); LV_DISPLAY_ROLE=(); LV_DISPLAY_FALLBACK=(); LV_MODEL=(); LV_EFFORT=(); LV_TASK=(); LV_PID=(); LV_TS=(); LV_REQ=(); LV_START_SEQ=(); LV_SID=(); LV_SHORT_SEQ=-1; LV_AGENT_SHORT=()
  LV_FIN=(); LV_DURATION=(); LV_COST=(); LV_OUTCOME=(); LV_STATUS=(); LV_RESUME=(); LV_END_SEQ=(); LV_EVENT_TS=(); LV_AGENT_ID=(); LV_HAS_START=(); LV_OBSERVED=(); LV_TURN_END=(); LV_CLOSED=()
  LV_REQ_ID=(); LV_REQ_TEXT=(); LV_REQ_TS=(); LV_REQ_SID=(); LV_REQUEST=-1
  NS_ORDER_SEQ=0; NS_SORT_ROOT_KEY=(); NS_SORT_ROOTS=(); NS_DRAW_TYPE=(); NS_DRAW_AGENT=(); NS_INDEX_A=(); NS_INDEX_T=(); NS_TI_KEY=(); NS_TI_GROUP=(); NS_TI_PARENT=(); NS_TI_STATE=(); NS_TI_OUTCOME=(); NS_TI_DURATION=(); NS_ENABLED=0; NS_G=(); NS_A=(); NS_T=(); NS_LAYOUT_KEY=""; NS_INDEX_SEQ=-1; NS_DRAW_KEY=""; NS_STATE_SEQ=-1
  LV_DONE=0; LV_ERRORS=0; LV_ACTIVE=0; LV_RUNNING=(); LV_FINISHED=(); LV_SESSION_CONTEXT_FRESHNESS=""; LV_CONTEXT_NOTE=""
  NS_CELL_TEXT=(); NS_CELL_META=(); NS_CELL_NEXT=0
}

# Sanitized reducer deltas; row identities survive session ordering and timer frames.
loomy_native_accept() {
  local line="$1" kind key i found=-1 row groups=() ended prior_end
  local old_task new_task old_head new_head old_tail new_tail j next_seq title_only=0 patched=0
  loomy_native_read "$line" row kind key _
  if [[ "$kind" == native ]]; then NS_ENABLED=1; return 0; fi
  case "$kind" in
    D) for row in ${NS_G[@]+"${NS_G[@]}"}; do [[ "$row" == "N|G|$key|"* ]] || groups+=("$row"); done
       NS_G=(${groups[@]+"${groups[@]}"}) ;;
    X) for row in ${NS_A[@]+"${NS_A[@]}"}; do [[ "$row" == "N|A|$key|"* ]] || groups+=("$row"); done
       NS_A=(${groups[@]+"${groups[@]}"}) ;;
    Y) for row in ${NS_T[@]+"${NS_T[@]}"}; do [[ "$row" == "N|T|$key|"* ]] || groups+=("$row"); done
       NS_T=(${groups[@]+"${groups[@]}"}) ;;
    G) for (( i=0; i<${#NS_G[@]}; i++ )); do [[ "${NS_G[i]}" != "N|G|$key|"* ]] || found=$i; done
       if (( found < 0 )); then NS_G+=("$line"); else NS_G[found]="$line"; fi ;;
    A) # Updated rows are the recent ones: search from the end and stop at the first match.
       for (( i=${#NS_A[@]}-1; i>=0; i-- )); do [[ "${NS_A[i]}" != "N|A|$key|"* ]] || { found=$i; break; }; done
       if (( found < 0 )); then NS_A+=("$line"); else
         loomy_native_read "${NS_A[found]}" _ _ _ _ _ _ _ old_task old_tail
         loomy_native_read "$line" _ _ _ _ _ _ _ new_task new_tail
         old_head="${NS_A[found]%"|$old_task|$old_tail"}"; new_head="${line%"|$new_task|$new_tail"}"
         if [[ "$old_head" == "$new_head" && "$old_tail" == "$new_tail" && "$old_task" != "$new_task" && "${NS_INDEX_SEQ:--1}" == "$LV_SEQ" ]]; then
           title_only=1; next_seq=$(( LV_SEQ + 1 )); loomy_native_title "$new_task"; new_task="$AI_TASK_TITLE"
           patched=0
           for (( j=0; j<${#NS_DRAW_TYPE[@]}; j++ )); do
             if [[ "${NS_DRAW_AGENT[j]:-}" == "$key" ]]; then
               NS_DRAW_TASK[j]="${new_task:-${NS_AI_ROLE[found]:-agent} ${NS_AI_SHORT[found]}}"
               [[ "${NS_AI_FALLBACK[found]:-0}" != 1 ]] || NS_DRAW_TASK[j]="${NS_AI_ROLE[found]:-agent} ${NS_AI_SHORT[found]} · $new_task"
               NS_DRAW_CELL_META[j]=""
               patched=1
             fi
           done
           NS_AI_TASK[found]="$new_task"; NS_INDEX_A[found]="$line"; NS_INDEX_SEQ=$next_seq
           # A static row nobody patched keeps its old title: leave the draw key stale so the frame is rebuilt.
           (( ! patched )) || NS_DRAW_KEY="${NS_DRAW_KEY/|$LV_SEQ|/|$next_seq|}"
           NS_LAYOUT_KEY="${NS_LAYOUT_KEY/|$LV_SEQ|/|$next_seq|}"
           NS_FOLD_SEQ=$next_seq
         fi
         NS_A[found]="$line"
       fi ;;
    T) for (( i=${#NS_T[@]}-1; i>=0; i-- )); do [[ "${NS_T[i]}" != "N|T|$key|"* ]] || { found=$i; break; }; done
       if (( found < 0 )); then
         loomy_native_read "$line" _ _ _ _ _ _ _ _ ended _
         ai_uint ended
         i=${#NS_T[@]}
         while (( i > 0 )); do
           loomy_native_read "${NS_T[i-1]}" _ _ _ _ _ _ _ _ prior_end _
           ai_uint prior_end
           (( ${ended:-0} > ${prior_end:-0} )) || break
           NS_T[i]="${NS_T[i-1]}"; i=$(( i - 1 ))
         done
         NS_T[i]="$line"
       else NS_T[found]="$line"; fi ;;
    *) return 0 ;;
  esac
  (( title_only )) || NS_ORDER_SEQ=$(( ${NS_ORDER_SEQ:-0} + 1 ))
  (( ! NS_ENABLED )) || LV_SEQ=$(( LV_SEQ + 1 ))
  return 0
}

# Bash 3.2 here-strings create pipe writers; split sanitized wire rows in-process instead.
loomy_native_read() {
  local __ns_line="$1" __ns_name __ns_value LC_ALL=C; shift
  while (( $# )); do
    __ns_name="$1"; shift
    if (( $# )) && [[ "$__ns_line" == *'|'* ]]; then
      __ns_value="${__ns_line%%|*}"; __ns_line="${__ns_line#*|}"
    else __ns_value="$__ns_line"; __ns_line=""; fi
    printf -v "$__ns_name" '%s' "$__ns_value"
  done
}

# Keep the usual last eight characters, extending only ambiguous suffixes.
# Buckets avoid comparing every identity on large trees; full keys stay in state.
loomy_compact_ids() {
  local keys=("$@") i j key tail slot width offset other collision members LC_ALL=C
  LC_SHORT=()
  for key in ${keys[@]+"${keys[@]}"}; do
    tail="${key: -8}"; (( ${#key} >= 8 )) || tail="$key"
    slot="LC_ID_${tail//[^a-zA-Z0-9]/_}"; local "$slot="
  done
  for (( i=0; i<${#keys[@]}; i++ )); do
    key="${keys[i]}"; tail="${key: -8}"; (( ${#key} >= 8 )) || tail="$key"
    slot="LC_ID_${tail//[^a-zA-Z0-9]/_}"; printf -v "$slot" '%s' "${!slot} $i"
  done
  for (( i=0; i<${#keys[@]}; i++ )); do
    key="${keys[i]}"; tail="${key: -8}"; (( ${#key} >= 8 )) || tail="$key"
    slot="LC_ID_${tail//[^a-zA-Z0-9]/_}"; members="${!slot}"; width=8
    while :; do
      offset=$(( ${#key} - width )); (( offset >= 0 )) || offset=0
      tail="${key:offset}"; collision=0
      for j in $members; do
        other="${keys[j]}"; [[ "$other" != "$key" ]] || continue
        offset=$(( ${#other} - width )); (( offset >= 0 )) || offset=0
        [[ "${other:offset}" != "$tail" ]] || { collision=1; break; }
      done
      (( collision && width < ${#key} )) || break
      width=$(( width + 1 ))
    done
    LC_SHORT[i]="$tail"
  done
}

# Titles are normalized once on deltas; keep complete UTF-8 words and the first sentence.
loomy_native_title() {
  local title="$1" punct LC_ALL=
  title="${title%%$'\n'*}"; title="${title%%$'\r'*}"
  case "$title" in GOAL:*|TASK:*|OBJECTIF:*) title="${title#*:}"; title="${title# }" ;; esac
  for punct in '.' '!' '?'; do
    [[ "$title" != *"$punct "* ]] || title="${title%%"$punct "*}$punct"
  done
  ai_task_title "$title" 60
}

# Managed labels may contain wide characters or combining/emoji clusters. Cache
# grapheme byte boundaries and terminal cells once per Unicode title. Current
# draw rows retain their metadata; a 64-title ring serves uncaptured first fits.
# Another timer width uses only this in-memory table, never a new interpreter.
# Legacy rows retain their previous shortening, and ASCII needs no interpreter.
loomy_native_cell_title() {
  local text="$1" width="$2" i found=-1 meta="${3:-}" token cells bytes space total rest cut=0 boundary=0 previous=0 LC_ALL=C
  NS_CELL_LAST_META=""
  case "$text" in *[!\ -\~]*) ;; *) ai_task_title "$text" "$width"; return 0 ;; esac
  AI_TASK_TITLE=""; (( width > 0 )) || return 0
  if [[ -z "$meta" ]]; then
    for (( i=0; i<${#NS_CELL_TEXT[@]}; i++ )); do [[ "${NS_CELL_TEXT[i]}" != "$text" ]] || { found=$i; break; }; done
    (( found < 0 )) || meta="${NS_CELL_META[found]}"
  fi
  if [[ -z "$meta" ]]; then
    meta="$(printf '%s' "$text" | perl -MEncode=decode,encode,FB_CROAK -e '
      local $/; my $s=decode("UTF-8",scalar(<STDIN>),FB_CROAK); my ($cells,$bytes)=(0,0); my @out;
      for my $g ($s =~ /\X/g) {
        my $w=0;
        for my $c (split //,$g) {
          next if $c =~ /[\p{M}\p{Cf}\p{Emoji_Modifier}]/;
          $w+=$c =~ /[\p{East_Asian_Width=Wide}\p{East_Asian_Width=Fullwidth}]/ ? 2 : 1;
        }
        $w=2 if $w && $g =~ /[\p{Emoji_Presentation}\p{Regional_Indicator}\x{fe0f}\x{20e3}]/;
        $cells+=$w; $bytes+=length(encode("UTF-8",$g));
        push @out,"$cells:$bytes:".($g =~ /^ / ? 1 : 0);
      }
      print "$cells|",join(" ",@out);
    ' 2>/dev/null)" || { AI_TASK_TITLE="…"; return 0; }
    found=${NS_CELL_NEXT:-0}; NS_CELL_TEXT[found]="$text"; NS_CELL_META[found]="$meta"; NS_CELL_NEXT=$(( (found + 1) % 64 ))
  fi
  NS_CELL_LAST_META="$meta"; total="${meta%%|*}"
  if (( total <= width )); then AI_TASK_TITLE="$text"; return 0; fi
  for token in ${meta#*|}; do
    cells="${token%%:*}"; rest="${token#*:}"; bytes="${rest%%:*}"; space="${rest#*:}"
    if (( cells > width - 1 )); then [[ "$space" != 1 ]] || boundary=$previous; break; fi
    [[ "$space" != 1 ]] || boundary=$previous
    cut=$bytes; previous=$bytes
  done
  (( boundary == 0 )) || cut=$boundary
  AI_TASK_TITLE="${text:0:cut}"
  while [[ "$AI_TASK_TITLE" == *' ' ]]; do AI_TASK_TITLE="${AI_TASK_TITLE% }"; done
  AI_TASK_TITLE="${AI_TASK_TITLE}…"
}

# Index ownership only on deltas; timer frames never scan unrelated agents or recap turns.
loomy_native_index() {
  [[ "${NS_INDEX_SEQ:--1}" != "$LV_SEQ" ]] || return 0
  local i j key sid parent slot owners i_owner LC_ALL=C
  local state role task model effort start end duration outcome turn seen turnstate turns fallback ids=()
  NS_CHILDREN=(); NS_AGENT_TURNS=(); NS_GROUP_AGENTS=(); NS_GROUP_ROOTS=()
  for (( i=0; i<${#NS_A[@]}; i++ )); do
    if [[ "${NS_INDEX_A[i]:-}" != "${NS_A[i]}" ]]; then
    loomy_native_read "${NS_A[i]}" _ _ key sid parent state role task model effort start end duration outcome turn seen turnstate turns fallback
    NS_AI_KEY[i]="$key"; NS_AI_GROUP[i]="$sid"; NS_AI_PARENT[i]="$parent"
    NS_AI_STATE[i]="$state"; NS_AI_ROLE[i]="$role"; NS_AI_TASK[i]="$task"; NS_AI_MODEL[i]="$model"; NS_AI_EFFORT[i]="$effort"
    NS_AI_START[i]="$start"; NS_AI_END[i]="$end"; NS_AI_DURATION[i]="$duration"; NS_AI_OUTCOME[i]="$outcome"
    NS_AI_TURN[i]="$turn"; NS_AI_TURNSTATE[i]="$turnstate"; NS_AI_TURNS[i]="$turns"; NS_AI_SEEN[i]="$seen"
    NS_AI_FALLBACK[i]="$fallback"
    # Bridge prompts are already normalized by the feed; keep their title to one short sentence.
    loomy_native_title "$task"; NS_AI_TASK[i]="$AI_TASK_TITLE"
    NS_INDEX_A[i]="${NS_A[i]}"
    fi
    NS_CHILDREN[i]=""; NS_AGENT_TURNS[i]=""
    key="${NS_AI_KEY[i]}"
    slot="NS_OWNER_${key//[^a-zA-Z0-9]/_}"
    local "$slot="
  done
  # Identifier buckets keep Bash 3.2 lookups cheap; verify full keys on collisions.
  for (( i=0; i<${#NS_A[@]}; i++ )); do
    slot="NS_OWNER_${NS_AI_KEY[i]//[^a-zA-Z0-9]/_}"
    printf -v "$slot" '%s' "${!slot} $i"
  done
  for (( i=0; i<${#NS_A[@]}; i++ )); do
    slot="NS_OWNER_${NS_AI_PARENT[i]//[^a-zA-Z0-9]/_}"
    owners="${!slot-}"
    for j in $owners; do
      [[ "${NS_AI_GROUP[j]}" != "${NS_AI_GROUP[i]}" || "${NS_AI_KEY[j]}" != "${NS_AI_PARENT[i]}" ]] || NS_CHILDREN[j]="${NS_CHILDREN[j]} $i"
    done
  done
  for (( j=0; j<${#NS_T[@]}; j++ )); do
    if [[ "${NS_INDEX_T[j]:-}" != "${NS_T[j]}" ]]; then
      loomy_native_read "${NS_T[j]}" _ _ key sid parent state outcome _ _ duration _
      NS_TI_KEY[j]="$key"; NS_TI_GROUP[j]="$sid"; NS_TI_PARENT[j]="$parent"
      NS_TI_STATE[j]="$state"; NS_TI_OUTCOME[j]="$outcome"; NS_TI_DURATION[j]="$duration"
      NS_INDEX_T[j]="${NS_T[j]}"
    fi
    parent="${NS_TI_PARENT[j]}"; sid="${NS_TI_GROUP[j]}"
    slot="NS_OWNER_${parent//[^a-zA-Z0-9]/_}"
    owners="${!slot-}"
    for i in $owners; do
      [[ "${NS_AI_GROUP[i]}" != "$sid" || "${NS_AI_KEY[i]}" != "$parent" ]] || NS_AGENT_TURNS[i]="${NS_AGENT_TURNS[i]} $j"
    done
  done
  for (( j=0; j<${#NS_G[@]}; j++ )); do
    loomy_native_read "${NS_G[j]}" _ _ key _
    NS_G_KEY[j]="$key"
    NS_GROUP_AGENTS[j]=""; NS_GROUP_ROOTS[j]=""
    for (( i=0; i<${#NS_A[@]}; i++ )); do
      [[ "${NS_AI_GROUP[i]}" == "$key" ]] || continue
      NS_GROUP_AGENTS[j]="${NS_GROUP_AGENTS[j]} $i"
      parent="${NS_AI_PARENT[i]}"
      if [[ "$parent" != "$key" && -n "$parent" ]]; then
        slot="NS_OWNER_${parent//[^a-zA-Z0-9]/_}"
        owners="${!slot-}"; sid=-1
        for i_owner in $owners; do
          [[ "${NS_AI_GROUP[i_owner]}" != "$key" || "${NS_AI_KEY[i_owner]}" != "$parent" ]] || { sid=$i_owner; break; }
        done
        (( sid < 0 )) || continue
      fi
      NS_GROUP_ROOTS[j]="${NS_GROUP_ROOTS[j]} $i"
    done
  done
  loomy_compact_ids ${NS_AI_KEY[@]+"${NS_AI_KEY[@]:0:${#NS_A[@]}}"}; NS_AI_SHORT=(${LC_SHORT[@]+"${LC_SHORT[@]}"})
  for (( i=0; i<${#NS_A[@]}; i++ )); do ids+=("${NS_AI_TURN[i]}"); done
  for (( j=0; j<${#NS_T[@]}; j++ )); do ids+=("${NS_TI_KEY[j]}"); done
  loomy_compact_ids ${ids[@]+"${ids[@]}"}
  for (( i=0; i<${#NS_A[@]}; i++ )); do NS_AI_TURNSHORT[i]="${LC_SHORT[i]}"; done
  for (( j=0; j<${#NS_T[@]}; j++ )); do NS_TI_SHORT[j]="${LC_SHORT[j+${#NS_A[@]}]}"; done
  loomy_compact_ids ${NS_G_KEY[@]+"${NS_G_KEY[@]:0:${#NS_G[@]}}"}; NS_G_SHORT=(${LC_SHORT[@]+"${LC_SHORT[@]}"})
  NS_INDEX_SEQ=$LV_SEQ
}

# State word with the glyph that matches the README legend; a finished turn that reports partial or blocked work is
# shown as that outcome, never as "done" with a contradicting word. Unknown outcomes add nothing.
loomy_native_outcome() {
  local state="$1" outcome="$2" word
  case "$state" in
    done)
      case "$outcome" in
        partial) tv word partial; NS_OUT="△ $word" ;;
        blocked) tv word blocked; NS_OUT="■ $word" ;;
        *) tv word "done"; NS_OUT="✓ $word" ;;
      esac ;;
    failed) tv word failed; NS_OUT="✗ $word" ;;
    interrupted) tv word interrupted; NS_OUT="⊘ $word" ;;
    lost) tv word lost; NS_OUT="! $word" ;;
    *) tv word "${state:-unknown}"; NS_OUT="$word" ;;
  esac
  case "$state" in done|idle) ;; *) case "$outcome" in partial|blocked) tv word "$outcome"; NS_OUT="$NS_OUT · $word" ;; esac ;; esac
}

# Live-block policy: running agents first (newest first), then agents that ended within the last 30 minutes (newest
# first). Everything older, and every lost agent, folds into one summary line of the live group and is listed only in
# the recap, newest first. An agent stays visible while any descendant is shown.
NS_RECENT_S=1800
loomy_native_stamp() {
  local ai="$1" st="${NS_AI_STATE[$1]}" ts=0
  if [[ "$st" == running || "$st" == waiting ]]; then ts="${NS_AI_START[ai]:-0}"
  else
    ts="${NS_AI_END[ai]:-}"
    [[ "$ts" =~ ^[1-9][0-9]*$ ]] || ts="${NS_AI_SEEN[ai]:-}"
    [[ "$ts" =~ ^[1-9][0-9]*$ ]] || ts="${NS_AI_START[ai]:-0}"
  fi
  [[ "$ts" =~ ^[0-9]+$ ]] || ts=0
  NS_STAMP=$ts
}
loomy_native_keep() {
  local ai="$1" depth="${2:-0}" st="${NS_AI_STATE[$1]}" keep=0 child
  if [[ "$st" == running || "$st" == waiting ]]; then keep=1
  elif [[ "$st" != lost ]]; then
    loomy_native_stamp "$ai"
    (( NS_STAMP > 0 && LV_NOW - NS_STAMP <= NS_RECENT_S )) && keep=1
  fi
  if (( ! keep && depth < 32 )); then
    for child in ${NS_CHILDREN[ai]}; do
      loomy_native_keep "$child" $(( depth + 1 )) && { keep=1; break; }
    done
  fi
  (( keep ))
}
# Folded agents of the live groups: NS_FOLD_SET ("|index|..."), per-group counts NS_FOLD_N / NS_FOLD_LOST.
loomy_native_fold() {
  local gi ai presence st
  NS_FOLD_SET="|"; NS_FOLD_N=(); NS_FOLD_LOST=(); NS_FOLD_NEXT=0; NS_FOLD_SEQ=$LV_SEQ; NS_FOLD_GEN=$(( ${NS_FOLD_GEN:-0} + 1 ))
  for (( gi=0; gi<${#NS_G[@]}; gi++ )); do
    loomy_native_read "${NS_G[gi]}" _ _ _ _ _ _ presence _
    [[ "$presence" == live ]] || continue
    NS_FOLD_N[gi]=0; NS_FOLD_LOST[gi]=0
    for ai in ${NS_GROUP_AGENTS[gi]}; do
      st="${NS_AI_STATE[ai]}"
      if [[ "$st" != running && "$st" != waiting && "$st" != lost ]]; then
        loomy_native_stamp "$ai"
        if (( NS_STAMP > 0 && LV_NOW - NS_STAMP <= NS_RECENT_S )) && { (( NS_FOLD_NEXT == 0 )) || (( NS_STAMP + NS_RECENT_S + 1 < NS_FOLD_NEXT )); }; then NS_FOLD_NEXT=$(( NS_STAMP + NS_RECENT_S + 1 )); fi
      fi
      loomy_native_keep "$ai" && continue
      NS_FOLD_SET="$NS_FOLD_SET$ai|"; NS_FOLD_N[gi]=$(( NS_FOLD_N[gi] + 1 ))
      st="${NS_AI_STATE[ai]}"; [[ "$st" != lost ]] || NS_FOLD_LOST[gi]=$(( NS_FOLD_LOST[gi] + 1 ))
    done
  done
  # The frame may fold more (loomy_native_render) to stay within the viewport: keep the age-based fold as its base.
  NS_FOLD_SET_BASE="$NS_FOLD_SET"; NS_FOLD_N_BASE=()
  for (( gi=0; gi<${#NS_G[@]}; gi++ )); do [[ -z "${NS_FOLD_N[gi]:-}" ]] || NS_FOLD_N_BASE[gi]=${NS_FOLD_N[gi]}; done
}
# loomy_native_sorted <indexes...> -> NS_SORTED: running first, then newest first (the recap lists finished agents
# newest first, then the active ones). Insertion sort in the shell for small sets, one sort(1) beyond.
loomy_native_sorted() {
  local ai class n=0 i j key idx srt_k=() srt_i=() lines=""
  NS_SORTED=""
  (( $# > 1 )) || { NS_SORTED="$*"; return 0; }
  for ai in "$@"; do
    loomy_native_stamp "$ai"; class=1
    if [[ "${NS_AI_STATE[ai]}" == running || "${NS_AI_STATE[ai]}" == waiting ]]; then
      if (( ${NS_RECAP:-0} )); then class=2; else class=0; fi
    fi
    key=$(( class * 10000000000 + 9999999999 - NS_STAMP ))
    if (( $# > 48 )); then lines="$lines$key $ai"$'\n'; continue; fi
    j=$n
    while (( j > 0 )) && (( srt_k[j-1] > key )); do srt_k[j]=${srt_k[j-1]}; srt_i[j]=${srt_i[j-1]}; j=$(( j - 1 )); done
    srt_k[j]=$key; srt_i[j]=$ai; n=$(( n + 1 ))
  done
  if (( $# > 48 )); then
    while read -r _ idx; do NS_SORTED="$NS_SORTED$idx "; done < <(printf '%s' "$lines" | LC_ALL=C sort -k1,1n -k2,2nr)
  else
    for (( i=0; i<n; i++ )); do NS_SORTED="$NS_SORTED${srt_i[i]} "; done
  fi
}

# Cache fitted-row inputs, not timer text: duration-width transitions still refit exactly.
loomy_native_draw() {
  local i r elapsed state age
  for (( i=0; i<${#NS_DRAW_TYPE[@]}; i++ )); do
    # An R record repeats the record NS_DRAW_AT (a recap row replayed from the live block).
    r=$i; [[ "${NS_DRAW_TYPE[i]}" != R ]] || r=${NS_DRAW_AT[i]}
    if [[ "${NS_DRAW_TYPE[r]}" == S ]]; then loomy_live_line "${NS_DRAW_TEXT[r]}"; continue; fi
    elapsed="${NS_DRAW_TIME[r]}"; state="${NS_DRAW_STATE[r]}"
    if [[ "${NS_DRAW_CLOCK[r]}" == elapsed ]]; then
      age=$(( LV_NOW - NS_DRAW_AT[r] )); (( age >= 0 )) || age=0
      loomy_live_time "$age"; elapsed="$LV_TIME"
    elif [[ "${NS_DRAW_CLOCK[r]}" == idle ]]; then
      age=$(( LV_NOW - NS_DRAW_AT[r] )); (( age >= 0 )) || age=0
      loomy_live_time "$age"; tv state 'waiting since %s' "$LV_TIME"
      state="${NS_DRAW_STATE[r]} · $state"
    fi
    NS_STATE_KIND="${NS_DRAW_KIND[r]:-}" NS_CELL_FIT="${NS_DRAW_CELL[r]:-0}" NS_CELL_ROW="$r" NS_CELL_HINT="${NS_DRAW_CELL_META[r]:-}" loomy_native_line "${NS_DRAW_PREFIX[r]}" "${NS_DRAW_TASK[r]}" "${NS_DRAW_MODEL[r]}" "$state" "$elapsed"
  done
}

# Colour of a state word: the outcome glyph first, then the raw state (NS_STATE_KIND) for plain words.
loomy_native_paint() {
  case "$1" in
    "✓"*) NS_PAINT="$C_GREEN" ;;
    "✗"*) NS_PAINT="$C_RED" ;;
    "⊘"*) NS_PAINT="$C_DIM$C_RED" ;;
    "△"*|"■"*|"⇄"*|"Ⅱ"*|"!"*) NS_PAINT="$C_YELLOW" ;;
    *) case "${NS_STATE_KIND:-}" in running|waiting|active) NS_PAINT="$C_YELLOW" ;; *) NS_PAINT="$C_DIM" ;; esac ;;
  esac
}

# State and elapsed are reserved before fitting task, model or other optional detail.
loomy_native_line() {
  local prefix="$1" task="$2" model="$3" state="$4" elapsed="$5" suffix room text part cell_row="${NS_CELL_ROW:--1}"
  local NS_RECORD_NATIVE="${NS_RECORD_NATIVE:-0}"
  if [[ "${NS_RECORD:-0}" == 1 && "$NS_RECORD_NATIVE" == 0 && -n "${NS_TIMER_KIND:-}" ]]; then
    NS_RECORD_NATIVE=1
    local n=${#NS_DRAW_TYPE[@]}
    NS_DRAW_TYPE[n]=D; NS_DRAW_PREFIX[n]="$prefix"; NS_DRAW_TASK[n]="$task"; NS_DRAW_MODEL[n]="$model"
    NS_DRAW_AGENT[n]="${NS_ROW_AGENT:-}"; NS_DRAW_STATE[n]="${NS_TIMER_STATE:-$state}"; NS_DRAW_TIME[n]="$elapsed"; NS_DRAW_KIND[n]="${NS_STATE_KIND:-}"
    NS_DRAW_CLOCK[n]="${NS_TIMER_KIND:-}"; NS_DRAW_AT[n]="${NS_TIMER_AT:-0}"
    NS_DRAW_CELL[n]="${NS_CELL_FIT:-0}"; cell_row=$n
  fi
  # Compound evidence labels can wrap on very narrow terminals; each state word stays whole.
  if (( ${#state} + ${#elapsed} + 4 > LV_WIDTH )) && [[ "$state" == *" · "* ]]; then
    part="${state%% · *}"
    loomy_native_line "$prefix" "$task" "$model" "$part" "$elapsed"
    loomy_native_line '  ' '' '' "${state#* · }" "$elapsed"
    return 0
  fi
  suffix=" $state · $elapsed"
  room=$(( LV_WIDTH - ${#prefix} - ${#suffix} - ${#model} ))
  if (( room < 0 )); then
    room=$(( LV_WIDTH - ${#prefix} - ${#suffix} )); (( room >= 0 )) || room=0
    ai_task_title "$model" "$room"; model="$AI_TASK_TITLE"
    room=$(( LV_WIDTH - ${#prefix} - ${#suffix} - ${#model} ))
  fi
  if (( room < 0 )); then prefix=""; room=$(( LV_WIDTH - ${#suffix} )); fi
  (( room >= 0 )) || room=0
  if [[ "${NS_CELL_FIT:-0}" == 0 ]]; then ai_task_title "$task" "$room"
  else
    loomy_native_cell_title "$task" "$room" "${NS_CELL_HINT:-}"
    (( cell_row < 0 )) || NS_DRAW_CELL_META[cell_row]="$NS_CELL_LAST_META"
  fi
  task="$AI_TASK_TITLE"
  # Colour after layout: widths above count visible characters only (loomy_live_clip skips colour sequences).
  loomy_native_paint "$state"; [[ -z "${NS_PAINT_FORCE:-}" ]] || NS_PAINT="$NS_PAINT_FORCE"
  [[ -z "$prefix" ]] || prefix="${C_RAIL}${prefix}${C_RESET}"
  [[ -z "$model" ]] || model="${C_CYAN}${model}${C_RESET}"
  text="${prefix}${task}${model} ${NS_PAINT}${state}${C_RESET}${C_DIM} · ${elapsed}${C_RESET}"
  loomy_live_line "$text"
}

loomy_native_agent() {
  local wanted="$1" depth="$2" group="$3" row kind key sid parent state role task model effort start end duration outcome turn seen turnstate turns indent="" i label age d tkey ta tstate tout tduration active=0 word idle_word ai="${4:-0}" child_index turn_index
  local NS_TIMER_KIND="" NS_TIMER_AT=0 NS_TIMER_STATE="" was_idle=0 memo="" lines_at=0 draws_at=0
  local NS_CELL_FIT="${NS_AI_FALLBACK[ai]:-0}"
  (( depth < 32 )) || return 0
  [[ "$wanted" != "$group" && "${NS_VISITED_IDX[ai]:-0}" == 0 ]] || return 0
  NS_VISITED_IDX[ai]=1
  # An active agent's own rows depend only on depth and turn detail: the recap replays the live block's.
  if (( ${NS_MEMO_ON:-0} )) && [[ "${NS_AI_STATE[ai]}" == running || "${NS_AI_STATE[ai]}" == waiting ]]; then
    memo="$depth|$(( ${NS_MODE:-0} < 2 ))"
    if (( ! ${NS_RECAP:-0} )); then lines_at=${#LV_FRAME_LINES[@]}; draws_at=${#NS_DRAW_TYPE[@]}
    elif [[ "${NS_MEMO_KEY[ai]:-}" == "$memo" ]]; then
      loomy_native_replay "$ai"
      loomy_native_sorted ${NS_CHILDREN[ai]}
      for child_index in $NS_SORTED; do loomy_native_agent "${NS_AI_KEY[child_index]}" "$(( depth + 1 ))" "$group" "$child_index"; done
      return 0
    fi
  fi
  if (( ! ${NS_RECAP:-0} && ${NS_MODE:-0} == 0 )) && [[ "$NS_FOLD_SET" == *"|$ai|"* ]]; then return 0; fi
  # An ended row is either in the live block or in the recap, never in both.
  if (( ${NS_RECAP:-0} )) && [[ -n "${NS_LIVE_MODE:-}" ]]; then
    local shown=0
    # Active rows stay in the recap too: its scrolling detail keeps every active agent reachable.
    if [[ "${NS_AI_STATE[ai]}" != running && "${NS_AI_STATE[ai]}" != waiting && "$NS_LIVE_MODE" == 0 && "$NS_FOLD_SET" != *"|$ai|"* ]]; then shown=1; fi
    if (( shown )); then
      loomy_native_sorted ${NS_CHILDREN[ai]}
      for child_index in $NS_SORTED; do loomy_native_agent "${NS_AI_KEY[child_index]}" "$(( depth + 1 ))" "$group" "$child_index"; done
      return 0
    fi
  fi
  if (( ${NS_MODE:-0} > 0 )) && [[ "${NS_AI_STATE[ai]}" != running && "${NS_AI_STATE[ai]}" != waiting ]]; then
    loomy_native_sorted ${NS_CHILDREN[ai]}
    for child_index in $NS_SORTED; do loomy_native_agent "${NS_AI_KEY[child_index]}" "$(( depth + 1 ))" "$group" "$child_index"; done
    return 0
  fi
  row="${NS_A[ai]}"
  if [[ "$row" == "N|A|$wanted|"* ]]; then
    key="${NS_AI_KEY[ai]}"; state="${NS_AI_STATE[ai]}"; role="${NS_AI_ROLE[ai]}"; task="${NS_AI_TASK[ai]}"
    model="${NS_AI_MODEL[ai]}"; effort="${NS_AI_EFFORT[ai]}"; start="${NS_AI_START[ai]}"; end="${NS_AI_END[ai]}"
    duration="${NS_AI_DURATION[ai]}"; outcome="${NS_AI_OUTCOME[ai]}"; turn="${NS_AI_TURN[ai]}"
    turnstate="${NS_AI_TURNSTATE[ai]}"; turns="${NS_AI_TURNS[ai]}"; seen="${NS_AI_SEEN[ai]:-}"
    for (( i=0; i<depth; i++ )); do indent="$indent  "; done
    active=0; [[ "$state" != running && "$state" != waiting ]] || active=1
    local NS_STATE_KIND="$state"
    label="${task:-${role:-agent} ${NS_AI_SHORT[ai]}}"
    [[ "${NS_AI_FALLBACK[ai]:-0}" != 1 ]] || label="${role:-agent} ${NS_AI_SHORT[ai]} · $task"
    NS_TIMER_KIND=elapsed; NS_TIMER_AT=${start:-0}; NS_TIMER_STATE=""
    age=$(( LV_NOW - ${start:-LV_NOW} )); (( age >= 0 )) || age=0
    loomy_live_time "$age"; d="$LV_TIME"
    (( ${start:-0} > 0 )) || { d="—"; NS_TIMER_KIND=""; }
    tv idle_word idle
    if [[ "$state" == "done" ]]; then
      loomy_native_outcome "done" "$outcome"
      if [[ "$turns" == 1 ]]; then tv word '1 turn'; else tv word '%s turns' "$turns"; fi
      state="$NS_OUT · $word"
    elif [[ "$state" == idle ]]; then
      was_idle=1; state="✓ $idle_word"
      if [[ "$outcome" == partial || "$outcome" == blocked ]]; then loomy_native_outcome "done" "$outcome"; state="$NS_OUT · $idle_word"; fi
      if (( ${turns:-0} > 1 )); then tv word '%s turns' "$turns"; state="$state · $word"; fi
    elif [[ "$state" == lost ]]; then
      # No evidence for longer than the lease: never running; the clock shows the time since the last evidence.
      loomy_native_outcome lost ""; state="$NS_OUT"
      if [[ "$seen" =~ ^[1-9][0-9]*$ ]]; then NS_TIMER_AT=$seen; age=$(( LV_NOW - seen )); (( age >= 0 )) || age=0; loomy_live_time "$age"; d="$LV_TIME"; fi
    elif [[ "$state" == failed || "$state" == interrupted ]]; then
      loomy_native_outcome "$state" "$outcome"; state="$NS_OUT"
    else tv state "$state"; fi
    if (( was_idle )) && [[ "$end" =~ ^[0-9]+$ ]]; then
      NS_TIMER_KIND=idle; NS_TIMER_AT=$end; NS_TIMER_STATE="$state"
      age=$(( LV_NOW - end )); (( age >= 0 )) || age=0
      loomy_live_time "$age"; d="$LV_TIME"; tv word 'waiting since %s' "$d"; state="$state · $word"; d="—"
    fi
    if [[ "$model" == gpt-* || "$model" == claude-* ]]; then loomy_live_short_model "$model"; model=" $LV_SHORT${effort:+ $effort}"; else model=""; fi
    if (( ${NS_MODE:-0} == 0 )) || (( active )); then
      if [[ -n "$memo" && "${NS_MEMO_KEY[ai]:-}" == "$depth|0" ]]; then
        # Only the agent row was fitted (live block without turn detail): replay it, fit the turn rows below.
        loomy_native_replay "$ai"
      elif [[ "${NS_SELECTED:-*}" == '*' || "$NS_SELECTED" == *"|$key|"* ]]; then
        NS_ROW_AGENT="$key" loomy_native_line "${indent}┣━ " "$label" "$model" "$state" "$d"
      fi
    fi
    NS_TIMER_STATE=""; [[ "$NS_TIMER_KIND" != idle ]] || NS_TIMER_KIND=""
    if (( ${NS_MODE:-0} < 2 )) && [[ -n "$turn" ]] && { (( ${NS_MODE:-0} == 0 )) || (( active )); }; then
      loomy_native_outcome "${turnstate:-unknown}" "$outcome"; tstate="$NS_OUT"; NS_STATE_KIND="${turnstate:-unknown}"
      [[ "$duration" != "—" ]] || { d="—"; NS_TIMER_KIND=""; }
      if [[ "$duration" =~ ^[0-9]+([.][0-9]+)?$ && -n "$end" ]]; then loomy_live_time "$duration"; d="$LV_TIME"; NS_TIMER_KIND=""; fi
      local turnlabel="turn ${NS_AI_TURNSHORT[ai]}"
      [[ -z "$end" ]] || { tv word 'last turn %s' "$d"; turnlabel="$turnlabel · $word"; }
      loomy_native_line "${indent}┃  ┗━ " "$turnlabel" "" "$tstate" "$d"
    fi
    NS_TIMER_KIND=""
    for turn_index in ${NS_AGENT_TURNS[ai]}; do
      # The recap folds historical turns of ended agents; keep only the latest evidence above.
      (( ! ${NS_RECAP:-0} || active )) || break
      tkey="${NS_TI_KEY[turn_index]}"; ta="${NS_TI_PARENT[turn_index]}"
      tstate="${NS_TI_STATE[turn_index]}"; tout="${NS_TI_OUTCOME[turn_index]}"; tduration="${NS_TI_DURATION[turn_index]}"
      (( ${NS_MODE:-0} < 2 )) || break
      (( ${NS_MODE:-0} == 0 )) || (( active )) || continue
      [[ "$ta" == "$wanted" && "$tkey" != "$turn" ]] || continue
      NS_STATE_KIND="$tstate"; loomy_native_outcome "$tstate" "$tout"; tstate="$NS_OUT"
      if [[ "$tduration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then loomy_live_time "$tduration"; d="$LV_TIME"; else d="—"; fi
      loomy_native_line "${indent}┃  ┗━ " "turn ${NS_TI_SHORT[turn_index]}" "" "$tstate" "$d"
    done
    [[ -z "$memo" || "${NS_RECAP:-0}" == 1 ]] || { NS_MEMO_KEY[ai]="$memo"; NS_MEMO_LINES[ai]="$lines_at ${#LV_FRAME_LINES[@]}"; NS_MEMO_DRAWS[ai]="$draws_at ${#NS_DRAW_TYPE[@]}"; }
  fi
  loomy_native_sorted ${NS_CHILDREN[ai]}
  for child_index in $NS_SORTED; do
    loomy_native_agent "${NS_AI_KEY[child_index]}" "$(( depth + 1 ))" "$group" "$child_index"
  done
}

# Append an agent's rows fitted earlier in this frame; timer frames redraw them through references to their records.
loomy_native_replay() {
  local ai="$1" i n from="${NS_MEMO_LINES[$1]% *}" to="${NS_MEMO_LINES[$1]#* }"
  for (( i=from; i<to; i++ )); do LV_FRAME_LINES+=("${LV_FRAME_LINES[i]}"); done
  from="${NS_MEMO_DRAWS[ai]% *}"; to="${NS_MEMO_DRAWS[ai]#* }"
  for (( i=from; i<to; i++ )); do n=${#NS_DRAW_TYPE[@]}; NS_DRAW_TYPE[n]=R; NS_DRAW_AT[n]=$i; done
}

# Routing detail is optional when the active hierarchy needs the available height. One family prefix per
# family, one short name per model (an alias such as "sonnet" folds into "sonnet-5-5"); stale groups have none.
loomy_native_route() {
  local model fam ai gi="$2" list entry other keep text="" unknown=0 families="|" word
  for ai in ${NS_GROUP_AGENTS[gi]}; do
    fam="${NS_AI_KEY[ai]%%:*}"
    case "$families" in *"|$fam|"*) ;; *) families="$families$fam|" ;; esac
  done
  for fam in ${families//|/ }; do
    list="|"; unknown=0
    for ai in ${NS_GROUP_AGENTS[gi]}; do
      [[ "${NS_AI_KEY[ai]%%:*}" == "$fam" ]] || continue
      model="${NS_AI_MODEL[ai]}"
      [[ -n "$model" ]] || { case "${NS_AI_STATE[ai]}" in done|failed|interrupted|lost|partial|blocked) ;; *) unknown=1 ;; esac; continue; }
      loomy_live_short_model "$model"
      case "$list" in *"|$LV_SHORT|"*) ;; *) list="$list$LV_SHORT|" ;; esac
    done
    keep=""
    for entry in ${list//|/ }; do
      other=0
      for model in ${list//|/ }; do if [[ "$model" != "$entry" && "$model" == "$entry"-* ]]; then other=1; fi; done
      (( other )) || keep="${keep:+$keep, }$entry"
    done
    if (( unknown )); then tv word 'model unknown'; keep="${keep:+$keep, }$word"; fi
    [[ -z "$keep" ]] || text="${text:+$text · }$fam: $keep"
  done
  [[ -z "$text" ]] || loomy_live_line "  ${C_DIM}LOOMY · $text${C_RESET}"
}

# Modes: full hierarchy, finished summary, one row per active agent, bare active list. The recap pass (NS_RECAP=1)
# repeats a group's heading, marked "recap", above its finished rows; a stale group appears only there.
loomy_native_group() {
  local row="$1" kind key tool surface cwd presence state model effort seen freshness label aid word fold_lost ai gi="$2" id age
  local NS_TIMER_KIND="" NS_TIMER_AT=0 NS_TIMER_STATE=""
  loomy_native_read "$row" kind kind key tool surface cwd presence state model effort seen _ freshness
  id="${NS_G_SHORT[gi]}"; [[ "$key" != unassigned:* ]] || id=""
  [[ "$surface" != unknown ]] || surface=""
  label="$tool${surface:+ $surface}${id:+ $id}${cwd:+ · $cwd}"
  [[ "$key" != unassigned:* ]] || { tv word 'earlier bridge runs'; label="$tool · $word"; }
  [[ -z "$effort" ]] || effort="${effort/medium/med}"
  age="—"
  if [[ "$presence" == live ]]; then
    tv word live; label="$label · $word"; tv state "${state:-unknown}"
    if [[ -n "$model" ]]; then
      if [[ -n "$effort" ]]; then :; else tv effort unknown; fi
      [[ "$freshness" != catching_up ]] || { tv word 'catching up'; effort="$effort · $word"; }
      loomy_live_short_model "$model"; model=" $LV_SHORT $effort"
    fi
  else
    tv state stale; model=""
    if [[ "$seen" =~ ^[1-9][0-9]*$ ]]; then
      NS_TIMER_KIND=elapsed; NS_TIMER_AT=$seen
      age=$(( LV_NOW - seen )); (( age >= 0 )) || age=0; loomy_live_time "$age"; age="$LV_TIME"
    fi
  fi
  if (( ${NS_RECAP:-0} )); then
    tv word recap
    if [[ "$presence" == live ]]; then state="$word"; else state="$state · $word"; fi
    model=""
  fi
  NS_STATE_KIND="$state" loomy_native_line '┏━ ' "$label" "$model" "$state" "$age"
  NS_TIMER_KIND=""
  (( NS_MODE >= 3 || NS_RECAP )) || [[ "$presence" != live ]] || loomy_native_route "$key" "$gi"
  NS_VISITED_IDX=()
  local sort_index=$(( gi * 2 + ${NS_RECAP:-0} )) sort_key="${NS_ORDER_SEQ:-0}|${NS_GROUP_ROOTS[gi]}"
  if [[ "${NS_SORT_ROOT_KEY[sort_index]:-}" == "$sort_key" ]]; then NS_SORTED="${NS_SORT_ROOTS[sort_index]}";
  else
    loomy_native_sorted ${NS_GROUP_ROOTS[gi]}
    NS_SORT_ROOT_KEY[sort_index]="$sort_key"; NS_SORT_ROOTS[sort_index]="$NS_SORTED"
  fi
  for ai in $NS_SORTED; do
    loomy_native_agent "${NS_AI_KEY[ai]}" 1 "$key" "$ai"
  done
  # Late or unresolved parent links remain visible, then move under their proven parent.
  local unresolved=""
  for ai in ${NS_GROUP_AGENTS[gi]}; do
    [[ "${NS_VISITED_IDX[ai]:-0}" == 1 ]] || unresolved="$unresolved $ai"
  done
  loomy_native_sorted $unresolved
  for ai in $NS_SORTED; do loomy_native_agent "${NS_AI_KEY[ai]}" 1 "$key" "$ai"; done
  if (( ! NS_RECAP && NS_MODE == 0 && ${NS_FOLD_N[gi]:-0} > 0 )); then
    tv word '%s earlier' "${NS_FOLD_N[gi]}"
    if (( ${NS_FOLD_LOST[gi]:-0} > 0 )); then tv fold_lost '%s lost' "${NS_FOLD_LOST[gi]}"; word="$word · $fold_lost"; fi
    loomy_live_line "  $C_DIM+$word$C_RESET"
  fi
  (( NS_FINISHED == 0 || NS_MODE == 0 )) || { tv word '%s finished' "$NS_FINISHED"; loomy_live_line "  $C_DIM+$word$C_RESET"; }
  (( NS_MODE >= 3 )) || loomy_live_line "${C_RAIL}┗━${C_RESET}"
}

loomy_native_render() {
  local row kind key tool surface cwd presence state model effort seen freshness i j hidden=0 count=0
  local order=() scores=() modes=() full=() active_counts=() detail=() ended_counts=() routes=() score aid sid parent turn start end duration outcome
  local word usage total=0 overhead=1 phase biggest saving best current_cost next_cost selected='*' candidates=() starts=() candidate budget=0 available summary=0 compact=0
  local NS_CAPTURE_LINES=0 live_n=0
  if [[ "${LOOMY_WATCH_CAPTURE:-0}" == 1 && -z "${LV_FRAME:-}" ]]; then LV_FRAME_LINES=(); NS_CAPTURE_LINES=1; fi
  _ui_term_size; LV_WIDTH=$(( UI_COLS - 1 )); LV_HEIGHT=${LOOMY_WATCH_BODY_HEIGHT:-$UI_ROWS}
  (( LV_META_READY )) || loomy_live_metadata
  local NS_RECORD=0 NS_RECORD_NATIVE=0
  # The live block folds by age: recompute the fold on every projection change and when a recent agent ages out.
  loomy_native_index
  if [[ "${NS_FOLD_SEQ:--1}" != "$LV_SEQ" ]] || { (( ${NS_FOLD_NEXT:-0} > 0 )) && (( LV_NOW >= NS_FOLD_NEXT )); }; then loomy_native_fold; fi
  local draw_key="${NS_FOLD_GEN:-0}|$LV_SEQ|$LV_WIDTH|$LV_HEIGHT|${LOOMY_WATCH_VIEW:-tree}|${LOOMY_WATCH_TOOL:-}|${LOOMY_WATCH_PIN:-0}|${LOOMY_UI_LANG:-en}"
  if [[ -n "${LOOMY_NO_HEADER:-}" && "${NS_DRAW_KEY:-}" == "$draw_key" ]]; then
    loomy_native_draw
    (( ! NS_CAPTURE_LINES || ${NS_DEFER_RECAP_CLIP:-0} )) || printf -v LV_FRAME '%s\n' ${LV_FRAME_LINES[@]+"${LV_FRAME_LINES[@]}"}
    return 0
  fi
  if [[ -n "${LOOMY_NO_HEADER:-}" ]]; then
    NS_RECORD=1; NS_DRAW_AGENT=(); NS_DRAW_TYPE=(); NS_DRAW_TEXT=(); NS_DRAW_PREFIX=(); NS_DRAW_TASK=(); NS_DRAW_MODEL=()
    NS_DRAW_STATE=(); NS_DRAW_TIME=(); NS_DRAW_CLOCK=(); NS_DRAW_AT=(); NS_DRAW_KIND=(); NS_DRAW_CELL_META=()
  fi
  loomy_live_header
  [[ -n "${LOOMY_NO_HEADER:-}" ]] || { loomy_live_line "$LV_HEADER"; overhead=$(( overhead + 2 )); }
  local layout_key="${NS_FOLD_GEN:-0}|$LV_SEQ|$LV_WIDTH|$LV_HEIGHT|${LOOMY_WATCH_VIEW:-tree}|${LOOMY_WATCH_TOOL:-}"
  # Timers change row text, never the hierarchy/height budget; retain that work between deltas.
  if [[ "${NS_LAYOUT_KEY:-}" == "$layout_key" ]]; then
    order=(${NS_LAYOUT_ORDER[@]+"${NS_LAYOUT_ORDER[@]}"}); modes=(${NS_LAYOUT_MODES[@]+"${NS_LAYOUT_MODES[@]}"})
    ended_counts=(${NS_LAYOUT_ENDED[@]+"${NS_LAYOUT_ENDED[@]}"})
    count=$NS_LAYOUT_COUNT; hidden=$NS_LAYOUT_HIDDEN; compact=$NS_LAYOUT_COMPACT
    selected=$NS_LAYOUT_SELECTED; budget=$NS_LAYOUT_BUDGET
  else
    local gi gidx=()
    NS_FOLD_SET="${NS_FOLD_SET_BASE:-|}"; NS_FOLD_N=()
    for (( gi=0; gi<${#NS_G[@]}; gi++ )); do [[ -z "${NS_FOLD_N_BASE[gi]:-}" ]] || NS_FOLD_N[gi]=${NS_FOLD_N_BASE[gi]}; done
    for (( gi=0; gi<${#NS_G[@]}; gi++ )); do
      row="${NS_G[gi]}"
      loomy_native_read "$row" kind kind key tool surface cwd presence state model effort seen _ freshness
      # A stale session with no agent has nothing to show, live or in the recap.
      if [[ "$presence" != live && -z "${NS_GROUP_AGENTS[gi]// /}" ]]; then continue; fi
      if [[ ( "${LOOMY_WATCH_TOOL:-}" == codex || "${LOOMY_WATCH_TOOL:-}" == claude ) && "$tool" != "$LOOMY_WATCH_TOOL" ]]; then hidden=$(( hidden + 1 )); continue; fi
      score="${seen:-0}"; [[ "$presence" != live ]] || score=$(( score + 10000000000 ))
      j=${#order[@]}
      while (( j > 0 )) && { (( score > scores[j-1] )) || { (( score == scores[j-1] )) && [[ "$row" < "${order[j-1]}" ]]; }; }; do order[j]="${order[j-1]}"; scores[j]="${scores[j-1]}"; j=$(( j - 1 )); done
      order[j]="$row"; scores[j]="$score"
    done
    # Measure all groups before emitting any; a later lead must not land behind earlier history.
    for (( i=0; i<${#order[@]}; i++ )); do
      loomy_native_read "${order[i]}" _ _ key _
      full[i]=0; active_counts[i]=0; detail[i]=0; ended_counts[i]=0; routes[i]=0; modes[i]=0
      for (( j=0; j<${#NS_G[@]}; j++ )); do [[ "${NS_G[j]}" != "${order[i]}" ]] || break; done
      local group_index=$j agent_index turn_index
      gidx[i]=$group_index
      for agent_index in ${NS_GROUP_AGENTS[group_index]}; do
        aid="${NS_AI_KEY[agent_index]}"; state="${NS_AI_STATE[agent_index]}"
        start="${NS_AI_START[agent_index]}"; turn="${NS_AI_TURN[agent_index]}"
        routes[i]=1
        if [[ "$NS_FOLD_SET" == *"|$agent_index|"* ]]; then ended_counts[i]=$(( ended_counts[i] + 1 )); continue; fi
        full[i]=$(( full[i] + 1 )); [[ -z "$turn" ]] || full[i]=$(( full[i] + 1 ))
        if [[ "$state" == running || "$state" == waiting ]]; then
          active_counts[i]=$(( active_counts[i] + 1 )); count=$(( count + 1 )); [[ -z "$turn" ]] || detail[i]=$(( detail[i] + 1 ))
          candidates+=("$aid"); starts+=("${start:-0}")
        else ended_counts[i]=$(( ended_counts[i] + 1 )); fi
        for turn_index in ${NS_AGENT_TURNS[agent_index]}; do
          candidate="${NS_TI_KEY[turn_index]}"; sid="${NS_TI_PARENT[turn_index]}"
          [[ "$sid" == "$aid" && "$candidate" != "$turn" ]] || continue
          full[i]=$(( full[i] + 1 ))
          [[ "$state" != running && "$state" != waiting ]] || detail[i]=$(( detail[i] + 1 ))
        done
      done
      if (( ${NS_FOLD_N[group_index]:-0} > 0 )); then full[i]=$(( full[i] + 1 )); compact=1; fi
      # A stale session with nothing running lives only in the recap: no room in the live block.
      loomy_native_read "${order[i]}" _ _ _ _ _ _ presence _
      if [[ "$presence" != live ]] && (( active_counts[i] == 0 )); then modes[i]=9; compact=1; continue; fi
      live_n=$(( live_n + 1 ))
      total=$(( total + 2 + routes[i] + full[i] ))
    done
    total=$(( total + overhead )); available=$LV_HEIGHT
    # A running agent must never be pushed off-screen: when the frame does not fit, fold the recently ended rows first
    # (oldest ended first, across every live group) into each group's "+N earlier" line.
    if (( total > available )) && [[ "${LOOMY_WATCH_VIEW:-tree}" != list ]]; then
      local sq_lines="" sq_ai sq_g sq_cost sq_ok sq_child sq_turn sq_changed
      for (( i=0; i<${#order[@]}; i++ )); do
        (( modes[i] != 9 )) || continue
        loomy_native_read "${order[i]}" _ _ _ _ _ _ presence _
        [[ "$presence" == live ]] || continue
        for sq_ai in ${NS_GROUP_AGENTS[gidx[i]]}; do
          [[ "$NS_FOLD_SET" != *"|$sq_ai|"* ]] || continue
          case "${NS_AI_STATE[sq_ai]}" in running|waiting|lost) continue ;; esac
          loomy_native_stamp "$sq_ai"
          sq_lines="$sq_lines$NS_STAMP $sq_ai $i"$'\n'
        done
      done
      if [[ -n "$sq_lines" ]]; then
        sq_lines="$(printf '%s' "$sq_lines" | LC_ALL=C sort -k1,1n -k2,2n)"
        for _ in 1 2 3 4; do
          sq_changed=0
          while read -r _ sq_ai sq_g; do
            [[ -n "$sq_ai" ]] || continue
            (( total > available - 1 )) || break
            [[ "$NS_FOLD_SET" != *"|$sq_ai|"* ]] || continue
            sq_ok=1
            for sq_child in ${NS_CHILDREN[sq_ai]}; do [[ "$NS_FOLD_SET" == *"|$sq_child|"* ]] || { sq_ok=0; break; }; done
            (( sq_ok )) || continue
            sq_cost=1; [[ -z "${NS_AI_TURN[sq_ai]}" ]] || sq_cost=2
            for sq_turn in ${NS_AGENT_TURNS[sq_ai]}; do
              if [[ "${NS_TI_PARENT[sq_turn]}" == "${NS_AI_KEY[sq_ai]}" && "${NS_TI_KEY[sq_turn]}" != "${NS_AI_TURN[sq_ai]}" ]]; then sq_cost=$(( sq_cost + 1 )); fi
            done
            total=$(( total - sq_cost )); full[sq_g]=$(( full[sq_g] - sq_cost ))
            if (( ${NS_FOLD_N[gidx[sq_g]]:-0} == 0 )); then total=$(( total + 1 )); full[sq_g]=$(( full[sq_g] + 1 )); fi
            NS_FOLD_N[gidx[sq_g]]=$(( ${NS_FOLD_N[gidx[sq_g]]:-0} + 1 ))
            NS_FOLD_SET="$NS_FOLD_SET$sq_ai|"; compact=1; sq_changed=1
          done <<<"$sq_lines"
          (( sq_changed && total > available - 1 )) || break
        done
      fi
    fi
    # Leave one line for scrolling detail once compaction is needed.
    if (( total > available )) || [[ "${LOOMY_WATCH_VIEW:-tree}" == list ]]; then available=$(( available - 1 )); fi
    # Collapse finished agents first, then turn rows, then group decoration.
    for phase in 1 2 3; do
      while :; do
        biggest=-1; best=0
        for (( i=0; i<${#order[@]}; i++ )); do
          (( modes[i] < phase )) || continue
          summary=0; (( ended_counts[i] == 0 )) || summary=1
          case "${modes[i]}" in
            0) current_cost=$(( 2 + routes[i] + full[i] )) ;;
            1) current_cost=$(( 2 + routes[i] + active_counts[i] + detail[i] + summary )) ;;
            2) current_cost=$(( 2 + routes[i] + active_counts[i] + summary )) ;;
          esac
          case "$phase" in
            1) next_cost=$(( 2 + routes[i] + active_counts[i] + detail[i] + summary )) ;;
            2) next_cost=$(( 2 + routes[i] + active_counts[i] + summary )) ;;
            3) next_cost=$(( 1 + active_counts[i] + summary )) ;;
          esac
          saving=$(( current_cost - next_cost ))
          if (( saving > best )); then biggest=$i; best=$saving; fi
        done
        # The live list puts finished/idle agents into the recap even when space remains.
        if [[ "${LOOMY_WATCH_VIEW:-tree}" == list && "$phase" == 1 ]]; then
          for (( i=0; i<${#order[@]}; i++ )); do
            (( modes[i] == 0 )) || continue
            summary=0; (( ended_counts[i] == 0 )) || summary=1
            total=$(( total - full[i] + active_counts[i] + detail[i] + summary )); modes[i]=1; compact=1
          done
          break
        fi
        (( total > available && biggest >= 0 )) || break
        total=$(( total - best )); modes[biggest]=$phase; compact=1
      done
    done
    if (( total > available )); then
      # Keep every lead and use the remaining physical rows for the newest active identities.
      compact=1; selected='|'; budget=$(( available - overhead - live_n - 1 ))
      for (( i=0; i<${#order[@]}; i++ )); do (( modes[i] != 9 )) || continue; modes[i]=3; (( ended_counts[i] == 0 )) || budget=$(( budget - 1 )); done
      (( budget >= 0 )) || budget=0
      # Sort only when rows must be omitted, retaining just the visible newest starts.
      local newest=() newest_starts=()
      if (( budget > 0 )); then
        for (( i=0; i<${#candidates[@]}; i++ )); do
          score=${starts[i]}; j=${#newest[@]}; (( j <= budget )) || j=$budget
          while (( j > 0 )) && (( score >= newest_starts[j-1] )); do
            (( j >= budget )) || { newest[j]="${newest[j-1]}"; newest_starts[j]="${newest_starts[j-1]}"; }
            j=$(( j - 1 ))
          done
          (( j >= budget )) || { newest[j]="${candidates[i]}"; newest_starts[j]="$score"; }
        done
        for candidate in ${newest[@]+"${newest[@]}"}; do selected="$selected$candidate|"; done
      fi
    fi
    NS_LAYOUT_KEY="$layout_key"; NS_LAYOUT_ORDER=(${order[@]+"${order[@]}"})
    NS_LAYOUT_MODES=(${modes[@]+"${modes[@]}"}); NS_LAYOUT_ENDED=(${ended_counts[@]+"${ended_counts[@]}"})
    NS_LAYOUT_COUNT=$count; NS_LAYOUT_HIDDEN=$hidden; NS_LAYOUT_COMPACT=$compact
    NS_LAYOUT_SELECTED=$selected; NS_LAYOUT_BUDGET=$budget
  fi
  NS_RECAP=0
  # Memoize live rows for the recap only when both select every row; replays copy this frame's captured lines.
  NS_MEMO_KEY=(); local NS_MEMO_ON=$(( compact && NS_CAPTURE_LINES ))
  [[ "$selected" == '*' ]] || NS_MEMO_ON=0
  tv word '%s running' "$count"; tv usage 'native usage unknown'; loomy_live_line "$C_YELLOW$word$C_RESET$C_DIM · $usage$C_RESET"
  for (( i=0; i<${#order[@]}; i++ )); do
    (( modes[i] != 9 )) || continue
    NS_MODE=${modes[i]}; NS_FINISHED=${ended_counts[i]}; NS_SELECTED="$selected"
    for (( j=0; j<${#NS_G[@]}; j++ )); do [[ "${NS_G[j]}" != "${order[i]}" ]] || break; done
    loomy_native_group "${order[i]}" "$j"
  done
  [[ "$selected" == '*' ]] || { tv word '%s running' "$(( count - budget ))"; loomy_live_line "  $C_DIM+$word$C_RESET"; }
  # Watch pins everything before this delimiter; only the detailed remainder scrolls.
  [[ "${LOOMY_WATCH_PIN:-0}" != 1 ]] || loomy_live_line $'\036loomy-recap'
  if (( compact )); then
    NS_MEMO_ON=${#NS_MEMO_KEY[@]}
    for (( i=0; i<${#order[@]}; i++ )); do
      for (( j=0; j<${#NS_G[@]}; j++ )); do [[ "${NS_G[j]}" != "${order[i]}" ]] || break; done
      (( modes[i] > 0 || ${NS_FOLD_N[j]:-0} > 0 )) || continue
      NS_MODE=0; NS_FINISHED=0; NS_SELECTED='*'; NS_RECAP=1; NS_LIVE_MODE=${modes[i]}
      loomy_native_group "${order[i]}" "$j"
    done
    NS_RECAP=0; NS_LIVE_MODE=""
  fi
  (( count > 0 )) || { tv word 'No roles running'; loomy_live_line "$word"; }
  (( hidden == 0 )) || { tv word '%s hidden groups' "$hidden"; loomy_live_line "$word"; }
  [[ -n "${LOOMY_NO_HEADER:-}" ]] || loomy_live_line "$(loomy_live_keys)"
  if (( NS_RECORD )); then NS_DRAW_KEY="$draw_key"; else NS_DRAW_KEY=""; fi
  (( ! NS_CAPTURE_LINES || ${NS_DEFER_RECAP_CLIP:-0} )) || printf -v LV_FRAME '%s\n' ${LV_FRAME_LINES[@]+"${LV_FRAME_LINES[@]}"}
  return 0
}

# Compose a frame without a terminal: the lead/active block stays above the scrolling recap.
loomy_live_viewport() {
  local height="$2" offset="$3" line recap_rows=() rows=() boundary=0 room i row=0 rest="$1"
  UI_PAGE_L=(); LV_PINNED=0; LV_PAGE_LINES=0; LV_SCROLL_TOP=$offset
  if (( ${NS_DEFER_RECAP_CLIP:-0} )) || [[ -n "${LV_FRAME:-}" && ( "$rest" == "$LV_FRAME" || "$rest" == "${LV_FRAME%$'\n'}" ) ]]; then
    rows=(${LV_FRAME_LINES[@]+"${LV_FRAME_LINES[@]}"})
  else
    while [[ -n "$rest" ]]; do
      line="${rest%%$'\n'*}"
      if [[ "$rest" == *$'\n'* ]]; then rest="${rest#*$'\n'}"; else rest=""; fi
      rows+=("$line")
    done
  fi
  for line in ${rows[@]+"${rows[@]}"}; do
    if [[ "$line" == $'\036loomy-recap' ]]; then boundary=1; LV_PINNED=1
    elif (( boundary )); then recap_rows+=("$row"); else UI_PAGE_L+=("$line"); fi
    row=$(( row + 1 ))
  done
  # shellcheck disable=SC2034  # read by the watch loop (loomy-status.sh)
  LV_PAGE_LINES=$(( ${#UI_PAGE_L[@]} + ${#recap_rows[@]} ))
  (( LV_PINNED )) || return 0
  room=$(( height - ${#UI_PAGE_L[@]} )); (( room >= 0 )) || room=0
  LV_SCROLL_MAX=$(( ${#recap_rows[@]} - room )); (( LV_SCROLL_MAX >= 0 )) || LV_SCROLL_MAX=0
  (( LV_SCROLL_TOP <= LV_SCROLL_MAX )) || LV_SCROLL_TOP=$LV_SCROLL_MAX
  (( LV_SCROLL_TOP >= 0 )) || LV_SCROLL_TOP=0
  for (( i=LV_SCROLL_TOP; i<${#recap_rows[@]} && i<LV_SCROLL_TOP+room; i++ )); do
    row=${recap_rows[i]}; line="${rows[row]}"
    if (( ${NS_DEFER_RECAP_CLIP:-0} )) && [[ "${NS_UNCLIPPED_ROWS[row]:-0}" == 1 ]]; then
      loomy_live_clip "$line" "$LV_WIDTH"; line="$LV_CLIPPED"
    fi
    UI_PAGE_L+=("$line")
  done
}

loomy_live_accept() {
  local kind ts id event sid pid tool role model effort task status duration cost outcome excerpt requested offroute bridge costin scope agentid activity freshness resume_at display_role display_fallback key off i found selection selected attributed
  while IFS='|' read -r kind ts id event sid pid tool role model effort task status duration cost outcome excerpt requested offroute bridge costin scope agentid activity freshness resume_at display_role display_fallback; do
    case "$kind" in
      RESET) loomy_live_init; continue ;;
      OFFSET) LV_FILE_KEY="$ts"; LV_OFFSET="$id"; continue ;;
      SELECT) LV_SELECTION="$ts"; LV_SELECTED_SEQ="$id"; continue ;;
    esac
    LV_SEQ=$(( LV_SEQ + 1 ))
    # Journal fields are untrusted: numbers are digits or 0 before any arithmetic.
    ai_uint cost
    for (( i=0; i<${#LV_ID[@]}; i++ )); do
      [[ -z "$sid" || "${LV_SID[i]:-}" == "$sid" ]] || continue
      attributed=0
      [[ -z "$id" || "$id" != "${LV_ID[i]}" ]] || attributed=1
      [[ -z "$agentid" || -z "${LV_AGENT_ID[i]:-}" || "$agentid" != "${LV_AGENT_ID[i]}" ]] || attributed=1
      if [[ "$kind" == pid_dead || "$kind" == process_dead || "$kind" == delegation_pid_dead ]]; then
        [[ -z "$pid" || "$pid" != "${LV_PID[i]}" ]] || attributed=1
      fi
      if (( attributed )) && [[ "$kind" != delegation_start && "$ts" =~ ^[0-9]+$ ]] && (( ts > 0 )); then
        LV_EVENT_TS[i]="$ts"
        if [[ "${LV_STATUS[i]:-}" == interrupted ]]; then loomy_live_interrupted_duration "$i"; LV_END_SEQ[i]=$LV_SEQ; fi
      fi
      if [[ "$kind" == subagent_link && "$id" == "${LV_ID[i]}" && -n "$agentid" ]]; then LV_AGENT_ID[i]="$agentid"; fi
    done
    case "$kind:$event" in
      session:start) (( LV_SEQ == LV_SELECTED_SEQ )) || continue
        selection=$LV_SELECTION; selected=$LV_SELECTED_SEQ; key=$LV_FILE_KEY; off=$LV_OFFSET; i=$LV_SEQ; loomy_live_init; LV_FILE_KEY=$key; LV_OFFSET=$off; LV_SEQ=$i; LV_SELECTION=$selection; LV_SELECTED_SEQ=$selected; LV_SESSION_SEQ=$LV_SEQ; LV_SESSION="$sid"; LV_SESSION_PID="$pid"; LV_SESSION_TOOL="$tool"; LV_SESSION_MODEL="$model"; LV_SESSION_EFFORT="$effort"; LV_SESSION_OPEN=1; LV_REQUEST=-1 ;;
      session:end)
        [[ "$tool" == "$LV_SESSION_TOOL" ]] || continue
        if [[ -n "$sid" ]]; then [[ "$sid" != "$LV_SESSION" ]] || LV_SESSION_OPEN=0
        elif [[ "$pid" == "$LV_SESSION_PID" ]]; then LV_SESSION_OPEN=0; fi ;;
      usage:*)
        [[ -z "$sid" || -z "$LV_SESSION" || "$sid" == "$LV_SESSION" ]] || continue
        LV_USAGE=$(( LV_USAGE + ${cost:-0} ))
        if [[ "$scope" == lead && "$tool" == "$LV_SESSION_TOOL" ]]; then LV_ACTIVITY=$ts; LV_SESSION_MODEL="$model"; [[ -z "$effort" ]] || LV_SESSION_EFFORT="$effort"; fi ;;
      session_context:*)
        [[ "$tool" == "$LV_SESSION_TOOL" && "$pid" == "$LV_SESSION_PID" ]] || continue
        [[ "$sid" == "$LV_SESSION" ]] || continue
        LV_SESSION_MODEL="$model"; LV_SESSION_EFFORT="$effort"; LV_SESSION_CONTEXT_FRESHNESS="$freshness" ;;
      request:*)
        [[ -z "$sid" || -z "$LV_SESSION" || "$sid" == "$LV_SESSION" ]] || continue
        LV_ACTIVITY=$ts
        ai_task_title "$excerpt" 90; LV_REQ_ID+=("$id"); LV_REQ_TEXT+=("$AI_TASK_TITLE"); LV_REQ_TS+=("$ts"); LV_REQ_SID+=("$sid"); LV_REQUEST=$(( ${#LV_REQ_ID[@]} - 1 )) ;;
      agent_closed:*)
        for (( i=0; i<${#LV_ID[@]}; i++ )); do
          [[ "${LV_BRIDGE[i]:-}" == codex-native && "${LV_AGENT_ID[i]:-}" == "$agentid" && "${LV_SID[i]:-}" == "$sid" ]] || continue
          LV_CLOSED[i]=1
        done ;;
      delegation_activity:*)
        for (( i=0; i<${#LV_ID[@]}; i++ )); do
          [[ "${LV_ID[i]}" == "$id" && "${LV_BRIDGE[i]:-}" == codex-native ]] || continue
          [[ -z "$model" ]] || LV_MODEL[i]="$model"
          [[ -z "$effort" ]] || LV_EFFORT[i]="$effort"
          LV_OBSERVED[i]="$activity"; loomy_live_cache_row "$i"
        done ;;
      delegation_start:*)
        [[ -z "$sid" || -z "$LV_SESSION" || "$sid" == "$LV_SESSION" ]] || continue
        found=-1
        for (( i=0; i<${#LV_ID[@]}; i++ )); do [[ "${LV_ID[i]}" != "$id" ]] || found=$i; done
        (( found < 0 )) || continue
        LV_ID+=("$id"); LV_ROLE+=("$role"); LV_MODEL+=("$model"); LV_EFFORT+=("$effort"); LV_TASK+=("$task"); LV_PID+=("$pid"); LV_TS+=("$ts"); LV_SID+=("$sid")
        LV_REQ+=("$LV_REQUEST"); LV_START_SEQ+=("$LV_SEQ"); LV_FIN+=(0); LV_DURATION+=(0); LV_COST+=(0); LV_STATUS+=(""); LV_OUTCOME+=(""); LV_END_SEQ+=(0); LV_EVENT_TS+=(""); LV_AGENT_ID+=(""); LV_HAS_START+=(1)
        found=$(( ${#LV_ID[@]} - 1 )); LV_TOOL[found]="$tool"; LV_BRIDGE[found]="$bridge"; LV_REQUESTED[found]="$requested"; LV_OFF[found]="$offroute"; LV_AGENT_ID[found]="$agentid"; LV_DISPLAY_ROLE[found]="${display_role:-$role}"; LV_DISPLAY_FALLBACK[found]="${display_fallback:-0}"; loomy_live_cache_row "$found" ;;
      delegation:*)
        [[ -z "$sid" || -z "$LV_SESSION" || "$sid" == "$LV_SESSION" ]] || continue
        LV_DONE=$(( LV_DONE + 1 )); case "$status" in ok|paused|handed_over) ;; *) LV_ERRORS=$(( LV_ERRORS + 1 )) ;; esac
        [[ "$status" != interrupted ]] || outcome=interrupted
        found=-1
        for (( i=0; i<${#LV_ID[@]}; i++ )); do [[ "${LV_ID[i]}" != "$id" ]] || found=$i; done
        if (( found < 0 )); then
          # Older logs may contain an end without its start: still part of this session's recap.
          found=${#LV_ID[@]}; LV_ID+=("$id"); LV_ROLE+=("$role"); LV_MODEL+=("$model"); LV_EFFORT+=("$effort"); LV_TASK+=("$task"); LV_PID+=("${pid:-0}"); LV_TS+=("$ts"); LV_SID+=("$sid"); LV_REQ+=("$LV_REQUEST"); LV_START_SEQ+=("$LV_SEQ"); LV_EVENT_TS+=(""); LV_AGENT_ID+=(""); LV_HAS_START+=(0)
        fi
        [[ -z "$model" ]] || LV_MODEL[found]="$model"
        [[ -z "$effort" ]] || LV_EFFORT[found]="$effort"
        [[ -z "$task" ]] || LV_TASK[found]="$task"
        [[ -z "$tool" ]] || LV_TOOL[found]="$tool"
        [[ -z "$bridge" ]] || LV_BRIDGE[found]="$bridge"
        [[ -z "$requested" ]] || LV_REQUESTED[found]="$requested"
        [[ -z "$offroute" ]] || LV_OFF[found]="$offroute"
        [[ -z "$display_role" ]] || LV_DISPLAY_ROLE[found]="$display_role"
        [[ -z "$display_fallback" ]] || LV_DISPLAY_FALLBACK[found]="$display_fallback"
        [[ "$costin" != usage && "${LV_BRIDGE[found]:-}" != subagent ]] || cost=0
        loomy_live_cache_row "$found"
        [[ -z "$agentid" ]] || LV_AGENT_ID[found]="$agentid"
        LV_TURN_END[found]="$ts"
        LV_RESUME[found]="$resume_at"; LV_FIN[found]=1; LV_DURATION[found]="$duration"; LV_COST[found]="$cost"; LV_STATUS[found]="$status"; LV_OUTCOME[found]="$outcome"; LV_END_SEQ[found]=$LV_SEQ ;;
    esac
  done <<<"$1"
}

# LOCK L3 one-shot collection. One Perl process per command: one transient election (a
# contended slot is followed, never an error), one poll of each source under the guard, the
# guard released, then the pure reducer. The first output row is the owner facts (F|...);
# loomy_live_native_rows is the only place a command polls. Inside a watch frame
# (LOOMY_WATCH_ID) nothing is collected: the sampler owns the lifetime guard.
loomy_live_native_rows() {
  local native_root="$1"
  perl -MJSON::PP -MFcntl=O_RDONLY,O_RDWR,O_CREAT,O_NOFOLLOW -e "$AI_DISPLAY_CONTEXT_PERL$AI_JOURNAL_PREPARE_PL$AI_NATIVE_COLLECT_PL"'
    my ($module,$root,$sessions)=@ARGV; require Cwd;
    # One canonical spelling for every library: a symlinked install must not load a module twice.
    $module=Cwd::abs_path($module)//$module; require $module;
    $root=Cwd::abs_path($root)//exit 1;
    my $dir=$module; $dir =~ s{/[^/]+$}{};
    require "$dir/codex-native.pl"; require "$dir/claude-native.pl";
    my ($native,$claude);
    unless ($ENV{LOOMY_WATCH_ID}) {
        my $facts; ($native,$claude,$facts)=eval {Loomy::NativeCollect::collect($dir,$root,$sessions,($ENV{CLAUDE_CONFIG_DIR}//"$ENV{HOME}/.claude")."/projects")};
        print Loomy::NativeCollect::facts_line($facts),"\n" if ref($facts) eq "HASH";
    }
    my $state=Loomy::LiveState->new;
    for my $raw ($state->journal_records("$root/.loomy/logs/events.jsonl")) {
      my $d=Loomy::DisplayContext::prepare($raw); $state->consume($d);
      my $aid=$d->{agent_id}//$d->{id}//""; my $tool=$d->{tool}//$d->{family}//"";
      my $agent=$state->{agents}{"$tool:$aid"};
      if ($agent && (($agent->{latest}//"") eq ($d->{id}//"") || ($d->{type}//"") eq "agent_link")) {
        $agent->{display_fallback}=Loomy::DisplayContext::managed($raw) ? (Loomy::DisplayContext::fallback($raw) ? 1 : 2) : 0;
        $agent->{display_managed}=Loomy::DisplayContext::managed($raw);
      }
    }
    $state->prune_projection;
    $state->source_evidence($native); $state->claude_evidence($claude);
    for my $row ($state->projections($ENV{LOOMY_NATIVE_NOW}//time)) {
      if ($row =~ /^N\|A\|([^|]*)\|/) {
        my $agent=$state->{agents}{$1}; $row.="|".($agent->{display_fallback}//0);
        $row=Loomy::ContentPolicy::_encode_utf8($row) if $agent->{display_managed};
      }
      print "$row\n";
    }
  ' "$AI_LIVE_STATE_LIB" "$native_root" "${CODEX_HOME:-$HOME/.codex}/sessions" 2>/dev/null
}
# Owner facts of the last collection of this process (see ai_owner_note in journal.sh).
loomy_native_facts() {
  local IFS='|' f; read -r -a f <<<"${1#F|}"
  LV_OWNER_ROLE="${f[0]:-}"; LV_OWNER_STATUS="${f[1]:-}"; LV_OWNER_REASON="${f[2]:-}"; LV_OWNER_FILE="${f[3]:-}"
  LV_OWNER_STATE="${f[4]:-}"; LV_OWNER_FENCED="${f[5]:-}"; LV_OWNER_REFUSAL="${f[6]:-}"
  AI_OWNER_LONG=1 ai_owner_note "$LV_OWNER_ROLE" "$LV_OWNER_STATUS" "$LV_OWNER_REASON" "$LV_OWNER_FILE" "$LV_OWNER_STATE" "$LV_OWNER_FENCED" "$LV_OWNER_REFUSAL"
}
# A problem (or a draining owner) is stated once after the view; a plain follower is current and silent.
loomy_owner_note_line() {
  case "${AI_OWNER_KIND:-}" in problem|drain) printf '%s\n' "$AI_OWNER_NOTE" ;; esac
  return 0
}
# loomy_native_collect_once <root>: the command's single collection, taken before any view
# reads the journal. loomy_live_poll then replays its rows instead of collecting again.
loomy_native_collect_once() {
  local root="$1"
  [[ -z "${LOOMY_WATCH_ID:-}" ]] || return 0
  ai_display_context_init "$root"
  LV_POLL_ROWS="$(loomy_live_native_rows "$root")"; LV_POLL_DONE=1
  local first="${LV_POLL_ROWS%%$'\n'*}"
  if [[ "$first" == F\|* ]]; then loomy_native_facts "$first"; fi
  return 0
}

# loomy_live_poll <journal>: inode and offset also detect rotation/truncation. An incomplete append is retried.
loomy_live_poll() {
  local native_line native_root="${ROOT:-${1%/.loomy/logs/events.jsonl}}"
  ai_display_context_init "$native_root"
  # Keep adapter diagnostics out of the fitted frame.
  # Resolve only for this ephemeral reducer. Provider checkpoints and writers keep
  # their original events, including during the source-evidence refresh below.
  local rows
  if [[ "${LV_POLL_DONE:-0}" == 1 ]]; then rows="${LV_POLL_ROWS-}"; LV_POLL_DONE=0; LV_POLL_ROWS=""
  else rows="$(loomy_live_native_rows "$native_root")"; fi
  while ai_next_line rows native_line; do
    [[ -n "$native_line" ]] || continue
    if [[ "$native_line" == F\|* ]]; then loomy_native_facts "$native_line"; continue; fi
    loomy_native_accept "$native_line"
  done
  (( ! NS_ENABLED )) || return 0
  local legacy_line file="$1" kind ts id event sid pid tool role model effort task status duration cost outcome excerpt requested offroute bridge costin scope agentid activity freshness resume_at key off i found selection selected attributed
  while IFS= read -r legacy_line; do loomy_live_accept "$legacy_line";
  done < <(perl -MJSON::PP -MTime::Local=timegm -MErrno=EPERM -e "$AI_TITLE_PERL$AI_DISPLAY_CONTEXT_PERL"'
    binmode STDOUT, ":encoding(UTF-8)";

    require $ENV{AI_EVENT_SCHEMA_LIB};
    my ($file,$key,$off,$selection,$preferred)=@ARGV; open my $f,"<",$file or exit;
    my $watch_tool=$ENV{LOOMY_WATCH_TOOL}//""; $preferred=$watch_tool if $watch_tool eq "codex" || $watch_tool eq "claude";
    my @st=stat($f); my $k="$st[0]:$st[1]";
    my (@rows,%sessions,%lead_context); my ($seq,$context)=(0,"");
    while (my $l=<$f>) {
      last unless $l =~ /\n$/;
      my $d=eval { decode_json($l) }; next unless ref($d) eq "HASH";
      Loomy::EventSchema::clean_event($d);
      my $raw=$d; $d=Loomy::DisplayContext::prepare($raw);
      $d={%$d,display_role=>$d->{role},display_fallback=>Loomy::DisplayContext::fallback($raw),role=>$raw->{role}};
      my $type=$d->{type}//""; next if ref($type) || $type eq "";
      # Hook-only normalized records serve the shared projection, not a second legacy row.
      next if ($d->{bridge}//"") eq "claude-native" && ($d->{source}//"") eq "hook";
      ++$seq;
      if ($type eq "session") {
        my $id=($d->{tool}//"")."|".($d->{session} || "pid".($d->{pid}//0));
        if (($d->{event}//"") eq "start") {
          my $prior=$sessions{$id};
          my $same_live=$prior && !$prior->{ended} && ($d->{session}//"") ne "" && ($prior->{pid}//0)==($d->{pid}//0);
          $sessions{$id}={%$d,seq=>($same_live ? $prior->{seq} : $seq)}; $context=$id; $lead_context{$d->{tool}//""}=$id
        }
        elsif ($sessions{$id}) { $sessions{$id}{ended}=1 }
      }
      my $owner=$context;
      if ($type eq "usage" && ($d->{scope}//"") eq "lead") { $owner=$lead_context{$d->{tool}//$d->{family}//""}//$context }
      push @rows,[$d,tell($f),$owner,$seq];
    }
    my @starts=sort { $b->{seq}<=>$a->{seq} } values %sessions;
    my @alive=grep { !$_->{ended} && ($_->{pid}//0)>1 && (kill(0,$_->{pid}) || $! == EPERM) } @starts;
    my ($chosen)=grep { ($_->{tool}//"") eq $preferred } @alive;
    $chosen //= $alive[0] // $starts[0];
    my $chosen_seq=$chosen ? $chosen->{seq} : 0;
    my $token="$k:$chosen_seq";
    if ($k ne $key || $st[7]<$off || $token ne $selection) { print "RESET\n"; $off=0 }
    print "SELECT|$token|$chosen_seq\n";
    my $pos=$off;
    for my $row (@rows) {
      my ($d,$end,$ctx,$n)=@$row; next if $end<=$off; $pos=$end;
      # Sessionless lead usage belongs to the nearest start, never to another tool or session.
      if ($n>$chosen_seq && $d->{type} eq "usage" && ($d->{scope}//"") eq "lead" && !($d->{session}//"")) {
        my $owner=$sessions{$ctx};
        if ($chosen && (!$owner || $owner->{seq}!=$chosen_seq)) { print "IGNORE\n"; next }
      }
      for my $field (qw(task excerpt)) {
        next unless defined $d->{$field};
        $d->{$field}=ai_title($d->{$field});
      }
      my @t=($d->{ts}//"") =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)Z$/;
      my $ep=@t ? eval { timegm($t[5],$t[4],$t[3],$t[2],$t[1]-1,$t[0]) } : 0;
      $d->{tool}//=$d->{family}//(($d->{bridge}//"") eq "subagent" ? "claude" : "");
      $d->{cost_usd}=int(($d->{cost_usd}//0)*1000000+0.5);
      $d->{pid}=$d->{owner_pid}//0 if ($d->{bridge}//"") eq "codex-native";
      $d->{duration_s}//="—" if ($d->{bridge}//"") eq "codex-native" && $d->{type} eq "delegation";
      $d->{requested}=defined $d->{requested} ? ($d->{requested}?"true":"false") : "";
      my @v=($d->{type}//"",$ep//0,map { defined $d->{$_} && !ref($d->{$_}) ? $d->{$_} : "" } qw(id event session pid tool role model effort task status duration_s cost_usd outcome excerpt requested off_routing bridge cost_in scope agent_id activity context_freshness resume_at display_role display_fallback));
      for (@v) { s/[\x00-\x1f\x7f|]/ /g; if (utf8::is_utf8($_)) { s/[\x{80}-\x{9f}]/ /g } else { s/\xc2[\x80-\x9f]/ /g } }
      # Numeric columns (pid, duration, cost, resume_at): digits only, or empty.
      for my $i (5,13,24) { $v[$i]="" unless $v[$i] =~ /\A\d{1,12}\z/ }
      $v[12]="" unless $v[12] =~ /\A(?:\d{1,12}(?:\.\d{1,6})?|—)\z/;
      print join("|",@v),"\n";
    }
    print "OFFSET|$k|$pos\n";
  ' "$file" "$LV_FILE_KEY" "$LV_OFFSET" "${LV_SELECTION:-}" "${AI_LEAD:-}" 2>/dev/null)
}

loomy_live_subagent_timeout_elapsed() {
  local age="$1" limit="$LOOMY_SUBAGENT_MAX_S"
  (( ${#age} > ${#limit} )) && return 0
  (( ${#age} < ${#limit} )) && return 1
  # shellcheck disable=SC2071  # Both values are normalized decimal strings; lexical order avoids overflow.
  [[ "$age" > "$limit" ]]
}

# Interrupted durations use journal evidence; a bridge can fall back to the next start in its lead session.
loomy_live_interrupted_duration() {
  local i="$1" end="" next=-1 j seq="${LV_START_SEQ[$1]:-0}" elapsed
  if [[ "${LV_EVENT_TS[i]:-}" =~ ^[0-9]+$ ]] && (( LV_EVENT_TS[i] > 0 )); then end="${LV_EVENT_TS[i]}"
  elif [[ "${LV_BRIDGE[i]:-}" != subagent && -n "${LV_SID[i]:-}" ]]; then
    for (( j=0; j<${#LV_ID[@]}; j++ )); do
      [[ "${LV_HAS_START[j]:-0}" == 1 && "${LV_SID[j]:-}" == "${LV_SID[i]}" ]] || continue
      (( ${LV_START_SEQ[j]:-0} > seq )) || continue
      if (( next < 0 )) || (( ${LV_START_SEQ[j]} < ${LV_START_SEQ[next]} )); then next=$j; fi
    done
    (( next < 0 )) || end="${LV_TS[next]:-}"
  fi
  if [[ "$end" =~ ^[0-9]+$ ]] && (( end > 0 )) && (( ${LV_TS[i]:-0} > 0 )); then
    elapsed=$(( end - ${LV_TS[i]:-0} )); (( elapsed >= 0 )) || elapsed=0; LV_DURATION[i]="$elapsed"
  else LV_DURATION[i]="—"
  fi
}

loomy_live_states() {
  if (( NS_ENABLED )); then
    [[ "${NS_STATE_SEQ:--1}" != "$LV_SEQ" ]] || return 0
    NS_STATE_SEQ=$LV_SEQ
    loomy_native_index
    LV_DONE=${#NS_T[@]}; LV_ERRORS=0; LV_RUNNING=(); LV_FINISHED=(); LV_ACTIVE=0
    local nsrow nskey nssid nsstate nsout live_keys="|"
    for nsrow in ${NS_G[@]+"${NS_G[@]}"}; do
      loomy_native_read "$nsrow" _ _ nskey _ _ nsstate nsout _
      [[ "$nsout" != live ]] || { LV_ACTIVE=1; live_keys="$live_keys$nskey|"; }
    done
    local nsi
    for (( nsi=0; nsi<${#NS_A[@]}; nsi++ )); do
      nskey="${NS_AI_KEY[nsi]}"; nssid="${NS_AI_GROUP[nsi]}"; nsstate="${NS_AI_STATE[nsi]}"
      [[ "$live_keys" != *"|$nssid|"* || ( "$nsstate" != running && "$nsstate" != waiting ) ]] || LV_RUNNING+=("$nskey")
    done
    for (( nsi=0; nsi<${#NS_T[@]}; nsi++ )); do
      nsstate="${NS_TI_STATE[nsi]}"; nsout="${NS_TI_OUTCOME[nsi]}"
      [[ "$nsstate" != failed && "$nsout" != failed ]] || LV_ERRORS=$(( LV_ERRORS + 1 ))
    done
    return 0
  fi
  local i pid age parent_pid parent_alive
  # EPERM still proves that a process exists (notably in the Codex sandbox). Check all pids in one fork.
  LV_ALIVE_PIDS="$(perl -MErrno=EPERM -e '
    print "|"; for my $p (@ARGV) { next unless $p =~ /^\d+$/ && $p>1; print "$p|" if kill(0,$p) || $! == EPERM }
  ' "$LV_SESSION_PID" ${LV_PID[@]+"${LV_PID[@]}"})"
  LV_RUNNING=(); LV_FINISHED=()
  for (( i=0; i<${#LV_ID[@]}; i++ )); do
    (( ${LV_START_SEQ[i]:-0} >= LV_SESSION_SEQ )) || continue
    pid="${LV_PID[i]:-0}"
    if [[ "${LV_FIN[i]:-0}" == 0 ]]; then
      if [[ "${LV_BRIDGE[i]:-}" == subagent || "${LV_BRIDGE[i]:-}" == codex-native ]]; then
        parent_pid="$pid"
        if [[ -n "${LV_SID[i]:-}" && "${LV_SID[i]}" == "$LV_SESSION" && "${LV_SESSION_PID:-0}" =~ ^[0-9]+$ ]] && (( LV_SESSION_PID > 1 )); then parent_pid="$LV_SESSION_PID"; fi
        parent_alive=0
        if [[ "$parent_pid" =~ ^[0-9]+$ ]] && (( parent_pid > 1 )) && [[ "$LV_ALIVE_PIDS" == *"|$parent_pid|"* ]]; then parent_alive=1; fi
        if [[ "${LV_CLOSED[i]:-0}" == 1 ]] || [[ -n "${LV_SID[i]:-}" && "${LV_SID[i]}" == "$LV_SESSION" && "$LV_SESSION_OPEN" == 0 ]] || (( ! parent_alive )); then
          LV_STATUS[i]=interrupted; LV_OUTCOME[i]=interrupted
        elif (( parent_alive )); then
          age=$(( LV_NOW - ${LV_TS[i]:-0} )); (( age >= 0 )) || age=0
          if [[ "${LV_BRIDGE[i]:-}" == subagent ]] && (( ${LV_TS[i]:-0} > 0 )) && loomy_live_subagent_timeout_elapsed "$age"; then LV_STATUS[i]=lost; LV_OUTCOME[i]=lost
          else LV_RUNNING+=("$i"); continue; fi
        fi
      elif [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )) && [[ "$LV_ALIVE_PIDS" == *"|$pid|"* ]]; then LV_RUNNING+=("$i"); continue
      else LV_STATUS[i]=interrupted; LV_OUTCOME[i]=interrupted
      fi
      LV_FIN[i]=1; LV_END_SEQ[i]=$LV_SEQ
      if [[ "${LV_STATUS[i]}" == interrupted ]]; then loomy_live_interrupted_duration "$i"
      else LV_DURATION[i]=$(( LV_NOW - ${LV_TS[i]:-0} )); (( LV_DURATION[i] >= 0 )) || LV_DURATION[i]=0; fi
    elif [[ "${LV_STATUS[i]:-}" == interrupted && "${LV_DURATION[i]:-}" == "—" ]]; then
      loomy_live_interrupted_duration "$i"
    fi
    if (( ${LV_START_SEQ[i]:-0} >= LV_SESSION_SEQ )) && [[ -z "${LV_SID[i]}" || -z "$LV_SESSION" || "${LV_SID[i]}" == "$LV_SESSION" ]]; then LV_FINISHED+=("$i"); fi
  done
  LV_ACTIVE=0
  if (( LV_SESSION_OPEN )) && [[ "$LV_SESSION_PID" =~ ^[0-9]+$ ]] && (( LV_SESSION_PID > 1 )) && [[ "$LV_ALIVE_PIDS" == *"|$LV_SESSION_PID|"* ]]; then
    (( LV_ACTIVITY > 0 && LV_NOW - LV_ACTIVITY < 120 )) && LV_ACTIVE=1
  fi
  return 0
}

loomy_live_clip() {
  local text="$1" width="$2" plain="$1" pattern=$'\033''\[[0-9;]*[[:alpha:]]'
  while [[ "$plain" =~ $pattern ]]; do plain="${plain//"${BASH_REMATCH[0]}"/}"; done
  # Terminal cells, not codepoints: wide and combining characters are measured (ASCII and accented Latin need no interpreter).
  if [[ "$plain" =~ $CV_SIMPLE_RE ]]; then
    if (( ${#plain} > width )); then LV_CLIPPED="${plain:0:$(( width - 1 ))}…$C_RESET"; else LV_CLIPPED="$text"; fi
  else
    _cv_prep "$plain" "$width"
    if (( CV_CUT )); then LV_CLIPPED="$CV_P$C_RESET"; else LV_CLIPPED="$text"; fi
  fi
}
loomy_live_line() {
  if [[ "${NS_RECORD:-0}" == 1 && "${NS_RECORD_NATIVE:-0}" == 0 ]]; then
    local n=${#NS_DRAW_TYPE[@]}
    NS_DRAW_TYPE[n]=S; NS_DRAW_TEXT[n]="$1"
  fi
  if (( ${NS_DEFER_RECAP_CLIP:-0} )) && (( NS_AFTER_RECAP_MARKER )); then
    NS_UNCLIPPED_ROWS[${#LV_FRAME_LINES[@]}]=1
    LV_FRAME_LINES+=("$1")
    return 0
  fi
  loomy_live_clip "$1" "$LV_WIDTH"
  if (( ${NS_DEFER_RECAP_CLIP:-0} )) && [[ "$LV_CLIPPED" == $'\036loomy-recap' ]]; then NS_AFTER_RECAP_MARKER=1; fi
  if [[ "${LOOMY_WATCH_CAPTURE:-0}" == 1 ]]; then
    # Join once per native frame; repeated multibyte concatenation grows quadratically.
    [[ "${NS_CAPTURE_LINES:-0}" == 1 ]] || LV_FRAME="$LV_FRAME$LV_CLIPPED"$'\n'
    LV_FRAME_LINES+=("$LV_CLIPPED")
  else printf '%s\n' "$LV_CLIPPED"; fi
}

loomy_live_time() { ai_display_duration "$1"; LV_TIME="$AI_DURATION"; }
loomy_live_short_model() { LV_SHORT="${1#claude-}"; LV_SHORT="${LV_SHORT#gpt-}"; }

# Observed native sessions must not borrow effort from the planned routing configuration.
loomy_live_lead_context() {
  LV_CONTEXT_MODEL="$LV_SESSION_MODEL"; LV_CONTEXT_EFFORT="$LV_SESSION_EFFORT"
  LV_CONTEXT_NOTE=""; [[ "$LV_SESSION_CONTEXT_FRESHNESS" != catching_up ]] || tv LV_CONTEXT_NOTE "catching up"
  [[ -n "$LV_CONTEXT_MODEL" ]] || tv LV_CONTEXT_MODEL "model unknown"
  if [[ -z "$LV_CONTEXT_EFFORT" ]]; then
    if [[ "$LV_SESSION_TOOL" == codex ]]; then tv LV_CONTEXT_EFFORT "unknown"
    else LV_CONTEXT_EFFORT="$LV_LEAD_EFFORT"; fi
  fi
}

# Cache static columns once per event, never fork per role on timer ticks.
loomy_live_cache_row() {
  local i="$1" label n=0 j flags="" word="${LV_EFFORT[$1]:-?}" tool="${LV_TOOL[$1]:-}" bars=""
  case "${LV_DISPLAY_ROLE[i]:-${LV_ROLE[i]}}" in
    lead) label="Lead agent" ;; architect) label=Architect ;; developer) label=Developer ;;
    debugger) label=Debugger ;; reviewer) label=Reviewer ;; security) label=Security ;;
    executor) label=Executor ;; explorer) label=Explorer ;; documenter) label=Documenter ;; *) label="${LV_DISPLAY_ROLE[i]:-${LV_ROLE[i]}}" ;;
  esac
  tv label "$label"; LV_LABEL[i]="$label"
  loomy_native_title "${LV_TASK[i]}"; LV_TASK[i]="$AI_TASK_TITLE"
  case "$tool" in claude|Claude) tool=Claude ;; codex|Codex) tool=Codex ;; *)
    case "${LV_MODEL[i]}" in claude-*) tool=Claude ;; gpt-*) tool=Codex ;; *) tool='?' ;; esac ;;
  esac
  LV_TOOL[i]="$tool"
  case "$word" in low) n=1 ;; medium|med) word=med; n=2 ;; high) n=3 ;; xhigh|max|ultra) n=4 ;; esac
  for (( j=0; j<4; j++ )); do if (( j<n )); then bars="${bars}▮"; else bars="${bars}▯"; fi; done
  LV_BAR[i]="$bars"; LV_WORD[i]="$word"
  loomy_live_short_model "${LV_MODEL[i]}"; LV_MODELSHORT[i]="$LV_SHORT"
  if [[ "${LV_REQUESTED[i]:-}" == true ]]; then flags="⚑"; fi
  if [[ -n "${LV_OFF[i]:-}" ]]; then flags="${flags:+$flags }⇢ ${LV_OFF[i]}"; fi
  LV_FLAGS[i]="$flags"
}
loomy_live_row() {
  local i="$1" finished="$2" reserved mark elapsed text outcome="" suffix="" color="$C_CYAN" model="" bars="" label flags="${LV_FLAGS[$1]}" task="" room
  _ui_pad "${LV_LABEL[i]}" "$LV_ROLE_WIDTH"; label="$UI_PADDED"
  if (( finished )); then
    elapsed="${LV_DURATION[i]:-0}"; mark=✓; outcome="${LV_OUTCOME[i]:-done}"; color="$C_GREEN"
    [[ "${LV_STATUS[i]}" != paused ]] || outcome=paused
    [[ "${LV_STATUS[i]}" != handed_over ]] || outcome=handed_over
    [[ "$outcome" == paused || "$outcome" == handed_over || "${LV_STATUS[i]}" == ok || "$outcome" == unknown || "$outcome" == lost || "$outcome" == interrupted ]] || outcome=failed
    case "$outcome" in
      paused) mark=Ⅱ; color="$C_YELLOW"; suffix=" · $(t 'paused')"; [[ ! "${LV_RESUME[i]:-}" =~ ^[0-9]+$ ]] || suffix=" · $(t 'paused until %s' "$(_ai_reset_label "${LV_RESUME[i]}")")" ;;
      handed_over) mark=⇄; color="$C_YELLOW"; suffix=" · $(t 'handed over')" ;;
      blocked) mark=■; color="$C_YELLOW" ;; partial) mark=△; color="$C_YELLOW" ;; failed) mark=✗; color="$C_RED" ;; interrupted) mark=⊘; suffix=" · $(t 'interrupted')"; color="$C_DIM$C_RED" ;; unknown) mark='?'; color="$C_DIM" ;; lost) mark="! $(t 'lost')"; color="$C_YELLOW" ;; esac
    if [[ "${LV_BRIDGE[i]:-}" == codex-native ]]; then
      ai_native_end_label "${LV_STATUS[i]}"; suffix=" · $(t "$AI_NATIVE_END")"
      [[ "$AI_NATIVE_END" != "done" ]] || mark=✓
      [[ "$outcome" != partial && "$outcome" != blocked ]] || suffix="$suffix · $(t "$outcome")"
    fi
  else elapsed=$(( LV_NOW - ${LV_TS[i]:-0} )); (( elapsed >= 0 )) || elapsed=0; mark="${UI_SPIN[$(( ${LOOMY_TICK:-0} % 4 ))]}"; fi
  if (( ! finished )) && [[ "${LV_BRIDGE[i]:-}" == codex-native ]]; then
    suffix=" · $(t 'running')"
    [[ "${LV_OBSERVED[i]:-}" != waiting ]] || suffix="$suffix · $(t 'waiting')"
    if [[ "${LV_EVENT_TS[i]:-}" =~ ^[0-9]+$ ]] && (( LV_EVENT_TS[i] > 0 )); then
      ai_display_duration "$(( LV_NOW > LV_EVENT_TS[i] ? LV_NOW - LV_EVENT_TS[i] : 0 ))"
      suffix="$suffix · $(t 'last %s' "$AI_DURATION")"
    fi
  fi
  if [[ "$elapsed" == "—" ]]; then LV_TIME="—"; else loomy_live_time "$elapsed"; fi
  model=" ${LV_MODELSHORT[i]}"; bars=" ${LV_BAR[i]}"
  # Task shrinks first, then model, then effort bar; evidence and elapsed are reserved.
  [[ -n "$suffix" ]] || { if (( finished )); then suffix=" · $(t "$outcome")"; else suffix=" · $(t 'running')"; fi; }
  [[ "$outcome" != lost ]] || suffix=""
  reserved=" ${LV_WORD[i]} $(printf '%5s' "$LV_TIME")$suffix"
  printf -v text '  %s %s %-6s' "$mark" "$label" "${LV_TOOL[i]}"
  room=$(( LV_WIDTH - ${#text} - ${#model} - ${#bars} - ${#reserved} ))
  if (( room < 0 )); then
    room=$(( ${#model} + room )); (( room >= 0 )) || room=0
    ai_task_title "$model" "$room"; model="$AI_TASK_TITLE"
  fi
  room=$(( LV_WIDTH - ${#text} - ${#model} - ${#bars} - ${#reserved} ))
  if (( room < 0 )); then bars=""; fi
  room=$(( LV_WIDTH - ${#text} - ${#model} - ${#bars} - ${#reserved} ))
  if (( room < 0 )); then
    # Extremely narrow rows keep identity on a separate line.
    loomy_live_line "$color$text$model$bars$C_RESET"
    text=""; model=""; bars=""; room=$(( LV_WIDTH - ${#reserved} ))
    LV_ROW_LINES=2
  else LV_ROW_LINES=1; fi
  task=""
  if (( room > 2 )); then ai_task_title "${LV_TASK[i]}" "$(( room - 2 ))"; task="${AI_TASK_TITLE:+  $AI_TASK_TITLE}"; fi
  if (( ${#reserved} > LV_WIDTH )); then
    NS_PAINT_FORCE="$color" loomy_native_line '' '' '' "${LV_WORD[i]}$suffix" "$LV_TIME"
    LV_ROW_LINES=$(( LV_ROW_LINES + 1 ))
  else loomy_live_line "$color$text$model$bars ${LV_WORD[i]} $(printf '%5s' "$LV_TIME")$task$suffix$C_RESET"; fi
  if [[ -n "$flags" ]]; then loomy_live_line "   $flags"; LV_ROW_LINES=$(( LV_ROW_LINES + 1 )); fi
}

# Resolve the lead/header only when watched state changes, not once per timer tick.
loomy_live_metadata() {
  local line phase="done" master="" acting="" name="" state="${STATE:-$ROOT/.loomy/state}"
  ai_detect_env "$ROOT"; ai_resolve lead "$AI_ENV" "$AI_PROFILE"
  LV_LEAD_TOOL="$R_FAMILY"; LV_LEAD_MODEL="$R_MODEL"; LV_LEAD_EFFORT="$R_EFFORT"; LV_RELAY=""; LV_MANUAL_RELAY=""
  if [[ -f "$ROOT/.loomy/failover" ]]; then
    while IFS= read -r line; do case "$line" in master=*) master="${line#*=}" ;; acting=*) acting="${line#*=}" ;; esac; done <"$ROOT/.loomy/failover"
    [[ -z "$acting" || "$acting" == "$master" ]] || {
      ai_resolve lead "$acting" "$AI_PROFILE"
      LV_LEAD_TOOL="$R_FAMILY"; LV_LEAD_MODEL="$R_MODEL"; LV_LEAD_EFFORT="$R_EFFORT"; LV_RELAY="⇄ "
    }
  fi
  if [[ "$(lf_get "$ROOT" manual)" == 1 ]] && lf_active "$ROOT"; then LV_MANUAL_RELAY="⇄ $(lf_status_text "$ROOT")"; fi
  [[ ! -f "$state" ]] || while IFS= read -r line; do case "$line" in phase=*) phase="${line#*=}" ;; esac; done <"$state"
  LV_PHASE="$phase"; LV_PHASE_LABEL="$(loomy_phase_label "$phase")"
  name="$(_ai_brief_get "$ROOT/.loomy/brief.md" name)"; LV_NAME="${name:-${ROOT##*/}}"
  LV_QUOTA="$(ai_quota_line "$LV_LEAD_TOOL")"
  local fam tier key chain selected other availability=""
  for fam in claude codex; do
    if ai_provider_saturated "$fam"; then
      other="$(ai_switch_family "$fam" strict)"
      if [[ -n "$other" ]]; then availability="${availability:+$availability · }$fam: $(t 'handed over') → $other"
      else availability="${availability:+$availability · }$fam: $(t 'paused until %s' "$(_ai_reset_label "$(ai_provider_reset "$fam")")")"; fi
    fi
    for tier in top mid fast; do
      _ai_ascii_upper "${fam}_${tier}"; key="$_AI_ASCII_UPPER"
      eval "chain=\"\$AI_CHAIN_${key}\"; selected=\"\$AI_MODEL_${key}\""
      [[ "$selected" == "${chain%% *}" ]] || availability="${availability:+$availability · }$fam.$tier: $(t 'DOWNGRADED') ${chain%% *} → $selected"
    done
  done
  LV_QUOTA="${availability}${availability:+${LV_QUOTA:+ · }}${LV_QUOTA}"
  LV_GROUP="${LOOMY_WATCH_GROUP:-$(loomy_config_get watch_group request)}"; [[ "$LV_GROUP" == model ]] || LV_GROUP=request
  LV_META_READY=1
}
loomy_live_header() {
  local state phase tool word="${LV_SESSION_EFFORT:-$LV_LEAD_EFFORT}"
  if (( LV_ACTIVE )); then tv state active; else tv state idle; fi
  phase="$LV_PHASE_LABEL"; [[ "$LV_PHASE" != "done" ]] || { tv phase "Lead agent"; phase="$phase $state"; }
  local only_label=""; [[ -z "${AI_SESSION_ONLY:-}" ]] || tv only_label "lead %s · only" "$AI_SESSION_ONLY"
  LV_HEADER="$LV_NAME · $phase${only_label:+ · $only_label}${LV_QUOTA:+ · $LV_QUOTA} · ${LV_CLOCK:-} ↻"
  tv tool Orchestrator
  local leadtool="$LV_LEAD_TOOL" model="$LV_LEAD_MODEL"
  if (( LV_SESSION_SEQ > 0 )); then
    loomy_live_lead_context
    leadtool="$LV_SESSION_TOOL"; model="$LV_CONTEXT_MODEL"; word="$LV_CONTEXT_EFFORT"
  fi
  word="${word/medium/med}"
  case "$leadtool" in claude) leadtool=Claude ;; codex) leadtool=Codex ;; esac
  loomy_live_short_model "$model"
  tv LV_LEAD_LINE "%s running" "${#LV_RUNNING[@]}"
  LV_LEAD_LINE="$tool · $LV_RELAY$leadtool $LV_SHORT $word${LV_CONTEXT_NOTE:+ · $LV_CONTEXT_NOTE} · $state · $LV_LEAD_LINE"
}

loomy_live_group_title() {
  local i="$1" count="$2" recap="$3" req title age running
  if [[ "$LV_GROUP" == model ]]; then
    title="${LV_MODEL[i]:-?}"; if (( ! recap )); then tv running "%s running" "$count"; title="$title · $running"; fi
  else
    req="${LV_REQ[i]}"
    if (( req >= 0 )); then
      title="${LV_REQ_TEXT[req]}"; [[ -n "$title" ]] || tv title "request %s" "$(( req + 1 ))"
      loomy_live_time "$(( LV_NOW - ${LV_REQ_TS[req]} ))"; age="$LV_TIME"
    else tv title "Earlier work"; age=""; fi
    ai_task_title "$title" "$(( LV_WIDTH - 3 - ${#age} - 3 ))"; title="$AI_TASK_TITLE${age:+ · $age}"
  fi
  loomy_live_line "┌─ $title"
}

# Keep active rows above the recap; remove group decoration before selecting the newest rows.
loomy_live_render() {
  if (( NS_ENABLED )); then loomy_native_render; return 0; fi
  local i j k key count total=0 cost=$LV_USAGE footer emitted=0 used=0 group_seen="|" indices=() d native_unknown="" recap_count=""
  local flat=0 capacity active_order=() selected='|' group_count=0
  _ui_term_size; LV_WIDTH=$(( UI_COLS - 1 )); LV_HEIGHT=${LOOMY_WATCH_BODY_HEIGHT:-$UI_ROWS}
  (( LV_META_READY )) || loomy_live_metadata
  LV_ROLE_WIDTH=0
  for i in ${LV_RUNNING[@]+"${LV_RUNNING[@]}"} ${LV_FINISHED[@]+"${LV_FINISHED[@]}"}; do
    (( ${#LV_LABEL[i]} <= LV_ROLE_WIDTH )) || LV_ROLE_WIDTH=${#LV_LABEL[i]}
  done
  (( LV_ROLE_WIDTH >= 12 )) || LV_ROLE_WIDTH=12
  loomy_live_header
  [[ -n "${LOOMY_NO_HEADER:-}" ]] || { loomy_live_line "$LV_HEADER"; }
  loomy_live_line "$LV_LEAD_LINE"
  if [[ -n "${LV_MANUAL_RELAY:-}" ]]; then loomy_live_line "$LV_MANUAL_RELAY"; used=$(( used + 1 )); fi
  loomy_live_line "$(t "IN PROGRESS")"
  # Optional flags can wrap; flatten before group decoration or wrapping hides an active row.
  for i in ${LV_RUNNING[@]+"${LV_RUNNING[@]}"}; do
    if [[ "$LV_GROUP" == model ]]; then key="${LV_MODEL[i]}"; else key="${LV_REQ[i]}"; fi
    case "$group_seen" in *"|$key|"*) ;; *) group_seen="$group_seen$key|"; group_count=$(( group_count + 1 )) ;; esac
    j=${#active_order[@]}
    while (( j > 0 )) && (( ${LV_START_SEQ[active_order[j-1]]:-0} <= ${LV_START_SEQ[i]:-0} )); do active_order[j]="${active_order[j-1]}"; j=$(( j - 1 )); done
    active_order[j]=$i
  done
  if (( 3 + used + group_count * 2 + ${#LV_RUNNING[@]} * 3 > LV_HEIGHT )); then flat=1; fi
  capacity=$(( LV_HEIGHT - 4 - used )); (( capacity >= 0 )) || capacity=0
  if (( flat )); then
    for (( k=0; k<${#active_order[@]} && k<capacity; k++ )); do
      i=${active_order[k]}; selected="$selected$i|"
      d=$(( LV_NOW - ${LV_TS[i]:-LV_NOW} )); (( d >= 0 )) || d=0; loomy_live_time "$d"
      NS_STATE_KIND=running loomy_native_line '  ' "${LV_LABEL[i]} · ${LV_TASK[i]}" " ${LV_MODELSHORT[i]}" "$(t "${LV_OBSERVED[i]:-running}")" "$LV_TIME"
    done
  fi
  group_seen='|'
  for i in ${LV_RUNNING[@]+"${LV_RUNNING[@]}"}; do
    (( ! flat )) || break
    if [[ "$LV_GROUP" == model ]]; then key="${LV_MODEL[i]}"; else key="${LV_REQ[i]}"; fi
    case "$group_seen" in *"|$key|"*) continue ;; esac
    group_seen="$group_seen$key|"; count=0; indices=()
    for j in ${LV_RUNNING[@]+"${LV_RUNNING[@]}"}; do
      if [[ "$LV_GROUP" == model ]]; then k="${LV_MODEL[j]}"; else k="${LV_REQ[j]}"; fi
      [[ "$key" != "$k" ]] || { indices+=("$j"); count=$(( count + 1 )); }
    done
    loomy_live_group_title "$i" "$count" 0; used=$(( used + 2 + count ))
    for j in "${indices[@]}"; do loomy_live_row "$j" 0; used=$(( used + LV_ROW_LINES - 1 )); done
    loomy_live_line "└─"
  done
  (( ${#LV_RUNNING[@]} )) || { loomy_live_line "  $(t "No roles running")"; used=$(( used + 1 )); }
  [[ "${LOOMY_WATCH_PIN:-0}" != 1 ]] || printf '\036loomy-recap\n'
  if (( flat )); then
    for i in ${active_order[@]+"${active_order[@]}"}; do
      [[ "$selected" == *"|$i|"* ]] || loomy_live_row "$i" 0
    done
  fi
  for i in ${LV_FINISHED[@]+"${LV_FINISHED[@]}"}; do d="${LV_DURATION[i]%.*}"; [[ "$d" =~ ^[0-9]+$ ]] && total=$(( total + d )); cost=$(( cost + ${LV_COST[i]:-0} )); done
  printf -v cost '%d.%04d' $(( cost / 1000000 )) $(( cost % 1000000 / 100 ))
  loomy_live_time "$total"
  for i in ${LV_RUNNING[@]+"${LV_RUNNING[@]}"} ${LV_FINISHED[@]+"${LV_FINISHED[@]}"}; do
    [[ "${LV_BRIDGE[i]:-}" != codex-native ]] || native_unknown=" · $(t 'native usage unknown')"
    if [[ "${LV_BRIDGE[i]:-}" == codex-native && "${LV_FIN[i]:-0}" == 1 && "${LV_OUTCOME[i]:-}" == unknown ]]; then
      tv recap_count "%s in recap" "${#LV_FINISHED[@]}"
    fi
  done
  [[ -n "$recap_count" ]] || tv recap_count "%s finished" "${#LV_FINISHED[@]}"
  loomy_live_line "$(t "SESSION") · $recap_count · $LV_TIME · ~\$$cost$native_unknown"
  # Newest completions first; group order follows the most recent completion.
  indices=()
  for i in ${LV_FINISHED[@]+"${LV_FINISHED[@]}"}; do
    j=${#indices[@]}
    while (( j > 0 )) && (( ${LV_END_SEQ[indices[j-1]]} < ${LV_END_SEQ[i]} )); do indices[j]="${indices[j-1]}"; j=$(( j - 1 )); done
    indices[j]="$i"
  done
  group_seen="|"; used=$(( used + 6 ))
  for i in ${indices[@]+"${indices[@]}"}; do
    [[ "${LOOMY_WATCH_PIN:-0}" == 1 ]] || (( used + 3 < LV_HEIGHT )) || break
    if [[ "$LV_GROUP" == model ]]; then key="${LV_MODEL[i]}"; else key="${LV_REQ[i]}"; fi
    case "$group_seen" in *"|$key|"*) continue ;; esac
    group_seen="$group_seen$key|"; loomy_live_group_title "$i" 0 1; used=$(( used + 2 ))
    for j in "${indices[@]}"; do
      [[ "${LOOMY_WATCH_PIN:-0}" == 1 ]] || (( used + 1 < LV_HEIGHT )) || break
      if [[ "$LV_GROUP" == model ]]; then k="${LV_MODEL[j]}"; else k="${LV_REQ[j]}"; fi
      [[ "$key" == "$k" ]] || continue
      loomy_live_row "$j" 1; used=$(( used + LV_ROW_LINES )); emitted=$(( emitted + 1 ))
    done
    loomy_live_line "└─"
  done
  (( emitted == ${#LV_FINISHED[@]} )) || loomy_live_line "  $(t "%s more finished roles" "$(( ${#LV_FINISHED[@]} - emitted ))")"
  [[ -n "${LOOMY_NO_HEADER:-}" ]] || { footer="$(loomy_live_keys)"; loomy_live_line "$footer"; }
  loomy_live_line "⚑ $(t "requested") · ⇢ $(t "off routing")"
}
loomy_live_keys() {
  if (( ${UI_COLS:-100} < 60 )); then
    if [[ "${LV_GROUP:-request}" == model ]]; then t "[o] lead [v] request [l] log [q] quit"
    else t "[o] lead [v] model [l] log [q] quit"; fi
    return 0
  fi
  if [[ "${LV_GROUP:-request}" == model ]]; then t "[o] orchestrator [v] group by request [l] log [q] quit"
  else t "[o] orchestrator [v] group by model [l] log [q] quit"; fi
}

# Both tree layouts and watch use the read-side display formatter with the existing reveal cursor.
loomy_tree_log_enable() {
  _ai_session_events() { ai_journal_display_events "$1"; }
}

# One role selection for both classic layouts: latest running, else latest completed this session.
loomy_tree_role() {
  local i best=-1
  RS_K=idle; RS_I=-1
  if [[ "$1" == native:* || "$1" == observed:* ]]; then
    RS_I="${1#*:}"; RS_K=run
    [[ "${LV_FIN[RS_I]}" == 0 ]] || RS_K=last
    R_TIER=MID
  else
  for i in ${LV_FINISHED[@]+"${LV_FINISHED[@]}"}; do
    [[ "${LV_BRIDGE[i]:-}" != codex-native ]] || continue
    [[ "${LV_ROLE[i]}" == "$1" ]] || continue
    if (( best < 0 )) || (( ${LV_END_SEQ[i]} > ${LV_END_SEQ[best]} )); then best=$i; fi
  done
  if (( best >= 0 )); then RS_K=last; RS_I=$best; fi
  best=-1
  for i in ${LV_RUNNING[@]+"${LV_RUNNING[@]}"}; do
    [[ "${LV_BRIDGE[i]:-}" != codex-native ]] || continue
    [[ "${LV_ROLE[i]}" == "$1" ]] || continue
    if (( best < 0 )) || (( ${LV_START_SEQ[i]} > ${LV_START_SEQ[best]} )); then best=$i; fi
  done
  if (( best >= 0 )); then RS_K=run; RS_I=$best; fi
  fi
  if (( RS_I >= 0 )); then
    R_MODEL="${LV_MODEL[RS_I]:-?}"; R_EFFORT="${LV_EFFORT[RS_I]:-?}"; R_FAMILY="${LV_TOOL[RS_I]}"
    RS_EL=$(( LV_NOW - ${LV_TS[RS_I]} )); RS_ST="${LV_STATUS[RS_I]}"; RS_OC="${LV_OUTCOME[RS_I]}"; RS_DUR="${LV_DURATION[RS_I]}"
  fi
}

# Persistent agent state is separate from turn outcomes; no success/review is inferred.
loomy_tree_native_state() {
  local turns_word i="$1" j count=0 age end="${LV_TURN_END[$1]:-${LV_EVENT_TS[$1]:-0}}"
  for (( j=0; j<${#LV_ID[@]}; j++ )); do
    [[ "${LV_BRIDGE[j]:-}" == codex-native && "${LV_AGENT_ID[j]:-}" == "${LV_AGENT_ID[i]:-}" ]] || continue
    count=$(( count + 1 ))
  done
  NS_COLOR="$C_GREEN"; NS_DETAIL=""; NS_WAIT=""
  if [[ "${LV_FIN[i]:-0}" == 1 ]] && { [[ "${LV_CLOSED[i]:-0}" == 1 || "$LV_SESSION_OPEN" == 0 || "$LV_ALIVE_PIDS" != *"|${LV_PID[i]:-0}|"* ]]; }; then
    if (( count == 1 )); then tv turns_word '1 turn'; else tv turns_word '%s turns' "$count"; fi
    loomy_native_outcome "done" "${LV_OUTCOME[i]:-}"; NS_TEXT="$NS_OUT · $turns_word"
  elif [[ "${LV_OUTCOME[i]:-}" == interrupted || "${LV_STATUS[i]:-}" == interrupted ]]; then
    NS_TEXT="⊘ $(t 'interrupted')"; NS_COLOR="$C_DIM$C_RED"
  elif [[ "${LV_STATUS[i]:-}" == error || "${LV_OUTCOME[i]:-}" == failed ]]; then
    NS_TEXT="✗ $(t 'failed')"; NS_COLOR="$C_RED"
  elif [[ "${LV_FIN[i]:-0}" == 0 ]]; then
    age=$(( LV_NOW - ${LV_TS[i]:-0} )); (( age >= 0 )) || age=0
    loomy_live_time "$age"; NS_TEXT="${UI_SPIN[$(( ${LOOMY_TICK:-0} % 4 ))]} $(t 'running') $LV_TIME"; NS_COLOR="$C_YELLOW"
  else
    age=$(( LV_NOW - ${end:-0} )); (( age >= 0 )) || age=0
    loomy_live_time "$age"; NS_WAIT="$(t 'waiting since %s' "$LV_TIME")"; NS_TEXT="✓ $(t 'idle') · $NS_WAIT"
  fi
  if [[ "${LV_FIN[i]:-0}" == 1 ]]; then
    if [[ "${LV_DURATION[i]:-}" == '—' ]]; then LV_TIME='—'; else loomy_live_time "${LV_DURATION[i]:-0}"; fi
    NS_DETAIL="$(t 'last turn %s' "$LV_TIME")"
    case "${LV_STATUS[i]:-}" in interrupted) NS_DETAIL="$NS_DETAIL · $(t 'interrupted')" ;; error) NS_DETAIL="$NS_DETAIL · $(t 'failed')" ;; esac
  fi
}

loomy_tree_native_title() {
  local i="${1#native:}" aid
  LV_NATIVE_TITLE="${LV_TASK[i]#Codex agent }"
  if [[ -z "$LV_NATIVE_TITLE" || "${LV_DISPLAY_FALLBACK[i]:-0}" == 1 ]]; then
    if [[ "${LV_SHORT_SEQ:--1}" != "$LV_SEQ" ]]; then
      loomy_compact_ids ${LV_AGENT_ID[@]+"${LV_AGENT_ID[@]}"}; LV_AGENT_SHORT=(${LC_SHORT[@]+"${LC_SHORT[@]}"}); LV_SHORT_SEQ=$LV_SEQ
    fi
    aid="${LV_AGENT_SHORT[i]:-}"
    LV_NATIVE_TITLE="${LV_DISPLAY_ROLE[i]:-${LV_ROLE[i]}} $aid${LV_NATIVE_TITLE:+ · $LV_NATIVE_TITLE}"
  fi
}

# Count actual turn delegations once, including active work; model tier beats role tier.
loomy_tree_routing() {
  if (( NS_ENABLED )); then
    local LV_ID=() LV_START_SEQ=() LV_MODEL=() LV_ROLE=() LV_SESSION_SEQ=0 LV_SESSION_TOOL=codex
    local nsrow nsmodel nsrole nsstate nsend
    for nsrow in ${NS_T[@]+"${NS_T[@]}"}; do
      ai_split_pipe "$nsrow" _ _ _ _ _ _ _ _ _ _ nsmodel nsrole
      LV_ID+=("turn"); LV_START_SEQ+=(0); LV_MODEL+=("$nsmodel"); LV_ROLE+=("$nsrole")
    done
    for nsrow in ${NS_A[@]+"${NS_A[@]}"}; do
      ai_split_pipe "$nsrow" _ _ _ _ _ nsstate nsrole _ nsmodel _ _ nsend _
      [[ -z "$nsend" ]] || continue
      LV_ID+=("turn"); LV_START_SEQ+=(0); LV_MODEL+=("$nsmodel"); LV_ROLE+=("$nsrole")
    done
  fi
  local i model family tier v models role
  T_TOP=0; T_MID=0; T_FAST=0; n_tot=0
  ROUTE_CLAUDE=0; ROUTE_CODEX=0
  case "$LV_SESSION_TOOL" in claude) ROUTE_CLAUDE=1 ;; codex) ROUTE_CODEX=1 ;; esac
  for (( i=0; i<${#LV_ID[@]}; i++ )); do
    (( ${LV_START_SEQ[i]:-0} >= LV_SESSION_SEQ )) || continue
    n_tot=$(( n_tot + 1 )); model="${LV_MODEL[i]}"
    case "$model" in claude-*) family=CLAUDE; ROUTE_CLAUDE=1 ;; gpt-*) family=CODEX; ROUTE_CODEX=1 ;; *) continue ;; esac
    tier=""
    # Shared top/mid models use the role only to resolve that genuine ambiguity.
    for tier in FAST MID TOP; do
      v="AI_CHAIN_${family}_${tier}"; models="${!v}"
      v="AI_MODEL_${family}_${tier}"; models="$models ${!v}"
      case " $models " in *" $model "*) break ;; *) tier="" ;; esac
    done
    if [[ "$tier" == MID ]]; then
      v="AI_MODEL_${family}_TOP"
      if [[ "$model" == "${!v}" ]]; then
        role="${LV_ROLE[i]}"; case "$role" in architect|debugger|security|lead) tier=TOP ;; esac
      fi
    fi
    case "$tier" in TOP) T_TOP=$(( T_TOP + 1 )) ;; MID) T_MID=$(( T_MID + 1 )) ;; FAST) T_FAST=$(( T_FAST + 1 )) ;; esac
  done
}

# Render the classic layouts from the persistent reducer as well as the direct command.
loomy_tree_classic_render() {
dur() { if [[ "$1" == "—" ]]; then printf '—'; else ai_display_duration "$1"; printf '%s' "$AI_DURATION"; fi; }
hm() { local e; e="$(ai_ts_epoch "$1")"; [[ -n "$e" ]] && { date -r "$e" +%H:%M:%S 2>/dev/null || date -d "@$e" +%H:%M:%S; }; }
color_of() { case "$1" in TOP) printf '%s' "$C_MAGENTA" ;; FAST) printf '%s' "$C_GREEN" ;; *) printf '%s' "$C_CYAN" ;; esac; }

# ---------------------------------------------------------------- lead and advisor, from the same live session
L_MODEL="$LV_LEAD_MODEL"; L_EFFORT="$LV_LEAD_EFFORT"; L_FAM="$LV_LEAD_TOOL"
if (( LV_SESSION_SEQ > 0 )); then loomy_live_lead_context; L_MODEL="$LV_CONTEXT_MODEL"; L_EFFORT="$LV_CONTEXT_EFFORT"; L_FAM="$LV_SESSION_TOOL"; fi
ADV=""; [[ "$L_FAM" == claude ]] && ADV="$(ai_advisor_for "$L_MODEL" "$AI_PROFILE")"
sess=closed; (( LV_SESSION_OPEN )) && [[ "$LV_ALIVE_PIDS" == *"|$LV_SESSION_PID|"* ]] && sess=open
s_txt="${C_DIM}○ $(t "session closed")${C_RESET}"
(( LV_SESSION_SEQ > 0 )) || s_txt="${C_DIM}○ $(t "no session")${C_RESET}"
if [[ "$sess" == open ]]; then
  if (( LV_ACTIVE || ${#LV_RUNNING[@]} > 0 )); then lead_state="$(t "working")"; else lead_state="$(t "idle")"; fi
  s_txt="${C_GREEN}● $(t "session open") · $lead_state${C_RESET}"
fi
phase="$LV_PHASE"
for mf in audit task; do
  p="$(sed -n 's/^phase=//p' "$ROOT/.loomy/$mf.state" 2>/dev/null | head -1)"
  if [[ -n "$p" && "$p" != "done" ]]; then loomy_phases_mode "$mf"; phase="$p"; MISSION="$mf"; break; fi
done
# Bootstrap completion does not describe current delegations.
if (( ${#LV_RUNNING[@]} > 0 )) && [[ "$phase" == "done" ]]; then phase=""; fi
a_n=0; a_last=""; a_tok=0

# Native identities are distinct tree nodes even when Codex gave them the same role.
TREE_NATIVE=(); TREE_OBSERVED=(); LV_CLASSIC_ROLE=()
for (( i=0; i<${#LV_ID[@]}; i++ )); do
  LV_CLASSIC_ROLE[i]="${LV_ROLE[i]}"
  if [[ "${LV_BRIDGE[i]:-}" != codex-native && "${LV_DISPLAY_ROLE[i]:-${LV_ROLE[i]}}" != "${LV_ROLE[i]}" ]]; then
    case " $AI_ROLES " in *" ${LV_ROLE[i]} "*) ;; *)
      LV_CLASSIC_ROLE[i]="observed:$i"; TREE_OBSERVED+=("observed:$i") ;;
    esac
  fi
  [[ "${LV_BRIDGE[i]:-}" == codex-native ]] || continue
  LV_CLASSIC_ROLE[i]="native:$i"
  replaced=0
  for (( j=0; j<${#TREE_NATIVE[@]}; j++ )); do
    ni="${TREE_NATIVE[j]#native:}"
    if [[ "${LV_AGENT_ID[ni]:-}" == "${LV_AGENT_ID[i]:-}" && -n "${LV_AGENT_ID[i]:-}" ]]; then TREE_NATIVE[j]="native:$i"; replaced=1; break; fi
  done
  (( replaced )) || TREE_NATIVE+=("native:$i")
done
TREE_ROLES="$AI_ROLES ${TREE_NATIVE[*]+${TREE_NATIVE[*]}} ${TREE_OBSERVED[*]+${TREE_OBSERVED[*]}}"

# ---------------------------------------------------------------- diagram (wide terminals)
_ui_term_size
W=$(( UI_COLS - 7 ))
# Rendering: diagram (boxes and links) or list. tree_view auto (default): the diagram when the window can hold it,
# otherwise the list. LOOMY_TREE (set by key v of loomy watch) overrides for one session.
TREE_MODE="${LOOMY_TREE:-$(sed -n 's/^tree_view=//p' "$(loomy_xdg_path config "loomy/config")" 2>/dev/null | tail -1)}"
TREE_NEED_COLS=124; TREE_NEED_ROWS=57
[[ -z "${LOOMY_NO_HEADER:-}" ]] || TREE_NEED_ROWS="$UI_ROWS"
DIAGRAM=0
case "${TREE_MODE:-auto}" in
  diagram) (( UI_COLS >= TREE_NEED_COLS )) && DIAGRAM=1 ;;
  list) DIAGRAM=0 ;;
  *) if (( UI_COLS >= TREE_NEED_COLS )) && { [[ -n "${LOOMY_NO_HEADER:-}" ]] || (( UI_ROWS >= TREE_NEED_ROWS )); }; then DIAGRAM=1; fi ;;
esac
TREE_SMALL=0; [[ "${TREE_MODE:-auto}" != "list" ]] && (( ! DIAGRAM )) && TREE_SMALL=1
if (( DIAGRAM )); then
  # Interface texts translated once per frame (no subshell per label).
  tv TR_0 "LOOMY AGENT TREE"
  tv TR_1 "LEADS"
  tv TR_2 "ON CALL"
  tv TR_3 "lead"
  tv TR_4 "routing"
  tv TR_5 "roles"
  tv TR_6 "model + effort"
  tv TR_7 "advisor"
  tv TR_8 "main session"
  tv TR_9 "plans + decides"
  tv TR_10 "session open"
  tv TR_11 "session closed"
  tv TR_12 "delegations"
  tv TR_13 "top"
  tv TR_14 "standard"
  tv TR_15 "fast"
  tv TR_16 "delegate to roles"
  tv TR_17 "model + effort"
  tv TR_18 "back to the lead agent"
  tv TR_20 "on call"
  tv TR_21 "before a plan"
  tv TR_22 "reads the whole"
  tv TR_23 "session, every"
  tv TR_24 "tool call and"
  tv TR_25 "every result"
  tv TR_26 "calls"
  tv TR_27 "tokens read"
  tv TR_28 "last"
  tv TR_29 "silent on every"
  tv TR_30 "routine turn"
  tv TR_31 "error repeats"
  tv TR_32 "never writes"
  tv TR_33 "code itself; the"
  tv TR_34 "lead agent applies"
  tv TR_35 "the advice."
  tv TR_36 "before done"
  tv TR_37 "session log"
  tv TR_38 "log empty for now"
  tv TR_39 "live: loomy watch, then t"
  tv TR_40 "no session"
  # Redrawn every second: helpers that write into variables instead of starting subprocesses.
  _tz="$(date +%z)"; TZOFF=$(( (10#${_tz:1:2} * 3600 + 10#${_tz:3:2} * 60) * ${_tz:0:1}1 ))
  ts2ep() {   # ISO UTC timestamp → EP (epoch), by calendar arithmetic
    # Journal text: anything but the ISO form (a model or a ts shifted into this column) is epoch 0, never arithmetic.
    [[ "${1-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2} ]] || { EP=0; return 0; }
    local y=$(( 10#${1:0:4} )) m=$(( 10#${1:5:2} )) d=$(( 10#${1:8:2} )) H=$(( 10#${1:11:2} )) M=$(( 10#${1:14:2} )) S=$(( 10#${1:17:2} ))
    (( m <= 2 )) && { y=$(( y - 1 )); m=$(( m + 12 )); }
    EP=$(( (365 * y + y / 4 - y / 100 + y / 400 + (153 * (m - 3) + 2) / 5 + d - 719469) * 86400 + H * 3600 + M * 60 + S ))
  }
  hms() { local x; ts2ep "$1"; x=$(( (EP + TZOFF) % 86400 )); printf -v HMS '%02d:%02d:%02d' $(( x / 3600 )) $(( x % 3600 / 60 )) $(( x % 60 )); }
  toklbl() { local n="${1%.*}"; [[ "$n" =~ ^[0-9]{1,12}$ ]] || n=0; if (( n >= 1000000 )); then printf -v TOK '%d.%dM' $(( n / 1000000 )) $(( n % 1000000 / 100000 )); elif (( n >= 1000 )); then printf -v TOK '%d.%dk' $(( n / 1000 )) $(( n % 1000 / 100 )); else TOK="$n"; fi; }
  # Tier counts use the reducer; advisor consultations are separate journal events.
  loomy_tree_routing
  if [[ -s "$J" ]]; then
    if [[ "${LOOMY_WATCH_REDUCED:-0}" == 1 ]]; then
    read -r a_n _ _ _ a_last a_tok <<<"$LEGACY_ADVISOR"
    ai_uint a_n; ai_uint a_tok
    else
    read -r a_n a_tok a_last <<<"$(awk '
      function num(k) { if (match($0, "\"" k "\":[0-9]+")) { return substr($0, RSTART + length(k) + 3, RLENGTH - length(k) - 3) + 0 } return 0 }
      /"type":"advisor"/ { n += num("calls"); tk += num("tokens_in"); if (match($0, /"ts":"[^"]*"/)) l = substr($0, RSTART + 6, RLENGTH - 7) } END { print n + 0, tk + 0, l }' "$J")"
    fi
  fi
  K_LEAD="$C_YELLOW"; K_ROUTE="$C_GREEN"; K_ROLE="$C_CYAN"; K_ADV="$C_MAGENTA"; K_DIM="$C_DIM"; K_TXT=""; K_B="$C_BOLD"
  bars() { case "$1" in low) BARS="▮▯▯▯" ;; medium) BARS="▮▮▯▯" ;; high) BARS="▮▮▮▯" ;; xhigh|max|ultra) BARS="▮▮▮▮" ;; *) BARS="" ;; esac; }
  eff_short() { case "$1" in medium) EFS="med" ;; *) EFS="$1" ;; esac; }
  color_tier() { case "$1" in TOP) CT="$C_MAGENTA" ;; FAST) CT="$C_GREEN" ;; *) CT="$C_CYAN" ;; esac; }
  action_of() {
    case "$1" in
      architect) tv ACT "designs the plan" ;; debugger) tv ACT "finds the cause" ;; security) tv ACT "checks the risks" ;;
      reviewer) tv ACT "reviews the diff" ;; developer) tv ACT "edits + runs tests" ;; executor) tv ACT "runs bounded tasks" ;;
      explorer) tv ACT "reads the code" ;; documenter) tv ACT "writes the docs" ;; native:*) ACT="${LV_DISPLAY_ROLE[${1#native:}]:-${LV_ROLE[${1#native:}]}}" ;; observed:*) ACT="${LV_TASK[${1#observed:}]}" ;; *) ACT="$1" ;;
    esac
  }
  # The same in a word or two, for the short list of the roles without a box.
  action_short() {
    case "$1" in
      architect) tv ACT "plan" ;; debugger) tv ACT "root cause" ;; security) tv ACT "risks" ;; reviewer) tv ACT "review" ;;
      developer) tv ACT "code + tests" ;; executor) tv ACT "bounded tasks" ;; explorer) tv ACT "reading" ;; documenter) tv ACT "docs" ;; observed:*) ACT="${LV_DISPLAY_ROLE[${1#observed:}]}" ;; *) ACT="$1" ;;
    esac
  }
  role_lbl() {
    case "$1" in
      architect) tv RL "Architect" ;; debugger) tv RL "Debugger" ;; security) tv RL "Security" ;; reviewer) tv RL "Reviewer" ;;
      developer) tv RL "Developer" ;; executor) tv RL "Executor" ;; explorer) tv RL "Explorer" ;; documenter) tv RL "Documenter" ;; native:*) loomy_tree_native_title "$1"; RL="$LV_NATIVE_TITLE" ;; observed:*) RL="${LV_LABEL[${1#observed:}]}" ;; *) RL="$1" ;;
    esac
    if (( RS_I >= 0 )) && [[ "$1" != native:* && "${LV_DISPLAY_ROLE[RS_I]:-${LV_ROLE[RS_I]}}" != "${LV_ROLE[RS_I]}" ]]; then RL="${LV_LABEL[RS_I]}"; fi
    # First letter in lower case, as in the boxes.
    local fl="${RL:0:1}" up="ABCDEFGHIJKLMNOPQRSTUVWXYZ" lo="abcdefghijklmnopqrstuvwxyz" i
    case "$fl" in [A-Z]) i="${up%%"$fl"*}"; RL="${lo:${#i}:1}${RL:1}" ;; É) RL="é${RL:1}" ;; esac
  }
  NROLES=0; for r in $AI_ROLES; do [[ "$r" == lead ]] || NROLES=$(( NROLES + 1 )); done
  # Roles shown as boxes: running ones first, then the most recently used, then the usual workers.
  pick=""
  run_roles=""; last_roles=""; n_run=0
  for i in ${LV_RUNNING[@]+"${LV_RUNNING[@]}"}; do
    r="${LV_CLASSIC_ROLE[i]}"
    run_roles="$run_roles $r"; n_run=$(( n_run + 1 ))
  done
  for i in ${LV_FINISHED[@]+"${LV_FINISHED[@]}"}; do
    r="${LV_CLASSIC_ROLE[i]}"
    last_roles="$last_roles ${LV_END_SEQ[i]}|$r"
  done
  [[ -n "$last_roles" ]] && last_roles="$(printf '%s\n' $last_roles | sort -rn | cut -d'|' -f2)"
  for r in $run_roles $last_roles developer reviewer executor explorer architect $TREE_ROLES; do
    case " $pick " in *" $r "*) continue ;; esac
    case " $TREE_ROLES " in *" $r "*) [[ "$r" != "lead" ]] && pick="$pick $r" ;; esac
  done
  ADV_W=0; recent=0; [[ -n "$ADV" ]] && ADV_W=26
  CX=$(( ADV_W > 0 ? ADV_W + 6 : 0 )); CWID=$(( W - CX ))
  NB=$(( (CWID - 2) / 28 )); (( NB > 4 )) && NB=4; (( NB < 2 )) && NB=2
  read -r -a SHOWN <<<"$pick"; SHOWN=("${SHOWN[@]:0:$NB}")
  NB=${#SHOWN[@]}
  BOX_GAP=2; (( CWID >= 156 )) && BOX_GAP=4
  BW=$(( (CWID - (NB + 1) * BOX_GAP) / NB )); (( BW > 40 )) && BW=40
  (( BW % 2 )) && BW=$(( BW - 1 ))
  _ui_term_size
  LOGN=$(( UI_ROWS - 53 )); (( LOGN < 4 )) && LOGN=4; (( LOGN > 8 )) && LOGN=8
  H=$(( 57 + LOGN ))
  cv_init "$W" "$H"
  # Title, rule, legend.
  # Advisor alias → the model it stands for (opus → Opus 5.5).
  case "$ADV" in opus) adv_model="$AI_MODEL_CLAUDE_TOP" ;; sonnet) adv_model="$AI_MODEL_CLAUDE_MID" ;; fable) adv_model="claude-fable-5-1" ;; *) adv_model="$ADV" ;; esac
  nice_model() { printf '%s' "$1" | sed 's/^claude-//; s/-\([0-9]\)-\([0-9]\)$/ \1.\2/; s/^gpt-/GPT-/' | tr 'a-z' 'A-Z'; }
  adv_up="$(nice_model "$adv_model")"
  NM_LEAD="$(nice_model "$L_MODEL")"
  title="${TR_0}  ·  $NM_LEAD ${TR_1}${ADV:+  ·  $adv_up ${TR_2}}"
  # A blank row above the title, then the title and its rule.
  cv_center 0 1 "$W" "$K_B" "$title"
  cv_hline 2 $(( W - 3 )) 2 "$K_DIM"
  litems=("$K_LEAD|${TR_3} · $L_EFFORT" "$K_ROUTE|${TR_4} · $(ai_profile_label "$AI_PROFILE")" "$K_ROLE|${TR_5} · ${TR_6}")
  [[ -n "$ADV" ]] && litems+=("$K_ADV|${TR_7} · $ADV")
  ltot=0; for it in "${litems[@]}"; do lt="${it#*|}"; ltot=$(( ltot + ${#lt} + 5 )); done
  lp=$(( (W - ltot) / 2 ))
  for it in "${litems[@]}"; do lt="${it#*|}"; cv_put "$lp" 4 "${it%%|*}" "■"; cv_put $(( lp + 2 )) 4 "$K_DIM" "$lt"; lp=$(( lp + ${#lt} + 5 )); done
  # Lead agent box.
  # One vertical axis for the lead, routing and back boxes and the links between them: every box is centred on it.
  CC=$(( CX + CWID / 2 ))
  MW=54; (( MW > CWID - 8 )) && MW=$(( CWID - 8 )); MX=$(( CC - MW / 2 )); MY=6
  mcx=$CC
  # Animations at different paces (the lead box every two seconds, each role shifted by its place), so that the
  # whole diagram doesn't change in step with the seconds.
  lk="$K_LEAD"; [[ "$sess" == open* ]] && (( (TICK / 2) % 2 )) && lk="${C_BOLD}${C_YELLOW}"
  cv_box "$MX" "$MY" "$MW" 6 "$lk"
  cv_box_center "$MX" $(( MY + 1 )) "$MW" "${C_BOLD}${C_YELLOW}" "$NM_LEAD · ${TR_8}"
  lead_detail="$LV_RELAY$L_FAM · ${TR_9}"
  [[ -z "$LV_CONTEXT_NOTE" ]] || lead_detail="$LV_RELAY$L_FAM · $LV_CONTEXT_NOTE"
  cv_box_center "$MX" $(( MY + 2 )) "$MW" "$K_TXT" "$lead_detail"
  bars "$L_EFFORT"; cv_box_center "$MX" $(( MY + 3 )) "$MW" "$K_TXT" "effort $BARS $L_EFFORT"
  PH_LBL=""; [[ -n "$phase" && "$phase" != "done" ]] && PH_LBL="$(loomy_phase_label "$phase")"
  if [[ "$sess" == open* ]]; then sk="$C_GREEN"; st_txt="● ${TR_10}"; else sk="$K_DIM"; st_txt="○ ${TR_11}"; (( LV_SESSION_SEQ > 0 )) || st_txt="○ ${TR_40}"; fi
  if [[ "$sess" == open* ]]; then
    if (( LV_ACTIVE || ${#LV_RUNNING[@]} > 0 )); then lead_state="$(t "working")"; else lead_state="$(t "idle")"; fi
    st_txt="$st_txt · $lead_state"
  fi
  cv_box_center "$MX" $(( MY + 4 )) "$MW" "$sk" "$st_txt${PH_LBL:+ · $PH_LBL}"
  # Connector lead → routing, with a travelling dot.
  cv_vline "$mcx" $(( MY + 6 )) $(( MY + 7 )) "$K_DIM"
  cv_put "$mcx" $(( MY + 6 + TICK % 2 )) "$K_LEAD" "●"
  # Routing layer: delegations per tier (Loomy's routing, where the video has Jev).
  RW=56; RX=$(( CC - RW / 2 )); RY=$(( MY + 8 ))
  cv_box "$RX" "$RY" "$RW" 6 "$K_ROUTE"
  cv_put $(( RX + 2 )) $(( RY + 1 )) "${C_BOLD}${C_GREEN}" "LOOMY · ${TR_4}"
  cv_right $(( RX + RW - 3 )) $(( RY + 1 )) "$K_TXT" "${TR_12} $n_tot"
  ry=$(( RY + 2 ))
  for tier in TOP MID FAST; do
    cnt=0; case "$tier" in TOP) cnt="$T_TOP" ;; MID) cnt="$T_MID" ;; *) cnt="$T_FAST" ;; esac
    if [[ "$tier" == TOP ]]; then lbl="${TR_13}"; elif [[ "$tier" == MID ]]; then lbl="${TR_14}"; else lbl="${TR_15}"; fi
    fill=0; (( n_tot > 0 )) && fill=$(( cnt * 10 / n_tot ))
    bar=""; for (( q = 0; q < 10; q++ )); do if (( q < fill )); then bar="${bar}█"; else bar="${bar}░"; fi; done
    cv_put $(( RX + 2 )) "$ry" "$K_TXT" "$lbl"
    cv_put $(( RX + 13 )) "$ry" "$K_ROUTE" "$bar"
    cv_put $(( RX + 25 )) "$ry" "$K_TXT" "$cnt"
    v1="AI_MODEL_CLAUDE_${tier}"; v2="AI_MODEL_CODEX_${tier}"; m1="${!v1}"; m2="${!v2}"; mods=""
    (( ! ROUTE_CLAUDE )) || mods="${m1#claude-}"
    (( ! ROUTE_CODEX )) || mods="${mods:+$mods · }${m2#gpt-}"
    cv_right $(( RX + RW - 3 )) "$ry" "$K_DIM" "$mods"
    ry=$(( ry + 1 ))
  done
  # Delegate to roles: label, split with nodes, arrows.
  cv_vline "$mcx" $(( RY + 6 )) $(( RY + 7 )) "$K_DIM"; cv_put "$mcx" $(( RY + 7 )) "$K_DIM" "●"
  SY=$(( RY + 9 ))
  cv_center "$CX" "$SY" "$CWID" "$K_TXT" "${TR_16} · ${TR_17}"
  # Role boxes spread symmetrically around the axis (an even step keeps every centre on a whole column).
  GAP=$(( (CWID - NB * BW) / (NB + 1) )); (( GAP < 2 )) && GAP=2; (( GAP % 2 )) && GAP=$(( GAP - 1 ))
  STEP=$(( BW + GAP ))
  bx=(); for (( b = 0; b < NB; b++ )); do bx[b]=$(( CC + (2 * b - (NB - 1)) * STEP / 2 - BW / 2 )); done
  first_c=$(( bx[0] + BW / 2 )); last_c=$(( bx[NB - 1] + BW / 2 ))
  cv_hline "$first_c" "$last_c" $(( SY + 2 )) "$K_DIM"
  cv_vline "$mcx" $(( SY + 1 )) $(( SY + 1 )) "$K_DIM"
  BY=$(( SY + 4 ))
  for (( b = 0; b < NB; b++ )); do
    c=$(( bx[b] + BW / 2 )); r="${SHOWN[b]}"
    cv_put "$c" $(( SY + 2 )) "$K_DIM" "●"; cv_put "$c" $(( SY + 3 )) "$K_DIM" "▼"
    ai_resolve "$r" "$AI_ENV" "$AI_PROFILE"
    loomy_tree_role "$r"
    bk="$K_ROLE"; stl=""; stk="$K_DIM"
    case "$RS_K" in
      run) el="$RS_EL"; (( el < 0 )) && el=0
            if (( (TICK + b) % 2 )); then bk="${C_BOLD}${C_CYAN}"; else bk="$C_CYAN"; fi
            w_run=""; tv w_run "${LV_OBSERVED[RS_I]:-running}"; loomy_live_time "$el"; stl="${UI_SPIN[$(( TICK % 4 ))]} $w_run $LV_TIME"; stk="$C_YELLOW"
            # The dot travels down the arrow of a working role.
            cv_put "$c" $(( SY + 2 + (TICK + b) % 2 )) "$C_YELLOW" "●" ;;
      last) d0="${RS_DUR%.*}"; d0="${d0:-0}"
            if [[ "$RS_OC" == interrupted ]]; then w="$(t "interrupted")"; stl="⊘ $w"; stk="$C_DIM$C_RED"
            elif [[ "$RS_OC" == "unknown" ]]; then
              if [[ "${LV_BRIDGE[RS_I]:-}" == codex-native ]]; then ai_native_end_label "$RS_ST"; tv w "$AI_NATIVE_END"; stl="✓ $w"
              else tv w "unknown"; stl="? $w"; fi; stk="$C_DIM"
            elif [[ "$RS_ST" == paused ]]; then stl="Ⅱ $(t 'paused')"; stk="$C_YELLOW"
            elif [[ "$RS_ST" == handed_over ]]; then stl="⇄ $(t 'handed over')"; stk="$C_YELLOW"
            elif [[ "$RS_ST" != "ok" ]]; then tv w "failed"; stl="✗ $w"; stk="$C_RED"
            elif [[ "$RS_OC" == "partial" ]]; then tv w "partial"; stl="△ $w"; stk="$C_YELLOW"
            elif [[ "$RS_OC" == "blocked" ]]; then tv w "blocked"; stl="■ $w"; stk="$C_YELLOW"
            else tv w "done"; loomy_live_time "$d0"; stl="✓ $w $LV_TIME"; stk="$C_GREEN"; fi ;;
      *) tv w "planned"; stl="· $w" ;;
    esac
    if [[ "$r" == native:* ]]; then
      loomy_tree_native_state "$RS_I"; stl="$NS_TEXT"; stk="$NS_COLOR"
      if [[ -n "$NS_WAIT" ]] && (( ${#stl} > BW - 4 )); then stl="✓ $(t 'idle')"; fi
    fi
    cv_box "${bx[b]}" "$BY" "$BW" 9 "$bk"
    role_lbl "$r"; color_tier "$R_TIER"; [[ "$RS_K" != idle ]] || CT="$K_DIM"; bars "$R_EFFORT"; eff_short "$R_EFFORT"; action_of "$r"
    if [[ "$RS_K" == idle ]]; then role_tool="$R_FAMILY"; else role_tool="${LV_TOOL[RS_I]}"; fi
    cv_box_center "${bx[b]}" $(( BY + 1 )) "$BW" "$CT" "$role_tool"
    cv_box_title "${bx[b]}" $(( BY + 2 )) "$BW" "${C_BOLD}" "$RL"
    cv_box_center "${bx[b]}" $(( BY + 4 )) "$BW" "$CT" "$R_MODEL"
    cv_box_center "${bx[b]}" $(( BY + 5 )) "$BW" "$K_DIM" "effort $BARS $EFS"
    [[ "$r" != native:* || -z "$NS_DETAIL" ]] || ACT="$NS_DETAIL"
    if [[ "$r" == native:* && -n "$NS_WAIT" && "$stl" != "$NS_TEXT" ]]; then
      if (( ${#RL} <= BW - 6 )); then
        cv_box_center "${bx[b]}" $(( BY + 3 )) "$BW" "$K_DIM" "$NS_DETAIL"
      else
        cv_box_center "${bx[b]}" $(( BY + 5 )) "$BW" "$K_DIM" "$EFS · $LV_TIME"
      fi
      ACT="$NS_WAIT"
    fi
    cv_box_center "${bx[b]}" $(( BY + 6 )) "$BW" "$K_TXT" "$ACT"
    cv_box_center "${bx[b]}" $(( BY + 7 )) "$BW" "$stk" "$stl"
    cv_vline "$c" $(( BY + 9 )) $(( BY + 10 )) "$K_DIM"
  done
  # Merge back to the lead agent.
  MGY=$(( BY + 11 ))
  cv_hline "$first_c" "$last_c" "$MGY" "$K_DIM"
  for (( b = 0; b < NB; b++ )); do cv_put $(( bx[b] + BW / 2 )) "$MGY" "$K_DIM" "●"; done
  :
  cv_vline "$mcx" $(( MGY + 1 )) $(( MGY + 1 )) "$K_DIM"; cv_put "$mcx" $(( MGY + 2 )) "$K_DIM" "▼"
  BKY=$(( MGY + 3 )); BKW=$MW; BKX=$(( CC - BKW / 2 ))
  cv_box "$BKX" "$BKY" "$BKW" 4 "$K_LEAD"
  cv_box_center "$BKX" $(( BKY + 1 )) "$BKW" "${C_BOLD}${C_YELLOW}" "${TR_18} · $L_EFFORT"
  back_state="$(t "reviews + checks")"
  back_prefix=""
  if (( n_run > 0 )); then
    if (( n_run == 1 )); then back_template="$(t "waiting for %s role" __COUNT__)"
    else back_template="$(t "waiting for %s roles" __COUNT__)"; fi
    back_prefix="${back_template%%__COUNT__*}"; back_state="$back_prefix$n_run${back_template#*__COUNT__}"
  fi
  cv_box_center "$BKX" $(( BKY + 2 )) "$BKW" "$K_TXT" "$back_state"
  if (( n_run > 0 && ${#back_state} <= BKW - 6 )); then
    cv_put $(( BKX + 3 + (BKW - 6 - ${#back_state}) / 2 + ${#back_prefix} )) $(( BKY + 2 )) "$C_BOLD$K_TXT" "$n_run"
  fi
  # Advisor column, linked to the lead box, the roles and the final check.
  if [[ -n "$ADV" ]]; then
    AH=$(( BKY + 4 - MY ))
    cv_box 0 "$MY" "$ADV_W" "$AH" "$K_ADV"
    cv_box_center 0 $(( MY + 1 )) "$ADV_W" "${C_BOLD}${C_MAGENTA}" "$adv_up"
    cv_box_center 0 $(( MY + 2 )) "$ADV_W" "$K_ADV" "${TR_7} · ${TR_20}"
    # The moment the advisor is most likely called now, from the phase and the last results.
    act="plan"
    case "$phase" in verify|commit|document|retire|validate|report|done) act="done" ;; esac
    for i in ${LV_FINISHED[@]+"${LV_FINISHED[@]}"}; do [[ "${LV_STATUS[i]}" == error || "${LV_OUTCOME[i]}" == partial || "${LV_OUTCOME[i]}" == blocked ]] && act=error; done
    recent=0; if [[ -n "$a_last" ]]; then ts2ep "$a_last"; (( now_s - EP < 90 )) && recent=1; fi
    trig() {   # trig <code> <y> <label> <target x>
      local mk="◇" k="$K_DIM"
      [[ "$act" == "$1" ]] && { mk="◆"; k="${C_BOLD}${C_MAGENTA}"; }
      cv_put 3 "$2" "$k" "$mk $3"
      cv_hline "$ADV_W" $(( $4 - 2 )) "$2" "$K_DIM" "╌"; cv_put $(( $4 - 1 )) "$2" "$K_DIM" "▶"
      if [[ "$act" == "$1" ]] && (( recent )); then cv_put $(( ADV_W + (TICK * 3) % ( $4 - ADV_W - 2 ) )) "$2" "$C_MAGENTA" "●"; fi
    }
    trig plan $(( MY + 3 )) "${TR_21}" "$MX"
    cv_put 4 $(( MY + 6 )) "$K_DIM" "${TR_22}"; cv_put 4 $(( MY + 7 )) "$K_DIM" "${TR_23}"
    cv_put 4 $(( MY + 8 )) "$K_DIM" "${TR_24}"; cv_put 4 $(( MY + 9 )) "$K_DIM" "${TR_25}"
    cv_put 4 $(( MY + 12 )) "$K_TXT" "${TR_26}"; cv_right $(( ADV_W - 4 )) $(( MY + 12 )) "$K_B" "$a_n"
    toklbl "$a_tok"
    cv_put 4 $(( MY + 13 )) "$K_TXT" "${TR_27}"; cv_right $(( ADV_W - 4 )) $(( MY + 13 )) "$K_B" "$TOK"
    [[ -n "$a_last" ]] && hms "$a_last" && { cv_put 4 $(( MY + 14 )) "$K_TXT" "${TR_28}"; cv_right $(( ADV_W - 4 )) $(( MY + 14 )) "$K_B" "${HMS:0:5}"; }
    cv_put 4 $(( MY + 17 )) "$K_DIM" "${TR_29}"; cv_put 4 $(( MY + 18 )) "$K_DIM" "${TR_30}"
    trig error $(( BY + 4 )) "${TR_31}" "${bx[0]}"
    cv_put 4 $(( BY + 7 )) "$K_DIM" "${TR_32}"; cv_put 4 $(( BY + 8 )) "$K_DIM" "${TR_33}"
    cv_put 4 $(( BY + 9 )) "$K_DIM" "${TR_34}"; cv_put 4 $(( BY + 10 )) "$K_DIM" "${TR_35}"
    trig "done" $(( BKY + 1 )) "${TR_36}" "$BKX"
  fi
  # Session log box.
  LY=$(( BKY + 5 ))
  cv_box 0 "$LY" "$W" $(( LOGN + 2 )) "$K_DIM" "${TR_37}"
  ly=$(( LY + 1 ))
  # shellcheck disable=SC2034,SC2154  # log_rows/log_row/ts/who/what/extra are set through ai_next_line and ai_split_pipe
  if log_rows="$(ai_session_log_rows "$ROOT" "$LOGN")"; then
    while ai_next_line log_rows log_row; do
      ai_split_pipe "$log_row" ts who what extra
      tm="${ts:11:8}"; e=""
      if [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2} ]]; then hms "$ts"; tm="$HMS"; e="$EP"; fi
      case "$who" in advisor) wk="${C_BOLD}${C_MAGENTA}" ;; phase|session|lead) wk="${C_BOLD}${C_YELLOW}" ;; executor|explorer) wk="${C_BOLD}${C_GREEN}" ;; *) wk="${C_BOLD}${C_CYAN}" ;; esac
      if [[ "$who" == "phase" ]]; then [[ -n "$extra" ]] && loomy_phases_mode "$extra"; what="$(loomy_phase_label "$what")"; loomy_phases_mode project; extra=""
      else tv what "$what"; fi
      left="${extra#* · }"; right="${extra%% · *}"; [[ "$left" == "$extra" ]] && left=""
      new=0; [[ -n "$e" ]] && (( now_s - e < 6 )) && new=1
      cv_put 2 "$ly" "$K_DIM" "$tm"
      cv_put 12 "$ly" "$wk" "$who"
      nb=""; (( new )) && nb="$C_BOLD"
      _cv_prep "$right"; log_right_cells=$CV_N; _cv_prep "$what"; log_what_cells=$CV_N
      log_room=$(( W - 29 - log_right_cells - log_what_cells ))
      loomy_native_cell_title "$left" "$log_room"; left="$AI_TASK_TITLE"
      if [[ "$who" == lead && "$what" == "$(t "request")" ]]; then loomy_native_cell_title "$extra" "$(( W - 29 - log_what_cells ))"; left="$AI_TASK_TITLE"; right=""; fi
      cv_text 24 "$ly" "$nb" "$what${left:+ · $left}"
      cv_right $(( W - 3 )) "$ly" "$K_DIM" "$right"
      (( new )) && cv_put 1 "$ly" "$C_YELLOW" "▸"
      ly=$(( ly + 1 ))
    done
  else
    cv_put 2 "$ly" "$K_DIM" "${TR_38}"
  fi
  # Command line and status bar.
  PY=$(( LY + LOGN + 3 ))
  tilde="~"
  pname="${ROOT##*/}"
  cv_text 0 "$PY" "$C_GREEN" "$tilde/$pname \$"; pname_cells=$(( CV_N - 4 ))
  cur=" ▏"
  cv_put $(( pname_cells + 5 )) "$PY" "$K_TXT" "loomy watch$cur"
  # Status bar: label, then its value in brackets, coloured like its part of the diagram.
  sx=0
  adv_state="off"; if [[ -n "$ADV" ]]; then if (( recent )); then tv adv_state "advising"; else tv adv_state "on call"; fi; fi
  for seg in "effort|$L_EFFORT|$K_LEAD" "${TR_5}|${n_run}/${NROLES}|$K_ROLE" "${TR_7}|${adv_state}|$K_ADV" "${TR_12}|$n_tot|$K_ROUTE"; do
    IFS='|' read -r sl sv sk <<<"$seg"
    cv_put "$sx" $(( PY + 1 )) "$K_TXT" "$sl ["; sx=$(( sx + ${#sl} + 2 ))
    cv_put "$sx" $(( PY + 1 )) "${C_BOLD}$sk" "$sv"; sx=$(( sx + ${#sv} ))
    cv_put "$sx" $(( PY + 1 )) "$K_TXT" "]"; sx=$(( sx + 3 ))
  done
  cv_junctions
  printf -v cvp '%s  ' "${C_RAIL}│${C_RESET}"
  cv_print "$cvp"
  [[ -n "${LOOMY_NO_HEADER:-}" ]] || ui_end "${TR_39}"
  return 0
fi

# ---------------------------------------------------------------- list rendering
ui_section "$(t "AGENT TREE")" "$(ai_env_label "$AI_ENV") · $(t "%s profile" "$(ai_profile_label "$AI_PROFILE")")"
(( TREE_SMALL )) && ui_rail "${C_DIM}$(t "diagram view: enlarge the window to %s × %s (now %s × %s), or key v" "$TREE_NEED_COLS" "$TREE_NEED_ROWS" "$UI_COLS" "$UI_ROWS")${C_RESET}"
ui_rail ""
lead_line="${C_BRAND}${C_BOLD}$(t "LEAD AGENT")${C_RESET}  $(color_of TOP)${LV_RELAY}${L_FAM} ${L_MODEL}${C_RESET} · $L_EFFORT${LV_CONTEXT_NOTE:+ · $LV_CONTEXT_NOTE} · $s_txt${phase:+ ${C_DIM}·${C_RESET} ${MISSION:+$MISSION · }$(loomy_phase_label "$phase")}"
ui_rail "┏━ $lead_line"
if [[ -n "$ADV" ]]; then
  a_n=0; a_last=""
  if [[ -s "$J" ]]; then
    if [[ "${LOOMY_WATCH_REDUCED:-0}" == 1 ]]; then
    read -r a_n _ _ _ a_last _ <<<"$LEGACY_ADVISOR"
    ai_uint a_n
    else
    read -r a_n a_last <<<"$(awk 'function num(k,   v) { if (match($0, "\"" k "\":[0-9]+")) { v = substr($0, RSTART, RLENGTH); sub("^\"" k "\":", "", v); return v + 0 } return 0 }
      /"type":"advisor"/ { n += num("calls"); if (match($0, /"ts":"[^"]*"/)) l = substr($0, RSTART + 6, RLENGTH - 7) } END { print n + 0, l }' "$J")"
    fi
  fi
  # The advisor glows for a few seconds after a consultation was logged.
  glow="$C_MAGENTA"; [[ -n "$a_last" ]] && (( now_s - $(ai_ts_epoch "$a_last" || echo 0) < 30 )) && glow="${C_BOLD}${C_MAGENTA}"
  ui_rail "┃  ${glow}✦ $(t "advisor %s" "$ADV")${C_RESET} ${C_DIM}· $(t "%s consultation(s)" "$a_n")${a_last:+ · $(t "last %s" "$(hm "$a_last")")} · $(t "before a plan, when an error repeats, before done")${C_RESET}"
fi
ui_rail "┃"

# ---------------------------------------------------------------- roles
roles=(); for r in $TREE_ROLES; do [[ "$r" == "lead" ]] || roles+=("$r"); done
n_roles=${#roles[@]}; i=0; n_run=0
for r in "${roles[@]}"; do
  i=$(( i + 1 ))
  ai_resolve "$r" "$AI_ENV" "$AI_PROFILE"
  branch="┣"; (( i == n_roles )) && branch="┗"
  loomy_tree_role "$r"
  state=""; conn="━━"; mark="${C_DIM}○${C_RESET}"
  if [[ "$RS_K" == run ]]; then
    n_run=$(( n_run + 1 )); loomy_live_time "$RS_EL"
    state="${C_YELLOW}${UI_SPIN[$(( TICK % 4 ))]} $(t "${LV_OBSERVED[RS_I]:-running}") $LV_TIME${C_RESET} ${C_DIM}${LV_TASK[RS_I]}${C_RESET}"
    mark="${C_YELLOW}●${C_RESET}"
  elif [[ "$RS_K" == last ]]; then
    mark="${C_GREEN}✓${C_RESET}"
    if [[ "$RS_OC" == interrupted ]]; then mark="${C_DIM}${C_RED}⊘${C_RESET}"
    elif [[ "$RS_ST" != ok ]]; then mark="${C_RED}✗${C_RESET}"; fi
    [[ "$RS_OC" == partial ]] && mark="${C_YELLOW}△${C_RESET}"
    [[ "$RS_OC" == blocked ]] && mark="${C_YELLOW}■${C_RESET}"
    [[ "$RS_OC" == unknown ]] && mark="${C_DIM}?${C_RESET}"
    outcome_word="${RS_OC:-done}"; [[ "$RS_ST" != paused ]] || outcome_word=paused; [[ "$RS_ST" != handed_over ]] || outcome_word="handed over"; [[ "$RS_ST" == ok || "$RS_ST" == paused || "$RS_ST" == handed_over || "$RS_OC" == interrupted || "$RS_OC" == unknown ]] || outcome_word=failed
    if [[ "$RS_OC" == unknown && "${LV_BRIDGE[RS_I]:-}" == codex-native ]]; then
      ai_native_end_label "$RS_ST"; outcome_word="$AI_NATIVE_END"; mark="${C_DIM}·${C_RESET}"
    fi
    if [[ "$outcome_word" == interrupted ]]; then state="${C_DIM}${C_RED}$(t "$outcome_word") · $(dur "$RS_DUR")${C_RESET}"
    else state="${C_DIM}$(t "$outcome_word") · $(dur "$RS_DUR")${C_RESET}"; fi
  else state="${C_DIM}$(t "planned")${C_RESET}"; fi
  if [[ "$r" == native:* ]]; then
    loomy_tree_native_state "$RS_I"; state="$NS_COLOR$NS_TEXT${NS_DETAIL:+ · $NS_DETAIL}$C_RESET"; mark=""
    loomy_tree_native_title "$r"; rl="$LV_NATIVE_TITLE"
  elif [[ "$r" == observed:* ]]; then rl="${LV_LABEL[RS_I]}"
  elif (( RS_I >= 0 )); then rl="${LV_LABEL[RS_I]}"
  else rl="$(ai_role_label "$r")"; fi
  _ui_pad "$rl" 16; rl="$UI_PADDED"
  _ui_pad "$R_MODEL" 18; ml="$UI_PADDED"
  _ui_pad "$R_EFFORT" 7; el_="$UI_PADDED"
  model_color="$(color_of "$R_TIER")"; [[ "$RS_K" != idle ]] || model_color="$C_DIM"
  ui_rail "${branch}${conn} ${mark} ${C_BOLD}${rl}${C_RESET}${model_color}${ml}${C_RESET}${el_}${state}"
done

# ---------------------------------------------------------------- session log
ui_rail ""
ui_rail "${C_DIM}── $(t "session log") ──${C_RESET}"
_ui_term_size
sl_n=$(( UI_ROWS - n_roles - 26 )); (( sl_n < 3 )) && sl_n=3; (( sl_n > 12 )) && sl_n=12
if sl="$(ai_session_log "$ROOT" "$sl_n")"; then
  # shellcheck disable=SC2154  # l is set through ai_next_line
  while ai_next_line sl l; do ui_rail "$l"; done
else
  ui_info "$(t "log empty for now")"
fi

# ---------------------------------------------------------------- status line
n_del=0; tok=0
if [[ "${LOOMY_WATCH_REDUCED:-0}" == 1 ]]; then read -r n_del tok <<<"$LEGACY_TOTAL"; ai_uint n_del; ai_uint tok; else
[[ -s "$J" ]] && read -r n_del tok <<<"$(ai_journal_canonical <"$J" | awk 'function num(k,   v) { if (match($0, "\"" k "\":[0-9.]+")) { v = substr($0, RSTART, RLENGTH); sub("^\"" k "\":", "", v); return v + 0 } return 0 }
  /"type":"delegation",/ { n++ } /"type":"(delegation|usage|advisor)"/ && !/delegation_start/ && !/"bridge":"subagent"|"cost_in":"usage"/ { t += num("tokens_in") + num("tokens_out") } END { print n + 0, t + 0 }')"
fi
ui_rail ""
ui_rail "${C_BOLD}effort${C_RESET} [${L_EFFORT}]  ${C_BOLD}$(t "roles")${C_RESET} [$n_run/$n_roles $(t "running")]  ${C_BOLD}$(t "advisor")${C_RESET} [${ADV:-off}]  ${C_BOLD}$(t "delegations")${C_RESET} [$n_del]  ${C_BOLD}tokens${C_RESET} [$(ai_tokens_label "$tok")]"
[[ -n "${LOOMY_NO_HEADER:-}" ]] || ui_end "$(t "live: loomy watch, then t")"
return 0

}

# Cell-width helpers (_cv_prep) are needed by the live clip, so by the library mode of loomy status too.
# shellcheck source=lib/canvas.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/canvas.sh"
# Watch sources only the reducer; ordinary loomy tree keeps its architectural diagram.
if [[ "${1:-}" == --library ]]; then loomy_tree_log_enable; return 0; fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ui.sh
source "$SCRIPT_DIR/lib/ui.sh"
# shellcheck source=lib/models.sh
source "$SCRIPT_DIR/lib/models.sh"
# shellcheck source=lib/journal.sh
source "$SCRIPT_DIR/lib/journal.sh"
# shellcheck source=lib/phases.sh
source "$SCRIPT_DIR/lib/phases.sh"
# shellcheck source=lib/usage.sh
source "$SCRIPT_DIR/lib/usage.sh"
# shellcheck source=lib/sessionlog.sh
source "$SCRIPT_DIR/lib/sessionlog.sh"
loomy_tree_log_enable

ROOT=""; LIVE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --once|--live) LIVE=1 ;;
    --root) ROOT="${2:-}"; shift ;;
    -h|--help) sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//; s/loomy-tree.sh/loomy tree/g' | i18n_lines; exit 0 ;;
    *) t "Unknown argument: %s" "$1" >&2; echo >&2; exit 2 ;;
  esac
  shift
done
[[ -n "$ROOT" ]] || ROOT="$(ai_project_root)"
ROOT="$(cd "$ROOT" 2>/dev/null && pwd)" || exit 1
# One collection per command (transient election, or follow a live owner), before any read.
loomy_native_collect_once "$ROOT"
J="$(ai_journal_file "$ROOT")"
TICK="${LOOMY_TICK:-0}"
now_s="${LOOMY_NATIVE_NOW:-$(date +%s)}"
ai_detect_env "$ROOT"
loomy_live_init; loomy_live_poll "$J"; LV_NOW="$now_s"; LV_CLOCK="$(date +%H:%M:%S)"; loomy_live_states; loomy_live_metadata
if (( LIVE || NS_ENABLED )); then loomy_live_render; loomy_owner_note_line; exit 0; fi

loomy_tree_classic_render
loomy_owner_note_line
