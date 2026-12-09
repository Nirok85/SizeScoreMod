#include <windows.h>
#include <errno.h>
#include <limits.h>
#include <locale.h>
#include <math.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <functional>

// UE4SS v4 declares hook types as RC::Unreal::UObject / RC::Unreal::FFrame.
// We only need forward declarations: the callback receives references/pointers
// and never touches their members, so no engine headers are required. Using the
// exact std::function signature of UE4SS v4 avoids undefined behaviour.
namespace RC { namespace Unreal {
    class UObject;
    struct FFrame;
}}

// ===========================================================================
// IPC CONTRACT (config.cfg / multipliers.cfg / stats.txt)
//
// The runtime directory lives next to the DLL (<mod>\runtime). Files are shared
// by every process that loads the same installation, so two concurrently
// running game instances would otherwise clobber each other's acknowledgement
// state. The contract below is backward compatible:
//
//  * stats.txt always carries `instance_id=<hex>` (first line). stats.txt is
//    written atomically through a PER-PROCESS temp file
//    (`stats.<pid>.tmp`), so two instances can never truncate each other's
//    in-progress temp file.
//  * config.cfg / multipliers.cfg MAY carry an optional `instance_id=<hex>`
//    line. When present and it does not match this process's instance id, the
//    command is rejected with the NON-LATCHING status `foreign_config_instance`
//    (the previous, still-valid state is kept; nothing is latched, so a correct
//    file from this instance is accepted on the next poll). Files without the
//    line keep working exactly as before (single-instance / legacy layout).
//  * Lua learns the current instance id from stats.txt and may echo it into
//    both command files; it MUST then include that line in the file checksum
//    (the native hash covers every non-`checksum=` line).
//
// STATUS CLASSES (fail-closed, but restart only when the ABI is actually broken):
//  * ABI class  -> latches restart_required=1 + abi_ok=0: FFrame/layout/object
//                 invariants, out-param identity, out-param element-width
//                 verification, GameThread guard, SEH faults. Only a process
//                 restart clears this latch (g_abi_latched).
//  * data class -> never latches a restart: the offending frame (or entry) is
//                 skipped, warn_count/last_warn_status are updated
//                 (g_data_warn). If data anomalies repeat past
//                 DATA_WARN_LATCH_LIMIT consecutive frames the hook quarantines
//                 itself (stops scaling) and reports restart_kind=data; the new
//                 export CmdReenable clears that data-only latch. CmdReenable
//                 never clears an ABI latch.
//  * registration failures (missing export/version/SEH in registration) are
//    NOT latches: CmdEnsureHook can be retried after the loader situation
//    changes.
//
// The toolset/CRT is part of the ABI: stats.txt reports `toolset=` built from
// the compiler predefines (_MSC_VER + _ITERATOR_DEBUG_LEVEL). A UE4SS.dll that
// was built with a different toolset/STL without bumping its file version would
// otherwise be silently accepted.
// ===========================================================================

#ifndef SIZESCORE_SOURCE_SHA256
#define SIZESCORE_SOURCE_SHA256 "unknown"
#endif
#ifndef SIZESCORE_BUILD_SCRIPT_SHA256
#define SIZESCORE_BUILD_SCRIPT_SHA256 "unknown"
#endif
// L4: wall-clock stamps are deliberately NOT embedded. native/build.bat compiles
// with /Brepro, so two builds of identical inputs should be byte-identical; the
// authoritative freshness identity is source_sha256 + build_script_sha256
// (manifest and embedded markers), and this field only marks that the DLL was
// produced by a reproducible build.
#ifndef SIZESCORE_BUILD_STAMP
#define SIZESCORE_BUILD_STAMP "hash-based"
#endif

// Localized formatting/parsing (LC_NUMERIC) can be broken by a host process
// calling setlocale() with a comma decimal separator (L2). Everything that
// parses or prints floating point goes through the cached "C" locale.
#pragma comment(lib, "version.lib")

