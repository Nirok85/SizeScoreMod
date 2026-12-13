# SizeScoreMod 1.1.4 — Remediation Log (English)

Audit: [`AUDIT_1.1.4_RU.txt`](AUDIT_1.1.4_RU.txt) — 22 findings (6 HIGH, 10 MEDIUM, 6 LOW).
Task: [`AUDIT_FIX_PROMPT_1.1.4_EN.txt`](AUDIT_FIX_PROMPT_1.1.4_EN.txt).
Baseline working tree: commit `0e835df` (v1.1.3) plus uncommitted v1.1.4 changes.
Scope: Lua runtime, scoring math, session policy, native IPC contract usage, installer,
Thunderstore publisher, tests and versioned documentation.
**No publication, upload, push, release or commit was performed.**

Status vocabulary used below:

* **FIXED** — defect confirmed against the current source and corrected, with a
  regression test that fails on the old behaviour.
* **FIXED (fail-closed)** — the conditional scenario could not be reproduced without the
  game running; the code now refuses to scale unless the condition is provably safe, and
  the fallback path is covered by a mocked test.
* **MITIGATED + documented limitation** — the guarantee is enforced as far as the toolchain
  allows; the remaining gap is stated explicitly.

No finding was marked "not reproducible": every item was confirmed in the current source,
and the audit's own in-memory Lua probes were re-run as tests against the fixed code.

---

## HIGH

### 01 — Multiplier update can become permanently unacknowledged · FIXED
`Mod/SizeScoreMod/Scripts/main.lua` — `push_native_multipliers`, `next_payload_gen`, state fields
`LastSentMultGen` / `LastSentMultSig` / `PendingMultSig` / `MultAckUnknown`.

Root causes: (a) the content-signature dedup compared against the last **acknowledged**
payload, so returning to roster A was silently skipped while the generation opened for B was
still unresolved; (b) the retry reused `MultGen + 1`, a generation the native side may
already have accepted.

Fix: the generation of the last **sent** payload is tracked separately from the last
acknowledged one. While a generation is unresolved the content signature never suppresses a
retry, and a retry of identical content reuses the same generation (idempotent) while
different content always takes `max(acknowledged, sent) + 1`. `PendingMultGen` /
`PendingMultSinceTick` are cleared only on an acknowledgement for the matching generation.
Both cases — the DLL accepted B, or it rejected B — end in a fresh acknowledged payload A
before `MULT_STALE_DISARM_TICKS`; a genuinely unresolvable generation still fails closed via
the existing stale timer and `CmdDisable`.

Regression: `test_main_integration.lua` "AUDIT-01" block — arms the hook, changes the roster
to B while every acknowledgement is dropped, returns to A, and asserts A is re-sent, acked and
that `native_multipliers_stale` never fires (`sync_mult_calls >= 3`).

### 02 — Config read error is mistaken for a missing config · FIXED
`main.lua` — `read_user_config_file`; `size_math.lua` defaults unchanged.

