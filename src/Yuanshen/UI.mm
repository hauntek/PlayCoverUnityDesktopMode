// 原神 PC UI：按名字解析 getter、重定向函数体、
// 在自定义实现里用调用者地址判断（不改调用点、不用字节特征码）。
//
//   1. Il2CppResolve 解析 Miscs.GetApplicationPlatform / Application.get_platform
//   2. 把 getter 函数体改写成跳到自己的实现（ADRP+ADD+BR）
//   3. 自己的实现在 __builtin_return_address(0) 看调用者：
//      是 LayoutManager.Init / InputManager.Init 的内联调用 → 返回 WindowsPlayer(2)
//      其它调用者 → 返回 IPhonePlayer(8) (保持 iOS 行为)
//
// 调用者特征用「函数体内几条 CMP」识别：6.7/7.2 (cmp w8) 与 7.3 (cmp w0) 都认。
#include "runtime.h"
#include <dispatch/dispatch.h>
#import <Foundation/Foundation.h>

static Il2CppImage gGcMain;
static int gGcReady;
static int gGcLayoutPatched;
static int gGcEnginePatched;
static void *gGcLayoutInitFunc;   // LayoutManager.Init 的调用点 (bl 返回地址)
static void *gGcInputInitFunc;    // InputManager.Init 的调用点 (bl 返回地址)

static const int kWindowsPlayer = 2;   // RuntimePlatform.WindowsPlayer
static const int kIPhonePlayer = 8;    // RuntimePlatform.IPhonePlayer

static bool DmGcInit(void) {
    if (gGcReady) return true;
    if (!Il2CppFindMainImage(&gGcMain) || !gGcMain.textLo) {
        DmError("gcui: Image/__TEXT 不可用");
        return false;
    }
    gGcReady = 1;
    DmLog("gcui: Image __TEXT %p..%p fileOff=%#llx", (void *)gGcMain.textLo,
          (void *)gGcMain.textHi, (unsigned long long)gGcMain.textFileOff);
    return true;
}

// 目标方法地址：按名字解析（Il2CppResolve），沿 b 链跟到真实函数体。
static void *DmGcMethodCode(const char *dll, const char *ns, const char *cls,
                            const char *name) {
    Il2CppMethod m = Il2CppResolve(dll, ns, cls, name, -1);
    if (!m.info || !m.code) return NULL;
    uintptr_t p = Il2CppFollowBranches((uintptr_t)m.code);
    return (void *)(p ? p : (uintptr_t)m.code);
}

// 函数体前 2 条里就有 ret → 函数 < 3 条指令, 不能写 3 条重定向
// (会覆盖到下一个函数的首条指令)。例如 Application.get_platform 只有
// mov w0,#8; ret 两条。
static int DmGcIsShortFunc(void *func) {
    for (int i = 0; i < 2; i++) {
        const uint32_t w = Il2CppInstr((uintptr_t)func + 4 * (uintptr_t)i);
        if ((w & 0xFFFFFC1Fu) == 0xD65F0000u) return 1;   // ret 家族
    }
    return 0;
}

// 把 func 头部 3 条指令改写为: ADRP x8, func; ADD x8, x8, target; BR x8
static int DmGcRedirect(void *func, void *target) {
    uintptr_t addr = (uintptr_t)func;
    if (!Il2CppInText(&gGcMain, addr, 12)) return 0;   // 只改主程序 __TEXT 里的函数
    const uintptr_t tgt = (uintptr_t)target;
    const uintptr_t from_page = addr & ~(uintptr_t)0xFFF;
    const uintptr_t to_page = tgt & ~(uintptr_t)0xFFF;
    const int64_t pages = ((int64_t)to_page - (int64_t)from_page) >> 12;
    if (pages < -(1LL << 20) || pages > (1LL << 20) - 1) return 0;
    const uint32_t immlo = (uint32_t)(pages & 3);
    const uint32_t immhi = (uint32_t)((pages >> 2) & 0x7FFFF);
    const uint32_t adrp = 0x90000000u | (immlo << 29) | (immhi << 5) | 8u;
    const uint32_t add = 0x91000000u | ((uint32_t)(tgt & 0xFFF) << 10) | (8u << 5) | 8u;
    const uint32_t br = 0xD61F0000u | (8u << 5);
    const uint32_t w[3] = { adrp, add, br };
    // 已经打过（重试时读到自己的写入）: 直接算成功
    if (Il2CppInstr(addr) == adrp && Il2CppInstr(addr + 4) == add &&
        Il2CppInstr(addr + 8) == br)
        return 1;
    return Il2CppPagePatch(func, w, 3) ? 1 : 0;
}