extern "C" {

struct FScriptArray {
    void* Data;
    int32_t Num;
    int32_t Max;
};

struct FOutParmRec {
    void* Property;
    uint8_t* PropAddr;
    FOutParmRec* Next;
};

enum RoundMode {
    ROUND_CARRY = 0,
    ROUND_NEAREST = 1,
    ROUND_FLOOR = 2,
    ROUND_CEIL = 3
};

struct PlayerEntry {
    uint64_t ps_addr;
    double mult;
    double size_val;
    double carry;
    int64_t base_total;
    int64_t scaled_total;
    int32_t hits;
    char label[40];
};

struct RecentEvent {
    uint64_t ps_addr;
    int32_t base_pts;
    int32_t scaled_pts;
    double mult;
    double carry_after;
};

struct RuntimeConfig {
    uint64_t hunter_fn;
    uint64_t ps_prop;
    uint64_t pts_prop;
    int32_t ps_offset;
    int32_t pts_offset;
    int round_mode;
    int32_t min_points;
    uint64_t config_gen;
    bool enabled;
    bool param_types_ok;
};

// ---------------------------------------------------------------------------
// UE 5.6 FFrame slot offsets (verified live and re-derived from
// CoreUObject/Public/UObject/Stack.h for 5.6). Named constants instead of magic
// indices; values are validated at runtime (q[OFF_NODE] == target UFunction and
// q[OFF_OBJECT] == Context) and any mismatch fails closed before mutation.
// ---------------------------------------------------------------------------
static_assert(sizeof(void*) == 8, "SizeScoreHook requires a 64-bit build");
static_assert(sizeof(FScriptArray) == 16, "UE 5.6 FScriptArray is Data + Num + Max (16 bytes)");
static_assert(sizeof(FOutParmRec) == 24, "UE 5.6 FOutParmRec is Property + PropAddr + NextOutParm (24 bytes)");

static const int FFRAME_OFF_NODE_BYTES     = 0x10; // UFunction* Node
static const int FFRAME_OFF_OBJECT_BYTES   = 0x18; // UObject* Object
static const int FFRAME_OFF_CODE_BYTES     = 0x20; // uint8* Code
static const int FFRAME_OFF_LOCALS_BYTES   = 0x28; // uint8* Locals
static const int FFRAME_OFF_OUTPARMS_BYTES = 0x80; // FOutParmRec* OutParms
static const int FFRAME_OFF_NODE     = FFRAME_OFF_NODE_BYTES / (int)sizeof(uint64_t);
static const int FFRAME_OFF_OBJECT   = FFRAME_OFF_OBJECT_BYTES / (int)sizeof(uint64_t);
static const int FFRAME_OFF_CODE     = FFRAME_OFF_CODE_BYTES / (int)sizeof(uint64_t);
static const int FFRAME_OFF_LOCALS   = FFRAME_OFF_LOCALS_BYTES / (int)sizeof(uint64_t);
static const int FFRAME_OFF_OUTPARMS = FFRAME_OFF_OUTPARMS_BYTES / (int)sizeof(uint64_t);
static const int FFRAME_MIN_BYTES    = 0x88; // every slot up to + beyond OutParms is readable

// Compile-time tie between the readable window and the highest slot we index.
static_assert(FFRAME_MIN_BYTES == (FFRAME_OFF_OUTPARMS + 1) * (int)sizeof(uint64_t),
              "FFRAME_MIN_BYTES must cover the highest FFrame slot read (OutParms)");
static_assert(FFRAME_MIN_BYTES == FFRAME_OFF_OUTPARMS_BYTES + (int)sizeof(void*),
              "FFRAME_MIN_BYTES must equal OutParms byte offset + one pointer");
static_assert(FFRAME_OFF_LOCALS_BYTES == FFRAME_OFF_CODE_BYTES + (int)sizeof(void*),
              "FFrame Locals immediately follows Code");

// Mirror of the UE 5.6 FFrame layout (CoreUObject/Public/UObject/Stack.h). Every
// slot index above is asserted against this mirror so a header revision or an
// accidental constant edit breaks the build instead of the game.
struct FOutputDeviceLayoutMirror {
    void* vtable;            // 0x00
    uint32_t flags;          // 0x08 bSuppressEventTag + bAutoEmitLineTerminator
    uint32_t pad;            // 0x0C
};
struct FFlowStackLayoutMirror {
    // FlowStackType = TArray<CodeSkipSizeType, TInlineAllocator<8>> with
    // CodeSkipSizeType = uint32: 16-byte array header + 8 inline elements.
    void* data;              // 0x00
    int32_t num;             // 0x08
    int32_t max;             // 0x0C
    uint32_t inline_elements[8]; // 0x10
};
struct FFrameLayoutMirror {
    FOutputDeviceLayoutMirror output_device; // 0x00
    void* node;                  // 0x10 UFunction* Node
    void* object;                // 0x18 UObject* Object
    void* code;                  // 0x20 uint8* Code
    void* locals;                // 0x28 uint8* Locals
    void* most_recent_property;             // 0x30
    void* most_recent_property_address;     // 0x38
    void* most_recent_property_container;   // 0x40
    FFlowStackLayoutMirror flow_stack;      // 0x48
    void* previous_frame;        // 0x78 FFrame* PreviousFrame
    void* out_parms;             // 0x80 FOutParmRec* OutParms
};
static_assert(sizeof(FOutputDeviceLayoutMirror) == 0x10, "FOutputDevice base is 16 bytes on x64");
static_assert(sizeof(FFlowStackLayoutMirror) == 0x30, "FlowStackType is 0x30 bytes on x64");
static_assert(offsetof(FFrameLayoutMirror, node) == FFRAME_OFF_NODE_BYTES, "FFrame::Node offset drifted");
static_assert(offsetof(FFrameLayoutMirror, object) == FFRAME_OFF_OBJECT_BYTES, "FFrame::Object offset drifted");
static_assert(offsetof(FFrameLayoutMirror, code) == FFRAME_OFF_CODE_BYTES, "FFrame::Code offset drifted");
static_assert(offsetof(FFrameLayoutMirror, locals) == FFRAME_OFF_LOCALS_BYTES, "FFrame::Locals offset drifted");
static_assert(offsetof(FFrameLayoutMirror, out_parms) == FFRAME_OFF_OUTPARMS_BYTES, "FFrame::OutParms offset drifted");
static_assert(sizeof(FFrameLayoutMirror) == FFRAME_MIN_BYTES, "FFrame mirror must match the readable window");

// ---------------------------------------------------------------------------
// UE 5.6 FProperty / FArrayProperty layout constants. These are the only
// reflection offsets this module relies on:
//
//   FField (CoreUObject/Public/UObject/Field.h):
//     vtable 0x00, ClassPrivate 0x08, Owner 0x10, Next 0x18,
//     NamePrivate 0x20, FlagsPrivate 0x28 (+4 pad)          => sizeof 0x30
//   FProperty (CoreUObject/Public/UObject/UnrealType.h):
//     ArrayDim 0x30, ElementSize 0x34, PropertyFlags(uint64) 0x38,
//     RepIndex 0x40, BlueprintReplicationCondition 0x42,
//     [WITH_EDITORONLY_DATA: IndexInOwner 0x44], Offset_Internal,
//     PropertyLinkNext, NextRef, DestructorLinkNext,
//     PostConstructLinkNext, RepNotifyFunc(FName)
//   FArrayProperty:
//     EArrayPropertyFlags(uint8) ArrayFlags immediately after FProperty,
//     then FProperty* Inner at the next 8-byte slot.
//
// WITH_EDITORONLY_DATA shifts everything after BlueprintReplicationCondition by
// 8 bytes (int32 + padding), so FArrayProperty::Inner is 0x78 in a shipping
// build and 0x80 in an editor-data build. ElementSize (0x34) is identical in
// both and is what we read to verify the array element width. At runtime both
// candidate Inner offsets are probed and the one producing the expected
// element sizes is used; if neither is consistent the hook fails closed with
// `param_type_mismatch` instead of trusting width-8/width-4 casts.
// ---------------------------------------------------------------------------
static const int FPROP_OFF_CLASS_PRIVATE = 0x08;
static const int FPROP_OFF_ELEMENT_SIZE  = 0x34;
static const int FPROP_MIN_BYTES         = 0x40; // readable up to RepIndex
static const int FPROP_OFF_ARRAY_INNER_SHIPPING = 0x78; // WITH_EDITORONLY_DATA=0
static const int FPROP_OFF_ARRAY_INNER_EDITOR   = 0x80; // WITH_EDITORONLY_DATA=1
static const int32_t FPROP_ARRAY_ELEMENT_SIZE   = (int32_t)sizeof(FScriptArray); // 16
static const int32_t EXPECTED_PS_ELEMENT_SIZE   = 8; // TArray<TObjectPtr<APlayerState>>
static const int32_t EXPECTED_PTS_ELEMENT_SIZE  = 4; // TArray<int32>

// The mirrors are deliberately flat (no base classes) so offsetof is standard
// C++ and the asserts below are portable across MSVC versions.
struct FFieldLayoutMirror {
    void* vtable;            // 0x00
    void* class_private;     // 0x08 FFieldClass* ClassPrivate
    void* owner;             // 0x10 FFieldVariant Owner
    void* next;              // 0x18 FField* Next
    uint64_t name_private;   // 0x20 FName NamePrivate
    uint32_t flags_private;  // 0x28 EObjectFlags
    uint32_t pad;            // 0x2C
};
struct FPropertyLayoutMirrorShipping {
    void* vtable;            // 0x00
    void* class_private;     // 0x08
    void* owner;             // 0x10
    void* next;              // 0x18
    uint64_t name_private;   // 0x20
    uint32_t flags_private;  // 0x28
    uint32_t pad;            // 0x2C
    int32_t array_dim;       // 0x30
    int32_t element_size;    // 0x34
    uint32_t property_flags_lo; // 0x38 EPropertyFlags (uint64)
    uint32_t property_flags_hi; // 0x3C
    uint16_t rep_index;      // 0x40
    uint8_t blueprint_replication_condition; // 0x42
    uint8_t pad0;            // 0x43
    int32_t offset_internal; // 0x44
    void* property_link_next;           // 0x48
    void* next_ref;                     // 0x50
    void* destructor_link_next;         // 0x58
    void* post_construct_link_next;     // 0x60
    uint64_t rep_notify_func;           // 0x68 FName RepNotifyFunc
};
struct FArrayPropertyLayoutMirrorShipping {
    void* vtable;            // 0x00
    void* class_private;     // 0x08
    void* owner;             // 0x10
    void* next;              // 0x18
    uint64_t name_private;   // 0x20
    uint32_t flags_private;  // 0x28
    uint32_t pad;            // 0x2C
    int32_t array_dim;       // 0x30
    int32_t element_size;    // 0x34
    uint32_t property_flags_lo; // 0x38
    uint32_t property_flags_hi; // 0x3C
    uint16_t rep_index;      // 0x40
    uint8_t blueprint_replication_condition; // 0x42
    uint8_t pad0;            // 0x43
    int32_t offset_internal; // 0x44
    void* property_link_next;           // 0x48
    void* next_ref;                     // 0x50
    void* destructor_link_next;         // 0x58
    void* post_construct_link_next;     // 0x60
    uint64_t rep_notify_func;           // 0x68
    uint8_t array_flags;     // 0x70 EArrayPropertyFlags
    uint8_t pad1[7];         // 0x71
    void* inner;             // 0x78 FProperty* Inner
};
struct FPropertyLayoutMirrorEditor {
    void* vtable;            // 0x00
    void* class_private;     // 0x08
    void* owner;             // 0x10
    void* next;              // 0x18
    uint64_t name_private;   // 0x20
    uint32_t flags_private;  // 0x28
    uint32_t pad;            // 0x2C
    int32_t array_dim;       // 0x30
    int32_t element_size;    // 0x34
    uint32_t property_flags_lo; // 0x38
    uint32_t property_flags_hi; // 0x3C
    uint16_t rep_index;      // 0x40
    uint8_t blueprint_replication_condition; // 0x42
    uint8_t pad0;            // 0x43
    int32_t index_in_owner;  // 0x44 WITH_EDITORONLY_DATA
    int32_t offset_internal; // 0x48
    uint32_t pad1;           // 0x4C
    void* property_link_next;           // 0x50
    void* next_ref;                     // 0x58
    void* destructor_link_next;         // 0x60
    void* post_construct_link_next;     // 0x68
    uint64_t rep_notify_func;           // 0x70
};
struct FArrayPropertyLayoutMirrorEditor {
    void* vtable;            // 0x00
    void* class_private;     // 0x08
    void* owner;             // 0x10
    void* next;              // 0x18
    uint64_t name_private;   // 0x20
    uint32_t flags_private;  // 0x28
    uint32_t pad;            // 0x2C
    int32_t array_dim;       // 0x30
    int32_t element_size;    // 0x34
    uint32_t property_flags_lo; // 0x38
    uint32_t property_flags_hi; // 0x3C
    uint16_t rep_index;      // 0x40
    uint8_t blueprint_replication_condition; // 0x42
    uint8_t pad0;            // 0x43
    int32_t index_in_owner;  // 0x44 WITH_EDITORONLY_DATA
    int32_t offset_internal; // 0x48
    uint32_t pad1;           // 0x4C
    void* property_link_next;           // 0x50
    void* next_ref;                     // 0x58
    void* destructor_link_next;         // 0x60
    void* post_construct_link_next;     // 0x68
    uint64_t rep_notify_func;           // 0x70
    uint8_t array_flags;     // 0x78 EArrayPropertyFlags
    uint8_t pad2[7];         // 0x79
    void* inner;             // 0x80 FProperty* Inner
};
static_assert(sizeof(FFieldLayoutMirror) == 0x30, "FField mirror size drifted");
static_assert(sizeof(FPropertyLayoutMirrorShipping) == 0x70, "FProperty mirror size drifted");
static_assert(sizeof(FPropertyLayoutMirrorEditor) == 0x78, "FProperty editor mirror size drifted");
static_assert(offsetof(FPropertyLayoutMirrorShipping, element_size) == FPROP_OFF_ELEMENT_SIZE,
              "FProperty::ElementSize offset drifted");
static_assert(offsetof(FPropertyLayoutMirrorEditor, element_size) == FPROP_OFF_ELEMENT_SIZE,
              "FProperty::ElementSize offset must not depend on WITH_EDITORONLY_DATA");
static_assert(offsetof(FArrayPropertyLayoutMirrorShipping, inner) == FPROP_OFF_ARRAY_INNER_SHIPPING,
              "FArrayProperty::Inner shipping offset drifted");
static_assert(offsetof(FArrayPropertyLayoutMirrorEditor, inner) == FPROP_OFF_ARRAY_INNER_EDITOR,
              "FArrayProperty::Inner editor-data offset drifted");

// Explicit supported maximum for a single base point event (protects against
// int32 overflow / UB and catches ABI layout drift that interprets pointers
// or garbage as huge point integers).
static const int32_t MAX_BASE_POINTS = 1000000;
static const int MAX_OUTPARM_NODES   = 32;
static const int32_t MAX_ARRAY_ELEMENTS = 1024;
static const int MAX_PLAYER_ENTRIES  = 128;
static const double MAX_IPC_SIZE     = 1e7; // M14: sane upper bound for multipliers.cfg size
static const int32_t DATA_WARN_LATCH_LIMIT = 32; // consecutive data anomalies before quarantine
static const size_t MAX_IPC_FILE_BYTES = 256 * 1024;
static const size_t MAX_IPC_LINE_BYTES = 512;

// Exact MSVC-mangled UE4SS v4 export for void RegisterProcessLocalScriptFunctionPreCallback(
//     std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>).
static const char* const kExactPrePlsExport =
    "?RegisterProcessLocalScriptFunctionPreCallback@Hook@Unreal@RC@@YAXV?$function@$$A6AXPEAVUObject@Unreal@RC@@AEAUFFrame@23@PEAX@Z@std@@@Z";
static const char* const kPrePlsPrefix = "RegisterProcessLocalScriptFunctionPreCallback@";
static const char* const kIsInGameThreadExport = "?IsInGameThread@Unreal@RC@@YA_NXZ";
static const char* const kFNameCtorExport = "??0FName@Unreal@RC@@QEAA@PEB_WW4EFindName@12@PEAX@Z";
static const char* const kFindPropertyExport = "?FindProperty@UStruct@Unreal@RC@@QEAAPEAVFProperty@23@VFName@23@@Z";
static const char* const kGetOffsetInternalExport = "?GetOffset_Internal@FProperty@Unreal@RC@@QEBAAEBHXZ";

// Explicit allowlist of verified UE4SS file versions.
static const char* const kSupportedUe4ssVersions[] = {
    "4.0.0.0",
};

// Embedded freshness markers (checked by installer/tests without executing the
// DLL): source hash and build-script hash. The getters prevent dead-stripping.
static const char kSourceStampMarker[] = "SIZESCORE_SOURCE_SHA256=" SIZESCORE_SOURCE_SHA256;
static const char kBuildScriptStampMarker[] = "SIZESCORE_BUILD_SCRIPT_SHA256=" SIZESCORE_BUILD_SCRIPT_SHA256;

__declspec(dllexport) const char* __cdecl SizeScoreGetSourceSha256() {
    return kSourceStampMarker + 24;
}

__declspec(dllexport) const char* __cdecl SizeScoreGetBuildScriptSha256() {
    return kBuildScriptStampMarker + 30;
}

typedef void (*FnRegPLS)(std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>);
typedef bool (*FnIsInGameThread)();
typedef void* (*FnFNameCtor)(uint64_t* out_fname, const wchar_t* name, int find_type, void* unused);
typedef void* (*FnFindProperty)(void* ustruct_ptr, uint64_t fname_val);
typedef const int32_t& (*FnGetOffsetInternal)(const void* fprop_ptr);

// Toolset/CRT identity (L1): part of the ABI contract with UE4SS.dll.
#define SIZESCORE_STRINGIFY_IMPL(x) #x
#define SIZESCORE_STRINGIFY(x) SIZESCORE_STRINGIFY_IMPL(x)
#ifdef _ITERATOR_DEBUG_LEVEL
#define SIZESCORE_TOOLSET "msvc" SIZESCORE_STRINGIFY(_MSC_VER) "_idl" SIZESCORE_STRINGIFY(_ITERATOR_DEBUG_LEVEL)
#else
#define SIZESCORE_TOOLSET "msvc" SIZESCORE_STRINGIFY(_MSC_VER) "_idl_unknown"
#endif
static const char kToolset[] = SIZESCORE_TOOLSET;

// Out-parameter resolution mode for diagnostics:
// 0 = unset, 1 = matched by FProperty*, 2 = verified FProperty::Offset_Internal locals
static volatile LONG g_outparam_mode = 0;

static SRWLOCK g_lock = SRWLOCK_INIT;
static wchar_t g_mod_root[MAX_PATH] = {0};
static bool g_path_ok = true; // false => module path does not fit, refuse to operate

static RuntimeConfig g_config = {
    0ULL, 0ULL, 0ULL, -1, -1, ROUND_CARRY, 0, 0ULL, false, false
};

static volatile LONG g_registered = 0;
static volatile LONG g_abi_ok = 0;
static volatile LONG g_abi_errors = 0;
static volatile LONG g_target_matches = 0;
static volatile LONG g_target_skips = 0;
static bool g_abi_latched = false; // ABI-class latch: only a process restart clears it
static bool g_data_warn = false;   // data-class quarantine latch: CmdReenable clears it
static int64_t g_warn_count = 0;
static int32_t g_consec_warn = 0;
static char g_abi_status[64] = "not_initialized";
static char g_last_cmd_status[64] = "not_initialized";
static char g_last_warn_status[64] = "none";
static char g_ue4ss_version[64] = "unknown";
static uint64_t g_instance_id = 0;
static int32_t g_param_size_ps = -1;
static int32_t g_param_size_pts = -1;

// Skip reason codes are recorded lock-free (skip paths run for every unrelated
// Blueprint call, so they must not take the SRW lock); they are mapped to a
// stable string when stats.txt is written.
enum SkipCode {
    SKIP_CODE_NONE = 0,
    SKIP_CODE_NOT_TARGET_NODE = 1,
    SKIP_CODE_FRAME_UNREADABLE = 2
};
static volatile LONG g_last_skip_code = SKIP_CODE_NONE;

static FnIsInGameThread g_is_in_game_thread = nullptr;

static uint64_t g_round_token = 0;
static uint64_t g_mult_gen = 0;
static uint64_t g_sync_gen = 0;
static uint64_t g_stats_seq = 0;

static PlayerEntry g_entries[MAX_PLAYER_ENTRIES];
static int g_entry_count = 0;

static int64_t g_total_events = 0;
static int64_t g_total_base = 0;
static int64_t g_total_scaled = 0;
static RecentEvent g_recent[16];
static int g_recent_head = 0;
static int g_recent_count = 0;

// ---------------------------------------------------------------------------
// Cached "C" numeric locale (L2): a host process setlocale() with a comma
// decimal separator must not break multiplier parsing or stats formatting.
// ---------------------------------------------------------------------------
static _locale_t g_c_locale = nullptr;
static INIT_ONCE g_c_locale_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK init_c_locale(PINIT_ONCE once, PVOID param, PVOID* context) {
    (void)once;
    (void)param;
    (void)context;
    g_c_locale = _create_locale(LC_NUMERIC, "C");
    return TRUE;
}

static _locale_t c_locale() {
    InitOnceExecuteOnce(&g_c_locale_once, init_c_locale, nullptr, nullptr);
    return g_c_locale;
}

// Length-checked, locale-independent formatting. _TRUNCATE never invokes the
// invalid-parameter handler, so an oversized value can no longer kill the
// hosting game process (M14); the buffer is always NUL terminated.
static int fmt_line(char* out, size_t cap, const char* format, ...) {
    if (!out || cap == 0 || !format) return -1;
    out[0] = '\0';
    va_list args;
    va_start(args, format);
    int written = _vsnprintf_s_l(out, cap, _TRUNCATE, format, c_locale(), args);
    va_end(args);
    if (written < 0) {
        out[cap - 1] = '\0';
    }
    return written;
}

// Wide equivalent used for filesystem paths; returns false when the path does
// not fit (callers must refuse to operate instead of aborting).
static bool fmt_path(wchar_t* out, size_t cap, const wchar_t* format, ...) {
    if (!out || cap == 0 || !format) return false;
    out[0] = L'\0';
    va_list args;
    va_start(args, format);
    int written = _vsnwprintf_s(out, cap, _TRUNCATE, format, args);
    va_end(args);
    if (written < 0 || (size_t)written >= cap) {
        out[0] = L'\0';
        return false;
    }
    return true;
}

static bool is_canonical_ptr(const void* p) {
    uint64_t a = (uint64_t)p;
    return a >= 0x10000ULL && a <= 0x00007FFFFFFFFFFFULL;
}

// VirtualQuery is strictly a memory readability/writability check for validating
// foreign frame/array pointers on the UE GameThread; it is NOT a cross-thread
// synchronization primitive.
static bool is_valid_mem(const void* ptr, size_t bytes, bool need_write) {
    if (!is_canonical_ptr(ptr) || bytes == 0) return false;
    uint64_t start = (uint64_t)ptr;
    uint64_t end = start + bytes;
    if (end < start || end > 0x00007FFFFFFFFFFFULL) return false;

    uint64_t cur = start;
    while (cur < end) {
        MEMORY_BASIC_INFORMATION mbi;
        if (VirtualQuery((LPCVOID)cur, &mbi, sizeof(mbi)) == 0) return false;
        if (mbi.State != MEM_COMMIT) return false;
        DWORD prot = mbi.Protect;
        if ((prot & (PAGE_NOACCESS | PAGE_GUARD)) != 0) return false;
        DWORD base_prot = prot & 0xFF;
        if (need_write) {
            if (base_prot != PAGE_READWRITE && base_prot != PAGE_WRITECOPY &&
                base_prot != PAGE_EXECUTE_READWRITE && base_prot != PAGE_EXECUTE_WRITECOPY) {
                return false;
            }
        } else {
            if (base_prot != PAGE_READONLY && base_prot != PAGE_READWRITE && base_prot != PAGE_WRITECOPY &&
                base_prot != PAGE_EXECUTE_READ && base_prot != PAGE_EXECUTE_READWRITE && base_prot != PAGE_EXECUTE_WRITECOPY) {
                return false;
            }
        }
        uint64_t region_end = (uint64_t)mbi.BaseAddress + (uint64_t)mbi.RegionSize;
        if (region_end <= cur) return false;
        cur = region_end;
    }
    return true;
}

static void init_instance_id_locked() {
    if (g_instance_id == 0) {
        LARGE_INTEGER qpc;
        qpc.QuadPart = 0;
        QueryPerformanceCounter(&qpc);
        uint64_t pid = (uint64_t)GetCurrentProcessId();
        g_instance_id = (pid << 32) ^ ((uint64_t)qpc.QuadPart & 0xFFFFFFFFULL);
        if (g_instance_id == 0) g_instance_id = 1;
    }
}

// ABI-class failure: latch restart_required, keep abi_ok=0 and stop scaling.
static void latch_abi_fault(const char* status) {
    InterlockedIncrement(&g_abi_errors);
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_abi_status, sizeof(g_abi_status), status ? status : "frame_abi_error", _TRUNCATE);
    g_abi_latched = true;
    g_config.enabled = false;
    ReleaseSRWLockExclusive(&g_lock);
    InterlockedExchange(&g_abi_ok, 0);
}

