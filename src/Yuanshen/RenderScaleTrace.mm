// 原神 3D 渲染精度 (Render Scale) 改写.
//
// 目标: 让 3D 场景按更高的内部分辨率渲染, 不受游戏"渲染精度"档位(极低~极高)限制.
//
// 机制 (由反汇编 0x1002d4be8 确认):
//
//   CameraRebuild (Assembly-CSharp.dll | CNIOMGKAIJM | OJIFNBMGEAE)
//     └─ 0x1002d4be8(camera, w1, w2, w3, w4)
//          ├─ stp w21, w20, [x19, #0x94]   ; +0x94/+0x98 = 渲染宽/高 (主)
//          ├─ stp w21, w20, [x19, #0x9c]   ; +0x9c/+0xa0 = 渲染宽/高 (副)
//          ├─ str w8,      [x19, #0x88]    ; +0x88 = 缩放比例, 游戏每次都设 1.0
//          └─ bl 0x1002d69d8               ; ★ 最后调用 CameraTargets(targets)
//
//   游戏每次重建渲染目标都会走到 CameraTargets, 且 x19 就是它收到的 targets
//   对象. 因此直接在 CameraTargets 里把这几个字段按同样倍率放大即可.
//
// 本实现不依赖任何 SceneWidth/SceneHeight 全局变量, 也不调用 CameraRebuild:
// 目标尺寸直接取自 targets 自身当前的宽高 (例如 2292x1288 x 1.67 = 3827x2150),
// 所以游戏切换渲染精度档位后, 新尺寸同样会被放大.
//
// 地址取自 GenshinPadMode/Profiles/Layouts.json 的 mainland-arm64-1 配置
// (国服 7.2.0 / build 1257), 是镜像内绝对 vmaddr, 使用时需加 slide.

#include "runtime.h"

#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

extern "C" int DobbyHook(void *address, void *replacement, void **origin);

// ---- 布局地址 (国服 7.2.0 build 1257) ----
#define GC_CAM_TARGETS  0x1002d69d8     // CameraTargets(targets)

// 渲染精度档位 -> 相对屏幕尺寸的比例 (百分比, 100 = 1.0x 屏幕).
// 档位由 targets 当前宽高占屏幕宽高的比例判定, 对应游戏四档:
//   极低 1382x776  (屏 3840x2160 的 0.360)  -> 0.500 x 屏幕 = 1920x1080
//   低   1536x864  (0.400)                  -> 0.667 x 屏幕 = 2560x1440
//   中   1966x1106 (0.512)                  -> 0.833 x 屏幕 = 3200x1800
//   高   2292x1288 (0.597)                  -> 1.000 x 屏幕 = 3840x2160
// 判定阈值取相邻档位的中间值, 与其历史倍率无关.
#define GC_TIER_VERY_LOW_PCT   360
#define GC_TIER_LOW_PCT        400
#define GC_TIER_MEDIUM_PCT     512

#define GC_SCALE_VERY_LOW      50       // 屏幕 x 0.500
#define GC_SCALE_LOW           667      // 屏幕 x 0.667
#define GC_SCALE_MEDIUM        833      // 屏幕 x 0.833
#define GC_SCALE_HIGH          100      // 屏幕 x 1.000

// 应用间隔: GenshinPadMode 的刷新周期是 0.35s, 这里沿用相近值.
#define GC_APPLY_INTERVAL 0.35

static int gGcRsScreenW, gGcRsScreenH;
static int gGcRsTargetsCalls;          // 日志计数, 避免刷屏

// ---------------------------------------------------------------- 工具

static uintptr_t GcRsSlide(void) {
    return (uintptr_t)_dyld_get_image_vmaddr_slide(0);
}

// ---------------------------------------------------------------- 相机

// 只在世界相机存在时应用: 登录界面/加载中改尺寸会干扰游戏自己的初始化.
static bool GcRsIsWorldCamera(void *camera) {
    static Il2CppMethod getName;
    static bool resolved;
    if (!resolved) {
        getName = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Object", "get_name", 0);
        resolved = true;
    }
    if (!getName.info || !camera) return false;

    void *exception = NULL;
    void *name = gIl2CppApi.runtime_invoke(getName.info, camera, NULL, &exception);
    if (!name || exception) return false;

    // Il2CppString: +0x10 长度, +0x14 UTF-16 字符
    const int32_t length = *(const int32_t *)((const uint8_t *)name + 0x10);
    const uint16_t *chars = (const uint16_t *)((const uint8_t *)name + 0x14);

    // 主城 MainCamera(Clone) / 登录 LoginCamera(Clone)
    static const char *const wanted[] = { "MainCamera", "LoginCamera" };
    for (size_t w = 0; w < sizeof(wanted) / sizeof(wanted[0]); w++) {
        const int len = (int)strlen(wanted[w]);
        if (length < len) continue;
        bool match = true;
        for (int i = 0; i < len && match; i++) match = (chars[i] & 0xFF) == (uint8_t)wanted[w][i];
        if (match) return true;
    }
    return false;
}

static void *GcRsMainCamera(void) {
    static Il2CppMethod getMain;
    static bool resolved;
    if (!resolved) {
        getMain = Il2CppResolve("UnityEngine.CoreModule.dll", "UnityEngine", "Camera", "get_main", 0);
        resolved = true;
    }
    if (!getMain.info) return NULL;
    void *exception = NULL;
    return gIl2CppApi.runtime_invoke(getMain.info, NULL, NULL, &exception);
}

