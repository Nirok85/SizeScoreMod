# Native IPC and Multiplier State

> 19 nodes · cohesion 0.13

## Key Concepts

- **PlayerEntry** (10 connections) — `native/SizeScoreHook.cpp`
- **CmdSyncMultipliers()** (7 connections) — `native/SizeScoreHook.cpp`
- **make_runtime_path()** (7 connections) — `native/SizeScoreHook.cpp`
- **ensure_runtime_dir()** (6 connections) — `native/SizeScoreHook.cpp`
- **CmdConfigure()** (5 connections) — `native/SizeScoreHook.cpp`
- **find_entry()** (4 connections) — `native/SizeScoreHook.cpp`
- **clamp_mult()** (3 connections) — `native/SizeScoreHook.cpp`
- **CmdWriteStats()** (3 connections) — `native/SizeScoreHook.cpp`
- **parse_hex_u64()** (3 connections) — `native/SizeScoreHook.cpp`
- **trim_crlf()** (3 connections) — `native/SizeScoreHook.cpp`
- **wchar_t** (1 connections)
- **base_total** (1 connections) — `native/SizeScoreHook.cpp`
- **carry** (1 connections) — `native/SizeScoreHook.cpp`
- **hits** (1 connections) — `native/SizeScoreHook.cpp`
- **label** (1 connections) — `native/SizeScoreHook.cpp`
- **mult** (1 connections) — `native/SizeScoreHook.cpp`
- **ps_addr** (1 connections) — `native/SizeScoreHook.cpp`
- **scaled_total** (1 connections) — `native/SizeScoreHook.cpp`
- **size_val** (1 connections) — `native/SizeScoreHook.cpp`

## Relationships

- [Native Hook Core and Docs](Native_Hook_Core_and_Docs.md) (13 shared connections)
- [DLL Entry and Export Resolution](DLL_Entry_and_Export_Resolution.md) (1 shared connections)

## Source Files

- `native/SizeScoreHook.cpp`

## Audit Trail

- EXTRACTED: 36 (97%)
- INFERRED: 1 (3%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*