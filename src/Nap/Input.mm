//
//   - InputSystem 虚拟 FastKeyboard / FastMouse (StateEvent + QueueEvent)
//   - Input.GetAxis/GetAxisRaw -> 键盘轴 (Horizontal/Vertical)
//   - Input.get_mouseScrollDelta hook -> legacy mouseScrollDelta
//   - Cursor.* 只更新可见/锁定状态; 锁定/显示/失焦/回焦由 il2cpp_Core 统一处理
//   - NSEvent 本地监视器: 移动/按键/滚轮/修饰键
//
#include "runtime.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#include <dispatch/dispatch.h>
#include <string.h>


extern Il2CppImage gIl2CppFw;   // UnityFramework 镜像, icall 槽位在本镜像内

static Il2CppImage gInImg;
static uint8_t gHeld[512];

static float gDx, gDy, gPosX, gPosY, gScrollX, gScrollY;
static int gSW, gSH;
static float gScaleX = 1.f, gScaleY = 1.f;
static int gScaleReady;
static uint8_t gSwallowedBtn[8];

static int Hook(void *klass, const char *name, int argc, void *repl, void **origOut) {
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, name, argc, NULL, &m) || !m.info) {
        DmLog("zzzin: 未找到 %s", name);
        return 0;
    }
    char icall[160] = "";
    void **slot = Il2CppFindIcallSlot(&gIl2CppFw, m.info, icall, sizeof icall);
    if (!slot) { DmLog("zzzin: hook %-22s 找不到 icall 槽位", name); return 0; }
    void* orig = *slot;
    if (!Il2CppInstallIcallHook(slot, repl, NULL)) { DmError("zzzin: hook %s 失败", name); return 0; }
    if (origOut) *origOut = orig;
    DmLog("zzzin: hook %-22s icall slot=%p orig=%p (%s)", name, (void*)slot, orig, icall[0] ? icall : "?");
    return 1;
}

// il2cpp String: length @+0x10, UTF16 chars @+0x14
static const char *StrChars(void *s, char *buf, size_t n) {
    if (!s || !buf || n < 2) return NULL;
    const int32_t len = *(int32_t *)((uintptr_t)s + 0x10);
    if (len < 0 || len > 200) return NULL;
    const uint16_t *c = (const uint16_t *)((uintptr_t)s + 0x14);
    const size_t k = (size_t)len < n - 1 ? (size_t)len : n - 1;
    for (size_t i = 0; i < k; i++) buf[i] = (char)(c[i] & 0xFF);
    buf[k] = 0;
    return buf;
}

// ---------------- InputSystem 虚拟设备 ----------------
// 绝区零走 InputSystem: 键鼠状态通过 StateEvent 投递给虚拟 FastKeyboard / FastMouse.
static void *gClsIS, *gClsSE, *gMouseDev, *gKbDev;
static uint8_t gKbBits[96];              // InputSystem 键盘状态位图
static int gTries, gKbTries;
static volatile int sDirty;
static uint16_t sButtons, sBtnDown, sBtnUp, sClickCount;

static Il2CppMethod gAdd3, gFrom, gQueue;

static void *Invoke(Il2CppMethod *m, void *obj, void **args) {
    if (!m || !m->info) return NULL;
    void *exc = NULL;
    void *r = gIl2CppApi.runtime_invoke(m->info, obj, args, &exc);
    if (exc) { static int n; if (n++ < 3) DmLog("isys: invoke 异常"); }
    return r;
}

// 输入栈就绪标志: 只在 ReapplyKeys 里探测, 其余入口直接读它.
static int gInputReady;
static Il2CppMethod gProbeDevices;

// 探测输入栈是否可用. 分两步, 都成功后置 gInputReady:
//   1. il2cpp 自身起来了   —— Screen.get_width 能拿到正数(没起来时任何 il2cpp 调用都可能崩)
//   2. InputSystem 起来了  —— devices 非 null(未建立时是 null, 建立后即使是空集合也非 null)
static int ProbeInputReady(void) {
    if (gInputReady) return 1;
    static double gateStart;
    const double now = CACurrentMediaTime();
    if (gateStart == 0.0) { gateStart = now; return 0; }
    // 启动后至少等 3 秒再碰 il2cpp; 之后每 200ms 试一次, 避免每帧 runtime_invoke.
    if (now - gateStart < 3.0) return 0;
    static double nextTry;
    if (now < nextTry) return 0;
    nextTry = now + 0.2;

    // 第 1 步: il2cpp 就绪?
    static int domainUp;
    if (!domainUp) {
        Il2CppMethod mw = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Screen", "get_width", 0, NULL);
        if (!mw.info) return 0;
        void *exc = NULL;
        void *box = gIl2CppApi.runtime_invoke(mw.info, NULL, NULL, &exc);
        if (!box || exc || !gIl2CppApi.object_unbox) return 0;
        const int w = *(int *)gIl2CppApi.object_unbox(box);
        if (w <= 0) return 0;
        domainUp = 1;
        DmLog("isys: il2cpp 已就绪 (Screen.width=%d)", w);
    }

    // 第 2 步: InputSystem 就绪? 顺带把它要用的三个方法解析好.
    static const char *kAsm[] = { "Unity.InputSystem.dll", "UnityEngine.InputSystem.dll" };
    if (!gClsIS) {
        for (int i = 0; i < 2 && !gClsIS; i++)
            gClsIS = Il2CppClass(kAsm[i], "UnityEngine.InputSystem", "InputSystem");
        if (!gClsIS) return 0;
        const char *s3[] = { "System.String", "System.String", "System.String" };
        Il2CppFindMethod(gClsIS, "AddDevice", 3, s3, &gAdd3);
        Il2CppFindMethod(gClsIS, "QueueEvent", 1, NULL, &gQueue);
        Il2CppFindMethod(gClsIS, "get_devices", 0, NULL, &gProbeDevices);
        for (int i = 0; i < 2 && !gClsSE; i++)
            gClsSE = Il2CppClass(kAsm[i], "UnityEngine.InputSystem.LowLevel", "StateEvent");
        if (gClsSE) Il2CppFindMethod(gClsSE, "From", 3, NULL, &gFrom);
        DmLog("isys: Add3=%p From=%p Queue=%p", gAdd3.info, gFrom.info, gQueue.info);
        if (!gAdd3.info || !gFrom.info || !gQueue.info) return 0;
    }
    if (!gProbeDevices.info) {
        DmLog("isys: InputSystem.devices 不可用, 跳过就绪检查");
        gInputReady = 1;
        return 1;
    }
    void *exc = NULL;
    void *devices = gIl2CppApi.runtime_invoke(gProbeDevices.info, NULL, NULL, &exc);
    if (!devices || exc) return 0;
    gInputReady = 1;
    DmLog("isys: InputSystem 已就绪");
    return 1;
}


static void CreateMouse(void);

static void EnsureMouse(void) {
    if (gMouseDev) return;
    if (!gInputReady) return;
    CreateMouse();
}

static void CreateMouse(void) {
    if (gMouseDev || !gInputReady) return;
    if (gTries > 20) return;
    gTries++;
    void *a3[3] = { gIl2CppApi.string_new("Mouse"),
                    gIl2CppApi.string_new("NapDesktopMouse"),
                    gIl2CppApi.string_new("") };
    void *dev = Invoke(&gAdd3, NULL, a3);
    if (!dev) { if (gTries % 5 == 0) DmLog("isys: AddDevice Mouse 第 %d 次为空", gTries); return; }
    void *k = gIl2CppApi.object_get_class(dev);
    char *tn = k ? gIl2CppApi.type_get_name(gIl2CppApi.class_get_type(k)) : NULL;
    DmLog("isys: AddDevice Mouse -> %p type=%s", dev, tn ? tn : "?");
    if (!tn || !strstr(tn, "Mouse")) return;
    gMouseDev = dev;
    DmLog("isys: 虚拟鼠标就绪 %p", dev);
}

// KeyCode -> InputSystem Key 索引
static int DmKeyIndex(int kc) {
    if (kc >= 'a' && kc <= 'z') return 15 + (kc - 'a');
    if (kc >= 'A' && kc <= 'Z') return 15 + (kc - 'A');
    if (kc >= '1' && kc <= '9') return 41 + (kc - '1');
    if (kc == '0') return 50;
    if (kc >= 282 && kc <= 293) return 94 + (kc - 282);
    if (kc >= 256 && kc <= 265) return 84 + (kc - 256);
    switch (kc) {
        case 32: return 1;   case 13: return 2;   case 9:  return 3;
        case 8:  return 65;  case 27: return 60;  case 127: return 71;
        case 276: return 61; case 275: return 62; case 273: return 63; case 274: return 64;
        case 280: return 67; case 281: return 66; case 278: return 68; case 279: return 69;
        case 277: return 70; case 72: return 72;
        case 306: return 55; case 305: return 56;
        case 308: return 53; case 307: return 54;
        case 304: return 51; case 303: return 52;
        case 310: return 57; case 309: return 58;
        case ';': return 6;  case '=': return 14; case '-': return 13;
        case ',': return 7;  case '.': return 8;  case '/': return 9;
        case '[': return 11; case ']': return 12; case '\\': return 10;
        case '`': return 4;  case 39: return 5;
        default: break;
    }
    return 0;
}

