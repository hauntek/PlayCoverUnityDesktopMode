#include "runtime.h"
#import <Foundation/Foundation.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

@interface NSObject (ZZZMacMenu)
+ (id)sharedApplication;
- (id)mainMenu;
- (id)initWithTitle:(NSString *)title;
- (id)initWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key;
- (void)addItem:(id)item;
- (void)setSubmenu:(id)submenu;
- (void)setTarget:(id)target;
- (void)setState:(NSInteger)state;
- (void)setEnabled:(BOOL)enabled;
- (void)setAutoenablesItems:(BOOL)autoenablesItems;
@end

using Method = Il2CppMethod;

typedef struct {
    const void *type;
    const void *monitor;
    const void *bounds;
    uintptr_t length;
    void *items[];
} CameraArray;

typedef struct {
    const void *type;
    const void *monitor;
    int32_t length;
    uint16_t chars[];
} ManagedString;

typedef struct {
    Method cameras, target, name, instanceId;
    Method width, height, setWidth, setHeight, release, create, isCreated;
    Method activeAsset, getScale, configuredScale;
} Queries;


@interface ZZZRenderTargets : NSObject
@property(nonatomic) BOOL highQuality;
@property(nonatomic, strong) id qualityItem;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *rejectedTextures;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *resizedTextures;
- (void)toggleHighQuality:(id)item;
- (void)applyToCameraTargets;
- (void)update;
@end

static Queries queries;
static ZZZRenderTargets *controller;

static bool targetDimensions(NSString *name, int *width, int *height) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pattern = [NSRegularExpression regularExpressionWithPattern:
            @"^RTUnit[0-9]+,(?:UIMainPageBG3DModelController|UIGalgamePageController)_([0-9]{3,4})x([0-9]{3,4})_ARGB32$"
            options:0 error:NULL];
    });
    NSTextCheckingResult *match = [pattern firstMatchInString:name options:0 range:NSMakeRange(0, name.length)];
    if (match == nil) {
        return false;
    }
    *width = [[name substringWithRange:[match rangeAtIndex:1]] intValue];
    *height = [[name substringWithRange:[match rangeAtIndex:2]] intValue];
    return *width > 0 && *height > 0;
}

static Method lookupMethod(const char *assembly,
                           const char *ns, const char *type, const char *name, int arity) {
    Method result = {0};
    void *klass = Il2CppClass(assembly, ns, type);
    if (klass != NULL) {
        Il2CppFindMethod(klass, name, arity, NULL, &result);
    }
    return result;
}

static Method methodFor(const char *type, const char *name, int arity) {
    return lookupMethod("UnityEngine.CoreModule.dll", "UnityEngine", type, name, arity);
}

static Method urpMethod(const char *type, const char *name, int arity) {
    return lookupMethod("Unity.RenderPipelines.Universal.Runtime.dll",
                        "UnityEngine.Rendering.Universal", type, name, arity);
}

static bool resolveQueries(void) {
    queries = (Queries){
        .cameras = methodFor("Camera", "get_allCameras", 0),
        .target = methodFor("Camera", "get_targetTexture", 0),
        .name = methodFor("Object", "get_name", 0),
        .instanceId = methodFor("Object", "GetInstanceID", 0),
        .width = methodFor("RenderTexture", "get_width", 0),
        .height = methodFor("RenderTexture", "get_height", 0),
        .setWidth = methodFor("RenderTexture", "set_width", 1),
        .setHeight = methodFor("RenderTexture", "set_height", 1),
        .release = methodFor("RenderTexture", "Release", 0),
        .create = methodFor("RenderTexture", "Create", 0),
        .isCreated = methodFor("RenderTexture", "IsCreated", 0),
        .activeAsset = urpMethod("GraphicSettings", "get_UrpAsset", 0),
        .getScale = urpMethod("UniversalRenderPipelineAsset", "get_renderScale", 0),
        .configuredScale = urpMethod("GraphicSettings", "GetCurrentRenderScale", 0),
    };
    return queries.cameras.code && queries.target.code && queries.name.code && queries.instanceId.code &&
        queries.width.code && queries.height.code && queries.setWidth.code && queries.setHeight.code &&
        queries.release.code && queries.create.code && queries.isCreated.code && queries.activeAsset.code &&
        queries.getScale.code && queries.configuredScale.code;
}

