// 绝区零输入: NSEvent / legacy Input / InputSystem 鼠标键盘 / 指针策略.
#include "runtime.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CADisplayLink.h>
#include <string.h>
#include <math.h>

// ===================== Keyboard.mm =====================
//   scancode -> MacKeys[128] -> SetKey 去重 -> SendGameKey
//   SendGameKey 走引擎原生入口 UnityFramework+0x14767754 (keyEvent(key,pressed))
#import <Foundation/Foundation.h>
#include <string.h>

extern void DmInputSetKey(int keyCode, bool down);

// 与参考实现相同的映射表
static const uint16_t kMacKeys[128] = {
    'a','s','d','f','h','g','z','x','c','v',0,'b','q','w','e','r',
    'y','t','1','2','3','4','6','5','=','9','7','-','8','0',']','o',
    'u','[','i','p',13,'l','j',39,'k',';',92,',','/','n','m','.',
    9,' ','`',8,0,27,309,310,304,301,308,306,303,307,305,0,
    671,266,0,268,0,270,300,0,0,0,0,267,271,0,269,672,
    673,272,256,257,258,259,260,261,262,263,674,264,265,0,0,0,
    286,287,288,284,289,290,0,292,0,294,670,295,0,291,0,293,
    0,296,315,278,280,127,285,279,283,281,282,276,275,274,273,0,
};

static uint8_t gKeys[512];       // 当前按下状态(去重用)

extern "C" void DmKbSetKey(int code, int down);

static void SendGameKey(unsigned key, bool pressed) {
    DmKbSetKey((int)key, pressed ? 1 : 0);   // InputSystem 虚拟键盘
    DmInputSetKey((int)key, pressed);        // legacy 钩子
}

static int SetKey(unsigned key, bool pressed) {
    if (!key || key >= 512) return 0;
    if (gKeys[key] == (pressed ? 1 : 0)) return 0;
    gKeys[key] = pressed ? 1 : 0;
    return 1;
}

// 与参考实现相同的修饰键侧位掩码
struct DmModifier { unsigned key; unsigned long side; };
static const DmModifier kMods[] = {
    {304, 0x02}, {303, 0x04}, {308, 0x20}, {307, 0x40}, {306, 0x01}, {305, 0x2000},
};
static const unsigned long CommandHeld  = 1UL << 20;
static const unsigned long OptionHeld   = 1UL << 19;
static const unsigned long CapsLockHeld = 1UL << 16;

// 返回 1 = 吞掉该事件(不交给系统), 0 = 放行
extern "C" int DmHandleKeyEvent(unsigned short scancode, int type, unsigned long flags, int isRepeat) {
    if (scancode >= 128) return 0;
    const unsigned key = kMacKeys[scancode];
    if (!key) return 0;
    if (key == 309 || key == 310) return 0;                 // GUI 键交给系统

    if (type == 12) {                                       // flagsChanged
        for (unsigned i = 0; i < sizeof kMods / sizeof kMods[0]; i++) {
            bool pressed = (flags & kMods[i].side) != 0;
            if ((kMods[i].key == 308 || kMods[i].key == 307) && (flags & OptionHeld) &&
                !(flags & (0x20 | 0x40))) pressed = true;   // Option 特判
            if (SetKey(kMods[i].key, pressed)) SendGameKey(kMods[i].key, pressed);
        }
        bool caps = (flags & CapsLockHeld) != 0;
        if (SetKey(301, caps)) SendGameKey(301, caps);
        return 0;                                           // flagsChanged 放行(参考实现同样)
    }
    // 文本输入框聚焦时: 不注入、不吞, 事件原样交给 AppKit 走文本输入通路
    if (Il2CppTextInputFocused()) return 0;
    if (type == 10 && (flags & CommandHeld)) return 0;      // Cmd+键: 交给 macOS
    if (type == 10 && isRepeat) return 1;                    // 重复键吞掉
    bool pressed = (type == 10);
    if (SetKey(key, pressed)) SendGameKey(key, pressed);
    // 参考实现: 非 Cmd 的 down/up 吞掉, Cmd 组合放行
    return (flags & CommandHeld) ? 0 : 1;
}

// ===================== Input.mm =====================
// 输入层: 全部基于 il2cpp_Core (锚点/veneer/icall 槽位)

extern Il2CppImage gIl2CppFw;
#import <CoreGraphics/CoreGraphics.h>

#include <string.h>
#include <math.h>


typedef struct { float x, y, z; } Vec3;
typedef struct { float x, y; } Vec2;

typedef struct {
    int key[512];
    int prevKey[512];
    int btn[3], btnDown[3], btnUp[3];
    float posX, posY, dx, dy, scrollX, scrollY;
} DmIn;
static DmIn gIn;

void DmInputScroll(float x, float y) { gIn.scrollX += x; gIn.scrollY += y; }

extern "C" int DmPointerWants(void) { return Il2CppCursorWantsLock(); }