static void QueueKeyboard(void) {
    if (!gKbDev || !gFrom.info || !gQueue.info) return;
    void *ev = NULL; int alloc = 2;
    void *a[3] = { gKbDev, &ev, &alloc };
    Invoke(&gFrom, NULL, a);
    if (!ev) return;
    const uint32_t evSize = *(const uint32_t *)((uint8_t *)ev + 4);
    if (evSize < 0x18u + 85u) {
        static int n; if (n++ < 3) DmLog("isys: 键盘事件缓冲区过小 size=%u", evSize);
        return;
    }
    memcpy((uint8_t *)ev + 0x18, gKbBits, 85);
    void *v[1] = { &ev };
    Invoke(&gQueue, NULL, v);
}

static void EnsureKeyboard(void) {
    if (gKbDev) return;
    if (!gInputReady) return;
    if (gKbTries >= 20) return;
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

// 投递鼠标状态: FastMouse 布局 (InputState 之后依次是 position/delta/scroll/buttons/clickCount)
// ---------------- legacy Input 回调 ----------------
// 绝区零主体走 InputSystem, 但部分 UI(列表/地图缩放)读的是 legacy Input.
typedef struct { float x, y; } ZzVec2;
typedef struct { float x, y, z; } ZzVec3;

// 每个被 hook 的方法各存一份原实现, 未命中的轴/调用转发回原函数.
static float (*orig_getAxis)(void *);
static float (*orig_getAxisRaw)(void *);
static void (*orig_getMousePresent)(void);
static void (*orig_getMousePosition)(ZzVec3 *);
static void (*orig_getMouseScrollDelta)(ZzVec2 *);
static bool (*orig_getMouseButton)(int32_t);
static bool (*orig_getMouseButtonDown)(int32_t);
static bool (*orig_getMouseButtonUp)(int32_t);

// raw=1 表示 GetAxisRaw: 键盘轴取符号, 鼠标位移/滚轮按原始值返回.
static float AxisValueEx(void *nameObj, int raw) {
    char nm[64];
    if (StrChars(nameObj, nm, sizeof nm)) {
        if (!strcmp(nm, "Horizontal")) {
            const float v = (float)(gHeld['d'] - gHeld['a']);
            return raw ? (v > 0 ? 1.f : v < 0 ? -1.f : 0.f) : v;
        }
        if (!strcmp(nm, "Vertical")) {
            const float v = (float)(gHeld['w'] - gHeld['s']);
            return raw ? (v > 0 ? 1.f : v < 0 ? -1.f : 0.f) : v;
        }
    }
    // 未命中的轴转发回原实现.
    if (raw) return orig_getAxisRaw ? orig_getAxisRaw(nameObj) : 0.f;
    return orig_getAxis ? orig_getAxis(nameObj) : 0.f;
}

static float AxisValue(void *nameObj)    { return AxisValueEx(nameObj, 0); }

static float AxisValueRaw(void *nameObj) { return AxisValueEx(nameObj, 1); }

static bool MousePreRef(void) { return true; }

static void MousePosRef(ZzVec3 *out) {
    if (out) { out->x = gPosX; out->y = gPosY; out->z = 0.f; }
}

static void MouseScrollRef(ZzVec2 *out) {
    if (!out) return;
    out->x = gScrollX; out->y = gScrollY;
    gScrollX = gScrollY = 0;
}

static bool MouseButtonValue(int32_t button) {
    if (button < 0 || button > 4) return orig_getMouseButton ? orig_getMouseButton(button) : false;
    if ((sButtons >> button) & 1) return true;
    return orig_getMouseButton ? orig_getMouseButton(button) : false;
}

static bool MouseButtonDownValue(int32_t button) {
    if (button < 0 || button > 4) return orig_getMouseButtonDown ? orig_getMouseButtonDown(button) : false;
    const uint16_t bit = (uint16_t)(1u << button);
    if (sBtnDown & bit) { sBtnDown &= (uint16_t)~bit; return true; }
    return orig_getMouseButtonDown ? orig_getMouseButtonDown(button) : false;
}

static bool MouseButtonUpValue(int32_t button) {
    if (button < 0 || button > 4) return orig_getMouseButtonUp ? orig_getMouseButtonUp(button) : false;
    const uint16_t bit = (uint16_t)(1u << button);
    if (sBtnUp & bit) { sBtnUp &= (uint16_t)~bit; return true; }
    return orig_getMouseButtonUp ? orig_getMouseButtonUp(button) : false;
}

static void QueueMouse(void) {
    if (!gMouseDev || !gFrom.info || !gQueue.info) return;
    void *ev = NULL; int alloc = 2;
    void *a[3] = { gMouseDev, &ev, &alloc };
    Invoke(&gFrom, NULL, a);
    if (!ev) return;
    if (*(uint32_t *)((uint8_t *)ev + 0x14) != 0x4D4F5553u) {   // 'MOUS'
        static int n; if (n++ < 3) DmLog("isys: 格式不符");
        return;
    }
    const uint32_t evSize = *(const uint32_t *)((uint8_t *)ev + 4);
    if (evSize < 0x38u) {
        static int n; if (n++ < 3) DmLog("isys: 鼠标事件缓冲区过小 size=%u", evSize);
        return;
    }
    memcpy((uint8_t *)ev + 0x18, &gPosX, 4);
    memcpy((uint8_t *)ev + 0x1C, &gPosY, 4);
    float dyInv = gDy;
    memcpy((uint8_t *)ev + 0x20, &gDx, 4);
    memcpy((uint8_t *)ev + 0x24, &dyInv, 4);
    memcpy((uint8_t *)ev + 0x28, &gScrollX, 4);
    memcpy((uint8_t *)ev + 0x2C, &gScrollY, 4);
    memcpy((uint8_t *)ev + 0x30, &sButtons, 2);
    uint16_t zero16 = 0;
    memcpy((uint8_t *)ev + 0x32, &zero16, 2);
    memcpy((uint8_t *)ev + 0x34, &sClickCount, 2);
    static int isStruct = -1;
    if (isStruct < 0) {
        const void *p0 = gIl2CppApi.method_get_param(gQueue.info, 0);
        char *tn = p0 ? gIl2CppApi.type_get_name((void *)p0) : NULL;
        isStruct = (tn && strstr(tn, "InputEventPtr")) ? 1 : 0;
        DmLog("isys: QueueEvent 参数=%s -> %s", tn ? tn : "?", isStruct ? "值" : "指针");
    }
    if (isStruct) { void *v[1] = { &ev }; Invoke(&gQueue, NULL, v); }
    else { void *v[1] = { ev }; Invoke(&gQueue, NULL, v); }
    sClickCount = 0;
    gDx = gDy = gScrollX = gScrollY = 0;
    sDirty = 0;
}

// 鼠标按键: 0=左 1=右 2=中, 写 FastMouse 的 buttons 位并投递
static void SendMouseButton(int btn, bool down) {
    if (btn < 0 || btn > 4) return;
    if (!gInputReady) return;
    EnsureMouse();
    const uint16_t bit = (uint16_t)(1u << btn);
    if (down) {
        if (!(sButtons & bit)) sBtnDown |= bit;
        sButtons |= bit;
    } else {
        if (sButtons & bit) sBtnUp |= bit;
        sButtons &= (uint16_t)~bit;
    }
    sDirty = 1;
    if (gMouseDev) QueueMouse();
}

// 写键状态到 InputSystem 键盘位图并投递
static void WriteKeyState(int key, bool pressed) {
    if (!gInputReady) return;
    const int idx = DmKeyIndex(key);
    if (idx <= 0) { static int n; if (n++ < 8) DmLog("isys: 键 %d 无映射", key); return; }
    if (pressed) gKbBits[idx >> 3] |= (uint8_t)(1u << (idx & 7));
    else         gKbBits[idx >> 3] &= (uint8_t)~(1u << (idx & 7));
}

static void SendKey(int code, bool down) {
    if (code < 0 || code >= 512) return;
    gHeld[code] = down ? 1 : 0;
    if (!gInputReady) return;
    WriteKeyState(code, down);
    EnsureKeyboard();
    if (gKbDev) QueueKeyboard();
}

static void ReleaseAllKeys(void) {
    int any = 0;
    for (int k = 0; k < 512; k++) {
        if (gHeld[k]) { gHeld[k] = 0; if (gInputReady) { WriteKeyState(k, false); any = 1; } }
    }
    if (any && gKbDev) QueueKeyboard();
}

static int GcPointerWants(void) {
    return Il2CppCursorWantsLock();
}
static void GcPointerLost(void) {
    ReleaseAllKeys();
    memset(gSwallowedBtn, 0, sizeof gSwallowedBtn);
    gDx = gDy = 0;
}
static void GcPointerGained(void) {
    gDx = gDy = 0;
    memset(gSwallowedBtn, 0, sizeof gSwallowedBtn);
    // Do not refresh from the engine here: its value can lag behind what the game
    // set through Cursor.set_visible/set_lockState and would undo the lock.
    if (GcPointerWants() && gSW > 0 && gSH > 0) {
        gPosX = (float)(gSW / 2);
        gPosY = (float)(gSH / 2);
    }
}
// 通用 Cursor 层每次同步后调用: 锁定时把 legacy 鼠标位置停在屏幕中心
static void ZzzAfterCursorSync(void) {
    if (Il2CppPointerIsLocked() && gSW > 0 && gSH > 0) {
        gPosX = (float)(gSW / 2);
        gPosY = (float)(gSH / 2);
    }
}

static const unsigned long kCommandHeld = 1ul << 20;
static const unsigned long kOptionHeld  = 1ul << 19;
static const unsigned long kCapsHeld    = 1ul << 16;

// 左右修饰键分开, Option 特判, 不发 Command(GUI 键交给系统), CapsLock 单独发.
static void ApplyModifierFlags(unsigned long flags) {
    struct { unsigned long side; int code; } mods[] = {
        { 0x02, 304 },   // LeftShift
        { 0x04, 303 },   // RightShift
        { 0x20, 308 },   // LeftAlt
        { 0x40, 307 },   // RightAlt
        { 0x01, 306 },   // LeftControl
        { 0x2000, 305 }, // RightControl
    };
    for (unsigned i = 0; i < sizeof mods / sizeof mods[0]; i++) {
        bool pressed = (flags & mods[i].side) != 0;
        if ((mods[i].code == 308 || mods[i].code == 307) && (flags & kOptionHeld) &&
            !(flags & (0x20 | 0x40))) pressed = true;
        if (gHeld[mods[i].code] != (pressed ? 1 : 0)) SendKey(mods[i].code, pressed);
    }
    const bool caps = (flags & kCapsHeld) != 0;
    if (gHeld[301] != (caps ? 1 : 0)) SendKey(301, caps);
}

static BOOL AppActive(void) {
    return Il2CppPointerActive() ? YES : NO;   // 前台判断统一由 il2cpp_Core 提供
}

static BOOL ActiveWindow(void) {
    if (!AppActive()) return NO;
    Class appc = NSClassFromString(@"NSApplication");
    id app = appc ? ((id(*)(id, SEL))objc_msgSend)(appc, sel_registerName("sharedApplication")) : nil;
    // A window obtained from -keyWindow is by definition the key window, so there is
    // no point asking it -(isKeyWindow).
    return app && ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow")) != nil;
}

static void UpdatePosFromCursor(void);
static void UpdateGameCursor(void);

static void ReapplyKeys(void) {
    // 虚拟设备在游戏就绪后主动创建, 不等第一次按键.
    // 必须先等输入栈真正就绪: AddDevice 内部会访问未初始化的静态管理器.
    if (!ProbeInputReady()) return;
    EnsureMouse();
    EnsureKeyboard();
    UpdateGameCursor();

    // 不做 CGEventSourceKeyState 物理校验, 键保持到 keyUp/失焦.
    // 定时器只负责: 失焦时清空状态, 指针未锁定时刷新鼠标位置并投递.
    // 只有 app 真的退到后台才清键(失焦兜底); 窗口暂时不是 key 不代表不能输入,
    // 否则按住的方向键会被这个 16ms 定时器反复清掉.
    if (!AppActive()) {
        memset(gKbBits, 0, sizeof gKbBits);
        memset(gHeld, 0, sizeof gHeld);
        if (gKbDev) QueueKeyboard();
        gDx = gDy = 0;
        return;
    }
    // 指针未锁定时主动刷新位置: 鼠标静止就没有 NSEvent, 光靠事件会把位置停在旧值,
    // 游戏那边(轮盘等 UI)会因为收不到新 position 而丢掉高亮.
    if (!Il2CppPointerIsLocked()) UpdatePosFromCursor();
    // 鼠标位置/按键/滚轮: 累积后每帧投递一次.
    if (sDirty && gMouseDev) QueueMouse();
    // 引擎可能每帧重置状态, 每 16ms 重新写回按住键并重投递.
    int any = 0;
    for (int k = 0; k < 512; k++) if (gHeld[k]) { WriteKeyState(k, true); any = 1; }
    if (any && gKbDev) QueueKeyboard();
}

// macOS 虚拟键码 -> Unity KeyCode (kMacKeys[128], 含小键盘/F13-F16)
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
static int MacKeyToUnity(unsigned short c) {
    return c < 128 ? (int)kMacKeys[c] : 0;
}

static BOOL EvBool(id ev, NSString *sel) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(ev, NSSelectorFromString(sel));
}
static double EvDouble(id ev, NSString *sel) {
    return ((double (*)(id, SEL))objc_msgSend)(ev, NSSelectorFromString(sel));
}
static unsigned long EvULong(id ev, NSString *sel) {
    return ((unsigned long (*)(id, SEL))objc_msgSend)(ev, NSSelectorFromString(sel));
}
static unsigned short EvUShort(id ev, NSString *sel) {
    return ((unsigned short (*)(id, SEL))objc_msgSend)(ev, NSSelectorFromString(sel));
}

