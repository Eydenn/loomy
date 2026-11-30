# ADR-0010 — Content release 2 boundaries

Status: accepted contract (2026-10-27); implementation and release evidence pending.
Execution-scratch acceptance and shared-reader ownership refined on 2026-11-10.

Release 1 separates structural journal events, authorized display labels and
optional private results. Release 2 must apply that boundary to checkpoints,
exports and incidental buffers without losing source cursors, accounting,
recognizable tasks or the caller's complete successful result. This record fixes the
shared contracts; it does not enable the later checkpoint or execution writers.

## Read-only identity, policy and export

`Loomy::ContentPolicy::policy_snapshot(root)` reads the existing project identity
and policy without calling the identity-creating `_context` path. The shell
entry point is `loomy_content_policy_snapshot ROOT`; it prints canonical JSON
without initializing the interactive UI. The snapshot reports `identity_state`
(`present`, `missing`, `invalid`) and `policy_state` (`project`, `default`,
`invalid`) with the effective policy fields. Missing or unsafe identity supplies
no invented project ID and closes grants. Reads never create a directory, lock,
identity or policy, chmod an existing object, repair, migrate or quarantine it.
Unsafe symlinks, FIFOs, hardlinks, ownership, permissions and races fail closed.
Registered shared worktree identities retain the existing registration check.

`policy_snapshot` is the single public noncreating policy/identity reader.
The live collector ownership work (ADR-0011) reuses it rather than introducing a
second public reader. A later extraction of `_dir` and `_shared_owner` into
`runtime-paths.pl` may rebuild `_snapshot_context` on those shared primitives;
it must preserve this read-only contract.

`export_policy_snapshot(root, mode)` defaults to `structural`, independently of
an existing compatibility policy. Its shell entry point is
`loomy_content_export_policy_snapshot ROOT [structural|legacy-excerpts]`.
Export refuses unless `identity_state` is `present`, including in structural
mode: missing or invalid identity must never produce unsalted digests.
Exporters pass that snapshot to
`project_with_policy(policy, event)`, not the project-policy shortcut
`project_event`. Explicit `legacy-excerpts` can consume only an existing valid
grant for that project. A flag, restored brief, provider result, bound environment
or missing identity cannot create a grant. A caller needing new consent must use
the existing human-origin confirmation path before exporting; this read-only
API never prompts or saves consent. The five already bounded legacy fields
remain the entire compatibility domain. `LOOMY_JOURNAL_TASKS=0` wins over grants
and compatibility selection; it never changes the saved policy generation.

## Recursive checkpoint boundary

The v2 container and source/cursor identity remain. New generations belong under
`.loomy/logs/structural-v1/`; historical checkpoints, backups and shards are read
without mutation and never copied verbatim into that namespace. A later step implements
the file transactions; this record supplies the pure `checkpoint_schema()`,
`project_checkpoint(state, context)` and `validate_checkpoint(state, context)`
contracts. The context requires an existing project ID and explicit approved
source/workspace roots. Unknown object domains and serialized nested keys are
rejected or omitted by the closed projection, never admitted by a generic
recursive scalar rule. Validation cannot itself admit a writer or create files.
The current `usage.idx` is TSV, not a native v2 JSON checkpoint: its separate
logical row is `{source_locator, line_offset}`. The smooth display cursor's
logical record is `{shown}`. `checkpoint_schema()` describes these separately;
`project_checkpoint` handles native JSON state only. A later step owns preserving or
adopting the concrete usage/cursor formats without losing consumption offsets.
The pure helpers validate the expanded logical state against the 32 MiB legacy
read ceiling. A successful validation is not proof of the serialized core and
shard byte limits; a later step enforces those limits at its serializer/transaction boundary.

Preserve the real constructors' identities, counters, timestamps, topology,
dedup maps, consumption offsets, inode/stat probes, windows and signature tuples.
In particular:

- `label_ref` retains the six scoped fields `version`, `project_id`, `target_kind`,
  `target_id`, `attempt_id`, `label_id`; `label_refs` is a closed object containing only
  `slug`, `nickname`, `role`, each with that same scoped reference.
  Lifecycle event nulls retain 0.17.8's unknown-value meaning and confer no reference
  or grant authority; every non-null reference must satisfy the closed scope.
- Claude built-in/custom `agent_type` is a validated token of at most 40 ASCII
  characters. A legacy Claude call's `role` slot carries that same agent-type
  domain; it must not be degraded to `unknown` by the generic Loomy-role enum.
  a later step must preserve its meaning when adopting paired `role`/`agent_type` fields.
