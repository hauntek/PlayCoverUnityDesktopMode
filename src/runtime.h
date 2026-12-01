#pragma once
// 骨架公共头: 共享 il2cpp_Core (锚点/API/解析/icall hook)

// 正式版默认关闭日志; 需要排查时取消下一行注释并重新编译.
// #define DM_ENABLE_LOG 1

#include "il2cpp_Core.h"

void DmLogImpl(const char *fmt, ...) __attribute__((format(printf,1,2)));
#define DmLog(...) DmLogImpl(__VA_ARGS__)   // 自动补换行

// ---- 输入 ----
bool DmInputInit(void);          // 安装 icall 挂钩
void DmInputSetKey(int keyCode, bool down);
void DmInputScroll(float x, float y);

// ---- Unity 原生输入设备注入 ----
extern "C" {
bool DmMouseBridgeInit(void);
}

// ---- 原神(Genshin) ----
void DmGcEntry(void);
void DmGcUiStart(void);     // 原神 PC UI
void DmGcInputStart(void);   // 原神键鼠/滚轮输入

// ---- ZZZ ----
void DmZzzEntry(void);
void DmZzzUiStart(void);
void DmZzzInputStart(void);

// ---- UnityView swizzling / 窗口焦点 ----
void DmInstallSwizzles(void);
extern "C" void DmReleaseMouse(void);
void DmInstallFocusObservers(void);
void DmPointerSync(void);
extern "C" int DmShouldSkipMove(void);