static void ResolveScreenSize(void);

// 不用已废弃的 UIApplication.keyWindow; 从当前 UIWindowScene 取 key window.
static UIWindow *GcKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.keyWindow) return ws.keyWindow;
    }
    return nil;
}

static void ResolveMouseScale(void) {
    if (gScaleReady) return;
    if (gSW <= 0 || gSH <= 0) ResolveScreenSize();
    CGFloat vw = 0, vh = 0;
    UIWindow *w = GcKeyWindow();
    CGRect vb = w ? w.rootViewController.view.bounds : UIScreen.mainScreen.bounds;
    vw = vb.size.width > 0 ? vb.size.width : 0;
    vh = vb.size.height > 0 ? vb.size.height : 0;
    if (vw <= 0 || vh <= 0) return;
    const CGFloat ns = UIScreen.mainScreen.nativeScale > 0 ? UIScreen.mainScreen.nativeScale : 1.0;
    if (gSW <= 0) gSW = (int)(vw * ns);
    if (gSH <= 0) gSH = (int)(vh * ns);
    if (gSW <= 0 || gSH <= 0) return;
    gScaleX = (float)gSW / (float)vw;
    gScaleY = (float)gSH / (float)vh;
    gScaleReady = 1;
    DmLog("zzzin: NSEvent 缩放 screen=%dx%d view=%.0fx%.0f -> %.3f/%.3f",
          gSW, gSH, (double)vw, (double)vh, (double)gScaleX, (double)gScaleY);
}

// 当前 key window (没有则 mainWindow).
static id KeyWindow(void) {
    Class appc = NSClassFromString(@"NSApplication");
    id app = appc ? ((id(*)(id, SEL))objc_msgSend)(appc, sel_registerName("sharedApplication")) : nil;
    if (!app) return nil;
    id win = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
    if (!win) win = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("mainWindow"));
    return win;
}

// key window 的内容区域 (AppKit 坐标, 原点左下). 找不到时返回空 rect.
static CGRect KeyWindowContent(void) {
    id win = KeyWindow();
    if (!win) return CGRectZero;
    const CGRect frame = ((CGRect(*)(id, SEL))objc_msgSend)(win, sel_registerName("frame"));
    CGRect content = frame;
    SEL clr = NSSelectorFromString(@"contentLayoutRect");
    if ([win respondsToSelector:clr]) {
        const CGRect cr = ((CGRect(*)(id, SEL))objc_msgSend)(win, clr);
        if (cr.size.width > 1 && cr.size.height > 1) {
            content.origin.x = frame.origin.x + cr.origin.x;
            content.origin.y = frame.origin.y + cr.origin.y;
            content.size = cr.size;
        }
    }
    if (content.size.width < 1 || content.size.height < 1) return CGRectZero;
    return content;
}