// 原函数
static bool (*orig_getKey)(int32_t);
static int32_t (*orig_getKeyDown)(int32_t);
static int32_t (*orig_getKeyUp)(int32_t);
static bool (*orig_mousePresent)(void);
static void (*orig_mousePosition)(Vec3*);
static void (*orig_mouseScroll)(Vec2*);
static bool (*orig_mouseBtn)(int32_t), (*orig_mouseBtnDown)(int32_t), (*orig_mouseBtnUp)(int32_t);
static float (*orig_getAxis)(void*), (*orig_getAxisRaw)(void*);

// 回焦时返回通用 Cursor 层记录的状态. 不从引擎读回: 引擎值可能落后于游戏
// 通过 set_visible/set_lockState 设置的意图, 读回会把锁定状态覆盖掉.
extern "C" int DmQueryEngineCursor(void) {
    return Il2CppCursorVisible();
}

static int32_t StrLen(const void *s) { return s ? *(const int32_t*)((uintptr_t)s + 0x10) : 0; }
static void StrCopy(const void *s, char *out, size_t cap) {
    out[0] = 0;
    if (!s) return;
    int32_t n = StrLen(s);
    if (n < 0 || n > 63) return;
    const uint16_t *c = (const uint16_t*)((uintptr_t)s + 0x14);
    size_t k = 0;
    for (int32_t i = 0; i < n && k + 1 < cap; i++) out[k++] = (char)(c[i] & 0x7f);
    out[k] = 0;
}

// ---------- 挂钩实现 ----------
static int gGetKeyCalls;
static int32_t HookGetKeyDown(int32_t code) {
    if (code < 0 || code >= 512) return 0;
    return (gIn.key[code] && !gIn.prevKey[code]) ? 1 : 0;
}
static int32_t HookGetKeyUp(int32_t code) {
    if (code < 0 || code >= 512) return 0;
    return (!gIn.key[code] && gIn.prevKey[code]) ? 1 : 0;
}

extern "C" void DmInputEndFrame(void) {
    for (int i = 0; i < 512; i++) gIn.prevKey[i] = gIn.key[i];
}

static bool HookGetKey(int32_t code) {
    if (gGetKeyCalls++ < 3) DmLog("hook: GetKey 被调用 code=%d", code);
    if (code >= 323 && code <= 325 && gIn.btn[code - 323]) return true;
    if (code >= 0 && code < 512 && gIn.key[code]) return true;
    return orig_getKey ? orig_getKey(code) : false;
}
static bool HookMousePresent(void) { return true; }
static void HookMousePosition(Vec3 *out) {
    gIn.dx = 0; gIn.dy = 0;
    if (!out) return;
    out->x = gIn.posX; out->y = gIn.posY; out->z = 0.f;
}
static void HookMouseScroll(Vec2 *out) {
    if (!out) return;
    out->x = gIn.scrollX; out->y = gIn.scrollY;
    gIn.scrollX = 0.f; gIn.scrollY = 0.f;
}
static bool HookMouseButton(int32_t b) {
    if (b >= 0 && b < 3 && gIn.btn[b]) return true;
    return orig_mouseBtn ? orig_mouseBtn(b) : false;
}
static bool HookMouseButtonDown(int32_t b) {
    if (b >= 0 && b < 3 && gIn.btnDown[b]) { gIn.btnDown[b] = 0; return true; }
    return orig_mouseBtnDown ? orig_mouseBtnDown(b) : false;
}
static bool HookMouseButtonUp(int32_t b) {
    if (b >= 0 && b < 3 && gIn.btnUp[b]) { gIn.btnUp[b] = 0; return true; }
    return orig_mouseBtnUp ? orig_mouseBtnUp(b) : false;
}
static float AxisValue(void *name, int raw) {
    char nm[64]; StrCopy(name, nm, sizeof nm);
    if (!strcmp(nm, "Horizontal")) { float v = (float)(gIn.key['d'] - gIn.key['a']); return raw ? (v > 0 ? 1.f : v < 0 ? -1.f : 0.f) : v; }
    if (!strcmp(nm, "Vertical"))   { float v = (float)(gIn.key['w'] - gIn.key['s']); return raw ? (v > 0 ? 1.f : v < 0 ? -1.f : 0.f) : v; }
    if (!strcmp(nm, "Mouse X")) { float v = gIn.dx; gIn.dx = 0; return v; }
    if (!strcmp(nm, "Mouse Y")) { float v = -gIn.dy; gIn.dy = 0; return v; }
    if (!strcmp(nm, "Mouse ScrollWheel")) { float v = gIn.scrollY; gIn.scrollY = 0; return v / 120.f; }
    if (raw) return orig_getAxisRaw ? orig_getAxisRaw(name) : 0.f;
    return orig_getAxis ? orig_getAxis(name) : 0.f;
}
static float HookAxis(void *name) { return AxisValue(name, 0); }
static float HookAxisRaw(void *name) { return AxisValue(name, 1); }

// Cursor 的 4 个方法由 il2cpp_Core 的通用 Cursor 状态层接管(双路降级),
// 这里只负责在状态落定后驱动一次同步, 并避免读到 setter 之间的半更新状态。

