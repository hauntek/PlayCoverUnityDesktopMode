// 绝区零入口: 只负责分派到 PC UI 与输入模块.
#include "runtime.h"
#include <dispatch/dispatch.h>

void DmZzzEntry(void) {
    if (!Il2CppCursorInstall(1, DmZzzAfterCursorSync)) {
        DmError("zzz: Cursor 状态层安装失败");
        return;
    }

    if (!Il2CppCursorTouched()) {
        DmLog("zzin: 等 il2cpp 就绪, 1 秒后重试");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1ull * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            DmZzzEntry();
        });
        return;
    }
    DmLog("zzz: 绝区零入口已启用");
    DmZzzUiStart();
    DmZzzInputStart();
    DmZzzRenderScaleTraceStart();
}
