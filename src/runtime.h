#pragma once
// 骨架公共头: 共享 il2cpp_Core (锚点/API/解析/icall hook)

// 正式版默认关闭日志; 需要排查时取消注释并重新编译.
// #define DM_ENABLE_LOG 1

#include "il2cpp_Core.h"

#ifdef DM_ENABLE_LOG
void DmLogImpl(const char *fmt, ...) __attribute__((format(printf,1,2)));
#define DmLog(...) DmLogImpl(__VA_ARGS__)   // 自动补换行
#else
#define DmLog(...) ((void)0)                // 参数不求值: 关日志即零开销
#endif

// 关键失败必须可见(只写 os_log, 不建日志文件)
#define DmError(...) Il2CppLogError(__VA_ARGS__)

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
void DmGcAfterCursorSync(void); // 原神 Cursor 同步后的回调(锁定时把 legacy 鼠标位置居中)
void DmGcUiStart(void);     // 原神 PC UI
void DmGcInputStart(void);   // 原神键鼠/滚轮输入
void DmGcRenderScaleStart();   // CameraTargets 倍率改写(hook CameraTargets)

// ---- ZZZ ----
void DmZzzEntry(void);
void DmZzzAfterCursorSync(void); // 绝区零 Cursor 同步后的回调(锁定时把 legacy 鼠标位置居中)
void DmZzzUiStart(void);     // 绝区零 PC UI
void DmZzzInputStart(void);   // 绝区零键鼠/滚轮输入
void DmZzzRenderScaleTraceStart(void);   // renderScale 倍率改写(hook set_renderScale)

// ---- UnityView swizzling / 窗口焦点 ----
void DmInstallSwizzles(void);
extern "C" void DmReleaseMouse(void);
void DmInstallFocusObservers(void);