// Registration/diagnostic status with an explicit latch decision.
static void set_abi_status(const char* status, LONG ok_flag, bool latch_abi) {
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_abi_status, sizeof(g_abi_status), status ? status : "unknown", _TRUNCATE);
    if (latch_abi) {
        g_abi_latched = true;
        g_config.enabled = false;
    }
    ReleaseSRWLockExclusive(&g_lock);
    InterlockedExchange(&g_abi_ok, ok_flag);
}

static void set_last_cmd_status(const char* status) {
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), status ? status : "unknown", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
}

// Data-class anomaly bookkeeping; call with g_lock held exclusive.
static void record_data_warn_locked(const char* status) {
    g_warn_count += 1;
    if (g_consec_warn < INT32_MAX) g_consec_warn += 1;
    strncpy_s(g_last_warn_status, sizeof(g_last_warn_status), status ? status : "data_anomaly", _TRUNCATE);
    if (g_consec_warn >= DATA_WARN_LATCH_LIMIT && !g_data_warn) {
        // Persistent data anomalies: quarantine (stop scaling) but do NOT ask
        // for a game restart; CmdReenable clears this latch.
        g_data_warn = true;
        g_config.enabled = false;
    }
}

static void record_data_warn(const char* status) {
    AcquireSRWLockExclusive(&g_lock);
    record_data_warn_locked(status);
    ReleaseSRWLockExclusive(&g_lock);
}

// Runtime paths. Failure (path does not fit) is reported, never fatal: the DLL
// refuses to operate and stats.txt carries status `path_too_long` (M14).
static bool make_runtime_path(wchar_t* out, size_t cap, const wchar_t* filename) {
    if (!out || cap == 0 || !g_path_ok) return false;
    if (g_mod_root[0] == L'\0') return false;
    return fmt_path(out, cap, L"%ls\\runtime\\%ls", g_mod_root, filename ? filename : L"");
}

// Per-process temp file for the atomic stats.txt replace (M9a): two instances
// must never truncate each other's in-progress temp file.
static bool make_stats_tmp_path(wchar_t* out, size_t cap) {
    wchar_t name[64];
    if (!fmt_path(name, 64, L"stats.%lu.tmp", (unsigned long)GetCurrentProcessId())) return false;
    return make_runtime_path(out, cap, name);
}

// Every command that needs the runtime directory funnels through here so that
// an oversized install path always yields `path_too_long` instead of a crash.
static bool require_runtime_path(wchar_t* out, size_t cap, const wchar_t* filename) {
    if (make_runtime_path(out, cap, filename)) return true;
    set_last_cmd_status("path_too_long");
    return false;
}

static void ensure_runtime_dir() {
    wchar_t rt[MAX_PATH] = {0};
    if (!make_runtime_path(rt, MAX_PATH, L"")) return;
    size_t n = wcslen(rt);
    if (n > 0 && rt[n - 1] == L'\\') rt[n - 1] = L'\0';
    if (rt[0] != L'\0') CreateDirectoryW(rt, nullptr);
}

static void trim_crlf(char* s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
        s[--n] = '\0';
    }
}

static uint32_t fnv1a_32_bytes(uint32_t h, const void* data, size_t len) {
    const unsigned char* p = (const unsigned char*)data;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint32_t)p[i];
        h *= 16777619u;
    }
    return h;
}

static uint32_t fnv1a_32_line(uint32_t h, const char* line, size_t len) {
    h = fnv1a_32_bytes(h, line, len);
    h ^= (uint32_t)'\n';
    h *= 16777619u;
    return h;
}

// Exact-length line iteration over a fully buffered IPC file. Using an explicit
// length (instead of C-string scans) means embedded NULs are detected as
// control bytes and are hashed/written by length (L5).
struct IpcLineCursor {
    const char* data;
    size_t len;
    size_t pos;
};

static bool next_ipc_line(IpcLineCursor* cursor, const char** out_line, size_t* out_len) {
    if (!cursor || !out_line || !out_len) return false;
    if (cursor->pos >= cursor->len) return false;
    size_t start = cursor->pos;
    size_t end = start;
    while (end < cursor->len && cursor->data[end] != '\n') end++;
    cursor->pos = (end < cursor->len) ? end + 1 : cursor->len;
    size_t line_len = end - start;
    if (line_len > 0 && cursor->data[start + line_len - 1] == '\r') line_len--;
    *out_line = cursor->data + start;
    *out_len = line_len;
    return true;
}

static bool has_control_bytes(const char* data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        unsigned char b = (unsigned char)data[i];
        if (b < 0x20 || b == 0x7F) return true;
    }
    return false;
}

// Reads at most `cap` bytes; returns nullptr with a status string on OOM,
// read error, or file larger than the cap.
static char* read_ipc_file(FILE* f, size_t cap, size_t* out_len, const char** out_status) {
    if (!f || !out_len || !out_status) return nullptr;
    if (cap == 0 || cap > (64u * 1024u * 1024u)) return nullptr;
    char* buf = (char*)malloc(cap + 1);
    if (!buf) {
        *out_status = "ipc_alloc_failed";
        return nullptr;
    }
    size_t total = 0;
    while (total < cap) {
        size_t got = fread(buf + total, 1, cap - total, f);
        total += got;
        if (got == 0) break;
    }
    if (ferror(f)) {
        free(buf);
        *out_status = "ipc_read_failed";
        return nullptr;
    }
    if (total == cap) {
        int extra = fgetc(f);
        if (extra != EOF) {
            free(buf);
            *out_status = "ipc_file_too_large";
            return nullptr;
        }
    }
    buf[total] = '\0';
    *out_len = total;
    return buf;
}

static bool parse_hex_u64_strict(const char* s, uint64_t* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    if (*s == '\0') return false;
    for (const char* c = s; *c; c++) {
        if (!((*c >= '0' && *c <= '9') || (*c >= 'a' && *c <= 'f') || (*c >= 'A' && *c <= 'F'))) {
            return false;
        }
    }
    errno = 0;
    char* end = nullptr;
    uint64_t v = _strtoui64(s, &end, 16);
    if (errno == ERANGE || !end || *end != '\0') return false;
    *out = v;
    return true;
}

static bool parse_u64_dec_strict(const char* s, uint64_t* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (*s == '\0') return false;
    for (const char* c = s; *c; c++) {
        if (*c < '0' || *c > '9') return false;
    }
    errno = 0;
    char* end = nullptr;
    uint64_t v = _strtoui64(s, &end, 10);
    if (errno == ERANGE || !end || *end != '\0') return false;
    *out = v;
    return true;
}

static bool parse_i32_dec_strict(const char* s, int32_t* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (*s == '\0') return false;
    const char* p = s;
    if (*p == '-' || *p == '+') p++;
    if (*p == '\0') return false;
    for (const char* c = p; *c; c++) {
        if (*c < '0' || *c > '9') return false;
    }
    errno = 0;
    char* end = nullptr;
    long long v = _strtoi64(s, &end, 10);
    if (errno == ERANGE || !end || *end != '\0' || v < INT32_MIN || v > INT32_MAX) return false;
    *out = (int32_t)v;
    return true;
}

// Locale-independent float parsing (L2).
static bool parse_double_strict(const char* s, double* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (*s == '\0') return false;
    errno = 0;
    char* end = nullptr;
    double v = _strtod_l(s, &end, c_locale());
    if (errno == ERANGE || !end || *end != '\0' || !isfinite(v)) return false;
    *out = v;
    return true;
}

static double clamp_mult(double m) {
    if (!isfinite(m) || !(m > 0.0)) return 1.0;
    if (m < 0.01) return 0.01;
    if (m > 100.0) return 100.0;
    return m;
}

static bool apply_scale_safe(
    int32_t base_pts,
    double mult,
    int round_mode,
    int32_t min_points,
    double* io_carry,
    int32_t* out_scaled
) {
    if (!out_scaled) return false;
    if (base_pts <= 0) {
        *out_scaled = 0;
        return true;
    }
    if (base_pts > MAX_BASE_POINTS || !isfinite(mult) || mult <= 0.0) {
        return false;
    }

    double c = (io_carry && isfinite(*io_carry)) ? *io_carry : 0.0;
    if (c < 0.0) c = 0.0;
    if (c > 0.999999) c = 0.999999;

    double scaled_d = 0.0;
    double new_carry = c;

    switch (round_mode) {
    case ROUND_NEAREST: {
        double raw = (double)base_pts * mult;
        scaled_d = floor(raw + 0.5 + 1e-9);
        new_carry = 0.0;
        break;
    }
    case ROUND_FLOOR: {
        double raw = (double)base_pts * mult;
        scaled_d = floor(raw + 1e-9);
        new_carry = 0.0;
        break;
    }
    case ROUND_CEIL: {
        double raw = (double)base_pts * mult;
        scaled_d = ceil(raw - 1e-9);
        new_carry = 0.0;
        break;
    }
    case ROUND_CARRY:
    default: {
        double raw = (double)base_pts * mult + c;
        scaled_d = floor(raw + 1e-9);
        new_carry = raw - scaled_d;
        if (new_carry < 1e-9) new_carry = 0.0;
        if (new_carry > 0.999999) new_carry = 0.999999;
        break;
    }
    }

    if (!isfinite(scaled_d) || scaled_d < (double)INT32_MIN || scaled_d > (double)INT32_MAX) {
        return false;
    }
    int32_t scaled = (int32_t)scaled_d;
    if (scaled < 0) scaled = 0;
    if (min_points > 0 && scaled < min_points) {
        scaled = min_points;
        new_carry = 0.0;
    }
    if (io_carry) *io_carry = new_carry;
    *out_scaled = scaled;
    return true;
}

static void record_recent(uint64_t ps_addr, int32_t base_pts, int32_t scaled_pts, double mult, double carry_after) {
    RecentEvent& ev = g_recent[g_recent_head];
    ev.ps_addr = ps_addr;
    ev.base_pts = base_pts;
    ev.scaled_pts = scaled_pts;
    ev.mult = mult;
    ev.carry_after = carry_after;
    g_recent_head = (g_recent_head + 1) % 16;
    if (g_recent_count < 16) g_recent_count++;
}