// ---------- 安装 ----------
static int HookOne(const char *asmName, const char *ns, const char *cls,
                   const char *meth, int argc, void *replacement, void **originalOut) {
    void *klass = Il2CppClass(asmName, ns, cls);
    if (!klass) { DmError("hook: 类 %s.%s 不存在", ns, cls); return 0; }
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, meth, argc, NULL, &m) || !m.info) {
        DmLog("hook: 方法 %s.%s 未找到", cls, meth); return 0;
    }
    char icall[160] = "";
    void **slot = Il2CppFindIcallSlot(&gIl2CppFw, m.info, icall, sizeof icall);
    if (!slot) { DmLog("hook: %-22s 找不到 icall 槽位", meth); return 0; }
    if (originalOut) *originalOut = *slot;
    if (!Il2CppInstallIcallHook(slot, replacement, NULL)) { DmError("hook: %s 安装失败", meth); return 0; }
    DmLog("hook: %-22s ok slot=%p orig=%p (%s)", meth, (void*)slot, *originalOut, icall[0] ? icall : "?");
    return 1;
}

bool DmInputInit(void) {
    int n = 0;
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetKeyDown", 1, (void*)HookGetKeyDown, (void**)&orig_getKeyDown);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetKeyUp", 1, (void*)HookGetKeyUp, (void**)&orig_getKeyUp);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetKey", 1, (void*)HookGetKey, (void**)&orig_getKey);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "get_mousePresent", 0, (void*)HookMousePresent, (void**)&orig_mousePresent);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "get_mousePosition", 0, (void*)HookMousePosition, (void**)&orig_mousePosition);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "get_mouseScrollDelta", 0, (void*)HookMouseScroll, (void**)&orig_mouseScroll);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetMouseButton", 1, (void*)HookMouseButton, (void**)&orig_mouseBtn);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetMouseButtonDown", 1, (void*)HookMouseButtonDown, (void**)&orig_mouseBtnDown);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetMouseButtonUp", 1, (void*)HookMouseButtonUp, (void**)&orig_mouseBtnUp);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetAxis", 1, (void*)HookAxis, (void**)&orig_getAxis);
    n += HookOne("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input", "GetAxisRaw", 1, (void*)HookAxisRaw, (void**)&orig_getAxisRaw);
    // 绝区零的 Cursor 在 UnityFramework 里带 icall 槽位, 通用层走槽位优先、跳板兜底。
    n += Il2CppCursorInstall(1, Il2CppPointerSync) ? 1 : 0;
    DmLog("input: 挂钩完成 %d 个", n);
    return n > 0;
}

// ---------- 状态写入 (GC 层调用) ----------
void DmInputSetKey(int key, bool down) {
    if (key < 0 || key >= 512) return;
    gIn.key[key] = down ? 1 : 0;
}

// ===================== Inject.mm =====================
// InputSystem 鼠标注入
//   1. 主线程 dispatch 定时器驱动（il2cpp 调用必须在已 attach 的线程）
//   2. 静态 InputSystem.AddDevice("Mouse","NapDesktopMouse","") -> FastMouse(即 Mouse.current)
//   3. StateEvent.From(dev,&ev,Allocator.Temp) -> 校验 ev+0x14=='MOUS'
//   4. ev+0x18 pos / +0x20 delta / +0x28 scroll / +0x30 buttons
//   5. InputSystem.QueueEvent(InputEventPtr) 按值(传地址)
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CADisplayLink.h>
#import <UIKit/UIKit.h>
#include <string.h>

static void *gClsIS, *gClsSE, *gMouseDev, *gKbDev;
static uint8_t gKbBits[96];
static volatile int sKbDirty;
static Il2CppMethod gAdd3, gFrom, gQueue;
static float sPosX, sPosY, sDx, sDy, sScrollX, sScrollY;
static uint16_t sButtons, sClickCount;
static volatile int sDirty;
static int gResolved, gTries, gKbTries;

// 引擎自己的输入时间(InputSystem.currentTime). 用它作为 StateEvent 的时间戳,
// 事件才会落在当前帧; 用 CACurrentMediaTime() 会和引擎时钟不同基准, 事件被判成历史。
static Il2CppMethod gCurrentTime;
static double EngineInputTime(void) {
    if (!gCurrentTime.info) {
        const char *as[] = { "Unity.InputSystem.dll", "UnityEngine.InputSystem.dll" };
        for (int i = 0; i < 2 && !gCurrentTime.info; i++)
            gCurrentTime = Il2CppResolve(as[i], "UnityEngine.InputSystem", "InputSystem", "get_currentTime", 0, NULL);
    }
    if (!gCurrentTime.info) return 0.0;
    void *exc = NULL;
    void *box = gIl2CppApi.runtime_invoke(gCurrentTime.info, NULL, NULL, &exc);
    if (!box || exc || !gIl2CppApi.object_unbox) return 0.0;
    return *(double *)gIl2CppApi.object_unbox(box);
}

static void *Invoke(Il2CppMethod *m, void *obj, void **args) {
    if (!m || !m->info) return NULL;
    void *exc = NULL;
    void *r = gIl2CppApi.runtime_invoke(m->info, obj, args, &exc);
    if (exc) { static int n; if (n++ < 3) DmLog("isys: invoke 异常"); }
    return r;
}

