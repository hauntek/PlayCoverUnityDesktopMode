// 绝区零场景渲染倍率与原有诊断。
#include "runtime.h"

#import <Foundation/Foundation.h>
#include <string.h>
#include <atomic>
#include <cmath>
#include <dlfcn.h>
#include "dobby.h"

#define DM_RS_TRACE 1

constexpr float kRenderMultiplier = 2.0f;
typedef void (*FnSetRenderScale)(void* self, float scale);
static FnSetRenderScale orig_setRenderScale;
// Older game versions keep their previous default. The 3.4.0 menu starts off.
static std::atomic<bool> highQuality{true};
static std::atomic<int> traceCount{0};

static void HookSetRenderScale(void* self, float scale) {
    const float applied = highQuality.load() ? scale * kRenderMultiplier : scale;
    if (traceCount.fetch_add(1) < 60) {
        DmLog("rstr: set_renderScale(self=%p, %.4f -> %.4f)", self, (double)scale, (double)applied);
    }
    if (orig_setRenderScale) orig_setRenderScale(self, applied);
}

bool DmZzzRenderQualityAvailable(void) {
    return orig_setRenderScale != nullptr;
}

bool DmZzzSetRenderQuality(bool enabled, void* asset, float baseline) {
    if (!orig_setRenderScale || !asset || !std::isfinite(baseline) || baseline <= 0) return false;
    highQuality.store(enabled);
    HookSetRenderScale(asset, baseline);
    return true;
}

typedef float (*FnGetRenderScale)(void* self);
static FnGetRenderScale real_getRenderScale;

void DmZzzRenderScaleTraceStart(void) {
#if DM_RS_TRACE
    highQuality.store(![[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"3.4.0"]);
    void* urp = Il2CppClass("Unity.RenderPipelines.Universal.Runtime.dll",
                            "UnityEngine.Rendering.Universal", "UniversalRenderPipelineAsset");
    if (!urp) { DmLog("rstr: 找不到 UniversalRenderPipelineAsset"); return; }

    // setter
    Il2CppMethod setter = { NULL, NULL };
    if (!Il2CppFindMethod(urp, "set_renderScale", 1, NULL, &setter) || !setter.code) {
        DmLog("rstr: 找不到 set_renderScale");
    } else {
        Dl_info info; memset(&info, 0, sizeof info);
        const uintptr_t off = dladdr(setter.code, &info) && info.dli_fbase
                              ? (uintptr_t)setter.code - (uintptr_t)info.dli_fbase : 0;
        DmLog("rstr: set_renderScale @%p (off=%#lx)", setter.code, (unsigned long)off);
        if (DobbyHook((void*)(uintptr_t)setter.code, (void*)HookSetRenderScale,
                      (void**)&orig_setRenderScale) == 0) {
            DmLog("rstr: setter hook ok");
        } else {
            DmLog("rstr: setter hook 失败");
        }
    }

    // getter(只记录地址, 供对照)
    Il2CppMethod getter = { NULL, NULL };
    if (Il2CppFindMethod(urp, "get_renderScale", 0, NULL, &getter) && getter.code) {
        real_getRenderScale = (FnGetRenderScale)(uintptr_t)getter.code;
        DmLog("rstr: get_renderScale @%p", getter.code);
    }
    DmLog("rstr: 现在去 设置->画面 把 渲染精度 在 低/中/高 之间切换, 每次都会打印");
#else
    DmLog("rstr: 未启用");
#endif
}
