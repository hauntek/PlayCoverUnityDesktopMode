// ZZZ PC UI: 布局开关(IsShowOnUIInner) + 键盘按键绑定补丁
#include "runtime.h"
#include <dispatch/dispatch.h>
#import <mach-o/dyld.h>
#include <string.h>
#include <limits.h>
#include <stdio.h>

// ===================== 布局 / 键盘按键绑定补丁 =====================
static void *gLayoutCtx = NULL;
static Il2CppMethod gIsShowOnUI = { NULL, NULL };

// 解析 LayoutPlatformSettingContext.IsShowOnUIInner (il2cpp, 免更新锚点)
static bool DmZzzInit(void) {
    if (gIsShowOnUI.info) return true;
    gLayoutCtx = Il2CppClass("Logic.dll", "MoleMole", "LayoutPlatformSettingContext");
    if (!gLayoutCtx) return false;
    const char *none[1] = { NULL };
    if (!Il2CppFindMethod(gLayoutCtx, "IsShowOnUIInner", 0, none, &gIsShowOnUI) || !gIsShowOnUI.info) {
        gIsShowOnUI.info = NULL;
        return false;
    }
    DmLog("zzzui: LayoutPlatformSettingContext=%p IsShowOnUIInner=%p code=%p",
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

// 方法体内第 n 条 "tbnz w0,#0"(按出现顺序, n 从 1 起). 返回地址, *outWord 带回指令字.
// 只在方法体里扫, 不用管全局同形指令.
static uintptr_t DmNthTbnzW0(uintptr_t body, size_t span, int nth, uint32_t* outWord) {
    if (outWord) *outWord = 0;
    int n = 0;
    for (uintptr_t p = body; p + 4 <= body + span; p += 4) {
        const uint32_t w = Il2CppInstr(p);
        if ((w & 0x7F000000u) != 0x37000000u) continue;   // TBNZ(bit31/b40/imm14 任意)
        if ((w & 31u) != 0) continue;                      // Rt 必须是 w0
        if (++n == nth) { if (outWord) *outWord = w; return p; }
    }
    return 0;
}

static int PatchIsShowOnUIInner(void) {
    static bool patched = false;
    if (patched) return 1;
    if (!gIsShowOnUI.code) return 0;
    uintptr_t body = Il2CppFollowBranches((uintptr_t)gIsShowOnUI.code);
    Il2CppImage fw;
    if (!body || !Il2CppFindUnityFramework(&fw) || !Il2CppInText(&fw, body, 0x400)) {
        DmLog("zzzui: IsShowOnUIInner 方法体地址异常 %p", (void*)body); return 0;
    }
    // 布局选择器的两条分支在体内 tbnz 序列里位置固定: 第 4 条(PC) 与 第 6 条(iOS),
    // 且第 3 条与第 6 条同目标(同属 iOS 组). 偏移每版都在变(2.8~3.2 是 +0x194/+0x1e0,
    // 3.3~3.4 是 +0x168/+0x1ac), 但"序号 + 目标关系"从 2.8.0 到 3.4.0 没变过.
    uint32_t wA = 0, wB = 0, w3 = 0;
    uintptr_t a  = DmNthTbnzW0(body, 0x400, 4, &wA);
    uintptr_t b  = DmNthTbnzW0(body, 0x400, 6, &wB);
    uintptr_t b3 = DmNthTbnzW0(body, 0x400, 3, &w3);
    if (!a || !b) {
        DmLog("zzzui: IsShowOnUIInner 体内 tbnz 不足 6 条 a=%p b=%p", (void*)a, (void*)b); return 0;
    }
    int64_t tA = DmBranchTarget(a, wA), tB = DmBranchTarget(b, wB);
    int64_t t3 = b3 ? DmBranchTarget(b3, w3) : -1;
    if (tA < 0 || tB < 0 || tA == tB || (t3 >= 0 && t3 != tB)) {
        DmLog("zzzui: 分支结构不符 tA=%lld tB=%lld t3=%lld", (long long)tA, (long long)tB, (long long)t3);
        return 0;
    }
    int64_t dA = (tB - (int64_t)a) >> 2, dB = (tA - (int64_t)b) >> 2;
    uint32_t aNew = 0x35000000u | (((uint32_t)dA & 0x7FFFF) << 5);   // cbnz w0, tB
    uint32_t bNew = 0x37000000u | (((uint32_t)dB & 0x3FFF) << 5);    // tbnz w0,#0, tA
    if (!Il2CppWriteInstr((void*)a, aNew) || !Il2CppWriteInstr((void*)b, bNew)) {
        DmError("zzzui: IsShowOnUIInner 写入失败"); return 0;
    }
    patched = true;
    DmLog("zzzui: IsShowOnUIInner 补丁(体内+%#lx/%#lx) -> %08x, %08x",
          (unsigned long)(a - body), (unsigned long)(b - body), aNew, bNew);
    return 1;
}

// 2) 键盘按键绑定设置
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
    if (!path[0]) { DmLog("zzzui: 找不到 UnityFramework 路径"); return 0; }
    int64_t off = Il2CppSearchBytesInFile(path, kKbSig, sizeof kKbSig);
    if (off < 0) { DmLog("zzzui: 键盘按键绑定特征码未命中"); return 0; }
    Il2CppImage fw;
    if (!Il2CppFindUnityFramework(&fw)) return 0;
    // 改 +0x18 的 b.ne -> 无条件 b (0xcbf74c8)
    uintptr_t at = fw.textLo + (uintptr_t)off + 0x18;
    if (!Il2CppInText(&fw, at, 4)) { DmLog("zzzui: 特征码偏移超出 __TEXT"); return 0; }
    uint32_t orig = Il2CppInstr(at);
    if (orig == 0x1400000Cu) return 1;                      // 已打过
    if (orig != 0x54000181u) { DmLog("zzzui: 键盘按键绑定指令不匹配 %08x", orig); return 0; }
    if (!Il2CppWriteInstr((void*)at, 0x1400000Cu)) { DmError("zzzui: 写 %p 失败", (void*)at); return 0; }
    DmLog("zzzui: 键盘按键绑定 %p: %08x -> 1400000c (b.ne -> b)", (void*)at, orig);
    return 1;
}

static int DmZzzApplyDesktopLayout(void) {
    if (!DmZzzInit()) return 0;
    int a = PatchIsShowOnUIInner();
    int b = PatchKeyboardBinding();
    DmLog("zzzui: 结果 IsShowOnUIInner=%d KeyboardBinding=%d", a, b);
    return (a && b) ? 1 : 0;
}

static void DmZzzRetry(int attempt) {
    if (DmZzzApplyDesktopLayout()) {
        DmZzzInputStart();
        return;
    }
    if (attempt >= 30) { DmError("zzzui: 补丁重试 %d 次后放弃", attempt);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        DmZzzRetry(attempt + 1);
    });
}

// ===== PC UI 入口 =====
void DmZzzUiStart(void) {
    DmLog("zzzui: PC UI 初始化");
    DmZzzRetry(0);
}
