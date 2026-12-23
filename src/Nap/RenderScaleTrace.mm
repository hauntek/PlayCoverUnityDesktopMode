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
//
#include "runtime.h"

#import <Foundation/Foundation.h>
#include <string.h>
#include <dlfcn.h>
#include <limits.h>
#include "dobby.h"

#define DM_RS_MULT 2.0f
#define DM_RT_SCALE 2

// 原生方法签名: (this, float)
typedef void (*FnSetRenderScale)(void* self, float scale);
static FnSetRenderScale orig_setRenderScale;

// RenderTexture.Create 的 icall 槽位替换
static bool (*orig_create)(void *);

static struct {
    void* klass;
    Il2CppMethod allCams, getTarget, getName, getW, getH, setW, setH, release, create, created;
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

static bool CreateValue(void* tex) {
    if (!tex || !orig_create) return false;

    // 只对 RenderTexture 实例操作
    if (gIl2CppApi.object_get_class(tex) != sDmRt.klass) {
        return orig_create(tex);
    }

    void* exc = NULL;
    void* name = gIl2CppApi.runtime_invoke(sDmRt.getName.info, tex, NULL, &exc);
    int w, h;
    if (!name || exc || !DmRtSize(gIl2CppApi.string_chars(name), gIl2CppApi.string_length(name), w, h) ||
        Il2CppInvokeBool(&sDmRt.created, tex, true) || !DmRtMatches(tex, w, h)) {
        return orig_create(tex);
    }

    typedef struct { const void* klass; const void* monitor; int32_t length; uint16_t chars[]; } Str;
    char rtName[129];
    const int32_t len = ((Str*)name)->length > 128 ? 128 : ((Str*)name)->length;
    int o = 0;
    for (int32_t k = 0; k < len; k++) {
        const uint16_t c = ((Str*)name)->chars[k];
        rtName[o++] = (c >= 0x20 && c < 0x7F) ? (char)c : '?';
    }
    rtName[o] = 0;

    if (DmRtSetSize(tex, w * DM_RT_SCALE, h * DM_RT_SCALE) && orig_create(tex)) {
        DmLog("scale: %s  %dx%d -> %dx%d", rtName, w, h, w * DM_RT_SCALE, h * DM_RT_SCALE);
        return true;
    }

    if (DmRtSetSize(tex, w, h)) {
        bool retry = orig_create(tex);
        if (retry) {
            DmLog("scale: %s  %dx%d -> %dx%d 重试成功", rtName,
                  w * DM_RT_SCALE, h * DM_RT_SCALE, w, h);
        } else {
            DmLog("scale: %s  %dx%d -> 重试失败", rtName, w, h);
        }
        return retry;
    }

    if (Il2CppInvokeBool(&sDmRt.created, tex, true)) {
        DmLog("scale: %s 回滚失败但已分配 %dx%d", rtName,
              Il2CppInvokeInt(&sDmRt.getW, tex), Il2CppInvokeInt(&sDmRt.getH, tex));
        return true;
    }

    DmLog("scale: %s 创建失败且未分配", rtName);
    return false;
}

void DmZzzCreateTraceStart(void) {
    extern Il2CppImage gIl2CppFw;

    void* urp = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture");
    if (!urp) { DmLog("scale: 找不到 RenderTexture"); return; }

    void* obj = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Object");
    if (!obj) { DmLog("scale: 找不到 Object"); return; }

    sDmRt.klass     = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture");
    sDmRt.allCams   = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Camera", "get_allCameras", 0, NULL);
    sDmRt.getTarget = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Camera", "get_targetTexture", 0, NULL);
    sDmRt.getName   = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Object", "get_name", 0, NULL);
    sDmRt.getW      = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture", "get_width", 0, NULL);
    sDmRt.getH      = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture", "get_height", 0, NULL);
    sDmRt.setW      = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture", "set_width", 1, NULL);
    sDmRt.setH      = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture", "set_height", 1, NULL);
    sDmRt.release   = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture", "Release", 0, NULL);
    sDmRt.create    = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture", "Create", 0, NULL);
    sDmRt.created   = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "RenderTexture", "IsCreated", 0, NULL);

    const int ok = sDmRt.allCams.info && sDmRt.getTarget.info && sDmRt.getName.info &&
                   sDmRt.getW.info && sDmRt.getH.info && sDmRt.setW.info && sDmRt.setH.info &&
                   sDmRt.release.info && sDmRt.create.info && sDmRt.created.info;
    if (!ok) { DmLog("scale: sDmRt 方法解析失败"); return; }

    // setter
    Il2CppMethod setter = { NULL, NULL };
    if (!Il2CppFindMethod(urp, "Create", 0, NULL, &setter) || !setter.info) {
        DmLog("scale: 找不到 Create");
    } else {
        char icall[160] = "";
        void **slot = Il2CppFindIcallSlot(&gIl2CppFw, setter.info, icall, sizeof icall);
        if (!slot) {
            DmLog("scale: RenderTexture.Create 找不到 icall 槽位");
        } else {
            void* orig = *slot;
            *(void **)&orig_create = orig;
            if (Il2CppInstallIcallHook(slot, (void*)(uintptr_t)CreateValue, NULL)) {
                DmLog("scale: RenderTexture.Create 已 icall slot=%p orig=%p (%s)",
                      (void*)slot, orig, icall[0] ? icall : "?");
            } else {
                DmLog("scale: RenderTexture.Create icall 失败");
            }
        }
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
        DmZzzCreateTraceStart();
    });
}
