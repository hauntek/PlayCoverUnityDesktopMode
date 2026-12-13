// 原神 PC UI：与 UnideskInput 的 src/games/genshin/genshin_game.cpp 同法。
//
// UnideskInput 的做法（不是改函数体，是改调用点）：
//   1. 在 Unity 二进制里搜字节序列，定位 InitLayoutVersion / InitInputDeviceType
//   2. 由命中偏移回退 4 字节得到那条 bl 指令
//   3. 用目标方法的真实地址校验 bl 确实指向 Miscs.GetApplicationPlatform /
//      Application.get_platform，确认后再把 bl 改成 MOV X0, #2
//
// 这样只改一处调用，不影响这两个 getter 的其它调用者；函数体本身不动。
//
// 原神与绝区零不同：il2cpp 静态链在主程序里，没有 UnityFramework，
// 因此字节序列要在 com.miHoYo.Yuanshen 自己的可执行文件里搜。
#include "runtime.h"
#include <dispatch/dispatch.h>
#import <Foundation/Foundation.h>
#include <cstring>
#include <mach-o/dyld.h>

// UnideskInput genshin_game.cpp 里使用的两条特征串（原样照抄）。
// 第 0 条命中 InitLayoutVersion() 里调用 Miscs.GetApplicationPlatform 的位置，
// 第 1 条命中 InitInputDeviceType() 里调用 Application.get_platform 的位置。
static const uint8_t kSeqLayoutVersion[] = {
    0xE8, 0x03, 0x00, 0xAA, 0x1F, 0x2C, 0x00, 0x71,
    0x6D, 0x01, 0x00, 0x54, 0x1F, 0x65, 0x00, 0x71,
    0xA0, 0x00, 0x00, 0x54, 0x1F, 0x8D, 0x00, 0x71};
static const uint8_t kSeqInputDeviceType[] = {
    0x1F, 0x2C, 0x00, 0x71, 0xAD, 0x02, 0x00, 0x54,
    0x1F, 0x88, 0x00, 0x71, 0x48, 0x04, 0x00, 0x54,
    0xE8, 0x03, 0x00, 0x2A, 0x29, 0x00, 0x80, 0x52,
    0x28, 0x21, 0xC8, 0x9A, 0x09, 0x40, 0xA0, 0xD2,
    0xC9, 0x00, 0xC0, 0xF2, 0x1F, 0x01, 0x09, 0xEA};

static Il2CppImage gGcMain;
static int gGcReady;
static int gGcLayoutPatched;
static int gGcEnginePatched;

// ---- 主程序可执行文件路径 + __TEXT 文件偏移 ----
// 原神的 il2cpp 静态链在主程序，Image 用 Il2CppFindMainImage。
static bool DmGcInit(void) {
    if (gGcReady) return true;
    if (!Il2CppFindMainImage(&gGcMain) || !gGcMain.textLo) {
        DmError("gc: Image/__TEXT 不可用");
        return false;
    }
    gGcReady = 1;
    DmLog("gc: Image __TEXT %p..%p fileOff=%#llx", (void *)gGcMain.textLo,
          (void *)gGcMain.textHi, (unsigned long long)gGcMain.textFileOff);
    return true;
}

static const char *DmGcMainExecutablePath(void) {
    static char path[4096];
    static int ready;
    if (ready) return path[0] ? path : NULL;
    ready = 1;
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) != 0) {
        // 缓冲不足时 _NSGetExecutablePath 会写回所需大小
        if (size == 0 || size > sizeof path) { path[0] = 0; return NULL; }
        uint32_t size2 = sizeof path;
        if (_NSGetExecutablePath(path, &size2) != 0) { path[0] = 0; return NULL; }
    }
    return path;
}

// bl 指令的 26 位相对偏移解码（UnideskInput 用 AssembleUtils::IsBL 做同样的事）
static int64_t DmGcDecodeBL(uint32_t w) {
    if ((w & 0xFC000000u) != 0x94000000u) return 0;
    int64_t imm = (int64_t)(w & 0x03FFFFFFu);
    if (imm & 0x02000000LL) imm -= 0x04000000LL;
    return imm * 4;
}

// b / bl 的通用解码（GetBranchTarget 等价）
static int64_t DmGcDecodeBranch(uint32_t w) {
    const uint32_t op = w & 0xFC000000u;
    if (op != 0x94000000u && op != 0x14000000u) return 0;   // bl / b
    int64_t imm = (int64_t)(w & 0x03FFFFFFu);
    if (imm & 0x02000000LL) imm -= 0x04000000LL;
    return imm * 4;
}

// 判定 at 处的 bl 是否跳向 target（运行期地址）
// 与 AssembleUtils::IsBL 一致：bl 的目标若是 b 指令(thunk/跳板)，继续跟到最终目标。
static int DmGcIsBL(uintptr_t at, void *target) {
    if (!target || !Il2CppInText(&gGcMain, at, 4)) return 0;
    const uint32_t w = Il2CppInstr(at);
    const int64_t off = DmGcDecodeBL(w);
    if (!off) return 0;
    uintptr_t p2 = (uintptr_t)((intptr_t)at + off);
    const uintptr_t want = (uintptr_t)target;
    for (int i = 0; i < 16 && p2 != want; i++) {
        if (!Il2CppInText(&gGcMain, p2, 4)) break;
        const uint32_t w2 = Il2CppInstr(p2);
        if ((w2 & 0xFC000000u) != 0x14000000u) break;       // 不是 b 就停
        p2 = (uintptr_t)((intptr_t)p2 + DmGcDecodeBranch(w2));
    }
    return p2 == want;
}


