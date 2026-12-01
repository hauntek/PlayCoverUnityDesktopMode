// 原神 PC UI + 按键提示: 平台 getter 直接返回 WindowsPlayer(2)
// 依据:
//   - MoleMole.Miscs.GetApplicationPlatform (Assembly-CSharp.dll)
//   - UnityEngine.Application.get_platform (UnityEngine.CoreModule.dll)
// 把这两个 getter 的方法入口改成 mov w0,#2; ret, 平台判定得到
// RuntimePlatform.WindowsPlayer, UI 走 PC 布局, 控制设备/按键提示也按 PC 走.
//
// 不写死Image偏移: 两个方法按名字解析(程序集已确认), 不依赖 BOMCNPDGJOP/
// MHCNPJOGAGH 这类混淆类名.
#include "runtime.h"
#include <dispatch/dispatch.h>
#import <Foundation/Foundation.h>

#define GC_PLATFORM_VALUE 2          // 2 = RuntimePlatform.WindowsPlayer

static Il2CppImage gGcMain;
static int gGcReady;
static int gGcGamePatched;           // Miscs.GetApplicationPlatform 已改写
static int gGcEnginePatched;         // Application.get_platform 已改写

static bool DmGcInit(void) {
    if (gGcReady) return true;
    if (!Il2CppFindMainImage(&gGcMain) || !gGcMain.textLo) {
        DmLog("gc: Image/__TEXT 不可用");
        return false;
    }
    gGcReady = 1;
    DmLog("gc: Image __TEXT %p..%p", (void *)gGcMain.textLo, (void *)gGcMain.textHi);
    return true;
}

// 方法入口改 mov w0,#GC_PLATFORM_VALUE; ret. 入口可能是跳转桩/icall 桩, 覆盖前两条指令即可.
static int GcPatchReturnPlatform(const char *tag, Il2CppMethod m) {
    if (!m.info || !m.code) return 0;
    const uintptr_t body = (uintptr_t)m.code;
    if (!Il2CppInText(&gGcMain, body, 8)) {
        DmLog("gc: %s 方法体不在 __TEXT (%p)", tag, m.code);
        return 0;
    }
    const uint32_t w0 = Il2CppInstr(body), w1 = Il2CppInstr(body + 4);
    const uint32_t movW0 = 0x52800000u | ((uint32_t)GC_PLATFORM_VALUE << 5);
    if (w0 == movW0 && w1 == 0xD65F03C0u) {                // 已打过
        DmLog("gc: %s=%p 已是 mov w0,#%d; ret", tag, m.code, GC_PLATFORM_VALUE);
        return 1;
    }
    const uint32_t patch[2] = { movW0, 0xD65F03C0u };      // mov w0,#N ; ret
    if (!Il2CppPagePatch((void *)body, patch, 2)) {
        DmLog("gc: %s=%p 写入失败", tag, m.code);
        return 0;
    }
    DmLog("gc: %s=%p orig=%08x %08x -> mov w0,#%d; ret", tag, m.code, w0, w1, GC_PLATFORM_VALUE);
    return 1;
}

static Il2CppMethod GcResolveGamePlatform(void) {
    Il2CppMethod m = Il2CppResolve("Assembly-CSharp.dll", "MoleMole", "Miscs", "GetApplicationPlatform", 0, NULL);
    if (m.info) DmLog("gc: Miscs.GetApplicationPlatform -> Assembly-CSharp.dll");
    return m;
}

static Il2CppMethod GcResolveEnginePlatform(void) {
    Il2CppMethod m = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Application", "get_platform", 0, NULL);
    if (m.info) DmLog("gc: Application.get_platform -> UnityEngine.CoreModule.dll");
    return m;
}

static int DmGcApplyDesktopLayout(void) {
    if (!DmGcInit()) return 0;
    Il2CppMethod game = GcResolveGamePlatform();
    Il2CppMethod engine = GcResolveEnginePlatform();
    if (!game.info) DmLog("gc: 未解析到 Miscs.GetApplicationPlatform");
    if (!engine.info) DmLog("gc: 未解析到 Application.get_platform");
    if (game.info)   gGcGamePatched   |= GcPatchReturnPlatform("Miscs.GetApplicationPlatform", game);
    if (engine.info) gGcEnginePatched |= GcPatchReturnPlatform("Application.get_platform", engine);
    DmLog("gc: 平台 getter 改写 game=%d engine=%d", gGcGamePatched, gGcEnginePatched);
    return (gGcGamePatched && gGcEnginePatched) ? 1 : 0;
}

static void DmGcRetry(int attempt) {
    if (DmGcApplyDesktopLayout()) return;
    if (attempt >= 30) { DmLog("gc: 补丁重试 %d 次后放弃", attempt); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        DmGcRetry(attempt + 1);
    });
}

// ===== PC UI 入口 =====
void DmGcUiStart(void) {
    DmLog("gc: PC UI 初始化");
    DmGcRetry(0);
}