- Codex `owner_leads` values are closed `{lead, session}` records, not scalars.
  Retain `projected_metadata=2`, `v2_window`, the stat `probe_sig` tuple and the
  bounded array of task-start epoch values (`starts`) emitted by the collectors.
- Serialized emitted/checkpoint signatures are projected into their reviewed
  structural domains and deterministically hashed. Text-bearing map keys,
  unknown nested objects, raw carry buffers and encoded source JSON cannot
  bypass the boundary. Restart/replay stability and one usage count remain a later step
  transaction acceptance criteria.

`checkpoint_signature(key, value, context)` validates the closed serialized
domain before reusing 0.17.8's structural signature canonicalizer, including its
empty optional identity/model and generic-role semantics. The stored Claude call
retains its separate agent-type value. Adopted signatures match existing 0.17.8
replay/emit signatures; a raw signature body is never saved as the new digest.

Approved local paths are typed source/workspace locators under the supplied
roots, kept only in private 0700 directories and 0600 local checkpoint files.
The pure helper checks lexical containment; its caller must supply validated
roots, and a later step separately enforces filesystem ownership, type, no-follow and race
checks. Missing sources keep their locator/cursor identity without being opened.
They are excluded from export and sync; this permission does not cover changed
file lists, task titles or arbitrary paths. Opaque IDs are optional only after
the paired Mac and native Linux performance gate. A later step must freeze its numerical
warm regression threshold before measuring; cold p95 remains at most 80 ms.
New core size is at most 2 MiB; at most 64 shards, each at most 256 KiB and
16 MiB combined; legacy reads are at most 32 MiB. A failed gate is reported,
never solved by dropping its workload or weakening a schema silently.

### Checkpoint generations, rollback and the usage downgrade limit (R2 T1)

- A structural generation carries an envelope `context_digest` (project ID, sorted source/workspace roots, schema revision).
  A reload seeds the projection memo and skips the strict walk only on a digest match; otherwise (scope change, another
  project identity, a generation without a digest) entries outside the current roots are dropped, the state is strictly
  validated and every entry is projected again at the next save. The read path also requires `structural-v1` to be a real,
  user-owned directory without group/other write.
- `usage.idx` rows are `{locator, offset}` for transcripts under the fixed approved roots (configured and default Claude
  `projects` directories, the project; realpath containment). A transcript elsewhere is still counted, as on 0.17.10, under
  an opaque `sha256:<path digest>` key, so no unapproved path is stored. A commit validates and writes only its own row.
  Historical `usage.idx` rows are read (larger offset wins), never copied, and ignored when above the transcript's line count.
- Rollback / re-upgrade of native checkpoints: the structural generation wins; an older generation re-reads the journal
  from its cursor and skips already-journaled stable native keys (no duplicate events, no lost cursor; covered by tests).
- **Downgrade usage limit (accepted):** an older Loomy reads only the legacy `usage.idx`, which a structural build never
  advances. After a downgrade, transcript lines already counted by the structural build are counted again by the older one.
  Re-upgrading is safe (the larger offset wins). Documented in the CHANGELOG.

## Collector admission and restriction lifetime

`collector_admission_contract()` fixes the future
`Loomy::CollectorContent::admit(request, lock_attestation)` API, implemented in
the later collector-content module and bound centrally. Its closed request fields
are `protocol_version=1`, `project_id`, `requester_pid`, `requester_birth`,
`policy_generation`, `journal_enabled`, `tasks_restricted`. A verified
collector ownership attestation adds `collector_pid`, `collector_birth`,
`state=new|live|quiescent|unknown` and
`owner_scope=requester|owned-descendant|other|unknown` to the identity and
restriction tuple. An arbitrary caller hash or environment flag is not an
attestation. The descriptor fixes the closed result fields and finite reasons.
Admission is `admitted`, `refused` or `hold`: missing, unverified or unsupported
ownership evidence holds; mismatched identity/ownership or incompatible live
writers refuse; compatible owned collectors or verified new/quiescent ownership
can admit. A descriptor alone implements none of those checks. New owned
descendants inherit restrictions and each writer
rechecks policy before effects. Incompatible reuse is refused before provider
launch, append or cursor acknowledgement. An unknown/preprotocol collector needs
verified LOCK quiescence or a hold, with a visible reason.