static void *objectValue(Method method, void *object) {
    return ((void *(*)(void *, const void *))method.code)(object, method.info);
}

static int intValue(Method method, void *object) {
    return ((int (*)(void *, const void *))method.code)(object, method.info);
}

static bool boolValue(Method method, void *object) {
    return ((bool (*)(void *, const void *))method.code)(object, method.info);
}

static void setIntValue(Method method, void *object, int value) {
    ((void (*)(void *, int, const void *))method.code)(object, value, method.info);
}

static NSString *textureName(void *texture) {
    const ManagedString *name = (const ManagedString *)objectValue(queries.name, texture);
    if (name == NULL || name->length < 1 || name->length > 128) {
        return @"";
    }
    return [[NSString alloc] initWithCharacters:name->chars length:(NSUInteger)name->length];
}

static bool resizeTexture(void *texture, int width, int height) {
    ((void (*)(void *, const void *))queries.release.code)(texture, queries.release.info);
    setIntValue(queries.setWidth, texture, width);
    setIntValue(queries.setHeight, texture, height);
    return boolValue(queries.create, texture) && intValue(queries.width, texture) == width &&
        intValue(queries.height, texture) == height;
}

static bool setSceneHighQuality(BOOL enabled) {
    void *asset = ((void *(*)(const void *))queries.activeAsset.code)(queries.activeAsset.info);
    if (asset == NULL) {
        return false;
    }
    float configuredScale = ((float (*)(const void *))queries.configuredScale.code)(queries.configuredScale.info);
    return DmZzzSetRenderQuality(enabled, asset, configuredScale);
}

@implementation ZZZRenderTargets
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _rejectedTextures = [NSMutableSet set];
        _resizedTextures = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)toggleHighQuality:(id)item {
    BOOL enabled = !self.highQuality;
    if (!setSceneHighQuality(enabled)) {
        return;
    }
    self.highQuality = enabled;
    [item setState:enabled];
    [self.rejectedTextures removeAllObjects];
    [self applyToCameraTargets];
}

- (void)update {
    static bool ready;
    if (!ready && !(ready = resolveQueries())) {
        return;
    }
    [self.qualityItem setEnabled:DmZzzRenderQualityAvailable()];
    if (self.highQuality || self.resizedTextures.count != 0) {
        [self applyToCameraTargets];
    }
}

- (void)applyToCameraTargets {
    const CameraArray *cameras = ((const CameraArray *(*)(const void *))queries.cameras.code)(queries.cameras.info);
    if (cameras == NULL || cameras->bounds != NULL || cameras->length > 64) {
        return;
    }
    for (uintptr_t index = 0; index < cameras->length; ++index) {
        void *camera = cameras->items[index];
        void *texture = camera == NULL ? NULL : objectValue(queries.target, camera);
        if (texture == NULL) {
            continue;
        }
        int originalWidth = 0, originalHeight = 0;
        NSString *name = textureName(texture);
        if (!targetDimensions(name, &originalWidth, &originalHeight) || !boolValue(queries.isCreated, texture)) {
            continue;
        }
        int currentWidth = intValue(queries.width, texture), currentHeight = intValue(queries.height, texture);
        BOOL enabled = self.highQuality;
        NSNumber *identity = @(intValue(queries.instanceId, texture));
        if (enabled && (currentWidth != originalWidth || currentHeight != originalHeight)) {
            continue;
        }
        if ((!enabled && ![self.resizedTextures[identity] isEqualToString:name]) ||
            [self.rejectedTextures containsObject:identity]) {
            continue;
        }
        int width = enabled ? 2 * originalWidth : originalWidth;
        int height = enabled ? 2 * originalHeight : originalHeight;
        if (width == currentWidth && height == currentHeight) {
            [self.resizedTextures removeObjectForKey:identity];
            continue;
        }
        if (!resizeTexture(texture, width, height)) {
            resizeTexture(texture, currentWidth, currentHeight);
            [self.rejectedTextures addObject:identity];
        } else if (enabled) {
            self.resizedTextures[identity] = name;
        } else {
            [self.resizedTextures removeObjectForKey:identity];
        }
    }
}
@end