static PlayerEntry* find_entry(uint64_t ps_addr) {
    for (int i = 0; i < g_entry_count; i++) {
        if (g_entries[i].ps_addr == ps_addr) {
            return &g_entries[i];
        }
    }
    return nullptr;
}

enum FrameExtractStatus {
    FRAME_STATUS_SKIP = 0,
    FRAME_STATUS_OK = 1,
    FRAME_STATUS_OK_EMPTY = 2,
    // ABI-class (latches restart_required):
    FRAME_STATUS_ERR_FRAME_MEM = -1,
    FRAME_STATUS_ERR_OBJECT_MISMATCH = -2,
    FRAME_STATUS_ERR_OUTPARMS_MEM = -3,
    FRAME_STATUS_ERR_MISSING_PROP_ID = -9,
    FRAME_STATUS_ERR_SEH_FAULT = -7,
    FRAME_STATUS_ERR_NOT_GAME_THREAD = -10,
    FRAME_STATUS_ERR_PARAM_TYPES = -11,
    // Data-class (skipped, warn_count/last_warn_status only, no latch):
    FRAME_STATUS_ERR_ARRAY_BOUNDS = -4,
    FRAME_STATUS_ERR_ARRAY_DATA = -5,
    // Per-entry sanitization codes (not returned from process_frame_core; kept
    // for diagnostics and tests that call the extractor directly).
    FRAME_STATUS_ERR_BAD_PS_PTR = -6,
    FRAME_STATUS_ERR_BAD_POINTS = -8
};

static bool is_data_class_status(int status) {
    switch (status) {
    case FRAME_STATUS_ERR_ARRAY_BOUNDS:
    case FRAME_STATUS_ERR_ARRAY_DATA:
        return true;
    default:
        return false;
    }
}

static const char* skip_code_to_name(LONG code) {
    switch (code) {
    case SKIP_CODE_NOT_TARGET_NODE: return "not_target_node";
    case SKIP_CODE_FRAME_UNREADABLE: return "frame_unreadable";
    case SKIP_CODE_NONE:
    default: return "none";
    }
}

// Structural extraction/validation only. Per-entry data sanitization happens in
// the mutation loop, so one bad entry can no longer abort the whole frame.
static int extract_and_validate_frame_seh(
    void* ctx,
    uint64_t* q,
    const RuntimeConfig& cfg,
    FScriptArray** out_ps_arr,
    FScriptArray** out_pts_arr,
    const char** out_err_msg
) {
    __try {
        if (!is_valid_mem(q, FFRAME_MIN_BYTES, false)) {
            *out_err_msg = "fframe_unreadable";
            return FRAME_STATUS_ERR_FRAME_MEM;
        }
        if (q[FFRAME_OFF_NODE] != cfg.hunter_fn) {
            return FRAME_STATUS_SKIP;
        }
        if (!is_canonical_ptr(ctx) || q[FFRAME_OFF_OBJECT] != (uint64_t)ctx) {
            *out_err_msg = "fframe_object_mismatch";
            return FRAME_STATUS_ERR_OBJECT_MISMATCH;
        }
        if (!cfg.ps_prop || !cfg.pts_prop || cfg.ps_prop == cfg.pts_prop) {
            *out_err_msg = "missing_prop_identity";
            return FRAME_STATUS_ERR_MISSING_PROP_ID;
        }
        if (!cfg.param_types_ok) {
            // Belt and braces: never mutate arrays whose element width was not
            // positively verified at configure time (M8).
            *out_err_msg = "param_type_mismatch";
            return FRAME_STATUS_ERR_PARAM_TYPES;
        }

        uint8_t* locals = (uint8_t*)q[FFRAME_OFF_LOCALS];
        FOutParmRec* out = (FOutParmRec*)q[FFRAME_OFF_OUTPARMS];

        FScriptArray* ps_arr = nullptr;
        FScriptArray* pts_arr = nullptr;

        if (out) {
            int idx = 0;
            for (FOutParmRec* cur = out; cur && idx < MAX_OUTPARM_NODES; cur = cur->Next, idx++) {
                if (!is_valid_mem(cur, sizeof(FOutParmRec), false)) {
                    *out_err_msg = "outparms_unreadable";
                    return FRAME_STATUS_ERR_OUTPARMS_MEM;
                }
                if (!cur->PropAddr || !is_valid_mem(cur->PropAddr, sizeof(FScriptArray), false)) continue;
                if ((uint64_t)cur->Property == cfg.ps_prop) {
                    if (ps_arr) {
                        *out_err_msg = "duplicate_ps_outparm";
                        return FRAME_STATUS_ERR_OUTPARMS_MEM;
                    }
                    ps_arr = (FScriptArray*)cur->PropAddr;
                } else if ((uint64_t)cur->Property == cfg.pts_prop) {
                    if (pts_arr) {
                        *out_err_msg = "duplicate_pts_outparm";
                        return FRAME_STATUS_ERR_OUTPARMS_MEM;
                    }
                    pts_arr = (FScriptArray*)cur->PropAddr;
                }
            }
            if (!ps_arr || !pts_arr) {
                *out_err_msg = "unmatched_outparm_props";
                return FRAME_STATUS_ERR_MISSING_PROP_ID;
            }
            InterlockedExchange(&g_outparam_mode, 1);
        } else if (locals && cfg.ps_offset >= 0 && cfg.pts_offset >= 0 &&
                   cfg.ps_offset != cfg.pts_offset &&
                   cfg.ps_offset <= 4096 && cfg.pts_offset <= 4096) {
            int32_t max_off = (cfg.ps_offset > cfg.pts_offset) ? cfg.ps_offset : cfg.pts_offset;
            size_t needed = (size_t)max_off + sizeof(FScriptArray);
            if (!is_valid_mem(locals, needed, false)) {
                *out_err_msg = "locals_unreadable";
                return FRAME_STATUS_ERR_OUTPARMS_MEM;
            }
            ps_arr = (FScriptArray*)(locals + cfg.ps_offset);
            pts_arr = (FScriptArray*)(locals + cfg.pts_offset);
            InterlockedExchange(&g_outparam_mode, 2);
        } else {
            *out_err_msg = "missing_outparms";
            return FRAME_STATUS_ERR_OUTPARMS_MEM;
        }

        int32_t ps_num = ps_arr->Num;
        int32_t ps_max = ps_arr->Max;
        int32_t pt_num = pts_arr->Num;
        int32_t pt_max = pts_arr->Max;

        if (ps_num < 0 || ps_num > ps_max || ps_max > MAX_ARRAY_ELEMENTS ||
            pt_num < 0 || pt_num > pt_max || pt_max > MAX_ARRAY_ELEMENTS ||
            ps_num != pt_num) {
            *out_err_msg = "array_bounds_mismatch";
            return FRAME_STATUS_ERR_ARRAY_BOUNDS;
        }

        if (pt_num == 0) {
            return FRAME_STATUS_OK_EMPTY;
        }

        // Element widths are the verified 8 (PlayerStates pointer) and 4
        // (int32 Points); Num is capped above, so Num * ElementSize is bounded.
        if (!is_valid_mem(ps_arr->Data, sizeof(uint64_t) * (size_t)pt_num, false) ||
            !is_valid_mem(pts_arr->Data, sizeof(int32_t) * (size_t)pt_num, true)) {
            *out_err_msg = "array_data_unwritable";
            return FRAME_STATUS_ERR_ARRAY_DATA;
        }

        *out_ps_arr = ps_arr;
        *out_pts_arr = pts_arr;
        return FRAME_STATUS_OK;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        *out_err_msg = "seh_exception";
        return FRAME_STATUS_ERR_SEH_FAULT;
    }
}

static bool check_game_thread_seh(FnIsInGameThread fn, bool* out_in_game_thread) {
    __try {
        *out_in_game_thread = fn();
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        *out_in_game_thread = false;
        return false;
    }
}

static int check_target_frame_node_seh(const uint64_t* q, uint64_t hunter_fn, const char** out_err_msg) {
    __try {
        if (!is_valid_mem(q, FFRAME_MIN_BYTES, false)) {
            *out_err_msg = "fframe_unreadable";
            return FRAME_STATUS_ERR_FRAME_MEM;
        }
        if (q[FFRAME_OFF_NODE] != hunter_fn) {
            return FRAME_STATUS_SKIP;
        }
        return FRAME_STATUS_OK;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        *out_err_msg = "seh_exception";
        return FRAME_STATUS_ERR_SEH_FAULT;
    }
}

// Cheap node probe used while scaling is disarmed: it still lets stats report
// that the hook matches its target (M10) without paying VirtualQuery on every
// unrelated Blueprint call. Faults are treated as an unreadable frame and never
// latch anything, because a disarmed hook must not arm itself via garbage.
static int probe_target_frame_node_seh(const uint64_t* q, uint64_t hunter_fn, const char** out_err_msg) {
    __try {
        if (q[FFRAME_OFF_NODE] != hunter_fn) {
            return FRAME_STATUS_SKIP;
        }
        return FRAME_STATUS_OK;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        *out_err_msg = "frame_unreadable";
        return FRAME_STATUS_ERR_FRAME_MEM;
    }
}