`TASKS=0` restricts its requesting process and owned descendants. It is not a
durable project-global veto, a grant mutation, permission to kill another watch,
a new daemon or a promise that a later separately granted collector will never
reread provider transcripts. Project-wide revocation uses the existing privacy
controls. No safe concurrent mixed-writer guarantee is made without LOCK.

## Named residual: execution scratch

Option 2 was chosen on 2026-10-27: preserve today's complete output on
success only, including arbitrarily large output, and preserve failure, exit 75,
handover and accounting behavior. Progressive delivery on a late failure was
rejected. Provider replay was not established. The same answer prefix can end
with success or failure; withholding it until that status needs proportional
storage. An unlinked regular file still counts as disk storage.

The single new raw-storage residual is **execution scratch**. The binding
acceptance checklist records required contracts, not completed bridge checks:

| Item | Required contract |
| --- | --- |
| 1 | Validated per-user base, trusted parents and canonical location; exclusive random directory; fail closed. |
| 2 | Lifetime `flock(LOCK_EX)`; verified owner metadata and nonblocking lock before stale reaping. |
| 3 | Mandatory pipes for content-bearing values; no content here-strings or here-docs; shell-local, non-exported `TMPDIR`. |
| 4 | Ignore PIPE/XFSZ; clean up for EXIT, INT, TERM, HUP, QUIT, ALRM, USR1 and USR2; no provider `exec` from the trap owner. |
| 5 | Loomy-owned stdout writer checks every write and final close. |
| 6 | Bridges set `ulimit -c 0`; disclose OS persistence limits and the macOS temporary-directory rationale. |
| 7 | Structural export requires `identity_state=present`; no unsalted digests. |

The scratch lifecycle must satisfy the following details:

- **Base selection:** an inherited `TMPDIR` is usable only if it is an existing
  directory owned by the current user, mode 0700, whose canonical realpath is
  outside the project root and every synced/exported location. An unsafe
  inherited value fails the delegation (except the shared system temp root, see
  Integration: same device and inode as `/tmp`, root-owned and sticky); it is not a request to try another
  location. With no inherited value, macOS resolves the base with
  `getconf DARWIN_USER_TEMP_DIR`; command failure fails the delegation. Linux
  selects `$XDG_RUNTIME_DIR` only if user-owned and 0700, otherwise the
  lstat-verified user-owned 0700 `/tmp/loomy-<uid>`. This is the only specified
  Linux alternative; shared `/tmp` itself is never a scratch base. Linux runtime
  directories are commonly tmpfs: RAM use and possible swap remain a stated
  trade-off, not a disk-free or persistence-free guarantee.
- **Parent and realpath checks:** validate the selected base's directory type,
  owner, mode and canonical location, and validate the parent chain before use.
  Parents must be trusted user/root-owned directories without unsafe writable
  components; the root-owned sticky `/tmp` parent is allowed only above a
  verified private user-owned 0700 base. Resolve system path aliases safely;
  reject unsafe links, containment in the project or any synced/exported
  location, and replacement races. Do not accept an unresolved or unverifiable
  parent or canonical path. A failed validation, creation or later safety check
  fails closed without falling back to a weaker directory, using the reserved
  diagnostic `Execution scratch could not be created safely; delegation not started.`
- **Private creation:** create one random per-delegation directory with an
  exclusive 0700 `mkdir`; `EEXIST` or any failed check fails the delegation.
  Files are 0600 from creation, regardless of the caller's umask. No-follow,
  type, owner, link and replacement checks apply to creation, access and cleanup;
  a name prefix is never ownership proof. A missing or replaced scratch file
  fails the delegation, never becoming an empty successful result.
- **Liveness and reaping:** the owner holds `flock(LOCK_EX)` on a verified lock
  file inside its directory for its whole lifetime. Protected metadata inside
  that directory records uid, PID, process start time (birth), boot ID and host.
  The next bridge start may delete stale scratch only after obtaining
  `LOCK_EX|LOCK_NB` on the verified lock and validating that metadata and the end
  of the recorded owner's lifetime. PID existence alone is insufficient: PID
  reuse, another host or a different process namespace must not misidentify an
  owner. Live owners are skipped; unverifiable lock/metadata, host, boot or
  process-birth evidence is skipped and reported, never guessed dead.
