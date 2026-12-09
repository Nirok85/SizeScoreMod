#include <windows.h>
#include <stdint.h>
#include <wchar.h>
#include <functional>

// Mock UE4SS.dll used by tests/test_ue4ss_registration.cpp.
//
// MOCK_MODE values:
//   1 : full ABI surface (version 4.0.0.0, pre-PLS export, IsInGameThread,
//       FindProperty/FName/GetOffset_Internal) - the happy path.
//   2 : same ABI surface but version 5.0.0.0 - must be rejected by the
//       version allowlist before anything is registered.
//   3 : only the prefix-matching incompatible overload - the exact mangled
//       export is missing and must never be prefix-matched and called.
//   4 : full ABI surface but the registration export faults with an access
//       violation - must surface `register_seh_fault` without crashing.
//   5 : full ABI surface EXCEPT IsInGameThread - registration must fail closed
//       with `missing_is_in_game_thread_export` and register nothing.
#ifndef MOCK_MODE
#define MOCK_MODE 1
#endif

static std::function<void(void*, void*, void*)> g_captured_typed_cb;
static bool g_in_game_thread = true;
static int g_register_calls = 0;
static int g_incompatible_calls = 0;

// Fake reflection records shaped like UE 5.6 FProperty / FArrayProperty in the
// shipping (WITH_EDITORONLY_DATA=0) layout:
//   FProperty::ElementSize  = 0x34
//   FArrayProperty::Inner   = 0x78
// The SizeScoreHook verifies those element widths (M8) before scaling.
static uint8_t g_fake_ps_prop_storage[0x80] = {0};
static uint8_t g_fake_pts_prop_storage[0x80] = {0};
static uint8_t g_fake_ps_inner_storage[0x48] = {0};
static uint8_t g_fake_pts_inner_storage[0x48] = {0};
static int32_t g_ps_offset_val = 0;
static int32_t g_pts_offset_val = 16;
static void* g_expected_fn_ptr = nullptr;

static void init_fake_property_layout() {
    static bool initialized = false;
    if (initialized) return;
    initialized = true;
    // FField::ClassPrivate (a canonical, readable pointer is all the hook checks).
    *(void**)(g_fake_ps_prop_storage + 0x08) = (void*)g_fake_ps_prop_storage;
    *(void**)(g_fake_pts_prop_storage + 0x08) = (void*)g_fake_pts_prop_storage;
    *(void**)(g_fake_ps_inner_storage + 0x08) = (void*)g_fake_ps_inner_storage;
    *(void**)(g_fake_pts_inner_storage + 0x08) = (void*)g_fake_pts_inner_storage;
    // FArrayProperty::ElementSize == sizeof(FScriptArray) == 16.
    *(int32_t*)(g_fake_ps_prop_storage + 0x34) = 16;
    *(int32_t*)(g_fake_pts_prop_storage + 0x34) = 16;
    // Inner FProperty::ElementSize: PlayerStates = 8 (pointer), Points = 4 (int32).
    *(int32_t*)(g_fake_ps_inner_storage + 0x34) = 8;
    *(int32_t*)(g_fake_pts_inner_storage + 0x34) = 4;
    // FArrayProperty::Inner.
    *(void**)(g_fake_ps_prop_storage + 0x78) = g_fake_ps_inner_storage;
    *(void**)(g_fake_pts_prop_storage + 0x78) = g_fake_pts_inner_storage;
}

// Make the fake reflection records ready as soon as this mock DLL is loaded, so
// the hook's FindProperty path sees a well-formed FArrayProperty even before a
// test calls the pointer getters.
namespace {
struct FakeLayoutBootstrap {
    FakeLayoutBootstrap() {
        init_fake_property_layout();
    }
} g_fake_layout_bootstrap;
}

namespace RC { namespace Unreal {
    class UObject;
    struct FFrame {
        uint64_t slots[18];
    };

    enum EFindName {
        FNAME_Find = 0,
        FNAME_Add = 1
    };

