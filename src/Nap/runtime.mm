// 绝区零入口: 只负责分派到 PC UI 与输入模块.
#include "runtime.h"

void DmZzzEntry(void) {
    DmLog("zzz: 绝区零入口已启用");
    DmZzzUiStart();
    DmZzzInputStart();
    DmZzzRenderScaleTraceStart();
    DmZzzRenderControlsStart();
    DmLog("boot: ok");
}
