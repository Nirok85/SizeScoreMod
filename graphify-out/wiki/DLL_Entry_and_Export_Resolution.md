# DLL Entry and Export Resolution

> 9 nodes · cohesion 0.25

## Key Concepts

- **DllMain()** (6 connections) — `native/SizeScoreHook.cpp`
- **CmdEnsureHook()** (4 connections) — `native/SizeScoreHook.cpp`
- **find_export_by_prefix()** (4 connections) — `native/SizeScoreHook.cpp`
- **HMODULE** (3 connections)
- **read_ue4ss_version()** (3 connections) — `native/SizeScoreHook.cpp`
- **BOOL** (1 connections)
- **DWORD** (1 connections)
- **FARPROC** (1 connections)
- **LPVOID** (1 connections)

## Relationships

- [Native Hook Core and Docs](Native_Hook_Core_and_Docs.md) (5 shared connections)
- [Native IPC and Multiplier State](Native_IPC_and_Multiplier_State.md) (1 shared connections)

## Source Files

- `native/SizeScoreHook.cpp`

## Audit Trail

- EXTRACTED: 15 (100%)
- INFERRED: 0 (0%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*