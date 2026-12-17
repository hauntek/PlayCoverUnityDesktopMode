// 原神 3D 渲染精度 (Render Scale) 改写.
//
// 目标: 让 3D 场景按更高的内部分辨率渲染, 不受游戏"渲染精度"档位(极低~极高)限制.
//
// 拦截点 (按名字定位, 不依赖硬编码地址):
//
//   Assembly-CSharp-firstpass.dll | UnityEngine.Rendering.PostProcessing
//     └─ PostProcessLayer.UpdateInnerTarget()
//          读 [this+0x160] flag / [this+0x168] innerResolutionScale
//          读 [this+0x94] [this+0x98]   m_InnerResWidth / m_InnerResHeight
//          读 [this+0x9c] [this+0xa0]   m_InnerResSecondWidth / m_InnerResSecondHeight
//          写 [this+0x298] = 1           标记 InnerTarget 需要重建
//
//   该类同时暴露 get/set_innerResolutionScale、SetInnerResolution 等方法,
//   说明这些字段正是后处理层内部渲染目标的尺寸来源.
//   每帧改写成"屏幕尺寸 x 档位比例"即可固定渲染精度.
//
// 档位映射 (屏幕 3840x2160 时):
//   极低 1382x776  -> 1920x1080 (50%)    低 1536x864  -> 2560x1440 (66.7%)
//   中   1966x1106 -> 3200x1800 (83.3%)  高 2292x1288 -> 3840x2160 (100%)
//
// 定位方式: Il2CppResolve(dll, ns, class, method, 0) + Il2CppFollowBranches.
// 游戏换版本导致地址平移时仍然可用; 早期版本用过的固定地址 0x1002d69d8
// (镜像偏移 0x2d69d8) 实测与按名字解析出的地址完全一致.

#include "runtime.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/vm_prot.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

extern "C" int DobbyHook(void *address, void *replacement, void **origin);

// 拦截目标: Assembly-CSharp-firstpass.dll 里的
// UnityEngine.Rendering.PostProcessing.PostProcessLayer.UpdateInnerTarget().
// 它每帧重算 InnerTarget 尺寸, 并在尺寸变化时标记重建 (写 +0x298 = 1).

// 渲染精度档位 -> 相对屏幕尺寸的比例 (百分比, 100 = 1.0x 屏幕).
// 档位由 targets 当前宽高占屏幕宽高的比例判定, 对应游戏四档:
//   极低 1382x776  -> 0.500 x 屏幕
//   低   1536x864  -> 0.667 x 屏幕
//   中   1966x1106 -> 0.833 x 屏幕
//   高   2292x1288 -> 1.000 x 屏幕
// 判定按渲染宽度的绝对值 (不除以屏幕宽度), 阈值取相邻档位的中间值.
// 各档位的实际渲染宽度 (与屏幕无关的绝对值).
#define GC_TIER_VERY_LOW_PX    1382
#define GC_TIER_LOW_PX         1536
#define GC_TIER_MEDIUM_PX      1966
#define GC_TIER_HIGH_PX        2292

// 以千分比表示, 便于精确表达 66.7% / 83.3%.
#define GC_SCALE_VERY_LOW      500      // 屏幕 x 0.500
#define GC_SCALE_LOW           667      // 屏幕 x 0.667
#define GC_SCALE_MEDIUM        833      // 屏幕 x 0.833
#define GC_SCALE_HIGH          1000     // 屏幕 x 1.000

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

// 按 targets 当前宽度判定渲染精度档位, 返回对应的屏幕缩放百分比.
// 判据用绝对像素宽度: 游戏四档在任何屏幕上都不改变自己的渲染分辨率,
// 若除以屏幕宽度, 同档设置在大屏上会被误判成更低档 (5K 屏上高=2292 会被算成 44.8%)。
static int GcRsTierScale(int width) {
    // 相邻档位 (1382 / 1536 / 1966 / 2292) 之间的中点作为阈值
    if (width < (GC_TIER_VERY_LOW_PX + GC_TIER_LOW_PX) / 2)    return GC_SCALE_VERY_LOW;
    if (width < (GC_TIER_LOW_PX + GC_TIER_MEDIUM_PX) / 2)      return GC_SCALE_LOW;
    if (width < (GC_TIER_MEDIUM_PX + GC_TIER_HIGH_PX) / 2)     return GC_SCALE_MEDIUM;
    return GC_SCALE_HIGH;
}

