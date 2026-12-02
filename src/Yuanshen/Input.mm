// 原神键鼠: 移植 PlayCoverGenshinDesktopMode/GenshinDesktopMode.mm 的输入栈.
//
//   - Rewired.Data.ConfigVars 5 个平台开关 -> false
//   - UnityInputState (+0x68/+0x88/+0xa8) 写键盘/鼠标键
//   - Input.GetAxis/GetAxisRaw -> 鼠标视角 (MouseAxis1/2/3, Mouse X/Y/ScrollWheel)
//   - Input.INTERNAL_get_mousePosition / INTERNAL_get_mouseScrollDelta
//   - Cursor.* 只更新可见/锁定状态; 锁定/显示/失焦/回焦由 il2cpp_Core 统一处理
//   - NSApplication sendEvent: 接管(与绝区零一致): 移动/按键/滚轮/修饰键
//
// 与 ZZZ 的 Inject.mm/InputSystem 虚拟设备无关; 不调用 DmInputInit.
#include "runtime.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#include <dispatch/dispatch.h>
#include <string.h>

typedef struct { float x, y; } GcVec2;
typedef struct { float x, y, z; } GcVec3;

static Il2CppImage gInImg;
static void *gState;                 // UnityInputState*
static uint8_t gHeld[512];

static float gDx, gDy, gPosX, gPosY, gScrollX, gScrollY;
static double gDeadline;
static int gVisible = 1, gLockState = 0;
static int gSW, gSH;
static float gScaleX = 1.f, gScaleY = 1.f;
static int gScaleReady;
static uint8_t gSwallowedBtn[8];

static void *SkipBranches(void *p) {
    for (int i = 0; i < 64 && p; i++) {
        const uint32_t w = Il2CppInstr((uintptr_t)p);
        if ((w >> 26) != 5) break;                      // b
        int32_t imm = (int32_t)(w & 0x03FFFFFFu);
        if (imm & 0x02000000) imm -= 0x04000000;
        p = (uint8_t *)p + (intptr_t)imm * 4;
    }
    return p;
}

static void *FirstBLTarget(void *p) {
    for (int i = 0; i < 4096; i++) {
        const uintptr_t at = (uintptr_t)p + (uintptr_t)i * 4;
        if (!Il2CppInText(&gInImg, at, 4)) return NULL;
        const uint32_t w = Il2CppInstr(at);
        if (w == 0xD65F03C0u) return NULL;              // ret 先到
        if ((w & 0xFC000000u) == 0x94000000u) {
            int32_t imm = (int32_t)(w & 0x03FFFFFFu);
            if (imm & 0x02000000) imm -= 0x04000000;
            return (void *)(at + (intptr_t)imm * 4);
        }
    }
    return NULL;
}

static uintptr_t RealCode(Il2CppMethod m) {
    if (!m.info || !m.code) return 0;
    const uintptr_t p = Il2CppFollowBranches((uintptr_t)m.code);
    return (p && Il2CppInText(&gInImg, p, 16)) ? p : 0;
}

// 16 字节绝对跳转: ldr x16,#8 / br x16 / .quad target
static int HookAt(uintptr_t real, void *repl) {
    if (!real || !repl || !Il2CppInText(&gInImg, real, 16)) return 0;
    const uint32_t w[4] = {
        0x58000050u, 0xD61F0200u,
        (uint32_t)(uintptr_t)repl, (uint32_t)((uintptr_t)repl >> 32)
    };
    return Il2CppPagePatch((void *)real, w, 4);
}

static int Hook(void *klass, const char *name, int argc, void *repl) {
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, name, argc, NULL, &m) || !m.info) {
        DmLog("gcin: 未找到 %s", name);
        return 0;
    }
    const uintptr_t real = RealCode(m);
    if (!real || !HookAt(real, repl)) {
        DmLog("gcin: hook %s 失败 (%p)", name, m.code);
        return 0;
    }
    DmLog("gcin: hook %s @+0x%lx", name,
          (unsigned long)(real - (uintptr_t)gInImg.header));
    return 1;
}

