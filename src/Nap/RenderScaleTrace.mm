// 绝区零 渲染分辨率改写:
//   1) renderScale 倍率 x DM_RS_MULT —— hook UniversalRenderPipelineAsset.set_renderScale
//   2) 名字以 RTUnit 开头的 RenderTexture 放大 DM_RT_SCALE 倍
//
// set_renderScale 是有函数体的托管方法(见下方反汇编), 不是 icall 桩, 没有可替换的
// icall 槽位 (Il2CppFindIcallSlot 找不到), 按 README 的规则只能用 DobbyHook 做内联 hook.
// 它唯一的直接调用点是 GraphicSettings.SetRenderScale(3.4.0: bl @0x13b10f6c), 但调用点
// 在 UnityFramework 里, dylib 与它的加载距离不保证落在 bl 的 ±128MB 内, 也不能可靠
// 地改成 bl 到我们这里.
//
// 依据(3.4.0 反汇编, set_renderScale @0x13c07f34):
//   09: mov  x0, x19
//   10: bl   ValidateRenderScale
//   11: str  s0, [x19, #0xd0]     ; renderScale 存 +0xd0
//   签名就是: void set_renderScale(URPAsset* self, float scale)
#include "runtime.h"

#import <Foundation/Foundation.h>
#include <string.h>
#include <dlfcn.h>
#include "dobby.h"
#include <atomic>
#include <limits.h>
#include <pthread.h>

#define DM_RS_MULT 2.0f
#define DM_RT_SCALE 2

// 原生方法签名: (this, float)
typedef void (*FnSetRenderScale)(void* self, float scale);
static FnSetRenderScale orig_setRenderScale;

// 在托管 Create 入口检查 RTUnit，保留实例和 MethodInfo 参数。
using FnRtCreate = bool (*)(void*, const void*);
static std::atomic<FnRtCreate> orig_rtCreate{nullptr};
static struct {
    void* klass;
    Il2CppMethod getName, getW, getH, setW, setH, created;
} sDmRt;

static bool DmRtSize(const uint16_t* s, int len, int& w, int& h) {
    if (!s || len < 40 || len > 128) return false;
    for (int k = 0; k < 6; ++k) if (s[k] != "RTUnit"[k]) return false;

    // 名字里的 _<宽>x<高>_ 是原始尺寸，解析时也要给倍率留出空间。
    auto number = [&](int& i) {
        int n = 0;
        while (i < len && s[i] >= '0' && s[i] <= '9') {
            int digit = s[i++] - '0';
            if (n > (INT_MAX / DM_RT_SCALE - digit) / 10) return 0;
            n = n * 10 + digit;
        }
        return n;
    };
    for (int k = 6; k < len; ++k) {
        if (s[k] != '_') continue;
        int i = k + 1;
        w = number(i);
        if (!w || i >= len || s[i++] != 'x') continue;
        h = number(i);
        if (h && i < len && s[i] == '_') return true;
    }
    return false;
}

static bool DmRtMatches(void* tex, int w, int h) {
    return Il2CppInvokeInt(&sDmRt.getW, tex) == w && Il2CppInvokeInt(&sDmRt.getH, tex) == h;
}

static bool DmRtSetSize(void* tex, int w, int h) {
    void *ew = NULL, *eh = NULL;
    gIl2CppApi.runtime_invoke(sDmRt.setW.info, tex, (void*[]){ &w }, &ew);
    gIl2CppApi.runtime_invoke(sDmRt.setH.info, tex, (void*[]){ &h }, &eh);
    return !ew && !eh && DmRtMatches(tex, w, h);
}

