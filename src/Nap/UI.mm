// ZZZ PC UI: 布局开关(IsShowOnUIInner) + 键盘绑定补丁 + MouseInputEnhancement 替身后端
// 参考 ZZZDesktopMode 的 PC UI 实现，全部基于 il2cpp_Core
#include "runtime.h"
#include <dispatch/dispatch.h>
#import <mach-o/dyld.h>
#include <string.h>
#include <limits.h>
#include <stdio.h>

typedef struct { float x, y; } DmV2;
static DmV2 gPos, gLast;

extern "C" void DmShimSetPos(float x, float y) { gPos.x = x; gPos.y = y; }
extern "C" DmV2 DmShimCurPos(void) { return gPos; }
extern "C" DmV2 DmShimLastPos(void) { return gLast; }
extern "C" void DmShimSetLast(DmV2 v) { gLast = v; }
extern "C" DmV2 DmShimScroll(void) { DmV2 z = {0,0}; return z; }
extern "C" bool DmShimFalse(void) { return false; }
extern "C" bool DmShimTrue(void) { return true; }
extern "C" int32_t DmShimZero(void) { return 0; }
extern "C" void DmShimNop(void) { }

// adrp x16 / add x16 / br x16：12 字节跳板，不破坏入参寄存器
static int JumpPatch(void *target, void *fn) {
    if (!target || !fn) return 0;
    uintptr_t dst = (uintptr_t)fn, pc = (uintptr_t)target;
    int64_t delta = (int64_t)(dst & ~(uintptr_t)0xFFF) - (int64_t)(pc & ~(uintptr_t)0xFFF);
    int64_t imm21 = delta >> 12;
    if (imm21 < -(1 << 20) || imm21 >= (1 << 20)) return 0;
    uint32_t w[3];
    w[0] = 0x90000010u | ((uint32_t)(imm21 & 3) << 29) | ((uint32_t)((imm21 >> 2) & 0x7FFFF) << 5);
    w[1] = 0x91000210u | ((uint32_t)(dst & 0xFFF) << 10);
    w[2] = 0xD61F0200u;
    return Il2CppPagePatch(target, w, 3);
}

static void ShimMethod(void *klass, const char *name, int argc, void *fn) {
    const char *none[3] = { NULL, NULL, NULL };
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, name, argc, none, &m) || !m.info) { DmLog("shim: %s 未找到", name); return; }
    uintptr_t body = Il2CppFollowBranches((uintptr_t)m.code);
    Il2CppImage fw;
    if (!body || !Il2CppFindUnityFramework(&fw) || !Il2CppInText(&fw, body, 12)) { DmLog("shim: %s 地址异常", name); return; }
    if (JumpPatch((void*)body, fn)) DmLog("shim: %s(%p) -> %p", name, (void*)body, fn);
    else DmLog("shim: %s 跳板越界", name);
}

void DmShimMouseEnhancement(void) {
    void *klass = Il2CppClass("Logic.dll", "Foundation", "MouseInputEnhancement");
    if (!klass) { DmLog("shim: 找不到 MouseInputEnhancement"); return; }
    const char *nops[] = { "InitAllState", "BeforeProcess", "Advance", "TryAddMouseMovementSample",
                           "HandlePointerTeleport", "ClearFrameState", "Clear", "SyncAllLastPositionToCurrent" };
    for (int i = 0; i < 8; i++) ShimMethod(klass, nops[i], 0, (void*)DmShimNop);
    ShimMethod(klass, "SetEnabledInner", 1, (void*)DmShimNop);
    ShimMethod(klass, "OnApplicationFocusChanged", 1, (void*)DmShimNop);
    ShimMethod(klass, "get_CurrentPosition", 0, (void*)DmShimCurPos);
    ShimMethod(klass, "GetLastPosition", 1, (void*)DmShimLastPos);
    ShimMethod(klass, "SetLastPosition", 2, (void*)DmShimSetLast);
    ShimMethod(klass, "get_CurrentScrollDelta", 0, (void*)DmShimScroll);
    ShimMethod(klass, "GetButtonEventCountCurUpdate", 1, (void*)DmShimZero);
    ShimMethod(klass, "IncreaseButtonEventCountCurUpdate", 1, (void*)DmShimNop);
    ShimMethod(klass, "IsButtonEventCountCurUpdateReachMax", 1, (void*)DmShimFalse);
    ShimMethod(klass, "GetTrackedPointerPressingState", 1, (void*)DmShimFalse);
    ShimMethod(klass, "SetTrackedPointerPressingState", 2, (void*)DmShimNop);
    ShimMethod(klass, "GetLastSentPointerPressingState", 1, (void*)DmShimFalse);
    ShimMethod(klass, "SetLastSendPointerPressingState", 2, (void*)DmShimNop);
    ShimMethod(klass, "get_EnabledOnPlatform", 0, (void*)DmShimTrue);
    ShimMethod(klass, "get_Enabled", 0, (void*)DmShimTrue);
    ShimMethod(klass, "get_SelfEnabled", 0, (void*)DmShimTrue);
    DmLog("shim: PC 鼠标模块替身已安装");
}