- **Signals and handover:** ignore PIPE and XFSZ so writes fail with EPIPE or
  EFBIG and enter an explicit failure path. Trap EXIT, INT, TERM, HUP, QUIT,
  ALRM, USR1 and USR2. Signal cleanup stops and reaps owned children before
  removing owned scratch, and remains idempotent with normal/error EXIT.
  SIGQUIT must take this cleanup path. Never `exec` the provider from the
  trap-owning shell: a successful `exec` bypasses Bash's EXIT trap. An ordinary
  `exit 75` runs EXIT cleanup before returning the paused status. Handover must
  complete that same cleanup before transferring control; a bridge-to-bridge
  `exec` handover must run it explicitly because `exec` will not run EXIT.
  Preserve exactly-once lifecycle/accounting and the existing 75/handover
  result; any resumed/replacement attempt creates its
  own scratch directory. SIGKILL cannot be trapped: stale reaping is recovery,
  not immediate deletion after abrupt kill or power loss.
- **Storage and checked delivery:** raw provider output/events and the error/
  result material needed for existing delivery stay inside that directory.
  Provider stdout passes through a Loomy-owned writer that checks every write,
  including short writes, and the final close. Any short/failed write or failed
  close fails the delegation even if the provider reports success. There is
  **no size cap**: complete arbitrary-size successful output remains disk-bound
  as today. Disk-full, parser/storage errors and cleanup failures are explicit
  failure paths; never silently truncate, return a partial result as complete
  or start a paid retry to compensate. Never copy scratch into another
  incidental spool, structural store, diagnostic, receipt, sync or export.
  Independently authorized bounded private-result retention remains its own
  0.17.8 workflow, not an incidental scratch copy.
- **Content transport:** pipes are mandatory for every content-bearing value;
  content-bearing Bash here-strings and here-docs are forbidden. A later step adds a
  static bridge check for this rule. Internal formatter/matcher values travel
  through stdin, never external process argv. The only listed exceptions are
  the owned execution scratch above, separately authorized bounded 0.17.8 private
  results, and the existing public task/provider argv protocols, which remain
  separately disclosed. These exceptions do not authorize incidental spools or
  content here-strings/here-docs. The bridge shell sets a shell-local,
  non-exported `TMPDIR=<owned scratch dir>`, removing any inherited export
  attribute, so any Bash-created temporary file stays inside the owned directory
  and is reaped with it. No OS/process secrecy or support for unverified new
  CLI flags follows.
- **OS persistence limits:** bridges set `ulimit -c 0` before provider launch.
  Swap, hibernation and OS crash reporters are out of scope. The macOS per-user
  temporary directory's exclusion from Time Machine is a reason for selecting
  it, not a secure-erasure guarantee. Unlink does not securely erase filesystem
  or OS copies.

A later step implements the hardened scratch lifecycle in the bridges and verifies their
framing, successful-result bytes, errors, signals, exactly-once 75/handover and
usage. This record does not install a scratch allocator or change live bridges. Before that
release, the CHANGELOG and privacy status line must disclose this residual using
the reserved EN/FR text. The current 0.17.8 status continues to report pending repair
until the later implementation and integration are complete.

### T2 refinements (fix round 2)

- **Provider-group watchdog:** the Loomy helper forks a small watchdog into the
  provider's process group, holding the read end of a pipe whose only writer is
  the helper. EOF without the disarm byte (helper SIGKILL, crash, bridge-group
  SIGKILL) makes it terminate the whole group (TERM, then KILL after 2 s). The
  helper disarms and reaps it once the provider leader is reaped, before proving
  the group empty. Residual: workers that outlive the leader are covered by the
  helper alone in that short window; descendants that leave the group (setsid)
  are out of scope.
- **Provider record and proof:** the helper records the provider pid, birth and
  pgid in a scratch member right after fork. A reaper or `cleanup` marks the
  scratch quiescent only after proving the group gone (ESRCH on the group, or a
  leader whose birth differs: a group id cannot be reused while a member exists);
  cleanup waits up to 6 s for the watchdog to finish.
- **Quiescence marker:** a fixed-size record rewritten in place, never
  truncated, so it stays writable on a full disk. On a storage failure the raw
  members are truncated first, then the status is written, then the marker.
  Stale cleanup tolerates members already removed once lock, metadata and the
  dead owner are verified; a lock-only or empty residue of a dead process is
  recovered only if nobody holds the lock (and an empty directory is a minute old).