// 把 at 处的 bl 换成 MOV X0, #2（与 UnideskInput 相同的补丁字节）
static int DmGcPatchCallToWindowsPlayer(const char *tag, uintptr_t at, void *target) {
    // 已经打过补丁(重试时读到自己的写入): 直接算成功
    if (Il2CppInstr(at) == 0xD2800040u) {
        DmLog("gc: %s @%p 已是 MOV X0,#2", tag, (void *)at);
        return 1;
    }
    if (!DmGcIsBL(at, target)) {
        DmError("gc: %s bl 校验失败 @%p -> %p (w=%08x)", tag, (void *)at, target,
                Il2CppInstr(at));
        return 0;
    }
    const uint32_t movX0_2 = 0xD2800040u;   // MOV X0, #2
    if (!Il2CppPagePatch((void *)at, &movX0_2, 1)) {
        DmError("gc: %s 写入失败 @%p", tag, (void *)at);
        return 0;
    }
    DmLog("gc: %s @%p bl->MOV X0,#2", tag, (void *)at);
    return 1;
}

// 目标方法地址：按名字解析（UnideskInput 用 GetMethodPointer_*，两者等价）
static void *DmGcMethodCode(const char *dll, const char *ns, const char *cls,
                            const char *name) {
    // UnideskInput 的 GetMethodPointer_* 全部走 ResolveMethod(..., -1)：
    // 参数个数 -1 表示不检查个数。这里必须一致，否则带参方法解析不到。
    Il2CppMethod m = Il2CppResolve(dll, ns, cls, name, -1);
    if (!m.info || !m.code) return NULL;
    // icall 桩/thunk 需要跟到真实函数体
    uintptr_t p = Il2CppFollowBranches((uintptr_t)m.code);
    return (void *)(p ? p : (uintptr_t)m.code);
}

// SetupLayoutVersion：改 InitLayoutVersion() 里对 Miscs.GetApplicationPlatform 的调用
static int DmGcSetupLayoutVersion(int64_t fileOff) {
    if (fileOff < 0) {
        DmError("gc: 未找到 InitLayoutVersion 字节序列");
        return 0;
    }
    void *target = DmGcMethodCode("Assembly-CSharp.dll", "MoleMole", "Miscs",
                                  "GetApplicationPlatform");
    if (!target) {
        DmError("gc: 未解析到 Miscs.GetApplicationPlatform");
        return 0;
    }
    // 与 UnideskInput 完全一致: base + offset - 4
    // 与 UnideskInput 一致: base + offset - 4
    // 原神 il2cpp 静态链在主程序, gGcMain.textLo 就是主程序基址
    const uintptr_t at = gGcMain.textLo + (uintptr_t)fileOff - 4;
    return DmGcPatchCallToWindowsPlayer("InitLayoutVersion", at, target);
}

// SetupInputDeviceType：改 InitInputDeviceType() 里对 Application.get_platform 的调用
static int DmGcSetupInputDeviceType(int64_t fileOff) {
    if (fileOff < 0) {
        DmError("gc: 未找到 InitInputDeviceType 字节序列");
        return 0;
    }
    // 真实参数来自 core.a 的 __udi_5dca646e140b（+0x3a1c）：
    //   "UnityEngine.CoreModule.dll" / "UnityEngine" / "Application" / "get_platform"
    //   paramSig = NULL, retType = "UnityEngine.RuntimePlatform", argc = 0
    void *target = DmGcMethodCode("UnityEngine.CoreModule.dll", "UnityEngine", "Application",
                                  "get_platform");
    if (!target) {
        DmError("gc: 未解析到 Application.get_platform");
        return 0;
    }
    const uintptr_t at = gGcMain.textLo + (uintptr_t)fileOff - 4;
    return DmGcPatchCallToWindowsPlayer("InitInputDeviceType", at, target);
}

static int DmGcApplyDesktopLayout(void) {
    if (!DmGcInit()) return 0;
    const char *exe = DmGcMainExecutablePath();
    if (!exe) {
        DmError("gc: 取不到主程序路径");
        return 0;
    }
    const int64_t offLayout =
        Il2CppSearchBytesInFile(exe, kSeqLayoutVersion, sizeof kSeqLayoutVersion);
    const int64_t offDevice =
        Il2CppSearchBytesInFile(exe, kSeqInputDeviceType, sizeof kSeqInputDeviceType);
    DmLog("gc: base=%p 字节序列 layout=%lld device=%lld",
          (void *)gGcMain.textLo, (long long)offLayout, (long long)offDevice);
    gGcLayoutPatched |= DmGcSetupLayoutVersion(offLayout);
    gGcEnginePatched |= DmGcSetupInputDeviceType(offDevice);
    DmLog("gc: 平台判定改写 layout=%d device=%d", gGcLayoutPatched, gGcEnginePatched);
    return (gGcLayoutPatched && gGcEnginePatched) ? 1 : 0;
}

static void DmGcRetry(int attempt) {
    if (DmGcApplyDesktopLayout()) return;
    if (attempt >= 30) { DmError("gc: 补丁重试 %d 次后放弃", attempt);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        DmGcRetry(attempt + 1);
    });
}

// ===== PC UI 入口 =====
void DmGcUiStart(void) {
    DmLog("gc: PC UI 初始化");
    DmGcRetry(0);
}
