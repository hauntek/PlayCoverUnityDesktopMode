// 原神入口: 只负责分派到 PC UI 与输入模块.
#include "runtime.h"
#include <dispatch/dispatch.h>

void DmGcEntry(void) {
    if (!Il2CppCursorInstall(0, DmGcAfterCursorSync)) {
        DmError("gcin: Cursor 状态层安装失败");
        return;
    }

    if (!Il2CppCursorTouched()) {
        DmLog("gcin: 等 il2cpp 就绪, 1 秒后重试");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1ull * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            DmZzzEntry();
        });
        return;
    }
    DmLog("gc: 原神入口已启用");
    DmGcUiStart();
    DmGcInputStart();
    DmGcRenderScaleStart();
}