- **Owner identity on macOS:** boot-session UUID (`kern.bootsessionuuid`) and the
  kernel host UUID (`kern.uuid`) replace the nodename and `kern.boottime`; `ps`
  runs with `TZ=UTC0`. Hostname, time-zone and clock changes mid-delegation do
  not invalidate a lease.
- **Environment:** the provider gets `LOOMY_DELEGATION=1` and the user's original
  `TMPDIR` (passed as `LOOMY_PROVIDER_TMPDIR`, applied only in the provider
  child), never the scratch. `LOOMY_BRIDGE_UI_*`, `TMP`, `TEMP`, `TASK` and
  `PROMPT` never reach it.
- **Base directory:** an inherited `TMPDIR` must also be on a local filesystem
  (macOS mount flags, Linux filesystem allowlist) and carry no ACL.
- **Shared system temp and container identity (integration):** an inherited
  `TMPDIR` that names the root-owned sticky system temp root itself (`/tmp` or a
  link to it) selects the platform default exactly as if it were unset (on Linux
  the private `$XDG_RUNTIME_DIR` or the lstat-verified `/tmp/loomy-<uid>`, on
  macOS the per-user temporary directory); every other unsafe value still
  refuses without fallback. A relative `XDG_RUNTIME_DIR` is ignored. An empty or
  `uninitialized` `/etc/machine-id` (machine-id(5), as shipped by container
  images) counts as unavailable, so the D-Bus machine-id applies and, when both are
  unavailable, the constant `linux:no-machine-id` (never the nodename: boot_id and
  the pid-namespace inode still identify the kernel, and a hostname change
  mid-delegation therefore does not invalidate a lease on Linux either); any other
  malformed value still refuses. Residual: committing a machine-id mid-delegation
  changes the identity, cleanup then reports "left untouched" (accepted).
- **Diagnostics:** provider text is shown only after C0/C1 controls (except
  newline and tab) are removed. A failed Claude run prints its bounded envelope
  on stdout as before; `is_error`/`error_*` envelopes without a result are
  provider failures (subtype and message shown), distinct from "provider output
  could not be parsed". Signals are blocked around cleanup, and a signal arriving
  during the final delivery is held until the terminal event is written.

Streaming transport targets are 64 KiB per read/chunk and a separate 64 KiB
error-classification window. Optional private capture retains at most the
authorized record limit (no more than 1 MiB) plus one byte as an oversize sentinel;
an oversize capture is unavailable, never a truncated saved result. Metadata
parser state needs separate explicit bounds in a later step. These bounds do not cap
successful caller output or execution scratch. Synthetic framing probes cover
empty, 1 MiB and 64 MiB output, late status and the Bash 3.2 110,592-byte
here-string/pipe descriptor comparison. Stub evidence does not prove a real
provider accepts FIFO output or avoids persistent transcript/session files.
Real-provider-created-file feasibility is **NOT RUN / NOT VERIFIED** here and
remains a release gate unless separately accepted by the lead.

## Typed skills and handoff

`skills_auto_for_values type traits detail1` matches the existing catalog in
memory. `skills_auto_for root` remains a wrapper with the existing `traits` to
`sensitive` fallback. Task suggestions and matcher inputs use stdin pipes to
external matchers, preserving recommendations and literal text without synthetic
brief files, content-bearing here-strings or `awk -v` text arguments. A later step adopts
the typed API in setup; it does not need to own the skills library.

R2 T5 projects new and explicitly rewritten `skills.lock` rows to finite
installation reasons (including `task:<id>`) and typed analysis facts. Ordinary
reads preserve legacy bytes; terminal presentation strips controls and validates
the source, licence and date. Lock reads and rewrites have byte and line limits.
Relay state similarly retains finite reason/quota facts. Legacy prose remains a
local display value; launch prompts, arguments, clipboard content and URLs use
only the typed reason. Owned relay staging leftovers are inventoried, excluded
from Git and reaped only after ownership, schema, age and nonblocking-lock checks.