static NSArray<NSString *> *menuLabels(NSString *language) {
    NSString *tag = [[language ?: @"en" lowercaseString] stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
    NSArray<NSString *> *parts = [tag componentsSeparatedByString:@"-"];
    NSString *base = parts.firstObject;
    if ([base isEqualToString:@"zh"]) {
        return ([parts containsObject:@"hant"] || [parts containsObject:@"tw"] ||
                [parts containsObject:@"hk"] || [parts containsObject:@"mo"])
            ? @[@"渲染倍率", @"高畫質 (2×)"] : @[@"渲染倍率", @"高画质 (2×)"];
    }
    NSDictionary<NSString *, NSArray<NSString *> *> *localized = @{
        @"en": @[@"Render Scale", @"High Quality (2×)"],
        @"ja": @[@"レンダリング倍率", @"高画質 (2×)"],
        @"ko": @[@"렌더링 배율", @"고화질 (2×)"],
        @"de": @[@"Render-Skalierung", @"Hohe Qualität (2×)"],
        @"es": @[@"Escala de renderizado", @"Calidad alta (2×)"],
        @"fr": @[@"Échelle de rendu", @"Qualité élevée (2×)"],
        @"id": @[@"Skala Render", @"Kualitas Tinggi (2×)"],
        @"pt": @[@"Escala de renderização", @"Qualidade alta (2×)"],
        @"ru": @[@"Масштаб рендеринга", @"Высокое качество (2×)"],
        @"th": @[@"สเกลการเรนเดอร์", @"คุณภาพสูง (2×)"],
        @"vi": @[@"Tỷ lệ kết xuất", @"Chất lượng cao (2×)"],
    };
    return localized[base] ?: localized[@"en"];
}

static BOOL installMenu(void) {
    id app = [NSClassFromString(@"NSApplication") sharedApplication];
    id bar = [app mainMenu];
    Class menuClass = NSClassFromString(@"NSMenu"), itemClass = NSClassFromString(@"NSMenuItem");
    if (bar == nil || menuClass == Nil || itemClass == Nil) {
        return NO;
    }
    NSArray<NSString *> *labels = menuLabels(NSLocale.preferredLanguages.firstObject);
    id menu = [[menuClass alloc] initWithTitle:labels[0]];
    id menuItem = [[itemClass alloc] initWithTitle:labels[0] action:NULL keyEquivalent:@""];
    id quality = [[itemClass alloc] initWithTitle:labels[1] action:@selector(toggleHighQuality:) keyEquivalent:@""];
    [menu setAutoenablesItems:NO];
    [quality setTarget:controller];
    [quality setEnabled:NO];
    [menu addItem:quality];
    controller.qualityItem = quality;
    [bar addItem:menuItem];
    [menuItem setSubmenu:menu];
    return YES;
}

void DmZzzRenderControlsStart(void) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        if (![bundle.bundleIdentifier isEqualToString:@"com.miHoYo.Nap"] ||
            ![[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"3.4.0"]) {
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            controller = [ZZZRenderTargets new];
            if (installMenu()) {
                [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(__unused NSTimer *timer) {
                    [controller update];
                }];
            }
        });
    }
}