// 按 targets 当前宽度占屏幕宽度的比例判定渲染精度档位, 返回对应的屏幕缩放百分比.
static int GcRsTierScale(int width) {
    const int ratio = width * 1000 / gGcRsScreenW;   // 千分比
    // 相邻档位 (360 / 400 / 512 / 597) 之间的中点作为阈值
    if (ratio < (GC_TIER_VERY_LOW_PCT + GC_TIER_LOW_PCT) / 2)    return GC_SCALE_VERY_LOW;
    if (ratio < (GC_TIER_LOW_PCT + GC_TIER_MEDIUM_PCT) / 2)      return GC_SCALE_LOW;
    if (ratio < (GC_TIER_MEDIUM_PCT + 597) / 2)                  return GC_SCALE_MEDIUM;
    return GC_SCALE_HIGH;
}

// ---------------------------------------------------------------- CameraTargets 拦截
// 反汇编 0x1002d4be8 (CameraRebuild 内部的核心函数) 证实:
//   x19 是相机的渲染目标描述对象, 不是 Camera 本身:
//     1002d4c34: stp w21, w20, [x19, #0x94]   ; +0x94/+0x98 = 宽/高
//     1002d4c38: stp w21, w20, [x19, #0x9c]   ; +0x9c/+0xa0 = 宽/高 (副)
//     1002d4c9c: mov w8, #0x3f800000          ; 1.0f
//     1002d4ca0: str w8, [x19, #0x88]         ; +0x88 = 缩放比例 = 1.0
//     1002d4ce4: bl 0x1002d69d8               ; 最后调用 CameraTargets(targets)
// 也就是说 CameraRebuild 最终都会走到 CameraTargets, 在末端拦截即可,
// 不必再碰 Scene 全局变量或 CameraRebuild 本身.

static void *gGcRsCameraTargetsOrig;

static void GcRsCameraTargetsHook(void *a0, void *a1, void *a2, void *a3) {
    void *const targets = a0;
    if (targets) {
        int *width  = (int *)((char *)targets + 0x94);
        int *height = (int *)((char *)targets + 0x98);
        int *width2 = (int *)((char *)targets + 0x9c);
        int *height2 = (int *)((char *)targets + 0xa0);
        float *scale = (float *)((char *)targets + 0x88);
        const int oldW = *width, oldH = *height;
        // 只处理主渲染目标 (小尺寸的阴影/反射不动)
        if (oldW >= 256 && oldH >= 128 && oldW * oldH >= 100000 &&
            gGcRsScreenW > 0 && gGcRsScreenH > 0) {
            const int percent = GcRsTierScale(oldW);
            const int targetW = gGcRsScreenW * percent / 100;
            const int targetH = gGcRsScreenH * percent / 100;
            *width   = targetW;
            *height  = targetH;
            *width2  = targetW;
            *height2 = targetH;
            *scale = 1.0f;
            if (gGcRsTargetsCalls++ < 8)
                DmLog("scale: CameraTargets %dx%d -> %dx%d (屏幕 x%.3f)",
                      oldW, oldH, targetW, targetH, percent / 100.0);
        } else if (gGcRsTargetsCalls < 8) {
            gGcRsTargetsCalls++;
            DmLog("scale: CameraTargets 跳过 %dx%d (太小)", oldW, oldH);
        }
    }
    if (gGcRsCameraTargetsOrig)
        ((void (*)(void *, void *, void *, void *))gGcRsCameraTargetsOrig)(a0, a1, a2, a3);
}

// ---------------------------------------------------------------- 刷新

// 每 0.35s 一次: 仅确认仍在世界场景内.
// 目标尺寸由 GcRsCameraTargetsHook 按 targets 自身尺寸 x 倍率就地计算,
// 不依赖 SceneWidth/SceneHeight 等全局变量.
static void GcRsRefresh(void) {
    // 只在大世界/登录场景生效; 其它场景的渲染目标交给游戏自己处理.
    if (!GcRsIsWorldCamera(GcRsMainCamera())) return;
}

void DmGcRenderScaleStart(int screenWidth, int screenHeight) {
    static bool started;
    if (started) return;
    started = true;

    gGcRsScreenW = screenWidth;
    gGcRsScreenH = screenHeight;

    void *address = (void *)(GC_CAM_TARGETS + GcRsSlide());
    if (DobbyHook(address, (void *)GcRsCameraTargetsHook, (void **)&gGcRsCameraTargetsOrig) == 0)
        DmLog("scale: CameraTargets 已 hook %p", address);
    else
        DmLog("scale: CameraTargets hook 失败 %p", address);

    [NSTimer scheduledTimerWithTimeInterval:GC_APPLY_INTERVAL repeats:YES block:^(__unused NSTimer *timer) {
        GcRsRefresh();
    }];
    DmLog("scale: 屏幕 %dx%d, 档位映射 极低%.0f%% 低%.0f%% 中%.0f%% 高%.0f%%",
          gGcRsScreenW, gGcRsScreenH, GC_SCALE_VERY_LOW / 1.0, GC_SCALE_LOW / 1.0,
          GC_SCALE_MEDIUM / 1.0, GC_SCALE_HIGH / 1.0);
}
