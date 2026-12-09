# UE4SS ABI and DLL Entry

> 9 nodes · cohesion 0.22

## Key Concepts

- **DllMain()** (6 connections) — `native/SizeScoreHook.cpp`
- **CmdEnsureHook()** (4 connections) — `native/SizeScoreHook.cpp`
- **set_abi_status()** (4 connections) — `native/SizeScoreHook.cpp`
- **read_ue4ss_version()** (3 connections) — `native/SizeScoreHook.cpp`
- **HMODULE** (2 connections)
- **BOOL** (1 connections)
- **DWORD** (1 connections)
- **LONG** (1 connections)
- **LPVOID** (1 connections)

## Relationships

- [Native Hook Core and Frame Parser](Native_Hook_Core_and_Frame_Parser.md) (5 shared connections)
- [Documentation Policy and Test Harness](Documentation_Policy_and_Test_Harness.md) (1 shared connections)
- [Native Multiplier State and IPC](Native_Multiplier_State_and_IPC.md) (1 shared connections)

## Source Files

- `native/SizeScoreHook.cpp`

## Audit Trail

- EXTRACTED: 14 (93%)
- INFERRED: 1 (7%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*