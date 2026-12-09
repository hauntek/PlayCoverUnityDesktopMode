// 原神入口: 只负责分派到 PC UI 与输入模块.
#include "runtime.h"

void DmGcEntry(void) {
    DmLog("gc: 原神入口已启用");
    DmGcUiStart();
    DmGcInputStart();
    DmGcRenderScaleStart();
    DmLog("boot: ok");
}
