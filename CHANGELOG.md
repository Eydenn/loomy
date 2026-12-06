# Changelog

Loomy stays at 0.x until the whole thing has been validated in real conditions. 1.0.0 will come after that validation.

## 0.17.13 — 2026-12-05

- Kept new agent activity responsive in the native `loomy watch` tree and live list by sending the bounded journal snapshot only when opening or updating the status or log view.
- Clipped only the visible recap rows in the interactive native tree and list, and reduced the cost of catching up on Claude transcripts by skipping unused per-line positions.
- Fixed `loomy report` and `loomy stats` refusing a fresh project: with no `.loomy/project-id`, or no journal yet (no `.loomy/logs`, or an empty one), they print the empty report and exit 0 again, as in 0.17.10, and write nothing. The project identity is only required by the exports (`loomy report --md`, `loomy report --all`, `loomy log --raw/--csv`) and whenever a journal exists; those keep refusing exactly as before.
- The "Read-only policy unavailable: missing or invalid project identity." refusal of `loomy report`, `stats` and `log` now exits 1 in every invalid-identity state (missing, empty, malformed, unsafe permissions, linked, unsafe `.loomy`) instead of a leaked system code (25, 60 or 255). Messages are unchanged.
- Fixed a doubled space after the folder name in the `loomy report` and `loomy stats` banners when the project has no name in its brief (`Report  proj  ·` is `Report  proj ·` again).
- When a delegation's private result cannot be kept because `.loomy/logs` is not ignored by Git, the bridge now says so once (`private result not kept … · run loomy doctor`) instead of dropping it silently; nothing else changes in what is kept. `loomy doctor` names the cause (no ignore rule, a `!` rule that re-includes `.loomy`, a `.loomy/.gitignore`, an intermediate `.gitignore`, or a linked `.gitignore`), and `loomy doctor --fix` now only writes Loomy's ignore block to `.gitignore`, then re-checks and says what is left to change.
- French messages for held or refused launches now use the same wording as the rest of Loomy (`suivi en direct`, informal form).

## 0.17.12 — 2026-12-02

- Native checkpoints and usage cursors now live in a new private folder, `.loomy/logs/structural-v1/`, and hold identities, cursors and approved local locators only (no task or title text). Older checkpoint files are read once and never rewritten. **Downgrading limit:** an older Loomy never reads that folder. After a downgrade it re-reads the cost cursors it knows (`.loomy/logs/usage.idx`, which this build no longer advances), so Claude Code transcripts already counted by this build are counted a second time in `loomy stats` and `loomy report`; upgrading again does not count anything twice. Native session cursors survive a downgrade and the next upgrade without duplicate events. Delete nothing: the old files stay valid for the older version.

- Every provider launch (lead start, Claude/Codex bridges, the local writer, detached spawns) now checks content admission before any provider side effect, label, receipt or scratch file. It only matters when you restrict task text (`LOOMY_JOURNAL_TASKS=0`): with no collector running, or a collector that is at least as restrictive, nothing changes. If a running `loomy watch` records task text without that restriction, or an older watch cannot confirm its setting, the launch stops with exit 76 and one clear line (`Launch refused` / `Launch held`): close the watch, then retry. A watch's recorded restriction is dropped the moment it releases or drains. Launches that restrict nothing are never held and never start the check. A launch that restricts task text also checks any enclosing project that has its own runtime, waits briefly for a collector that is only passing through, and stops (never proceeds) if the check itself fails. `loomy start` now passes the restriction to its watch and inner lead in every terminal mode; the desktop app cannot inherit it, so app mode falls back to the terminal. The check covers the moment of the launch only: a collector started afterwards (`loomy tree`, a status-line refresh, a watch opened later) can still read a restricted session's transcripts.
- Privacy exclusions now cover the structural checkpoint folder (`structural-v1`) and the collector claim file at any depth under `.loomy`, in the project index, the private-history companion and the restore filter. Existing files, history and permissions are left exactly as they are; `loomy doctor` and `loomy privacy inventory` stay read-only.

## 0.17.11 — 2026-12-01

- Fixed `loomy watch` exiting mid-frame with `bad array subscript` on macOS `/bin/bash` 3.2 when a title has accents or other non-ASCII text (the canvas measurement cache slot could go negative).
- Per-user folders (consent, private-history companion, caches, quarantine) are now only used under an absolute `XDG_*_HOME`, else `$HOME/.config`, `.cache` or `.local/state`; with neither, nothing is saved and `loomy doctor` names the variable to set. A relative `XDG_CONFIG_HOME` no longer makes Loomy read `./loomy/config` from a project.
- A private-history companion recorded under a relative `XDG_CONFIG_HOME` shows `Private history not verified`: run `loomy privacy adopt`.
- What may now refuse, and the fix: a base folder or `~/.config/loomy` that is not yours or is group or world writable (`chmod 700` it; Loomy tightens its own `loomy` level when it writes); a group-writable base whose group is not your private group named like you (`chmod g-w` it); a records file that is linked, not yours or too large (move it aside, then `loomy privacy adopt`). `~/.config/loomy` may be a link to a private dotfiles folder. `loomy doctor` names the folder.

## 0.17.10 — 2026-11-20

### One live collector per project

- Native Codex and Claude collection now has one owner per project. The owner is the first `loomy watch`, or a one-shot `loomy status`, `loomy tree`, direct adapter call, reducer or checkpoint migration for the length of that command. Ownership is a kernel lock on `.loomy/logs/collector.lock` plus a content-free record (`collector-owner-v1.json`: build, pid, host, boot, birth, epoch, state), local 0700/0600, never synced or exported. All worktrees of a project share one lock and one source set: a sibling worktree's agents are collected once, whichever worktree starts first, and unrelated directories are never widened in.
- Every other view is a follower: it reads the stored checkpoints and journal, writes nothing (no election, preparation, project ID, quarantine, pruning, rotation or cursor write) and shows the same agents, leases and labels as the owner. A watch follower says `Following another watch · q closes this view`; `q` closes only that view, and a follower promotes itself when the owner quits. `loomy log`, plain `loomy doctor` and the resume context never elect.
- Bounded drain: `q` on the owner publishes `draining`, lets the current batch finish and flush before its checkpoint, then releases the lock last. A watch exits within a few seconds even if the disk stalls (`Tracking did not finish saving · run loomy doctor`), the terminal is restored, and the lock is never stolen.
- The collector guard fences every write path (journal appends, checkpoints, quarantine, rotation, label and health stores, migration). A replaced lock, record or runtime directory stops writing instead of creating a second lock. Unsafe or unusable runtime files are named with their remedy in `loomy status`, `loomy tree` and `loomy doctor`, and left untouched. Unsupported (newer) checkpoint formats are shown once as `Newer checkpoints · showing stored data · update Loomy` and are never repaired or overwritten.
- The last unguarded entries now follow the rule too: `live-state.pl`'s reducer command line elects transiently (or follows read-only when an owner exists) and `live-state.pl --migrate` migrates only as owner (an owner holding the slot defers it). The project checkpoint-v2 migration runs under the same transient guard.

### Security

