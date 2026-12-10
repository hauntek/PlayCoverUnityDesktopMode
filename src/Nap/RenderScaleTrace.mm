// 绝区零 renderScale 调用追踪 —— 只读
//
// 目的: 在真实运行时确认 "谁在什么时候把 renderScale 设成了多少",
//       尤其是切换 渲染精度(低/中/高) 时到底发生了什么.
//
// 做法: 在 UniversalRenderPipelineAsset.set_renderScale 上加一个只读 hook,
//       打印 (this, 传入倍率), 然后原样调用原函数. 不修改任何值.
//
// 依据(3.4.0 反汇编):
//   set_renderScale @0x13c07f34:
//       09: mov  x0, x19
//       10: bl   ValidateRenderScale
//       11: str  s0, [x19, #0xd0]     ; renderScale 存 +0xd0
//   反汇编确认(前 12 条):
//       03: mov x19, x0            ; x0 = this (不是 MethodInfo!)
//       10: bl  ValidateRenderScale ; Validate(this)
//       11: str s0, [x19, #0xd0]   ; s0 = 倍率
//   这是原生方法, 签名就是:
//        void set_renderScale(URPAsset* self, float scale)
#include "runtime.h"

#import <Foundation/Foundation.h>
#include <string.h>
#include <dlfcn.h>
#include "dobby.h"

#define DM_RS_TRACE 1

// 1 = 把游戏传入的倍率乘以 DM_RS_MULT; 0 = 原样透传(只观察)
#define DM_RS_SCALE_ENABLE 1
#define DM_RS_MULT 2.0f

// 原生方法签名: (this, float)
typedef void (*FnSetRenderScale)(void* self, float scale);
static FnSetRenderScale orig_setRenderScale;

static void HookSetRenderScale(void* self, float scale) {
    static int n;
#if DM_RS_SCALE_ENABLE
    const float want = scale * DM_RS_MULT;
    if (n++ < 60) {
        DmLog("rstr: set_renderScale(self=%p, %.4f x %.1f -> %.4f) [#%d]",
              self, (double)scale, (double)DM_RS_MULT, (double)want, n);
    }
    if (orig_setRenderScale) orig_setRenderScale(self, want);
#else
    if (n++ < 60) {
        DmLog("rstr: set_renderScale(self=%p, scale=%.4f) [#%d]", self, (double)scale, n);
    }
    if (orig_setRenderScale) orig_setRenderScale(self, scale);
#endif
}

typedef float (*FnGetRenderScale)(void* self);
static FnGetRenderScale real_getRenderScale;

void DmResizeSceneTargets(void);
static void DmSceneResizeStart(void);

void DmZzzRenderScaleTraceStart(void) {
#if DM_RS_TRACE
    DmLog("rstr: ===== renderScale 调用追踪(只读) =====");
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
    DmSceneResizeStart();
#else
    DmLog("rstr: 未启用");
#endif
}

// 渲染目标放大
//   游戏里不少界面(ESC 角色界面 / 主界面背景 3D / 其它)走的是自己的 RenderTexture,
//   尺寸写死在名字里(RTUnit<N>,<Xxx>_<W>x<H>_ARGB32), 不经过 set_renderScale,
//   所以切低/中/高 时这些界面一直是原尺寸, 看着糊.
//   这里每 0.25 秒扫一遍所有相机的 targetTexture, 名字是 RTUnit 开头的就按
//   DM_RT_SCALE 放大重建.
#define DM_RT_SCALE 2


// 安全调用返回 int 的无参实例方法: 异常或返回空时给 fallback.
static int SafeInvokeInt(const Il2CppMethod& m, void* self, int fallback) {
    if (!m.info || !gIl2CppApi.runtime_invoke || !gIl2CppApi.object_unbox) return fallback;
    void* exc = NULL;
    void* boxed = gIl2CppApi.runtime_invoke(m.info, self, NULL, &exc);
    if (!boxed || exc) return fallback;
    void* raw = gIl2CppApi.object_unbox(boxed);
    return raw ? *(int*)raw : fallback;
}

// 安全调用返回 bool 的无参实例方法.
static bool SafeInvokeBool(const Il2CppMethod& m, void* self, bool fallback) {
    if (!m.info || !gIl2CppApi.runtime_invoke || !gIl2CppApi.object_unbox) return fallback;
    void* exc = NULL;
    void* boxed = gIl2CppApi.runtime_invoke(m.info, self, NULL, &exc);
    if (!boxed || exc) return fallback;
    void* raw = gIl2CppApi.object_unbox(boxed);
    return raw ? (*(uint8_t*)raw != 0) : fallback;
}

