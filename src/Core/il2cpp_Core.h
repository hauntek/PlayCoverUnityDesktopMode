// 绝区零 PC 桌面模式 —— 公共基础层.
//
// 全部逻辑基于 UnityFramework(il2cpp) 的运行时方法表, 不依赖游戏版本固定地址:
//   1. 用 13 条指令的特征码在 __TEXT 里找到 il2cpp 的 API veneer 表(锚点);
//   2. 通过 domain/assembly/class/method 元数据接口按名字解析托管方法;
//   3. 需要挂钩的 internal call 只替换 __DATA 里的缓存函数指针(icall 槽位),
//      不改代码页 —— 这是唯一不会破坏 AOT 代码签名与调用约定的做法.
#pragma once

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------- 日志 ----------
// Silenced at compile time when DM_ENABLE_LOG is undefined. Using a macro (rather
// than an empty function) keeps the arguments unevaluated, so expensive probes
// like the pointer position are not computed in release builds.
#ifdef DM_ENABLE_LOG
void Il2CppLogOpen(void);
void Il2CppLog(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
const char* Il2CppLogPath(void);
#else
#define Il2CppLog(...) ((void)0)
#define Il2CppLogOpen() ((void)0)
#define Il2CppLogPath() ((const char*)0)
#endif

// Errors that must stay visible even in release builds (os_log only, no file).
void Il2CppLogError(const char* fmt, ...) __attribute__((format(printf, 1, 2)));

// ---------- Mach-O / 内存 ----------
typedef struct {
    const void* header;
    intptr_t slide;
    uintptr_t textLo, textHi;      // __TEXT 运行期范围
    uintptr_t dataLo, dataHi;      // 可写段范围(__DATA + __DATA_CONST)
    uint64_t textFileOff;          // __TEXT 文件偏移(通常 0)
} Il2CppImage;

int Il2CppFindUnityFramework(Il2CppImage* out);
int Il2CppFindMainImage(Il2CppImage* out);      // 主程序镜像(游戏本体)

uint32_t Il2CppInstr(uintptr_t addr);
// 跟随 b/b 链(最多 8 跳), 返回最终地址
uintptr_t Il2CppFollowBranches(uintptr_t addr);
// 地址是否落在镜像 __TEXT 内
int Il2CppInText(const Il2CppImage* img, uintptr_t addr, size_t size);
int Il2CppInWritable(const Il2CppImage* img, uintptr_t addr, size_t size);

// 整页 remap 写入(mprotect 会被 ad-hoc 签名拒绝)
int Il2CppPagePatch(void* target, const uint32_t* words, size_t count);
// 单条指令写入(同样走页 remap)
static inline int Il2CppWriteInstr(void* target, uint32_t word) { return Il2CppPagePatch(target, &word, 1); }

// 在镜像 __TEXT 中扫描字节特征(pattern 含掩码). 返回运行期地址或 0.
uintptr_t Il2CppScanText(const Il2CppImage* img, const uint32_t* words, const uint32_t* masks, size_t count);

// 在文件里扫描字节特征(用于 UnityFramework 原始文件). 返回文件偏移或 -1.
int64_t Il2CppSearchBytesInFile(const char* path, const void* needle, size_t len);

// ---------- il2cpp API ----------
typedef struct {
    void* (*domain_get)(void);
    void* (*domain_assembly_open)(void* domain, const char* name);
    void* (*assembly_get_image)(void* assembly);
    void* (*class_from_name)(void* image, const char* ns, const char* name);
    const void* (*class_get_methods)(void* klass, void** iter);
    const char* (*method_get_name)(const void* method);
    uint32_t (*method_get_param_count)(const void* method);
    const void* (*method_get_param)(const void* method, uint32_t index);
    char* (*type_get_name)(const void* type);
    void* (*object_get_class)(void* obj);
    void* (*object_unbox)(void* obj);
    void* (*object_new)(void* klass);
    void* (*runtime_invoke)(const void* method, void* obj, void** params, void** exc);
    void* (*string_new)(const char* s);
    int32_t (*string_length)(void* s);
    const uint16_t* (*string_chars)(void* s);
    void* (*class_get_type)(void* klass);
    void* (*class_get_image)(void* klass);
    void* (*class_get_field_from_name)(void* klass, const char* name);
    void* (*method_get_return_type)(const void* method);
} Il2CppApi;

extern Il2CppApi gIl2CppApi;
extern void* gIl2CppAnchor;      // API veneer 表基址
extern int gIl2CppApiShift;      // 0 或 -4(取决于 il2cpp 变体)

// 解析 API 表; 返回 0 表示锚点/自检失败
int il2cpp_ApiInit(void);
// API 自检: string_new/length/chars 往返
int Il2CppApiSelfTest(void);

// ---------- 托管方法解析 ----------
typedef struct Il2CppMethod {
    const void* info;   // MethodInfo*
    void* code;         // methodPointer(可能是跳转桩)
} Il2CppMethod;

void* Il2CppAssembly(const char* assemblyName);
void* Il2CppClass(const char* assemblyName, const char* ns, const char* name);
int Il2CppFindMethod(void* klass, const char* name, int paramCount, const char* const* paramTypes, Il2CppMethod* out);
// 便捷: Assembly/NS/Class/方法名/参数个数/参数类型名(可变参数, 以 NULL 结束)
Il2CppMethod Il2CppResolve(const char* assemblyName, const char* ns, const char* className,
                     const char* methodName, int paramCount, ...);
// null 安全取值. self 传 NULL 调用静态方法, 传实例调用实例无参方法.
bool Il2CppInvokeBool(const Il2CppMethod* m, void* self, bool fallback=false);
int Il2CppInvokeInt(const Il2CppMethod* m, void* self, int fallback=-1);

// 枚举类的全部方法名(调试/探测用), 回调返回 0 可提前停止
void Il2CppEnumMethods(void* klass, void (*cb)(const char* name, const char* retType, int paramCount, void* user), void* user);

// ---------- internal call 槽位 ----------
// 从托管方法的跳转桩出发, 找到它调用的 il2cpp internal call 缓存槽(__DATA 里的函数指针).
// 不改代码页: 直接替换槽位里的指针即可接管该 API.
void** Il2CppFindIcallSlot(const Il2CppImage* img, const void* methodInfo, char* nameOut, size_t nameCap);
extern int gIl2CppSlotAllowForeignTarget;   // 1 = 允许槽位里是外部 dylib 的实现(内窥用)
// 安装/还原 icall 挂钩
int Il2CppInstallIcallHook(void** slot, void* replacement, void** originalOut);


// ---------- 通用指针锁定 / 光标显示 ----------
// 游戏只提供“是否希望锁定”的回调; 显示/隐藏、CGAssociate、窗口居中、
// 失焦释放、回焦恢复、500ms 周期同步都由这里统一处理.
typedef int (*Il2CppPointerWantFn)(void);
void Il2CppPointerInstall(Il2CppPointerWantFn want, void (*onLost)(void), void (*onGained)(void));
void Il2CppPointerSync(void);          // 按 want() 应用锁定/显示
void Il2CppPointerRelease(void);       // 立即释放锁定并显示光标
int  Il2CppPointerIsLocked(void);
int  Il2CppPointerShouldSkipMove(void); // 消费焦点/锁定后的首帧位移
void Il2CppPointerCenterCursor(void);
int  Il2CppPointerActive(void);         // NSApp.isActive: 是否在前台

// ---------- 原生文本输入焦点 ----------
// Unity 的输入框由 UIKit 的 UITextField/UITextView 承载时, 游戏侧在打字期间
// 需要把按键交还给 AppKit, 否则文本输入通路被吞掉。
void Il2CppTextInputObserve(void);   // 安装 begin/end editing 通知监听(只装一次)
int  Il2CppTextInputFocused(void);   // 1 = 文本编辑框正在接受输入

// ---------- 通用 Cursor 状态 (UnityEngine.Cursor) ----------
// 接管 set/get_visible 与 get/set_lockState, 记录游戏想要的状态并驱动上面的指针层.
// 每种方法先试 icall 槽位(UnityFramework 形态), 不适用时退回代码页跳板(静态链接形态).
// deferSync=1 时把同一次状态切换里的多次 setter 合并成一次同步, 避免读到半更新状态.
// onSync 在每次同步后调用, 可为 NULL.
int  Il2CppCursorInstall(int deferSync, void (*onSync)(void));
int  Il2CppCursorVisible(void);
int  Il2CppCursorLockState(void);
int  Il2CppCursorWantsLock(void);      // !visible || lockState == Locked

#ifdef __cplusplus
}
#endif