static void UpdatePosFromCursor(void) {
    static int dbg;
    if (gSW <= 0 || gSH <= 0) { if (dbg++ < 1) DmLog("zzzin: screen size unknown"); return; }
    CGEventRef e = CGEventCreate(NULL);
    if (!e) return;
    const CGPoint cgp = CGEventGetLocation(e);
    CFRelease(e);

    const CGRect content = KeyWindowContent();
    if (CGRectIsEmpty(content)) return;

    const CGRect mainB = CGDisplayBounds(CGMainDisplayID());
    const CGFloat screenH = mainB.size.height;
    const CGFloat cursorX = cgp.x;
    const CGFloat cursorYFromBottom = screenH - cgp.y;
    const CGFloat relX = cursorX - content.origin.x;
    const CGFloat relYFromBottom = cursorYFromBottom - content.origin.y;

    // Clamp to the content area instead of snapping to the centre: while the
    // pointer is locked Core already warps it into the window, so an out-of-range
    // sample means the game is in pointer-visible (UI) mode and the cursor simply
    // left the window. Centring there made the game think the pointer sat in the
    // middle of the screen, lighting up whatever widget lives there.
    float px = (float)(relX * (CGFloat)gSW / content.size.width);
    float py = (float)(relYFromBottom * (CGFloat)gSH / content.size.height);
    if (px < 0) px = 0; if (px > (float)(gSW - 1)) px = (float)(gSW - 1);
    if (py < 0) py = 0; if (py > (float)(gSH - 1)) py = (float)(gSH - 1);
    gPosX = px;
    gPosY = py;
    sDirty = 1; // 位置变了要投递给虚拟鼠标
}

static void InstallInputSource(void) {
    static int installed;
    if (installed) return;
    installed = 1;
    Class nseCls = NSClassFromString(@"NSEvent");
    SEL addSel = NSSelectorFromString(@"addLocalMonitorForEventsMatchingMask:handler:");
    if (!nseCls || ![nseCls respondsToSelector:addSel]) {
        DmLog("zzzin: 无 NSEvent monitor");
        return;
    }

    id (^blk)(id) = ^id(id ev) {
        if (!ActiveWindow()) { gDx = gDy = 0; return ev; }
        @try {
            const long t = ((long(*)(id, SEL))objc_msgSend)(ev, NSSelectorFromString(@"type"));
            switch (t) {
                // 鼠标按键: 只有指针锁定(3D 场景)才注入虚拟鼠标; 未锁定(UI)时
                // 直接放行, 让系统合成 UITouch, 否则同一次点击会同时走两条通道.
                case 1: case 2: {
                    if (!Il2CppPointerIsLocked()) { UpdatePosFromCursor(); break; }
                    const BOOL down = (t == 1);
                    SendMouseButton(0, down != 0);
                    if (down) { gSwallowedBtn[0] = 1; return nil; }
                    // 只有"按下被吞过"才吞抬起; 否则系统会收不到抬起, 触摸卡在按下
                    if (gSwallowedBtn[0]) { gSwallowedBtn[0] = 0; return nil; }
                    break;
                }
                case 3: case 4: {
                    if (t == 3) {
                        SendMouseButton(1, true);
                        gSwallowedBtn[1] = 1;
                        return nil;
                    }
                    SendMouseButton(1, false);
                    if (gSwallowedBtn[1]) { gSwallowedBtn[1] = 0; return nil; }
                    return nil;
                }
                case 25: case 26: {
                    if (t == 25) {
                        SendMouseButton(2, true);
                        gSwallowedBtn[2] = 1;
                        return nil;
                    }
                    SendMouseButton(2, false);
                    if (gSwallowedBtn[2]) { gSwallowedBtn[2] = 0; return nil; }
                    return nil;
                }
                case 22: {
                    // 与旧版一致: 精确滚动 x3, 普通滚轮 x120.
                    const BOOL precise = EvBool(ev, @"hasPreciseScrollingDeltas");
                    const double f = precise ? 3.0 : 120.0;
                    const float sx = (float)(EvDouble(ev, @"scrollingDeltaX") * f);
                    const float sy = (float)(EvDouble(ev, @"scrollingDeltaY") * f);
                    gScrollX += sx;
                    gScrollY += sy;
                    sDirty = 1;
                    if (gMouseDev) QueueMouse();
                    return nil;
                }
                case 5: case 6: case 7: case 8: {
                    if (Il2CppPointerShouldSkipMove()) {
                        gDx = gDy = 0;
                        if (!Il2CppPointerIsLocked()) UpdatePosFromCursor();
                        break;
                    }
                    const double dx = EvDouble(ev, @"deltaX");
                    const double dy = EvDouble(ev, @"deltaY");
                    if (!Il2CppPointerIsLocked()) UpdatePosFromCursor();
                    if (Il2CppPointerIsLocked()) {
                        if (!gScaleReady) ResolveMouseScale();
                        gDx = (float)(dx * gScaleX);
                        gDy = (float)(-dy * gScaleY);
                        sDirty = 1;
                        if (gMouseDev) QueueMouse();
                    } else {
                        gDx = gDy = 0;
                    }
                    break;
                }
                case 10: case 11: {
                    // UnideskInput UnityView_keyCommands 的做法: 文本输入期间不接管键盘,
                    // 否则输入框(聊天/改名)打不进去。
                    if (Il2CppTextInputFocused()) return ev;
                    const unsigned short kc = EvUShort(ev, @"keyCode");
                    const unsigned long flags = EvULong(ev, @"modifierFlags");
                    const BOOL cmd = (flags & kCommandHeld) != 0;
                    const int code = MacKeyToUnity(kc);
                    if (!code) return ev;                       // 未映射: 放行
                    if ((unsigned)code >= sizeof gHeld) return ev;  // 超出位图范围(F17+等): 不接管, 也不越界读 gHeld
                    if (code == 309 || code == 310) return ev;  // GUI 键交给系统
                    if (t == 10 && cmd) return ev;              // Cmd+键: 交给 macOS
                    if (t == 10 && EvBool(ev, @"isARepeat")) return nil; // 重复键吞掉
                    const bool down = (t == 10);
                    if (gHeld[code] != (down ? 1 : 0)) SendKey(code, down);
                    return cmd ? ev : nil;                      // 非 Cmd 吞掉
                }
                case 12: {
                    ApplyModifierFlags(EvULong(ev, @"modifierFlags"));
                    return ev;                                  // flagsChanged 放行
                }
                default: break;
            }
        } @catch (NSException *e) { (void)e; }
        return ev;
    };
    // 本地监视器: 返回 nil 即吞掉事件, 返回 ev 则继续派发.
    const NSUInteger mask = (1u << 1) | (1u << 2) | (1u << 3) | (1u << 4) |
                            (1u << 25) | (1u << 26) | (1u << 5) | (1u << 6) |
                            (1u << 7) | (1u << 22) | (1u << 10) | (1u << 11) | (1u << 12);
    id mon = ((id(*)(id, SEL, NSUInteger, id))objc_msgSend)((id)nseCls, addSel, mask, blk);
    DmLog("zzzin: NSEvent monitor %s", mon ? "已安装" : "安装失败");
}