    class FName {
    public:
        uint64_t data;
        __declspec(dllexport) FName(const wchar_t* name, EFindName find_type, void* unused) {
            (void)find_type;
            (void)unused;
            data = 0;
            if (name && wcscmp(name, L"PlayerStates") == 0) data = 1;
            else if (name && wcscmp(name, L"Points") == 0) data = 2;
        }
    };

    class FProperty {
    public:
        __declspec(dllexport) const int32_t& GetOffset_Internal() const {
            if ((const void*)this == (const void*)g_fake_ps_prop_storage) return g_ps_offset_val;
            return g_pts_offset_val;
        }
    };

    class UStruct {
    public:
        __declspec(dllexport) FProperty* FindProperty(FName name) {
            if (g_expected_fn_ptr && (void*)this != g_expected_fn_ptr) return nullptr;
            if (name.data == 1) return (FProperty*)(void*)g_fake_ps_prop_storage;
            if (name.data == 2) return (FProperty*)(void*)g_fake_pts_prop_storage;
            return nullptr;
        }
    };

#if MOCK_MODE == 1 || MOCK_MODE == 4
    // M7: every mode that must reach the registration call has to expose the
    // GameThread guard; mode 5 deliberately omits it.
    __declspec(dllexport) bool IsInGameThread() {
        return g_in_game_thread;
    }
#endif

    template <typename T>
    class TCallbackIterationData {
    public:
        int dummy;
    };

    struct FCallbackOptions {
        bool a;
        bool b;
    };

    namespace Hook {
#if MOCK_MODE == 1 || MOCK_MODE == 2 || MOCK_MODE == 5
        static std::function<void(UObject*, FFrame&, void*)> g_real_cb;
        __declspec(dllexport) void RegisterProcessLocalScriptFunctionPreCallback(
            std::function<void(UObject*, FFrame&, void*)> cb
        ) {
            g_register_calls++;
            g_real_cb = cb;
        }
#elif MOCK_MODE == 3
        // Prefix-matching incompatible overload (must NOT be called by SizeScoreHook.dll)
        __declspec(dllexport) uint64_t RegisterProcessLocalScriptFunctionPreCallback(
            std::function<void(TCallbackIterationData<void>&, UObject*, FFrame&, void*)> cb,
            FCallbackOptions opts
        ) {
            (void)cb;
            (void)opts;
            g_incompatible_calls++;
            return 42;
        }
#elif MOCK_MODE == 4
        __declspec(dllexport) void RegisterProcessLocalScriptFunctionPreCallback(
            std::function<void(UObject*, FFrame&, void*)> cb
        ) {
            (void)cb;
            g_register_calls++;
            RaiseException(EXCEPTION_ACCESS_VIOLATION, 0, 0, nullptr);
        }
#endif
    }
}}

extern "C" {

__declspec(dllexport) void __cdecl MockSetInGameThread(int v) {
    g_in_game_thread = (v != 0);
}

__declspec(dllexport) void __cdecl MockSetExpectedFunction(void* fn_ptr) {
    g_expected_fn_ptr = fn_ptr;
}

__declspec(dllexport) void* __cdecl MockGetPsPropPtr() {
    init_fake_property_layout();
    return (void*)g_fake_ps_prop_storage;
}

__declspec(dllexport) void* __cdecl MockGetPtsPropPtr() {
    init_fake_property_layout();
    return (void*)g_fake_pts_prop_storage;
}

__declspec(dllexport) int __cdecl MockGetRegisterCalls() {
    return g_register_calls;
}

__declspec(dllexport) int __cdecl MockGetIncompatibleCalls() {
    return g_incompatible_calls;
}

__declspec(dllexport) int __cdecl MockInvokeRegisteredCallback(void* ctx, void* frame_ptr, void* res) {
#if MOCK_MODE == 1 || MOCK_MODE == 2 || MOCK_MODE == 5
    if (!RC::Unreal::Hook::g_real_cb) return -1;
    RC::Unreal::Hook::g_real_cb(
        (RC::Unreal::UObject*)ctx,
        *(RC::Unreal::FFrame*)frame_ptr,
        res
    );
    return 0;
#else
    (void)ctx; (void)frame_ptr; (void)res;
    return -1;
#endif
}

} // extern "C"
