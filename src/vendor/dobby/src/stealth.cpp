// ============================================================
// dobby::Stealth — hook 完整性快照 (macOS / iOS)
// 注意: DisguisePage 只在 Android 有效(PR_SET_VMA), macOS 上恒返回 false.
// ============================================================
#include "stealth.h"
#include <string.h>

namespace dobby {

bool Stealth::DisguisePage(void *page_addr, size_t size) {
    (void)page_addr; (void)size;
    return false;   // PR_SET_VMA 仅 Android 有效
}

struct IntegrityEntry {
    void *addr;
    uint32_t installed_head;
};
static IntegrityEntry g_integrity[64];
static int g_integrity_count = 0;

void Stealth::SnapshotIntegrity(void *addr, uint32_t installed_head) {
    if (g_integrity_count < (int)(sizeof(g_integrity) / sizeof(g_integrity[0]))) {
        g_integrity[g_integrity_count++] = {addr, installed_head};
    }
}

} // namespace dobby
