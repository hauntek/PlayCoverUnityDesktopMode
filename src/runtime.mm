#include "runtime.h"
#import <Foundation/Foundation.h>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <unistd.h>

Il2CppImage gIl2CppFw;   // 游戏侧 icall 槽位扫描需要

void DmLogImpl(const char *fmt, ...) {
#ifndef DM_ENABLE_LOG
    (void)fmt;
    return;
#else
    char buf[1024];
    va_list ap; va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    size_t n = strlen(buf);
    if (n && buf[n-1] == '\n') buf[n-1] = 0;   // 统一由这里补
    Il2CppLog("%s\n", buf);
#endif
}

static void DmBoot(void);

// PC UI 补丁依赖 il2cpp 已初始化, 失败则每 2 秒重试(最多 30 次)
__attribute__((constructor)) static void DmEntry(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        DmBoot();
    });
}

static void DmBoot(void) {
    Il2CppLogOpen();
    DmLog("=== unity desktop mode skeleton (based on il2cpp_Core) ===");
    if (!il2cpp_ApiInit()) { DmLog("boot: il2cpp_ApiInit 失败"); return; }
    DmLog("boot: il2cpp API 就绪");
    Il2CppImage fw;
    if (!Il2CppFindUnityFramework(&fw)) {
        DmLog("boot: 未找到 UnityFramework");
        if (!Il2CppFindMainImage(&fw)) {
            Il2CppLog("boot: Image 不可用\n");
        }
    }
    // 无论走 UnityFramework 还是Image, 都要把镜像交给游戏侧 (ZZZ 的 icall 槽位扫描要用).
    gIl2CppFw = fw;
    DmLog("boot: Image header=%p slide=%#lx text=%p", fw.header, (unsigned long)fw.slide, (void*)fw.textLo);

    // ---- 游戏分派: 原神 / 绝区零 ----
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    DmLog("game: %s", bid.UTF8String);
    if ([bid isEqualToString:@"com.miHoYo.Yuanshen"]) {
        // 原神走自己的 NSEvent/Pointer/Input 栈, 不装 ZZZ 的 sendEvent swizzle
        // 和 Pointer 定时器(否则会周期性把指针锁解开).
        DmGcEntry();
        return;
    }
    if ([bid isEqualToString:@"com.miHoYo.Nap"]) {
        // ZZZ 的 swizzle/输入/指针都由 DmZzzInputStart 统一安装.
        DmZzzEntry();
        return;
    }
    // 其它 bundle: 保持原有输入栈兜底.
    DmInstallSwizzles();
    DmInstallFocusObservers();
    DmInputInit();
    DmMouseBridgeInit();
    DmLog("boot: ok");
}