// InputSystem 是否已初始化.
// 判据: InputSystem.devices —— 已注册设备集合.
//   子系统未建立 -> null; 建立后即使没有设备也是空集合(非 null).
// 只在确认就绪后才放行 AddDevice: 该函数内部会访问未初始化的静态管理器并崩溃.
static Il2CppMethod gProbeDevices;
static int            gProbeTried;
static int            gSystemReady;

static int InputSystemReady(void) {
    if (gSystemReady) return 1;

    if (!gProbeTried) {
        gProbeTried = 1;
        void *cls = Il2CppClass("Unity.InputSystem.dll", "UnityEngine.InputSystem", "InputSystem");
        if (!cls) cls = Il2CppClass("UnityEngine.InputSystem.dll", "UnityEngine.InputSystem", "InputSystem");
        if (cls) Il2CppFindMethod(cls, "get_devices", 0, NULL, &gProbeDevices);
        if (!gProbeDevices.info) {
            DmLog("isys: InputSystem.devices 不可用, 跳过就绪检查");
            gSystemReady = 1;   // 退化: 不阻塞
            return 1;
        }
    }

    void *exc = NULL;
    void *devices = gIl2CppApi.runtime_invoke(gProbeDevices.info, NULL, NULL, &exc);
    if (!devices || exc) return 0;      // 子系统未建立

    gSystemReady = 1;
    DmLog("isys: InputSystem 已就绪");
    return 1;
}

static void EnsureKeyboard(void) {
    if (gKbDev) return;
    if (!gResolved) return;
    if (gKbTries >= 20) return;          // 与鼠标一样限次, 避免每帧刷
    if (!InputSystemReady()) return;     // ← 同上
    gKbTries++;
    void *a = gIl2CppApi.string_new("Keyboard");
    void *b = gIl2CppApi.string_new("NapDesktopKeyboard");
    void *c = gIl2CppApi.string_new("");
    void *args[3] = { a, b, c };
    void *kb = Invoke(&gAdd3, NULL, args);
    if (!kb) {
        if (gKbTries % 5 == 0) DmLog("isys: AddDevice Keyboard 第 %d 次为空", gKbTries);
        return;
    }
    void *k = gIl2CppApi.object_get_class(kb);
    char *tn = k ? gIl2CppApi.type_get_name(gIl2CppApi.class_get_type(k)) : NULL;
    DmLog("isys: AddDevice Keyboard -> %p type=%s", kb, tn ? tn : "?");
    if (!tn || !strstr(tn, "Keyboard")) return;
    gKbDev = kb;
    DmLog("isys: 虚拟键盘就绪 %p", kb);
}

static void Resolve(void) {
    const char *as[] = { "Unity.InputSystem.dll", "UnityEngine.InputSystem.dll" };
    for (int i = 0; i < 2 && !gClsIS; i++) gClsIS = Il2CppClass(as[i], "UnityEngine.InputSystem", "InputSystem");
    if (!gClsIS) return;
    const char *s3[] = { "System.String", "System.String", "System.String" };
    Il2CppFindMethod(gClsIS, "AddDevice", 3, s3, &gAdd3);
    Il2CppFindMethod(gClsIS, "QueueEvent", 1, NULL, &gQueue);
    gClsSE = Il2CppClass(as[0], "UnityEngine.InputSystem.LowLevel", "StateEvent");
    if (gClsSE) Il2CppFindMethod(gClsSE, "From", 3, NULL, &gFrom);
    DmLog("isys: Add3=%p From=%p Queue=%p", gAdd3.info, gFrom.info, gQueue.info);
    gResolved = (gAdd3.info && gFrom.info && gQueue.info);
}

static void CreateDevice(void) {
    if (gMouseDev || !gResolved || gTries > 20) return;
    if (!InputSystemReady()) return;    // ← InputSystem 未初始化, 不调 AddDevice
    gTries++;
    void *a3[3] = { gIl2CppApi.string_new("Mouse"), gIl2CppApi.string_new("NapDesktopMouse"), gIl2CppApi.string_new("") };
    void *dev = Invoke(&gAdd3, NULL, a3);
    if (!dev) { if (gTries % 5 == 0) DmLog("isys: AddDevice 第 %d 次为空", gTries); return; }
    void *k = gIl2CppApi.object_get_class(dev);
    char *tn = k ? gIl2CppApi.type_get_name(gIl2CppApi.class_get_type(k)) : NULL;
    DmLog("isys: AddDevice Mouse -> %p type=%s", dev, tn ? tn : "?");
    if (!tn || !strstr(tn, "Mouse")) return;
    gMouseDev = dev;
    DmLog("isys: 虚拟鼠标就绪 %p", dev);
}