// ===================== 布局 / 键盘绑定补丁 =====================
static void *gLayoutCtx = NULL;
static Il2CppMethod gIsShowOnUI = { NULL, NULL };

// 解析 LayoutPlatformSettingContext.IsShowOnUIInner (il2cpp, 免更新锚点)
static bool DmZzzInit(void) {
    gLayoutCtx = Il2CppClass("Logic.dll", "MoleMole", "LayoutPlatformSettingContext");
    if (!gLayoutCtx) return false;
    const char *none[1] = { NULL };
    if (!Il2CppFindMethod(gLayoutCtx, "IsShowOnUIInner", 0, none, &gIsShowOnUI) || !gIsShowOnUI.info) {
        gIsShowOnUI.info = NULL;
        return false;
    }
    DmLog("zzz: LayoutPlatformSettingContext=%p IsShowOnUIInner=%p code=%p",
          gLayoutCtx, gIsShowOnUI.info, gIsShowOnUI.code);
    return true;
}

// 1) IsShowOnUIInner: 全局特征定位 + 运行时计算目标, 完全无偏移
//    A: bl + tbnz(w0) + ldr w0,[x19,#0x24]   -> 改成 cbnz, 目标取 B 原目标
//    B: bl + tbnz(w0) + add x8,x21,#0x38     -> 改成 tbnz, 目标取 A 原目标
static int64_t DmBranchTarget(uintptr_t at, uint32_t w) {
    int32_t imm;
    if ((w & 0x7C000000u) == 0x34000000u) {            // cbz/cbnz: imm19
        imm = (int32_t)((w >> 5) & 0x7FFFF);
        if (imm & 0x40000) imm |= (int32_t)0xFFF80000;
    } else if ((w & 0x7E000000u) == 0x36000000u) {     // tbz/tbnz: imm14
        imm = (int32_t)((w >> 5) & 0x3FFF);
        if (imm & 0x2000) imm |= (int32_t)0xFFFFC000;
    } else return -1;
    return (int64_t)at + ((int64_t)imm << 2);
}

static uintptr_t DmFindInstr(uintptr_t from, size_t span, uint32_t w0, uint32_t w1) {
    for (uintptr_t p = from; p + 8 <= from + span; p += 4)
        if (Il2CppInstr(p) == w0 && Il2CppInstr(p + 4) == w1) return p;
    return 0;
}

