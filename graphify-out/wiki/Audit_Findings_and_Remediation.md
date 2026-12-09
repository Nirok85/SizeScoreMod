# Audit Findings and Remediation

> 26 nodes · cohesion 0.12

## Key Concepts

- **Finding 4: build_stamp=__TIMESTAMP__ and SHA-256 Freshness** (8 connections) — `AUDIT.txt`
- **AUDIT.txt Project Audit Report (17 findings, all fixed)** (8 connections) — `AUDIT.txt`
- **AUDIT_REVIEW.txt Quality Review of the Audit Fixes** (8 connections) — `AUDIT_REVIEW.txt`
- **Finding 15: CmdDisable Export (disabled_by_lua)** (6 connections) — `AUDIT.txt`
- **2026-12-09 Full Audit & Fixes Entry** (6 connections) — `MODLOG.md`
- **Review 2: Repository Still Contains Stale SizeScoreHook.dll** (5 connections) — `AUDIT_REVIEW.txt`
- **Finding 1: std::function Type-Punning UB in Callback** (5 connections) — `AUDIT.txt`
- **Residual Deliberate Limitations (fail-closed on engine update)** (4 connections) — `AUDIT.txt`
- **Finding 8: Heavy Game-Thread Work Every 250 ms** (4 connections) — `AUDIT.txt`
- **Policy Fix Summary (supports_mods, LAN opt-in, session cache)** (4 connections) — `MODLOG.md`
- **Reliability Fix Summary (ensure_runtime_dir, CmdDisable, build_stamp)** (4 connections) — `MODLOG.md`
- **Finding 1b: Export Name Prefix-Scan Fallback (find_export_by_prefix)** (3 connections) — `AUDIT.txt`
- **Finding 3: Hardcoded FFrame Offsets and Positional OutParm Fallback** (3 connections) — `AUDIT.txt`
- **Finding 2: Missing Test of the Real FFrame& Path** (3 connections) — `AUDIT.txt`
- **Review 7: Minor C++ Notes (g_outparam_mode, find_export_by_prefix)** (3 connections) — `AUDIT_REVIEW.txt`
- **Review 4: read_session_info_cached Ignores GameState Object Change** (3 connections) — `AUDIT_REVIEW.txt`
- **Review 5: __TIMESTAMP__ Means Source mtime, Not Compile Time** (3 connections) — `AUDIT_REVIEW.txt`
- **Finding 5: Dead supports_mods Field** (3 connections) — `AUDIT.txt`
- **Finding 17: Compiled DLL Kept in Source Tree with Freshness Check** (2 connections) — `AUDIT.txt`
- **read_session_info_cached + State.SessionCache** (2 connections) — `AUDIT.txt`
- **Review 6: SizeScoreTestInvokeCallback Always Returns FRAME_STATUS_OK** (2 connections) — `AUDIT_REVIEW.txt`
- **Finding 7: ensure_runtime_dir() Before Native File I/O** (2 connections) — `AUDIT.txt`
- **Config Split Fix Summary** (2 connections) — `MODLOG.md`
- **Native ABI Safety Fix Summary** (2 connections) — `MODLOG.md`
- **DLL Source SHA-256 Freshness Check** (2 connections) — `README.md`
- *... and 1 more nodes in this community*

## Relationships

- [Native Hook Core and Docs](Native_Hook_Core_and_Docs.md) (6 shared connections)
- [Session Policy and Installer](Session_Policy_and_Installer.md) (6 shared connections)
- [Test Harness and Build](Test_Harness_and_Build.md) (5 shared connections)
- [Lua Runtime Main Loop](Lua_Runtime_Main_Loop.md) (3 shared connections)
- [Pure Size Math and Policy](Pure_Size_Math_and_Policy.md) (1 shared connections)

## Source Files

- `AUDIT.txt`
- `AUDIT_REVIEW.txt`
- `MODLOG.md`
- `README.md`

## Audit Trail

- EXTRACTED: 47 (78%)
- INFERRED: 13 (22%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*