static bool HookRtCreate(void* tex, const void* method) {
    // Dobby 写入跳板后才返回原函数，其他线程可能先进入这里。
    FnRtCreate create = orig_rtCreate.load(std::memory_order_acquire);
    if (!create) {
        orig_rtCreate.wait(nullptr);
        create = orig_rtCreate.load(std::memory_order_acquire);
    }
    static bool busy; // 仅主线程读写
    if (!tex || !pthread_main_np() || busy || gIl2CppApi.object_get_class(tex) != sDmRt.klass)
        return create(tex, method);

    busy = true;
    struct Reset { bool& flag; ~Reset() { flag = false; } } reset{busy};
    void* exc = NULL;
    void* name = gIl2CppApi.runtime_invoke(sDmRt.getName.info, tex, NULL, &exc);
    int w, h;
    if (exc || !name || !DmRtSize(gIl2CppApi.string_chars(name), gIl2CppApi.string_length(name), w, h) ||
        Il2CppInvokeBool(&sDmRt.created, tex, true) || !DmRtMatches(tex, w, h))
        return create(tex, method);

    if (DmRtSetSize(tex, w * DM_RT_SCALE, h * DM_RT_SCALE) && create(tex, method)) return true;
    // 改尺寸或创建失败时，仅在仍未分配的情况下恢复原尺寸并重试一次。
    if (Il2CppInvokeBool(&sDmRt.created, tex, true) || !DmRtSetSize(tex, w, h)) return false;
    return create(tex, method);
}

static void DmInstallRtCreate(void) {
    extern Il2CppImage gIl2CppFw;
    const char* dll = "UnityEngine.CoreModule.dll";
    if (!gIl2CppApi.object_get_class || !gIl2CppApi.object_unbox ||
        !gIl2CppApi.string_chars || !gIl2CppApi.string_length || !gIl2CppApi.runtime_invoke) return;
    sDmRt.klass = Il2CppClass(dll, "UnityEngine", "RenderTexture");
    sDmRt.getName   = Il2CppResolve(dll, "UnityEngine", "Object", "get_name", 0, NULL);
    sDmRt.getW      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "get_width", 0, NULL);
    sDmRt.getH      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "get_height", 0, NULL);
    sDmRt.setW      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "set_width", 1, NULL);
    sDmRt.setH      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "set_height", 1, NULL);
    sDmRt.created   = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "IsCreated", 0, NULL);
    Il2CppMethod create = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "Create", 0, NULL);
    if (!sDmRt.klass || !sDmRt.getName.info || !sDmRt.getW.info || !sDmRt.getH.info ||
        !sDmRt.setW.info || !sDmRt.setH.info || !sDmRt.created.info ||
        !create.code || !Il2CppInText(&gIl2CppFw, (uintptr_t)create.code, 16)) return;

    void* original = NULL;
    if (DobbyHook(create.code, (void*)HookRtCreate, &original) == 0) {
        orig_rtCreate.store((FnRtCreate)original, std::memory_order_release);
        orig_rtCreate.notify_all();
        DmLog("rt: 角色场景渲染目标放大已启动 (x%d)", DM_RT_SCALE);
    }
}

static void HookSetRenderScale(void* self, float scale) {
    static int n;
    const float want = scale * DM_RS_MULT;
    if (n++ < 60) {
        DmLog("scale: set_renderScale(self=%p, %.4f x %.1f -> %.4f) [#%d]",
              self, (double)scale, (double)DM_RS_MULT, (double)want, n);
    }
    if (orig_setRenderScale) orig_setRenderScale(self, want);
}

void DmZzzRenderScaleTraceStart(void) {

    void* urp = Il2CppClass("Unity.RenderPipelines.Universal.Runtime.dll",
                            "UnityEngine.Rendering.Universal", "UniversalRenderPipelineAsset");
    if (!urp) { DmLog("scale: 找不到 UniversalRenderPipelineAsset"); return; }

    // setter
    Il2CppMethod setter = { NULL, NULL };
    if (!Il2CppFindMethod(urp, "set_renderScale", 1, NULL, &setter) || !setter.code) {
        DmLog("scale: 找不到 set_renderScale");
    } else {
        Dl_info info; memset(&info, 0, sizeof info);
        const uintptr_t off = dladdr(setter.code, &info) && info.dli_fbase
                              ? (uintptr_t)setter.code - (uintptr_t)info.dli_fbase : 0;
        if (DobbyHook((void*)(uintptr_t)setter.code, (void*)HookSetRenderScale, (void**)&orig_setRenderScale) == 0) {
            DmLog("scale: UniversalRenderPipelineAsset.set_renderScale 已 hook %p (镜像偏移 0x%lx)",
                  setter.code, (unsigned long)off);
        } else {
            DmLog("scale: UniversalRenderPipelineAsset.set_renderScale hook 失败");
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        DmInstallRtCreate();
    });
}
