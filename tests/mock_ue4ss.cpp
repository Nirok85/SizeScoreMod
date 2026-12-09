#include <windows.h>
#include <stdint.h>
#include <wchar.h>
#include <functional>

#ifndef MOCK_MODE
#define MOCK_MODE 1
#endif

static std::function<void(void*, void*, void*)> g_captured_typed_cb;
static bool g_in_game_thread = true;
static int g_register_calls = 0;
static int g_incompatible_calls = 0;

static uint8_t g_fake_ps_prop_storage[0x80] = {0};
static uint8_t g_fake_pts_prop_storage[0x80] = {0};
static int32_t g_ps_offset_val = 0;
static int32_t g_pts_offset_val = 16;
static void* g_expected_fn_ptr = nullptr;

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

    __declspec(dllexport) bool IsInGameThread() {
        return g_in_game_thread;
    }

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
#if MOCK_MODE == 1 || MOCK_MODE == 2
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
    return (void*)g_fake_ps_prop_storage;
}

__declspec(dllexport) void* __cdecl MockGetPtsPropPtr() {
    return (void*)g_fake_pts_prop_storage;
}

__declspec(dllexport) int __cdecl MockGetRegisterCalls() {
    return g_register_calls;
}

__declspec(dllexport) int __cdecl MockGetIncompatibleCalls() {
    return g_incompatible_calls;
}

__declspec(dllexport) int __cdecl MockInvokeRegisteredCallback(void* ctx, void* frame_ptr, void* res) {
#if MOCK_MODE == 1 || MOCK_MODE == 2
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
