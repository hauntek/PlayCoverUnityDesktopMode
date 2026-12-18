//
//   - Rewired.Data.ConfigVars 5 个平台开关 -> false
//   - UnityInputState (+0x68/+0x88/+0xa8) 写键盘/鼠标键
//   - Input.GetAxis/GetAxisRaw -> 鼠标视角 (MouseAxis1/2/3, Mouse X/Y/ScrollWheel)
//   - Input.INTERNAL_get_mousePosition / INTERNAL_get_mouseScrollDelta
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

typedef struct { float x, y, z; } GcVec3;

static Il2CppImage gInImg;
static void *gState;                 // UnityInputState*
static uint8_t gHeld[512];

static int (*gGetFrameCount)(void);
static float gDx, gDy, gPx, gPy;
static int gMouseAxisFrame = -1;
static float gPosX, gPosY, gScrollX, gScrollY;
static int gSW, gSH;
static float gScaleX = 1.f, gScaleY = 1.f;
static int gScaleReady;
static uint8_t gSwallowedBtn[8];

extern "C" int DobbyHook(void* address, void* replacement, void** origin);

static float (*orig_getAxis)(void *);
static float (*orig_getAxisRaw)(void *);
static void (*orig_getMousePosition)(GcVec3 *);
static bool (*orig_getMousePresent)(void);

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

static int PatchFalse(void *klass, const char *name) {
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, name, 0, NULL, &m) || !m.info) return 0;
    const uintptr_t real = RealCode(m);
    if (!real) return 0;
    const uint32_t w[2] = { 0x52800000u, 0xD65F03C0u };  // mov w0,#0 ; ret
    return Il2CppPagePatch((void *)real, w, 2);
}

static int Hook(void *klass, const char *name, int argc, void *repl, void **origOut) {
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, name, argc, NULL, &m) || !m.info) {
        DmLog("gcin: 未找到 %s", name);
        return 0;
    }
    const uintptr_t real = RealCode(m);
    void *origin = NULL;
    if (!real || DobbyHook((void *)real, repl, &origin) != 0 || !origin) {
        DmError("gcin: hook %s 失败", name);
        return 0;
    }
    if (origOut) *origOut = origin;
    DmLog("gcin: hook %-22s dobby code=%p orig=%p", name, (void*)real, origin);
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

static int ResolveState(void) {
    if (gState) return 1;
    void *input = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Input");
    if (!input) return 0;
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(input, "GetKey", 1, NULL, &m) || !m.info || !m.code) return 0;
    void *body = (void *)Il2CppFollowBranches((uintptr_t)m.code);
    void *getter = FirstBLTarget(body);
    if (!getter || !Il2CppInText(&gInImg, (uintptr_t)getter, 4)) return 0;
    void *st = ((void *(*)(void))getter)();
    if (!st) return 0;
    gState = st;
    DmLog("gcin: UnityInputState=%p", st);

    void *timeCls = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Time");
    Il2CppMethod fm = { NULL, NULL };
    if (timeCls && Il2CppFindMethod(timeCls, "get_frameCount", 0, NULL, &fm) && fm.code)
        gGetFrameCount = (int (*)(void))Il2CppFollowBranches((uintptr_t)fm.code);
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