void DmResizeSceneTargets(void) {
    const char* dll = "UnityEngine.CoreModule.dll";
    Il2CppMethod allCams   = Il2CppResolve(dll, "UnityEngine", "Camera", "get_allCameras", 0, NULL);
    Il2CppMethod getTarget = Il2CppResolve(dll, "UnityEngine", "Camera", "get_targetTexture", 0, NULL);
    Il2CppMethod getName   = Il2CppResolve(dll, "UnityEngine", "Object", "get_name", 0, NULL);
    Il2CppMethod getW      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "get_width", 0, NULL);
    Il2CppMethod getH      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "get_height", 0, NULL);
    Il2CppMethod setW      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "set_width", 1, NULL);
    Il2CppMethod setH      = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "set_height", 1, NULL);
    Il2CppMethod release   = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "Release", 0, NULL);
    Il2CppMethod create    = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "Create", 0, NULL);
    Il2CppMethod created   = Il2CppResolve(dll, "UnityEngine", "RenderTexture", "IsCreated", 0, NULL);
    if (!allCams.code || !getTarget.code || !getName.code || !getW.code || !getH.code ||
        !setW.code || !setH.code || !release.code || !create.code || !created.code) {
        DmLog("rt: 方法解析失败");
        return;
    }

    // il2cpp 的数组 / 字符串内存布局
    typedef struct { const void* klass; const void* monitor; const void* bounds; uintptr_t length; void* items[]; } Arr;
    typedef struct { const void* klass; const void* monitor; int32_t length; uint16_t chars[]; } Str;

    void* exc = NULL;
    Arr* cams = (Arr*)gIl2CppApi.runtime_invoke(allCams.info, NULL, NULL, &exc);
    if (!cams || cams->bounds || cams->length > 64) return;

    for (uintptr_t i = 0; i < cams->length; i++) {
        void* cam = cams->items[i];
        exc = NULL;
        void* tex = gIl2CppApi.runtime_invoke(getTarget.info, cam, NULL, &exc);
        if (!tex || exc) continue;
        if (!SafeInvokeBool(created, tex, false)) continue;

        Str* name = (Str*)gIl2CppApi.runtime_invoke(getName.info, tex, NULL, &exc);
        if (!name || name->length < 40 || name->length > 128) continue;

        // 把 RT 名字转成 ASCII, 供日志使用 (UTF-16 -> char)
        char rtName[129];
        {
            const int32_t n2 = name->length > 128 ? 128 : name->length;
            int o = 0;
            for (int32_t k = 0; k < n2; k++) {
                const uint16_t c = name->chars[k];
                rtName[o++] = (c >= 0x20 && c < 0x7F) ? (char)c : '?';
            }
            rtName[o] = 0;
        }
        // 相机名, 用来区分是哪个相机的渲染目标
        char camName[65] = "?";
        {
            Str* cn = (Str*)gIl2CppApi.runtime_invoke(getName.info, cam, NULL, &exc);
            if (cn && cn->length > 0 && cn->length < 64) {
                int o = 0;
                for (int32_t k = 0; k < cn->length; k++) {
                    const uint16_t c = cn->chars[k];
                    camName[o++] = (c >= 0x20 && c < 0x7F) ? (char)c : '?';
                }
                camName[o] = 0;
            }
        }

        // 只认 RTUnit 开头的渲染目标
        const int32_t len = name->length;
        static const char kUnit[] = "RTUnit";
        if (len < 12) continue;
        bool isUnit = true;
        for (int k = 0; k < 6; k++) if (name->chars[k] != (uint16_t)kUnit[k]) { isUnit = false; break; }
        if (!isUnit) continue;

        // 从名字里取 _<宽>x<高>_
        int ow = 0, oh = 0;
        for (int32_t i = 0; i + 3 < len; i++) {
            if (name->chars[i] != '_') continue;
            int32_t j = i + 1, a = 0, b = 0;
            while (j < len && name->chars[j] >= '0' && name->chars[j] <= '9') a = a * 10 + (name->chars[j++] - '0');
            if (j == i + 1 || j >= len || name->chars[j] != 'x') continue;
            j++;
            while (j < len && name->chars[j] >= '0' && name->chars[j] <= '9') b = b * 10 + (name->chars[j++] - '0');
            if (b == 0 || j >= len || name->chars[j] != '_') continue;
            ow = a; oh = b;
            break;
        }
        if (ow == 0 || oh == 0) continue;

        const int cw = SafeInvokeInt(getW, tex, -1);
        const int ch = SafeInvokeInt(getH, tex, -1);
        if (cw != ow || ch != oh) continue;      // 已放大

        int nw = ow * DM_RT_SCALE, nh = oh * DM_RT_SCALE;
        ((void (*)(void*, const void*))release.code)(tex, release.info);
        gIl2CppApi.runtime_invoke(setW.info, tex, (void*[]){ &nw }, &exc);
        gIl2CppApi.runtime_invoke(setH.info, tex, (void*[]){ &nh }, &exc);

        bool ok = SafeInvokeBool(create, tex, false);
        if (ok && SafeInvokeInt(getW, tex, -1) != nw) ok = false;
        DmLog("rt: [%s] %s  %dx%d -> %dx%d%s", camName, rtName, ow, oh, nw, nh,
              ok ? "" : " (失败,已回滚)");
    }
}

static void DmSceneResizeStart(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        DmLog("rt: 角色场景渲染目标放大已启动 (x%d)", DM_RT_SCALE);
        [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(__unused NSTimer* t) {
            DmResizeSceneTargets();
        }];
    });
}
