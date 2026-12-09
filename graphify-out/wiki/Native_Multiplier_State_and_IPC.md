# Native Multiplier State and IPC

> 18 nodes · cohesion 0.12

## Key Concepts

- **PlayerEntry** (10 connections) — `native/SizeScoreHook.cpp`
- **CmdSyncMultipliers()** (6 connections) — `native/SizeScoreHook.cpp`
- **make_runtime_path()** (6 connections) — `native/SizeScoreHook.cpp`
- **CmdConfigure()** (4 connections) — `native/SizeScoreHook.cpp`
- **find_entry()** (4 connections) — `native/SizeScoreHook.cpp`
- **clamp_mult()** (3 connections) — `native/SizeScoreHook.cpp`
- **parse_hex_u64()** (3 connections) — `native/SizeScoreHook.cpp`
- **trim_crlf()** (3 connections) — `native/SizeScoreHook.cpp`
- **CmdWriteStats()** (2 connections) — `native/SizeScoreHook.cpp`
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

- [Native Hook Core and Frame Parser](Native_Hook_Core_and_Frame_Parser.md) (11 shared connections)
- [UE4SS ABI and DLL Entry](UE4SS_ABI_and_DLL_Entry.md) (1 shared connections)

## Source Files

- `native/SizeScoreHook.cpp`

## Audit Trail

- EXTRACTED: 31 (100%)
- INFERRED: 0 (0%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*