// ---------------------------------------------------------------------------
// Out-parameter element-width verification (M8).
//
// Reads FArrayProperty::Inner at both plausible UE 5.6 offsets and requires the
// referenced inner FProperty to declare ElementSize 8 (PlayerStates) / 4
// (Points) while the array property itself declares ElementSize 16
// (sizeof(FScriptArray)). If neither candidate layout produces those sizes the
// caller fails closed with `param_type_mismatch`.
// ---------------------------------------------------------------------------
static bool probe_param_property_seh(
    uint64_t prop_addr,
    int32_t inner_offset,
    int32_t* out_array_element_size,
    int32_t* out_inner_element_size
) {
    __try {
        if (!is_canonical_ptr((const void*)prop_addr)) return false;
        if (!is_valid_mem((const void*)prop_addr, (size_t)inner_offset + sizeof(uint64_t), false)) return false;
        const uint8_t* prop = (const uint8_t*)(uintptr_t)prop_addr;
        *out_array_element_size = *(const int32_t*)(prop + FPROP_OFF_ELEMENT_SIZE);
        uint64_t inner = *(const uint64_t*)(prop + inner_offset);
        if (!is_canonical_ptr((const void*)inner)) return false;
        if (!is_valid_mem((const void*)inner, FPROP_MIN_BYTES, false)) return false;
        const uint8_t* inner_prop = (const uint8_t*)(uintptr_t)inner;
        *out_inner_element_size = *(const int32_t*)(inner_prop + FPROP_OFF_ELEMENT_SIZE);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

// Returns true when both out-parameter element widths are verified. Observed
// sizes are reported either way (-1 = unreadable) so stats.txt can show garbage.
static bool verify_param_types(
    uint64_t ps_prop,
    uint64_t pts_prop,
    int32_t* out_ps_element_size,
    int32_t* out_pts_element_size
) {
    static const int32_t kInnerCandidates[] = {
        FPROP_OFF_ARRAY_INNER_SHIPPING,
        FPROP_OFF_ARRAY_INNER_EDITOR
    };
    *out_ps_element_size = -1;
    *out_pts_element_size = -1;
    int32_t best_ps = -1;
    int32_t best_pts = -1;

    for (size_t i = 0; i < sizeof(kInnerCandidates) / sizeof(kInnerCandidates[0]); i++) {
        const int32_t inner_offset = kInnerCandidates[i];
        int32_t ps_array_size = -1;
        int32_t ps_inner_size = -1;
        int32_t pts_array_size = -1;
        int32_t pts_inner_size = -1;
        if (!probe_param_property_seh(ps_prop, inner_offset, &ps_array_size, &ps_inner_size)) continue;
        if (!probe_param_property_seh(pts_prop, inner_offset, &pts_array_size, &pts_inner_size)) continue;

        // Both properties must look like FArrayProperty of FScriptArray.
        const bool arrays_ok = (ps_array_size == FPROP_ARRAY_ELEMENT_SIZE &&
                                pts_array_size == FPROP_ARRAY_ELEMENT_SIZE);
        if (arrays_ok && ps_inner_size == EXPECTED_PS_ELEMENT_SIZE &&
            pts_inner_size == EXPECTED_PTS_ELEMENT_SIZE) {
            *out_ps_element_size = ps_inner_size;
            *out_pts_element_size = pts_inner_size;
            return true;
        }
        if (best_ps < 0 && arrays_ok) {
            best_ps = ps_inner_size;
            best_pts = pts_inner_size;
        }
    }

    *out_ps_element_size = best_ps;
    *out_pts_element_size = best_pts;
    return false;
}

static int process_frame_core(void* ctx, uint64_t* q, void* res) {
    (void)res;

    RuntimeConfig cfg;
    AcquireSRWLockShared(&g_lock);
    cfg = g_config;
    ReleaseSRWLockShared(&g_lock);

    if (!cfg.hunter_fn) return FRAME_STATUS_SKIP;

    const bool scaling_enabled = cfg.enabled && cfg.param_types_ok;
    const char* err_msg = nullptr;

    // Filter unrelated Blueprint calls before enforcing GameThread: UE5 worker
    // threads (e.g. AnimBP / TaskGraph) can execute other UFunctions via
    // ProcessLocalScriptFunction while AddtoViewDatas(Server) runs on GameThread.
    int node_status = scaling_enabled
        ? check_target_frame_node_seh(q, cfg.hunter_fn, &err_msg)
        : probe_target_frame_node_seh(q, cfg.hunter_fn, &err_msg);

    if (node_status == FRAME_STATUS_SKIP) {
        InterlockedIncrement(&g_target_skips);
        InterlockedExchange(&g_last_skip_code, SKIP_CODE_NOT_TARGET_NODE);
        return FRAME_STATUS_SKIP;
    }
    if (node_status < 0) {
        if (!scaling_enabled) {
            InterlockedIncrement(&g_target_skips);
            InterlockedExchange(&g_last_skip_code, SKIP_CODE_FRAME_UNREADABLE);
            return FRAME_STATUS_SKIP;
        }
        latch_abi_fault(err_msg ? err_msg : "frame_abi_error");
        return node_status;
    }

    // The UFunction identity matched: the hook found its target, independent of
    // whether scaling happens afterwards (M10).
    InterlockedIncrement(&g_target_matches);

    if (!scaling_enabled) {
        if (cfg.enabled && !cfg.param_types_ok) {
            latch_abi_fault("param_type_mismatch");
            return FRAME_STATUS_ERR_PARAM_TYPES;
        }
        return FRAME_STATUS_SKIP;
    }

    if (!g_is_in_game_thread) {
        // Registration refuses to complete without the guard export, so this
        // only triggers if the export vanished later; still fail closed (M7).
        latch_abi_fault("missing_is_in_game_thread_export");
        return FRAME_STATUS_ERR_NOT_GAME_THREAD;
    }
    bool in_gt = false;
    if (!check_game_thread_seh(g_is_in_game_thread, &in_gt) || !in_gt) {
        latch_abi_fault("non_game_thread_callback");
        return FRAME_STATUS_ERR_NOT_GAME_THREAD;
    }

    FScriptArray* ps_arr = nullptr;
    FScriptArray* pts_arr = nullptr;

    int status = extract_and_validate_frame_seh(ctx, q, cfg, &ps_arr, &pts_arr, &err_msg);

    if (status < 0) {
        if (is_data_class_status(status)) {
            record_data_warn(err_msg ? err_msg : "array_bounds_mismatch");
            return status;
        }
        latch_abi_fault(err_msg ? err_msg : "frame_abi_error");
        return status;
    }
    if (status == FRAME_STATUS_OK_EMPTY) {
        AcquireSRWLockExclusive(&g_lock);
        g_consec_warn = 0;
        ReleaseSRWLockExclusive(&g_lock);
        return status;
    }
    if (status != FRAME_STATUS_OK) {
        return status;
    }

    int32_t n = pts_arr->Num;
    uint64_t* ps_data = (uint64_t*)ps_arr->Data;
    int32_t* pts_data = (int32_t*)pts_arr->Data;

    AcquireSRWLockExclusive(&g_lock);
    if (!g_config.enabled || !g_config.param_types_ok || g_abi_latched || g_data_warn ||
        g_config.hunter_fn != cfg.hunter_fn ||
        g_config.ps_prop != cfg.ps_prop ||
        g_config.pts_prop != cfg.pts_prop) {
        ReleaseSRWLockExclusive(&g_lock);
        return FRAME_STATUS_SKIP;
    }
    const int active_round_mode = g_config.round_mode;
    const int32_t active_min_points = g_config.min_points;
    int frame_warns = 0;

    for (int32_t i = 0; i < n; i++) {
        if (g_abi_latched || g_data_warn) break;
        uint64_t ps_addr = ps_data[i];
        int32_t base_pts = pts_data[i];
        if (!ps_addr || base_pts <= 0) continue;

        // Per-entry sanitization (data class): a single bad PlayerState pointer
        // or out-of-range point value only skips that entry.
        if ((ps_addr & 7ULL) != 0 || !is_valid_mem((const void*)(uintptr_t)ps_addr, 16, false)) {
            record_data_warn_locked("bad_playerstate_ptr");
            frame_warns++;
            continue;
        }
        if (base_pts > MAX_BASE_POINTS) {
            record_data_warn_locked("points_out_of_range");
            frame_warns++;
            continue;
        }

        PlayerEntry* ent = find_entry(ps_addr);
        if (!ent) continue;

        const double mult = clamp_mult(ent->mult);
        int32_t scaled_pts = 0;
        if (!apply_scale_safe(base_pts, mult, active_round_mode, active_min_points, &ent->carry, &scaled_pts)) {
            record_data_warn_locked("points_out_of_range");
            frame_warns++;
            continue;
        }
        pts_data[i] = scaled_pts;

        ent->base_total += base_pts;
        ent->scaled_total += scaled_pts;
        ent->hits += 1;

        g_total_events += 1;
        g_total_base += base_pts;
        g_total_scaled += scaled_pts;
        record_recent(ps_addr, base_pts, scaled_pts, mult, ent->carry);
    }
    if (frame_warns == 0) g_consec_warn = 0;
    ReleaseSRWLockExclusive(&g_lock);
    return FRAME_STATUS_OK;
}

static int OnPreProcessLocalScript(RC::Unreal::UObject* ctx, RC::Unreal::FFrame& stack, void* res) {
    return process_frame_core((void*)ctx, (uint64_t*)&stack, res);
}

// Test-only entry points (L7). They are compiled ONLY when the test build
// defines SIZESCORE_TEST_EXPORTS (tests/test_native_hook.cpp includes this file
// with the macro set); the production DLL built by native/build.bat never
// exports them.
#ifdef SIZESCORE_TEST_EXPORTS
__declspec(dllexport) int32_t __cdecl SizeScoreTestEvaluateFrame(void* ctx, void* frame_ptr, void* res) {
    return (int32_t)process_frame_core(ctx, (uint64_t*)frame_ptr, res);
}

__declspec(dllexport) int32_t __cdecl SizeScoreTestInvokeCallback(void* ctx, void* frame_ptr, void* res) {
    if (!frame_ptr) return FRAME_STATUS_SKIP;
    return OnPreProcessLocalScript((RC::Unreal::UObject*)ctx, *(RC::Unreal::FFrame*)frame_ptr, res);
}

// Point the in-process test host at a mod root (an EXE has no DllMain).
__declspec(dllexport) void __cdecl CmdTestSetModRoot(const wchar_t* root) {
    wchar_t path[MAX_PATH] = {0};
    bool fits = root && fmt_path(path, MAX_PATH, L"%ls", root);
    AcquireSRWLockExclusive(&g_lock);
    g_path_ok = false;
    g_mod_root[0] = L'\0';
    if (fits) {
        size_t root_len = wcslen(path);
        // Worst case suffix: "\runtime\stats.4294967295.tmp".
        if (root_len + 32 < MAX_PATH) {
            wcsncpy_s(g_mod_root, MAX_PATH, path, _TRUNCATE);
            g_path_ok = true;
        }
    }
    ReleaseSRWLockExclusive(&g_lock);
    if (!g_path_ok) {
        InterlockedExchange(&g_abi_ok, 0);
        set_last_cmd_status("path_too_long");
    }
    ensure_runtime_dir();
}

static bool test_is_in_game_thread() {
    return true;
}

// Simulate presence/absence of the UE4SS IsInGameThread export (M7) and reset
// latches between independent in-process scenarios.
__declspec(dllexport) void __cdecl CmdTestSetGameThreadGuard(int present) {
    g_is_in_game_thread = present ? &test_is_in_game_thread : nullptr;
}

__declspec(dllexport) void __cdecl CmdTestResetLatch() {
    AcquireSRWLockExclusive(&g_lock);
    g_abi_latched = false;
    g_data_warn = false;
    g_abi_errors = 0;
    g_warn_count = 0;
    g_consec_warn = 0;
    strncpy_s(g_abi_status, sizeof(g_abi_status), "test_reset", _TRUNCATE);
    strncpy_s(g_last_warn_status, sizeof(g_last_warn_status), "none", _TRUNCATE);
    g_config.enabled = false;
    ReleaseSRWLockExclusive(&g_lock);
    g_is_in_game_thread = &test_is_in_game_thread;
    // Test scaffold: clearing the ABI latch restores the "healthy" flag that a
    // real registration would have produced.
    InterlockedExchange(&g_abi_ok, 1);
}
#endif // SIZESCORE_TEST_EXPORTS

// Minimal ImageRvaToSection equivalent: the RVA (plus `bytes`) must fall inside
// a single mapped section of the image.
static IMAGE_SECTION_HEADER* image_rva_to_section(IMAGE_SECTION_HEADER* sections, WORD count, DWORD rva, size_t bytes) {
    for (WORD i = 0; i < count; i++) {
        DWORD va = sections[i].VirtualAddress;
        size_t span = sections[i].Misc.VirtualSize ? sections[i].Misc.VirtualSize : sections[i].SizeOfRawData;
        if (span == 0 || rva < va) continue;
        size_t delta = (size_t)(rva - va);
        if (delta + bytes <= span) return &sections[i];
    }
    return nullptr;
}

// Diagnostic-only PE export prefix probe: used solely to distinguish a missing
// export from an incompatible signature/overload without ever calling it.
// Every RVA is validated against the PE section table and NumberOfNames is
// capped (L6), so a corrupt/hostile image cannot make this walk out of bounds.
static bool has_export_with_prefix_impl(HMODULE mod, const char* prefix) {
    if (!mod || !prefix) return false;
    BYTE* base = (BYTE*)mod;
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)base;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return false;
    IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return false;
    if (nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) return false;

    const DWORD image_size = nt->OptionalHeader.SizeOfImage;
    IMAGE_SECTION_HEADER* sections = IMAGE_FIRST_SECTION(nt);
    const WORD section_count = nt->FileHeader.NumberOfSections;
    if (section_count == 0 || section_count > 96) return false;

    IMAGE_DATA_DIRECTORY* dir = &nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_EXPORT];
    if (!dir->VirtualAddress || dir->Size < sizeof(IMAGE_EXPORT_DIRECTORY)) return false;
    if (dir->VirtualAddress >= image_size) return false;
    if (!image_rva_to_section(sections, section_count, dir->VirtualAddress, sizeof(IMAGE_EXPORT_DIRECTORY))) {
        return false;
    }

    IMAGE_EXPORT_DIRECTORY* exp = (IMAGE_EXPORT_DIRECTORY*)(base + dir->VirtualAddress);
    const DWORD name_count = exp->NumberOfNames;
    const DWORD names_rva = exp->AddressOfNames;
    if (name_count == 0 || name_count > 65536) return false;
    if (!image_rva_to_section(sections, section_count, names_rva, (size_t)name_count * sizeof(DWORD))) {
        return false;
    }

    DWORD* names = (DWORD*)(base + names_rva);
    const size_t prefix_len = strlen(prefix);
    for (DWORD i = 0; i < name_count; i++) {
        const DWORD name_rva = names[i];
        IMAGE_SECTION_HEADER* name_sec = image_rva_to_section(sections, section_count, name_rva, prefix_len + 2);
        if (!name_sec) continue;
        const size_t span = name_sec->Misc.VirtualSize ? name_sec->Misc.VirtualSize : name_sec->SizeOfRawData;
        const size_t available = span - (size_t)(name_rva - name_sec->VirtualAddress);
        if (available < prefix_len + 2) continue;
        const char* nm = (const char*)(base + name_rva);
        if (nm[0] == '?' && strncmp(nm + 1, prefix, prefix_len) == 0) {
            return true;
        }
    }
    return false;
}