constexpr unsigned char ZzzCursorPNG[] = {
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x40,
  0x08, 0x06, 0x00, 0x00, 0x00, 0xaa, 0x69, 0x71, 0xde, 0x00, 0x00, 0x00,
  0x09, 0x70, 0x48, 0x59, 0x73, 0x00, 0x00, 0x0e, 0xc4, 0x00, 0x00, 0x0e,
  0xc4, 0x01, 0x95, 0x2b, 0x0e, 0x1b, 0x00, 0x00, 0x07, 0x65, 0x49, 0x44,
  0x41, 0x54, 0x78, 0x9c, 0xed, 0x5a, 0x5d, 0x4c, 0x14, 0x57, 0x14, 0xfe,
  0x96, 0x9f, 0x65, 0x97, 0x15, 0xdc, 0x15, 0x1f, 0x24, 0x9a, 0x06, 0x52,
  0x7d, 0xc0, 0x10, 0x2c, 0xbe, 0xf8, 0xd0, 0x97, 0x26, 0x0d, 0x0d, 0xd2,
  0x87, 0xd2, 0xf8, 0x13, 0x15, 0x34, 0x50, 0x6d, 0x93, 0x56, 0xc4, 0x68,
  0x8c, 0x24, 0xb6, 0xef, 0xa6, 0x89, 0x69, 0x53, 0xa8, 0xf5, 0xc1, 0x6a,
  0x49, 0x51, 0x43, 0xc5, 0x25, 0xd0, 0x44, 0xc0, 0xaa, 0x6f, 0xda, 0xc4,
  0x06, 0x45, 0x08, 0x95, 0x5a, 0x6d, 0x20, 0x0d, 0x14, 0x83, 0xe0, 0x0e,
  0xae, 0xeb, 0x0e, 0xcb, 0x02, 0xbd, 0xe7, 0xee, 0xde, 0xd9, 0x99, 0x9d,
  0x59, 0x14, 0x70, 0xd9, 0xe5, 0xe7, 0xdb, 0x9c, 0xcc, 0xdc, 0x7b, 0xee,
  0x4c, 0xe6, 0x7c, 0x7b, 0xee, 0xb9, 0xe7, 0xfe, 0x24, 0x4d, 0x4d, 0x4d,
  0x41, 0x0d, 0x93, 0xc9, 0x94, 0xa4, 0x2e, 0x33, 0xbd, 0x1f, 0x8b, 0x18,
  0x8a, 0xb1, 0xcc, 0x70, 0xba, 0x1c, 0x62, 0x52, 0xa4, 0x6e, 0xc0, 0xea,
  0xff, 0x66, 0x97, 0xc7, 0x4c, 0x6a, 0xc2, 0xc9, 0x5a, 0x0c, 0xe0, 0x04,
  0x04, 0x8d, 0x6f, 0x61, 0xb2, 0xd5, 0xa0, 0x4d, 0x61, 0xf0, 0x7a, 0x88,
  0xb5, 0xab, 0x64, 0x24, 0xb4, 0x61, 0x11, 0x41, 0x78, 0x00, 0x19, 0xa9,
  0x18, 0x9f, 0x95, 0x95, 0x05, 0x87, 0xdd, 0x81, 0xde, 0xbe, 0x5e, 0x48,
  0x92, 0x24, 0xaa, 0x37, 0x30, 0x69, 0x65, 0x24, 0xfc, 0xc6, 0xae, 0xe5,
  0x8c, 0x88, 0xff, 0xb0, 0x08, 0x20, 0x08, 0xa8, 0x14, 0x15, 0x7b, 0xf6,
  0xee, 0xc1, 0xe9, 0xea, 0xd3, 0x4a, 0x83, 0xb6, 0xab, 0x6d, 0x28, 0x3f,
  0x50, 0xae, 0x94, 0x65, 0x59, 0xfe, 0x80, 0x5d, 0x06, 0x18, 0x11, 0x87,
  0xd9, 0xf5, 0x7b, 0x46, 0xc4, 0x24, 0x16, 0x30, 0x04, 0x01, 0xeb, 0x45,
  0xc5, 0xfe, 0xf2, 0xfd, 0x9a, 0x06, 0xc5, 0x1f, 0x15, 0x73, 0x29, 0xdb,
  0x5f, 0x86, 0xe6, 0x5f, 0x9b, 0xd5, 0xaa, 0xef, 0x98, 0x14, 0x06, 0xbb,
  0xc5, 0x63, 0x2c, 0x50, 0x08, 0x02, 0x36, 0x88, 0x8a, 0xcd, 0xf9, 0x9b,
  0x0d, 0x1b, 0xd6, 0x9e, 0xab, 0x45, 0x53, 0x73, 0x13, 0xea, 0x2e, 0xd5,
  0xa1, 0xa5, 0xa5, 0x45, 0x54, 0x53, 0xb7, 0x79, 0x44, 0x24, 0x60, 0x81,
  0x06, 0xc9, 0x24, 0xcc, 0x00, 0xe4, 0x09, 0x5b, 0xde, 0xdd, 0x82, 0x8a,
  0x83, 0x15, 0x6a, 0x12, 0x08, 0xd5, 0x08, 0x04, 0xc9, 0xa2, 0x85, 0xe6,
  0x0d, 0x3a, 0x02, 0x06, 0x87, 0x06, 0x61, 0x49, 0xb5, 0xf0, 0x7b, 0x69,
  0x44, 0x82, 0xcd, 0x66, 0x43, 0x86, 0x3d, 0x83, 0x0b, 0x21, 0x73, 0x4d,
  0x26, 0x9c, 0x4e, 0x27, 0xae, 0x5f, 0xbf, 0x8e, 0xaa, 0xe3, 0x55, 0xe8,
  0xf9, 0xab, 0x47, 0x3c, 0x4a, 0x5e, 0xf4, 0x27, 0x23, 0xe1, 0x18, 0x16,
  0x90, 0x37, 0xe8, 0x08, 0x90, 0xbd, 0xb2, 0xe6, 0x5e, 0x1e, 0x0f, 0x95,
  0x05, 0x09, 0x84, 0x82, 0x82, 0x02, 0x14, 0x74, 0x14, 0xa0, 0xa4, 0xb4,
  0x04, 0x8d, 0xce, 0x46, 0x51, 0x6d, 0xc6, 0x02, 0xf3, 0x06, 0xc3, 0x2e,
  0x40, 0x86, 0x5b, 0xac, 0x16, 0xa5, 0x3c, 0x22, 0x8d, 0x28, 0xf7, 0xb6,
  0x15, 0x36, 0x4d, 0xdb, 0x8b, 0xf5, 0x17, 0xe1, 0xbc, 0xe2, 0x44, 0xe3,
  0x95, 0x46, 0x35, 0x11, 0xe4, 0x0d, 0x14, 0x1b, 0x88, 0x8c, 0xc3, 0xf1,
  0xec, 0x0d, 0x86, 0x1e, 0x40, 0xc6, 0xab, 0x3d, 0x81, 0x40, 0x24, 0x90,
  0xe4, 0xe7, 0xe6, 0xeb, 0x5e, 0xb2, 0x6d, 0xfb, 0x36, 0x2e, 0x25, 0xbb,
  0x34, 0xde, 0x40, 0xa0, 0xe0, 0xf8, 0x1e, 0x23, 0xe2, 0x0b, 0x46, 0xc2,
  0x6d, 0xc4, 0x21, 0x74, 0x04, 0xf8, 0x7d, 0x7e, 0xf8, 0x4c, 0x3e, 0x98,
  0x53, 0xcc, 0xfc, 0xde, 0x6c, 0x32, 0x6b, 0xf4, 0x1d, 0xf7, 0x3b, 0x60,
  0x4f, 0xb7, 0x23, 0xfb, 0xad, 0x6c, 0xdd, 0x1b, 0xc8, 0x1b, 0xae, 0x36,
  0x5d, 0x45, 0xe9, 0xee, 0x52, 0xa5, 0x4e, 0xf6, 0xcb, 0x79, 0xec, 0x72,
  0x8b, 0x91, 0x70, 0x84, 0x5d, 0x7f, 0x60, 0x44, 0xf8, 0x10, 0x47, 0x30,
  0xec, 0x02, 0xbe, 0xb1, 0xe9, 0xbf, 0x51, 0x7a, 0x2e, 0xa1, 0xf7, 0xdf,
  0x5e, 0xd8, 0x57, 0xda, 0xe1, 0xb0, 0x38, 0x34, 0xba, 0x69, 0xbc, 0xe1,
  0x5b, 0x26, 0x07, 0x19, 0x11, 0x5b, 0xe3, 0x29, 0x36, 0xe8, 0x08, 0x18,
  0x1f, 0x1b, 0x47, 0x72, 0x4a, 0xf2, 0x2b, 0x1f, 0x24, 0x12, 0x48, 0x3c,
  0x5e, 0x0f, 0xd6, 0x65, 0xad, 0xd3, 0xe9, 0x45, 0x6c, 0x38, 0xfb, 0xe3,
  0x59, 0x5c, 0xbb, 0x76, 0x4d, 0x54, 0x53, 0xc2, 0x15, 0x57, 0xb1, 0x21,
  0x62, 0x1e, 0xf0, 0x2a, 0x2f, 0x10, 0x70, 0x4b, 0x6e, 0xf4, 0xdc, 0xef,
  0xc1, 0xda, 0xac, 0xb5, 0x48, 0xb7, 0xa7, 0x6b, 0x74, 0xe4, 0x09, 0x1b,
  0x73, 0x37, 0xa2, 0xad, 0xad, 0x0d, 0x47, 0x8f, 0x1c, 0x55, 0xab, 0x28,
  0x36, 0x6c, 0x8d, 0x87, 0x91, 0x42, 0x1f, 0x04, 0x69, 0xd8, 0x4b, 0x00,
  0xac, 0x29, 0x56, 0xc3, 0x07, 0x12, 0x4c, 0x09, 0xda, 0xf6, 0xfe, 0x40,
  0xb0, 0x1c, 0x18, 0x18, 0x80, 0x47, 0xf6, 0x20, 0x7b, 0x4d, 0xb6, 0x46,
  0x9f, 0xb3, 0x3e, 0x07, 0x39, 0x15, 0x39, 0xc8, 0xcd, 0xc9, 0x45, 0xd5,
  0x57, 0x55, 0x3c, 0x86, 0x04, 0x41, 0x23, 0xc5, 0x03, 0x46, 0xc2, 0x19,
  0xc4, 0xd0, 0x1b, 0x22, 0x7a, 0x80, 0x77, 0xcc, 0x1b, 0x91, 0x04, 0x23,
  0xd0, 0xa8, 0xf1, 0xa4, 0xff, 0x09, 0xbb, 0x01, 0xec, 0x76, 0x3b, 0x9f,
  0x4d, 0xaa, 0x51, 0xf0, 0x7e, 0x01, 0x97, 0x9d, 0xa5, 0x3b, 0xd1, 0xe0,
  0x6c, 0x10, 0xd5, 0xd4, 0xd7, 0x62, 0xea, 0x0d, 0xc6, 0x79, 0xc0, 0x18,
  0x1b, 0x0a, 0x53, 0x2c, 0x98, 0x0d, 0x68, 0xfa, 0xcc, 0xa7, 0xd0, 0x59,
  0xd0, 0x91, 0x40, 0xb8, 0x5c, 0x7f, 0x19, 0x0d, 0x57, 0x1a, 0x02, 0x12,
  0x22, 0x42, 0xe4, 0x0d, 0xf3, 0x3e, 0xa7, 0xd0, 0x77, 0x01, 0x95, 0xf1,
  0xe4, 0x05, 0xb6, 0x64, 0x1b, 0x66, 0x83, 0xbe, 0xbe, 0x3e, 0x48, 0x76,
  0x09, 0xd9, 0x59, 0xd9, 0x3a, 0xdd, 0x8e, 0xed, 0x3b, 0xb8, 0xec, 0xdc,
  0xc5, 0xbc, 0xe1, 0x97, 0x06, 0xb5, 0x8a, 0x82, 0xe3, 0x27, 0x8c, 0x88,
  0x8a, 0xf9, 0xca, 0x1b, 0x8c, 0xbb, 0x00, 0x2d, 0x10, 0x25, 0xe0, 0xb5,
  0x10, 0x1e, 0x13, 0x7c, 0x13, 0xa1, 0xe0, 0x39, 0x34, 0x32, 0x04, 0x79,
  0x42, 0x86, 0xdd, 0xc1, 0xba, 0xc4, 0xaa, 0x80, 0x37, 0x58, 0xfc, 0x21,
  0xcf, 0xba, 0x7c, 0xe1, 0x32, 0xea, 0x3f, 0xae, 0x47, 0x53, 0x63, 0x13,
  0x9a, 0x1b, 0x95, 0xa9, 0xf6, 0x3b, 0x4c, 0x6e, 0x59, 0x93, 0xad, 0x95,
  0x83, 0xae, 0xc1, 0x1a, 0xfb, 0x0a, 0x3b, 0xa2, 0x09, 0xbd, 0x07, 0xc8,
  0xa1, 0x0c, 0xd0, 0x62, 0x99, 0x5d, 0x37, 0x50, 0x43, 0x72, 0x49, 0x8a,
  0x64, 0xbf, 0xad, 0xf7, 0x86, 0xe2, 0x6d, 0xc5, 0x5c, 0xca, 0x4a, 0xca,
  0xd4, 0x24, 0x10, 0xaa, 0x33, 0x1d, 0x99, 0xf0, 0x8e, 0x7b, 0x6b, 0x10,
  0x45, 0xcc, 0x68, 0x3a, 0x3c, 0x17, 0x10, 0x01, 0xbd, 0xff, 0xf4, 0x62,
  0xcd, 0xea, 0x35, 0x70, 0xac, 0xd4, 0xc7, 0x86, 0xda, 0x8b, 0xb5, 0x68,
  0x72, 0x36, 0xa1, 0xbc, 0xb4, 0x5c, 0x5d, 0x5d, 0xcd, 0xba, 0xc3, 0x4d,
  0xd6, 0x1d, 0x1e, 0x44, 0xeb, 0xbb, 0xe6, 0x8d, 0x00, 0x02, 0x91, 0x40,
  0xa3, 0x85, 0x34, 0x2a, 0xf1, 0x2c, 0x92, 0x60, 0x5d, 0x19, 0x1a, 0x69,
  0xc8, 0x13, 0x0a, 0x3f, 0x2c, 0x04, 0xfd, 0xf3, 0x2a, 0x7c, 0x8e, 0xc0,
  0x6a, 0x75, 0x54, 0xa0, 0x23, 0x20, 0x21, 0x21, 0x01, 0x3e, 0x9f, 0x0f,
  0xc9, 0xc9, 0xaf, 0xce, 0x06, 0x5f, 0x07, 0xba, 0x18, 0x31, 0xee, 0xe3,
  0xb1, 0xc1, 0x33, 0xe6, 0x81, 0x2d, 0xcd, 0x06, 0x53, 0xa2, 0x49, 0xa3,
  0x77, 0x0d, 0xbb, 0x70, 0xea, 0x9b, 0x53, 0xa8, 0xa8, 0xac, 0x10, 0x55,
  0x05, 0x88, 0x22, 0x74, 0x04, 0x78, 0x5e, 0xb2, 0x0f, 0x4b, 0x9d, 0x5d,
  0xe4, 0x9f, 0x09, 0x3c, 0x2f, 0x3c, 0x5c, 0x12, 0x33, 0x13, 0x75, 0xba,
  0xa2, 0xad, 0x9a, 0xad, 0x89, 0xf5, 0x88, 0x22, 0xe6, 0xb5, 0x0b, 0x18,
  0xe1, 0xf9, 0x8b, 0xe7, 0x9a, 0xb2, 0x2d, 0x29, 0xfa, 0xe4, 0xab, 0x11,
  0x53, 0x02, 0xc8, 0x03, 0x26, 0x4d, 0xda, 0x55, 0x75, 0x9b, 0xdd, 0x86,
  0x96, 0x56, 0xcd, 0x7a, 0x63, 0x54, 0xb3, 0x43, 0x3d, 0x01, 0x7e, 0x60,
  0xc2, 0x3f, 0x01, 0x9f, 0xdf, 0x87, 0x44, 0x7f, 0x22, 0x6c, 0x98, 0xdb,
  0x3f, 0x32, 0x19, 0xbe, 0x6d, 0x30, 0x16, 0xba, 0x65, 0x63, 0x3d, 0xbc,
  0x2e, 0xaf, 0x46, 0xfd, 0xfb, 0xc3, 0xdf, 0xd5, 0xfd, 0x9f, 0x70, 0x1a,
  0x51, 0x44, 0x4c, 0x3c, 0xa0, 0xbf, 0xbf, 0x5f, 0xb9, 0xcf, 0xc8, 0x08,
  0xad, 0x33, 0x9e, 0xfc, 0xfa, 0x24, 0x6e, 0xdc, 0xbc, 0xa1, 0x6e, 0xfa,
  0x88, 0xc9, 0xcf, 0xd1, 0xfc, 0x96, 0x79, 0x23, 0xc0, 0xeb, 0xf5, 0xf2,
  0x24, 0xcb, 0x33, 0xea, 0xd1, 0xe9, 0xc8, 0xf0, 0x5b, 0xb7, 0x6f, 0x19,
  0x3d, 0x46, 0x13, 0xa4, 0xd1, 0x68, 0x7e, 0x97, 0xf1, 0x64, 0xe8, 0x25,
  0x9b, 0x0f, 0xd8, 0xe6, 0x9e, 0x05, 0x0a, 0x08, 0xe3, 0xd5, 0x59, 0x26,
  0xe1, 0xce, 0x1f, 0x77, 0x70, 0xfa, 0x8c, 0xa1, 0x87, 0xb7, 0x32, 0xa9,
  0x64, 0xcf, 0x45, 0x7d, 0x76, 0xa8, 0x4f, 0x85, 0xd9, 0xfc, 0xde, 0x66,
  0xb5, 0x61, 0x72, 0x8c, 0xf5, 0x5d, 0x36, 0x42, 0x4d, 0xa6, 0xcd, 0x6c,
  0xeb, 0x2f, 0x7c, 0xdc, 0xa7, 0x98, 0xe2, 0x1e, 0x75, 0x07, 0xde, 0xcd,
  0x08, 0xf0, 0xca, 0x81, 0x3e, 0x7f, 0xe0, 0xb3, 0x03, 0x8a, 0x5e, 0x05,
  0x72, 0x79, 0x5a, 0x1b, 0x68, 0xc5, 0x3c, 0x21, 0x62, 0x17, 0xa0, 0xa5,
  0xae, 0x37, 0x99, 0x0f, 0xd0, 0xfb, 0x04, 0xda, 0xdb, 0xdb, 0xc3, 0xd5,
  0x64, 0x38, 0xe5, 0xfc, 0xf3, 0xbe, 0xa1, 0x62, 0x48, 0x00, 0x37, 0xde,
  0xfa, 0x66, 0x8c, 0xa7, 0xc4, 0x2a, 0x1c, 0xed, 0x77, 0x35, 0x04, 0xc4,
  0x74, 0x7d, 0x70, 0x56, 0x41, 0x90, 0x52, 0x65, 0x8f, 0xc7, 0xc3, 0xd3,
  0x65, 0x73, 0xa2, 0x19, 0x66, 0xab, 0x19, 0x73, 0x40, 0x6b, 0x2c, 0x17,
  0x47, 0x23, 0x12, 0x30, 0x31, 0x31, 0x11, 0x08, 0x5a, 0x61, 0x27, 0x84,
  0x06, 0x9f, 0x0e, 0x72, 0xe3, 0x05, 0x52, 0xd3, 0x53, 0x59, 0x27, 0x87,
  0x32, 0xdf, 0xb7, 0x26, 0x69, 0x97, 0xd1, 0x28, 0x26, 0x8c, 0xba, 0x55,
  0x81, 0x9c, 0xbd, 0xaf, 0xfd, 0x8e, 0xc6, 0x03, 0xee, 0x22, 0x86, 0x88,
  0x48, 0x80, 0xec, 0x93, 0xf9, 0x8a, 0x90, 0xc0, 0xf0, 0xb3, 0x61, 0x8c,
  0x3c, 0x1b, 0xe1, 0x2b, 0x46, 0x6a, 0x50, 0xc2, 0x44, 0x90, 0x9e, 0xb1,
  0x19, 0xde, 0x2a, 0x3b, 0xe4, 0x64, 0x19, 0x0e, 0x47, 0x68, 0xba, 0x1b,
  0x9e, 0xea, 0x86, 0xc1, 0xc5, 0xfe, 0xfd, 0xa7, 0x88, 0x21, 0xa6, 0xed,
  0x02, 0x92, 0x5b, 0xc2, 0xc3, 0xc7, 0x0f, 0x95, 0xf2, 0x88, 0x6b, 0x44,
  0xdf, 0xe8, 0xa5, 0xb6, 0x28, 0xa7, 0xc8, 0x70, 0x49, 0x2e, 0x65, 0x3d,
  0x90, 0x08, 0x70, 0xbf, 0x70, 0x23, 0x6d, 0x45, 0x1a, 0x2f, 0x87, 0x05,
  0xc0, 0x0e, 0xc4, 0x18, 0xaf, 0x8c, 0x01, 0x86, 0x46, 0x47, 0x00, 0xcd,
  0xf7, 0xc5, 0x2a, 0x92, 0xea, 0x6c, 0x11, 0x87, 0x9a, 0x04, 0x15, 0xee,
  0x23, 0xc6, 0x30, 0x9c, 0x0b, 0x4c, 0x57, 0x16, 0xfb, 0x00, 0x84, 0xfa,
  0x4b, 0xf5, 0x7c, 0xfd, 0x60, 0x5f, 0xe9, 0xbe, 0x90, 0xfe, 0x85, 0xb6,
  0x8b, 0x58, 0x56, 0x84, 0x12, 0x2a, 0x22, 0x61, 0x68, 0x78, 0x48, 0xad,
  0xee, 0x43, 0x8c, 0x21, 0x08, 0xa0, 0x71, 0x98, 0x1f, 0x93, 0xb9, 0xd7,
  0x71, 0x2f, 0xe2, 0x31, 0x19, 0x01, 0x32, 0xbc, 0xbb, 0xbb, 0x5b, 0x29,
  0x1f, 0x3b, 0x7e, 0x0c, 0x79, 0x79, 0x79, 0xd8, 0x94, 0xb7, 0x89, 0xcb,
  0x74, 0x68, 0x6c, 0xd4, 0xec, 0x17, 0xce, 0x5b, 0xc2, 0x13, 0x09, 0x82,
  0x00, 0xfa, 0x10, 0x4e, 0x40, 0x47, 0x47, 0x47, 0x44, 0x02, 0x3a, 0xbb,
  0x3a, 0x51, 0x77, 0xa1, 0xce, 0x50, 0xd7, 0xd5, 0xd5, 0xc5, 0xa5, 0x33,
  0xaf, 0x33, 0x22, 0x11, 0xdd, 0x5d, 0xdd, 0xea, 0x22, 0x91, 0x1e, 0xf3,
  0x4d, 0x52, 0x41, 0x00, 0x65, 0x61, 0xfc, 0xa8, 0x1c, 0x6d, 0x5d, 0x9d,
  0x3b, 0x7f, 0x0e, 0xf9, 0xf9, 0xf9, 0x0a, 0x11, 0xd3, 0x18, 0x7e, 0x85,
  0xc9, 0x38, 0x93, 0xdd, 0xa2, 0x42, 0x10, 0x51, 0xc7, 0x7e, 0x7b, 0x4b,
  0xf7, 0xd2, 0x81, 0x0a, 0x3e, 0xc8, 0x33, 0xe3, 0x4d, 0x61, 0x04, 0xd4,
  0xd0, 0x1c, 0x21, 0xd6, 0xe0, 0x04, 0xd0, 0x96, 0x54, 0x70, 0x57, 0x86,
  0xb2, 0x32, 0x4e, 0x02, 0xc9, 0xf9, 0x9f, 0xce, 0x47, 0x7a, 0x8e, 0x3c,
  0xa6, 0x5a, 0x9c, 0x1a, 0x65, 0xcf, 0x7e, 0xc9, 0x2e, 0x9f, 0x06, 0x65,
  0xb5, 0x68, 0x14, 0x24, 0xcd, 0x14, 0xe1, 0xf9, 0x9a, 0x37, 0xb1, 0xec,
  0x3e, 0x57, 0x28, 0x41, 0x90, 0x19, 0x53, 0x13, 0x3c, 0x32, 0x5b, 0x3d,
  0x4d, 0x7b, 0x72, 0x5b, 0xdd, 0x71, 0x59, 0x56, 0xee, 0x65, 0x97, 0x13,
  0xec, 0xf9, 0x13, 0x08, 0xac, 0xe0, 0x92, 0x6c, 0x80, 0x31, 0xc8, 0xf8,
  0xa2, 0xa9, 0x38, 0x39, 0x36, 0x13, 0x7e, 0x32, 0x9c, 0x48, 0xa0, 0x0f,
  0x24, 0x03, 0xe8, 0x0c, 0x20, 0xdf, 0xb3, 0x43, 0xa0, 0xaf, 0x12, 0x31,
  0x6d, 0xd3, 0x7d, 0x78, 0x50, 0xc7, 0x27, 0x35, 0xec, 0x3d, 0x85, 0xaa,
  0x77, 0x20, 0xf8, 0x9e, 0xd6, 0x78, 0x3b, 0x6b, 0xac, 0x1b, 0x06, 0x83,
  0x3b, 0xb4, 0x87, 0x83, 0x32, 0x6b, 0x04, 0x0d, 0x8d, 0x2b, 0x63, 0x8d,
  0x10, 0xf3, 0x55, 0xe1, 0x58, 0x63, 0x99, 0x00, 0x2c, 0x71, 0x2c, 0x13,
  0x80, 0x25, 0x8e, 0x65, 0x02, 0xb0, 0xc4, 0xb1, 0x4c, 0x00, 0x96, 0x38,
  0x96, 0x09, 0xc0, 0x12, 0xc7, 0x32, 0x01, 0x58, 0xe2, 0x58, 0x26, 0x00,
  0x4b, 0x1c, 0x4b, 0x9e, 0x80, 0xff, 0x01, 0xf4, 0xe9, 0x29, 0x59, 0x31,
  0xc7, 0x48, 0x45, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
  0x42, 0x60, 0x82
};