// 编码 B: 0x14000000 | imm26 (addr 处的 B 跳到 target)。越界返回 0。
static uint32_t DmGcBuildB(void *addr, void *target) {
    const intptr_t off = (intptr_t)target - (intptr_t)addr;
    if (off % 4 != 0) return 0;
    const int64_t imm26 = off / 4;
    if (imm26 < -(1LL << 25) || imm26 > (1LL << 25) - 1) return 0;
    return 0x14000000u | ((uint32_t)imm26 & 0x03FFFFFFu);
}

// 调用者 addr 起 10 条指令是否含指定的 4 条 (callsite 内联形状)。
// addr 可能不在 __TEXT（__builtin_return_address 拿到的地址不受控）, 先做边界检查。
static int DmGcWindowHas4(void *addr, uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    if (!Il2CppInText(&gGcMain, (uintptr_t)addr, 10 * 4)) return 0;
    const uint32_t *p = (const uint32_t *)addr;
    int n = 0;
    for (int i = 0; i < 10; i++) {
        const uint32_t in = p[i];
        if (in == a || in == b || in == c || in == d) n++;
    }
    return n >= 4;
}

static int DmGcMatchesLayoutManager(void *addr) {
    // LayoutManager.Init 的调用点特征: cmp w?,#0xb / #0x19 / #0x22 / #0x23
    //   6.7/7.2: w8 形态 (0x7100651F / 0x7100891F / 0x71008D1F)
    //   7.3:     w0 形态 (0x7100641F / 0x7100881F / 0x71008C1F)
    return DmGcWindowHas4(addr, 0x71002C1F, 0x7100641F, 0x7100881F, 0x71008C1F) ||
           DmGcWindowHas4(addr, 0x71002C1F, 0x7100651F, 0x7100891F, 0x71008D1F);
}

static int DmGcMatchesInputManager(void *addr) {
    // InputManager.Init 的调用点特征: cmp w0,#0xb / #0x22 + mov x9,#0x602000000 两段
    return DmGcWindowHas4(addr, 0x71002C1F, 0x7100881F, 0xD2A04009, 0xF2C000C9);
}

// 第一次匹配上就记住此刻的调用者地址; 之后只认这个地址.
// (多个线程可能并发进入, 写同一个值无害; 用原子避免 torn read.)
static int DmGcIsLayoutManagerInit(void *addr) {
    void *cur = __atomic_load_n(&gGcLayoutInitFunc, __ATOMIC_ACQUIRE);
    if (cur == NULL) {
        if (!DmGcMatchesLayoutManager(addr)) return 0;
        __atomic_store_n(&gGcLayoutInitFunc, addr, __ATOMIC_RELEASE);
        DmLog("gcui: found LayoutManager.Init callsite %p (off=%#lx)", addr,
              (unsigned long)((uintptr_t)addr - gGcMain.textLo));
        return 1;
    }
    return addr == cur;
}

static int DmGcIsInputManagerInit(void *addr) {
    void *cur = __atomic_load_n(&gGcInputInitFunc, __ATOMIC_ACQUIRE);
    if (cur == NULL) {
        if (!DmGcMatchesInputManager(addr)) return 0;
        __atomic_store_n(&gGcInputInitFunc, addr, __ATOMIC_RELEASE);
        DmLog("gcui: found InputManager.Init callsite %p (off=%#lx)", addr,
              (unsigned long)((uintptr_t)addr - gGcMain.textLo));
        return 1;
    }
    return addr == cur;
}

// 替代 Miscs.GetApplicationPlatform：只有 LayoutManager.Init 调它时返回 WindowsPlayer。
static int GcGetApplicationPlatform(void) {
    void *caller = __builtin_return_address(0);
    return DmGcIsLayoutManagerInit(caller) ? kWindowsPlayer : kIPhonePlayer;
}

// 替代 Application.get_platform：只有 InputManager.Init 调它时返回 WindowsPlayer。
static int GcGetPlatform(void) {
    void *caller = __builtin_return_address(0);
    return DmGcIsInputManagerInit(caller) ? kWindowsPlayer : kIPhonePlayer;
}