- **The private history companion is no longer trusted by location.** A plain `git clone` can ship a `.loomy/ai.git` directory (Git only refuses `.git` path components) with its own hooks, filters and config; Loomy used to drive it automatically (the `SessionEnd` backup, `loomy status`), so a hostile repository could run code on your machine and push your AI files to a remote of its choice. Loomy now records the real path and device/inode of every companion it creates in your user config (`~/.config/loomy/companions`, outside any project). A companion without a matching record, tracked by the project repository, a symlink or owned by someone else is refused for every automatic operation (`SessionEnd` sync, `loomy status`, `loomy doctor`, session context) with `Private history not verified · run loomy privacy adopt`, and nothing is run, committed or pushed.
- Trust is re-checked on every call, not once. The record also holds a random nonce (mirrored in a 0600 file inside the companion, so a reused inode is not trusted) and a digest of every remote `url` and `pushurl`; each use re-audits the config (cached per user while nothing it reads changes) and refuses operations in progress (`rebase-merge`, `rebase-apply`, `sequencer`, `MERGE_HEAD`, `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `BISECT_*`). A companion seen tracked by the project, or failing any audit after adoption, loses its record: after untracking it, trust only returns through `loomy privacy adopt`. The record is pruned when Loomy removes the companion (a failed restore) or finds it deleted; leaving private mode keeps it, since every use re-audits.
- `adopt` prints every fetch and push URL, asks for confirmation on a terminal (without one it refuses), refuses a `pushurl` that differs from `url`, and refuses local remotes unless they meet the local-remote rules below (relative, `./`, `../`, in-project and non-canonical paths stay refused and the refusal names the remedy); a companion made by an older Loomy with `privacy private --remote /local/path` is therefore adoptable after you confirm the URL. Loomy sets a local remote itself through `loomy privacy private --remote` or `restore`. Companion git calls use `GIT_ALLOW_PROTOCOL=https:ssh` (plus `file` for a recorded local remote), so a repository's `protocol.ext.allow` cannot re-enable `ext::`; filter drivers named in your global or system git config (git-lfs) are neutralised for them; the restore clone uses `--`.
- The audit also refuses legacy `remotes/` and `branches/` files (git reads them when the config has no remote), more than one `remote.origin.url`, any `pushurl` that differs from the url, remotes other than `origin` and remote names outside `[A-Za-z0-9._-]`; the adopt prompt shows only `origin` with control bytes escaped. Sync requires `remote.origin.url` in the companion config itself, and `file` joins the allowed transports only for a configured local url.
- **`loomy privacy adopt`** (user-run) verifies a companion Loomy did not create: its config is read without includes and only plain settings pass (core basics, `status.showUntrackedFiles`, `remote.<name>.url|pushurl|fetch|push|tagopt` with https, ssh, or, for adopt, outside-the-project absolute local or `file://` URLs, `branch.*`, `user.*`); hooks, filters, `core.hooksPath`, `core.fsmonitor`, pagers, aliases, signing, credentials, includes, `uploadpack`/`receivepack`, ssh commands, redirecting files and executable hooks are listed and refuse the adoption. **Upgrading:** if you already use the separate private repository, `loomy status`, `loomy doctor` and the session context show the note every time until you adopt (there is no once-only marker); run `loomy privacy adopt` (a companion created by Loomy passes) and backups resume. Until then nothing is synced automatically; manual `git` on `.loomy/ai.git` is unaffected.
- Local remotes (adopted ones and those Loomy records through `private --remote` or `restore`) must be the canonical absolute path (no symlink, `.`, `..` or trailing slash; `/proc` and `/dev` refused; `private --remote` and `restore` store the canonical form) of an existing folder you own that is a git directory by itself (HEAD, objects, refs; no `<p>/.git`, no sibling `<p>.git`, which git's local transport would try), and neither inside nor above the project, its repository top level, its common dir or any worktree. The record keeps the remote's uid and device/inode; on every use (outside the verdict cache, a few stats and no git spawn, about +8 ms when a local remote exists) the path is re-checked and compared, and a mismatch revokes trust until `loomy privacy adopt`. This closes a clone that points `origin` at `/proc/self/cwd/..` or a tracked symlink and ships its own `...git`/`m.git` with hooks.
- `loomy privacy adopt` also refuses an ssh or scp-like remote whose host is this machine (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, `0.0.0.0`, the host name or short host name), which would run a shipped repository's hooks through your own sshd; use the absolute local path instead. Remotes you record with `private --remote` are not affected.
- `loomy privacy adopt` waits at most 300 s for your answer; "no", an empty answer, end of input or the timeout end with `Not adopted · nothing changed` (no refusal is listed), and a refused local remote shows its escaped value.
- Private companion paths and messages: a local remote may contain spaces and valid non-control UTF-8 (`My Drive`, an accented folder), in a plain absolute path or a `file://` URL without `%` escapes; C0/C1 controls, bidi controls, invalid UTF-8, a leading dash and `::` stay refused, and network URLs stay printable ASCII. A record that fails when `loomy privacy private` or `restore` just created the companion removes that half-made `.loomy/ai.git` and prints the reason. The adopt prompt, the confirmation (`y`/`yes`, or `o`/`oui`, any case) and every refusal reason are translated; `loomy privacy --help` no longer cuts its last lines. The note for an unverified companion no longer claims Loomy did not create it. `~/.cache/loomy` and the verdict folder are created 0700 level by level (an existing folder is never changed).
- Every companion git call now runs with hooks off (`core.hooksPath=/dev/null`), no fsmonitor, no pager, no signature check, no lazy fetch, no system or global attributes, only https, ssh and local-file transports, and no optional index lock for `status`. Your own commit hooks no longer run on the companion's backup commits.
- `loomy_git` also removes inherited `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_COUNT`, `GIT_COMMON_DIR`, `GIT_NAMESPACE`, `GIT_EXEC_PATH`, `GIT_EXTERNAL_DIFF`, `GIT_SSH_COMMAND` and `GIT_PAGER`, and sets `log.showSignature=false` and `--no-pager`. The private companion's own calls keep `GIT_ASKPASS`/`SSH_ASKPASS` (the `SessionEnd` backup has no terminal and may need them for an HTTPS push) and your own `GIT_SSH_COMMAND`; a repository's `core.sshCommand` and askpass settings never pass the audit.
- `loomy doctor --fix` untracks history files with `update-index --force-remove -z` fed by `ls-files -z` (no work-tree read, so no clean filter can run).
- **Journal and runtime-file data can no longer run commands or drive the terminal (pre-0.17.10 bug).** `loomy status` split journal lines on `|` and evaluated the last field as arithmetic, so a shipped `events.jsonl` task such as `x|PATH[$(cmd)]` ran `cmd` (the same pattern existed in `loomy stats`, `loomy report` and the quota readers). Readers now use a separator the producer strips (US, 0x1f) or `|`-free fields, validate every number as 1 to 12 digits before any arithmetic (`ai_uint`, `ai_pid_ok`; pid must be above 1 before `kill -0`), and strip control characters (C0, DEL and UTF-8 C1) from phase, relay and state text. Journal events are also schema-checked where they are read (`scripts/lib/event-schema.pl`, in `ai_journal_canonical` and the live reducer's `journal_records`): identifiers (model, role, status, id...) that are not plain tokens become `?`, malformed timestamps are dropped, numbers are 1 to 12 digits or 0, and only free text may hold spaces. The event is always re-encoded from the checked hash (duplicate keys and nested objects cannot carry raw text past it), and the numeric rule is: digits only, at most 12, except `duration_s` and `cost_usd`, whose decimals are not capped (up to 20; Claude hooks write 10.1150000095367); an empty string stays empty and an invalid `resume_at` becomes empty, never 0. This closes the rows that mixed a model or a timestamp with numbers (the status model table, the bootstrap summary, the watch advisor line). `tests/journal-injection.sh` replays hostile journals, state and brief files through status, the watch status and tree views, tree, stats, log, report, statusline and context.

### Fixes

- Partial (blobless) clones work again: `loomy_git_user` (worktree add, install checkout, init) no longer disables lazy fetch, which they need to check out files; read-only probes still never fetch.
- Git 2.15 or newer is required (`--no-optional-locks`); `loomy doctor` warns on older Git. Lazy-fetch protection of probes is effective from Git 2.44.
- A provider that is out of credits ("out of credits", "insufficient credits", `insufficient_quota`, "exhausted your credits", "credit balance is too low", billing, HTTP 402) is no longer treated as a timed rate limit. The Codex and Claude bridges hand the role over once if the other provider can serve, otherwise exit 69 (not 75) with `outcome: "credits"` and no `resume_at`, and tell the user to add credits or switch provider/model. Real rate limits, 5-hour and weekly limits, and any message with an explicit reset time keep exit 75 and `resume_at`. Generated-project instructions document exit 69 next to exit 75.

### Diagnostics

- `loomy doctor` prints the owner facts (state, build, pid, boot, birth, epoch) or `No live tracking owner.`, and reports `.loomy/logs` files committed to Git, including a `collector-owner-v1.json` shipped with a clone (delete it, then reopen live tracking).
- Short, action-first watch footer notes: following, owner finishing its batch, older watch running (close it, reopen this one), storage not verified or changed, unfinished save, tracking unavailable, newer checkpoints. They fit 80 columns, never cut a word, and long remedies live in status and doctor. No new key.
- The leak barrier now also covers what runs after an election and the content policy. An owner that already holds the collector asks the barrier before every owner-record write (a refusal stops it like a fenced write; `release` then drops the lock without rewriting the record), and an election asks it, not the 30 s answer, before creating the lock. The policy writers (`privacy` changes, the first-use screen and the label store) refuse to create or rename anything in a tracked `.loomy/logs`; the policy and label refusals say `run loomy doctor --fix`. The policy reader treats a `content-policy.conf` in a tracked or unverifiable logs directory as absent: a clone could ship one, checked out private, that pre-granted private results, label sources and the first-use consent. While that lasts, `loomy privacy labels`, the status hint and `loomy doctor` say `Task history tracked by Git · run loomy doctor --fix` (doctor prints that the stored grants are ignored, not as active), and a label save names the cause before any "not granted"; the shell fast paths that read the policy file directly only run when the barrier allows.
- Barrier cache files hardened: a world-writable cache base is never used, and a group-writable one only when the group is the user's private group (see the private-group bullet below); otherwise the next per-user directory is tried; an owned `loomy` level created group-writable by `umask 002` is tightened to `0700`; markers are written through a private temp file and renamed (never opened for writing in place) and read without following links (regular file, ours, one link, never blocking on a FIFO); there is one tracked marker per project root (old per-key files are pruned), so the directory no longer grows with every index change. A directory that is not exactly `<root>/.loomy/logs` (empty root, case variant, relative root) is refused, and so is a non-absolute root in the tracked-runtime check. In a linked worktree whose `.loomy` is a symlink to the main checkout, the physical root (the main checkout) is judged on its own index as well as the worktree's, the ok and tracked verdicts are cached per user (the main index stat is part of the key), and a physical root that cannot be established is refused. `loomy audit` writes `skill-install.log` through a private temp file renamed into place, so a tracked or symlinked `skill-install.log` is never followed or truncated. A cache base that is refused falls back to `$XDG_RUNTIME_DIR`, then a user-owned private `$TMPDIR`, before the in-process memo. Cost of these checks (medians of 15 against the previous build): a hook journal write stays at about 50 ms, a one-shot `status` changes by 10 ms at most (two measurement rounds: +10 to +14 ms, then -10 to -26 ms, i.e. noise level). Only where no per-user directory is usable (a world-writable or shared-group `~/.cache` and no private `$XDG_RUNTIME_DIR` or `$TMPDIR`) is Git asked again at each hook (memoized 2 s per process).
- `loomy doctor --fix` no longer leaves the shipped files trusted: after untracking, every reported regular file (policy, labels, checkpoints, owner record, `gate-v1`; not the journal `events.jsonl` and its archives, which are your history and stay in place, untracked) is moved into `${XDG_STATE_HOME:-~/.local/state}/loomy/quarantine/<sha256 of the root>/<UTC time>/` (levels 0700, files 0600, `paths.txt` lists them), a tracked symlink is removed without being followed, and the line printed names that directory so logs committed by mistake can be recovered. The next session starts clean and asks the first-use consent again.
- Content policies are trusted only when this machine's Loomy wrote them (ADR-0012). Every write of `content-policy.conf` records its inode and content hash in `~/.config/loomy/policies/` (0700, outside the project); a policy without a matching record (shipped by a clone, tracked or not, a submodule checkout, a file left after `doctor --fix`, edited by hand) reads as absent: defaults, no grant, first-use consent pending. **Upgrading from 0.17.9 asks the first-use consent once more** (`loomy privacy labels`, the status hint and the first-use screen say "Earlier privacy choices are not recorded on this machine · choose again"; the screen starts from the safe defaults, never from the old file; a 0.17.9 policy has no record). A moved project is a new root and is asked again. The record binds device:inode and the content hash; every policy Loomy writes carries a random `record_nonce` line, so a byte-identical file on a reused inode cannot match, while sync tools, `touch` or a restore that keeps the inode do not re-ask. It is dropped with a quarantined policy and needs a private config folder; `doctor` names an unsafe one.
- The user-level folders (`~/.config/loomy/policies`, the barrier cache, the quarantine) now accept a group-writable base when the group is the user's private group (Debian and Ubuntu: umask 002, user-private groups, `~` folders often 0775): the user's primary group, no other member, and no other passwd entry with it as primary group. A shared group (macOS `staff`) or a world-writable folder is still refused. Cost (medians of 15, against the previous build, with a recorded policy): a hook journal write +1 to +2 ms (about 48 ms), a one-shot `status` +8 ms (about 330 to 345 ms).
- A submodule (gitlink) or a `.git` under `.loomy` or `.loomy/logs` is refused by the barrier, and `loomy doctor --fix` never untracks it while it is on disk: it says `<path> is a Git submodule · delete it, then run loomy doctor --fix` and exits non-zero. A tracked symlink standing for the journal (`events.jsonl`, `archive/*.jsonl`) is removed by the fix like any other link; only real journal files are kept in place. The generic history untrack no longer touches `.loomy/logs` (the fix owns it: when the quarantine fails nothing there is untracked and the failure line names the state folder), the session context line for delegations accepts only plain short role, model and status tokens from the journal, and the quarantine refuses a group or world writable state folder and creates its files from a pinned directory.

### Performance

- One-shot `status` and `tree` do less repeated work: one election and one poll per source per command, cheaper helper calls and journal/shard handling. The warm poll is about 5 ms cheaper and the 80 ms cold-poll budget is unchanged.
- Costs, measured against 0.17.9 on a small project (300 tracked files, no sources, medians of 15 runs, noise about 30 ms): the whole-index Git check adds about 10 to 25 ms per one-shot command (`status` 357 to 380 ms, `tree --once` 240 to 269 ms); `loomy doctor` stays within the noise (about 640 to 690 ms). A hook journal write (about 35 ms) and the `SessionStart` and prompt hooks change by about 2 ms (measured: write 47.5 to 49.2 ms, prompt 60.1 to 62.5 ms): the leak barrier below answers from a small private cache; only during the 2 s after the Git index changed does it ask Git (about +20 ms per write). An open watch that owns the collector uses about 0.5% of one core more than 0.17.9 when idle; the owner check itself costs about 0.03 ms per 100 ms tick, the rest of that difference was not isolated.

### Models

- GPT-6.2 Sol replaces GPT-6.1 Sol as the Codex top and mid model (validated by the local Codex model cache and a live `codex exec` probe; price is the published rate, equal to 6.1 Sol's; 6.1 Sol is now obsolete, with no fallback). GPT-6.2 Astra is validated as a premium, on-demand model: explicit use only (`--model`, expert override), never in an automatic chain, published price recorded ($8 / $40), and refused in `loomy config set chain.*`. A newer downloaded catalog now replaces the on-demand list (leading-dash lines ignored). GPT-6-Luna stays the fast model. Catalog dated 2026-11-18.

### Hardening

- Runtime state that is tracked in the repository (a clone can ship it) is refused: any tracked file that physically sits under `.loomy/logs` (checkpoints, shards, the migration marker, the owner record, the lock, whatever its name), and a tracked submodule (gitlink) or symlink standing for `.loomy` or `.loomy/logs`. Matching is by filesystem identity (device and inode of the first two path components, taken with `lstat`: a tracked symlink is never followed), not by spelling, so case and Unicode variants that macOS folds onto the same directory (`.Loomy/Logs`, `logſ`) are caught; while `.loomy/logs` does not exist yet, a second component that case-folds to `logs` counts too. Nothing is prepared, chmod-ed or trusted.
- The gate is a leak barrier at the single point every journal write passes through (the shared append and the journal lock in `live-state.pl`, plus the preparation), so hooks (`agent-start`, `agent-return`, `agent-failure`, `subagent`, `prompt`, `stop`, `start`), usage and the launch stream are all covered, and so are the small log writers (`skill-install.log`, `desktop-resume.*`, `watch-errors.log`): a clone that tracks `.loomy/logs/events.jsonl` never gets private events, locks or archives created where a later `git commit -a` would publish them. A tracked runtime means no journal write at all. Only a positive answer is cached in the project, in a private file (`.loomy/logs/gate-v1`) that holds a sha256 of the Git index stat, the resolved Git directory and the identity of `.loomy` and `.loomy/logs` (no path or inode in clear). A tracked or refused verdict writes nothing into the project (so a `gate-v1` shipped by a clone is never rewritten). Outside the project, in a per-user cache directory (`$XDG_CACHE_HOME/loomy/gate/`, else `~/.cache/loomy/gate/`, created with mode 0700 when absent under a home you own; a symlinked, foreign-owned or group/world-writable component disables it), a tracked verdict is cached in a file named by the same sha256 key (value `tracked`, so any change of the index or of the `.loomy` identity invalidates it) and a Git that cannot answer leaves a 30 s refusal marker named by the sha256 of the project root; hooks over a misconfigured project stay Git-free after the first check. Without a usable cache directory the answer is kept 2 s in the process and Git is asked again. It is never cached for an index changed in the last 2 s, while `.loomy/logs` does not exist yet, or when the Git directory is not a valid repository. A Git that cannot answer is a refusal (fail closed); journaling resumes up to 30 s after Git recovers (a `tracked` file disappears with the next index change).
- The same barrier now covers the elected collectors and every other writer in `.loomy/logs`: the native Codex and Claude pollers ask it at the start of every poll (before `idx.lock` or any journal byte), the non-blocking journal lock asks it, and `live-state.pl`'s reducer and the direct `codex-native.pl` and `claude-native.pl` command lines pass it as well, so a project that tracks `events.jsonl` is not written by an adapter call either; the check is made on the resolved runtime, so a worktree whose `.loomy` is an alias of a main project that tracks its logs creates no lock, owner record or checkpoint lock there. A watch that owns the collector asks at every poll (stats only on a cached answer): a file that becomes tracked while it runs (`git pull`, `git checkout`) stops all writes at the next poll, with the usual tracked-runtime note in `loomy status`; an answer that needed Git is kept 2 s in the process, so the stop can take up to 2 s after the index changes. The label store `display-context-v1.jsonl` (`loomy privacy label`, `loomy memory label`) goes through the barrier too, and nothing is created in the directory when it is tracked. The first direct adapter call after a Git index change may run one `git ls-files`; later calls stay Git-free.
- `status`, `tree`, the watch footer and `loomy doctor` say so. The remedy is always `loomy doctor --fix`, then reopen (never `git rm --cached`: that would leave a shipped file in place and trusted); it moves the shipped files into a per-user quarantine (below) and removes from the index only the entries the gate itself reported (the exact index paths, read from stdin by `git update-index --force-remove`, never through a shell, as literal pathspecs; no work-tree read, no clean filter, no descendant removal; staged-and-modified entries included), prints how many it removed and is idempotent. Deleting the file does not clear the Git index. `loomy doctor` says `Git is not answering` or `Git cannot read this index` with the action instead of a raw code.
- The index is read once with a hardened `git ls-files` (no fsmonitor, no hooks, `GIT_*` cleared, then `GIT_NO_LAZY_FETCH=1`: a hostile partial clone cannot make it contact a remote) with no cap on the number of tracked files, and the read, including the identity stats, is bounded by a 2 s timeout. The check fails closed: a Git that times out, exits with an error (corrupt or unknown-version index, dubious ownership) or is missing gives `Storage not verified · run loomy doctor`. A tree with no `.git` above it is not a repository and is accepted. File mode is not a criterion, so older 0644 logs still upgrade. The election answer is reused for 30 s (a clock that moves backwards keeps it until the clock catches up), so while Git is unresponsive a following watch can freeze for up to 2 s every 30 s; a watch that already owns the collector asks again only when it re-elects. The direct adapter command lines and `live-state.pl --migrate` apply the check too (see above).
- `--model` and `chain.<family>.<tier>` values containing glob characters (`*`, `gpt-6.2-*`) are refused: chain validation no longer expands them against file names, and the bridge check accepts only a plain model id.
- A v2 checkpoint (primary or backup) is read only up to its 2 MiB writer cap plus a small slack, so a crafted manifest costs a stat instead of hundreds of MB per follower. Only a legacy v1 index being migrated may be larger (up to 32 MiB).
- Internal Git calls for the project identity also disable fsmonitor and hooks. A run of more than 65,000 JSON escapes in a checkpoint no longer raises a Perl warning that the watch sampler would report as an internal error.
- Every Git spawn of Loomy (status line, `loomy status`, hooks, context, review, assessment, worktrees, delegation bridges) now goes through one shell chokepoint, `loomy_git` (`scripts/lib/models.sh`): no fsmonitor, no repository hooks, no lazy fetch of promisor objects (`GIT_NO_LAZY_FETCH=1`) and no optional index lock, so a hostile repository config cannot run a command when Loomy inspects it. Commands that create commits, branches, checkouts or worktrees for you (`loomy init`, `loomy worktrees`, the private companion repository, `loomy update` of a Git install) use `loomy_git_user`: your own hooks still run, only fsmonitor and lazy fetch are disabled. No extra process and no output change. `tests/git-chokepoint.sh` fails on any raw `git` spawn in `bin/` or `scripts/` outside the helpers and the already hardened Perl spawners, and proves with a marker-writing `core.fsmonitor`, hooks and a promisor remote that `status`, `tree --once` and the bridges run nothing.

### Internal (no behaviour change)

- Groundwork for a later content release is included and changes nothing today: read-only policy and identity snapshots (`policy_snapshot`, export policy snapshot), automatic skill matching moved from awk to Perl, a contract test, and ADR-0010.

### Upgrade note

- If your repository already tracks files under `.loomy/logs` (checkpoints, markers, an owner record), live tracking now refuses them until they leave the index: run `loomy doctor --fix`, commit, then reopen. `loomy doctor` lists them. Runtime files belong outside Git; Loomy ignores `.loomy/logs` by default.

### Adoption and rollback

- Updating files never updates a running process. Older Loomy versions (0.17.9 and earlier) do not take the lock, and nothing can stop them from collecting on the same project. Before upgrading or rolling back: close every open `loomy watch` with `q`, wait for the drain, switch versions, reopen. Tested pairs, under quiescence, with the real 0.17.9 build when the repository history has it: 0.17.9 -> 0.17.10 -> 0.17.9 -> 0.17.10 over one store (each source journaled once, no duplicate native key, and each build reads the checkpoints and journal the other wrote). An old watch left running beside a new one is not fenced and not supported: both keep running, the new owner is undisturbed, and the old one keeps writing under its own cursors. If an owner cannot drain, keep using the stored data and quit it rather than starting a second collector.

### Known limits

- Same-user processes from older builds, copied scripts or relays with an explicit old `LOOMY_HOME` are not prevented from writing. Network filesystems and cross-host sharing are not coordinated, and PID facts are display only (never used to signal or steal). No daemon, no new watch shortcut, no new journal type. Hook accounting is unchanged: the abrupt-crash window of hook costs is a separate audit.
- Tracked-runtime check: only the innermost repository is checked (an outer repository above a nested one is your own setup); an index of about 1.5 million entries or more cannot be read within 2 s and shows `Storage not verified`; an index changed in the last 2 s makes the next journal writes ask Git instead of the cache.
- Unchanged: watch display, keys and README captures. Native hook registration is still unavailable.

## 0.17.9 — 2026-11-11

### Hook registration repair

- Claude Code and Codex hook registrations are read and written by one shared engine (`scripts/lib/hooks.pl`). It recognizes every historical Loomy hook form exactly, converts those to the current shell form, and keeps your own custom entries (hooks, matchers, status line), their values and the file mode. A file that needs a change is re-serialized with the same encoding as 0.17.8 (sorted keys, 2-space indent); an unchanged file is not rewritten. Settings are replaced atomically with no-follow checks and refused when they changed meanwhile; invalid or unsafe files are left untouched.
- New `loomy hooks status`: read-only, per provider and event, whether anything needs action. `loomy hooks repair` fills missing bindings; `loomy hooks repair --shell` restores recognized shell bindings, which is the supported way to revert before using an older Loomy. It reports changed, unchanged, custom, ambiguous or failed per file, never echoes your own commands, and changes no other project file. Rollback procedure: [README](README.md#kept-up-to-date-by-itself).
- Repair is scoped: it acts only inside a Loomy project (`.loomy/` present) and only for the providers the project uses. `loomy init` and `loomy init --update` still write both providers, as before, because they are explicit actions. Automatic project repair, `loomy hooks repair`, `--shell` and `loomy doctor` follow the provider-in-use rule.
- `loomy doctor` names the provider, event and missing or conflicting registration, and suggests `loomy hooks repair`. The status line is chained with a bounded, nested-safe wrapper (marker and process group) so a custom status line still runs once.
- `loomy help hooks` and `docs/COMMANDS.md` document the command.
- `loomy doctor` now checks `UserPromptSubmit` and the three tool-use events in every mode (it required the prompt hook only in ORCHESTRATED mode before). `doctor --fix` reports a hook repair in its usual "project completed" output and prints no stale gap after a successful repair.
- Session start repairs both providers in a single helper process and detects the routing once (median overhead measured against 0.17.8: about +6 ms with `.codex`, about +18 ms in a Claude-only project). Once a role is routed to Codex, the repair creates `.codex/hooks.json`, which can happen later in an existing project (it depends on tool detection); Codex then asks you to approve the hooks.
- A newly created `.claude/` or `.codex/` is created 0755 as in 0.17.8; existing settings files keep their mode and a new one is created 0644.
- The user's own status line is read from `CLAUDE_CONFIG_DIR`, falling back to `~/.claude`.

### Not in this release

- No native hook registration: it stays unavailable (`loomy hooks --native` says so), and no latency or native handler claim is made. This release only establishes the shell-form repair that a later native step must build on.
- Unchanged: watch display, keys and captures.

## 0.17.8 — 2026-11-11

### Changed defaults

- Future journal writes and fresh rotation snapshots use an allowlisted structural schema, on existing installations too. Task excerpts, prompt text, results and changed-file paths are excluded from that schema; existing journals and archives are not rewritten. `loomy privacy content legacy-excerpts` is a separate, explicit project choice for bounded compatibility fields.
- A one-time human terminal prompt per project offers task labels and private results, each with **Yes** as the default answer. Both stay off until the human answers; unattended or managed runs cannot grant them, and an explicit decline is remembered. When upgrading from 0.17.6, the old updater cannot show the new prompt: use the first interactive `loomy init` or `loomy watch` after updating; status shows the command hint meanwhile.
- Display labels live separately from the journal. `loomy privacy labels recommended` grants the six supported sources; `loomy privacy label --id ID TEXT` sets a human label, and bridge `--task-label TEXT` consumes the previously granted `explicit-lead` source. Labels are bounded to 96 graphemes / 384 UTF-8 bytes, Codex components to 40 ASCII characters each, and the label store to 1 MiB.
- Watch tree/list, diagram, status, session logs, pretty/follow logs and recap resolve authorized labels, then role missions, then an unavailable state. Existing journal titles remain readable. Labels can contain sensitive text even though their references in structural events do not contain the title.
- Automatic delegation memory now writes structural receipts in `.loomy/memory/receipts-v1/`. Full tasks/results require the separate `loomy privacy results on` choice and live in `.loomy/memory/private-results-v1/`, with private creation permissions (0700 directories, 0600 files). Limits: 200 records, 1 MiB per record, 16 MiB total and 30 days, enforced when capturing a result with bounded active/paused pins; a capture that cannot fit is visibly refused. Historical `.loomy/memory/delegations/` files stay unchanged and are listed separately as older sensitive results.
- `loomy memory show [N]` shows receipt facts and any authorized private result. Turning results off stops new capture and preserves earlier records. `memory=off` controls context injection; `LOOMY_JOURNAL_TASKS=0` vetoes automatic label, excerpt and full task/result capture even with prior grants. `LOOMY_JOURNAL=0` keeps its journal/collector-off meaning.
- A validated structured resume descriptor replaces the stored executable `Resume:` command. Exit 75 remains a pause with `resume_at`: after the reset, the lead relaunches the same task/options from its live context or an authorized saved record. Without either, Loomy reports **original task required to resume**; a receipt alone cannot reconstruct the task. Review partial file changes before retrying.

### Diagnostics and fixes

- `loomy privacy inventory [--root DIR] [--json] [--paths] [--git-history] [--host]` inventories known storage using metadata only, with local Git history and host candidates requested separately. It does not inspect bodies, repair files, sync, delete or contact remotes; incomplete coverage is reported.
- Feedback staging uses allowlisted context and the last 15 projected events instead of copying the brief or whole journal. Runtime journals, labels, receipts and private results are excluded from the project and companion indexes and filtered from companion restore; previous Git history is preserved. Doctor reports policy health and a full label store.
- Fix: Claude native polling retries on the next watch tick when the journal lock is busy, instead of stalling behind the failed-poll delay.

### Privacy boundaries in this release

- Release 1 still has content sinks: native checkpoints/backups/shards and usage cursors; bridge temporary output spools and other execution/viewer temporary files; desktop-resume and skill-install logs; original journal bytes from `loomy log --raw`; task/project titles in explicit `loomy report --md` exports; tasks passed in bridge/provider argv and environment (a handover task in the next bridge's argv; `LOOMY_RESUME_DESCRIPTOR` with its why and task label in the bridge environment, removed before the provider starts); repair logs in `~/.config/loomy/logs/repair-*.log`; and the text that `loomy task` writes to `.loomy/skills.lock` with the automatic skills policy: the task title (`task #N: TITLE`) and the reason/analysis text. `.loomy/skills.lock` is versioned and pushed until a later release. Label/result stores, explicit task/review/audit documents, terminal output, legacy files and provider transcripts can also contain sensitive text. Raw/export and checkpoint/scratch changes belong to a later release.
- No historical purge or Git history rewrite is performed. Private permissions and Git exclusions provide neither encryption nor secure erasure. The human terminal guard covers supported command/managed contexts; agents running as the same OS user can still edit files. It is not an OS security boundary.

## 0.17.7 — 2026-11-11
Security hotfix; no other changes.

### Security
- Fix a command-execution flaw in skills handling. Before 0.17.7, a versioned `.loomy/skills.lock` with a crafted source field was expanded indirectly by the shell (`_sk_fetch`), so any loomy command run inside a freshly cloned malicious repository could execute arbitrary commands.
- Source names are now allowlisted (`anthropic`, `openai`); lock rows are validated and bound to the catalog; `.gitignore` updates use an exclusive temporary file; control characters are stripped from lock output.

### Advisory
- Affected: 0.17.6 and earlier. Upgrade now.
- If you ran any loomy command inside a repository you did not trust (cloned from someone else), check that repository's `.loomy/skills.lock` for a source other than `anthropic` or `openai`. If one is present, treat that machine as possibly compromised.

## 0.17.6 — 2026-10-20
- `loomy stats`, `loomy log` and `loomy status` now flag reviewer and security answers that report no findings without a `TRIED` section ("review without TRIED"); the answer's own status is never rewritten, and older journals still display as before. Empty findings are recognised in their common forms (`None.`, `No findings`, `aucun`, bold field names).
- The Dead ends reminder is no longer repeated at every session start when `AGENTS.md` / `CLAUDE.md` already carry the rule; the latest dead ends themselves are still shown.
- A delegation never stops before writing its journal line, even if the optional review metadata cannot be computed.
- Fix: an install from a git worktree is recognised as a git install (`loomy version --all`, `loomy update`).

## 0.17.5 — 2026-10-20
- Reviewer and security results now add a short `TRIED` section (what was attacked, at most 8 lines) when they find no defect; the lead treats an empty `FINDINGS` without `TRIED` as an incomplete review (`partial`). Works with Claude alone, Codex alone and hybrid setups.
- Add a shared "Dead ends" ledger to `.loomy/memory/STATE.md`: one line per rejected approach, never retried without a new reason. It is shown at session start for Claude and Codex and carried across handovers. Older entries are archived to `.loomy/memory/DEAD-ENDS.md` (the latest three are always kept); reading never creates `STATE.md`.
- Data & analysis projects get a managed rule in `AGENTS.md` / `CLAUDE.md`: figures only from executed, versioned code (script and saved output cited), time-split held-out validation for temporal data, and the validator is never the proposer.
- Fix: the native-lifecycle and Claude replay test fixtures follow the current time instead of fixed dates, so they no longer age out.

## 0.17.4 — 2026-10-15
- Add a shared shell/next test entrypoint selector with named skips for an unavailable next core, private XDG state and disposable dispatch accounting; preserve existing assertions and provider guards.
- Make `route codex-profiles` advice version-aware: legacy TOML only before Codex 0.134; current or unknown versions get explicit per-call model/effort commands, without editing user configuration.
- Isolate headless Claude delegations by default: the bridge runs `claude -p` with an explicit empty MCP set, no setting sources and hooks disabled, so a project's `.mcp.json` servers and project hooks no longer start inside delegated runs (verified on Claude Code 2.1.296 with subscription auth). `LOOMY_CLAUDE_ISOLATION=off` restores the previous behaviour; `bare` is kept as an internal candidate only (it breaks subscription auth).
- Audit upstream CLI flags and stop adding unsupported `--model` to Claude Desktop resume handovers. Keep statusLine event-driven; the optional upstream `refreshInterval` is not implemented.
- Add hermetic version-boundary and bridge isolation argv tests, including quota-write sandbox settings and invalid-mode refusal.

## 0.17.3 — 2026-10-14
- README captures: the top image is again the animated agent-tree diagram (roles, tools, models, efforts; key t) and the list view stays folded in `<details>`. `tools/capture-watch.sh` returns to the journal-based demo (tree = `LOOMY_TREE=diagram`, live = list) that 0.17.1 had replaced by a native-session fixture, which made the "tree" image look like the list; the fixture `capture-native.pl` is removed. The four SVGs are regenerated with the current renderer and the captions restored in both READMEs
- Restore colours in the native list and tree rows (any project with native Claude or Codex sessions): rail and branch glyphs, state words by outcome (running yellow, done green, failed red, interrupted dim red, partial/blocked/lost yellow, idle and stale dim), model names, elapsed times, the "+N finished/earlier" folds and the running summary were printed without a single colour sequence. Colour is applied after layout, so widths and clipping are unchanged and `NO_COLOR` output is byte-identical
- Add `tests/fixtures/native-colour.exp` (run by `tests/codex-native.sh`): a real PTY watch without `NO_COLOR` or `LOOMY_FORCE_COLOR` must show coloured running, interrupted, partial and idle rows in the tree list and the live list

## 0.17.2 — 2026-10-14
- Always show the last 40 output lines of a failing test command in CI. Measure S5 reducer/render work in CPU time and scale test-only timing budgets with `LOOMY_TEST_TIME_SCALE` (1 locally, 3 in Linux CI), retaining structural checks, workloads and soak durations; timing failures report the measurement and budget.
- Fix the Linux CI: the interrupted-delegation tests signalled a watchdog wrapper subshell instead of the bridge (the `bash`/`perl` test functions run the watchdog), so the bridge and its CLI processes were orphaned; they now start the bridge with `command bash`/`command perl` and signal it directly
- Fix the provider-availability quota-age test on Linux: `stat -f %m` succeeds on GNU stat (filesystem status), so GNU `stat -c %Y` is tried first and BSD `stat -f %m` second
- Keep running agents on screen: when the live block does not fit the viewport, recently ended rows now fold first (oldest ended first, across every live group) into each group's "+N earlier" line, before any group is compacted; the 30-minute rule still applies when space allows. A row folded to fit is listed once, in the recap, never also in the live block
- Make the watch scale with the history: the bounded status/log batches (800 rows per second) no longer split every row in Bash (rows are collected in an array and joined once), and native agent/turn updates search the recent rows first and stop at the first match. Event-to-screen latency in the 40-trial replay stays under the one-second budget
- Make the two-minute PTY replay run on Linux and on the Mac: Expect starts tmux with an explicit `TERM` and a sized PTY (80x24 without a controlling terminal), the Claude transcripts are written under the project slug directory Claude uses, the startup wait accepts the 8-character session key, a flag inside a single braced Expect block is passed unbraced, and once the live list is on completion means "nothing running" within 1.5 s (the list moves finished agents into the scrolling recap, rebuilt on every frame). The test guard now exposes tmux (a private symlink, Homebrew included) so tmux/PTY tests no longer skip on the Mac
- Add `tests/fold-fit.sh`: four live groups, ended rows older than the running ones, several viewport heights (running rows visible, live block within the viewport, oldest folded first, no duplicate between live block and recap)

## 0.17.1 — 2026-10-14
- A Codex turn that finished while no watch was running ends with its real state and time (its terminal record is found in the rollout), and a one-time repair corrects the turns older builds had ended as "unknown".
- Discover Codex multi-agent v2 sessions through project cwd or runtime workspace roots, retain explicit parent nesting, and show nickname, role and path slug. Read paginated child lifecycle evidence from bounded head/tail slices; explicit completions show done or interrupted with their source end time. Fresh writes keep long-lived, old-date leads live without replaying their entire rollout; v1 completion semantics remain unchanged.
- Accelerate native checkpoint JSON with optional system JSON::XS, retaining JSON::PP fallback and compatible booleans. Skip identical snapshot/backup writes while retaining shard validation, cleanup, atomic 0600 changed writes, v2 bounds and recovery. Report N3 one-shot CPU stages without changing the 80 ms gate; the complete cold check still exceeds the 50 ms target.
- Cache legacy watch aggregates in the persistent sampler and share the loaded status/tree renderers: no full script launch or journal-history parsing on a frame. Decode unchanged native rows once and reuse title-only layout/ordering work; enforce <120 ms changed lists and <150 ms complete draw rebuilds.
- Fold ended agents in the watch recap to their row and last turn, retaining the turn count. Show failed/interrupted/partial outcome glyphs on agent rows and fit long task titles at sentence/word boundaries while preserving the state label.
- Add a regression for the classic tree's single-turn outcome glyph and singular label.
- Keep the watch responsive under load: the cached legacy frame never paints from the screen paginator, sampler dedup memory is bounded, aggregates are re-sent only when one changed, the pretty log/session text is built lazily for the status and log views, and a running native turn keeps the native activity block. A bare file mtime no longer reopens a closed session, and an open turn of a dead owner is interrupted consistently.
- Generate README watch captures from a structural native fixture with live grouping, running-first order, folded history, and recap.

## 0.17.0 — 2026-10-14

### Breaking
- Route only catalog-validated chains: remove `gpt-6-astra`, `gpt-6-sol`, `claude-sonnet-5` and `claude-haiku-4-5` from built-in routing. Validate `chain.*` and `model.*` overrides against the current catalog; `models_mode` supports `latest` only. `loomy models --thrifty` is removed (exit 2); budget profiles still control effort.
- Treat provider saturation as provider-wide: hand over once to the other provider, preserving requested metadata, or pause with exit 75 and `resume_at` when neither can serve. Never silently retry a weaker sibling model. Rejected-model (`ko`) evidence expires after one hour; doctor reports each provider's availability verdict.

### Release review
- `loomy worktrees` works in versioned Loomy projects: each worktree keeps its own `.loomy` checkout and shares only `.loomy/logs` with the main project, so delegations launched there stay visible in the main `loomy watch`. It refuses only when `.loomy/logs` itself is tracked.
- Journal lines always start with `ts` and `type`; `--model opus|sonnet|haiku` aliases accepted again; LM Studio runs log their local cost fields; an interrupted bridge waits for its worker to stop the CLI before forcing it (no CLI left alive).
- Preserve identical native activity across same-second owner close/reopen boundaries. Give every launch caller a shared pause/invalid-model diagnostic; a missing model in Codex's local cache warns without blocking a validated launch.
- Scope `--only` markers to the owner PID and process birth time, export them to its descendants and preserve other live sessions. Desktop Claude resume ignores print delegates and recognizes interactive npm/node processes.
- Record the real owned child PID on Bash 3.2, pass explicit provider names to version/probe helpers and skip upcoming probes during provider pauses. Upcoming probes remain bounded, tool-free/read-only and cannot promote routing candidates.
- Resolve symlinked project roots before checking diagnostic paths, retain the newest two damaged checkpoints and report their count/bytes in doctor. Keep specific guard/macOS opener refusals in the watch footer.
- Isolate all test PATHs/provider homes, allow at most three seconds for PTY supervisor teardown, retain provider-wide failover assertions and restrict push CI to `main`.

### Fixed
- Keep watch alive on collector/reducer exceptions and controller ERR, with a footer warning and content-free 0600 diagnostics bounded to 64 KiB; journaling opt-out also stops diagnostic writes. Doctor reports recent errors, source symlinks and journal/checkpoint overflow.
- Cache Codex quota source discovery independently for 15 seconds. Retain all-date rollout coverage, queue only new/replaced metadata candidates, prioritize changed dates over initial backlog, and show pending inventory. Watch-owned snapshot helpers do not collect sources again; status/log timer frames reuse their last body.
- Cache native watch row inputs, ownership indices, state counts and viewport lines across timer frames; join captured lines once per frame; refit duration-width changes without re-decoding wire rows or spawning per-row helpers. The 100-agent fixture now checks the complete warm frame below 150 ms and byte-identical cache/rebuild output. Legacy hook-only diagram and changed status/log history paths remain an open S5 integration gate.
- Index changed native frames with collision-checked ownership buckets and shared decoded columns; sort newest starts only when needed. The 50,000-event fixture checks complete changed frames below 200 ms (153 ms tree, 183 ms list).
- Measure one-shot Claude replay CPU with the fresh child's high-resolution process clock instead of rounded reaped-child ticks, retaining the 80 ms/poll budget and structural assertions.
- Add a 10,000-source / 50,000-event performance fixture, a strict two-minute structural PTY replay and an idle CPU test; Linux CI explicitly enables PTY checks. Real PTY/Mac validation remains open.
- Test suites isolate temporary files and tmux servers, stub desktop launchers, reject real AI binaries, and fail on leaked processes; disabled watch journaling creates no logs directory.
- Claude live tracking combines project hooks with local incremental transcript fallback, keeps concurrent lead sessions separate, and reconciles foreground/background Agent identities and out-of-order stops without duplicate live rows or costs. Missing explicit terminal evidence stays unconfirmed; hookless native costs stay unknown.
- Native Codex test fixtures keep the seed's clock and rollout path across UTC midnight. The targeted `Native Codex` section isolates inherited UI language and allows an explicit sandbox-only PTY skip; Mac runs still include the terminal check by default.
- Native watch, defects seen on real long-lived data: a stale or unassigned pre-schema bridge turn whose launcher is gone (or older than a day) now ends interrupted instead of running forever; stale sessions with nothing running appear only in the recap, and empty ones not at all; the recap repeats a group heading marked `recap` instead of a second identical live group; group headings drop lease jargon (`live` or `stale` plus the age since the last activity); the routing legend names each family once and folds aliases into model ids and is absent for stale groups; turn rows use the legend glyph that matches the outcome (`■ blocked`, `△ partial`) and never add a meaningless `unknown`; singular `1 turn`. Regression fixtures in `tests/watch-real-data.sh`; a Claude task-notification shows the agent done within one second (`tests/claude-live.sh`). A Claude child silent for longer than its 15 minute lease is shown as `! lost` with the time since its last evidence (never `unknown` or running); the classic native state says `1 turn` and carries the outcome glyph. The live block of a live group lists running agents first, then agents ended within 30 minutes (newest first); older and lost agents fold into one `+N earlier · M lost` line and appear only in the recap, newest first.

### W2/W3 — desktop resume and session-only routing
- Watch `o` and `loomy start --app` reopen the latest local Codex project thread or Claude session (Claude CLI ≥ 2.1.285), with the existing prefilled new-session fallback and an explicit refusal for busy Claude sessions.
- Terminal `loomy start --lead codex|claude --only` routes all roles to one validated tool chain without editing the brief or copying the project; watch/route display the choice, and exit, `--lead auto` or a dead owner clears it.
- Start launch paths use the shared CLI launch API; desktop `--only` remains refused pending a session lifetime owner.

### Checkpoint and journal policy

- Bound native v2 checkpoints and source shards; migrate large v1 indices without
  dropping active cursors, preserve valid backups, and save only changed state atomically.
- Recover journal appends before source replay across monthly/8 MiB rotation; carry open
  structural snapshots without usage, bound incremental/display reads and recap detail.
- Fix Round 4 G2/G3/G4/G6: Claude child-owned leases, large-result replay prefilter,
  semantic activity deduplication and five-second failed-poll backoff; add growth regressions.

### Parallel requests and coherence

- Audit cross review selects the other available model family; pretty logs hide agent alias metadata and round durations. Feedback triage defaults to Haiku 5.5.
- Managed orchestration and EN/FR templates describe parallel disjoint subtasks, native roles of the lead family, and parallel review/security/docs without changing efforts. Routing displays the native Codex invocation hint.
- Worktrees share the main project's `.loomy`; `--count N` creates numbered independent subtasks while preserving the default Codex/Claude pair.
- Stats report completed request elapsed time (including Codex rollout user turns) and worker-time / active-wall-time parallelism; native costs stay unknown.
- Row allocation preserves state/outcome and elapsed before optional task/model/bar detail. Native watch fixture cleans up on Tcl exceptions; UTC fixture clock and `partial` assertion were already protected.
- Dictionary checks build in private test space; missing-translation checks include single quotes (`waiting`). Retired pin examples use a validated current model; project-repair documentation lists the actual opening commands. Cloudflare audit installation is documented as a separate exception to the managed skill catalog. Removed two unused functions after caller search.
- Configure `max_parallel` (default 4) with `loomy config set max_parallel N`; prompt reminders require independent parallel splits and waiting for all results. Optional audit installer arrays tolerate Bash 3.2 empty expansion.

### Single launch point

- Centralize provider execution, test guards, bounded probes and bridge lifecycle
  writes; preserve provider handover/pause and usage metadata.
- Link ephemeral Codex threads/native spawn IDs and explicit Claude session IDs to
  their bridge attempts without guessing by role, cwd or time.
- Prefer final provider failure messages over retry noise, classify plain stderr
  refusals, parse dated/relative reset messages, and warn on doctor probe timeouts.
- All provider starts, including terminal/app resume and LM Studio, use the launch boundary. Local user-owned models get the guard and lifecycle journal without cloud quota/catalog validation; app openers are guarded and recorded separately.
- The reducer consumes explicit bridge session/parent/attempt links in both tree and live views, preserving nested ownership without merging concurrent same-role bridges.
- Damaged primary/backup checkpoints are preserved and rebuilt from journal segments in bounded polls. Source replay retains fences and terminal/usage counts.
- Read-only collection does not rotate the journal; consumed offsets never skip hooks arriving during collection. Hook-only projects keep request/model grouping and the legacy recap.

## 0.16.2 — 2026-10-13

### Fixed
- Native Codex agents are tracked alongside bridge delegations and native Claude agents in the live views. Local lifecycle evidence is scoped to the current project and parent session; repeated turns are distinct, and missing evidence is not treated as successful completion. No agent conversation or tool arguments are copied into the journal.
- Repeated starts for an unchanged live session after compaction retain the original native-agent ownership and visible task history.
- The tree uses wider padded lead and role boxes, wraps long native-agent names, and keeps text inside its borders across terminal sizes.
- The main Codex session's observed model and effort are recovered locally and refreshed from its contexts rather than displayed as a bare question mark or inferred from planned routing.
- Watch opener tests simulate macOS only within their fixtures; separate Linux checks retain native platform behavior and do not attempt desktop app commands.
- Slow watch rendering no longer replays stale timer records ahead of navigation. Pending changes are retained, keys keep their order and quit is handled before another expensive frame.
- Native responses without a qualified result use neutral received/unconfirmed labels rather than ambiguous unknown states. The integrated tree journal retains task identity and the latest useful observed activity without inventing heartbeats.
- Only the pending-role number is emphasized in the tree's return-to-lead box, with English/French alignment preserved.

### Clarified
- Task phases are lead-maintained metadata, not inferred progress. A completed agent turn is not acceptance of its assignment or approval of a release.

## 0.16.1 — 2026-10-10

### Changed
- **`loomy watch` opens on the agent tree** when the terminal is wide enough (the tree's own list form otherwise; the compact side pane of `loomy start` keeps the live list). `t` switches tree and status, `a` opens the live list, `v` switches diagram and list in the tree (request and model grouping in the live list); the choice is remembered (`loomy config set watch_view tree|list`).
- The status line marks a manual lead relay: `⇄ codex (manual)`.
- Faster: the routing library no longer starts a subprocess to upper-case names (sourcing it went from about 24 ms to 8 ms), and the project relays are set up without one `basename` per relay. Tests wait for `tmux` by polling instead of fixed pauses.

### Fixed
- **Regressions of the live view (0.15.1 to 0.16.0)**: every key is back and listed in the footer for the current view (`q`, `l`, `t`, `a`, `v`, `c`, `s`, `o`, ↑↓ to scroll); the agent tree is in colour again (`NO_COLOR` still turns colours off).
- **`o` (open the orchestrator)** no longer blocks: it used to scan the whole Codex session history first. It opens the current lead (an active relay's acting tool, else the brief's) and ignores a stale `AI_ROUTE_ENV` left in a `tmux` server, which could turn it into a bogus relay towards that tool.

## 0.16.0 — 2026-10-10

### Added

- **Manual lead switch**: `loomy start --lead codex|claude` starts the selected tool as a temporary lead when it differs from the brief's master, without changing the brief. The relay is marked manual and shown as `(manual)`; the master having room does not trigger an automatic return, while automatic quota relay still protects the acting lead. `--lead <master>` or `--lead auto` gives the lead back. This replaces `AI_ROUTE_ENV` for manually selecting the lead.

### Fixed

- A bridge stopped by Ctrl+C or a signal (`INT`, `TERM`, `HUP`) now writes its final journal event as `interrupted` and stops its whole process group (the CLI and what it started; forced after 5 s if a process ignores the signal), so a lead watching the journal no longer waits for it. `SIGKILL` still uses the dead-process rule.

### Changed

- The README's animated capture of `loomy watch` shows the live view, regenerated by `tools/capture-watch.sh <en|fr> <out.svg>` from a disposable demonstration project.

## 0.15.2 — 2026-10-10

### Fixed
- **`loomy watch` and `loomy tree` only show what really runs**.
  - Diagram boxes show the real tool, model and effort of each role's running or last delegation in the current lead session; a role not run yet shows its routed model dimmed as planned.
  - The orchestrator line comes from the live lead session, never pairing one tool with another tool's model; unknown effort falls back to the routed effort.
  - The lead box shows working, idle or closed, never an open session and a done phase together.
  - Tasks appear as short titles, without `GOAL:` / `SCOPE:` ticket text; durations use hours from one hour onward; role labels are not cut.
  - Delegations without a request are grouped under **Earlier work**.
  - A delegation whose process died without an end is shown as interrupted (⊘), with a fixed duration when journal evidence is available (otherwise —), instead of failed.

## 0.15.1 — 2026-10-09

### Changed
- **Loomy's history and work files are never versioned in the project repository, whatever the AI-files mode**.
  - One managed block in `.gitignore` (markers `# >>> Loomy: local history and work files, never versioned` / `# <<< Loomy`) lists them: logs, memory (including `STATE.md`), `HANDOFF.md`, phase state, tasks, audits, reviews, assessment, previous brief, relay state, private repository, temporary files.
  - Written by `loomy init`, and added to existing projects at their next `loomy` command or session start, replacing the older single lines.
  - `loomy doctor` reports history files already committed; `--fix` removes them from Git (they are kept on disk).
  - In private mode only `STATE.md` and `HANDOFF.md` are kept in the private repository, for continuity between machines.

### Added
- **Live native Claude subagents in `loomy watch`**, alongside bridge delegations: running roles appear first, followed by a recap of finished roles from the current lead session only.
  - `v` groups by request or model; the choice is saved in `watch_group` (`request` by default). Claude's prompt hook records request excerpts, respecting `LOOMY_JOURNAL_TASKS=0`.
  - `o` opens the orchestrator in an available desktop app, falling back to a separate terminal window with session and tracking side by side.
  - Rows show the recorded model, updated from actual usage when available, effort, elapsed time and task; finished outcomes use ✓ done, △ partial, ■ blocked and ✗ failed or interrupted. Native subagent usage is counted only once.
  - Subagents of the same role running in parallel are matched to their own end; one whose end never arrives is closed as unknown when its lead session ends, or shown as lost after `LOOMY_SUBAGENT_MAX_S` (2 h), never left running. The journal and its folder are private (0600 / 0700).
- **Delegation overrides**: `loomy delegate` and both bridges accept `--model`, `--effort`, `--write`, `--read-only` and `--why` before the task text; options take precedence over model/effort environment variables. Codex permissions can override the role's default; Claude remains read-only outside a quota failover and refuses `--write` there.
  - The journal records `requested`, `off_routing` (tool, model, effort or sandbox differences) and `why`; live rows mark explicit requests with ⚑ and routing differences with ⇢.

## 0.15.0 — 2026-10-09

### Added
- **Lead relay when a subscription runs out**: the lead set in the brief never changes, the other tool stands in for it until it has room again (ADR-0006).
  - At 90 % (switch threshold minus 5) a Claude Code lead is told at each message (at most every 10 minutes) to finish the step, write `.loomy/docs/HANDOFF.md` and `STATE.md`, commit and end the session. Codex has no per-message hook: its lead is warned by `loomy watch` and at session start.
  - At 95 %, if the other tool is installed on a subscription plan and below `quota_room` (80 %), the terminal `loomy start` chain hands the lead over with a relay prompt (5 seconds to cancel with Ctrl+C, `LOOMY_CHAIN_DELAY` to change it; 6 sessions at most per chain). Routing follows the acting lead. `loomy start --app` opens one session and records the relay without chaining; a later `loomy start` returns the lead when its quota allows.
  - Once the lead is below 80 % or its window has reset, the acting lead is told the same way and the lead takes back over with a return prompt.
  - An API master never relays, and an API tool cannot receive the lead. `loomy config set lead_failover off` or `LOOMY_NO_SWITCH=1` disables relays; new keys `lead_failover` and `quota_room`.
  - State in `.loomy/failover`, shown by `loomy status`, `loomy watch` and the status line (⇄), journal events `lead_failover` and `lead_return`.

### Changed
- `loomy status` reads the English keys of `HANDOFF.md` (From, To) as well as the French ones.
- The dedicated tmux session prints the banner once.
- The orchestrator reminder also reaches Claude when it stands in for a Codex lead.

## 0.14.1 — 2026-10-08

Not published on its own: shipped with 0.15.0.

### Changed
- **The setup contract template moved to `bootstrap/START.md`** (`fr/bootstrap/START.md` in French). A project still gets its `START.md` at its root; only the copy shipped with Loomy moved. At the root of Loomy's own repository it read as an unfinished setup, which kept Loomy from being initialised on itself. Loomy now uses its own orchestrated method for its development; its AI files live in a separate private repository.
- **`loomy assess` finds the commands of projects that only declare them in their CI or in a plain test script**: single-line `run:` steps of GitHub Actions workflows that test, lint, build or check (marked `(CI)`; package installs, multi-line blocks, secrets references and backticks left out) and `tests/run.sh`-style scripts.
- **Architecture and decisions documented**: `docs/DESIGN.md` covers every module (skills, memory, feedback, shell hook, status line and tree, upkeep and repair, project repair, setup template); `docs/adr/` records the five decisions behind the main choices (Bash 3.2 without dependencies, compiled French dictionary, model catalog as data, official skills only, 0.x until joint validation).
- **Releases from the repository**: `tools/release.sh <X.Y.Z> "<notes>"` checks versions, changelog and tag (local and on GitHub, both on HEAD) before publishing the GitHub release and the Homebrew formula.

### Fixed
- **`loomy privacy sync` failed once the setup was over** (private AI files mode): the deletion of `START.md`, archived at the end of the setup, was never recorded, so the private repository stayed dirty and the sync stopped with a wrong "changed on both sides" message. Deleted AI files are now recorded, nothing is replayed when the remote has no new backup, and a dirty private repository gets its own message.
- **The test suite no longer acts on the project it is run from**: settings inherited from a Loomy session (`LOOMY_*`, `AI_*`, `DELEGATE_*`) are cleared first; run from a Loomy project, it had installed test skills into that project.
- **Test suite about 35 % faster** (7 min 16 → 4 min 37 on a Mac) with the same assertions: shellcheck runs file by file in parallel, identical test projects are copied instead of initialised again, independent initialisations run in parallel, and an `expect` step that waited for its timeout three times now fires once. `LOOMY_TEST_TIMES=1 tests/run.sh` lists the slowest sections.

## 0.14.0 — 2026-10-08

### Changed
- **Claude Haiku 5.5** (released 2026-10-07) is the fast Claude model, Haiku 4.5 staying as its fallback. It costs a tenth of Haiku 4.5 ($0.10 / $0.50 per million tokens for a prompt up to 100K tokens), scores 38 on the Artificial Analysis index at `high` (GPT-6-Luna's level at `max`) and 33% on Terminal-Bench 4.0 (Luna 13%, Haiku 4.5 0%). Routing (details and sources in `docs/MODEL_CATALOG.md`):
  - the Claude **explorer** moves from Haiku 4.5 `low` to Haiku 5.5 `medium`;
  - the full-Claude **executor** moves from Sonnet 5.5 `medium` to Haiku 5.5 `high`; in hybrid mode it stays on Luna `max` (cheaper per task), and Max quality keeps Sonnet or Sol `high`;
  - on a machine without Haiku 5.5, the executor goes back to Sonnet 5.5, never to Haiku 4.5.
- **Costs**: Haiku 5.5's long-prompt rate is counted per request (above 100K tokens the whole request costs five times more); the catalog can carry such a rate (`price_long.<model>=<tokens> <input> <output> <cache>`). Sonnet 5.5 cache reads are now $0.10 per million tokens (Anthropic's price cut of 2026-10-07).
- **Claude Code 2.1.293 or later** is needed (the first version that knows Haiku 5.5: list price, 1M context): `loomy doctor` and the daily check offer the update. With an older version, the cost of a Claude delegation it can't price is recomputed by Loomy.
- **Role subagents follow the routing**: an untouched `.claude/agents/<role>.md` (same text as Loomy generates, apart from its `model:` and `effort:` lines) is moved to the current model and effort at the next session start, so a new model or a `loomy effort` change reaches existing projects. A subagent with a hand-set model (`opus`, `inherit`…) or any other change is kept as it is.

## 0.13.0 — 2026-10-07

### Changed
- **Loomy is public**, under the Apache 2.0 licence (`LICENSE`, `NOTICE`). Installing and updating no longer need a GitHub account, `gh` or a token:
  - Homebrew: `brew install eydenn/tap/loomy` (or `brew tap eydenn/tap` once, then `brew install loomy`); the formula downloads the public release archive;
  - npm: `npm install -g github:Eydenn/loomy`; bun: `bun add -g github:Eydenn/loomy`; script: `git clone https://github.com/Eydenn/loomy.git`;
  - `loomy update` installs the latest published release for npm and bun (never the tip of `main`; when the release can't be found, offline or rate-limited, it stops with a message); the daily version check works without `gh`.
- `loomy doctor` no longer checks git access to the Loomy repository; `gh` stays optional (creating the project's GitHub repository, sending feedback).
- Security reports go through GitHub's private vulnerability reporting (`SECURITY.md`); supported version: the latest.
- **The compatibility scripts with the names from before 0.10 are removed**: every script is named `loomy-*`. The migration of a project now also removes its old relays (only files that are exactly a relay Loomy generated, once their `loomy-*` replacement is in place). A project not opened since 0.10: run any `loomy` command in it once (`loomy start`) to migrate it.

### Fixed
- `loomy review` called the review bridge under its old name (`delegate-to-<tool>.sh`): it only worked through the compatibility scripts.

## 0.12.3 — 2026-10-06

### Changed
- **The logo cursor of `loomy watch` breathes like the README's**: lit, a progressive fade, then off, over 1.1 s, at its own pace (a small process repaints only the cursor, about 16 times a second; the screen frame and it never write at the same time). The agent tree's pulses are shifted too (the lead box every two seconds, each role by its place), so that nothing changes in step with the seconds any more. `LOOMY_NO_ANIM=1` keeps the cursor still.
- **README**: a new introduction and a "Why Loomy" table (quality, cost, continuity, method, visibility); prerequisites before installation; commands grouped by theme, each one folded with a short description, a copyable code block of its variants and its explanation; live tracking presented the same way; the roadmap only lists what is planned, everything shipped is in the changelog.

## 0.12.2 — 2026-10-06

### Fixed (audit of 0.10 to 0.12, cross review by GPT-6.1 Sol)
- **Feedback triage could post without approval**: in a terminal, the issue list took the keyboard, so each choice fell to its default ("Post the reply"). The choices now read the terminal; issue numbers the model makes up are ignored and labels are limited to the known ones.
- **The model drafting the triage replies can no longer act**: Claude runs without any tool (`--tools ""`, no MCP server), Codex in its read-only sandbox; the issues are untrusted text.
- **Shell hook**: a start marker without its end marker no longer cuts the rest of the rc file (refused, with a message); a backup is kept before each change; the functions are declared with `function`, so a `claude` or `codex` alias no longer breaks the shell.
- The triage report is written in a private temporary folder, not at a predictable path.
- `loomy start --app` honours `--no-watch` / `--watch`, and falls back to the terminal when the app link can't be built (instead of opening the app without its prompt).
- Status line: quotas read whatever the user's locale (12.5 % no longer shows 0 % in French); a running delegation is counted from the whole recent log and only while its bridge is alive; a slow user status line is cut after 2 seconds.
- The tracking reminder recognises `loomy watch` for this project only (not a project whose path starts the same way), and no longer finds itself in the process list.

## 0.12.1 — 2026-10-06

### Added
- **Tester feedback is followed and processed**, on top of `loomy feedback` (which sends it).
  - **Testers**: `loomy feedback list` shows their feedback and where it stands (received, being handled, fixed in X.Y.Z, closed). Once a day in the background, the launch checks whether one of theirs is fixed in the installed version and says it once.
  - **Maintainer**: `loomy feedback triage` takes the open feedback not triaged yet, groups it by cause with a priority (P1 to P3), labels and a proposed reply drafted by a fast model (GPT-6-Luna, or Claude Haiku; none: one group per issue), writes a Markdown report, then goes through the issues one by one: post the reply, labels only, edit the reply, skip or stop. Nothing is posted without approval.
  - `loomy feedback mark <n> <version>` labels a feedback `fixed-in:<version>`; `loomy feedback close <version>` comments and closes them at release, after a yes.
  - The lead agent, facing a problem in Loomy itself, prepares the feedback with `loomy feedback --print` and offers it; it is never sent on its own.

## 0.12.0 — 2026-10-06

### Added
- **Official agent skills, added as the project needs them.** Only from github.com/anthropics/skills and github.com/openai/skills, through a catalog of 24 selected skills (`catalog/skills.conf`, each at a pinned commit, refreshed with `loomy update --catalog`).
  - **At init**: chosen from the project type, the key characteristics and the hosting (e.g. web app with payments on Vercel → webapp-testing, frontend-design, security-best-practices, security-threat-model, vercel-deploy); listed in the recap, installed by a setup step.
  - **At each task**: `loomy task` matches the task text with the catalog keywords (whole words), installs the skills that help (two at most), announces them and tells the lead agent.
  - **Analysed before installation**: scripts, network, deletions, commands run, credentials asked; recorded with the reason in `.loomy/skills.lock`, logged (session log of `loomy watch` and the tree), named in the session context.
  - **Safe by default**: names checked against the catalog, no write through a symbolic link, archives checked (no links, no absolute or `..` paths) before being cached, downloads atomic, the lock rewritten under a lock. Skills asking for credentials or under a proprietary licence (Anthropic's docx, pdf, pptx, xlsx) are only installed on request, the proprietary ones for Claude only.
  - Skill folders are kept out of Git (licences); the lock brings them back on another clone at the same commit (at launch). Weekly notice of updates.
  - `loomy skills` (list, why, analysis), `suggest "…"`, `add`, `remove`, `update`, `sync`, `catalog`; `loomy config set skills auto|ask|off`.

## 0.11.1 — 2026-10-06

### Added
- **`loomy start --app`**: the session opens in the desktop app. The Claude app opens a Claude Code session on the project folder with the startup prompt filled in (`claude://code/new`, the link the app declares for "New Claude Code Session Here"); the Codex app opens a conversation with the prompt filled in (`codex://threads/new`; the folder is chosen in the app). Live tracking opens in a Terminal window next to it: the apps don't let another program open their own terminal panel. Also in the `loomy start` menu ("Open in the app"), and the default with `loomy config set start_in app`.
- **Status line**: Claude Code's status line shows the project phase and the delegations running (⟳ n), read from the end of the log; also after the user's own status line.
- **Reminder**: a session opened without live tracking (outside `loomy start`) is told to mention `loomy watch` in one line.
- **`loomy shell-hook`** (optional): in a Loomy project, `claude` or `codex` typed alone (the project's lead tool) goes through `loomy start`; anything else (arguments, another folder, the other tool) runs the real command. Added between markers to `~/.zshrc` or `~/.bashrc`, offered once by `loomy doctor --fix`, never installed silently; `loomy shell-hook remove`, `LOOMY_SHELL_HOOK=0`.

### Changed
- **Reliable context**: the orchestration rule now asks, after each finished and verified request, for the durable documentation it touches to be updated (`PROJECT.md`, `ARCHITECTURE.md`, an ADR for an important decision) and for one coherent commit when the brief allows commits; the session context recalls the brief's commit and push permissions. The repository, its commits and its documentation stay the project's durable memory, the shared memory carries the work in progress.

## 0.11.0 — 2026-10-06

### Added
- **Shared memory (`.loomy/memory/`): the thread of the work survives a new session, a compaction, another machine and a switch between Claude Code and Codex.** Until now each delegated role started from zero (by design) and its findings only lived in the lead agent's conversation: lost at a compaction, in a new session, or when the other tool took over.
  - **Every delegation result is kept**, with its task: the Codex and Claude bridges and the hook of native Claude subagents write `.loomy/memory/delegations/<date>-<role>-<id>.md`, kept out of Git (findings can be sensitive); the oldest are removed beyond 200 (`LOOMY_MEMORY_KEEP`).
  - **The work state**, `.loomy/memory/STATE.md` (done, in progress, decisions, next), is kept by the lead agent after each important step and before ending a session, as the orchestration rule now says; versioned with the AI files.
  - **Given back at the start of every session**, Claude Code or Codex, and after a compaction: the work state, then the results not yet taken into it, in one line each. When the previous session ran in the other tool, the lead agent is told to pick up from the memory.
  - **Built for cost**: nothing at each message nor when a session is resumed; capped (40 lines of state, 4 results not yet in it); cached by the tools afterwards; `STATE.md` in English and telegraphic style, whatever the documentation language; findings handed to a role by file path, not copied. A few hundred tokens per new session instead of exploring again.
  - Results are given back as data, not instructions. Writing to memory never stops a bridge or a hook, and never goes through a symbolic link.
  - `loomy memory` (work state and latest results), `loomy memory show [N]` (full text); `loomy config set memory off`.

### Fixed
- `loomy-context.sh` didn't load the configuration library: settings read there were silently ignored.

## 0.10.0 — 2026-10-06

### Changed
- **Questionnaire redesigned: one project type, several key characteristics, a recommended team, a recap of what gets configured.**
  - "Project template" and "Type" asked the same thing twice: they are one question now, with **Data & analysis** and **Custom** added. Types: web app / SaaS, showcase site, API, data & analysis, AI / LLM app, mobile, desktop, CLI / library, email templates, custom.
  - **Key characteristics**, several at once and pre-checked by type (none for Custom): user accounts, payments, personal or sensitive data, large data volumes, external feeds or third-party APIs, public API, AI in the product, real time, production infra or secrets, multi-tenant. They replace the sensitive areas, set the risk (MEDIUM: accounts, external feeds, public API, AI; HIGH: payments, personal data, infra, multi-tenant; production raises LOW to MEDIUM) and each one gives the agents its checks, written in the brief.
  - Details follow from the type. **Data & analysis** asks for the sources (files, SQL, external APIs, streams), the volume (MB, GB, TB) and the deliverables (reports, dashboards, internal tool, API, models); the brief and `START.md` give the lead agent a pipeline (ingestion → raw → versioned transformations → analytical sets → deliverables), a stack sized on the volume, data-quality tests, and the rule that agents only see schemas, statistics and anonymised samples.
  - **AI team**: one recommended line from the tools detected (Enter to accept), or Customise for the mode, the lead tool, the profile, the delegation format and what happens to `START.md`.
  - The recap shows **what Loomy will configure** (the checks of each characteristic, the explorer's model) and **recommendations** that are indicative only (for example HIGH risk with the Thrifty profile, sensitive data to analyse on a local model). The routing still follows the profile; the brief asks the lead agent to offer the recommendations, never to apply them alone.
  - Ten questions instead of thirteen (eleven the first time, with the subscriptions). Older briefs and answer files still load: template, `other` type, sensitive areas and the former account question are read into the new answers.
- **Every script is named `loomy-*`.** `ai-*.sh` become `loomy-*.sh`, `delegate-to-codex.sh` / `delegate-to-claude.sh` become `loomy-delegate-codex.sh` / `loomy-delegate-claude.sh`, and the other scripts get the prefix too. Projects are migrated by the automatic repair: `loomy-*` relays added, hooks, status line and the references in `AGENTS.md`, `CLAUDE.md`, the subagents and `.loomy/docs/` rewritten. The old names keep working until 1.0 (one-line compatibility scripts), so sessions already open are not broken.
- **`loomy start` opens the lead agent on the left and `loomy watch` on the right by default** (tmux or iTerm2; stacked under 110 columns), including at the end of the questionnaire, so the real dispatch is always in sight. `--no-watch`, `loomy config set start_watch no` or `LOOMY_START_WATCH=0` opens the session alone; when tmux can't start, the session opens alone with a note.

### Fixed
- The compact view (`c` in `loomy watch`) only changes the status screen; the key is no longer offered in the tree and log views, where it did nothing.
- Answer files and existing briefs: `detail1` / `detail2` were never read back (keys with a digit were ignored), so redoing a brief lost the type details.
- Questionnaire summary: a label longer than its column no longer sticks to the answer.
- `tools/i18n-missing.sh` also checks the sentences translated with `tv` and the choices of multi-select questions.

## 0.9.1 — 2026-10-03

### Changed
- **Agent tree diagram: the roles without a box are summed up by model.** Back to four role boxes at most (the running and most recent roles first, then the usual workers), whatever the window width. The other roles are listed beside the final check, grouped under the model that runs them (strongest tier first), each with its state and what it does; in a narrow space (advisor column), the groups are told by colour and the actions shorten to a word or two ("plan", "root cause", "risks", "docs").

## 0.9.0 — 2026-10-03

### Fixed
- **A Loomy setup can no longer stay half done.** On a real project, the bootstrap stopped at the approval phase: `START.md` stayed pending, no routing documents, no subagents, no delegation rule, and the lead agent went on working alone. The pieces Loomy can set up without the agent are now created and checked by Loomy itself (`scripts/lib/project.sh`):
  - the routing, workflow and orchestration documents (`.loomy/docs/AI_*.md`, the routing matrix resolved for the project), and for a Claude lead the role subagents of `.claude/agents/`;
  - created at `loomy init` (a new "Routing and role subagents" step), then checked again by every `loomy` command and at the start of every Claude Code session; only what is missing is created, a customised file is never overwritten, and the lead agent is told in one line what was completed;
  - while `START.md` is still there, the `UserPromptSubmit` hook says at every message, whatever the mode, that the setup must be finished first, and the session context puts it first;
  - `loomy doctor` checks the orchestration rule too, and `loomy doctor --fix` completes the project.
- **The delegation advice depends on the lead agent.** The session context always said "delegations: delegate-to-claude.sh and delegate-to-codex.sh", but `delegate-to-claude.sh` is the bridge of a Codex lead: it runs `claude -p` headless, where any shell command that isn't pre-approved is refused (an explorer role started that way could not run a single measurement script).
  - With a Claude lead, the context now says that Claude roles are the native subagents of `.claude/agents/` (Agent tool, in the foreground) and that only Codex roles go through `delegate-to-codex.sh`. A Codex lead keeps `delegate-to-claude.sh`.
  - Same correction in `START.md`, the orchestration template and the bootstrap skill reference (English and French).
  - `delegate-to-claude.sh` warns on stderr when the project's lead is Claude (it still runs: audits, which set `LOOMY_BRIDGE_OK`, and the quota failover come through it legitimately).
- **`loomy doctor` no longer says "Ideal setup" on an unfinished project.** In a Loomy project, a new PROJECT section checks: bootstrap finished (no pending `START.md`), `.loomy/docs/` present, for a Claude lead the subagents of every role routed to Claude in `.claude/agents/`, and the Loomy hooks in `.claude/settings.json` (`.codex/hooks.json` for a Codex lead). Each gap is a warning with its fix command and appears in the summary's "for the ideal" list. Not run in the questionnaire (`--compact`).
- A bootstrap with no progress for more than a day is reported by the SessionStart context in one line ("Bootstrap abandoned … ask whether to resume it or close it") instead of presenting the lead agent as waiting for a go-ahead.
- The version headings from 0.5.7 to 0.8.3 had been overwritten by the following release; they are back, with their content unchanged.

### Changed
- **Every request goes through the lead agent.** `AGENTS.md` and `CLAUDE.md` carry an orchestration block kept up to date by Loomy (between `<!-- loomy:orchestration:start -->` and `<!-- loomy:orchestration:end -->`, in the project's documentation language): every request, the user's feedback and fixes included, is routed by `ai-route.sh`; the cheapest role that does it reliably comes first; the lead keeps its own model for planning, decisions, integration and review; bigger work goes through `loomy task`, checks through `loomy review`. The templates carry it from the start, and it is added back to a file written without it.
- **`.ai/` becomes `.loomy/docs/`**, so that everything Loomy adds lives under `.loomy/`. Existing projects are migrated at the next launch (`git mv` when the folder is versioned) and the references in `AGENTS.md`, `CLAUDE.md`, `PROJECT.md`, `ARCHITECTURE.md`, `START.md` and the subagents are updated. The privacy modes still recognise `.ai/`.
- **Agent tree diagram: the roles without a box are listed** beside the final check (state, name, model) instead of "+4 roles · loomy route", and a wide window (up to 216 columns) gives every role its own box (replaced in 0.9.1).

### Added
- **`UserPromptSubmit` hook: a routing reminder at every prompt.** In a long session, once the context is compacted, the orchestrator forgets the routing and does the work itself. `ai-context.sh --hook prompt` adds one line of `additionalContext` (you are the orchestrator, route by `ai-route.sh` and `.claude/agents/`). It loads only the translation layer (about 20 ms), prints nothing unless the project is ORCHESTRATED with a Claude lead, and stays silent in bridge sessions.
  - Installed with the other hooks; `loomy init --update` completes an existing `.claude/settings.json` without duplicating anything (the project's own hooks are kept).

## 0.8.4 — 2026-10-01

### Changed
- **Agent tree diagram twice as fast** (about 0.5 s per frame instead of 1.1 s, measured at 133 × 64), so `loomy watch` keeps up with its one-second refresh. The picture is unchanged.
  - The canvas keeps each row as a string with a parallel string of colour codes: drawing replaces whole pieces of a row, and printing walks colour runs instead of cells.
  - One pass over the log gives the state of every role, the delegations per model tier and the advisor's consultations; the list view's own reads only run when the list is shown.
  - Local times are computed by calendar arithmetic instead of calling `date` for every log line.
  - Labels are translated once per frame (`tv`, which writes into a variable), and the small helpers write into variables instead of starting a subshell each.

## 0.8.3 — 2026-10-01

### Changed
- Agent tree diagram: a blank row above the title, so it no longer sticks to the live tracking header.
- Agent tree diagram: links aligned. The lead, routing and back boxes share one vertical axis, and the role boxes are spread symmetrically around it, so every vertical link lands exactly on its node; links join the box borders and splits they reach with proper joints (┬ ┴).
- Agent tree diagram: no arithmetic error when the project has no log yet (the delegation counter read "0" twice).

## 0.8.2 — 2026-10-01

### Changed
- **The agent tree is drawn as a diagram**, structured like an agent-tree dashboard.
  - A title and a colour legend at the top.
  - The lead agent box (model, plans + decides, effort bars, session, phase).
  - A Loomy routing layer (delegations per model tier, with bars and the models of each tier).
  - "delegate to roles": a split into role boxes side by side (name, model, effort bars, what it does, live state), then a merge back to a "back to the lead agent · review + verify" box.
  - The advisor in a side column (model, on call, calls, tokens read, last consultation), with dashed links to the lead box, the roles and the final check. The likely trigger is highlighted (before a plan, error repeats, before done).
  - A framed session log with the detail aligned on the right, a command line and a coloured status bar.
  - Animated: dots travel along the links, a working role pulses with a spinner and a timer, and the advisor link carries a dot after a consultation.
- Built on a small character canvas (`scripts/lib/canvas.sh`: text, boxes, lines) in plain Bash.

### Added
- `loomy config set tree_view auto|diagram|list`. `auto` (default) shows the diagram when the window holds it (124 × 57; 64 rows in `watch`) and otherwise the previous list, with a hint.
- Key `v` in `loomy watch` switches between diagram and list.
- In the agent tree of `loomy watch`, a window too small for the diagram is asked once to grow (Terminal.app, iTerm2; not tmux). `loomy config set watch_resize no` turns that off.

## 0.8.1 — 2026-10-01

### Added
- **Session log that scrolls** in `loomy watch`, on the main screen (SESSION LOG section) and in the agent tree (key `t`).
  - One aligned line per event: time, actor, action and detail. The actors are role starts and ends (done, partial, blocked, failed, with duration and model), advisor consultations, phases of the bootstrap, a task or an audit, sessions and lead agent replies.
  - Each actor has its colour.
  - Events that arrive together scroll in one per refresh instead of jumping, and the newest line is highlighted (▸, bold) for a few seconds.
  - Its height fits the terminal.

## 0.8.0 — 2026-10-01

### Added
- **Advisor for the Claude lead agent** (Claude Code's advisor tool: a stronger model the session consults before a plan, when an error repeats and before declaring a task done; it reads the whole session).
  - Loomy starts the lead agent with `--advisor` according to the profile: Opus advises the Sonnet 5.5 lead in Thrifty (the pairing Anthropic recommends), a second Opus in Max quality, none by default in Balanced.
  - `loomy config set advisor auto|off|opus|sonnet|fable`. Only pairings Claude Code accepts are used, and a Codex lead never gets one.
  - Applied to `loomy start`, `loomy task` and the `loomy audit` auditor; shown by `loomy route` and in the launch screens.
  - Each consultation is measured from the session transcript (`advisor_message` iterations) and logged as an `advisor` event with its model, tokens and cost. It shows in `loomy status` (Advisor line), `loomy report`, `loomy log` and the bootstrap summary.
  - `loomy doctor` warns when `DISABLE_TELEMETRY` or `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` keeps the advisor off.
  - Checked for real: Sonnet 5.5 with an Opus advisor, one consultation of about 35k tokens.
- **Agent tree** (`loomy tree`, key `t` of `loomy watch`):
  - the lead agent with its model, effort, session and phase;
  - its advisor with the number of consultations and the last one (it glows for a few seconds after a consultation);
  - every routed role with its model and effort, and its live state (running with a pulse travelling along its branch, a spinner and a timer; then done, duration, tokens, number of runs; or idle);
  - the session log (starts, ends, phases, advisor, sessions) and a status line.

### Changed
- Minimum Claude Code version: 2.1.286, the first one that knows Sonnet 5.5 and accepts its advisor pairing (2.1.283 refused it). Loomy's upkeep offers the update at launch.

## 0.7.4 — 2026-09-30

### Added
- **Anticipated support for announced models**: `upcoming.<tool>.<tier>=<model>` in the catalog, starting with Claude Haiku 5.5 (`claude-haiku-5-5`, fast tier).
  - Probed at most once a day, in the background, with one tiny call.
  - As soon as it answers on the machine, it heads its chain with Haiku 4.5 as fallback, and a one-line notice appears at the next launch.
  - Listed by `loomy models` (ANNOUNCED) and tested by `loomy doctor --live`. Never used before it answers, so sub-agents never get an unknown model.
  - Provisional price: Haiku 4.5's. Checked for real: `claude-haiku-5-5` is not available yet, and the probe says so cleanly.
- Roadmap: once Haiku 5.5 is out, its role will be adjusted from measured figures.

## 0.7.3 — 2026-09-30

### Added
- **Kept up to date by itself.** At launch (`loomy`, `start`, `init`, `task`, `audit`, `review`), Loomy checks without slowing anything down whether a newer Loomy is published (cached daily, in the background) and whether Claude Code or Codex is too old for the routed models or doesn't start.
  - When something is needed: one question, then everything is done in one go. Loomy runs the command again after updating itself.
  - The model catalog is updated silently.
  - "Later" snoozes the question until tomorrow; `loomy config set auto_update no` turns it off; `LOOMY_NO_AUTOUPDATE=1` skips it for one command.
- **Repair that insists** (`scripts/lib/repair.sh`), used by `loomy doctor --fix` and by the question at launch. It finds every copy of `claude` or `codex` in the PATH and its install method (official installer, npm with its own prefix, Homebrew, desktop app).
  - Steps, each checked before the next: update in place, reinstall with the same method, removal of an older copy shadowing a recent one, then a clean reinstall (every removable copy, then the official installer).
  - `~/.claude` and `~/.codex` are never touched. Each step is logged in `~/.config/loomy/logs/repair-<tool>.log`.
- `loomy doctor` lists the copies of `claude` in the PATH when there are several (method and version of each): the usual reason why "the update changed nothing".
- Projects created with an older Loomy get the relays of new commands (`.loomy/scripts/`) automatically, without `loomy init --update`.

## 0.7.2 — 2026-09-30

### Changed
- **GPT-6.1 Sol also takes Codex's top tier**: lead agent, architect and security on the Codex side (and the debugger at `xhigh` in Max quality). Astra was found less reliable lately in real use, and 6.1 Sol matches it on DeepSWE for a fifth of the cost. Every Codex role except execution (GPT-6-Luna) now runs on GPT-6.1 Sol.
- Astra stays as the top tier's fallback. To force it on a machine: `loomy config set model.codex.top gpt-6-astra` (`auto` to go back to the catalog).
- Questionnaire texts, README tables and `docs/MODEL_CATALOG.md` updated.

## 0.7.1 — 2026-09-30

### Changed
- **GPT-6.1 Sol** (released 2026-09-29, same price as GPT-6 Sol, cache reads at $0.10) heads the Codex `mid` chain: developer, reviewer and debugger on the Codex side, the audit's cross review. GPT-6 Sol stays as its fallback. Vendor figures: DeepSWE 75.2% for about $1.50 per task, against 74.8% for about $7.70 with Astra. Astra stays at the top tier until a real orchestration test says otherwise. Catalog dated 2026-09-30 (`loomy update --catalog` for earlier versions). Spotted by `loomy models` in Codex's model list and checked with a real Codex call.
- `loomy audit`: the team labels name the models from the catalog instead of fixed names.
- Questionnaire: the Balanced profile's description names Sonnet 5.5.

## 0.7.0 — 2026-09-29

Day-to-day work after the bootstrap.

### Added
- **`loomy task "…"`**: a named task for the lead agent.
  - Phases: plan → approval → build → verification (tests, then `loomy review`) → commit. They are recorded in `.loomy/task.state` and never mixed with the bootstrap.
  - `loomy status` and `loomy watch` show a TASK timeline and, once done, its duration, delegations and cost.
  - The lead agent keeps the plan, a progress checklist and the result in `.loomy/tasks/<n>-<name>.md`. `.loomy/TASKS.md` indexes every task.
  - `loomy task` alone lists the tasks; `--resume` reopens the session at the task's phase; `--print` shows the command. The resume context of a Claude session mentions the current task.
- **`loomy review`**: an on-demand cross review of the current branch against its base (or a given base), of uncommitted changes (`--working`) or of staged ones (`--staged`).
  - In hybrid mode it is done by the other model family; `--tool` chooses. It is read-only and structured (blocking, important, minor, each with file:line and a fix).
  - It is saved in `.loomy/reviews/` and logged. Loomy's own files are left out of the diff.
- **`loomy report`**: bootstrap, tasks, delegations by role and model, working time, tokens and estimated cost, from the project log.
  - `--md [dir]` writes it as Markdown in `docs/reports/`, to keep in the repository.
  - `--all` compares every Loomy project on the machine; projects are recorded in `~/.config/loomy/projects` when Loomy is used in them.
- **`loomy models`**: the chains in use (✓ available, ✗ refused) and new models to evaluate. The sources are Codex's model list, the Anthropic and OpenAI APIs when a key is set, and the published catalog; older generations and technical entries are ignored.
  - In a terminal, it offers to put a new model at the head of its chain with up to two fallbacks, on this machine only (`loomy config set chain.<tool>.<tier> "a, b, c"`).
  - `--thrifty on|off` prefers the first available fallback (low-cost mode, `models_mode`).
  - `--issue` opens one GitHub suggestion issue per model (label `models`) after approval; an existing issue gets a comment instead of a duplicate.
- **Project templates** in the questionnaire, for a new project: SaaS web app, landing page, REST API, command-line tool, email templates.
  - A template prefills the next answers, and each one can still be changed.
  - It is recorded in the brief (`template:`) and gives the lead agent a starting structure.

### Changed
- Phases now come in three kinds (bootstrap, audit, task), each with its own state, labels and summary in `loomy status` and `loomy watch`.
- `loomy status`: a phase change keeps the other keys of the state file (a task's id and title).

## 0.6.2 — 2026-09-29

### Added
- **First use of a local model: the audit writer's fallback.** When Codex is not available and a local model answers on LM Studio (`LOOMY_LOCAL_URL`, `http://127.0.0.1:1234` by default; `LM_API_TOKEN` when the server requires one), `loomy audit` hands the drafting of the report and fix plan to it.
  - It goes through `scripts/ai-local-writer.sh`: Claude Code against LM Studio's Anthropic-compatible API, text only (no tools, no MCP, no plugins, empty configuration), local addresses only.
  - The auditor saves the draft after reviewing it. The delegation is logged at no cost.
  - Checked for real with `qwen/qwen3.8-27b` on an M3 Max: two validated findings turned into a faithful French section in 48 s. The local model never judges code; with Codex installed, GPT-6-Luna stays the writer.

## 0.6.1 — 2026-09-29

### Changed
- `loomy audit`: the explorer that maps the attack surface runs on a rigorous model (Claude Sonnet 5.5 medium, or GPT-6-Sol with a Codex auditor) instead of the fast tier (Haiku 4.5, Luna): an entry point it misses is never analysed. The whole audit team now runs on Opus 5.5, Sonnet 5.5 or GPT-6-Sol.
- Roadmap: a local model (LM Studio) is ruled out for security audits.

### Added
- `loomy audit`: a writer on a fast model (GPT-6-Luna, when Codex is installed) drafts `REPORT.md` and `FIX_PLAN.md` as findings get validated, while the analysis goes on. It only receives validated findings in structured form, adds no finding and changes no severity; the auditor reviews each draft against the evidence.

## 0.6.0 — 2026-09-29

### Added
- **`loomy audit`: security audit of an existing Git repository**, a mission rather than a project (no brief or bootstrap needed).
  - Questions: scope, depth (quick, standard, deep), deliverables (report only, report and fix plan, or fixes on a `loomy/audit-fixes` branch). `--yes`, `--print`, `--resume` and flags for each answer.
  - [Cloudflare's official security-audit skill](https://github.com/cloudflare/security-audit-skill) (MIT), installed for the repository only and kept out of Git, after approval; without it the auditor follows Loomy's summary of the workflow.
  - Multi-agent team through the bridges, every delegation logged:
    - the auditor (security role: Opus 5.5, or Astra with a Codex lead);
    - an explorer for the attack surface (fast tier in 0.6.0, a rigorous model from 0.6.1);
    - Claude Sonnet 5.5 at high effort, which re-checks every finding independently (its rigour at high effort was observed in the 2026-09-29 tests);
    - the other family's reviewer for Critical and High findings.
  - Six phases, recorded in their own state (`.loomy/audit.state`) so a project's bootstrap is never touched: scope, analysis, validation of findings, report, fix plan, fixes. `loomy status` and `loomy watch` show them as an AUDIT timeline, with notifications.
  - `REPORT.md` and `FIX_PLAN.md` in `.loomy/audits/<date>-security/`, always excluded from Git (they can describe exploitable weaknesses). Nothing is added to the repository's history, other branches are never touched, nothing is pushed.
  - In a repository with only an audit, `loomy start` resumes it; in a Loomy project, the lead agent's resume context mentions a running audit.
- Roadmap: a 3D game (Three.js) project type, after a conclusive test with [threejs-game-skills](https://github.com/majidmanzarpour/threejs-game-skills) (`docs/THREEJS_GAME_TEST.md`).

### Changed
- Phase helpers take a variable number of phases (the bootstrap's 10, an audit's 6).

## 0.5.9 — 2026-09-29

### Changed
- **Thrifty profile: a Claude lead agent runs on Sonnet 5.5 `medium`** instead of Opus 5.5 `medium`. In a real orchestration test (same task, lead agent delegating to GPT-6-Luna and checking the result, graded by a hidden test), Sonnet 5.5 `medium` got the same result for about half the lead agent's cost and faster; at `high` it was no cheaper than Opus. The architect, debugger and security roles stay on Opus 5.5, as Anthropic recommends for work needing judgment. A Codex lead agent is unchanged (Astra `medium`). Details in `docs/MODEL_CATALOG.md`.

## 0.5.8 — 2026-09-28

### Changed
- **Claude Sonnet 5.5** (released 2026-09-28, same price as Sonnet 5) heads the Claude `mid` chain: developer, reviewer, executor and documenter on the Claude side. Sonnet 5 stays as its fallback for accounts without access, to be removed once it is no longer offered. The lead agent and the high-stakes specialists stay on Opus 5.5 at high. Catalog dated 2026-09-28 (`loomy update --catalog` for earlier versions); rationale and sources in `docs/MODEL_CATALOG.md`. Checked with `loomy doctor --live`: every model of the chains answers.
- The catalog consistency test compares whole fallback chains, not just their first model.

## 0.5.7 — 2026-09-28

### Added
- **Tab in text fields**: the suggestion (project name, repository name, private AI repository name…) becomes the text being typed, to edit it instead of retyping it; the footer shows `⇥ edit the suggestion` when one is offered.

### Changed
- Taken GitHub repository name: the suggested alternative is `<name>-loomy` (instead of `<name>-2`).
- README: the questionnaire has thirteen questions (fourteen the first time).

## 0.5.6 — 2026-09-28

### Added
- **GitHub repository name already taken** (`loomy init`): the questionnaire checks the name before anything is created and says whether that repository is empty or already has commits. Loomy never deletes or overwrites it; three choices:
  - another name;
  - use it as the project's remote: an empty repository is simply linked as `origin`; a repository with content (specs, docs…) is fetched into the folder, and the setup goes on a `loomy/setup` branch created from its default branch, which stays untouched, to reconcile through a pull request. The agent is told to read that content first and never to force-push;
  - no GitHub repository for now.

### Fixed
- Questionnaire summary: a label longer than its column ("Format des délégations") ran into its value; labels always keep a space, and the delegation line uses a shorter label.
- Questionnaire summary: the GitHub repository visibility is translated ("privé", not "private").

## 0.5.5 — 2026-09-28

### Added
- **Structured delegations** (optional, a new questionnaire question in the AI team group, recommended): tasks written as GOAL / SCOPE / FILES / ACCEPTANCE, answers as STATUS (done, partial, blocked) / SUMMARY / FINDINGS (path:line, evidence) / FILES / CHECKS / RISKS / NEXT, without prose.
  - The bridges add the answer contract to their prompt and check it; the log records `format` and `outcome`.
  - `loomy status` and `loomy log` mark ◐ partial and ■ blocked results; `loomy stats` shows how many answers followed the format.
  - The lead agent's resume context, the brief and `.ai/AI_ORCHESTRATION.md` explain it; generated Claude subagents carry the contract.
  - Checked with a real Codex delegation (GPT-6-Luna): the answer followed the format exactly.
  - `loomy config set delegation_format structured|free|auto` overrides every project's choice. Projects set up earlier keep free text.

### Fixed
- **Codex CLI moved by a ChatGPT app update** (September 27): the bundled CLI now lives in `Resources/codex-cli/` (entry point read from `codex-package.json`). Loomy finds it in both layouts, in `/Applications` and `~/Applications`, and skips a `codex` wrapper script whose target is gone; delegations to Codex work again. `loomy doctor` flags the broken `~/.local/bin/codex` script and `doctor --fix` rewrites it.
- `loomy doctor`: internal fixes are described by their question (`fix: loomy doctor --fix`) instead of a raw shell command; official installer commands stay visible.
- A failed delegation is no longer logged as an unformatted answer.
- Codex quota cache: a log that grew twice within the same second could serve an outdated reading (the file size is now part of the cache key); this made the failover tests fail now and then on Linux.

## 0.5.4 — 2026-09-28

### Added
- **Automatic switch near the end of a subscription quota.** From 95 % of a quota (or when the tool reports its limit reached), the work moves to the other tool when it is installed and has room left:
  - the bridges hand the role over (`delegate-to-codex.sh` → Claude, `delegate-to-claude.sh` → Codex), on the model and effort the routing gives that role on the other side; the lead agent gets the same kind of answer as usual;
  - roles that write (executor, developer, documenter), moved to Claude, run with accepted edits and shell commands only inside Claude Code's sandbox (project folder, no network), like Codex's `workspace-write`; checked with a real call: edits and sandboxed commands succeed, writing outside the project is refused. Read-only roles stay read-only;
  - `loomy start` opens the lead agent session on the other tool when its own quota is nearly exhausted (`LOOMY_NO_SWITCH=1` to keep it);
  - no ping-pong (a switched delegation never switches back), nothing moves when both tools are exhausted;
  - announced on the bridge output, logged (`failover_from`), marked ⇄ in `status` and `log`, counted in `stats`, shown in the plans section and in `loomy watch` notifications.
- `loomy config set quota_switch <percent|off>`.

### Fixed
- `delegate-to-codex.sh` usage message was still in French.

## 0.5.3 — 2026-09-28

### Added
- **Real subscription quotas.** With a Claude or ChatGPT subscription (`loomy config set plan_claude|plan_codex …`), `loomy status` and `loomy watch` show the share of the plan's quota in use (5-hour and weekly windows, with their reset time) instead of a dollar value, and tokens instead of costs for each task; `loomy log` too. With the API, the real cost stays. Mixed setups (one tool on the API, the other on a subscription) are handled tool by tool.
  - Codex: read from the `rate_limits` events Codex writes into its own session logs (end of the latest log only, cached until it changes); "limit reached" is reported.
  - Claude Code: read from the documented `rate_limits` field Claude Code gives its status line command. `loomy init` (and `loomy init --update`) adds a Loomy status line to the project's `.claude/settings.json`, which saves the quota and then shows your own status line when you have one; a status line already set in the project is kept.
  - No network call, no credential read (the private usage endpoint some tools query with your login token is deliberately not used).
- `loomy watch` notifies when a quota crosses 80 %, then 95 %.
- **`loomy stats`**: detailed statistics over the whole history or a period (`--days N`, `--since YYYY-MM-DD`): delegations and success rate, total and average durations, tokens in / from cache / out, Claude Code's own work, then by role, by model (with cache share) and by day, and the plans with this month's API value next to the plan's price.

### Changed
- The plans lines have their own section ("PLANS"), shown even before the first delegation.
- Token counts are shown compactly (12.3k, 4.1M); weekday names follow the interface language.

### Fixed
- `loomy status` stopped with an error on a project without a log once the plans section was reached.
- A French word left in the per-model breakdown ("appel(s)").

## 0.5.2 — 2026-09-27

Security, robustness and good-practice review.

### Security
- `loomy start --watch`: the tracking launch script was written to a predictable path in the temporary folder before being run (a local user could plant a link or swap it); it is now created with `mktemp` (random name, owner-only).
- Values read from `.loomy/brief.md`, which may come from a cloned repository, are stripped of control characters (no escape sequence can reach the terminal), and every brief read goes through the same function.
- The private AI files repository name is always reduced to a plain technical name before reaching `gh` and `git`; technical names can no longer be only dots or start with a hyphen.
- Downloaded catalog and pinned models: a model id must start with a letter or digit, so it can never be read as an option by the CLIs.
- `.claude/settings.json` merge written atomically (temporary file, then replace).
- `SECURITY.md`: what Loomy guarantees, and how to report a vulnerability.

### Fixed
- After Ctrl-C in a menu or the questionnaire, the terminal stayed in raw mode (no line editing for the next programs): the terminal settings are now saved at start and fully restored.
- `loomy uninstall` suggested `rm <clone>/bin/loomy` when a clone's `bin/` is in the PATH, which would damage the clone: it now suggests removing that folder from the PATH (or `install.sh --uninstall`).
- `loomy update` with npm installs the latest release instead of the tip of `main`.
- `loomy assess`: file names with spaces were cut in "most changed files"; large files are found from Git's index (fast on large repositories); sizes in MB / Mo.

### Tests
- Hostile brief (command substitution, backticks, escape sequence, path traversal), catalog option injection, technical names, Ctrl-C terminal restore, uninstall advice for a clone, names with spaces, version consistency across VERSION, package.json, READMEs and CHANGELOG.

## 0.5.1 — 2026-09-27

### Fixed
Found by a screen-by-screen check of every command, in English and French:
- `loomy init` questionnaire: the "save" description and the "separate private repository" label showed raw code (`$save_desc`, `$(t …)`), a regression of 0.4.1.
- `loomy doctor`: the "LOOMY" section (installs found in the PATH) was always empty.
- `loomy route`: the "how to call it" column stayed in French in English ("session principale", "sous-agent"), and the lead agent label overflowed its column; `route markdown` printed a double blank line.
- `loomy start` and `loomy effort` menus: a "Cancel" option (q picks it).
- Views opened from the home screen (AI files visibility…) no longer show two closing lines; screens left in the history no longer repeat the guide line under the title.
- English interface: "lead agent" everywhere (no more "orchestrator"), "Log" instead of "Journal", durations with a decimal point (French keeps the comma), "START.md:" / "START.md :" and "(lead: …)" / "(lead : …)" per language.
- Tests: no raw code or French left on screens, installs listed by `doctor`, route without French, single blank lines.

### Removed
- Unused `_ui_len` helper.

## 0.5.0 — 2026-09-27

### Added
- **Adopting an existing project.** `loomy init` on a project that already has files:
  - **dedicated branch**: on a Git repository with a history, Loomy switches to `loomy/adopt`, created from the current branch, which stays untouched; uncommitted work stays as it is and is flagged so that it is never committed by the agents. `--no-branch` stays on the current branch;
  - **assessment without AI** (`.loomy/assessment.md`, also shown as a setup step): languages, frameworks and dependencies, lock files, structure, real test / lint / build commands (package.json scripts, Makefile, Cargo, Go, Maven, Gradle, Swift, Flutter), test files, CI, conventions and existing agent instructions, documentation, Git history (commits, activity, authors, remotes, branches, conventional commits, most changed files), sensitive paths, files that look like committed secrets, TODO / FIXME markers, large files, size and estimated risk;
  - **adoption plan** in START.md ("Existing project" section, English and French): nothing existing is overwritten, no application code change without approval, `PROJECT.md`, `ARCHITECTURE.md` and ADRs rebuilt from the code, `AGENTS.md` and `CLAUDE.md` aligned with the repository's real commands and conventions, roles, routing and effort sized to the project's size and risk, existing checks run as a baseline, commit on the adoption branch and a pull request offered towards the original branch;
  - the brief records `adopt_branch` and `base_branch`, and tells the agent to stay on the adoption branch.
- **`loomy assess`**: runs the assessment again at any time (`--print` to only show it).
- Tests: adoption of a React/TypeScript project with two authors, CI, a committed `.env` and uncommitted work; `--no-branch`; project without Git; French assessment.

## 0.4.1 — 2026-09-27

### Changed
- **English first.** Loomy is written in English and translated into French, instead of the other way round:
  - interface strings are English in the code (`t "English sentence"`), and the French translations live in `scripts/lib/i18n/fr.tsv` (compiled into `fr.sh` by `tools/i18n-build.sh`);
  - `--help` of every command, startup brief, resume context, delegation prompts and bridge messages go through the same dictionary;
  - the documents the agents read (`START.md`, templates, Claude subagents, role catalog, skills) are in English; the French copies live in `fr/` and are installed when French is detected;
  - README in English (`README.md`), French in `README.fr.md`; changelog, code comments and tests in English.
- French is still picked automatically when the system language starts with `fr` (or with `loomy config set lang fr`).
- English interface: "log" instead of "journal".

### Fixed
- Some `loomy init` hints (starting point, collaboration mode, main tool, GitHub repository) and the plan descriptions stayed in French in the English interface; the coverage check missed them and now sees them.
- Help lines starting with a hyphen broke the translation of formatted strings.

## 0.4.0 — 2026-09-27

### Added
- **English and French interface.** Language detected automatically (`LC_ALL`, `LC_MESSAGES`, `LANG`, then the macOS system language): French when it starts with `fr`, English otherwise, and English when nothing can be detected. Setting: `loomy config set lang fr|en|auto` (or `LOOMY_LANG`).
- Every screen is translated: frame and home, `status`, `watch`, `log`, `start`, `effort`, `feedback`, `privacy`, `route`, `doctor`, `init` and its questionnaire, setup, help, `config`, `update`, `version` and uninstall.
- Dictionary `scripts/lib/i18n/en.tsv` (the French sentence was the key, falling back to French when a translation was missing), compiled by `tools/i18n-build.sh`; `tools/i18n-missing.sh` lists the untranslated sentences.
- The project documents language is suggested from the interface language.
- Tests: language detection, English screens, compiled dictionary up to date, full translation coverage.

### Changed
- Menus rely on the position of the choice instead of its label, to work in both languages.

### Not covered
- Agent-facing texts (brief, prompts, delegation script messages) stayed in French (done in 0.4.1).

## 0.3.8 — 2026-09-25

### Added
- **Fallback chains per model tier** in the catalog (`model.claude.mid=claude-sonnet-5-5, claude-sonnet-5`): the first model available on the machine is used, the next ones are fallbacks for people without access to the latest models.
- **Availability learnt on each machine**: Codex's local model list; `loomy doctor --live` tests each model of the chains and remembers the result; a refused delegation (model doesn't exist or no access) records the model as unavailable and moves straight on to the next one.
- **Model pinned per machine**: `loomy config set model.<claude|codex>.<top|mid|fast> <model>` (`auto` to go back to the catalog).
- **Rebalancing without a new version**: `route.<family>.<role>=<TIER> <effort>` in the catalog.
- **New catalog flagged** on the home screen and in `loomy doctor` (background check, at most once a day; `LOOMY_CATALOG_CHECK=0` turns it off).
- **Model update protocol** in `docs/MODEL_CATALOG.md`.

## 0.3.7 — 2026-09-25

### Added
- **Autonomy and stop points** in the instructions generated for the agents, following Anthropic's recommendations for Opus 5.5: dedicated section in the `AGENTS.md` template (move forward alone on a bounded task; stop and ask before any destructive or hard-to-undo operation — deleting data, migrations, `push --force`, `reset --hard`, production actions — when an error comes back, or before going beyond the scope; keep permission prompts; progress list and verified / inferred / not tested summary for long tasks). Reminder in `CLAUDE.md` and instruction in START.md.
- Roadmap: `TASKS.md` progress file added to the `loomy task` work.

## 0.3.6 — 2026-09-25

### Fixed
- **Terminals without a separate screen** (the Claude app's, `TERM_PROGRAM=claude-desktop`): Loomy showed up after the previous commands, which stayed visible when scrolling up. The terminal screen and history are now cleared on entry and on exit: Loomy is alone on screen, its header at the very top; on exit, only the result (if any) remains. Setting: `loomy config set screen auto|alt|clear` (or `LOOMY_SCREEN`).

## 0.3.5 — 2026-09-25

### Changed
- **A fixed-frame interface, consistent everywhere.** Loomy's interactive screens (`loomy`, `init` and its questionnaire, setup, `start`, `effort`, `feedback`, `doctor --fix`, `watch`) show in the same frame: fixed header (logo, title, context: project, current question, tracking time), fixed footer (useful keys, version), and a body that is the only area that changes. No more stacked screens or repeated logo.
- **The home screen (`loomy`) is a real app**: detailed status, log, AI files visibility and help open inside the frame, with scrolling (↑↓, space, b), then ⏎ or ← goes back home; q quits from anywhere. On exit, the terminal is back as it was.
- **On leaving a screen that produces a result** (end of `init`, `start` commands, `effort` setting…), only that result stays in the history, under its title, without logo or earlier checks. Moving from one screen to another leaves nothing.
- **Direct commands** (`loomy status`, `route`, `privacy`, `doctor` without `--fix`): normal output, like `git status`, without switching screens.
- `loomy watch`: frame header (project, "live tracking", time) and footer (keys); ↑↓ scroll the body.
- Menus: the q key picks "Quit" or "Cancel" directly.

### Fixed
- Terminals reporting a zero size: 80 × 24 by default (the body stayed empty).
- The `loomy init` check no longer offers to set up git access to the Loomy repository (unrelated to the project being created); `loomy doctor` still does.
- Lines too long for the viewer are cut to the screen width.

## 0.3.0 — 2026-09-25

Second roadmap step: make it reliable.

### Changed
- **No more script copies in projects.** `.loomy/scripts/` only holds small relays (same names, same arguments) to the installed Loomy, found through `$LOOMY_HOME`, the `loomy` command or its usual locations. A Loomy update applies right away to every project; `loomy init --update` is only for new document templates (and once, to convert pre-0.3 projects: `loomy status` flags it). The version warning on every update is gone.

### Added
- **Real Claude Code cost**: `Stop` (lead agent replies) and `SubagentStop` (native subagents) hooks. Tokens are read from the session transcript (no duplicates, no rereading), and the cost is computed at public price, 5 min or 1 h cache writes included: identical to the cost Claude Code reports. Shown in `loomy status` and `loomy watch`, counted in the plan value and in the bootstrap summary. Loomy delegations aren't counted twice (nor recorded as sessions).
- **Model and price catalog updated without a new version**: `loomy update --catalog` fetches `catalog/models.conf` from the repository; read line by line (never executed), used when newer. `loomy doctor` shows its date and warns after 60 days.
- **Log archived every month** (`.loomy/logs/archive/`); `loomy log --since YYYY-MM-DD` goes back through the archives; `loomy log --csv` exports costs (delegations and Claude Code, without the task text).
- Existing projects get the new hooks through `loomy init --update`, merged without touching your own hooks.

### Continuous integration
- Linux only (macOS is tested locally before each release).

## 0.2.0 — 2026-09-25

First roadmap step: consolidate before testers arrive.

### Added
- **`loomy feedback`**: prepares a GitHub issue with your message and the useful context (versions of Loomy, the system, bash, git, Claude Code, Codex and gh; project type, stage, AI mode and phase; latest log events). Anonymised: no name, goal, path or task text. Preview, then your choice: create the issue, open it prefilled in the browser, copy the text or cancel. `--print` only prints the text.
- **`loomy doctor --fix` handles GitHub**: installs `gh` (Homebrew), runs the login (`gh auth login`), then checks that git really reaches the Loomy repository (private during the pre-release) and runs `gh auth setup-git` if needed; otherwise reminds the invitation link.
- **Automatic tests on macOS and Ubuntu** on every push (GitHub Actions); the 276 checks pass on both.

### Fixed
- **`loomy start --watch` no longer closes a session already open** for the same project: it offers to join it (default), open another one alongside, or cancel.
- **Temporary tracking scripts**: each one deletes itself as soon as it starts; leftovers from previous versions are cleaned up.
- Log dates read the same way on macOS and Linux (the "Project ready" summary only worked on macOS).
- README: macOS announced, Linux "tested automatically, not validated in real use yet".

## 0.1.31 — 2026-09-25

### Changed
- Titles and project name in the brand's light purple, bold: visible even in terminals (or through tmux) that don't show bold.

## 0.1.30 — 2026-09-25

### Changed
- **A single logo in the terminal**: the two-thirds logo (3 lines, proportions and style of the original drawing) replaces the large one everywhere (home, status, start, questionnaire, help, tracking). The SVG logos of the documentation don't change.
- **Titles and project name in bold bright white** (PHASES, ACTIVITY, GIT, screen titles, questionnaire groups, project name in headers): clearly visible even in a terminal that renders bold poorly.

## 0.1.29 — 2026-09-25

### Changed
- Small logo of the compact view redrawn at two thirds of the large one: same proportions and style (3 lines, no distortion), followed by a blank line.

## 0.1.28 — 2026-09-25

### Changed
- Small logo of the compact view: exactly the pixels of the large logo, four per character (half width), instead of a simplified drawing.

## 0.1.27 — 2026-09-25

### Changed
- Compact view of `loomy watch`: small logo (half size, three lines), same drawing and same blinking cursor.

## 0.1.26 — 2026-09-25

### Changed
- The Loomy logo also heads the compact view (`loomy watch` in a pane), and its purple cursor blinks with each refresh, like a terminal cursor.

## 0.1.25 — 2026-09-25

### Added
- **`loomy effort`**: sets the reasoning effort of the project's lead agent (`loomy effort low`, or a menu without argument), or of another role (`loomy effort executor high`). Takes priority over the brief's profile, saved in `.loomy/efforts`, used at the next `loomy start` (new session or resume) and by the following delegations. `--list` shows every role, `--reset` goes back to the profile.
- Help: `loomy log` and `loomy watch` descriptions updated.

## 0.1.24 — 2026-09-25

### Fixed
- **Compact tracking in `loomy start --watch`**: lines wrapped and broke the rail. The pane inherited the screen of the process that opened it; it now opens its own. On top of that, each `loomy watch` line is cut to the terminal width ("…"), even in a terminal that ignores turning off line wrap.
- **Resumed session seen as closed**: `claude --continue` keeps the session id; a new start after an end now counts as an open session.
- In the tracking pane, the `s` key (open a session) is no longer offered: the agent is already alongside.

## 0.1.23 — 2026-09-25

### Added
- **A livelier `loomy watch`**: refreshed every second; running delegation with spinner, timer and progress estimated from past delegations of the same role on the same model ("▰▰▰▱▱▱ 45 s / ~1 min 40 s", "longer than usual" beyond that); new phase and just-finished delegation highlighted (✦) for a few seconds.
- **Notifications** (macOS) and beep: phase change (with what is expected from you), failed delegation, bootstrap finished, lead agent session closed in the middle of the bootstrap. `loomy config set notify no` turns them off.
- **Keys in `loomy watch`**: `c` compact or full view, `l` log, `s` open the session, `q` quit; the footer stays visible even when the full view overflows.
- **Final summary**: "✦ Project ready · bootstrap in 42 min · 8 delegations · $0.80".
- **Readable `loomy log`**: phases, delegations (duration, cost), sessions, in local time; `--raw` for JSON.

## 0.1.22 — 2026-09-25

### Added
- **`loomy start --watch`**: the lead agent session and live tracking in the same terminal, side by side (≥ 160 columns) or one above the other. Already in tmux: a pane opens alongside; iTerm2: native pane; otherwise a dedicated tmux session (mouse on, everything closes with the agent); Terminal.app without tmux: a second window. Tracking closes by itself at the end of the session. `loomy config set start_watch yes` to get it every time.
- **Compact view of `loomy watch`** (`--compact`): timeline, "Your turn", session, running delegations and the last 3, Git on one line. Picked automatically in a small terminal or a pane; `--full` for the full view.

### Fixed
- Delegation times shown in local time (they were in UTC).

## 0.1.21 — 2026-09-25

### Added
- **Live setup at the end of `loomy init`.** The steps (Git repository, GitHub repository, brief, AI files, session) are announced in advance, with a progress bar, a spinner and a timer on the current step, and each step's duration.
- **Live check**: each slow check (Claude Code, Codex, GitHub login, real model test) shows an animated line with its timer, instead of dead time.
- The lead agent announces each phase ("Phase 6/10 · Build") and each delegation, before (role, model, task, rough duration) and after (result, duration): the user always knows what is going on.

### Fixed
- **Much snappier questionnaire**: moving from one question to the next in ~60 ms instead of 0.4 to 2.2 s, arrows in ~17 ms, in terminals without a declared UTF-8 locale. The UTF-8 locale was never picked because of `pipefail`, which slowed down every text measurement and sometimes split an accented character in two.
- Texts truncated by characters, whatever the locale.
- CLI output checks (delegation error, model output, files tracked by Git) reliable even on very long outputs.

## 0.1.20 — 2026-09-25

### Changed
- `loomy status` and `loomy watch`: a blank line under the phase timeline, for breathing room.

## 0.1.19 — 2026-09-25

### Changed
- **Full-screen interface, updated in place.** Interactive commands (`loomy`, `loomy init`, `loomy start`, `loomy watch`, menus) show in the terminal's alternate screen, like an app: each update redraws the same screen, nothing piles up in the scrollback, and lines that are too long are cut instead of wrapping. On exit, the normal screen comes back with, once, the last screen shown. `LOOMY_NO_CLEAR=1` keeps the old line-by-line display.
- `loomy watch`: `q` to quit (Ctrl-C still works); no more copy of the screen in the history at each refresh.

## 0.1.18 — 2026-09-25

### Fixed
- Malformed `VERSION` file in 0.1.17.

## 0.1.17 — 2026-09-25

### Fixed
- **Project created in a folder already inside a Git repository** (for example `~/Projects`): `loomy init` offers a dedicated Git repository for the project (recommended), or staying in the parent repository (monorepo). Before, the GitHub repository failed without explanation.
- The reason a `gh repo create` failed is shown.

### Added
- `loomy init` in a folder that is itself a Loomy project: new "Create a new project in a subfolder" option.

## 0.1.16 — 2026-09-24

### Fixed
Defects found by a full real walkthrough (init, lead agent, delegations, commit, push):
- Fast typing during a question was printed in a mess on screen: terminal echo is off during questions.
- A brand-new folder was detected as an "existing project" because of the `.claude/` and `.codex/` folders created by Loomy.
- Outside a UTF-8 locale, a truncated text could split an accented character: Loomy picks an available UTF-8 locale.
- Agents are asked to run delegations in the foreground (START.md, ORCHESTRATION.md, resume context): in the background, they stopped when the session closed.

## 0.1.15 — 2026-09-24

### Added
- **Automatic resume with Codex too.** `loomy init` installs the same hooks for Codex (`.codex/hooks.json`): context passed on opening, session recorded on opening and closing, AI files backed up in private repository mode. Checked with the real Codex and Claude Code CLIs. On first launch, Codex asks to trust the folder and then to approve the hooks; `loomy start` reminds you.
- `.codex/` is part of the AI files (local and private repository modes).

## 0.1.14 — 2026-09-24

### Added
- **Automatic session resume.** `loomy init` installs Claude Code hooks (`.claude/settings.json`, merged with an existing file): each session opened in the project automatically gets the Loomy context (phase, what the user expects, latest delegations, Git), and its closing is recorded; in private repository mode, the AI files are backed up on closing. Codex reads this context (`.loomy/scripts/ai-context.sh`) as asked by `AGENTS.md` and the `loomy start` prompt.
- **`loomy` without argument: home screen.** In a project: where it stands, what is expected, and a choice for what's next (open or resume the session, track, status, AI files). Outside a project: create a project, check the machine.
- `loomy status`, `watch` and the home screen show whether the lead agent session is open, and since when; the "Your turn" instruction takes it into account.
- **GitHub repository named after the project.** The questionnaire offers to create it (private or public; never in `--yes` mode), with a name derived from the project to confirm or change. In separate private repository mode, the AI files repository name is offered too, and both are confirmed together. `loomy privacy private` offers the name for approval (`--name` to force it).

### Changed
- A single technical name for everything (`slug` in the brief): created folder, GitHub repository, private AI files repository (previously named after the folder). An existing repository with a different name is flagged in the questionnaire and the brief, without being renamed.
- `loomy privacy restore` sets aside different local files (`.loomy/restore-backup-…`) instead of failing.

## 0.1.13 — 2026-09-24

### Changed
- **No need to create the folder before `loomy init` anymore.** Without a folder, `loomy init` asks for the project name and offers: a new folder named after it (`./project-name`, without accents or spaces), the current folder (offered by default when empty or looking like a project), or another location. `loomy init my-project` creates the folder if it doesn't exist.
- End of the questionnaire: `cd` reminder when the project is elsewhere than the starting folder, `loomy start` highlighted, and an offer to open the lead agent session right away, in the project folder.
- README: quick start without the `mkdir` step.

### Fixed
- A word longer than a box's width (a path, for example) overflowed it: it is now cut.

## 0.1.12 — 2026-09-24

### Added
- **AI files visibility** (`AGENTS.md`, `CLAUDE.md`, `.ai/`, `.claude/`, `.loomy/`, `START.md`), chosen in the questionnaire and changeable with `loomy privacy`:
  - **versioned** with the project (default; recommended for a private repository);
  - **local**: excluded through `.git/info/exclude`, invisible in the repository;
  - **separate private repository**: excluded from the project and backed up in a private GitHub repository `<project>-ai` (or any URL with `--remote`), which only tracks these files, directly in the project folder. `loomy privacy sync` backs up, `loomy privacy restore` gets them back on another machine.
  The default depends on the GitHub repository visibility. Files still tracked are flagged, with the command to stop tracking them without deleting them. `loomy status` flags a late backup or a missing exclusion.
- The brief passes the mode to the lead agent: never force-add these files, and back up the private repository at the end of each step.

## 0.1.11 — 2026-09-24

### Added
- `loomy uninstall`: the uninstall command for each install found, and how to remove Loomy from a project.
- `loomy help <command>`: help for one command.

### Changed
- **Larger phase timeline**: ten wide boxes (█ done, ▓ in progress, ░ upcoming) across the full width, and the current phase name under its box.
- Commands find the nearest Loomy project by walking up from the current folder: a project can live in a subfolder of a Git repository, and `loomy status`, `start`, `brief` and delegations find it from any subfolder.

### Fixed
- `loomy brief` outside a Loomy project created an isolated brief: it now points to `loomy init`.
- Redoing the questionnaire midway reset the phase to "Discovery": the current phase is kept.
- `loomy init` in the home folder or at the disk root is refused.
- `loomy update --help` ran the update.

## 0.1.10 — 2026-09-24

### Added
- **Install detection**: `loomy version --all` and `loomy doctor` list each `loomy` in the PATH (Homebrew, npm, bun, shell script), show the one in use and give the command to remove the others. `loomy version` and `loomy update` flag when there are several.
- `loomy init`, `brief`, `start`, `status`, `watch` and `doctor` clear the screen before printing (interactive terminal only; `LOOMY_NO_CLEAR=1` to keep the history).

### Changed
- `loomy update` with npm reinstalls into the same folder as the original install, even if the active Node version changed (nvm).
- README: one command per block, to copy the right one directly (quick start in steps, one install method per block, plans, CLI install).

### Fixed
- `loomy start` failed when opening the session ("tool_label?: unbound variable") with macOS bash outside a UTF-8 locale. Every variable followed by an accented character is checked by the tests, which also run `loomy start` in the C locale.

## 0.1.9 — 2026-09-24

### Fixed
- An npm install made with Homebrew's Node (`/opt/homebrew/lib/node_modules`) was taken for a Homebrew install: `loomy update` then ran `brew upgrade` and failed. Detection checks `node_modules` first, and only keeps Homebrew for an installed formula (`Cellar`).
- `loomy update` calls Homebrew with the full formula name (`eydenn/tap/loomy`) and, on failure, shows the detected method and the command to run by hand.

## 0.1.8 — 2026-09-24

### Added
- **`loomy start`**: starts or resumes the lead agent session. It detects a previous session of the project on the machine and offers to resume it (`claude --continue`, `codex resume --last`) or open a new one with the prompt suited to the phase: bootstrap start, resume at the recorded phase, or everyday work. `--resume`, `--new`, `--print`; in print mode, instructions for the desktop apps.
- **`loomy init` on a project already set up**: instead of refusing, offers to resume, update, redo the questionnaire or reset. `--update` (project Loomy files upgraded; brief, phase and log kept) and `--reset` (bootstrap started over, old answers as defaults) options.
- `loomy update` reminds you to upgrade each project; `loomy status` flags a project left on an older version.

### Changed
- **Guided phases** in `loomy status` and `loomy watch`: one-line timeline (●━◉━○…), current phase, what the lead agent does and "Your turn:" what the user must do; notes when activity or AI files are still empty. Single source: `scripts/lib/phases.sh`.
- `START.md` asks the lead agent to record each phase before any other action and to tell the user what it expects from them.
- README: new "Moving your project forward" section (open or resume the session in the terminal or the apps, phases and the user's role, everyday development, update and reset); what is really live in the tracking.

### Fixed
- `loomy start` and reading the phase failed on a project that hadn't recorded any phase yet.
- The "Other" project type showed as "other" in `loomy status`.
- Sessions are found on the project's real path (symlinks resolved), as Claude and Codex record them.

## 0.1.7 — 2026-09-24

### Changed
- **Ideal requirement: Claude Code and Codex installed in the terminal.** `loomy doctor` shows each detected CLI with its location; for a missing CLI, it gives the official install commands (recommended installer, Homebrew or npm alternative) and the first login. `loomy doctor --fix` offers to run the install.
- README: ideal requirements detailed, with the install commands of both CLIs.

## 0.1.6 — 2026-09-24

### Changed
- Loomy's description rewritten everywhere (help, README, npm, GitHub, Homebrew formula): Loomy starts and structures projects (questionnaire, agent-ready structure), then moves them forward (lead agent and dedicated roles, live tracking).
- `loomy init` is described for what it does: create or set up a project, new or existing.

## 0.1.5 — 2026-09-24

### Fixed
- A bun install in a custom folder (`BUN_INSTALL`) was recognised as an npm install: `loomy update` then used npm instead of bun.
- Tests: the install method (npm, bun, Homebrew) is checked for each location.

## 0.1.4 — 2026-09-24

### Changed
- **A single style for every command**: logo, `┌` opening line, `◇` sections in capitals, purple `│` guide line and `└` closing line with the useful shortcuts. Applies to `loomy status` and `loomy watch`, `loomy doctor`, `loomy route`, `loomy worktrees` and `loomy init --no-wizard`, on top of the questionnaire and help.
- `loomy status`: the phase timeline, which overflowed, becomes a progress bar with the current phase and the next ones.
- Messages point to the `loomy` commands (`loomy route`, `loomy doctor`) rather than the internal scripts.
- Outputs meant for machines or agents stay plain text: `loomy log`, `loomy config list`, `loomy version`, bridge messages, `loomy route markdown`.

## 0.1.3 — 2026-09-24

### Changed
- **`loomy` help** structured like the questionnaire: logo, Project / Tracking / Machine groups, commands in bold, arguments in colour, descriptions aligned and wrapped to the terminal width (under the command below 80 columns). Written to standard output, without colours when redirected.
- `--help` works for every command, including `log`, `config`, `delegate` and `worktrees`.

### Fixed
- `loomy worktrees --help` created two worktrees named "--help": help is now handled, and a task name must start with a letter or a digit.
- The help still mentioned `loomy route json`, which was removed.

## 0.1.2 — 2026-09-24

### Changed
- **New questionnaire rendering**, without dependencies (gum is no longer used):
  - questions grouped by theme (Project, Requirements, AI team, Deliverables, Plans), finished groups folded on one line;
  - each question as a card: why it matters, the options, and a "What it implies" box following the hovered option;
  - back to the previous question with ←, answer already given kept;
  - recap and next steps in the same style.
- **Logo**: terminal-style pixel grid, in the README (light and dark themes) and at the top of `loomy` commands (half blocks, prompt and cursor in purple).
- `loomy doctor --live` tests every model of each installed CLI; a failure only blocks for a model used by the project.
- README: Method, Role and Model columns without wrapping; update summarised under the install table.

### Fixed
- An empty folder was detected as an "existing project" because of the `.gitignore` added by Loomy.
- Without a terminal (redirected output), the display wrote "/dev/tty: Device not configured".
- Tests: routing environments are really checked one by one; new test for going back in the questionnaire.

## 0.1.1 — 2026-09-24

### Fixed
- Homebrew install: since Homebrew 7, downloading happens in a sandbox without access to the macOS keychain, and the private repository could no longer be cloned. The formula now gets the GitHub token through `HOMEBREW_GITHUB_API_TOKEN`, only for the download; `loomy update` provides it automatically from `gh auth token`.

## 0.1.0 — 2026-09-24

First pre-release, 100% terminal.

### Content
- **`loomy` command**: `init`, `brief`, `doctor`, `route`, `delegate`, `status`, `watch`, `log`, `config`, `worktrees`, `update`, `version`.
- **Install**: Homebrew (private tap), npm, bun (release archive) and shell script. `loomy update` detects the method used.
- **Questionnaire** (`loomy init`, `loomy brief`): twelve questions in French, each with the consequence of each choice; a thirteenth, the first time, for the Claude and ChatGPT plans. Non-interactive mode (`--yes`, `--answers`) and display with or without gum.
- **Check** (`loomy doctor`): minimum CLI versions, Codex CLI shipped with the ChatGPT and Codex apps, guided fixes (`--fix`) and a real call to each routed model (`--live`).
- **Lead agent + roles routing**: the lead agent on the best model, eight roles on the cheapest reliable model and effort, three budget profiles, four environments (full Claude, full Codex, hybrid with either one as lead) and automatic fallback when a CLI is missing. Rationale in `docs/MODEL_CATALOG.md`.
- **Bridges**: `delegate-to-codex.sh` (writing roles in the `workspace-write` sandbox, the others read-only) and `delegate-to-claude.sh` (read-only).
- **Log** (`.loomy/logs/events.jsonl`, local, excluded from Git): start and end of each delegation with role, model, effort, duration, tokens and cost (real for Claude, estimated for Codex), and phase changes.
- **Live tracking in the terminal** (`loomy status`, `loomy watch`): phases, running delegations with their timer, cost per model, plans (API cost, or value consumed against the subscription price), latest delegations, Git.
- **Test suite** (`tests/run.sh`): every command in real conditions, without network or token, thanks to `claude` and `codex` doubles.