// ---------------- 游戏鼠标指针 (NSCursor 替换) ----------------
// 做法用 64x64 PNG 构造 NSCursor, 并把 [NSCursor set]
// 里对 arrowCursor 的设置替换成这只 cursor. 只在指针解锁(UI 模式)时启用.
// 图片来源: 同文件内 ZzzCursorPNG 数组 (64x64 PNG).

static id gGameCursor;
static id gSystemArrow;
static int gOwnsGameCursor;
static void (*gOrigCursorSet)(id, SEL);

static void SetGameCursorImp(id cursor, SEL selector) {
    if (NSThread.isMainThread && gOwnsGameCursor && cursor == gSystemArrow && gGameCursor)
        cursor = gGameCursor;
    if (gOrigCursorSet) gOrigCursorSet(cursor, selector);
}

static CGImageRef CursorImageFromPNG(NSData *data) CF_RETURNS_RETAINED {
    if (data.length == 0 || data.length > 1024 * 1024) return nullptr;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr);
    if (!source) return nullptr;
    NSDictionary *meta = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr));
    const bool valid = [(__bridge NSString *)CGImageSourceGetType(source) isEqualToString:@"public.png"] &&
                       CGImageSourceGetCount(source) == 1 &&
                       [meta[(__bridge NSString *)kCGImagePropertyPixelWidth] intValue] == 64 &&
                       [meta[(__bridge NSString *)kCGImagePropertyPixelHeight] intValue] == 64;
    CGImageRef raster = valid ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
    CFRelease(source);
    return raster;
}