// KeyCode -> InputSystem Key 索引(常见键)
static int DmKeyIndex(int kc) {
    if (kc >= 'a' && kc <= 'z') return 15 + (kc - 'a');
    if (kc >= 'A' && kc <= 'Z') return 15 + (kc - 'A');
    if (kc >= '1' && kc <= '9') return 41 + (kc - '1');
    if (kc == '0') return 50;
    if (kc >= 282 && kc <= 293) return 94 + (kc - 282);      // F1..F12
    if (kc >= 256 && kc <= 265) return 84 + (kc - 256);      // keypad0..9
    switch (kc) {
        case 32: return 1;    // Space
        case 13: return 2;    // Enter
        case 9:  return 3;    // Tab
        case 8:  return 65;   // Backspace
        case 27: return 60;   // Escape
        case 127: return 71;  // Delete
        case 276: return 61; case 275: return 62; case 273: return 63; case 274: return 64;  // 左/右/上/下
        case 280: return 67; case 281: return 66;            // PageUp/PageDown
        case 278: return 68; case 279: return 69;            // Home/End
        case 277: return 70;                                  // Insert
        case 72: return 72;                                   // CapsLock
        case 306: return 55; case 305: return 56;            // Ctrl L/R
        case 308: return 53; case 307: return 54;            // Alt L/R
        case 304: return 51; case 303: return 52;            // Shift L/R
        case 310: return 57; case 309: return 58;            // Cmd L/R
        case ';': return 6;  case '=': return 14; case '-': return 13;
        case ',': return 7;  case '.': return 8;  case '/': return 9;
        case '[': return 11; case ']': return 12; case '\\': return 10;
        case '`': return 4;  case '\'': return 5;
        default: break;
    }
    return 0;
}

extern "C" void DmKbSetKey(int code, int down) {
    int idx = DmKeyIndex(code);
    if (idx <= 0) { static int n; if (n++ < 8) DmLog("isys: 键 %d 无映射", code); return; }
    if (down) gKbBits[idx >> 3] |= (uint8_t)(1u << (idx & 7));
    else      gKbBits[idx >> 3] &= (uint8_t)~(1u << (idx & 7));
    sKbDirty = 1;
}

static void QueueKeyboard(void) {
    if (!gKbDev) return;
    void *ev = NULL; int alloc = 2;
    void *a[3] = { gKbDev, &ev, &alloc };
    Invoke(&gFrom, NULL, a);
    if (!ev) return;
    // InputEvent.m_SizeInBytes @ +4; 键盘状态从 +0x18 开始写 85 字节.
    const uint32_t evSize = *(const uint32_t*)((uint8_t*)ev + 4);
    if (evSize < 0x18u + 85u) {
        static int n; if (n++ < 3) DmLog("isys: 键盘事件缓冲区过小 size=%u", evSize);
        return;
    }
    memcpy((uint8_t*)ev + 0x18, gKbBits, 85);
    void *v[1] = { &ev };
    if (gQueue.info) Invoke(&gQueue, NULL, v);
    sKbDirty = 0;
}

static void QueueMouse(void) {
    if (!gMouseDev) return;
    void *ev = NULL; int alloc = 2;
    void *a[3] = { gMouseDev, &ev, &alloc };
    Invoke(&gFrom, NULL, a);
    if (!ev) return;
    if (*(uint32_t*)((uint8_t*)ev + 0x14) != 0x4D4F5553u) { static int n; if (n++ < 3) DmLog("isys: 格式不符"); return; }
    // InputEvent.m_SizeInBytes @ +4; 鼠标状态写到 +0x34, 至少需要 0x38 字节.
    const uint32_t evSize = *(const uint32_t*)((uint8_t*)ev + 4);
    if (evSize < 0x38u) {
        static int n; if (n++ < 3) DmLog("isys: 鼠标事件缓冲区过小 size=%u", evSize);
        return;
    }
    memcpy((uint8_t*)ev + 0x18, &sPosX, 4);
    memcpy((uint8_t*)ev + 0x1C, &sPosY, 4);
    float dyInv = sDy;
    memcpy((uint8_t*)ev + 0x20, &sDx, 4);
    memcpy((uint8_t*)ev + 0x24, &dyInv, 4);
    memcpy((uint8_t*)ev + 0x28, &sScrollX, 4);
    memcpy((uint8_t*)ev + 0x2C, &sScrollY, 4);
    memcpy((uint8_t*)ev + 0x30, &sButtons, 2);
    uint16_t zero16 = 0;
    memcpy((uint8_t*)ev + 0x32, &zero16, 2);            // displayIndex
    memcpy((uint8_t*)ev + 0x34, &sClickCount, 2);       // clickCount
    double now = EngineInputTime();
    if (now > 0.0) memcpy((uint8_t*)ev + 0x0C, &now, 8);   // header time: 引擎时钟
    uint32_t eventId = 0;
    memcpy((uint8_t*)ev + 0x10, &eventId, 4);               // header eventId
    static int isStruct = -1;
    if (isStruct < 0) {
        const void *p0 = gIl2CppApi.method_get_param(gQueue.info, 0);
        char *tn = p0 ? gIl2CppApi.type_get_name((void*)p0) : NULL;
        isStruct = (tn && strstr(tn, "InputEventPtr")) ? 1 : 0;
        DmLog("isys: QueueEvent 参数=%s -> %s", tn ? tn : "?", isStruct ? "值" : "指针");
    }
    if (isStruct) { void *v[1] = { &ev }; Invoke(&gQueue, NULL, v); }
    else { void *v[1] = { ev }; Invoke(&gQueue, NULL, v); }
    sClickCount = 0;
    sDx = sDy = sScrollX = sScrollY = 0;
    sDirty = 0;
}

static void Pump(void);

