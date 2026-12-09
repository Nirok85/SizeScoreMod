# Native Hook Core and Frame Parser

> 39 nodes · cohesion 0.07

## Key Concepts

- **SizeScoreHook.cpp** (36 connections) — `native/SizeScoreHook.cpp`
- **test_native_hook.cpp** (15 connections) — `tests/test_native_hook.cpp`
- **process_frame_core()** (9 connections) — `native/SizeScoreHook.cpp`
- **extract_and_validate_frame_seh()** (7 connections) — `native/SizeScoreHook.cpp`
- **FScriptArray** (5 connections) — `native/SizeScoreHook.cpp`
- **FOutParmRec** (4 connections) — `native/SizeScoreHook.cpp`
- **FOutParmRec** (4 connections) — `tests/test_native_hook.cpp`
- **wmain()** (4 connections) — `tests/test_native_hook.cpp`
- **is_canonical_ptr()** (3 connections) — `native/SizeScoreHook.cpp`
- **is_valid_mem()** (3 connections) — `native/SizeScoreHook.cpp`
- **wchar_t** (3 connections)
- **read_file_str()** (3 connections) — `tests/test_native_hook.cpp`
- **write_file_utf8()** (3 connections) — `tests/test_native_hook.cpp`
- **apply_scale()** (2 connections) — `native/SizeScoreHook.cpp`
- **record_recent()** (2 connections) — `native/SizeScoreHook.cpp`
- **SizeScoreTestEvaluateFrame()** (2 connections) — `native/SizeScoreHook.cpp`
- **stdint** (2 connections)
- **stdio** (2 connections)
- **stdlib** (2 connections)
- **string** (2 connections)
- **MockFFrame** (2 connections) — `tests/test_native_hook.cpp`
- **wchar** (2 connections)
- **windows** (2 connections)
- **assert** (1 connections)
- **functional** (1 connections)
- *... and 14 more nodes in this community*

## Relationships

- [Native Multiplier State and IPC](Native_Multiplier_State_and_IPC.md) (11 shared connections)
- [UE4SS ABI and DLL Entry](UE4SS_ABI_and_DLL_Entry.md) (5 shared connections)
- [Documentation Policy and Test Harness](Documentation_Policy_and_Test_Harness.md) (5 shared connections)
- [Frame Validation Status Codes](Frame_Validation_Status_Codes.md) (1 shared connections)
- [Native Point Event Buffer](Native_Point_Event_Buffer.md) (1 shared connections)
- [Native Rounding Mode Enum](Native_Rounding_Mode_Enum.md) (1 shared connections)
- [Test Mock ScriptArray Struct](Test_Mock_ScriptArray_Struct.md) (1 shared connections)

## Source Files

- `native/SizeScoreHook.cpp`
- `tests/test_native_hook.cpp`

## Audit Trail

- EXTRACTED: 77 (96%)
- INFERRED: 3 (4%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*