static bool has_export_with_prefix(HMODULE mod, const char* prefix) {
    __try {
        return has_export_with_prefix_impl(mod, prefix);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

static void read_ue4ss_version(HMODULE ue4ss) {
    wchar_t mod_path[MAX_PATH] = {0};
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_ue4ss_version, sizeof(g_ue4ss_version), "unknown", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);

    if (!ue4ss || GetModuleFileNameW(ue4ss, mod_path, MAX_PATH) == 0) return;
    DWORD handle = 0;
    DWORD sz = GetFileVersionInfoSizeW(mod_path, &handle);
    if (sz == 0 || sz > 65536) return;
    void* buf = malloc(sz);
    if (!buf) return;
    if (GetFileVersionInfoW(mod_path, 0, sz, buf)) {
        VS_FIXEDFILEINFO* ffi = nullptr;
        UINT len = 0;
        if (VerQueryValueW(buf, L"\\", (LPVOID*)&ffi, &len) && ffi && len >= sizeof(VS_FIXEDFILEINFO)) {
            char version[64];
            fmt_line(
                version,
                sizeof(version),
                "%u.%u.%u.%u",
                HIWORD(ffi->dwFileVersionMS),
                LOWORD(ffi->dwFileVersionMS),
                HIWORD(ffi->dwFileVersionLS),
                LOWORD(ffi->dwFileVersionLS)
            );
            AcquireSRWLockExclusive(&g_lock);
            strncpy_s(g_ue4ss_version, sizeof(g_ue4ss_version), version, _TRUNCATE);
            ReleaseSRWLockExclusive(&g_lock);
        }
    }
    free(buf);
}

static bool is_supported_ue4ss_version() {
    char ver[64];
    AcquireSRWLockShared(&g_lock);
    strncpy_s(ver, sizeof(ver), g_ue4ss_version, _TRUNCATE);
    ReleaseSRWLockShared(&g_lock);
    for (size_t i = 0; i < sizeof(kSupportedUe4ssVersions) / sizeof(kSupportedUe4ssVersions[0]); i++) {
        if (strcmp(ver, kSupportedUe4ssVersions[i]) == 0) return true;
    }
    return false;
}

// L3: keep SEH around the raw call only. The std::function is constructed (and
// may throw bad_alloc) outside __try, and every C++ exception is caught.
__declspec(noinline)
static void invoke_reg_pls_inner(FnRegPLS reg_pls, const std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>* cb) {
    reg_pls(*cb);
}

__declspec(noinline)
static bool invoke_reg_pls_seh(FnRegPLS reg_pls, const std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>* cb) {
    __try {
        invoke_reg_pls_inner(reg_pls, cb);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

static bool call_reg_pls(FnRegPLS reg_pls) {
    if (!reg_pls) return false;
    std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)> cb;
    try {
        cb = std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>(OnPreProcessLocalScript);
    } catch (...) {
        return false;
    }
    try {
        return invoke_reg_pls_seh(reg_pls, &cb);
    } catch (...) {
        return false;
    }
}

static bool resolve_props_from_ue4ss_seh(
    uint64_t hu_fn,
    uint64_t* io_ps_prop,
    uint64_t* io_pts_prop,
    int32_t* io_ps_offset,
    int32_t* io_pts_offset
) {
    HMODULE ue4ss = GetModuleHandleA("UE4SS.dll");
    if (!ue4ss || !hu_fn || !is_valid_mem((const void*)hu_fn, 0xE0, false)) return false;

    FnFNameCtor fname_ctor = (FnFNameCtor)GetProcAddress(ue4ss, kFNameCtorExport);
    FnFindProperty find_prop = (FnFindProperty)GetProcAddress(ue4ss, kFindPropertyExport);
    FnGetOffsetInternal get_offset = (FnGetOffsetInternal)GetProcAddress(ue4ss, kGetOffsetInternalExport);
    if (!fname_ctor || !find_prop) return false;

    __try {
        if (*io_ps_prop == 0) {
            uint64_t fn_ps = 0;
            fname_ctor(&fn_ps, L"PlayerStates", 0 /* FNAME_Find */, nullptr);
            if (fn_ps != 0) {
                void* p = find_prop((void*)hu_fn, fn_ps);
                if (is_canonical_ptr(p)) *io_ps_prop = (uint64_t)p;
            }
        }
        if (*io_pts_prop == 0) {
            uint64_t fn_pts = 0;
            fname_ctor(&fn_pts, L"Points", 0 /* FNAME_Find */, nullptr);
            if (fn_pts != 0) {
                void* p = find_prop((void*)hu_fn, fn_pts);
                if (is_canonical_ptr(p)) *io_pts_prop = (uint64_t)p;
            }
        }
        if (get_offset) {
            if (*io_ps_prop && *io_ps_offset < 0 && is_valid_mem((const void*)(*io_ps_prop), 0x48, false)) {
                *io_ps_offset = get_offset((const void*)(*io_ps_prop));
            }
            if (*io_pts_prop && *io_pts_offset < 0 && is_valid_mem((const void*)(*io_pts_prop), 0x48, false)) {
                *io_pts_offset = get_offset((const void*)(*io_pts_prop));
            }
        }
        return (*io_ps_prop != 0 && *io_pts_prop != 0 && *io_ps_prop != *io_pts_prop);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

// Note on return convention for all Cmd* exports:
// Lua calls these via package.loadlib(), which treats them as lua_CFunction
// (int fn(lua_State* L)) where the return value is the number of Lua stack
// results pushed! Returning non-zero without pushing onto L corrupts Lua's stack.
// Therefore: when L != nullptr (Lua), Cmd* always returns 0 and communicates
// outcomes via runtime/stats.txt (stats_seq, config_gen, mult_gen, last_cmd_status).
// When L == nullptr (direct native C++ callers/tests), Cmd* returns 0 on success
// and -1 on error.
__declspec(dllexport) int CmdEnsureHook(void* L) {
    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    ReleaseSRWLockExclusive(&g_lock);

    if (!g_path_ok) {
        set_abi_status("path_too_long", 0, false);
        set_last_cmd_status("path_too_long");
        return L ? 0 : -1;
    }

    if (InterlockedCompareExchange(&g_registered, 1, 0) != 0) {
        AcquireSRWLockExclusive(&g_lock);
        bool restart_req = g_abi_latched;
        strncpy_s(
            g_last_cmd_status,
            sizeof(g_last_cmd_status),
            restart_req ? "already_registered_restart_required" : "already_registered",
            _TRUNCATE
        );
        ReleaseSRWLockExclusive(&g_lock);
        return (!L && restart_req) ? -1 : 0;
    }

    HMODULE ue4ss = GetModuleHandleA("UE4SS.dll");
    if (!ue4ss) {
        InterlockedExchange(&g_registered, 0);
        set_abi_status("missing_ue4ss_dll", 0, false);
        set_last_cmd_status("missing_ue4ss_dll");
        return L ? 0 : -1;
    }

    read_ue4ss_version(ue4ss);
    if (!is_supported_ue4ss_version()) {
        InterlockedExchange(&g_registered, 0);
        set_abi_status("unsupported_ue4ss_version", 0, false);
        set_last_cmd_status("unsupported_ue4ss_version");
        return L ? 0 : -1;
    }

    FnRegPLS reg_pls = (FnRegPLS)GetProcAddress(ue4ss, kExactPrePlsExport);
    if (!reg_pls) {
        const char* reason = has_export_with_prefix(ue4ss, kPrePlsPrefix)
            ? "incompatible_pre_pls_export"
            : "missing_pre_pls_export";
        InterlockedExchange(&g_registered, 0);
        set_abi_status(reason, 0, false);
        set_last_cmd_status(reason);
        return L ? 0 : -1;
    }

    // M7: the GameThread guard is mandatory. Without it the callback cannot
    // prove it runs on the GameThread, so registration fails closed instead of
    // silently dropping the guard.
    FnIsInGameThread is_gt = (FnIsInGameThread)GetProcAddress(ue4ss, kIsInGameThreadExport);
    if (!is_gt) {
        InterlockedExchange(&g_registered, 0);
        g_is_in_game_thread = nullptr;
        set_abi_status("missing_is_in_game_thread_export", 0, false);
        set_last_cmd_status("missing_is_in_game_thread_export");
        return L ? 0 : -1;
    }
    g_is_in_game_thread = is_gt;

    if (!call_reg_pls(reg_pls)) {
        InterlockedExchange(&g_registered, 0);
        g_is_in_game_thread = nullptr;
        set_abi_status("register_seh_fault", 0, false);
        set_last_cmd_status("register_seh_fault");
        return L ? 0 : -1;
    }

    set_abi_status("ok", 1, false);
    set_last_cmd_status("ok");
    return 0;
}

// Parsed config.cfg contents.
struct ParsedConfig {
    uint64_t hu_fn;
    uint64_t ps_prop;
    uint64_t pts_prop;
    int32_t ps_offset;
    int32_t pts_offset;
    int32_t min_points;
    int round_mode;
    uint64_t config_gen;
    uint64_t instance_id;
    uint32_t file_checksum;
    bool enabled;
    bool saw_hu_fn;
    bool saw_enabled;
    bool saw_rounding;
    bool saw_min_points;
    bool saw_cfg_gen;
    bool saw_checksum;
    bool saw_instance_id;
};

// Returns nullptr on success or a stable status string on failure.
static const char* parse_config_file(const char* content, size_t len, ParsedConfig* out) {
    memset(out, 0, sizeof(*out));
    out->ps_offset = -1;
    out->pts_offset = -1;
    out->round_mode = ROUND_CARRY;
    uint32_t computed_hash = 2166136261u;
    IpcLineCursor cursor = { content, len, 0 };
    const char* raw_line = nullptr;
    size_t line_len = 0;

    while (next_ipc_line(&cursor, &raw_line, &line_len)) {
        if (line_len > MAX_IPC_LINE_BYTES) return "config_line_too_long";
        if (has_control_bytes(raw_line, line_len)) return "control_byte_in_label";
        char line[MAX_IPC_LINE_BYTES + 1];
        memcpy(line, raw_line, line_len);
        line[line_len] = '\0';
        trim_crlf(line);
        size_t trimmed_len = strlen(line);
        if (trimmed_len == 0 || line[0] == '#') continue;

        if (strncmp(line, "checksum=", 9) == 0) {
            uint64_t parsed_checksum = 0;
            if (!parse_hex_u64_strict(line + 9, &parsed_checksum) || parsed_checksum > 0xFFFFFFFFULL) {
                return "config_bad_checksum_fmt";
            }
            out->file_checksum = (uint32_t)parsed_checksum;
            out->saw_checksum = true;
            continue;
        }

        computed_hash = fnv1a_32_line(computed_hash, line, trimmed_len);

        if (strncmp(line, "config_gen=", 11) == 0) {
            if (!parse_u64_dec_strict(line + 11, &out->config_gen)) return "config_malformed";
            out->saw_cfg_gen = true;
        } else if (strncmp(line, "hu_fn=", 6) == 0) {
            if (!parse_hex_u64_strict(line + 6, &out->hu_fn)) return "config_malformed";
            out->saw_hu_fn = true;
        } else if (strncmp(line, "ps_prop=", 8) == 0) {
            if (!parse_hex_u64_strict(line + 8, &out->ps_prop)) return "config_malformed";
        } else if (strncmp(line, "pts_prop=", 9) == 0) {
            if (!parse_hex_u64_strict(line + 9, &out->pts_prop)) return "config_malformed";
        } else if (strncmp(line, "ps_offset=", 10) == 0) {
            if (!parse_i32_dec_strict(line + 10, &out->ps_offset) ||
                out->ps_offset < 0 || out->ps_offset > 4096) {
                return "config_malformed";
            }
        } else if (strncmp(line, "pts_offset=", 11) == 0) {
            if (!parse_i32_dec_strict(line + 11, &out->pts_offset) ||
                out->pts_offset < 0 || out->pts_offset > 4096) {
                return "config_malformed";
            }
        } else if (strncmp(line, "enabled=", 8) == 0) {
            int32_t en_v = 0;
            if (!parse_i32_dec_strict(line + 8, &en_v) || (en_v != 0 && en_v != 1)) return "config_malformed";
            out->enabled = (en_v == 1);
            out->saw_enabled = true;
        } else if (strncmp(line, "min_points=", 11) == 0) {
            if (!parse_i32_dec_strict(line + 11, &out->min_points) ||
                out->min_points < 0 || out->min_points > 100) {
                return "config_malformed";
            }
            out->saw_min_points = true;
        } else if (strncmp(line, "rounding=", 9) == 0) {
            const char* m = line + 9;
            if (strcmp(m, "round") == 0) out->round_mode = ROUND_NEAREST;
            else if (strcmp(m, "floor") == 0) out->round_mode = ROUND_FLOOR;
            else if (strcmp(m, "ceil") == 0) out->round_mode = ROUND_CEIL;
            else if (strcmp(m, "carry") == 0) out->round_mode = ROUND_CARRY;
            else return "config_malformed";
            out->saw_rounding = true;
        } else if (strncmp(line, "instance_id=", 12) == 0) {
            if (!parse_hex_u64_strict(line + 12, &out->instance_id)) return "config_malformed";
            out->saw_instance_id = true;
        } else {
            return "config_unknown_key";
        }
    }

    if (!out->saw_hu_fn || !out->saw_enabled || !out->saw_rounding || !out->saw_min_points) {
        return "config_incomplete";
    }
    if ((out->saw_cfg_gen && !out->saw_checksum) ||
        (out->saw_checksum && (uint32_t)out->file_checksum != computed_hash)) {
        return "config_checksum_mismatch";
    }
    return nullptr;
}

__declspec(dllexport) int CmdConfigure(void* L) {
    ensure_runtime_dir();
    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    const uint64_t my_instance = g_instance_id;
    ReleaseSRWLockExclusive(&g_lock);

    wchar_t path[MAX_PATH];
    if (!require_runtime_path(path, MAX_PATH, L"config.cfg")) return L ? 0 : -1;

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"rb");
    if (!f) {
        set_last_cmd_status("config_open_failed");
        return L ? 0 : -1;
    }

    size_t file_len = 0;
    const char* read_status = nullptr;
    char* content = read_ipc_file(f, MAX_IPC_FILE_BYTES, &file_len, &read_status);
    fclose(f);
    if (!content) {
        set_last_cmd_status(read_status ? read_status : "config_read_failed");
        return L ? 0 : -1;
    }

    ParsedConfig parsed;
    const char* parse_status = parse_config_file(content, file_len, &parsed);
    free(content);

    if (parse_status) {
        set_last_cmd_status(parse_status);
        return L ? 0 : -1;
    }
    if (parsed.saw_instance_id && parsed.instance_id != my_instance) {
        // M9b: another process owns this file. Non-latching rejection; the
        // previous valid state is kept and a correct file is accepted later.
        set_last_cmd_status("foreign_config_instance");
        return L ? 0 : -1;
    }

    uint64_t hu_fn = parsed.hu_fn;
    uint64_t ps_prop = parsed.ps_prop;
    uint64_t pts_prop = parsed.pts_prop;
    int32_t ps_offset = parsed.ps_offset;
    int32_t pts_offset = parsed.pts_offset;

    if (hu_fn != 0 && (ps_prop == 0 || pts_prop == 0)) {
        resolve_props_from_ue4ss_seh(hu_fn, &ps_prop, &pts_prop, &ps_offset, &pts_offset);
    }

    if (parsed.enabled) {
        if (!hu_fn || !is_canonical_ptr((const void*)hu_fn)) {
            set_last_cmd_status("config_invalid_hunter_fn");
            return L ? 0 : -1;
        }
        if (!ps_prop || !pts_prop || ps_prop == pts_prop ||
            !is_canonical_ptr((const void*)ps_prop) || !is_canonical_ptr((const void*)pts_prop)) {
            set_last_cmd_status("missing_prop_identity");
            return L ? 0 : -1;
        }
    }

    // M8: resolve FArrayProperty::Inner and verify element widths (8 / 4)
    // before ever casting the out-parameters. Verification failure aborts an
    // enabling configure (fail closed) but still records the observed sizes.
    int32_t ps_element_size = -1;
    int32_t pts_element_size = -1;
    bool param_types_ok = false;
    if (ps_prop && pts_prop && ps_prop != pts_prop) {
        param_types_ok = verify_param_types(ps_prop, pts_prop, &ps_element_size, &pts_element_size);
    }
    if (parsed.enabled && !param_types_ok) {
        AcquireSRWLockExclusive(&g_lock);
        g_param_size_ps = ps_element_size;
        g_param_size_pts = pts_element_size;
        ReleaseSRWLockExclusive(&g_lock);
        set_abi_status("param_type_mismatch", 0, false);
        set_last_cmd_status("param_type_mismatch");
        return L ? 0 : -1;
    }

    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    if (g_abi_latched) {
        g_config.enabled = false;
        strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "restart_required", _TRUNCATE);
        ReleaseSRWLockExclusive(&g_lock);
        return L ? 0 : -1;
    }
    if (g_data_warn) {
        // Data-class quarantine: keep the safe (disarmed) state until the
        // operator/Lua clears it through CmdReenable.
        g_config.enabled = false;
        strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "data_latched", _TRUNCATE);
        ReleaseSRWLockExclusive(&g_lock);
        return L ? 0 : -1;
    }
    g_config.hunter_fn = hu_fn;
    g_config.ps_prop = ps_prop;
    g_config.pts_prop = pts_prop;
    g_config.ps_offset = ps_offset;
    g_config.pts_offset = pts_offset;
    g_config.round_mode = parsed.round_mode;
    g_config.min_points = parsed.min_points;
    g_config.enabled = parsed.enabled;
    g_config.param_types_ok = param_types_ok;
    if (parsed.saw_cfg_gen) g_config.config_gen = parsed.config_gen;
    g_param_size_ps = ps_element_size;
    g_param_size_pts = pts_element_size;
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "ok", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

struct ParsedRow {
    uint64_t ps_addr;
    double mult;
    double size_val;
    char label[40];
};

struct ParsedMultipliers {
    uint64_t round_token;
    uint64_t mult_gen;
    uint64_t instance_id;
    uint32_t file_checksum;
    bool enabled;
    bool saw_enabled;
    bool saw_token;
    bool saw_mult_gen;
    bool saw_checksum;
    bool saw_instance_id;
    int row_count;
    ParsedRow rows[MAX_PLAYER_ENTRIES];
};

// Returns nullptr on success, a stable status string on failure, and sets
// *out_warn when the file contains a data-class anomaly (unclampable multiplier)
// that must be counted without rejecting the whole sync.
static const char* parse_multipliers_file(const char* content, size_t len, ParsedMultipliers* out, bool* out_warn) {
    memset(out, 0, sizeof(*out));
    *out_warn = false;
    uint32_t computed_hash = 2166136261u;
    IpcLineCursor cursor = { content, len, 0 };
    const char* raw_line = nullptr;
    size_t line_len = 0;

    while (next_ipc_line(&cursor, &raw_line, &line_len)) {
        if (line_len > MAX_IPC_LINE_BYTES) return "mult_line_too_long";
        if (has_control_bytes(raw_line, line_len)) return "control_byte_in_label";
        char line[MAX_IPC_LINE_BYTES + 1];
        memcpy(line, raw_line, line_len);
        line[line_len] = '\0';
        trim_crlf(line);
        size_t trimmed_len = strlen(line);
        if (trimmed_len == 0 || line[0] == '#') continue;

        if (strncmp(line, "checksum=", 9) == 0) {
            uint64_t parsed_checksum = 0;
            if (!parse_hex_u64_strict(line + 9, &parsed_checksum) || parsed_checksum > 0xFFFFFFFFULL) {
                return "mult_bad_checksum_fmt";
            }
            out->file_checksum = (uint32_t)parsed_checksum;
            out->saw_checksum = true;
            continue;
        }

        computed_hash = fnv1a_32_line(computed_hash, line, trimmed_len);

        if (strncmp(line, "mult_gen=", 9) == 0) {
            if (!parse_u64_dec_strict(line + 9, &out->mult_gen)) return "mult_malformed";
            out->saw_mult_gen = true;
        } else if (strncmp(line, "enabled=", 8) == 0) {
            int32_t en_v = 0;
            if (!parse_i32_dec_strict(line + 8, &en_v) || (en_v != 0 && en_v != 1)) return "mult_malformed";
            out->enabled = (en_v == 1);
            out->saw_enabled = true;
        } else if (strncmp(line, "round_token=", 12) == 0) {
            if (!parse_u64_dec_strict(line + 12, &out->round_token)) return "mult_malformed";
            out->saw_token = true;
        } else if (strncmp(line, "instance_id=", 12) == 0) {
            if (!parse_hex_u64_strict(line + 12, &out->instance_id)) return "mult_malformed";
            out->saw_instance_id = true;
        } else if (strncmp(line, "ps=", 3) == 0) {
            if (out->row_count >= MAX_PLAYER_ENTRIES) return "mult_too_many_rows";
            // Format: ps=<hex>|<mult>|<size>|<label>
            char* p1 = strchr(line + 3, '|');
            if (!p1) return "mult_bad_row";
            *p1++ = '\0';
            char* p2 = strchr(p1, '|');
            if (!p2) return "mult_bad_row";
            *p2++ = '\0';
            char* p3 = strchr(p2, '|');
            if (!p3) return "mult_bad_row";
            *p3++ = '\0';

            uint64_t ps_addr = 0;
            double mult_v = 0.0;
            double size_v = 0.0;
            if (!parse_hex_u64_strict(line + 3, &ps_addr) || ps_addr == 0 ||
                !is_canonical_ptr((const void*)ps_addr) ||
                !parse_double_strict(p1, &mult_v) || !(mult_v > 0.0) ||
                !parse_double_strict(p2, &size_v) ||
                !(size_v >= 0.0 && size_v <= MAX_IPC_SIZE)) {
                return (size_v > MAX_IPC_SIZE) ? "mult_size_out_of_range" : "mult_bad_row";
            }
            // Label sanitation (L5): printable bytes only, bounded copy.
            if (has_control_bytes(p3, strlen(p3))) return "control_byte_in_label";

            ParsedRow& row = out->rows[out->row_count++];
            row.ps_addr = ps_addr;
            const double clamped = clamp_mult(mult_v);
            if (clamped != mult_v) *out_warn = true;
            row.mult = clamped;
            row.size_val = size_v;
            strncpy_s(row.label, sizeof(row.label), p3, _TRUNCATE);
        } else {
            return "mult_unknown_key";
        }
    }

    if (!out->saw_enabled || !out->saw_token) return "mult_incomplete";
    if ((out->saw_mult_gen && !out->saw_checksum) ||
        (out->saw_checksum && (uint32_t)out->file_checksum != computed_hash)) {
        return "mult_checksum_mismatch";
    }
    return nullptr;
}

__declspec(dllexport) int CmdSyncMultipliers(void* L) {
    ensure_runtime_dir();
    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    const uint64_t my_instance = g_instance_id;
    ReleaseSRWLockExclusive(&g_lock);

    wchar_t path[MAX_PATH];
    if (!require_runtime_path(path, MAX_PATH, L"multipliers.cfg")) return L ? 0 : -1;

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"rb");
    if (!f) {
        set_last_cmd_status("mult_open_failed");
        return L ? 0 : -1;
    }

    size_t file_len = 0;
    const char* read_status = nullptr;
    char* content = read_ipc_file(f, MAX_IPC_FILE_BYTES, &file_len, &read_status);
    fclose(f);
    if (!content) {
        set_last_cmd_status(read_status ? read_status : "mult_read_failed");
        return L ? 0 : -1;
    }

    ParsedMultipliers parsed;
    bool mult_warn = false;
    const char* parse_status = parse_multipliers_file(content, file_len, &parsed, &mult_warn);
    free(content);

    if (parse_status) {
        set_last_cmd_status(parse_status);
        return L ? 0 : -1;
    }
    if (parsed.saw_instance_id && parsed.instance_id != my_instance) {
        set_last_cmd_status("foreign_config_instance");
        return L ? 0 : -1;
    }

    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    if (g_abi_latched) {
        g_config.enabled = false;
        strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "restart_required", _TRUNCATE);
        ReleaseSRWLockExclusive(&g_lock);
        return L ? 0 : -1;
    }
    if (g_data_warn) {
        g_config.enabled = false;
        strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "data_latched", _TRUNCATE);
        ReleaseSRWLockExclusive(&g_lock);
        return L ? 0 : -1;
    }

    bool reset_round = (parsed.round_token != g_round_token);
    if (reset_round) {
        g_round_token = parsed.round_token;
        g_recent_head = 0;
        g_recent_count = 0;
    }
    g_sync_gen++;
    if (parsed.saw_mult_gen) g_mult_gen = parsed.mult_gen;
    if (mult_warn) record_data_warn_locked("mult_invalid");

    PlayerEntry updated[MAX_PLAYER_ENTRIES];
    int updated_count = 0;
    for (int i = 0; i < parsed.row_count && updated_count < MAX_PLAYER_ENTRIES; i++) {
        PlayerEntry e;
        memset(&e, 0, sizeof(e));
        e.ps_addr = parsed.rows[i].ps_addr;
        e.mult = parsed.rows[i].mult;
        e.size_val = parsed.rows[i].size_val;
        strncpy_s(e.label, sizeof(e.label), parsed.rows[i].label, _TRUNCATE);

        if (!reset_round) {
            PlayerEntry* prev = find_entry(e.ps_addr);
            if (prev) {
                if (fabs(prev->size_val - e.size_val) < 1e-4 && fabs(prev->mult - e.mult) < 1e-4) {
                    e.carry = prev->carry;
                }
                e.base_total = prev->base_total;
                e.scaled_total = prev->scaled_total;
                e.hits = prev->hits;
            }
        }
        updated[updated_count++] = e;
    }
    if (updated_count > 0) {
        memcpy(g_entries, updated, sizeof(PlayerEntry) * (size_t)updated_count);
    }
    g_entry_count = updated_count;
    g_config.enabled = parsed.enabled;
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "ok", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