// 与参考 releaseMouse 一致: 丢掉位移, 清按键, 如有按键则补发一次
extern "C" void DmReleaseMouse(void) {
    sDirty = (sButtons != 0);
    sDx = sDy = sScrollX = sScrollY = 0;
    sButtons = 0;
    if (gMouseDev) QueueMouse();
}

extern "C" void DmInputEndFrame(void);

static void Pump(void) {
    DmInputEndFrame();
    if (!gResolved) { Resolve(); return; }
    if (!gMouseDev) { CreateDevice(); return; }
    EnsureKeyboard();
    if (sDirty) QueueMouse();
    if (sKbDirty) QueueKeyboard();      // 与参考 flushMouse 一致: 只看 pending, 不要求 delta 非零
}

static UIWindow *DmKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.keyWindow) return ws.keyWindow;
    }
    return nil;
}

extern "C" void DmOnNSEvent(double dx, double dy) {
    static float sx = 0, sy = 0;
    if (sx == 0) {
        // Screen (像素) 通过 il2cpp; view (点) 通过 UIWindow
        int sw = 0, sh = 0;
        Il2CppMethod mw = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Screen", "get_width", 0, NULL);
        Il2CppMethod mh = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Screen", "get_height", 0, NULL);
        // int 返回值是装箱对象, 需要 unbox
        if (mw.info) { void *r = gIl2CppApi.runtime_invoke(mw.info, NULL, NULL, NULL);
            if (r && (uintptr_t)r > 0x100000000ull) { int *p = (int*)gIl2CppApi.object_unbox(r); if (p) sw = *p; }
            else sw = (int)(intptr_t)r; }
        if (mh.info) { void *r = gIl2CppApi.runtime_invoke(mh.info, NULL, NULL, NULL);
            if (r && (uintptr_t)r > 0x100000000ull) { int *p = (int*)gIl2CppApi.object_unbox(r); if (p) sh = *p; }
            else sh = (int)(intptr_t)r; }
        UIWindow *w = DmKeyWindow();
        CGRect vb = w ? w.rootViewController.view.bounds : UIScreen.mainScreen.bounds;
        CGFloat vw = vb.size.width > 0 ? vb.size.width : 1;
        CGFloat vh = vb.size.height > 0 ? vb.size.height : 1;
        if (sw <= 0) sw = (int)(vw * UIScreen.mainScreen.nativeScale);
        if (sh <= 0) sh = (int)(vh * UIScreen.mainScreen.nativeScale);
        sx = (float)sw / (float)vw;
        sy = (float)sh / (float)vh;
        DmLog("isys: NSEvent 缩放 screen=%dx%d view=%.0fx%.0f -> %.3f/%.3f", sw, sh, vw, vh, (double)sx, (double)sy);
    }
    sDx += (float)dx * sx;
    sDy -= (float)dy * sy;
    sDirty = 1;
}

extern "C" void DmOnNSEventButton(int button, int down, int clickCount) {
    if (button < 0 || button > 2) return;
    if (down) { sButtons |= (uint16_t)(1u << button); sClickCount = (uint16_t)(clickCount < 1 ? 1 : clickCount > 3 ? 3 : clickCount); }
    else { sButtons &= (uint16_t)~(1u << button); sClickCount = 0; }
    sDirty = 1;
    if (gMouseDev) QueueMouse();
    static int n; if (n++ < 8) DmLog("isys: 鼠标键 %d %s", button, down ? "down" : "up");
}
// 指针位置: px/py 为窗口内 0..1 的比例(左下原点), 换算成屏幕像素
extern "C" void DmOnNSEventPos(double px, double py) {
    static float sw = 0, sh = 0;
    if (sw == 0) {
        int w = 0, h = 0;
        Il2CppMethod mw = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Screen", "get_width", 0, NULL);
        Il2CppMethod mh = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Screen", "get_height", 0, NULL);
        if (mw.info) { void *r = gIl2CppApi.runtime_invoke(mw.info, NULL, NULL, NULL);
            if (r && (uintptr_t)r > 0x100000000ull) { int *p = (int*)gIl2CppApi.object_unbox(r); if (p) w = *p; } else w = (int)(intptr_t)r; }
        if (mh.info) { void *r = gIl2CppApi.runtime_invoke(mh.info, NULL, NULL, NULL);
            if (r && (uintptr_t)r > 0x100000000ull) { int *p = (int*)gIl2CppApi.object_unbox(r); if (p) h = *p; } else h = (int)(intptr_t)r; }
        if (w <= 0 || h <= 0) {
            // 引擎还没就绪: 用 UIScreen 的物理像素兜底(不写死 1920x1080)
            CGRect b = UIScreen.mainScreen.bounds;
            CGFloat ns = UIScreen.mainScreen.nativeScale > 0 ? UIScreen.mainScreen.nativeScale : 1.0;
            w = (int)(b.size.width * ns);
            h = (int)(b.size.height * ns);
            if (w <= 0 || h <= 0) return;      // 都拿不到就下次再试, 不锁死错误值
            DmLog("isys: 位置改用 UIScreen 兜底 %dx%d", w, h);
        }
        sw = (float)w; sh = (float)h;
        DmLog("isys: 位置用屏幕 %.0fx%.0f", (double)sw, (double)sh);
    }
    sPosX = (float)(px * sw);
    sPosY = (float)(py * sh);
    sDirty = 1;
}