Fix: `io.open` now captures `err, errno`. Only a confirmed absence (`errno == 2` / "no such
file") is treated as "no user overrides". Permission, sharing, I/O and every other failure
return `config_unreadable: <message> (errno=N)`, so `load_config()` keeps the last valid
settings on reload and forces `enabled=false` on first load.

Regression: "AUDIT-02" block — confirmed absence applies defaults without an error; access
denied (errno 13) fails closed and never arms the native side with defaults; a reload failure
keeps the last valid settings and never logs `scoring=active`; a sharing violation (errno 32)
behaves identically and a later reload succeeds (`config reloaded`).

### 03 — Quick disable/enable can leave native scoring disabled · FIXED
`main.lua` — `push_native_config`, `ConfigAckUnknown`, `note_sync_failure`/`note_ack`.

Fix: a command that was written but whose reply could not be read (stale seq, read failure,
foreign instance, command error, generation mismatch) is recorded as **unknown state**
(`ConfigAckUnknown`). While it is set, the content signature cannot suppress a resend: a
fresh payload with the current `enabled` value is sent with a generation higher than
everything ever sent, and only a fresh acknowledgement clears the flag.

Regression: "AUDIT-03" block — disables with a dropped reply (native applied `enabled=0`),
re-enables immediately, asserts `enabled=1` is restored, at least two configure calls occur
and no `config_gen_stale` is logged.

### 04 — Lost config acknowledgement can wedge `config_gen_stale` · FIXED
`main.lua` — `next_payload_gen`, `LastSentConfigGen` / `LastSentConfigSig`; native rules
confirmed in `SizeScoreHook.cpp` (`parsed.config_gen < g_config.config_gen` is stale; an equal
generation is only re-accepted with compatible content).

Fix: the candidate generation is `max(acknowledged, sent) + 1` for new content and the last
sent generation for an identical retry, so different content never reuses a generation the
DLL may already have accepted.

Regression: "AUDIT-04" block — accepts generation N with a dropped reply, changes `rounding`
again, and asserts recovery at a generation `> N` with no `config_gen_stale`. The native mock
now models the real stale/equal-generation rules, so the test cannot pass by accident.

### 05 — World transition can read another session's policy · FIXED (fail-closed)
`main.lua` — `resolve_session_subsystem`, new `object_in_world`.

The GameInstance-scoped lookup is authoritative by construction and is additionally
same-world checked when the world is readable. The global `FindFirstOf("OnlineSessionSubsystem")`
fallback is now accepted **only** when it is provably in the current world; otherwise the
session state is unverified and scaling stays blocked (`no_subsystem` → fail-closed) with a
one-shot explanation in the log.

Evidence: the game was not run, so the transition itself was not observed. The code no longer
depends on an unprovable lookup, and the mocked MED-19/AUDIT-05 tests cover both directions
(unprovable fallback refused; same-world fallback consumed; the GI-resolved subsystem still
wins).

### 06 — Whitespace-only SessionTag passes the private-lobby policy · FIXED
`size_math.lua` — `normalize_session_tag`, `evaluate_session_policy`, `main.lua` tag conversion.

Fix: the tag is trimmed before validation; empty and whitespace-only values return
`session_tag_unknown_blocked`. `session_info.session_tag == ""` is no longer the only check.

Regression: `test_size_math.lua` AUDIT-06 — `""`, `"   "`, `"\t"`, `"\n"` all blocked with
that reason; a real tag still yields `private_lobby_allowed`.

---

## MEDIUM

### 07 — A failed stats write was treated as a lease refresh · FIXED
`main.lua` — `native_write_stats_proved`, `native_lease_refresh`, `verify_native_sync`.

Fix: `CmdWriteStats` returns a result count to Lua, so `pcall` success proves nothing. A lease
refresh and every command acknowledgement now require a readable `stats.txt` for **this**
instance whose `stats_seq` advanced past the last accepted value; otherwise the call reports
failure and the effective state is not extended.

Regression: "AUDIT-07" block — blocks stats writes for 45 ticks (~11 s, far beyond the 6 s
lease) and asserts `status.txt` reports `active=0`, then recovers to `active=1` when writes
resume.

### 08 — Background health polling could apply an old snapshot · FIXED
`main.lua` — new `accept_stats_snapshot`, used by `verify_native_sync`,
`apply_latched_native_state` and `refresh_after_data_reenable`.

Fix: one freshness rule — a numeric `stats_seq` strictly greater than `LastStatsSeq` — runs
before any snapshot mutates diagnostics, latches, acknowledgements or the effective state.
`LastStatsSeq` therefore never decreases.

Regression: "AUDIT-08" block — a crafted fresh snapshot with `restart_required=1` disarms the
hook, while the same latch at a lower `stats_seq` is ignored entirely on the background path.

### 09 — Detached body size absent from the roster change signature · FIXED (mocked evidence)
`main.lua` — `refresh_survivors` / `read_player_roster` now include the selected body class
identity (class name + parsed size) in the roster signature in mode 3 during an active round;
`MODE3_BODY_CLASS_PHASE` documents the gate.

Regression: "AUDIT-09" block — mode 3 with a non-survivor pawn, size taken from
`CurrentBodyClass`: x1.4 reaches the native roster, and changing only `CurrentBodyClass` to
x1.7 updates the roster within 2 ticks (previously only on the 4-tick periodic full scan).
Live-game confirmation of the engine's mode-3 body-change timing was not performed.

### 10 — A transient PlayerState failure could publish a partial roster · FIXED
`main.lua` — `refresh_survivors` / `read_player_roster`.

Fix: a slot that yields a **valid object without a readable address** is a transient failure,
not a departed player: the whole read is retried once inside the same tick and, if it still
fails, the roster is reported unreadable (`RosterReadOk=false`, `roster_unreadable`) and the
previous roster is kept — never a shortened authoritative snapshot. A genuinely departed
player is absent from the array or invalid and is removed normally.

Regression: "AUDIT-10" block — one unreadable `GetAddress` for one tick: no one-row roster is
published, `roster_unreadable` is reported, and the roster recovers without a restart.

### 11 — PlayerArray access outside protected reads · FIXED
`main.lua` — `read_player_roster`, `read_session_info`, `read_session_info_cached`.

Fix: the property, the array length and all entries are read inside one `pcall`; the length
must be a finite integer in `[0, 1024]`. A throwing getter now becomes a recoverable
`roster_unreadable` instead of aborting `sync_state` and eventually hitting `internal_error`.

Regression: "AUDIT-11" block — a metatable `PlayerArray` getter throws for several ticks: no
`internal_error`, `roster_unreadable` is reported, and recovery needs no restart.

### 12 — Failed/partial variation indexing could erase the size map · FIXED
`main.lua` — `load_variations_from_gs`, new state `VariationOwner` / `VariationGoodMap` /
`VariationGoodTick`, `VARIATION_EMPTY_GRACE_TICKS`.

Fix: a traversal that raises an error (or whose arrays are unreadable) is failed/partial and
never replaces the previous snapshot, and never sets `VariationsLoaded`. A complete traversal
with zero rows keeps the last known-good map for the same `GameState` for a bounded interval
(~10 s) and only then accepts a genuinely empty map. The snapshot is invalidated immediately
on a `GameState` change.

Regression: "AUDIT-12" block — complete index (`variables_indexed=1`), then an interrupted
traversal (map preserved, `indexing failed partially` logged), then a transiently empty
traversal (preserved), then a long empty period (accepted as `variables_indexed=0`).

### 13 — Lua and native scoring used different multiplier precision · FIXED
`size_math.lua` — `quantize_multiplier`, applied in `resolve_multiplier`
(`M.MULTIPLIER_DECIMALS = 4`, matching `format_invariant(mult, 4)` in the IPC).

Fix: the multiplier is rounded to the 4 decimals the native hook actually receives before it
is used for scoring, carry, roster snapshots, hysteresis or the HUD. 1.39999, 1.4 and 1.40001
all resolve to `1.4` and produce 63 points from 45 base points on both sides.

Regression: `test_size_math.lua` AUDIT-13 — quantization at the three values, agreement of the
quantized and exact path, and carry conservation (22 + 23 = 45) at the shared precision.

### 14 — Degraded fallback partially edited malformed scoring arrays · FIXED
`main.lua` — degraded LookState hook, `MAX_FRAME_ENTRIES = 1024` (mirrors
`MAX_ARRAY_ELEMENTS` in `SizeScoreHook.cpp`).

Fix: mismatched lengths, non-integral/negative counts and counts above 1024 reject the whole
frame before any `LookState` mutation; the old `math.min` prefix scaling is gone. Only affects
an explicitly enabled `allow_degraded_fallback`.

Regression: "AUDIT-14" block — 1/2, 2/1 and 1025/1025 frames leave the total and carry
untouched.

### 15 — Installer copied unrelated files from Scripts · FIXED
`Install-SizeScoreMod.ps1` — staging copy loop replaced with an explicit whitelist
(`main.lua`, `size_math.lua`, `config_defaults.lua`, `config.lua`).

Fix: only supported distributable scripts are staged; the user's `config.lua` is still taken
from the live installation (or the recovered copy) and substituted into staging.

Regression: installer scenario 32 — a source tree containing `debug.lua`, `config.lua.bak` and
a hidden `.local_secret` installs successfully, none of the stray files appear in the game
folder, and the user's `config.lua` is preserved across an upgrade.

### 16 — The local v1.1.3 ZIP was replaced · MITIGATED + documented limitation
`thunderstore/publish.ps1`, new `thunderstore/approved-artifacts.json`,
`tests/release_checks.py`; `thunderstore/PUBLISHING.md`.

Cause (now established): the approved 95,748-byte `1.1.3` ZIP was overwritten by a local
`-Build` run at the same version after the Thunderstore README was edited. The approved bytes
are **not recoverable** and are not claimed to be; the registry records the replacement file
with an explicit `superseded` note describing the lost artifact and its hash.

Fix: a durable per-version approved-artifact registry (file, size, SHA-256, superseded flag).
`-Check` verifies the kept artifact read-only; `-Build` fails on a non-superseded hash
mismatch unless the change is explicitly approved; `-ReplaceArtifact` is required to overwrite
a same-version artifact with different bytes and `-RecordArtifact` is required to approve the
new bytes; a different version always writes to its own path; default publish mode compares
timestamp-independent content digests and refuses to upload content that differs from the
approved artifact.

Limitation: `tcli` stamps build timestamps into ZIP entries, so two builds of identical
content are not byte-identical. Byte identity is therefore guaranteed for the **kept**
artifact and for content digests, not for a fresh temporary build; this is documented in
`PUBLISHING.md` and in the registry file.

Evidence: the gate was exercised in the refusing direction (default publish refused a
changed-content build, naming both content digests and both ZIP hashes), and the rebuilt
artifact was then approved explicitly (`-Build -ReplaceArtifact -RecordArtifact`).
New 1.1.4 artifact: 103,706 bytes, SHA-256
`282b2439a70be0a3d844db4a97c5cd32902abc40d9becdd86c9178d7f19dfcfd`. `-Check` → exit 0.

---

## LOW

### 17 — Floating-point midpoint normalization inconsistent · FIXED
`size_math.lua` — `normalize_size_key`.

Rule (documented in the function): decimal half-away-from-zero at 2 decimal places, with a
1e-9 tolerance on the scaled value so a true decimal midpoint is not rounded down by binary
representation error; a value whose key would round to zero is rejected. Applied identically
to numeric and numeric-string inputs.

Regression: `test_size_math.lua` AUDIT-17 — 1.005→"1.01", 1.015→"1.02", 0.004→nil, 0→nil,
negative→nil, 1.0/0.5/1.4/1.25 unchanged, numeric and string inputs identical.

### 18 — SearchTag_37 substring check could block longer tags · FIXED (identifier match)
`size_math.lua` — `NO_MODS_SESSION_TAG`, `session_tag_blocks_mods`, used by
`evaluate_session_policy`; `main.lua` tag conversion unchanged.

The tag grammar was not observed in a running game. The check now matches the identifier:
`SearchTag_37` and a list containing it are blocked, `SearchTag_370` is not, and a concatenated
`SearchTag_37_SearchTag_5` stays blocked (fail-closed). The exact `SearchTag_37` restriction
is preserved.

Regression: `test_size_math.lua` AUDIT-18 — exact tag blocked, `SearchTag_370` allowed,
list containing the exact tag blocked, unrelated tag allowed, concatenated form blocked.

### 19 — Logs and toggle response could imply scoring is active while blocked · FIXED
`main.lua` — session-policy log, new authoritative `Scoring state:` line, console `toggle`
and `status` replies, `State.EffectiveActive`.

Fix: the preliminary verdict is logged as `Session policy: … (preliminary; …)`; one
authoritative `Scoring state: switch=… allowed=… reason=… scoring=active|inactive` line is
emitted only after roster/native confirmation. `sizescore toggle` replies
`switch=…; scoring=… (reason=…, pending native acknowledgement)` and `sizescore status`
includes `switch=` and `scoring=` alongside `allowed`.

Regression: "AUDIT-19" block — with `enabled=false`, two toggles end in `switch=on` /
`scoring=inactive` / `disabled_by_config`, no reply claims `scoring=active`, and the
authoritative line exists.

### 20 — ZIP validation did not compare manifest description and website URL · FIXED
`thunderstore/publish.ps1` — `Assert-PackageZip`; `tests/release_checks.py`.

Fix: `manifest.json` `description` and `website_url` are compared (ordinal) with the values
from `thunderstore.toml` used to build the package, in addition to the existing identity,
version and dependency comparisons; validation runs before any upload.

Regression: `release_checks.py` finding-20 scenarios — a ZIP with only the description changed
and one with only `website_url` changed are each rejected with a message naming the field; a
valid package passes.

### 21 — v1.1.4 release notes and READMEs contradicted the artifacts · FIXED
`CHANGELOG.md`, `MODLOG.md`, `README.md`, `README.en.md`, `README.zh-CN.md`,
`thunderstore/PUBLISHING.md`.

The previous 1.1.4 notes claimed the code and DLL were byte-identical to 1.1.3. That was
already inaccurate for the DLL (rebuilt with a new embedded version marker) and became wrong
once this remediation changed the Lua runtime, installer, publisher and tests. The notes now
state explicitly what changed, distinguish a rebuilt DLL/marker from changed gameplay logic,
and list the audit. All three READMEs name v1.1.4 as current, mention the new audit and its
remediation log, and no longer hardcode a release tag that this task neither created nor
verified; per-version download artifacts are referred to generically. The archived ZIP hashes
and the artifact-integrity history are recorded in `MODLOG.md` and the registry.

No remote (GitHub/Thunderstore) state is asserted: none was checked in this task.

### 22 — Packaging test gate accepted a reduced check count · FIXED
`tests/run_tests.py` — `RELEASE_CHECKS_EXPECTED`, `release_check_count_gate` + self-test.

Fix: the `RELEASE CHECKS PASSED (n)` count is compared with an exact expected value, so
deleting a packaging scenario turns the suite red. The gate itself is self-tested against
fabricated `0`, a reduced count and a missing summary line.

Regression: the self-test runs on every suite invocation; the real run prints
`RELEASE CHECK COUNT OK (234 == 234)`.

---

## Files changed

| Area | Files |
|---|---|
| Lua runtime / policy / math | `Mod/SizeScoreMod/Scripts/main.lua`, `Mod/SizeScoreMod/Scripts/size_math.lua` |
| Native artifacts | `native/build.bat` (version source only), `Mod/SizeScoreMod/bin/SizeScoreHook.dll`, `…/SizeScoreHook.sha256` (rebuilt: embedded marker) |
| Installer | `Install-SizeScoreMod.ps1` |
| Publisher / packaging | `thunderstore/publish.ps1`, `thunderstore/approved-artifacts.json` (new), `thunderstore/PUBLISHING.md` |
| Tests | `tests/run_tests.py`, `tests/release_checks.py`, `tests/test_main_integration.lua`, `tests/test_size_math.lua`, `tests/test_native_hook.cpp`, `tests/test_ue4ss_registration.cpp` |
| Versioned docs | `CHANGELOG.md`, `MODLOG.md`, `README.md`, `README.en.md`, `README.zh-CN.md`, `thunderstore.toml`, `thunderstore/README.md` |
| Untracked inputs (not modified) | `AUDIT_1.1.4_RU.txt`, `AUDIT_FIX_PROMPT_1.1.4_EN.txt`, `SIZE_SCORE_MOD_FIX_PROMPT.txt`, `PROJECT_AUDIT.txt` |

No native C++ game logic was changed in this remediation; the DLL was rebuilt so its embedded
`SIZESCORE_MOD_VERSION` marker matches 1.1.4.

## Commands run and results

| Command | Result |
|---|---|
| `python tests\run_tests.py --game-dir "C:\Program Files (x86)\Steam\steamapps\common\MECCHA CHAMELEON"` | **exit 0** — `ALL PYTHON, LUA, INSTALLER, NATIVE C++ AND RELEASE-PACKAGING TESTS PASSED` |
| `native\build.bat` | exit 0 — `SIZESCORE_MOD_VERSION=1.1.4` embedded; previous pair preserved in `native\build\previous` |
| `python tests\release_checks.py --root .` | exit 0 — `RELEASE CHECKS PASSED (234)` |
| `.\thunderstore\publish.ps1 -Check` | exit 0 — `PACKAGE CHECK PASSED`, approved artifact verified, nothing uploaded |
| `.\thunderstore\publish.ps1 -Build -ReplaceArtifact -RecordArtifact` | exit 0 — `PACKAGE BUILD PASSED`, registry updated |
| `.\thunderstore\publish.ps1` (default mode, before approval) | exit 1 — refused to upload changed content and named both digests (finding 16 gate) |
| `git diff --check` | exit 0 (only benign CRLF-normalization warnings for `graphify-out/*`) |

Exact test counts from the final run: `SizeMath checks=264 failures=0`,
`MainIntegration checks=404 failures=0`, `Native hook C++ checks PASSED (39 in-process
scenarios …)`, `NATIVE SCENARIO COUNT OK (39 == 39)`, `UE4SS registration C++ checks PASSED
(5 modes; exact set [1, 2, 3, 4, 5])`, `REAL UE4SS.dll OFFLINE GATE OK … FileVersion 4.0.0.0`,
`DLL source, build-script, manifest & embedded-fingerprint gate OK`,
`INSTALLER TESTS PASSED (32 == 32 scenarios)`, `RELEASE CHECKS PASSED (234)`,
`RELEASE CHECK COUNT OK (234 == 234)`. No fatal gate skips and no downgrade warnings; the
comma-locale native scenario remained an optional gate and ran.

## Known limitations / not verified

* **No game session was run.** The audit ran none, and this remediation ran none. Everything
  above is verified by the mock-driven suites, the offline UE4SS gate and static/behavioural
  tests; live in-game scoring, two real concurrent game processes, real in-game
  UE4SS registration/loading and a real Thunderstore upload remain unverified.
* **Finding 05** (world-transition session ownership) is fixed fail-closed, but the actual
  engine transition behaviour was not observed; no claim is made that the scenario occurs.
* **Finding 09** (mode-3 detached body timing) is verified against mocked PlayerState bodies,
  not against the engine's real body-change timing.
* **Finding 16**: the previously approved 1.1.3 bytes are gone; only their hash is recorded.
  Because `tcli` stamps build timestamps, byte-identical rebuilds are impossible and the
  guarantee is enforced on the kept artifact plus timestamp-independent content digests.