__declspec(dllexport) int CmdResetStats(void* L) {
    (void)L;
    AcquireSRWLockExclusive(&g_lock);
    g_total_events = 0;
    g_total_base = 0;
    g_total_scaled = 0;
    g_recent_head = 0;
    g_recent_count = 0;
    for (int i = 0; i < g_entry_count; i++) {
        g_entries[i].carry = 0.0;
        g_entries[i].base_total = 0;
        g_entries[i].scaled_total = 0;
        g_entries[i].hits = 0;
    }
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "ok", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

// Explicitly disarm the hook from Lua. Because UE4SS's void-returning
// RegisterProcessLocalScriptFunctionPreCallback provides no unregister API,
// g_registered stays 1 and the ABI latch holds until process restart.
__declspec(dllexport) int CmdDisable(void* L) {
    (void)L;
    set_abi_status("disabled_by_lua", 0, true);
    set_last_cmd_status("disabled_by_lua");
    return 0;
}

// M6: clear a data-class quarantine latch. Never clears an ABI-class latch
// (that one needs a process restart because the callback cannot be unregistered).
__declspec(dllexport) int CmdReenable(void* L) {
    AcquireSRWLockExclusive(&g_lock);
    if (g_abi_latched) {
        strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "abi_latched", _TRUNCATE);
        ReleaseSRWLockExclusive(&g_lock);
        return L ? 0 : -1;
    }
    g_data_warn = false;
    g_warn_count = 0;
    g_consec_warn = 0;
    strncpy_s(g_last_warn_status, sizeof(g_last_warn_status), "none", _TRUNCATE);
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "reenabled", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

// Atomic stats write with a per-process temp file, then a retried rename (M9a).
static bool replace_stats_file(const wchar_t* tmp_path, const wchar_t* final_path) {
    for (int attempt = 0; attempt < 5; attempt++) {
        if (MoveFileExW(tmp_path, final_path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
            return true;
        }
        DWORD err = GetLastError();
        if (err != ERROR_SHARING_VIOLATION && err != ERROR_ACCESS_DENIED) break;
        Sleep((DWORD)(attempt + 1));
    }
    return false;
}

// Emits one stats line, keeping the same FNV-1a-over-trimmed-lines checksum the
// Lua side validates. Formatting is truncation-safe (M14).
static void emit_stats_line(FILE* f, uint32_t* hash, bool* write_ok, const char* format, ...) {
    if (!*write_ok || !f || !hash) return;
    char line[512];
    va_list args;
    va_start(args, format);
    int written = _vsnprintf_s_l(line, sizeof(line), _TRUNCATE, format, c_locale(), args);
    va_end(args);
    const size_t len = (written < 0) ? strlen(line) : (size_t)written;
    *hash = fnv1a_32_line(*hash, line, len);
    if (fwrite(line, 1, len, f) != len || fputc('\n', f) == EOF) {
        *write_ok = false;
    }
}

__declspec(dllexport) int CmdWriteStats(void* L) {
    ensure_runtime_dir();

    wchar_t path[MAX_PATH];
    wchar_t tmp_path[MAX_PATH];
    if (!require_runtime_path(path, MAX_PATH, L"stats.txt")) return L ? 0 : -1;
    if (!make_stats_tmp_path(tmp_path, MAX_PATH)) {
        set_last_cmd_status("path_too_long");
        return L ? 0 : -1;
    }

    struct StatsSnapshot {
        LONG registered;
        LONG abi_ok;
        LONG abi_errors;
        LONG outparam_mode;
        LONG target_matches;
        LONG target_skips;
        LONG last_skip_code;
        bool abi_latched;
        bool data_warn;
        bool enabled;
        bool game_thread_guard;
        bool param_types_ok;
        int32_t param_size_ps;
        int32_t param_size_pts;
        int64_t warn_count;
        int32_t consec_warn;
        char abi_status[64];
        char last_cmd_status[64];
        char last_warn_status[64];
        char ue4ss_version[64];
        uint64_t instance_id;
        uint64_t stats_seq;
        uint64_t config_gen;
        uint64_t mult_gen;
        uint64_t round_token;
        uint64_t sync_gen;
        int64_t total_events;
        int64_t total_base;
        int64_t total_scaled;
        int entry_count;
        PlayerEntry entries[MAX_PLAYER_ENTRIES];
        int recent_count;
        RecentEvent recent[16];
    };

    StatsSnapshot* snap = (StatsSnapshot*)malloc(sizeof(StatsSnapshot));
    if (!snap) {
        set_last_cmd_status("stats_oom");
        return L ? 0 : -1;
    }

    AcquireSRWLockShared(&g_lock);
    snap->registered = InterlockedCompareExchange(&g_registered, 0, 0);
    snap->abi_ok = InterlockedCompareExchange(&g_abi_ok, 0, 0);
    snap->abi_errors = InterlockedCompareExchange(&g_abi_errors, 0, 0);
    snap->outparam_mode = InterlockedCompareExchange(&g_outparam_mode, 0, 0);
    snap->target_matches = InterlockedCompareExchange(&g_target_matches, 0, 0);
    snap->target_skips = InterlockedCompareExchange(&g_target_skips, 0, 0);
    snap->last_skip_code = InterlockedCompareExchange(&g_last_skip_code, 0, 0);
    snap->abi_latched = g_abi_latched;
    snap->data_warn = g_data_warn;
    snap->enabled = g_config.enabled;
    snap->game_thread_guard = (g_is_in_game_thread != nullptr);
    snap->param_types_ok = g_config.param_types_ok;
    snap->param_size_ps = g_param_size_ps;
    snap->param_size_pts = g_param_size_pts;
    snap->warn_count = g_warn_count;
    snap->consec_warn = g_consec_warn;
    strncpy_s(snap->abi_status, sizeof(snap->abi_status), g_abi_status, _TRUNCATE);
    strncpy_s(snap->last_cmd_status, sizeof(snap->last_cmd_status), g_last_cmd_status, _TRUNCATE);
    strncpy_s(snap->last_warn_status, sizeof(snap->last_warn_status), g_last_warn_status, _TRUNCATE);
    strncpy_s(snap->ue4ss_version, sizeof(snap->ue4ss_version), g_ue4ss_version, _TRUNCATE);
    snap->instance_id = g_instance_id;
    snap->stats_seq = g_stats_seq + 1;
    snap->config_gen = g_config.config_gen;
    snap->mult_gen = g_mult_gen;
    snap->round_token = g_round_token;
    snap->sync_gen = g_sync_gen;
    snap->total_events = g_total_events;
    snap->total_base = g_total_base;
    snap->total_scaled = g_total_scaled;
    snap->entry_count = g_entry_count;
    if (g_entry_count > 0) {
        memcpy(snap->entries, g_entries, sizeof(PlayerEntry) * (size_t)g_entry_count);
    }
    snap->recent_count = g_recent_count;
    int start = (g_recent_count < 16) ? 0 : g_recent_head;
    for (int k = 0; k < snap->recent_count; k++) {
        snap->recent[k] = g_recent[(start + k) % 16];
    }
    ReleaseSRWLockShared(&g_lock);

    FILE* f = nullptr;
    _wfopen_s(&f, tmp_path, L"w");
    if (!f) {
        free(snap);
        set_last_cmd_status("stats_open_failed");
        return L ? 0 : -1;
    }

    uint32_t hash = 2166136261u;
    bool write_ok = true;
    const char* restart_kind = snap->abi_latched ? "abi" : (snap->data_warn ? "data" : "none");

    emit_stats_line(f, &hash, &write_ok, "instance_id=%llX", (unsigned long long)snap->instance_id);
    emit_stats_line(f, &hash, &write_ok, "stats_seq=%llu", (unsigned long long)snap->stats_seq);
    emit_stats_line(f, &hash, &write_ok, "config_gen=%llu", (unsigned long long)snap->config_gen);
    emit_stats_line(f, &hash, &write_ok, "mult_gen=%llu", (unsigned long long)snap->mult_gen);
    emit_stats_line(f, &hash, &write_ok, "last_cmd_status=%s", snap->last_cmd_status);
    emit_stats_line(f, &hash, &write_ok, "hook_registered=%ld", snap->registered);
    emit_stats_line(f, &hash, &write_ok, "abi_ok=%ld", snap->abi_ok);
    emit_stats_line(f, &hash, &write_ok, "abi_errors=%ld", snap->abi_errors);
    emit_stats_line(f, &hash, &write_ok, "abi_status=%s", snap->abi_status);
    emit_stats_line(f, &hash, &write_ok, "restart_required=%d", snap->abi_latched ? 1 : 0);
    emit_stats_line(f, &hash, &write_ok, "restart_kind=%s", restart_kind);
    emit_stats_line(f, &hash, &write_ok, "game_thread_guard=%d", snap->game_thread_guard ? 1 : 0);
    emit_stats_line(f, &hash, &write_ok, "ue4ss_version=%s", snap->ue4ss_version);
    // Deterministic build identity (see SIZESCORE_BUILD_STAMP): no wall-clock
    // timestamp is embedded, so /Brepro builds stay byte-reproducible.
    emit_stats_line(f, &hash, &write_ok, "build_stamp=%s", SIZESCORE_BUILD_STAMP);
    emit_stats_line(f, &hash, &write_ok, "source_sha256=%s", SIZESCORE_SOURCE_SHA256);
    emit_stats_line(f, &hash, &write_ok, "build_script_sha256=%s", SIZESCORE_BUILD_SCRIPT_SHA256);
    emit_stats_line(f, &hash, &write_ok, "toolset=%s", kToolset);
    emit_stats_line(f, &hash, &write_ok, "enabled=%d", snap->enabled ? 1 : 0);
    emit_stats_line(f, &hash, &write_ok, "round_token=%llu", (unsigned long long)snap->round_token);
    emit_stats_line(f, &hash, &write_ok, "sync_gen=%llu", (unsigned long long)snap->sync_gen);
    emit_stats_line(f, &hash, &write_ok, "outparam_mode=%ld", snap->outparam_mode);
    emit_stats_line(f, &hash, &write_ok, "param_types_ok=%d", snap->param_types_ok ? 1 : 0);
    emit_stats_line(f, &hash, &write_ok, "param_sizes=%d,%d", snap->param_size_ps, snap->param_size_pts);
    emit_stats_line(f, &hash, &write_ok, "target_matches=%ld", snap->target_matches);
    emit_stats_line(f, &hash, &write_ok, "target_skips=%ld", snap->target_skips);
    emit_stats_line(f, &hash, &write_ok, "last_skip_status=%s", skip_code_to_name(snap->last_skip_code));
    emit_stats_line(f, &hash, &write_ok, "warn_count=%lld", (long long)snap->warn_count);
    emit_stats_line(f, &hash, &write_ok, "last_warn_status=%s", snap->last_warn_status);
    emit_stats_line(f, &hash, &write_ok, "total_events=%lld", (long long)snap->total_events);
    emit_stats_line(f, &hash, &write_ok, "total_base=%lld", (long long)snap->total_base);
    emit_stats_line(f, &hash, &write_ok, "total_scaled=%lld", (long long)snap->total_scaled);
    emit_stats_line(f, &hash, &write_ok, "entries=%d", snap->entry_count);

    for (int i = 0; i < snap->entry_count; i++) {
        const PlayerEntry& e = snap->entries[i];
        emit_stats_line(
            f,
            &hash,
            &write_ok,
            "entry=%llX|mult=%.4f|size=%.4f|carry=%.4f|base=%lld|scaled=%lld|hits=%d|label=%s",
            (unsigned long long)e.ps_addr,
            e.mult,
            e.size_val,
            e.carry,
            (long long)e.base_total,
            (long long)e.scaled_total,
            e.hits,
            e.label
        );
    }
    for (int k = 0; k < snap->recent_count; k++) {
        const RecentEvent& ev = snap->recent[k];
        emit_stats_line(
            f,
            &hash,
            &write_ok,
            "event=%llX|base=%d|scaled=%d|mult=%.4f|carry=%.4f",
            (unsigned long long)ev.ps_addr,
            ev.base_pts,
            ev.scaled_pts,
            ev.mult,
            ev.carry_after
        );
    }

    if (write_ok && fprintf(f, "checksum=%08x\n", hash) < 0) {
        write_ok = false;
    }
    if (ferror(f) != 0) write_ok = false;
    if (fflush(f) != 0) write_ok = false;
    if (fclose(f) != 0) write_ok = false;

    if (!write_ok || !replace_stats_file(tmp_path, path)) {
        DeleteFileW(tmp_path);
        free(snap);
        set_last_cmd_status("stats_write_failed");
        return L ? 0 : -1;
    }

    AcquireSRWLockExclusive(&g_lock);
    if (snap->stats_seq > g_stats_seq) {
        g_stats_seq = snap->stats_seq;
    }
    ReleaseSRWLockExclusive(&g_lock);

    free(snap);
    return 0;
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD ul_reason_for_call, LPVOID lpReserved) {
    (void)lpReserved;
    if (ul_reason_for_call == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(hModule);
        wchar_t path[MAX_PATH] = {0};
        DWORD len = GetModuleFileNameW(hModule, path, MAX_PATH);
        if (len == 0 || len >= MAX_PATH) {
            // M14: refuse to operate instead of building truncated paths; stats
            // reporting may be impossible here, but every Cmd* returns
            // `path_too_long` in last_cmd_status.
            g_path_ok = false;
            strncpy_s(g_abi_status, sizeof(g_abi_status), "path_too_long", _TRUNCATE);
            InterlockedExchange(&g_abi_ok, 0);
            return TRUE;
        }
        // Strip \<file> and \bin -> <mod_root>. The longest runtime file name
        // ("stats.<pid>.tmp") must still fit in MAX_PATH.
        wchar_t* slash = wcsrchr(path, L'\\');
        if (slash) {
            *slash = L'\0';
            slash = wcsrchr(path, L'\\');
            if (slash && _wcsicmp(slash, L"\\bin") == 0) {
                *slash = L'\0';
            }
        }
        const size_t root_len = wcslen(path);
        const size_t worst_suffix = wcslen(L"\\runtime\\stats.4294967295.tmp");
        if (root_len + worst_suffix + 1 >= MAX_PATH) {
            g_path_ok = false;
            strncpy_s(g_abi_status, sizeof(g_abi_status), "path_too_long", _TRUNCATE);
            InterlockedExchange(&g_abi_ok, 0);
            return TRUE;
        }
        wcsncpy_s(g_mod_root, MAX_PATH, path, _TRUNCATE);
        wchar_t rt_dir[MAX_PATH] = {0};
        if (!make_runtime_path(rt_dir, MAX_PATH, L"")) {
            g_path_ok = false;
            strncpy_s(g_abi_status, sizeof(g_abi_status), "path_too_long", _TRUNCATE);
            InterlockedExchange(&g_abi_ok, 0);
            return TRUE;
        }
        size_t rlen = wcslen(rt_dir);
        if (rlen > 0 && rt_dir[rlen - 1] == L'\\') rt_dir[rlen - 1] = L'\0';
        if (rt_dir[0] != L'\0') CreateDirectoryW(rt_dir, nullptr);
    }
    return TRUE;
}

} // extern "C"