extern "C" void DmOnNSEventScroll(double sx, double sy) {
    sScrollX += (float)sx; sScrollY += (float)sy; sDirty = 1;
    DmInputScroll((float)sx, (float)sy);          // 同时喂 legacy Input.mouseScrollDelta
    static int n; if (n++ < 5) DmLog("isys: 滚轮 sx=%.1f sy=%.1f", sx, sy);
}
@interface DmFrameHook : NSObject
- (void)frame:(CADisplayLink *)link;
@end
@implementation DmFrameHook
- (void)frame:(CADisplayLink *)link { (void)link; Pump(); }
@end

bool DmMouseBridgeInit(void) {
    static int started;
    if (started) return true;
    started = 1;
    static DmFrameHook *hook = nil;
    static CADisplayLink *link = nil;
    hook = [[DmFrameHook alloc] init];
    link = [CADisplayLink displayLinkWithTarget:hook selector:@selector(frame:)];
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    DmLog("isys: 帧回调泵已启动 (CADisplayLink)");
    return true;
}

// ===================== Events.mm =====================
// UnityView keyCommands / touches / pointer-lock swizzling (骨架)
#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>

extern "C" void DmOnNSEvent(double dx, double dy);
extern "C" void DmOnNSEventButton(int button, int down, int clickCount);
extern "C" void DmOnNSEventScroll(double sx, double sy);
extern "C" void DmOnNSEventPos(double px, double py);
extern "C" int DmHandleKeyEvent(unsigned short scancode, int type, unsigned long flags, int isRepeat);

static IMP gOrigKeyCommands = NULL;

static id DmKeyCommands(id self, SEL _cmd) {
    // 桌面模式: 提供一个基础按键命令集合
    NSMutableArray *cmds = [NSMutableArray array];
    id orig = gOrigKeyCommands ? ((id(*)(id,SEL))gOrigKeyCommands)(self, _cmd) : nil;
    if (orig) [cmds addObjectsFromArray:orig];
    return cmds;
}

static void SwizzleInstance(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { DmError("swizzle: %s 不存在", sel_getName(sel)); return; }
    if (origOut) *origOut = method_getImplementation(m);
    method_setImplementation(m, newImp);
}

