#include "logger.h"

static bool g_log_enabled = false;     // 默认关
static DobbyLogLevel g_log_level = DOBBY_LOG_ERROR;

extern "C" {
bool dobby_log_enabled(void) { return g_log_enabled; }
DobbyLogLevel dobby_log_level(void) { return g_log_level; }
}