static int PatchFalse(void *klass, const char *name) {
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, name, 0, NULL, &m) || !m.info) return 0;
    const uintptr_t real = RealCode(m);
    if (!real) return 0;
    const uint32_t w[2] = { 0x52800000u, 0xD65F03C0u };  // mov w0,#0 ; ret
    return Il2CppPagePatch((void *)real, w, 2);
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

static int ResolveState(void) {
    if (gState) return 1;
    void *input = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Input");
    if (!input) return 0;
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(input, "GetKey", 1, NULL, &m) || !m.info || !m.code) return 0;
    void *body = SkipBranches(m.code);
    void *getter = FirstBLTarget(body);
    if (!getter || !Il2CppInText(&gInImg, (uintptr_t)getter, 4)) return 0;
    void *st = ((void *(*)(void))getter)();
    if (!st) return 0;
    gState = st;
    DmLog("gcin: UnityInputState=%p", st);
    return 1;
}

static void WriteKeyState(int key, bool pressed) {
    if (!gState || key < 0 || key >= 512) return;
    const uint32_t word = (uint32_t)key >> 5, bit = 1u << ((uint32_t)key & 0x1f);
    uint32_t *cur = *(uint32_t **)((uint8_t *)gState + 0x68);
    uint32_t *dn  = *(uint32_t **)((uint8_t *)gState + 0x88);
    uint32_t *up  = *(uint32_t **)((uint8_t *)gState + 0xa8);
    if (!cur) return;
    const bool was = (cur[word] & bit) != 0;
    if (pressed) { cur[word] |= bit; if (!was && dn) dn[word] |= bit; }
    else         { cur[word] &= ~bit; if (was && up) up[word] |= bit; }
}

static void SendKey(int code, bool down) {
    if (code < 0 || code >= 512) return;
    gHeld[code] = down ? 1 : 0;
    if (!gState && !ResolveState()) return;
    WriteKeyState(code, down);
}

static void ReleaseAllKeys(void) {
    for (int k = 0; k < 512; k++) {
        if (gHeld[k]) { gHeld[k] = 0; if (gState) WriteKeyState(k, false); }
    }
}

static int GcPointerWants(void) {
    return (gVisible == 0 || gLockState == 1) ? 1 : 0;
}
static void GcPointerLost(void) {
    ReleaseAllKeys();
    memset(gSwallowedBtn, 0, sizeof gSwallowedBtn);
    gDx = gDy = 0;
}
static void GcPointerGained(void) {
    gDx = gDy = 0;
    memset(gSwallowedBtn, 0, sizeof gSwallowedBtn);
    if (GcPointerWants() && gSW > 0 && gSH > 0) {
        gPosX = (float)(gSW / 2);
        gPosY = (float)(gSH / 2);
    }
}
static void GcSyncPointer(void) {
    Il2CppPointerSync();
    if (Il2CppPointerIsLocked() && gSW > 0 && gSH > 0) {
        gPosX = (float)(gSW / 2);
        gPosY = (float)(gSH / 2);
    }
}

static const unsigned long kCommandHeld = 1ul << 20;
static const unsigned long kOptionHeld  = 1ul << 19;
static const unsigned long kCapsHeld    = 1ul << 16;

// 与绝区零 DmHandleKeyEvent 的 flagsChanged 分支一致:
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
    Class appc = NSClassFromString(@"NSApplication");
    id app = appc ? ((id(*)(id,SEL))objc_msgSend)(appc, sel_registerName("sharedApplication")) : nil;
    return app ? ((BOOL(*)(id,SEL))objc_msgSend)(app, sel_registerName("isActive")) : NO;
}

static BOOL ActiveWindow(void) {
    Class appc = NSClassFromString(@"NSApplication");
    id app = appc ? ((id(*)(id, SEL))objc_msgSend)(appc, sel_registerName("sharedApplication")) : nil;
    if (!app) return NO;
    if (!((BOOL(*)(id, SEL))objc_msgSend)(app, sel_registerName("isActive"))) return NO;
    id win = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
    if (!win) return NO;
    return ((BOOL(*)(id, SEL))objc_msgSend)(win, sel_registerName("isKeyWindow"));
}

