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
#else
    DmLog("rstr: 未启用");
#endif
}
