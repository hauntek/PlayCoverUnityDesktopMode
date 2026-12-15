// ============================================================
// Dobby v2 — ARM64 inline hook (macOS / iOS)
// 只保留 DobbyHook 相关 API, 其它平台/功能已裁剪.
// ============================================================
#ifndef DOBBY_H
#define DOBBY_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------- 版本 ----------
#define DOBBY_VERSION "2.0.0-xycrebuild"

// ---------- 状态 ----------
typedef enum {
  DOBBY_OK = 0,
  DOBBY_ERR_INVALID = -1,
  DOBBY_ERR_NOT_FOUND = -2,
  DOBBY_ERR_ALREADY = -3,
  DOBBY_ERR_FAILED = -4,
  DOBBY_ERR_UNSUPPORTED = -5,
} DobbyStatus;

// ---------- Inline Hook (ARM64 / macOS + iOS) ----------
int DobbyInit(bool is_init_linker);
void DobbyShutdown(void);
const char *DobbyVersion(void);

int DobbyHook(void *target, void *replace, void **origin);
int DobbyHookAddr(void *func_addr, void *replace, void **origin);
int DobbyUnhook(void *address);

#ifdef __cplusplus
}
#endif
#endif // DOBBY_H