static void ReapplyKeys(void) {
    // 与绝区零一致: 不做 CGEventSourceKeyState 物理校验, 键保持到 keyUp/失焦.
    // 定时器只负责: 失焦时清空状态, 以及鼠标 delta 的 50ms 过期.
    // 只有 app 真的退到后台才清键(失焦兜底); 窗口暂时不是 key 不代表不能输入,
    // 否则按住的方向键会被这个 16ms 定时器反复清掉.
    if (!AppActive()) {
        if (gState) {
            uint32_t *cur = *(uint32_t **)((uint8_t *)gState + 0x68);
            if (cur) { memset(cur, 0, 0x15 * 4); memset(gHeld, 0, sizeof gHeld); }
        }
        gDx = gDy = 0;
        return;
    }
    if (CACurrentMediaTime() > gDeadline) { gDx = gDy = 0; }
    if (!gState) return;
    // 引擎可能每帧重置 cur 位图, 每 16ms 重新写回按住键 (原参考实现同样这样做).
    for (int k = 0; k < 512; k++) if (gHeld[k]) WriteKeyState(k, true);
}

// macOS 虚拟键码 -> Unity KeyCode (绝区零 kMacKeys[128], 含小键盘/F13-F16)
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

// 与绝区零一致: Screen.width / view.width, Screen.height / view.height.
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
    DmLog("gcin: NSEvent 缩放 screen=%dx%d view=%.0fx%.0f -> %.3f/%.3f",
          gSW, gSH, (double)vw, (double)vh, (double)gScaleX, (double)gScaleY);
}

static void UpdatePosFromCursor(void) {
    static int dbg;
    if (gSW <= 0 || gSH <= 0) { if (dbg++ < 1) DmLog("gcin: screen size unknown"); return; }
    CGEventRef e = CGEventCreate(NULL);
    if (!e) return;
    const CGPoint cgp = CGEventGetLocation(e);
    CFRelease(e);

    Class appc = NSClassFromString(@"NSApplication");
    id app = appc ? ((id(*)(id, SEL))objc_msgSend)(appc, sel_registerName("sharedApplication")) : nil;
    if (!app) return;
    id win = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
    if (!win) win = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("mainWindow"));
    if (!win) return;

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
    if (content.size.width < 1 || content.size.height < 1) return;

    const CGRect mainB = CGDisplayBounds(CGMainDisplayID());
    const CGFloat screenH = mainB.size.height;
    const CGFloat cursorX = cgp.x;
    const CGFloat cursorYFromBottom = screenH - cgp.y;
    const CGFloat relX = cursorX - content.origin.x;
    const CGFloat relYFromBottom = cursorYFromBottom - content.origin.y;

    if (relX < 0 || relYFromBottom < 0 ||
        relX > content.size.width || relYFromBottom > content.size.height) {
        gPosX = (float)(gSW / 2);
        gPosY = (float)(gSH / 2);
    } else {
        float px = (float)(relX * (CGFloat)gSW / content.size.width);
        float py = (float)(relYFromBottom * (CGFloat)gSH / content.size.height);
        if (px < 0) px = 0; if (px > (float)(gSW - 1)) px = (float)(gSW - 1);
        if (py < 0) py = 0; if (py > (float)(gSH - 1)) py = (float)(gSH - 1);
        gPosX = px;
        gPosY = py;
    }
}

static float AxisValue(void *nameObj, void *method) {
    (void)method;
    char nm[64];
    if (!StrChars(nameObj, nm, sizeof nm)) return 0.f;
    const bool live = (CACurrentMediaTime() <= gDeadline);
    if (!strcmp(nm, "MouseAxis1") || !strcmp(nm, "Mouse X")) return live ? gDx : 0.f;
    if (!strcmp(nm, "MouseAxis2") || !strcmp(nm, "Mouse Y")) return live ? gDy : 0.f;
    if (!strcmp(nm, "MouseAxis3") || !strcmp(nm, "Mouse ScrollWheel")) {
        const float v = gScrollY;
        gScrollX = gScrollY = 0;
        return v;
    }
    return 0.f;
}

static void MousePosRef(GcVec3 *out) {
    if (out) { out->x = gPosX; out->y = gPosY; out->z = 0.f; }
}