static void GcSetMouseScrollDelta(float x, float y) {
    if (!gState) return;
    float *sd = (float *)((uint8_t *)gState + 0xC8);
    sd[0] = x;
    sd[1] = y;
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

static float GcTakeMouseAxis(int y) {
    const int frame = gGetFrameCount ? gGetFrameCount() : -1;
    if (frame != gMouseAxisFrame) {
        gMouseAxisFrame = frame;
        gPx = gDx; gPy = gDy;
        gDx = gDy = 0;
    }
    return y ? gPy : gPx;
}

static void GcClearMouseAxis(void) {
    gDx = gDy = 0;
    gPx = gPy = 0;
    gMouseAxisFrame = -1;
}

static int GcPointerWants(void) {
    return Il2CppCursorWantsLock();
}
static void GcPointerLost(void) {
    ReleaseAllKeys();
    memset(gSwallowedBtn, 0, sizeof gSwallowedBtn);
    GcClearMouseAxis();
}
static void GcPointerGained(void) {
    GcClearMouseAxis();
    memset(gSwallowedBtn, 0, sizeof gSwallowedBtn);
    // Do not refresh from the engine here: its value can lag behind what the game
    // set through Cursor.set_visible/set_lockState and would undo the lock.
    if (GcPointerWants() && gSW > 0 && gSH > 0) {
        gPosX = (float)(gSW / 2);
        gPosY = (float)(gSH / 2);
    }
}
// 通用 Cursor 层每次同步后调用: 锁定时把 legacy 鼠标位置停在屏幕中心
static void GcAfterCursorSync(void) {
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

static void UpdateGameCursor(void);

static void ReapplyKeys(void) {
    UpdateGameCursor();
    // 不做 CGEventSourceKeyState 物理校验, 键保持到 keyUp/失焦.
    // 定时器只负责: 失焦时清空状态 (鼠标累积值也在里面清).
    // 只有 app 真的退到后台才清键(失焦兜底); 窗口暂时不是 key 不代表不能输入,
    // 否则按住的方向键会被这个 16ms 定时器反复清掉.
    if (!AppActive()) {
        if (gState) {
            uint32_t *cur = *(uint32_t **)((uint8_t *)gState + 0x68);
            if (cur) { memset(cur, 0, 0x15 * 4); memset(gHeld, 0, sizeof gHeld); }
        }
        GcClearMouseAxis();
        return;
    }
    if (!gState) return;
    // 引擎可能每帧重置 cur 位图, 每 16ms 重新写回按住键 (原参考实现同样这样做).
    for (int k = 0; k < 512; k++) if (gHeld[k]) WriteKeyState(k, true);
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
    DmLog("gcin: NSEvent 缩放 screen=%dx%d view=%.0fx%.0f -> %.3f/%.3f",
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
    if (gSW <= 0 || gSH <= 0) { if (dbg++ < 1) DmLog("gcin: screen size unknown"); return; }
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
}

// GetAxis / GetAxisRaw: 鼠标轴用我们的值, 其它轴(手柄摇杆等)转发回原实现.
static float AxisValueEx(void *nameObj, int raw) {
    char nm[64];
    if (StrChars(nameObj, nm, sizeof nm)) {
        if (!strcmp(nm, "MouseAxis1") || !strcmp(nm, "Mouse X")) return GcTakeMouseAxis(0);
        if (!strcmp(nm, "MouseAxis2") || !strcmp(nm, "Mouse Y")) return GcTakeMouseAxis(1);
        if (!strcmp(nm, "MouseAxis3") || !strcmp(nm, "Mouse ScrollWheel")) {
            const float v = gScrollY;
            gScrollX = gScrollY = 0;
            return v;
        }
    }
    // 未命中的轴转发回原实现.
    if (raw) return orig_getAxisRaw ? orig_getAxisRaw(nameObj) : 0.f;
    return orig_getAxis ? orig_getAxis(nameObj) : 0.f;
}

static float AxisValue(void *nameObj, void *) { return AxisValueEx(nameObj, 0); }

static float AxisValueRaw(void *nameObj, void *) { return AxisValueEx(nameObj, 1); }

static void MousePosRef(GcVec3 *out) {
    if (out) { out->x = gPosX; out->y = gPosY; out->z = 0.f; }
}

static bool MousePreRef(void *) { return true; }

static void InstallInputSource(void) {
    static int installed;
    if (installed) return;
    installed = 1;
    Class nseCls = NSClassFromString(@"NSEvent");
    SEL addSel = NSSelectorFromString(@"addLocalMonitorForEventsMatchingMask:handler:");
    if (!nseCls || ![nseCls respondsToSelector:addSel]) {
        DmLog("gcin: 无 NSEvent monitor");
        return;
    }

    id (^blk)(id) = ^id(id ev) {
        if (!ActiveWindow()) { GcClearMouseAxis(); return ev; }
        @try {
            const long t = ((long(*)(id, SEL))objc_msgSend)(ev, NSSelectorFromString(@"type"));
            switch (t) {
                case 1: case 2: {
                    // 只有指针锁定(3D 场景)才写UnityInputState; 未锁定(UI)时直接放行,
                    // 让系统合成 UITouch, 否则同一次点击会同时走两条通道 -> 穿透到下层 UI.
                    if (!Il2CppPointerIsLocked()) { UpdatePosFromCursor(); break; }
                    const BOOL down = (t == 1);
                    SendKey(323, down);
                    if (down) { gSwallowedBtn[0] = 1; return nil; }
                    // 只有"按下被吞过"才吞抬起; 否则系统会收不到抬起, 触摸卡在按下
                    if (gSwallowedBtn[0]) { gSwallowedBtn[0] = 0; return nil; }
                    break;
                }
                case 3: case 4: {
                    if (t == 3) {
                        SendKey(324, true);
                        gSwallowedBtn[1] = 1;
                        return nil;
                    }
                    SendKey(324, false);
                    if (gSwallowedBtn[1]) { gSwallowedBtn[1] = 0; return nil; }
                    return nil;
                }
                case 25: case 26: {
                    if (t == 25) {
                        SendKey(325, true);
                        gSwallowedBtn[2] = 1;
                        return nil;
                    }
                    SendKey(325, false);
                    if (gSwallowedBtn[2]) { gSwallowedBtn[2] = 0; return nil; }
                    return nil;
                }
                case 22: {
                    const float sdx = (float)EvDouble(ev, @"scrollingDeltaX");
                    const float sdy = (float)EvDouble(ev, @"scrollingDeltaY");
                    GcSetMouseScrollDelta(sdx, sdy);
                    gScrollX = sdx;
                    gScrollY = sdy;
                    break;
                }
                case 5: case 6: case 7: {
                    if (Il2CppPointerShouldSkipMove()) {
                        GcClearMouseAxis();
                        if (!Il2CppPointerIsLocked()) UpdatePosFromCursor();
                        break;
                    }
                    const double dx = EvDouble(ev, @"deltaX");
                    const double dy = EvDouble(ev, @"deltaY");
                    if (!Il2CppPointerIsLocked()) UpdatePosFromCursor();
                    if (Il2CppPointerIsLocked()) {
                        if (!gScaleReady) ResolveMouseScale();
                        gDx += (float)(dx * gScaleX);
                        gDy += (float)(-dy * gScaleY);
                    } else {
                        GcClearMouseAxis();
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
    DmLog("gcin: NSEvent monitor %s", mon ? "已安装" : "安装失败");
}

constexpr unsigned char GcCursorPNG[] = {
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x40,
  0x08, 0x06, 0x00, 0x00, 0x00, 0xaa, 0x69, 0x71, 0xde, 0x00, 0x00, 0x05,
  0x46, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0xed, 0x5a, 0x6d, 0x68, 0x5b,
  0x55, 0x18, 0x8e, 0x5a, 0x9d, 0x58, 0x15, 0x57, 0xd8, 0x40, 0xfc, 0x2a,
  0x32, 0x33, 0x17, 0x8b, 0x9d, 0xc3, 0x4c, 0x98, 0x4b, 0xcd, 0xa4, 0xb0,
  0x4a, 0x91, 0x40, 0x19, 0x13, 0x57, 0x74, 0x06, 0xc2, 0xac, 0x3a, 0xe6,
  0xd7, 0x88, 0xa2, 0x66, 0x0c, 0xb4, 0xe4, 0x4f, 0xd7, 0x81, 0xfb, 0xd1,
  0x8a, 0xb1, 0xf9, 0x53, 0x95, 0x41, 0xfd, 0xc0, 0xfc, 0xd8, 0xac, 0x54,
  0xc6, 0x14, 0xea, 0x62, 0x85, 0xcc, 0xa9, 0x2d, 0xd1, 0x6c, 0x61, 0xf3,
  0xb6, 0x49, 0x4c, 0xda, 0xac, 0x59, 0x92, 0xa6, 0x49, 0x73, 0x3c, 0xef,
  0xf5, 0xdc, 0xcb, 0xcd, 0xcd, 0xbd, 0xb9, 0x37, 0x35, 0x37, 0x27, 0x94,
  0xfb, 0xc0, 0x03, 0xa5, 0x4d, 0x9b, 0xf7, 0x79, 0x7a, 0xde, 0xe7, 0xbc,
  0x6f, 0x12, 0x83, 0x41, 0x87, 0xc1, 0x60, 0x34, 0x1a, 0xd7, 0x01, 0x69,
  0xd7, 0x41, 0x0d, 0xc4, 0x80, 0x73, 0x98, 0xfd, 0x98, 0xed, 0xb4, 0xeb,
  0xa1, 0x02, 0x10, 0xdf, 0xdd, 0xf5, 0x78, 0xd4, 0x6a, 0xb5, 0x46, 0xf0,
  0xd7, 0xe3, 0x98, 0x76, 0xcc, 0x16, 0xda, 0x75, 0xd5, 0x0d, 0xf0, 0x9f,
  0xb7, 0x76, 0x6c, 0x8d, 0xe4, 0xe2, 0x5f, 0x15, 0x27, 0x26, 0x26, 0xb2,
  0x0e, 0x87, 0x23, 0x8e, 0xbf, 0x77, 0x11, 0x73, 0x08, 0x73, 0x17, 0xed,
  0xfa, 0xea, 0x02, 0xf8, 0xcf, 0x4f, 0x7c, 0xb1, 0x3f, 0x8b, 0x92, 0x9f,
  0x21, 0x84, 0x56, 0x50, 0x38, 0x1c, 0xce, 0xbb, 0xdd, 0xee, 0xa4, 0xd9,
  0x6c, 0x9e, 0xc3, 0x3f, 0x9b, 0xc2, 0x7c, 0x13, 0xf3, 0x1e, 0xda, 0x75,
  0x6a, 0x06, 0x38, 0xf6, 0x8e, 0xe7, 0x3b, 0xe2, 0x28, 0xf2, 0x36, 0x42,
  0xc9, 0x51, 0x84, 0x8a, 0x39, 0x04, 0xc8, 0x64, 0x32, 0xc5, 0xb1, 0xb1,
  0xb1, 0xb4, 0xcd, 0x66, 0x8b, 0xe1, 0xc7, 0x30, 0x98, 0x27, 0x31, 0x6d,
  0x6b, 0x2e, 0x38, 0xa1, 0xe7, 0xe1, 0xd8, 0x87, 0xa7, 0x0e, 0xe6, 0x59,
  0x13, 0x12, 0xc3, 0xbc, 0x09, 0x1c, 0x02, 0x81, 0x40, 0xce, 0xe9, 0x74,
  0xce, 0x9b, 0x4c, 0xa6, 0x59, 0xfc, 0xd8, 0xe9, 0x35, 0x17, 0x9c, 0xd0,
  0xf3, 0x6e, 0x57, 0x77, 0x92, 0x35, 0x80, 0x35, 0xe1, 0x04, 0xee, 0x86,
  0x45, 0x24, 0x46, 0x22, 0x91, 0x58, 0xf1, 0x78, 0x3c, 0x29, 0x12, 0x9a,
  0xcc, 0x9a, 0x09, 0x4e, 0x08, 0x3c, 0xf3, 0xa3, 0x6d, 0x73, 0x99, 0xf0,
  0xe1, 0x22, 0x6f, 0x42, 0xfc, 0x98, 0xa4, 0x09, 0x80, 0x42, 0xa1, 0x80,
  0x04, 0xa1, 0xc9, 0xac, 0x89, 0xe0, 0x84, 0xc0, 0x1b, 0x1b, 0x79, 0x36,
  0xcd, 0x1b, 0x00, 0x8c, 0xf5, 0x23, 0x94, 0x8f, 0x49, 0x9a, 0xc0, 0x41,
  0x14, 0x9a, 0x0c, 0x09, 0xce, 0x23, 0x98, 0xaf, 0x62, 0xee, 0xc5, 0xec,
  0xc4, 0xdc, 0x0e, 0x41, 0x8a, 0xd9, 0x4c, 0x5b, 0xa7, 0x2c, 0x20, 0xed,
  0x6d, 0xdd, 0xdb, 0x63, 0x25, 0x06, 0x70, 0x26, 0x2c, 0xff, 0x5d, 0xd1,
  0x04, 0x99, 0xd0, 0x94, 0xe3, 0x65, 0x32, 0x80, 0x9d, 0x22, 0xc1, 0x7a,
  0xbc, 0x21, 0x0c, 0x23, 0x4f, 0xc8, 0x04, 0xbe, 0x3f, 0x90, 0x2b, 0x33,
  0x21, 0x7a, 0x04, 0x9b, 0x70, 0x49, 0xd1, 0x04, 0x0e, 0xa1, 0x50, 0x28,
  0xef, 0xf7, 0xfb, 0x97, 0x7c, 0x3e, 0x5f, 0xda, 0xeb, 0xf5, 0xa6, 0x06,
  0x07, 0x07, 0xaf, 0xba, 0x5c, 0xae, 0x05, 0xbb, 0xdd, 0x1e, 0x07, 0x83,
  0x2c, 0x16, 0x4b, 0x44, 0xc1, 0x24, 0x29, 0xc3, 0xee, 0xac, 0x87, 0x09,
  0x27, 0x9d, 0x87, 0x3a, 0xe7, 0xcb, 0x0c, 0xe0, 0x4c, 0xc8, 0x5e, 0x50,
  0x6d, 0x82, 0x1a, 0x44, 0xa3, 0xd1, 0x42, 0x30, 0x18, 0x5c, 0xae, 0x64,
  0x16, 0x69, 0xad, 0x71, 0xcd, 0xc5, 0x13, 0x03, 0x6c, 0x26, 0xd3, 0x83,
  0xb3, 0x89, 0x99, 0xd7, 0x57, 0x24, 0x4d, 0x88, 0xbc, 0x83, 0x4d, 0x38,
  0x5f, 0x53, 0x13, 0x2a, 0x62, 0xde, 0x87, 0xfa, 0x7a, 0xdb, 0x12, 0xd0,
  0x1e, 0xf5, 0x32, 0x00, 0x16, 0xa4, 0x69, 0xcf, 0xf1, 0x9e, 0x94, 0xb4,
  0x01, 0x84, 0xe9, 0x1f, 0xb5, 0x15, 0x5e, 0xcc, 0x23, 0x74, 0xf9, 0x3d,
  0x14, 0x3d, 0xd5, 0x54, 0x30, 0x6d, 0x31, 0xc2, 0xec, 0xd1, 0x5a, 0x17,
  0x03, 0x88, 0x09, 0xfd, 0xb0, 0x1f, 0x14, 0x98, 0xb7, 0xe4, 0x0d, 0x00,
  0x5e, 0xfb, 0x4e, 0x1b, 0xf1, 0xf9, 0x7f, 0x10, 0xfa, 0xa3, 0x13, 0xa1,
  0x49, 0x03, 0xf2, 0x1e, 0x5d, 0x9f, 0xaa, 0xdb, 0xf1, 0x17, 0x18, 0xd0,
  0x0e, 0xe1, 0xc3, 0xee, 0x07, 0x95, 0x0c, 0x00, 0x2e, 0xfa, 0x6a, 0x2b,
  0xfe, 0xda, 0xcf, 0x08, 0xfd, 0x72, 0x37, 0x2b, 0x1e, 0xd8, 0xfd, 0x64,
  0x6b, 0xb4, 0x6e, 0xc7, 0x5f, 0x64, 0xc2, 0x38, 0xbf, 0x1f, 0x28, 0x91,
  0x2c, 0x51, 0xff, 0x1b, 0x91, 0x21, 0x84, 0x7e, 0x6a, 0xe2, 0xc5, 0x5f,
  0xf8, 0xfc, 0xe6, 0x1c, 0xb9, 0x05, 0x5a, 0x69, 0x18, 0x00, 0xe3, 0x2d,
  0xc3, 0xef, 0x07, 0x8a, 0x26, 0x8c, 0x96, 0xed, 0x0f, 0xaa, 0x51, 0x48,
  0x21, 0xf4, 0xd7, 0x0b, 0xbc, 0x70, 0x8e, 0x1f, 0x1c, 0xdc, 0x98, 0xac,
  0xfb, 0xf1, 0x17, 0x18, 0xc0, 0x2e, 0x48, 0x25, 0xfb, 0x81, 0x12, 0x25,
  0x96, 0x28, 0x45, 0x64, 0xff, 0x44, 0xe8, 0xfc, 0xd6, 0x32, 0xf1, 0xb9,
  0xb3, 0xd7, 0x15, 0xcd, 0x8f, 0x6c, 0x9a, 0xa3, 0x72, 0xfc, 0x05, 0x26,
  0x0c, 0x95, 0xed, 0x07, 0x8a, 0x26, 0x48, 0x2f, 0x51, 0x92, 0xc0, 0x57,
  0x1c, 0xf2, 0xdf, 0x51, 0x26, 0x1e, 0x38, 0x7e, 0xe2, 0xd6, 0x0c, 0xb5,
  0xe3, 0x2f, 0x30, 0x60, 0x17, 0x14, 0x51, 0xb6, 0x1f, 0x28, 0xb1, 0xc2,
  0x12, 0xc5, 0x82, 0x5c, 0x71, 0x52, 0xc2, 0x39, 0xf6, 0x3d, 0x73, 0x57,
  0x82, 0xda, 0xf1, 0x17, 0x99, 0x30, 0x25, 0xb9, 0x1f, 0x28, 0x51, 0x6e,
  0x89, 0x12, 0x5c, 0x71, 0x72, 0x14, 0xdc, 0xfd, 0xf4, 0x8e, 0xbf, 0xc0,
  0x00, 0x58, 0x52, 0x98, 0x90, 0xff, 0x15, 0x75, 0x61, 0x58, 0x69, 0x89,
  0x12, 0x5d, 0x71, 0x72, 0x24, 0x77, 0x3f, 0xdd, 0xe3, 0x2f, 0x30, 0x60,
  0x1f, 0x14, 0xe3, 0x3f, 0xed, 0x58, 0xaa, 0xda, 0x00, 0xe1, 0x12, 0x25,
  0xba, 0xe2, 0x2a, 0x91, 0xdc, 0xfd, 0xf4, 0x8f, 0x3f, 0x00, 0x17, 0xb2,
  0x0d, 0x0c, 0xf0, 0x8d, 0xf6, 0x56, 0x97, 0x03, 0x42, 0xce, 0x58, 0x55,
  0x09, 0x17, 0xdd, 0xfd, 0xf4, 0x8f, 0x3f, 0x80, 0x5c, 0x87, 0x8c, 0xf7,
  0xc3, 0x3d, 0x95, 0x77, 0x03, 0x39, 0x5e, 0xda, 0x8b, 0x85, 0x5d, 0xaf,
  0xda, 0x00, 0xf7, 0xa1, 0x0d, 0xc9, 0x86, 0x39, 0xfe, 0x1c, 0x70, 0x31,
  0xbf, 0x0d, 0xbe, 0xff, 0xf4, 0xd5, 0xaa, 0xc5, 0x5f, 0x79, 0x11, 0xa1,
  0x73, 0xeb, 0x54, 0x8b, 0x07, 0x7a, 0x5c, 0x2d, 0x5c, 0xff, 0x6f, 0xa3,
  0xad, 0x9b, 0x07, 0x2e, 0xc6, 0xe7, 0x3a, 0xbc, 0x7b, 0xa1, 0x2a, 0xf1,
  0xb3, 0x6f, 0xe0, 0xc0, 0xdb, 0x50, 0x95, 0x78, 0xe0, 0x95, 0x6f, 0x6e,
  0xcc, 0x13, 0x03, 0x9c, 0xb4, 0x75, 0xf3, 0xc0, 0xc5, 0x0c, 0xd8, 0x7b,
  0x77, 0xaa, 0xdb, 0x0b, 0x38, 0xfe, 0xba, 0xb9, 0x6a, 0xf1, 0x1c, 0x7b,
  0x76, 0xdf, 0x1b, 0x6b, 0x98, 0x10, 0x04, 0xe0, 0x62, 0xfa, 0xaa, 0x9a,
  0x05, 0x66, 0x3a, 0x56, 0x2d, 0x5e, 0xd4, 0x06, 0xda, 0xbf, 0x04, 0xa6,
  0x06, 0xb8, 0x90, 0x2e, 0xcb, 0x8e, 0xf6, 0x88, 0x16, 0xa1, 0xa7, 0xd0,
  0x06, 0xcf, 0xd1, 0xd6, 0xce, 0x02, 0x17, 0xb2, 0x09, 0x0a, 0xd2, 0x22,
  0xf4, 0x14, 0xda, 0xe0, 0x53, 0xda, 0xda, 0x59, 0xe0, 0x42, 0x9a, 0xe0,
  0x95, 0xd9, 0xe8, 0xef, 0xaf, 0x15, 0x6a, 0x1d, 0x7a, 0x0a, 0x6d, 0x70,
  0xb1, 0x61, 0xde, 0x47, 0xc0, 0x85, 0x9c, 0x0d, 0x4e, 0xbe, 0xbc, 0xac,
  0x45, 0xe8, 0x29, 0xb4, 0x41, 0x17, 0x6d, 0xed, 0x2c, 0x70, 0x21, 0x23,
  0xb2, 0xe3, 0xb0, 0x42, 0xe8, 0xfd, 0xf0, 0x71, 0x73, 0x36, 0xf4, 0xe5,
  0x4d, 0xf9, 0x55, 0xb6, 0xc1, 0x00, 0x6d, 0xed, 0x2c, 0x60, 0x29, 0x92,
  0x1c, 0x87, 0x2b, 0x84, 0xde, 0x99, 0xe1, 0xe6, 0x2c, 0x11, 0xc1, 0xbe,
  0xc1, 0x01, 0x2b, 0xee, 0xe4, 0x27, 0xb7, 0x2c, 0x55, 0xd9, 0x06, 0x01,
  0xda, 0xda, 0x59, 0xc0, 0x52, 0x54, 0x36, 0x0e, 0xcb, 0x84, 0x9e, 0x58,
  0xb8, 0x98, 0xb6, 0xce, 0xfb, 0x62, 0x5f, 0x0f, 0xdc, 0x9e, 0x86, 0x57,
  0x7d, 0x54, 0xb6, 0x01, 0xfd, 0xa9, 0x10, 0x8a, 0x28, 0x19, 0x87, 0x25,
  0x42, 0x4f, 0x49, 0xb8, 0x98, 0x96, 0xc7, 0xee, 0x8f, 0x0c, 0xbf, 0xdb,
  0xb2, 0x98, 0xf8, 0xf6, 0x86, 0x15, 0x85, 0x36, 0xa0, 0x3f, 0x15, 0xc2,
  0x52, 0x54, 0x32, 0x0e, 0x0b, 0x42, 0x4f, 0x41, 0xf8, 0x08, 0xe6, 0x43,
  0x64, 0xab, 0x74, 0x1a, 0xff, 0xfb, 0x3c, 0x41, 0xc9, 0x63, 0x1e, 0x6e,
  0x7b, 0x60, 0xf6, 0xe8, 0x4b, 0x1b, 0x17, 0xa4, 0x72, 0x82, 0xb4, 0x41,
  0x63, 0x4c, 0x85, 0x07, 0xf6, 0x77, 0x04, 0x85, 0xa1, 0xa7, 0x46, 0xb8,
  0xd4, 0xdf, 0x81, 0x09, 0x0f, 0x86, 0x1c, 0xb8, 0xe7, 0xc9, 0x55, 0xc7,
  0xff, 0x9e, 0x38, 0x27, 0x04, 0x6d, 0x40, 0x7f, 0x2a, 0xdc, 0xb7, 0x67,
  0xc7, 0x69, 0x08, 0xbd, 0x33, 0x1f, 0xdd, 0xb6, 0x2a, 0xe1, 0x52, 0x80,
  0x7b, 0x1e, 0xae, 0x3a, 0x48, 0x7b, 0x08, 0x3c, 0xa9, 0x9c, 0x20, 0xcf,
  0x45, 0x7f, 0x2a, 0x7c, 0x62, 0x67, 0xfb, 0xb1, 0x9e, 0xa7, 0x36, 0xd7,
  0x44, 0xb8, 0x1c, 0xc4, 0xad, 0x02, 0x39, 0x41, 0x5e, 0x21, 0xa2, 0x3f,
  0x15, 0xc2, 0x52, 0xa4, 0x95, 0x70, 0x99, 0xe7, 0x13, 0xb6, 0xca, 0x34,
  0xf5, 0xa9, 0x90, 0x1c, 0x55, 0xcd, 0x85, 0xcb, 0x3c, 0x37, 0xb4, 0x0a,
  0xdd, 0x8f, 0xe7, 0x91, 0xa5, 0xa8, 0xae, 0xc2, 0x75, 0xe8, 0xd0, 0xa1,
  0x43, 0x87, 0x0e, 0x1d, 0x3a, 0x74, 0xe8, 0xd0, 0xa1, 0x43, 0x87, 0x0e,
  0x1d, 0x3a, 0x74, 0xd4, 0x08, 0xff, 0x02, 0xc7, 0xf1, 0xe3, 0x06, 0x4c,
  0x71, 0x0c, 0xa5, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
  0x42, 0x60, 0x82
};

// ---------------- 游戏鼠标指针 (NSCursor 替换) ----------------
// 做法用 64x64 PNG 构造 NSCursor, 并把 [NSCursor set]
// 里对 arrowCursor 的设置替换成这只 cursor. 只在指针解锁(UI 模式)时启用.
// 图片来源: 同文件内 GcCursorPNG 数组 (64x64 PNG).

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
    CGImageRef image = CursorImageFromPNG([NSData dataWithBytes:GcCursorPNG
                                                          length:sizeof(GcCursorPNG)]);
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
            DmLog("gcin: cursor 已安装 (embedded)");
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
        if (gIl2CppApi.runtime_invoke && gIl2CppApi.object_unbox) {
            if (Il2CppFindMethod(scr, "get_width", 0, NULL, &mw) && mw.info) {
                void *exc = NULL;
                void *box = gIl2CppApi.runtime_invoke(mw.info, NULL, NULL, &exc);
                if (box && !exc) gSW = *(int *)gIl2CppApi.object_unbox(box);
            }
            if (Il2CppFindMethod(scr, "get_height", 0, NULL, &mh) && mh.info) {
                void *exc = NULL;
                void *box = gIl2CppApi.runtime_invoke(mh.info, NULL, NULL, &exc);
                if (box && !exc) gSH = *(int *)gIl2CppApi.object_unbox(box);
            }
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
    if (!input) { DmError("gcin: Input 类未就绪"); return 0; }
    if (!ResolveState()) { DmError("gcin: UnityInputState 未就绪"); return 0; }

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
    if (rewired < 2) { DmError("gcin: Rewired ConfigVars 未就绪 (%d)", rewired); return 0; }

    int hooks = 0;
    hooks += Hook(input, "GetAxis", 1, (void *)(uintptr_t)AxisValue, (void **)&orig_getAxis);
    hooks += Hook(input, "GetAxisRaw", 1, (void *)(uintptr_t)AxisValueRaw, (void **)&orig_getAxisRaw);
    hooks += Hook(input, "INTERNAL_get_mousePosition", 1, (void *)(uintptr_t)MousePosRef, (void **)&orig_getMousePosition);
    hooks += Hook(input, "get_mousePresent", 0, (void *)(uintptr_t)MousePreRef, (void **)&orig_getMousePresent);

    // 原神引擎静态链接进主程序, Cursor 方法没有 icall 槽位, 通用层会自动退回代码页跳板。
    if (!Il2CppCursorInstall(0, GcAfterCursorSync)) {
        DmError("gcin: Cursor 状态层安装失败");
        return 0;
    }
    if (hooks < 4) { DmLog("gcin: Input hooks 只装成 %d 个", hooks); return 0; }

    Il2CppTextInputObserve();     // 监听 UITextField/UITextView 焦点, 供 Il2CppTextInputFocused 判定
    ResolveScreenSize();
    InstallInputSource();
    InstallGameCursor();
    Il2CppPointerInstall(GcPointerWants, GcPointerLost, GcPointerGained);
    StartReapply();
    DmLog("gcin: 安装完成 hooks=%d rewired=%d", hooks, rewired);
    return 1;
}

static void DmGcInputRetry(int attempt) {
    if (Install()) return;
    if (attempt >= 60) { DmError("gcin: 重试 %d 次后放弃", attempt); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1ull * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ DmGcInputRetry(attempt + 1); });
}

void DmGcInputStart(void) {
    static int started;
    if (started) return;
    started = 1;
    if (!Il2CppFindMainImage(&gInImg) || !gInImg.textLo) {
        DmError("gcin: Image 不可用");
        return;
    }
    DmLog("gcin: PC Input 初始化");
    DmGcInputRetry(0);
}