static void InstallGameCursor(void) {
    static int installed;
    if (installed) return;
    installed = 1;
    CGImageRef image = CursorImageFromPNG([NSData dataWithBytes:ZzzCursorPNG
                                                          length:sizeof(ZzzCursorPNG)]);
    if (image) {
        // macCatalyst 上 NSImage/NSCursor 的 alloc 被标 unavailable, 走 objc_msgSend 字符串 selector.
        id imageCls = NSClassFromString(@"NSImage");
        id artwork = ((id(*)(id, SEL, CGImageRef, CGSize))objc_msgSend)(
            ((id(*)(id, SEL))objc_msgSend)(imageCls, sel_registerName("alloc")),
            sel_registerName("initWithCGImage:size:"), image, CGSizeMake(32, 32));
        CGImageRelease(image);
        Class cursorCls = NSClassFromString(@"NSCursor");
        gGameCursor = artwork ? ((id(*)(id, SEL, id, CGPoint))objc_msgSend)(
            ((id(*)(id, SEL))objc_msgSend)((id)cursorCls, sel_registerName("alloc")),
            sel_registerName("initWithImage:hotSpot:"), artwork, CGPointMake(2.5, 0.5)) : nil;
        gSystemArrow = ((id(*)(id, SEL))objc_msgSend)((id)cursorCls, sel_registerName("arrowCursor"));
        Method setter = class_getInstanceMethod(cursorCls, sel_registerName("set"));
        if (gGameCursor && gSystemArrow && setter) {
            gOrigCursorSet = (void(*)(id, SEL))method_setImplementation(setter, (IMP)SetGameCursorImp);
            DmLog("zzzin: cursor 已安装 (embedded)");
        }
    }
}