static bool MousePresent(void *method) { (void)method; return true; }

static void MouseScrollRef(GcVec2 *out) {
    if (!out) return;
    out->x = gScrollX;
    out->y = gScrollY;
    gScrollX = gScrollY = 0;
}

static void SetVisible(bool v) { gVisible = v ? 1 : 0; GcSyncPointer(); }
static bool GetVisible(void *m) { (void)m; return gVisible != 0; }
static int GetLockState(void *m) { (void)m; return gLockState; }
static void SetLockState(int s) {
    if (s < 0 || s > 2) return;
    gLockState = s;
    GcSyncPointer();
}

static id (^gGcEventBlock)(id);
static IMP gGcOrigSendEvent;

// 与绝区零一致: 接管 -[NSApplication sendEvent:], 需要吞掉时不调用原实现.
static void GcSendEvent(id self, SEL _cmd, id ev) {
    const id keep = gGcEventBlock ? gGcEventBlock(ev) : ev;
    if (!keep) return;                                  // 吞掉
    if (gGcOrigSendEvent) ((void(*)(id,SEL,id))gGcOrigSendEvent)(self, _cmd, ev);
}

static void InstallInputSource(void) {
    static int installed;
    if (installed) return;
    installed = 1;
    Class appCls = NSClassFromString(@"NSApplication");
    Method m = appCls ? class_getInstanceMethod(appCls, sel_registerName("sendEvent:")) : NULL;
    if (!m) { DmLog("gcin: 无 sendEvent:"); return; }

    id (^blk)(id) = ^id(id ev) {
        const long t = ((long(*)(id, SEL))objc_msgSend)(ev, NSSelectorFromString(@"type"));
        const BOOL isKey = (t == 10 || t == 11 || t == 12);
        // 点击窗口内容时, 系统不一定会把窗口设为 key(表现为标题栏一直灰、键盘无处投递).
        // 这里在鼠标按下时主动补上这一步, 和"点标题栏就能聚焦"的行为对齐.
        if (t == 1 || t == 3 || t == 25) {
            id app = ((id(*)(id,SEL))objc_msgSend)(NSClassFromString(@"NSApplication"), sel_registerName("sharedApplication"));
            if (app && !((BOOL(*)(id,SEL))objc_msgSend)(app, sel_registerName("isActive")))
                ((void(*)(id,SEL,BOOL))objc_msgSend)(app, sel_registerName("activateIgnoringOtherApps:"), YES);
            id win = ((id(*)(id,SEL))objc_msgSend)(ev, sel_registerName("window"));
            if (win && !((BOOL(*)(id,SEL))objc_msgSend)(win, sel_registerName("isKeyWindow")))
                ((void(*)(id,SEL))objc_msgSend)(win, sel_registerName("makeKeyWindow"));
        }
        if (!ActiveWindow()) {
            gDx = gDy = 0;
            // 键盘不能跟着一起放行: 否则"按下时是 key、松开时不是 key"就会漏掉 keyUp,
            // 我们写的位图里那个键会一直亮着(表现为角色一直走), 必须让 keyUp 也能清状态.
            if (!isKey) return ev;
        }
        @try {
            switch (t) {
                case 1: case 2: {
                    const BOOL down = (t == 1);
                    if (!Il2CppPointerIsLocked()) UpdatePosFromCursor();
                    SendKey(323, down);
                    if (down) {
                        if (Il2CppPointerIsLocked()) { gSwallowedBtn[0] = 1; return nil; }
                    } else {
                        // 只有"按下被吞过"才吞抬起; 否则系统会收不到抬起, 触摸卡在按下
                        if (gSwallowedBtn[0]) { gSwallowedBtn[0] = 0; return nil; }
                    }
                    break;
                }
                case 3: case 4: {
                    if (t == 3) {
                        SendKey(324, true);
                        if (Il2CppPointerIsLocked()) { gSwallowedBtn[1] = 1; return nil; }
                        break;
                    }
                    SendKey(324, false);
                    if (gSwallowedBtn[1]) { gSwallowedBtn[1] = 0; return nil; }
                    break;
                }
                case 25: case 26: {
                    if (t == 25) {
                        SendKey(325, true);
                        if (Il2CppPointerIsLocked()) { gSwallowedBtn[2] = 1; return nil; }
                        break;
                    }
                    SendKey(325, false);
                    if (gSwallowedBtn[2]) { gSwallowedBtn[2] = 0; return nil; }
                    break;
                }
                case 22: {
                    gScrollX += (float)EvDouble(ev, @"scrollingDeltaX");
                    gScrollY += (float)EvDouble(ev, @"scrollingDeltaY");
                    break;
                }
                case 5: case 6: case 7: {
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
                        gDeadline = CACurrentMediaTime() + 0.05;
                    } else {
                        gDx = gDy = 0;
                    }
                    break;
                }
                case 10: case 11: {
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
    gGcEventBlock = blk;
    gGcOrigSendEvent = method_getImplementation(m);
    method_setImplementation(m, (IMP)GcSendEvent);
    DmLog("gcin: sendEvent: 已接管");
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
    DmLog("gcin: screen=%dx%d", gSW, gSH);
}

static int Install(void) {
    if (!gInImg.textLo) return 0;
    void *input = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Input");
    if (!input) { DmLog("gcin: Input 类未就绪"); return 0; }
    if (!ResolveState()) { DmLog("gcin: UnityInputState 未就绪"); return 0; }

    int rewired = 0;
    void *cv = Il2CppClass("Rewired_Core.dll", "Rewired.Data", "ConfigVars");
    if (cv) {
        static const char *names[] = {
            "GetPlatformVar_disableKeyboard", "GetPlatformVar_disableMouse",
            "GetPlatformVar_useNativeMouse", "GetPlatformVar_useNativeKeyboard",
            "GetPlatformVar_ignoreInputWhenAppNotInFocus",
        };
        for (int i = 0; i < 5; i++) rewired += PatchFalse(cv, names[i]);
    }
    if (rewired < 2) { DmLog("gcin: Rewired ConfigVars 未就绪 (%d)", rewired); return 0; }

    int hooks = 0;
    hooks += Hook(input, "GetAxis", 1, (void *)(uintptr_t)AxisValue);
    hooks += Hook(input, "GetAxisRaw", 1, (void *)(uintptr_t)AxisValue);
    hooks += Hook(input, "INTERNAL_get_mousePosition", 1, (void *)(uintptr_t)MousePosRef);
    hooks += Hook(input, "INTERNAL_get_mouseScrollDelta", 1, (void *)(uintptr_t)MouseScrollRef);
    hooks += Hook(input, "get_mousePresent", 0, (void *)(uintptr_t)MousePresent);

    void *cursor = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Cursor");
    if (cursor) {
        hooks += Hook(cursor, "set_visible", 1, (void *)(uintptr_t)SetVisible);
        hooks += Hook(cursor, "get_visible", 0, (void *)(uintptr_t)GetVisible);
        hooks += Hook(cursor, "get_lockState", 0, (void *)(uintptr_t)GetLockState);
        hooks += Hook(cursor, "set_lockState", 1, (void *)(uintptr_t)SetLockState);
    }
    if (hooks < 5) { DmLog("gcin: Input hooks 只装成 %d 个", hooks); return 0; }

    ResolveScreenSize();
    InstallInputSource();
    Il2CppPointerInstall(GcPointerWants, GcPointerLost, GcPointerGained);
    StartReapply();
    DmLog("gcin: 安装完成 hooks=%d rewired=%d", hooks, rewired);
    return 1;
}

static void DmGcInputRetry(int attempt) {
    if (Install()) return;
    if (attempt >= 60) { DmLog("gcin: 重试 %d 次后放弃", attempt); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1ull * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ DmGcInputRetry(attempt + 1); });
}

void DmGcInputStart(void) {
    static int started;
    if (started) return;
    started = 1;
    if (!Il2CppFindMainImage(&gInImg) || !gInImg.textLo) {
        DmLog("gcin: Image 不可用");
        return;
    }
    DmLog("gcin: 原神输入初始化");
    DmGcInputRetry(0);
}