static int PatchIsShowOnUIInner(void) {
    if (!gIsShowOnUI.code) return 0;
    uintptr_t body = Il2CppFollowBranches((uintptr_t)gIsShowOnUI.code);
    Il2CppImage fw;
    if (!body || !Il2CppFindUnityFramework(&fw) || !Il2CppInText(&fw, body, 0x400)) {
        DmLog("ui: IsShowOnUIInner 方法体地址异常 %p", (void*)body); return 0;
    }
    // 方法体内特征(不依赖偏移):
    //   A: tbnz w0,#0 ; ldr w0,[x19,#0x24]
    //   B: tbnz w0,#0 ; add x8,x21,#0x38,lsl#12
    uintptr_t a = DmFindInstr(body, 0x400, 0x37000d20u, 0xb9402660u);
    uintptr_t b = DmFindInstr(body, 0x400, 0x37000c80u, 0x9140e2a8u);
    if (!a || !b) {
        DmLog("ui: IsShowOnUIInner 体内特征未命中 A=%p B=%p", (void*)a, (void*)b); return 0;
    }
    uint32_t aOld = Il2CppInstr(a), bOld = Il2CppInstr(b);
    int64_t tA = DmBranchTarget(a, aOld), tB = DmBranchTarget(b, bOld);
    if (tA < 0 || tB < 0) { DmLog("ui: 分支目标解析失败"); return 0; }
    int64_t dA = (tB - (int64_t)a) >> 2, dB = (tA - (int64_t)b) >> 2;
    uint32_t aNew = 0x35000000u | (((uint32_t)dA & 0x7FFFF) << 5);   // cbnz w0, tB
    uint32_t bNew = 0x37000000u | (((uint32_t)dB & 0x3FFF) << 5);    // tbnz w0,#0, tA
    if (!Il2CppWriteInstr((void*)a, aNew) || !Il2CppWriteInstr((void*)b, bNew)) {
        DmLog("ui: IsShowOnUIInner 写入失败"); return 0;
    }
    DmLog("ui: IsShowOnUIInner 补丁(体内+%#lx/%#lx) %08x->%08x, %08x->%08x",
          (unsigned long)(a - body), (unsigned long)(b - body), aOld, aNew, bOld, bNew);
    return 1;
}

// 2) 键盘绑定设置
static const uint32_t kKbSig[8] = {
    0x71000e9f, 0x540000ec, 0x51000a88, 0x7100091f,
    0x54000182, 0x7100227f, 0x54000181, 0x14000018,
};
static int PatchKeyboardBinding(void) {
    char path[PATH_MAX] = "";
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i);
        if (n && strstr(n, "/UnityFramework.framework/UnityFramework")) { snprintf(path, sizeof path, "%s", n); break; }
    }
    if (!path[0]) { DmLog("ui: 找不到 UnityFramework 路径"); return 0; }
    int64_t off = Il2CppSearchBytesInFile(path, kKbSig, sizeof kKbSig);
    if (off < 0) { DmLog("ui: 键盘绑定特征码未命中"); return 0; }
    Il2CppImage fw;
    if (!Il2CppFindUnityFramework(&fw)) return 0;
    // 与 ZenlessDesktopMode 一致: 改 +0x18 的 b.ne -> 无条件 b (0xcbf74c8)
    uintptr_t at = fw.textLo + (uintptr_t)off + 0x18;
    if (!Il2CppInText(&fw, at, 4)) { DmLog("ui: 特征码偏移超出 __TEXT"); return 0; }
    uint32_t orig = Il2CppInstr(at);
    if (orig == 0x1400000Cu) return 1;                      // 已打过
    if (orig != 0x54000181u) { DmLog("ui: 键盘绑定指令不匹配 %08x", orig); return 0; }
    if (!Il2CppWriteInstr((void*)at, 0x1400000Cu)) { DmLog("ui: 写 %p 失败", (void*)at); return 0; }
    DmLog("ui: 键盘绑定 %p: %08x -> 1400000c (b.ne -> b)", (void*)at, orig);
    return 1;
}

static int DmZzzApplyDesktopLayout(void) {
    // shim 保留(否则 PC 布局路径 NRE, 游戏 20 秒内退出)
    DmShimMouseEnhancement();
    if (!gIsShowOnUI.info) DmZzzInit();
    int a = gIsShowOnUI.info ? PatchIsShowOnUIInner() : 0;
    int b = PatchKeyboardBinding();
    DmLog("ui: 结果 IsShowOnUIInner=%d KeyboardBinding=%d shim=1", a, b);
    return (a && b) ? 1 : 0;
}

// ===== PC UI 入口 =====
static void DmZzzRetry(int attempt) {
    if (DmZzzApplyDesktopLayout()) return;
    if (attempt >= 30) { DmLog("ui: 补丁重试 %d 次后放弃", attempt); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        DmZzzRetry(attempt + 1);
    });
}

void DmZzzUiStart(void) {
    DmLog("zzz: PC UI 初始化");
    DmZzzRetry(0);
}