// 鼠标是否在当前 key window 的内容区域内.
static int CursorInWindow(void) {
    const CGRect content = KeyWindowContent();
    if (CGRectIsEmpty(content)) return 0;
    CGEventRef e = CGEventCreate(NULL);
    if (!e) return 0;
    const CGPoint cgp = CGEventGetLocation(e);
    CFRelease(e);
    // CGEventGetLocation 是 Quartz 坐标(原点左上), content 是 AppKit 坐标(原点左下), 做 y 翻转.
    const CGFloat cgy = CGDisplayBounds(CGMainDisplayID()).size.height - cgp.y;
    return cgp.x >= content.origin.x && cgp.x < content.origin.x + content.size.width &&
           cgy >= content.origin.y && cgy < content.origin.y + content.size.height;
}

// 指针解锁(UI 模式)且鼠标在游戏窗口内时启用自定义 cursor, 否则系统箭头.
// 同时关掉窗口的 cursor rects —— 否则 AppKit 会自己设 cursor (通常 arrowCursor), 把
// 游戏指针顶掉, 造成"时而是 PNG 时而是系统箭头".
static void UpdateGameCursor(void) {
    if (!gOrigCursorSet) return;
    const int wanted = !Il2CppPointerIsLocked() && CursorInWindow();
    if (wanted != gOwnsGameCursor) {
        gOwnsGameCursor = wanted;
        Class cursorCls = NSClassFromString(@"NSCursor");
        id current = ((id(*)(id, SEL))objc_msgSend)(cursorCls, sel_registerName("currentCursor"));
        if (wanted) {
            if (current != gGameCursor) gOrigCursorSet(gGameCursor, sel_registerName("set"));
        } else {
            if (current == gGameCursor) gOrigCursorSet(gSystemArrow, sel_registerName("set"));
        }
    }
    // 窗口的 cursor rects: 启用自定义指针时禁用, 否则恢复.
    id win = KeyWindow();
    static id rectWindow;
    if (win != rectWindow) {
        if (rectWindow) ((void(*)(id, SEL))objc_msgSend)(rectWindow, sel_registerName("enableCursorRects"));
        rectWindow = nil;
        if (win && ((BOOL(*)(id, SEL))objc_msgSend)(win, sel_registerName("areCursorRectsEnabled"))) {
            ((void(*)(id, SEL))objc_msgSend)(win, sel_registerName("disableCursorRects"));
            rectWindow = win;
        }
    }
}

static void StartReapply(void) {
    static dispatch_source_t timer;
    if (timer) return;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) return;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              16ull * NSEC_PER_MSEC, 2ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { ReapplyKeys(); } });
    dispatch_resume(timer);
}

static void ResolveScreenSize(void) {
    gSW = gSH = 0;
    void *scr = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Screen");
    if (scr) {
        Il2CppMethod mw = { NULL, NULL }, mh = { NULL, NULL };
        if (Il2CppFindMethod(scr, "get_width", 0, NULL, &mw) && mw.info) {
            void *exc = NULL;
            void *box = gIl2CppApi.runtime_invoke(mw.info, NULL, NULL, &exc);
            if (box && !exc && gIl2CppApi.object_unbox) gSW = *(int *)gIl2CppApi.object_unbox(box);
        }
        if (Il2CppFindMethod(scr, "get_height", 0, NULL, &mh) && mh.info) {
            void *exc = NULL;
            void *box = gIl2CppApi.runtime_invoke(mh.info, NULL, NULL, &exc);
            if (box && !exc && gIl2CppApi.object_unbox) gSH = *(int *)gIl2CppApi.object_unbox(box);
        }
    }
    if (gSW <= 0 || gSH <= 0) {
        UIScreen *s = [UIScreen mainScreen];
        const CGRect b = s.bounds;
        const CGFloat sc = s.scale;
        gSW = (int)(b.size.width * sc);
        gSH = (int)(b.size.height * sc);
    }
    DmLog("zzzin: screen=%dx%d", gSW, gSH);
}

static int Install(void) {
    if (!gInImg.textLo) return 0;
    void *input = Il2CppClass("UnityEngine.InputLegacyModule.dll", "UnityEngine", "Input");
    if (!input) { DmError("zzzin: Input 类未就绪"); return 0; }
    if (!ProbeInputReady()) { DmError("zzzin: InputSystem 未就绪"); return 0; }

    int hooks = 0;
    hooks += Hook(input, "GetAxis", 1, (void *)(uintptr_t)AxisValue, (void **)&orig_getAxis);
    hooks += Hook(input, "GetAxisRaw", 1, (void *)(uintptr_t)AxisValueRaw, (void **)&orig_getAxisRaw);
    hooks += Hook(input, "get_mousePresent", 0, (void *)(uintptr_t)MousePreRef, (void **)&orig_getMousePresent);
    hooks += Hook(input, "get_mousePosition", 0, (void *)(uintptr_t)MousePosRef, (void **)&orig_getMousePosition);
    hooks += Hook(input, "get_mouseScrollDelta", 0, (void *)(uintptr_t)MouseScrollRef, (void **)&orig_getMouseScrollDelta);
    hooks += Hook(input, "GetMouseButton", 1, (void *)(uintptr_t)MouseButtonValue, (void **)&orig_getMouseButton);
    hooks += Hook(input, "GetMouseButtonDown", 1, (void *)(uintptr_t)MouseButtonDownValue, (void **)&orig_getMouseButtonDown);
    hooks += Hook(input, "GetMouseButtonUp", 1, (void *)(uintptr_t)MouseButtonUpValue, (void **)&orig_getMouseButtonUp);

    // 绝区零引擎在独立 UnityFramework 里, Cursor 方法带 icall 槽位.
    if (!Il2CppCursorInstall(1, ZzzAfterCursorSync)) {
        DmError("zzzin: Cursor 状态层安装失败");
        return 0;
    }
    if (hooks < 8) { DmLog("zzzin: Input hooks 只装成 %d 个", hooks); return 0; }

    Il2CppTextInputObserve();
    ResolveScreenSize();
    InstallInputSource();
    InstallGameCursor();
    Il2CppPointerInstall(GcPointerWants, GcPointerLost, GcPointerGained);
    StartReapply();
    DmLog("zzzin: 安装完成 hooks=%d", hooks);
    return 1;
}

static void DmZzzInputRetry(int attempt) {
    if (Install()) return;
    if (attempt >= 60) { DmError("zzzin: 重试 %d 次后放弃", attempt); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1ull * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ DmZzzInputRetry(attempt + 1); });
}

void DmZzzInputStart(void) {
    static int started;
    if (started) return;
    started = 1;
    // 绝区零引擎在独立 UnityFramework 里.
    if (!Il2CppFindUnityFramework(&gInImg) || !gInImg.textLo) {
        DmError("zzzin: UnityFramework 不可用");
        return;
    }
    DmLog("zzzin: PC Input 初始化");
    DmZzzInputRetry(0);
}