The display-label store records a bounded stat signature and compacted size when
compaction cannot make room. Repeated failed saves against the unchanged store
skip that work without rewriting it. Successful saves clear the full-store fact;
distinct labels are not discarded to make room. Store files must be
owned by the user, regular and single-link; directory permission rules are those
of the shared runtime-path checks (a group-writable directory is accepted only for
the user's private group, world-writable is always refused). Newly created
private stores keep mode 0600 and their directories keep mode 0700.

Accepted storage residual: **lock is cooperative; no CAS; no directory-fsync guarantee beyond the added fsync**.
Writers check pinned directory/file identities
and sync the pinned parent after replacement or creation, but this is not a
compare-and-swap transaction against another same-UID process bypassing the lock,
nor a broader filesystem or power-loss durability guarantee. Lock-free readers
may temporarily observe no usable state during a swap. Distinct-label pressure
can still fill the store until a separate retention decision. Bounded grapheme
clusters and invisible fillers can still spoof display without crossing the
structural storage boundary.

Later steps reuse the reserved EN/FR block and add exact `EN<TAB>FR` keys; the
final step adopts the standalone contract suite in the full runner, wires collector
admission and updates release/privacy disclosures. Passing the contract suite is contract evidence, not proof
that unimplemented checkpoint, provider, collector or scratch writers are safe.

## Export boundary notes (R2 T4)

Exports (`log --raw`, `--csv`, `report`, `stats`, `feedback`) read the project through the noncreating
policy/identity snapshot and project every row structurally by default, even under an existing legacy grant.
Reading never creates an identity, a policy or a file; a missing or invalid identity fails closed.

Grant semantics of `log --raw --legacy-excerpts`: the flag consumes an existing same-project grant, or a real,
guarded human confirmation. That confirmation is held in memory only and is bound to the project identity and
policy generation; it is never persisted just because a flag was given. Restrictions (`TASKS=0`, denied sources)
win at every emitted row. Only the five per-type approved bounded excerpt fields are kept, Unicode is
JSON-escaped.

Accepted limits, recorded rather than fixed:

- `log --raw -n 20000` costs about 6x the pre-R2 path (about 1.18 s): the structural projector and `JSON::PP`
  bound the throughput. Smaller windows stay within the old budget.
- `log --follow` detects a rewrite of already-consumed bytes through a transient digest of the consumed prefix;
  a growing rewrite confined to the middle of a very large file can be missed until the prefix changes. The digest
  is never persisted or exported.
- Report and stats keep local, human-readable project names and titles on the terminal; the explicit Markdown
  report carries only project and task IDs and approved figures.

## Integration notes (R2 T6)

- Admission is bound at the one launch point (`loomy_cli_check`, plus an earlier `loomy_cli_admit` in the two bridge
  scripts). The requester restricts task text (`LOOMY_JOURNAL_TASKS=0`); the launcher takes a transient election to prove
  a free slot, otherwise it reads the live LOCK record and the owner's claim. Only `admitted` proceeds; a collector that
  records task text, or that cannot attest (no claim, stale epoch, reused pid, other birth), stops the launch with exit 76.
  Requests that restrict nothing, projects without an existing identity and a disabled journal need no attestation and are
  never held: refusing an unrestricted launch because an older watch is open would break everyday use for no privacy gain.
- Long-lived owners (`loomy watch`) write the claim after winning the election and retire it through the content wrappers at
  release and drain. One-shot guards (collect once, migration, the reducer command line) never write a claim. Two direct
  releases remain by design, for guards that never wrote one (`live-state.pl --migrate`, `codex-native.pl` `end_call`).
- The structural namespace and the claim file are excluded at any depth under `.loomy` from the managed ignore block, the
  private companion's exclude data and its restore filter. Old objects stay in history; nothing on disk is deleted,
  chmodded or rewritten, and doctor and inventory remain read-only (asserted by manifests in `tests/content-r2-integration.sh`).

### Admission fixes (R2 T6 review)

- The helper is not spawned unless `LOOMY_JOURNAL_TASKS=0`; an admitted decision is cached per process (never exported or
  inherited). A restricted launch is attested whatever `LOOMY_JOURNAL` says; only the project's own policy (journal off, or no
  identity) yields an explicit `skip`. Every outcome is an explicit token; an empty, unknown, crashed or unreachable answer is a
  hold.
- Enclosing projects that have a `.loomy/logs` runtime are read (never elected) and must be at least as restrictive, because a
  collector's roots prefix-match nested folders. A hold is retried 3 times at 150 ms (transient election, one-shot collector,
  bootstrap); the final message names a watch only when a live collector exists that cannot attest.
- `loomy start` hands the restriction explicitly to the watch script and the inner lead (a running tmux server, iTerm and
  Terminal windows do not inherit it); app mode cannot, so it falls back to the terminal unless the project policy already
  keeps task text out.
- Residual, by design: admission is a point-in-time check. A collector started afterwards (`loomy tree`, a status-line
  collect, a watch opened later) can still read a restricted session's transcripts.