static IMP gOrigSendEvent = NULL;
static int sTouchPassthrough;   // 本次左键按下已交给系统合成触摸, 抬起需配对放行
static void DmSendEvent(id self, SEL _cmd, id event) {
    int consumed = 0;
    BOOL inContent = NO;
    @try {
        // 参考实现的门控: 只有 app 激活且事件属于 keyWindow 才接管.
        // 前台判断走 il2cpp_Core, 与指针层保持一致.
        id app = ((id(*)(id,SEL))objc_msgSend)(NSClassFromString(@"NSApplication"), sel_registerName("sharedApplication"));
        id keyWin = ((id(*)(id,SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
        id evWin = ((id(*)(id,SEL))objc_msgSend)(event, sel_registerName("window"));
        if (!Il2CppPointerActive() || !keyWin || (evWin && evWin != keyWin)) {
            if (gOrigSendEvent) ((void(*)(id,SEL,id))gOrigSendEvent)(self, _cmd, event);
            return;
        }
        // 指针位置(窗口内比例, 左下原点).
        @try {
            id posWin = evWin ? evWin : keyWin;
            if (posWin) {
                CGPoint p = ((CGPoint(*)(id,SEL))objc_msgSend)(event, sel_registerName("locationInWindow"));
                id cv = ((id(*)(id,SEL))objc_msgSend)(posWin, sel_registerName("contentView"));
                CGRect b = cv ? ((CGRect(*)(id,SEL))objc_msgSend)(cv, sel_registerName("bounds"))
                              : ((CGRect(*)(id,SEL))objc_msgSend)(posWin, sel_registerName("frame"));
                if (b.size.width > 1 && b.size.height > 1) {
                    inContent = (p.x >= b.origin.x && p.x < b.origin.x + b.size.width &&
                                 p.y >= b.origin.y && p.y < b.origin.y + b.size.height);
                    double nx = (p.x - b.origin.x) / b.size.width;
                    double ny = (p.y - b.origin.y) / b.size.height;
                    if (nx < 0) nx = 0; if (nx > 1) nx = 1;
                    if (ny < 0) ny = 0; if (ny > 1) ny = 1;
                    DmOnNSEventPos(nx, ny);
                }
            }
        } @catch (NSException *e) { (void)e; }
        NSUInteger type = ((NSUInteger(*)(id,SEL))objc_msgSend)(event, sel_registerName("type"));
        // 标题栏/边框等窗口装饰上的鼠标按键: 不接管.
        if (!inContent && (type == 1 || type == 2 || type == 3 || type == 4 ||
                           type == 25 || type == 26)) {
            if (gOrigSendEvent) ((void(*)(id,SEL,id))gOrigSendEvent)(self, _cmd, event);
            return;
        }
        if (!inContent && (type == 5 || type == 6 || type == 7 || type == 8 || type == 22)) {
            if (gOrigSendEvent) ((void(*)(id,SEL,id))gOrigSendEvent)(self, _cmd, event);
            return;
        }
        if (type == 5 || type == 6 || type == 7 || type == 8) {          // moved / dragged
            double dx = ((double(*)(id,SEL))objc_msgSend)(event, sel_registerName("deltaX"));
            double dy = ((double(*)(id,SEL))objc_msgSend)(event, sel_registerName("deltaY"));
            if (dx != 0 || dy != 0) { if (!Il2CppPointerShouldSkipMove()) DmOnNSEvent(dx, dy); }
        } else if (type == 1 || type == 3 || type == 25) {               // down
            int b = (type == 1) ? 0 : (type == 3) ? 1 : 2;
            int cc = (int)((long(*)(id,SEL))objc_msgSend)(event, sel_registerName("clickCount"));
            // 指针未锁定时(UI 模式), 左键交给系统合成 UITouch: 公告网页等原生视图
            // 只认触摸, 收不到我们合成的虚拟鼠标事件. 其余按键/滚轮仍走虚拟设备.
            if (b == 0 && !Il2CppPointerIsLocked() && inContent) {
                sTouchPassthrough = 1;
                if (gOrigSendEvent) ((void(*)(id,SEL,id))gOrigSendEvent)(self, _cmd, event);
                return;
            }
            DmOnNSEventButton(b, 1, cc);
            consumed = 1;                                            // 不放行: 系统不再合成触摸
        } else if (type == 2 || type == 4 || type == 26) {               // up
            int b = (type == 2) ? 0 : (type == 4) ? 1 : 2;
            // 按下时放行过的左键, 抬起也一并放行, 否则系统触摸停在按下状态
            if (b == 0 && sTouchPassthrough) {
                sTouchPassthrough = 0;
                if (gOrigSendEvent) ((void(*)(id,SEL,id))gOrigSendEvent)(self, _cmd, event);
                return;
            }
            DmOnNSEventButton(b, 0, 0);
            consumed = 1;
        } else if (type == 22) {                                         // scrollWheel
            BOOL precise = ((BOOL(*)(id,SEL))objc_msgSend)(event, sel_registerName("hasPreciseScrollingDeltas"));
            double sx = ((double(*)(id,SEL))objc_msgSend)(event, sel_registerName("scrollingDeltaX"));
            double sy = ((double(*)(id,SEL))objc_msgSend)(event, sel_registerName("scrollingDeltaY"));
            double f = precise ? 3.0 : 120.0;
            if (sx || sy) { DmOnNSEventScroll(sx * f, sy * f); consumed = 1; }   // 与参考一致: 滚轮不给系统
        } else if (type == 10 || type == 11 || type == 12) {             // keyDown / keyUp / flagsChanged
            unsigned short kc = ((unsigned short(*)(id,SEL))objc_msgSend)(event, sel_registerName("keyCode"));
            unsigned long flags = ((unsigned long(*)(id,SEL))objc_msgSend)(event, sel_registerName("modifierFlags"));
            int repeat = (type == 10) ? (int)((BOOL(*)(id,SEL))objc_msgSend)(event, sel_registerName("isARepeat")) : 0;
            consumed = DmHandleKeyEvent(kc, (int)type, flags, repeat);
        }
    } @catch (NSException *e) { (void)e; }
    if (consumed) return;                                    // 参考实现: 捕获的按键返回 nil
    if (gOrigSendEvent) ((void(*)(id,SEL,id))gOrigSendEvent)(self, _cmd, event);
}

void DmInstallSwizzles(void) {
    Class uv = NSClassFromString(@"UnityView");
    if (!uv) { DmError("swizzle: UnityView 不存在"); return; }
    SwizzleInstance(uv, @selector(keyCommands), (IMP)DmKeyCommands, &gOrigKeyCommands);
    Il2CppTextInputObserve();     // 记录文本框焦点: 打字时按键要交还 AppKit
    Class app = NSClassFromString(@"NSApplication");
    if (app) SwizzleInstance(app, sel_registerName("sendEvent:"), (IMP)DmSendEvent, &gOrigSendEvent);
    DmLog("swizzle: NSApplication sendEvent 已接管");
    DmLog("swizzle: UnityView 已接管");
}

// ===================== Pointer.mm =====================
// ZZZ 指针策略: 具体锁定/显示/居中/失焦/回焦全部由 il2cpp_Core 的
// Il2CppPointer* 统一处理; 这里只提供 ZZZ 的“是否想锁”和焦点回调.

extern "C" int DmPointerWants(void);
extern "C" int DmQueryEngineCursor(void);

static void ZzzPointerLost(void) {
    DmReleaseMouse();                 // 清掉注入的按键/位移
}

void DmInstallFocusObservers(void) {
    // 回焦无需额外处理: 光标状态由通用 Cursor 层按游戏设置的 setter 值维护.
    Il2CppPointerInstall(DmPointerWants, ZzzPointerLost, NULL);
}

// ===================== 输入入口 =====================
void DmZzzInputStart(void) {
    DmInstallSwizzles();
    DmInstallFocusObservers();
    DmInputInit();
    DmMouseBridgeInit();
}
