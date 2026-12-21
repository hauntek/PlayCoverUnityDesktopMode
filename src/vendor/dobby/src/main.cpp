// ============================================================
// Dobby v2 main — 库入口 + 公开 API 分发 (仅保留 ARM64 inline hook)
// ============================================================
#include "dobby.h"
#include "hooker.h"

static bool g_init = false;

extern "C" {

int DobbyInit(bool is_init_linker) {
    if (g_init) return DOBBY_OK;
    (void)is_init_linker;
    g_init = true;
    return DOBBY_OK;
}

int DobbyHook(void *target, void *replace, void **origin) {
    if (!g_init) DobbyInit(false);
    return dobby::Hooker::Hook(target, replace, origin);
}

int DobbyHookAddr(void *func_addr, void *replace, void **origin) {
    return DobbyHook(func_addr, replace, origin);
}

int DobbyUnhook(void *address) {
    return dobby::Hooker::Unhook(address);
}

void DobbyShutdown(void) {
    // 裁剪版: 只复位初始化状态. 已安装的 hook 由调用方显式 DobbyUnhook 卸载.
    g_init = false;
}

const char *DobbyVersion(void) {
    return DOBBY_VERSION;
}

} // extern "C"