// Application.get_platform 只有 2 条指令 (mov w0,#8; ret),
// 不能写 3 条重定向 (会盖到下一个函数). 借用 Application.get_isMobilePlatform
// (它本来就 return true) 的前 8 字节改成 return true, 后面的 8 字节放跳板.
//   isMobilePlatform:  mov w0,#1; ret        (8 字节)
//   isMobilePlatform+8: ADRP x8,tgt; ADD x8,x8,tgt; BR x8  (跳板 → GcGetPlatform)
//   get_platform 首条:  B isMobilePlatform+8  (1 条 B)
static int DmGcPatchGetPlatformByTrampoline(void *getPlatform) {
    void *isMobile = DmGcMethodCode("UnityEngine.CoreModule.dll", "UnityEngine",
                                    "Application", "get_isMobilePlatform");
    if (!isMobile) { DmLog("gcui: 未解析到 Application.get_isMobilePlatform"); return 0; }
    uintptr_t imAddr = (uintptr_t)isMobile;
    if (!Il2CppInText(&gGcMain, imAddr, 8 + 12)) return 0;
    // 已经是我们的 trampoline 形态 (重试时读到自己写的写入) → 成功
    const uint32_t wantMov = 0xD2800020u;   // mov w0, #1
    const uint32_t wantRet = 0xD65F03C0u;
    if (Il2CppInstr(imAddr) == wantMov && Il2CppInstr(imAddr + 4) == wantRet &&
        Il2CppInstr((uintptr_t)getPlatform) ==
            DmGcBuildB(getPlatform, (void *)(imAddr + 8)))
        return 1;
    // 1) isMobilePlatform 改 return true
    const uint32_t rt[2] = { wantMov, wantRet };
    if (!Il2CppPagePatch(isMobile, rt, 2)) { DmLog("gcui: isMobilePlatform 写入失败"); return 0; }
    // 2) trampoline 放在 isMobilePlatform+8
    void *tramp = (void *)(imAddr + 8);
    if (!DmGcRedirect(tramp, (void *)GcGetPlatform)) {
        DmLog("gcui: trampoline 写入失败 @%p", tramp);
        return 0;
    }
    // 3) get_platform 首条 B → trampoline
    const uint32_t b = DmGcBuildB(getPlatform, tramp);
    if (!b) { DmLog("gcui: BuildB 越界"); return 0; }
    if (!Il2CppPagePatch(getPlatform, &b, 1)) { DmLog("gcui: get_platform B 写入失败"); return 0; }
    DmLog("gcui: get_platform B -> trampoline=%p (isMobile=%p)", tramp, isMobile);
    return 1;
}

static int DmGcApplyDesktopLayout(void) {
    if (!DmGcInit()) return 0;
    if (!gGcLayoutPatched) {
        void *a = DmGcMethodCode("Assembly-CSharp.dll", "MoleMole", "Miscs",
                                 "GetApplicationPlatform");
        if (!a) {
            DmError("gcui: 未解析到 Miscs.GetApplicationPlatform");
            return 0;
        }
        gGcLayoutPatched = DmGcRedirect(a, (void *)GcGetApplicationPlatform);
        DmLog("gcui: GetApplicationPlatform=%p (off=%#lx) patched=%d", a,
              (unsigned long)((uintptr_t)a - gGcMain.textLo), gGcLayoutPatched);
    }
    if (!gGcEnginePatched) {
        void *b = DmGcMethodCode("UnityEngine.CoreModule.dll", "UnityEngine",
                                 "Application", "get_platform");
        if (!b) {
            DmError("gcui: 未解析到 Application.get_platform");
            return 0;
        }
        if (DmGcIsShortFunc(b))
            gGcEnginePatched = DmGcPatchGetPlatformByTrampoline(b);
        else
            gGcEnginePatched = DmGcRedirect(b, (void *)GcGetPlatform);
        DmLog("gcui: get_platform=%p (off=%#lx) patched=%d", b,
              (unsigned long)((uintptr_t)b - gGcMain.textLo), gGcEnginePatched);
    }
    if (gGcLayoutPatched && gGcEnginePatched)
        DmLog("gcui: 平台判定改写 layout=1 device=1");
    return (gGcLayoutPatched && gGcEnginePatched) ? 1 : 0;
}

static void DmGcRetry(int attempt) {
    if (DmGcApplyDesktopLayout()) {
        DmGcInputStart();
        return;
    }
    if (attempt >= 30) { DmError("gcui: 补丁重试 %d 次后放弃", attempt);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        DmGcRetry(attempt + 1);
    });
}

// ===== PC UI 入口 =====
void DmGcUiStart(void) {
    DmLog("gcui: PC UI 初始化");
    DmGcRetry(0);
}