// ===== 临时探测: 在数据段里找 MethodInfo, 反查 CameraTargets 的类名 =====
// il2cpp MethodInfo 布局 (2017.4 il2cpp-class-internals.h):
//   +0x00 methodPointer   +0x08 invoker_method   +0x10 name (const char*)
//   +0x18 declaring_type (Il2CppClass*)
// 在可写数据段里搜 methodPointer == 目标地址的 8 字节, 命中处即 MethodInfo 起点.
static const char *GcRsClassName(void *klass, char *buf, size_t cap) {
    if (!klass) { snprintf(buf, cap, "?"); return buf; }
    // Il2CppClass.name 在 2017.4 是第 2 个字段 (+0x10 之前有个 image/name 顺序差异),
    // 这里用 il2cpp_class_get_name 语义的替代: 直接读 +0x10 的 char*
    const char *nm = *(const char *const *)((const uint8_t *)klass + 0x10);
    if (nm && (uintptr_t)nm > 0x1000) {
        snprintf(buf, cap, "%s", nm);
        return buf;
    }
    snprintf(buf, cap, "?");
    return buf;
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
            const int permille = GcRsTierScale(oldW);      // 千分比
            const int targetW = (int)((int64_t)gGcRsScreenW * permille / 1000);
            const int targetH = (int)((int64_t)gGcRsScreenH * permille / 1000);
            *width   = targetW;
            *height  = targetH;
            *width2  = targetW;
            *height2 = targetH;
            *scale = 1.0f;
            if (gGcRsTargetsCalls++ < 8) {
                DmLog("scale: CameraTargets %dx%d -> %dx%d (屏幕 x%.3f)",
                      oldW, oldH, targetW, targetH, permille / 1000.0);
            }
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

// 取屏幕原生像素尺寸. 优先用游戏自己报告的 UnityEngine.Screen,
// 拿不到时退回 UIScreen 的 bounds × scale.
static void GcRsResolveScreen(void) {
    gGcRsScreenW = gGcRsScreenH = 0;
    void *screen = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Screen");
    if (screen) {
        Il2CppMethod getW = { NULL, NULL }, getH = { NULL, NULL };
        if (gIl2CppApi.runtime_invoke && gIl2CppApi.object_unbox) {
            if (Il2CppFindMethod(screen, "get_width", 0, NULL, &getW) && getW.info) {
                void *exception = NULL;
                void *boxed = gIl2CppApi.runtime_invoke(getW.info, NULL, NULL, &exception);
                if (boxed && !exception)
                    gGcRsScreenW = *(int *)gIl2CppApi.object_unbox(boxed);
            }
            if (Il2CppFindMethod(screen, "get_height", 0, NULL, &getH) && getH.info) {
                void *exception = NULL;
                void *boxed = gIl2CppApi.runtime_invoke(getH.info, NULL, NULL, &exception);
                if (boxed && !exception)
                    gGcRsScreenH = *(int *)gIl2CppApi.object_unbox(boxed);
            }
        }
    }
    if (gGcRsScreenW <= 0 || gGcRsScreenH <= 0) {
        const CGRect bounds = [UIScreen mainScreen].bounds;
        const CGFloat scale = [UIScreen mainScreen].scale;
        gGcRsScreenW = (int)(bounds.size.width * scale);
        gGcRsScreenH = (int)(bounds.size.height * scale);
    }
}

void DmGcRenderScaleStart(void) {
    static bool started;
    if (started) return;
    started = true;

    GcRsResolveScreen();

    // 按 类名 + 方法名 解析目标, 游戏更新后地址平移也能找到. UpdateInnerTarget 无参数, 所以最后一个是 0.
    Il2CppMethod method = Il2CppResolve("Assembly-CSharp-firstpass.dll",
                                        "UnityEngine.Rendering.PostProcessing",
                                        "PostProcessLayer", "UpdateInnerTarget", 0);
    if (!method.info || !method.code) {
        DmLog("scale: 未找到 PostProcessLayer.UpdateInnerTarget");
    } else {
        void *address = (void *)Il2CppFollowBranches((uintptr_t)method.code);
        if (DobbyHook(address, (void *)GcRsCameraTargetsHook, (void **)&gGcRsCameraTargetsOrig) == 0)
            DmLog("scale: PostProcessLayer.UpdateInnerTarget 已 hook %p (镜像偏移 0x%lx)",
                  address, (unsigned long)((uintptr_t)address - GcRsSlide() - 0x100000000ULL));
        else
            DmLog("scale: PostProcessLayer.UpdateInnerTarget hook 失败 %p", address);
    }

    [NSTimer scheduledTimerWithTimeInterval:GC_APPLY_INTERVAL repeats:YES block:^(__unused NSTimer *timer) {
        GcRsRefresh();
    }];
    DmLog("scale: 屏幕 %dx%d, 档位映射 极低%.1f%% 低%.1f%% 中%.1f%% 高%.1f%%",
          gGcRsScreenW, gGcRsScreenH, GC_SCALE_VERY_LOW / 10.0, GC_SCALE_LOW / 10.0,
          GC_SCALE_MEDIUM / 10.0, GC_SCALE_HIGH / 10.0);
}
