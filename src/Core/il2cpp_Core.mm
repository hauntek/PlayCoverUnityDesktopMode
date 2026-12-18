#include "runtime.h"
// 按函数形状解析锚点后的 API 表(不查偏移).

#import <Foundation/Foundation.h>
#import <objc/message.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <libkern/OSCacheControl.h>
#include <os/log.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <fcntl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/mman.h>

extern Il2CppImage gIl2CppFw;

// ===================== merged: il2cpp_Anchor.h =====================
// il2cpp 锚点定位 —— il2cpp_Core.mm 与 GenshinDesktopMode.mm 两套 FindAnchor 的合并版.
//
// 合并掉的三处差异:
//   1. 镜像来源. il2cpp_Core 只找 UnityFramework.framework/UnityFramework(绝区零);
//      原神没有这个 framework —— il2cpp 静态链进主程序 —— 它拿到的是未初始化的镜像.
//      合并后: UnityFramework 优先, 没有就回退主程序.
//   2. 扫描方式. GenshinDesktopMode 只认 LC_FUNCTION_STARTS, 缺这条加载命令就放弃;
//      合并后: LC_FUNCTION_STARTS 快路径 -> 整段 __TEXT 特征扫描兜底.
//   3. 判空依据. UnityFramework 的 __TEXT vmaddr 可以是 0, 不能拿它判断"镜像无效",
//      必须看运行期地址 textLo(两套原实现里只有 il2cpp_Core 注意到了这点).
//
// 本文件只负责"镜像 + 锚点", 不碰锚点之后的 API 偏移表: 两个游戏的表不同
// (绝区零 0x128 / 0x12c / 0x80 ...; 原神 0x120 / 0x124 / 0x7c ...), 由各自代码维护.
// 表项形状校验/自检仍在调用方, 本文件不调用任何游戏内函数.
//
// 头部实现(static inline): 两个项目 #include 同一份即可, 不需要改链接和构建参数.


#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/vm_prot.h>

#ifdef __cplusplus
extern "C" {
#endif

// 镜像来源. 原神(com.miHoYo.Yuanshen)属于 NAP_ANCHOR_IMG_MAIN.
#define NAP_ANCHOR_IMG_NONE            0
#define NAP_ANCHOR_IMG_UNITY_FRAMEWORK 1
#define NAP_ANCHOR_IMG_MAIN            2

typedef struct {
    const void* header;           // struct mach_header_64*
    intptr_t    slide;
    uintptr_t   textLo, textHi;   // __TEXT 运行期范围
    uintptr_t   dataLo, dataHi;   // 可写段范围
    uint64_t    textVM;           // __TEXT vmaddr(UnityFramework 可能为 0)
    const char* imagePath;        // dyld 路径, 仅日志
    int         kind;             // NAP_ANCHOR_IMG_*
} Il2CppAnchorImage;

// 可选日志回调: 传入一行已格式化的文本(不带换行). 不设置则静默.
typedef void (*Il2CppAnchorLogFn)(const char* msg);

static Il2CppAnchorLogFn gIl2CppAnchorLogFn;

static inline void Il2CppAnchorSetLog(Il2CppAnchorLogFn fn) { gIl2CppAnchorLogFn = fn; }

static inline void Il2CppAnchorLog(const char* fmt, ...) {
    if (!gIl2CppAnchorLogFn) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    gIl2CppAnchorLogFn(buf);
}

// LC_FUNCTION_STARTS 的 ULEB128 增量编码.
static inline uint64_t Il2CppAnchorUleb(const uint8_t** pp, const uint8_t* end) {
    uint64_t r = 0;
    int shift = 0;
    while (*pp < end) {
        const uint8_t b = *(*pp)++;
        r |= (uint64_t)(b & 0x7f) << shift;
        if (!(b & 0x80)) return r;
        shift += 7;
        if (shift >= 64) return UINT64_MAX;
    }
    return UINT64_MAX;
}

#ifdef __cplusplus
}
#endif

// ===================== merged: il2cpp_ApiResolve.h =====================
// il2cpp_ApiResolve.h —— 不查偏移表, 按"函数形状 + 相邻结构"解析锚点之后的 API.
//
// 用法:
//     UnityApi api;
//     if (UnityApiLocate(&api) >= 20) {
//         void* domain = api.domain_get();
//     }
//
// 原理: 锚点(13 条指令的函数)之后是一串 il2cpp API 小函数. 本文件用
// LC_FUNCTION_STARTS 把它们逐个列出来, 再按每个函数的机器码形状认领,
// 全程不引用任何 "anchor+0x120" 这样的绝对偏移:
//   - 纯形状: object_get_class / object_unbox / string_* / param_* / return_type+name
//   - 结构 motif: domain_get 后面跟 "mov x0,x1; b"; param_count 后面跟 "ldrb w8; cmp"
//   - 相邻关系: type_get_name 的 sub sp,#0x40 前导; class_get_type/image 是 domain_get
//     之前最近的 add/ldr getter
//   - 3 个 class_* 大函数没有唯一形状, 用"相邻 API 间距"(assembly_get_image +0x24 ...)
//     推导, 推导结果还要通过形状校验, 校验不过就留空, 不猜.
//
// 认不出的项保持 NULL, resolved 位图会标出来; 绝不把一个不确定的地址填进去.


#include <stdint.h>
#include <stddef.h>
#include <string.h>


#ifdef __cplusplus
extern "C" {
#endif

// 20 个 API 的位掩码
#define UAPI_DOMAIN_GET                 (1u << 0)
#define UAPI_DOMAIN_ASSEMBLY_OPEN       (1u << 1)
#define UAPI_ASSEMBLY_GET_IMAGE         (1u << 2)
#define UAPI_CLASS_FROM_NAME            (1u << 3)
#define UAPI_CLASS_GET_METHODS          (1u << 4)
#define UAPI_CLASS_GET_FIELD_FROM_NAME  (1u << 5)
#define UAPI_CLASS_GET_TYPE             (1u << 6)
#define UAPI_CLASS_GET_IMAGE            (1u << 7)
#define UAPI_METHOD_GET_NAME            (1u << 8)
#define UAPI_METHOD_GET_PARAM_COUNT     (1u << 9)
#define UAPI_METHOD_GET_PARAM           (1u << 10)
#define UAPI_METHOD_GET_RETURN_TYPE     (1u << 11)
#define UAPI_OBJECT_GET_CLASS           (1u << 12)
#define UAPI_OBJECT_NEW                 (1u << 13)
#define UAPI_OBJECT_UNBOX               (1u << 14)
#define UAPI_RUNTIME_INVOKE             (1u << 15)
#define UAPI_STRING_LENGTH              (1u << 16)
#define UAPI_STRING_CHARS               (1u << 17)
#define UAPI_STRING_NEW                 (1u << 18)
#define UAPI_TYPE_GET_NAME              (1u << 19)

typedef struct UnityApi {
    // 顺序与 il2cpp_Core 的 Il2CppApi 一致, 方便对照
    void* (*domain_get)(void);
    void* (*domain_assembly_open)(void* domain, const char* name);
    void* (*assembly_get_image)(void* assembly);
    void* (*class_from_name)(void* image, const char* namespaze, const char* name);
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

    uintptr_t anchor;     // 输入: 锚点地址
    uint32_t  resolved;   // 输出: UAPI_* 位图
} UnityApi;

#define UA_NONE ((uint32_t)0xFFFFFFFFu)
#define UAW(img, a, i) Il2CppInstr((uintptr_t)(a) + (uintptr_t)(i) * 4u)
#define UA_IS_B(w)   (((w) & 0xFC000000u) == 0x14000000u)
#define UA_IS_BL(w)  (((w) & 0xFC000000u) == 0x94000000u)
#define UA_IS_RET(w) ((w) == 0xd65f03c0u)

// ---- 函数入口 ----
typedef struct { uintptr_t addr; int thunk; } UaEntry;

static inline uintptr_t UaBody(const Il2CppAnchorImage* img, uintptr_t addr) {
    for (int i = 0; i < 6; i++) {
        if (!img || addr < img->textLo || addr + 4 > img->textHi)
            return img ? img->textHi - 4 : addr;   // 出界: 安全地址 (UAW 读不崩, 判据为假)
        const uint32_t w = Il2CppInstr(addr);
        if (!UA_IS_B(w)) break;
        int32_t imm = (int32_t)(w & 0x03FFFFFFu);
        if (imm & 0x02000000) imm -= 0x04000000;
        addr = (uintptr_t)((intptr_t)addr + (intptr_t)imm * 4);
    }
    return addr;
}

// 解码 LC_FUNCTION_STARTS, 取 [lo, hi) 内的函数入口.
static inline int UaCollectStarts(const Il2CppAnchorImage* img, uintptr_t lo, uintptr_t hi,
                                  uintptr_t* out, int cap) {
    if (!img || !img->header) return 0;
    const struct mach_header_64* mh = (const struct mach_header_64*)img->header;
    if (mh->magic != MH_MAGIC_64) return 0;

    struct { uint64_t vmaddr, fileoff, filesize; } segs[24];
    int ns = 0;
    uint32_t fsOff = 0, fsSize = 0;
    const uint8_t* p = (const uint8_t*)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command* lc = (const struct load_command*)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64* sg = (const struct segment_command_64*)lc;
            if (ns < 24) {
                segs[ns].vmaddr = sg->vmaddr;
                segs[ns].fileoff = sg->fileoff;
                segs[ns].filesize = sg->filesize;
                ns++;
            }
        } else if (lc->cmd == LC_FUNCTION_STARTS) {
            const struct linkedit_data_command* f = (const struct linkedit_data_command*)lc;
            fsOff = f->dataoff;
            fsSize = f->datasize;
        }
        p += lc->cmdsize;
    }
    if (!fsOff || !fsSize) return 0;

    uintptr_t starts = 0;
    for (int i = 0; i < ns; i++) {
        if (fsOff >= segs[i].fileoff && fsOff < segs[i].fileoff + segs[i].filesize) {
            starts = (uintptr_t)(img->slide + (intptr_t)segs[i].vmaddr
                                 + (intptr_t)(fsOff - segs[i].fileoff));
            break;
        }
    }
    if (!starts) return 0;

    const uint8_t* q = (const uint8_t*)starts;
    const uint8_t* end = q + fsSize;
    uint64_t cum = 0;
    int n = 0;
    while (q < end) {
        const uint64_t d = Il2CppAnchorUleb(&q, end);
        if (d == UINT64_MAX) break;
        cum += d;
        const uintptr_t fn = (uintptr_t)(img->slide + (intptr_t)img->textVM + (intptr_t)cum);
        if (fn < lo) continue;
        if (fn >= hi) break;
        if (n < cap) out[n++] = fn;
    }
    return n;
}

// ---- 形状 ----
static inline int UaMovX1B(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    return UAW(img, t, 0) == 0xaa0103e0u && UA_IS_B(UAW(img, t, 1));
}

static inline int UaLdrbW0Ret(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    return (UAW(img, t, 0) & 0xFFC003FFu) == 0x39400000u && UA_IS_RET(UAW(img, t, 1));
}

static inline int UaObjectNew(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    return UAW(img, t, 0) == 0xa9bf7bfdu && UAW(img, t, 1) == 0x910003fdu
        && UA_IS_BL(UAW(img, t, 2)) && UAW(img, t, 3) == 0xa8c17bfdu && UA_IS_RET(UAW(img, t, 4));
}

static inline int UaRuntimeInvoke(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    return UAW(img, t, 3) == 0x928001e8u && UAW(img, t, 4) == 0x9a8803e8u;
}

// ldr x8,[x0,#X]; cbz x8; ldr x8,[x8,#Y] —— 返回 Y/8, 不是这个形状返回 -1
static inline int UaRetLike(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    const uint32_t w0 = UAW(img, t, 0), w1 = UAW(img, t, 1), w2 = UAW(img, t, 2);
    if ((w0 & 0xFFC00000u) != 0xF9400000u || (w0 & 31) != 8 || ((w0 >> 5) & 31) != 0) return -1;
    if ((w1 & 0x7F000000u) != 0x34000000u && (w1 & 0x7F000000u) != 0x35000000u) return -1;
    if ((w1 & 31) != 8) return -1;
    if ((w2 & 0xFFC00000u) != 0xF9400000u || (w2 & 31) != 8 || ((w2 >> 5) & 31) != 8) return -1;
    return (int)((w2 >> 10) & 0xFFF);
}

// Il2CppString 的 0x10/0x14 两个引擎一致, 用精确指令
static inline int UaStringLength(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    return UAW(img, t, 0) == 0xb9401000u && UA_IS_RET(UAW(img, t, 1));
}
static inline int UaStringChars(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    return UAW(img, t, 0) == 0x91005000u && UA_IS_RET(UAW(img, t, 1));
}

static inline int UaTypeName(const Il2CppAnchorImage* img, uintptr_t a) {
    (void)img;
    if (Il2CppInstr(a) != 0xd10103ffu) return 0;   // 必须是 inline 的 sub sp,#0x40
    return UAW(img, a, 1) == 0xa9024ff4u && UAW(img, a, 2) == 0xa9037bfdu;
}

// assembly_get_image: ldr x8,[x0,#X]; movz/movk 造 64 位常量; 合成; ret
// (原神/绝区零都把 image 指针做了异或/加法混淆, 所以不是简单的 ldr x0,[x0])
static inline int UaAssemblyGetImage(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    const uint32_t w0 = UAW(img, t, 0);
    if ((w0 & 0xFFC00000u) != 0xF9400000u || (w0 & 31) != 8 || ((w0 >> 5) & 31) != 0) return 0;
    if ((UAW(img, t, 1) & 0xFF800000u) != 0xD2800000u) return 0;          // movz
    for (int i = 2; i <= 4; i++)
        if ((UAW(img, t, i) & 0xFF800000u) != 0xF2800000u) return 0;      // movk
    const uint32_t w5 = UAW(img, t, 5);
    const uint32_t top = w5 >> 24;
    if (top != 0x8A && top != 0x8B && top != 0xAA && top != 0xCA && top != 0xEA) return 0;
    return UA_IS_RET(UAW(img, t, 6));
}

static inline int UaAddX0Ret(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    return (UAW(img, t, 0) & 0xFFC003FFu) == 0x91000000u && UA_IS_RET(UAW(img, t, 1));
}
static inline int UaLdrX0Ret(const Il2CppAnchorImage* img, uintptr_t a) {
    const uintptr_t t = UaBody(img, a);
    const uint32_t w = UAW(img, t, 0);
    return (w & 0xFFC00000u) == 0xF9400000u && (w & 31) == 0 && ((w >> 5) & 31) == 0
        && UA_IS_RET(UAW(img, t, 1));
}

static inline int UaFindEntry(const UaEntry* e, int n, uint32_t off, uintptr_t anchor) {
    for (int i = 0; i < n; i++)
        if ((uint32_t)(e[i].addr - anchor) == off) return i;
    return -1;
}

// 解析. 返回成功认出的 API 个数(0..20), api->resolved 是位图.
static inline int UnityApiResolve(UnityApi* api, const Il2CppAnchorImage* img, uintptr_t anchor) {
    if (!api || !img) return 0;
    memset(api, 0, sizeof *api);
    api->anchor = anchor;
    if (!anchor) { Il2CppAnchorLog("api: anchor 为空"); return 0; }

    UaEntry e[256];
    uintptr_t starts[256];
    const int ns = UaCollectStarts(img, anchor + 0x34, anchor + 0x320, starts, 256);
    int n = 0;
    for (int i = 0; i < ns; i++) {
        e[n].addr = starts[i];
        e[n].thunk = UA_IS_B(Il2CppInstr(starts[i]));
        n++;
    }
    if (n < 10) { Il2CppAnchorLog("api: 表项只有 %d 个, 放弃", n); return 0; }

    uint32_t o_domain = UA_NONE, o_asm_open = UA_NONE, o_asm_image = UA_NONE;
    uint32_t o_from_name = UA_NONE, o_methods = UA_NONE, o_field = UA_NONE;
    uint32_t o_type = UA_NONE, o_image = UA_NONE;
    uint32_t o_name = UA_NONE, o_rettype = UA_NONE, o_pcount = UA_NONE, o_param = UA_NONE;
    uint32_t o_getclass = UA_NONE, o_new = UA_NONE, o_unbox = UA_NONE, o_invoke = UA_NONE;
    uint32_t o_slen = UA_NONE, o_schars = UA_NONE, o_snew = UA_NONE, o_typename = UA_NONE;

    // 1) domain_get / domain_assembly_open: "mov x0,x1; b" 的前一项是 domain_get
    {
        int hit = -1, count = 0;
        for (int i = 1; i < n; i++) {
            if (!UaMovX1B(img, e[i].addr)) continue;
            count++;
            if (hit < 0 && e[i - 1].thunk) hit = i;
        }
        if (count == 1 && hit > 0) {
            o_asm_open = (uint32_t)(e[hit].addr - anchor);
            o_domain   = (uint32_t)(e[hit - 1].addr - anchor);
        }
    }

    // 2) string_length / string_chars / string_new: 连续三项
    for (int i = 0; i + 2 < n && o_slen == UA_NONE; i++) {
        if (!UaStringLength(img, e[i].addr)) continue;
        if (!UaStringChars(img, e[i + 1].addr)) continue;
        if (!e[i + 2].thunk) continue;
        o_slen   = (uint32_t)(e[i].addr - anchor);
        o_schars = (uint32_t)(e[i + 1].addr - anchor);
        o_snew   = (uint32_t)(e[i + 2].addr - anchor);
    }

    // 3) object_get_class / object_unbox: 2 条指令的唯一函数
    {
        int gc = -1, gu = -1, cgc = 0, cgu = 0;
        for (int i = 0; i < n; i++) {
            const uintptr_t b = UaBody(img, e[i].addr);
            if (UAW(img, b, 0) == 0xf9400000u && UA_IS_RET(UAW(img, b, 1))) { cgc++; if (gc < 0) gc = i; }
            if (UAW(img, b, 0) == 0x91004000u && UA_IS_RET(UAW(img, b, 1))) { cgu++; if (gu < 0) gu = i; }
        }
        if (cgc == 1 && gc >= 0) o_getclass = (uint32_t)(e[gc].addr - anchor);
        if (cgu == 1 && gu >= 0) o_unbox = (uint32_t)(e[gu].addr - anchor);
    }

    // 4) method_get_return_type / method_get_name: 同一族解码桩(读 +0x38 再读子结构).
    //    字段偏移和立即数每版都在换, 所以 imm 不可信.
    //    但表里 return_type 永远排在 name 前面.
    //    因此只按"成对 + 偏移小的当 rettype"来认, 与 imm 无关.
    {
        int cand[8], nc = 0;
        for (int i = 0; i < n && nc < 8; i++) {
            const int a = UaRetLike(img, e[i].addr);
            if (a >= 0 && a <= 2) cand[nc++] = i;
        }
        if (nc == 2 && cand[1] - cand[0] <= 5) {
            o_rettype = (uint32_t)(e[cand[0]].addr - anchor);
            o_name    = (uint32_t)(e[cand[1]].addr - anchor);
        } else if (nc != 0) {
            Il2CppAnchorLog("api: ret/name 候选 %d 个, 放弃配对", nc);
        }
    }

    // 5) method_get_param_count / method_get_param: 两者在 API 表里永远相邻
    //    param_count = name 之后第一个 "ldrb w0,[x0,#X]; ret", param = 它的下一项.
    {
        int hit = -1;
        if (o_name != UA_NONE) {
            const int ni = UaFindEntry(e, n, o_name, anchor);
            if (ni >= 0)
                for (int i = ni + 1; i + 1 < n; i++)
                    if (UaLdrbW0Ret(img, e[i].addr)) { hit = i; break; }
        }
        if (hit < 0) {
            // 兜底: 老版的三段式配对(要求全窗口唯一)
            int count = 0;
            for (int i = 0; i + 1 < n; i++) {
                if (!UaLdrbW0Ret(img, e[i].addr)) continue;
                const uintptr_t b1 = UaBody(img, e[i + 1].addr);
                if ((UAW(img, b1, 0) & 0xFFC00000u) != 0x39400000u || (UAW(img, b1, 0) & 31) != 8) continue;
                if ((UAW(img, b1, 1) & 0xFF000000u) != 0x6B000000u || (UAW(img, b1, 1) & 31) != 31) continue;
                count++;
                if (hit < 0) hit = i;
            }
            if (count != 1) hit = -1;
        }
        if (hit >= 0 && hit + 1 < n) {
            o_pcount = (uint32_t)(e[hit].addr - anchor);
            o_param  = (uint32_t)(e[hit + 1].addr - anchor);
        }
    }

    // 6) type_get_name: inline 的 sub sp,#0x40
    {
        int hit = -1, count = 0;
        for (int i = 0; i < n; i++) {
            if (UaTypeName(img, e[i].addr)) { count++; if (hit < 0) hit = i; }
        }
        if (count == 1 && hit >= 0) o_typename = (uint32_t)(e[hit].addr - anchor);
    }

    // 7) runtime_invoke: 同形状两份(字节相同), 取最后一份
    for (int i = 0; i < n; i++)
        if (UaRuntimeInvoke(img, e[i].addr)) o_invoke = (uint32_t)(e[i].addr - anchor);

    // 8) object_new: get_class 之后 2..5 项
    if (o_getclass != UA_NONE) {
        const int gi = UaFindEntry(e, n, o_getclass, anchor);
        for (int j = gi + 2; j < gi + 6 && j < n; j++) {
            if (UaObjectNew(img, e[j].addr)) { o_new = (uint32_t)(e[j].addr - anchor); break; }
        }
    }

    // 9) assembly_get_image: 造 64 位常量的 getter. 同族有 4 个(image/assembly 的兄弟
    //    getter), 真身是表里最早的那个(其余在 0x148 之后), 取首个命中.
    for (int i = 0; i < n; i++) {
        if (UaAssemblyGetImage(img, e[i].addr)) {
            o_asm_image = (uint32_t)(e[i].addr - anchor);
            break;
        }
    }

    // 10) class_get_type / class_get_image: domain_get 之前最近的 add/ldr getter
    if (o_domain != UA_NONE) {
        for (int i = 0; i < n; i++) {
            const uint32_t off = (uint32_t)(e[i].addr - anchor);
            if (off >= o_domain) break;
            if (UaAddX0Ret(img, e[i].addr)) o_type = off;
            if (UaLdrX0Ret(img, e[i].addr)) o_image = off;
        }
        if (o_type != UA_NONE && o_image != UA_NONE && o_image < o_type) { o_type = UA_NONE; o_image = UA_NONE; }
    }

    // 11) class_from_name / class_get_field_from_name / class_get_methods:
    //     间距 (from_name = asm_image+0x24, field = from_name+0x0c, methods = field+0x04),
    //     每一项都用形状复核, 复核不过就留空.
    if (o_asm_image != UA_NONE) {
        const uint32_t cf = o_asm_image + 0x24;
        const int ci = UaFindEntry(e, n, cf, anchor);
        if (ci >= 0 && (UAW(img, UaBody(img, e[ci].addr), 0) & 0xFF800000u) == 0xD1000000u) {
            o_from_name = cf;
            const uint32_t ff = cf + 0x0c;
            const int fi = UaFindEntry(e, n, ff, anchor);
            if (fi >= 0) {
                o_field = ff;
                const uint32_t mf = ff + 0x04;
                const int mi = UaFindEntry(e, n, mf, anchor);
                if (mi >= 0) {
                    const uintptr_t mb = UaBody(img, e[mi].addr);
                    if (UAW(img, mb, 0) == 0xa9be4ff4u && UAW(img, mb, 1) == 0xa9017bfdu
                        && UAW(img, mb, 2) == 0x910043fdu) {
                        o_methods = mf;
                    }
                }
            }
        }
    }

#define UA_FN(off, type) ((type)(uintptr_t)(api->anchor + (uintptr_t)(off)))
#define UA_TAKE(bit, off, field, type) \
    do { if ((off) != UA_NONE) { api->field = UA_FN((off), type); api->resolved |= (bit); } } while (0)

    UA_TAKE(UAPI_DOMAIN_GET,                o_domain,     domain_get,                void* (*)(void));
    UA_TAKE(UAPI_DOMAIN_ASSEMBLY_OPEN,      o_asm_open,   domain_assembly_open,      void* (*)(void*, const char*));
    UA_TAKE(UAPI_ASSEMBLY_GET_IMAGE,        o_asm_image,  assembly_get_image,        void* (*)(void*));
    UA_TAKE(UAPI_CLASS_FROM_NAME,           o_from_name,  class_from_name,           void* (*)(void*, const char*, const char*));
    UA_TAKE(UAPI_CLASS_GET_METHODS,         o_methods,    class_get_methods,         const void* (*)(void*, void**));
    UA_TAKE(UAPI_CLASS_GET_FIELD_FROM_NAME, o_field,      class_get_field_from_name, void* (*)(void*, const char*));
    UA_TAKE(UAPI_CLASS_GET_TYPE,            o_type,       class_get_type,            void* (*)(void*));
    UA_TAKE(UAPI_CLASS_GET_IMAGE,           o_image,      class_get_image,           void* (*)(void*));
    UA_TAKE(UAPI_METHOD_GET_NAME,           o_name,       method_get_name,           const char* (*)(const void*));
    UA_TAKE(UAPI_METHOD_GET_PARAM_COUNT,    o_pcount,     method_get_param_count,    uint32_t (*)(const void*));
    UA_TAKE(UAPI_METHOD_GET_PARAM,          o_param,      method_get_param,          const void* (*)(const void*, uint32_t));
    UA_TAKE(UAPI_METHOD_GET_RETURN_TYPE,    o_rettype,    method_get_return_type,    void* (*)(const void*));
    UA_TAKE(UAPI_OBJECT_GET_CLASS,          o_getclass,   object_get_class,          void* (*)(void*));
    UA_TAKE(UAPI_OBJECT_NEW,                o_new,        object_new,                void* (*)(void*));
    UA_TAKE(UAPI_OBJECT_UNBOX,              o_unbox,      object_unbox,              void* (*)(void*));
    UA_TAKE(UAPI_RUNTIME_INVOKE,            o_invoke,     runtime_invoke,            void* (*)(const void*, void*, void**, void**));
    UA_TAKE(UAPI_STRING_LENGTH,             o_slen,       string_length,             int32_t (*)(void*));
    UA_TAKE(UAPI_STRING_CHARS,              o_schars,     string_chars,              const uint16_t* (*)(void*));
    UA_TAKE(UAPI_STRING_NEW,                o_snew,       string_new,                void* (*)(const char*));
    UA_TAKE(UAPI_TYPE_GET_NAME,             o_typename,   type_get_name,             char* (*)(const void*));
#undef UA_TAKE
#undef UA_FN

    const int got = __builtin_popcount(api->resolved);
    Il2CppAnchorLog("api: 解析 %d/20 (anchor=%p)", got, (void*)anchor);
    return got;
}

#ifdef __cplusplus
}
#endif


// ===================== 日志 =====================
#ifdef DM_ENABLE_LOG
static FILE* gLogFile;
static char gLogPath[PATH_MAX];

const char* Il2CppLogPath(void) { return gLogPath; }

void Il2CppLogOpen(void) {
    if (gLogFile) return;
    const char* home = getenv("HOME");
    const char* candidates[3];
    static char p0[PATH_MAX], p1[PATH_MAX], p2[PATH_MAX];
    snprintf(p0, sizeof p0, "%s/Downloads/nap_dm.log", home ? home : "/tmp");
    snprintf(p1, sizeof p1, "%s/nap_dm.log", NSTemporaryDirectory().UTF8String);
    snprintf(p2, sizeof p2, "/tmp/nap_dm.log");
    candidates[0] = p0; candidates[1] = p1; candidates[2] = p2;
    for (int i = 0; i < 3; i++) {
        // 仅当上次运行留下的日志(5 秒未更新)才清空, 避免同一次启动里多个插件互相清掉
        struct stat st;
        if (stat(candidates[i], &st) == 0) {
            struct timeval now; gettimeofday(&now, NULL);
            if ((long)now.tv_sec - (long)st.st_mtime > 5) {
                FILE* w = fopen(candidates[i], "w");
                if (w) fclose(w);
            }
        }
        FILE* f = fopen(candidates[i], "a");
        if (f) { gLogFile = f; setvbuf(f, NULL, _IONBF, 0); snprintf(gLogPath, sizeof gLogPath, "%s", candidates[i]); break; }
    }
    Il2CppLog("=== nap dm %s ===\n", "boot");
    Il2CppLog("log path: %s\n", gLogPath[0] ? gLogPath : "(none)");
}

void Il2CppLog(const char* fmt, ...) {
    struct timeval tv; gettimeofday(&tv, NULL);
    struct tm tm; localtime_r(&tv.tv_sec, &tm);
    char ts[32];
    snprintf(ts, sizeof ts, "%02d:%02d:%02d.%03d ", tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000));
    char buf[2048];
    va_list ap; va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (gLogFile) { fputs(ts, gLogFile); fputs(buf, gLogFile); }
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, "[napdm] %{public}s", buf);
}
#endif // DM_ENABLE_LOG

// Always compiled: startup failures stay diagnosable without a debug build.
void Il2CppLogError(const char* fmt, ...) {
    char buf[1024];
    va_list ap; va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR, "[napdm] %{public}s", buf);
}

// ===================== Mach-O =====================
static void FillImage(const struct mach_header_64* mh, intptr_t slide, Il2CppImage* out) {
    memset(out, 0, sizeof *out);
    out->header = mh;
    out->slide = slide;
    const uint8_t* p = (const uint8_t*)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command* lc = (const struct load_command*)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64* sg = (const struct segment_command_64*)lc;
            uintptr_t lo = (uintptr_t)(slide + sg->vmaddr);
            uintptr_t hi = lo + sg->vmsize;
            if (!strcmp(sg->segname, "__TEXT")) {
                out->textLo = lo; out->textHi = hi;
                if (sg->fileoff == 0) out->textFileOff = 0;
            }
            if ((sg->initprot & VM_PROT_WRITE) && strncmp(sg->segname, "__DATA", 6) == 0) {
                if (!out->dataLo) out->dataLo = lo;
                out->dataHi = hi;
            }
        }
        p += lc->cmdsize;
    }
}

int Il2CppFindUnityFramework(Il2CppImage* out) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char* name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "/UnityFramework.framework/UnityFramework")) continue;
        const struct mach_header_64* mh = (const struct mach_header_64*)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        FillImage(mh, _dyld_get_image_vmaddr_slide(i), out);
        return 1;
    }
    return 0;
}

int Il2CppFindMainImage(Il2CppImage* out) {
    const struct mach_header_64* mh = (const struct mach_header_64*)_dyld_get_image_header(0);
    if (!mh || mh->magic != MH_MAGIC_64) return 0;
    FillImage(mh, _dyld_get_image_vmaddr_slide(0), out);
    return 1;
}

uint32_t Il2CppInstr(uintptr_t addr) { return *(const uint32_t*)addr; }

static int64_t SignExtend(uint64_t v, unsigned bits) {
    uint64_t sign = (uint64_t)1 << (bits - 1);
    return (int64_t)((v ^ sign) - sign);
}

uintptr_t Il2CppFollowBranches(uintptr_t addr) {
    for (int i = 0; i < 8; i++) {
        if (!Il2CppInText(&gIl2CppFw, addr, 4)) return 0;      // 跳出 text 就停 (避免读不可读内存)
        const uint32_t w = Il2CppInstr(addr);
        if ((w & 0xFC000000u) != 0x14000000u) return addr;   // 只跟 b, 不跟 bl/br
        addr += (uintptr_t)(SignExtend(w & 0x03FFFFFFu, 26) * 4);
    }
    return 0;
}

int Il2CppInText(const Il2CppImage* img, uintptr_t addr, size_t size) {
    return img->textLo && addr >= img->textLo && addr + size <= img->textHi;
}
int Il2CppInWritable(const Il2CppImage* img, uintptr_t addr, size_t size) {
    return img->dataLo && addr >= img->dataLo && addr + size <= img->dataHi;
}

// 整页 remap: mprotect 会被 ad-hoc 代码签名拒绝, 只能复制整页 -> 改写 -> 覆盖映射.
int Il2CppPagePatch(void* target, const uint32_t* words, size_t count) {
    size_t ps = vm_page_size;
    uintptr_t page = (uintptr_t)target & ~(uintptr_t)(ps - 1);
    size_t off = (uintptr_t)target - page, bytes = count * 4;
    if (off + bytes > ps) return 0;
    mach_vm_address_t copy = 0;
    if (mach_vm_allocate(mach_task_self(), &copy, ps, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return 0;
    mach_vm_size_t copied = 0;
    if (mach_vm_read_overwrite(mach_task_self(), page, ps, (mach_vm_address_t)copy, &copied) != KERN_SUCCESS
        || copied != ps) { mach_vm_deallocate(mach_task_self(), copy, ps); return 0; }
    memcpy((void*)(copy + off), words, bytes);
    sys_icache_invalidate((void*)copy, ps);
    if (mach_vm_protect(mach_task_self(), copy, ps, FALSE, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
        mach_vm_deallocate(mach_task_self(), copy, ps); return 0;
    }
    mach_vm_address_t dst = page;
    vm_prot_t cur = VM_PROT_NONE, max = VM_PROT_NONE;
    kern_return_t kr = mach_vm_remap(mach_task_self(), &dst, ps, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                                     mach_task_self(), copy, TRUE, &cur, &max, VM_INHERIT_COPY);
    mach_vm_deallocate(mach_task_self(), copy, ps);
    return kr == KERN_SUCCESS;
}

uintptr_t Il2CppScanText(const Il2CppImage* img, const uint32_t* words, const uint32_t* masks, size_t count) {
    if (!img->textLo || count == 0) return 0;
    const uint8_t* base = (const uint8_t*)img->textLo;
    size_t n = (size_t)(img->textHi - img->textLo);
    size_t first = words[0];
    size_t fmask = masks[0];
    for (size_t i = 0; i + count * 4 <= n; i += 4) {
        const uint32_t* p = (const uint32_t*)(base + i);
        if ((p[0] & fmask) != first) continue;
        size_t k = 1;
        for (; k < count; k++) if ((p[k] & masks[k]) != words[k]) break;
        if (k == count) return img->textLo + i;
    }
    return 0;
}

int64_t Il2CppSearchBytesInFile(const char* path, const void* needle, size_t len) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0) { close(fd); return -1; }
    void* map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (map == MAP_FAILED) return -1;
    int64_t found = -1;
    const uint8_t* base = (const uint8_t*)map;
    const uint8_t* pat = (const uint8_t*)needle;
    size_t limit = (size_t)st.st_size;
    if (limit >= len) {
        for (size_t i = 0; i + len <= limit; i++) {
            if (base[i] == pat[0] && memcmp(base + i, pat, len) == 0) { found = (int64_t)i; break; }
        }
    }
    munmap(map, (size_t)st.st_size);
    return found;
}

// ===================== il2cpp API 表 =====================
Il2CppApi gIl2CppApi;
void* gIl2CppAnchor;
int gIl2CppApiShift = -4;

// 原版 libUnityDesktopMode 的锚点特征: 13 条指令
static const uint32_t kAnchorSig[][2] = {
    {0xa9be4ff4,0xffffffff},{0xa9017bfd,0xffffffff},{0x910043fd,0xffffffff},
    {0xaa0003f3,0xffffffff},{0x90000001,0x9f00001f},{0x91000021,0xffc003ff},
    {0x52800000,0xffffffff},{0x94000000,0xfc000000},{0xaa1303e0,0xffffffff},
    {0x94000000,0xfc000000},{0xa9417bfd,0xffffffff},{0xa8c24ff4,0xffffffff},
    {0xd65f03c0,0xffffffff},
};

// 优先走 LC_FUNCTION_STARTS(只枚举函数入口, 快且准), 退路是整段扫描.
static uintptr_t FindAnchor(const Il2CppImage* img) {
    const struct mach_header_64* mh = (const struct mach_header_64*)img->header;
    uint64_t textVM = 0, vmSize = 0; uint32_t funcOff = 0, funcSize = 0;
    struct { uint64_t vmaddr, fileoff, filesize; } segs[24];
    int ns = 0;
    const uint8_t* p = (const uint8_t*)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command* lc = (const struct load_command*)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64* sg = (const struct segment_command_64*)lc;
            if (!strcmp(sg->segname, "__TEXT")) { textVM = sg->vmaddr; vmSize = sg->vmsize; (void)vmSize; }
            if (ns < 24) {
                segs[ns].vmaddr = sg->vmaddr; segs[ns].fileoff = sg->fileoff; segs[ns].filesize = sg->filesize;
                ns++;
            }
        } else if (lc->cmd == LC_FUNCTION_STARTS) {
            const struct linkedit_data_command* fs = (const struct linkedit_data_command*)lc;
            funcOff = fs->dataoff; funcSize = fs->datasize;
        }
        p += lc->cmdsize;
    }
    if (!img->textLo) return 0;   // __TEXT 的 vmaddr 可以是 0(UnityFramework 就是), 不能用它判空
    uint32_t words[13], masks[13];
    for (int i = 0; i < 13; i++) { words[i] = kAnchorSig[i][0]; masks[i] = kAnchorSig[i][1]; }

    if (funcOff && funcSize) {
        // __LINKEDIT 里的节: 运行期地址要按所在段的 fileoff 换算, 不能直接用 vmaddr + fileoff.
        uintptr_t starts = 0;
        for (int i = 0; i < ns; i++)
            if (funcOff >= segs[i].fileoff && funcOff < segs[i].fileoff + segs[i].filesize) {
                starts = (uintptr_t)(img->slide + segs[i].vmaddr + (funcOff - segs[i].fileoff));
                break;
            }
        if (!starts) return Il2CppScanText(img, words, masks, 13);
        const uint8_t* q = (const uint8_t*)starts, *end = q + funcSize;
        uint64_t cum = 0;
        while (q < end) {
            uint64_t off = Il2CppAnchorUleb(&q, end);
            if (off == UINT64_MAX) break;
            cum += off;
            uintptr_t fn = (uintptr_t)(img->slide + textVM + cum);
            if (!Il2CppInText(img, fn, 52)) break;
            int ok = 1;
            for (int i = 0; i < 13; i++) if ((Il2CppInstr(fn + i * 4) & masks[i]) != words[i]) { ok = 0; break; }
            if (ok) return fn;
        }
    }
    return Il2CppScanText(img, words, masks, 13);
}

int Il2CppApiSelfTest(void) {
    if (!gIl2CppApi.string_new || !gIl2CppApi.string_length || !gIl2CppApi.string_chars) return 0;
    void* s = gIl2CppApi.string_new("Test");
    if (!s) return 0;
    if (*(int32_t*)((uintptr_t)s + 0x10) != 4) return 0;
    const uint16_t* c = (const uint16_t*)((uintptr_t)s + 0x14);
    if (!(c[0] == 'T' && c[1] == 'e' && c[2] == 's' && c[3] == 't')) return 0;
    if (gIl2CppApi.string_length(s) != 4) return 0;
    const uint16_t* cc = gIl2CppApi.string_chars(s);
    return cc && cc[0] == 'T' && cc[1] == 'e' && cc[2] == 's' && cc[3] == 't';
}

// 锚点日志适配: 共享模块只回传一行已格式化的文本.
static void Il2CppAnchorLogLine(const char* msg) { (void)msg; Il2CppLog("%s\n", msg); }

// __TEXT 的 vmaddr: 按函数形状解析时要用它换算 LC_FUNCTION_STARTS 的地址.
static uint64_t Il2CppTextVMOf(const Il2CppImage* img) {
    const struct mach_header_64* mh = (const struct mach_header_64*)img->header;
    if (!mh) return 0;
    const uint8_t* p = (const uint8_t*)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command* lc = (const struct load_command*)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64* sg = (const struct segment_command_64*)lc;
            if (!strcmp(sg->segname, "__TEXT")) return sg->vmaddr;
        }
        p += lc->cmdsize;
    }
    return 0;
}

int il2cpp_ApiInit(void) {
    Il2CppAnchorSetLog(Il2CppAnchorLogLine);
    Il2CppImage fw;
    int kind = NAP_ANCHOR_IMG_UNITY_FRAMEWORK;
    if (!Il2CppFindUnityFramework(&fw)) {
        Il2CppLog("api: UnityFramework 未加载\n");
        // 原神没有 UnityFramework: il2cpp 静态链在主程序里, 按原神的取法改用Image.
        if (!Il2CppFindMainImage(&fw)) {
            Il2CppLog("api: Image 不可用\n");
            return 0;
        }
        kind = NAP_ANCHOR_IMG_MAIN;
        Il2CppLog("api: 改用Image %p\n", fw.header);
    }

    gIl2CppAnchor = (void*)FindAnchor(&fw);
    if (!gIl2CppAnchor) { Il2CppLog("api: 锚点未找到\n"); return 0; }
    Il2CppLog("api: %s %p slide=0x%lx __TEXT %zx..%zx anchor=%p(+0x%lx)\n",
           kind == NAP_ANCHOR_IMG_MAIN ? "Image" : "UnityFramework",
           fw.header, (long)fw.slide, (size_t)fw.textLo, (size_t)fw.textHi, gIl2CppAnchor,
           (long)((uintptr_t)gIl2CppAnchor - (uintptr_t)fw.header));

    // 不查偏移表: 用锚点 + 函数形状把整张 API 表认出来(il2cpp_ApiResolve.h).
    Il2CppAnchorImage ai;
    memset(&ai, 0, sizeof ai);
    ai.header = fw.header;
    ai.slide  = fw.slide;
    ai.textLo = fw.textLo;
    ai.textHi = fw.textHi;
    ai.dataLo = fw.dataLo;
    ai.dataHi = fw.dataHi;
    ai.textVM = Il2CppTextVMOf(&fw);
    ai.kind   = kind;

    UnityApi ua;
    const int got = UnityApiResolve(&ua, &ai, (uintptr_t)gIl2CppAnchor);
    (void)got;
    gIl2CppApi.domain_get                = ua.domain_get;
    gIl2CppApi.domain_assembly_open      = ua.domain_assembly_open;
    gIl2CppApi.assembly_get_image        = ua.assembly_get_image;
    gIl2CppApi.class_from_name           = ua.class_from_name;
    gIl2CppApi.class_get_methods         = ua.class_get_methods;
    gIl2CppApi.method_get_name           = ua.method_get_name;
    gIl2CppApi.method_get_param_count    = ua.method_get_param_count;
    gIl2CppApi.method_get_param          = ua.method_get_param;
    gIl2CppApi.type_get_name             = ua.type_get_name;
    gIl2CppApi.object_get_class          = ua.object_get_class;
    gIl2CppApi.object_unbox              = ua.object_unbox;
    gIl2CppApi.object_new                = ua.object_new;
    gIl2CppApi.runtime_invoke            = ua.runtime_invoke;
    gIl2CppApi.string_new                = ua.string_new;
    gIl2CppApi.string_length             = ua.string_length;
    gIl2CppApi.string_chars              = ua.string_chars;
    gIl2CppApi.class_get_type            = ua.class_get_type;
    gIl2CppApi.class_get_image           = ua.class_get_image;
    gIl2CppApi.class_get_field_from_name = ua.class_get_field_from_name;
    gIl2CppApi.method_get_return_type    = ua.method_get_return_type;
    Il2CppLog("api: 形状解析 %d/20\n", got);

    // 诊断: 打印 20 个 API 的实际地址与相对锚点偏移, 便于对照其它游戏/版本.
    {
        const struct { const char *name; void *fn; } apis[] = {
            { "il2cpp_domain_get",                (void *)(uintptr_t)gIl2CppApi.domain_get },
            { "il2cpp_domain_assembly_open",      (void *)(uintptr_t)gIl2CppApi.domain_assembly_open },
            { "il2cpp_assembly_get_image",        (void *)(uintptr_t)gIl2CppApi.assembly_get_image },
            { "il2cpp_class_from_name",           (void *)(uintptr_t)gIl2CppApi.class_from_name },
            { "il2cpp_class_get_methods",         (void *)(uintptr_t)gIl2CppApi.class_get_methods },
            { "il2cpp_method_get_name",           (void *)(uintptr_t)gIl2CppApi.method_get_name },
            { "il2cpp_method_get_param_count",    (void *)(uintptr_t)gIl2CppApi.method_get_param_count },
            { "il2cpp_method_get_param",          (void *)(uintptr_t)gIl2CppApi.method_get_param },
            { "il2cpp_type_get_name",             (void *)(uintptr_t)gIl2CppApi.type_get_name },
            { "il2cpp_object_get_class",          (void *)(uintptr_t)gIl2CppApi.object_get_class },
            { "il2cpp_object_unbox",              (void *)(uintptr_t)gIl2CppApi.object_unbox },
            { "il2cpp_object_new",                (void *)(uintptr_t)gIl2CppApi.object_new },
            { "il2cpp_runtime_invoke",            (void *)(uintptr_t)gIl2CppApi.runtime_invoke },
            { "il2cpp_string_new",                (void *)(uintptr_t)gIl2CppApi.string_new },
            { "il2cpp_string_length",             (void *)(uintptr_t)gIl2CppApi.string_length },
            { "il2cpp_string_chars",              (void *)(uintptr_t)gIl2CppApi.string_chars },
            { "il2cpp_class_get_type",            (void *)(uintptr_t)gIl2CppApi.class_get_type },
            { "il2cpp_class_get_image",           (void *)(uintptr_t)gIl2CppApi.class_get_image },
            { "il2cpp_class_get_field_from_name", (void *)(uintptr_t)gIl2CppApi.class_get_field_from_name },
            { "il2cpp_method_get_return_type",    (void *)(uintptr_t)gIl2CppApi.method_get_return_type },
        };
        for (size_t i = 0; i < sizeof apis / sizeof apis[0]; i++) {
            if (!apis[i].fn) {
                Il2CppLog("api: %-36s = (null)\n", apis[i].name);
                continue;
            }
            Il2CppLog("api: %-36s = %p  anchor+0x%lx\n", apis[i].name, apis[i].fn,
                   (unsigned long)((uintptr_t)apis[i].fn - (uintptr_t)gIl2CppAnchor));
        }
    }

    // 解析链必需项: 缺了就没法按名字定位类/方法.
    if (!gIl2CppApi.domain_get || !gIl2CppApi.domain_assembly_open || !gIl2CppApi.assembly_get_image
        || !gIl2CppApi.class_from_name || !gIl2CppApi.class_get_methods || !gIl2CppApi.method_get_name
        || !gIl2CppApi.method_get_param_count || !gIl2CppApi.method_get_param || !gIl2CppApi.type_get_name) {
        Il2CppLog("api: 关键项缺失, 停用\n");
        return 0;
    }
    if (!gIl2CppApi.string_new || !gIl2CppApi.string_length || !gIl2CppApi.string_chars)
        Il2CppLog("api: 字符串项缺失, Il2CppApiSelfTest 会失败\n");
    if (!gIl2CppApi.runtime_invoke || !gIl2CppApi.object_unbox || !gIl2CppApi.object_new)
        Il2CppLog("api: 对象/调用项缺失\n");
    Il2CppLog("api: 就绪\n");
    return 1;
}

// ===================== 托管解析 =====================
void* Il2CppAssembly(const char* assemblyName) {
    void* domain = gIl2CppApi.domain_get();
    if (!domain) return NULL;
    return gIl2CppApi.domain_assembly_open(domain, assemblyName);
}

void* Il2CppClass(const char* assemblyName, const char* ns, const char* name) {
    void* asm_ = Il2CppAssembly(assemblyName);
    if (!asm_) return NULL;
    void* image = gIl2CppApi.assembly_get_image(asm_);
    if (!image) return NULL;
    return gIl2CppApi.class_from_name(image, ns, name);
}

// 从 MethodInfo 里取 code: 国服在 m+0, 国际服在 m+8 (m+0 不是 text 内)
static uintptr_t CodeFromMethodInfo(const Il2CppImage* img, const void* methodInfo) {
    if (!methodInfo) return 0;
    uintptr_t c = (uintptr_t)(*(void* const*)methodInfo);
    if (img && !Il2CppInText(img, c, 4)) {
        uintptr_t alt = (uintptr_t)(*((void* const*)methodInfo + 1));
        if (Il2CppInText(img, alt, 4)) c = alt;
    }
    return c;
}

int Il2CppFindMethod(void* klass, const char* name, int paramCount, const char* const* paramTypes, Il2CppMethod* out) {
    if (!klass || !out) return 0;
    void* iter = NULL;
    const void* m;
    while ((m = gIl2CppApi.class_get_methods(klass, &iter))) {
        if (strcmp(gIl2CppApi.method_get_name(m), name) != 0) continue;
        if (paramCount >= 0 && (int)gIl2CppApi.method_get_param_count(m) != paramCount) continue;
        int ok = 1;
        for (int i = 0; i < paramCount && ok; i++) {
            if (!paramTypes || !paramTypes[i]) continue;   // 未指定类型名: 只按个数匹配
            char* tn = gIl2CppApi.type_get_name(gIl2CppApi.method_get_param(m, (uint32_t)i));
            ok = tn && !strcmp(tn, paramTypes[i]);
            if (tn) free(tn);
        }
        if (!ok) continue;
        out->info = m;
        out->code = (void*)CodeFromMethodInfo(&gIl2CppFw, m);
        return 1;
    }
    return 0;
}

Il2CppMethod Il2CppResolve(const char* assemblyName, const char* ns, const char* className,
                     const char* methodName, int paramCount, ...) {
    Il2CppMethod none = { NULL, NULL };
    void* klass = Il2CppClass(assemblyName, ns, className);
    if (!klass) return none;
    const char* types[8] = { 0 };
    va_list ap; va_start(ap, paramCount);
    for (int i = 0; i < paramCount && i < 8; i++) types[i] = va_arg(ap, const char*);
    va_end(ap);
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, methodName, paramCount, types, &m)) return none;
    return m;
}

int Il2CppInvokeBool(const Il2CppMethod* m, void* self, int* outValue) {
    if (!m || !m->info || !gIl2CppApi.runtime_invoke || !gIl2CppApi.object_unbox) return 0;
    void* exc = NULL;
    void* boxed = gIl2CppApi.runtime_invoke(m->info, self, NULL, &exc);
    if (exc || !boxed) return 0;
    void* raw = gIl2CppApi.object_unbox(boxed);
    if (!raw) return 0;
    // bool 在 il2cpp 里占 1 字节, 按 uint8_t 读, 不能按 int 读.
    if (outValue) *outValue = (*(uint8_t*)raw != 0) ? 1 : 0;
    return 1;
}

int Il2CppInvokeInt(const Il2CppMethod* m, void* self, int* outValue) {
    if (!m || !m->info || !gIl2CppApi.runtime_invoke || !gIl2CppApi.object_unbox) return 0;
    void* exc = NULL;
    void* boxed = gIl2CppApi.runtime_invoke(m->info, self, NULL, &exc);
    if (exc || !boxed) return 0;
    void* raw = gIl2CppApi.object_unbox(boxed);
    if (!raw) return 0;
    if (outValue) *outValue = *(int*)raw;
    return 1;
}

void Il2CppEnumMethods(void* klass, void (*cb)(const char*, const char*, int, void*), void* user) {
    if (!klass || !cb) return;
    void* iter = NULL;
    const void* m;
    while ((m = gIl2CppApi.class_get_methods(klass, &iter))) {
        char ret[256] = "";
        void* rt = gIl2CppApi.method_get_return_type(m);
        if (rt) {
            char* tn = gIl2CppApi.type_get_name(rt);
            if (tn) { snprintf(ret, sizeof ret, "%s", tn); free(tn); }
        }
        cb(gIl2CppApi.method_get_name(m), ret, (int)gIl2CppApi.method_get_param_count(m), user);
    }
}

// ===================== icall 槽位 =====================
int gIl2CppSlotAllowForeignTarget;
// 托管 internal call 的 methodPointer 指向编译器生成的桩:
//     adrp x16, page(slot) / ldr x16, [x16, #off] / adrp x0, page(name) / add x0, x0, #name / br x16
// 槽位是 __DATA 里的函数指针, 替换它即接管该 API, 不触碰代码页.
static uintptr_t PageAddr(uintptr_t pc, uint32_t adrp) {
    const uint64_t imm = ((adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3);
    return (pc & ~(uintptr_t)4095) + (uintptr_t)(SignExtend(imm, 21) * 4096);
}
static uintptr_t AddImm(uint32_t add) {
    uint64_t imm = (add >> 10) & 4095;
    if (add & 0x00400000) imm <<= 12;
    return (uintptr_t)imm;
}

// 本作 il2cpp 的 internal call 桩形如:
//     adrp x8, page / add x8, x8, #base / ldr x0, [x8, #off] / br x0
// 也有的方法(返回结构体的)在函数体内做同样的事; 两种情况都按"计算槽位地址"处理.
// 槽位是 __DATA 里的函数指针, 替换它即接管该 API —— 不改代码页, 不破坏调用约定.
static int Il2CppDecodeSlot(const Il2CppImage* img, uintptr_t pc, void*** slotOut) {
    const uint32_t a = Il2CppInstr(pc), b = Il2CppInstr(pc + 4);
    if ((a & 0x9f000000u) != 0x90000000u) return 0;      // adrp xN, page
    if ((b & 0xff800000u) != 0x91000000u) return 0;      // add  xN, xN, #imm
    const uint32_t reg = a & 31;
    if (((b >> 5) & 31) != reg || (b & 31) != reg) return 0;
    const uintptr_t base = PageAddr(pc, a) + AddImm(b);
    for (int j = 2; j <= 5; j++) {
        const uint32_t ldr = Il2CppInstr(pc + j * 4);
        if ((ldr & 0xffc00000u) != 0xf9400000u) continue;         // ldr xM, [xN, #imm]
        if (((ldr >> 5) & 31) != reg) continue;                    // 基址寄存器一致
        const uint32_t rt = ldr & 31;
        const uintptr_t slot = base + (uintptr_t)(((ldr >> 10) & 4095) * 8);
        // 之后 1..3 条指令内必须 br/blr 该寄存器(桩用 br, 包装函数用 blr)
        for (int k = 1; k <= 3; k++) {
            const uint32_t br = Il2CppInstr(pc + (j + k) * 4);
            const uint32_t op = br & 0xfffffc1fu;
            if ((op != 0xd61f0000u && op != 0xd63f0000u) || ((br >> 5) & 31) != rt) continue;
            if (!Il2CppInWritable(img, slot, 8)) return 0;
            void* target = *(void**)slot;
            if (!target) return 0;
            // 内窥模式: 槽位可能已被别的插件替换成它自己的实现(不在 UnityFramework 里)
            if (!gIl2CppSlotAllowForeignTarget && !Il2CppInText(img, (uintptr_t)target, 4)) return 0;
            *slotOut = (void**)slot;
            return 1;
        }
    }
    return 0;
}

void** Il2CppFindIcallSlot(const Il2CppImage* img, const void* methodInfo, char* nameOut, size_t nameCap) {
    if (!img || !methodInfo) return NULL;
    uintptr_t start = Il2CppFollowBranches(CodeFromMethodInfo(img, methodInfo));
    if (!start || !Il2CppInText(img, start, 8)) return NULL;
    if (nameOut && nameCap) nameOut[0] = 0;
    void** slot = NULL;
    for (unsigned i = 0; i < 400; i++) {
        uintptr_t pc = start + i * 4;
        if (!Il2CppInText(img, pc, 12)) break;
        if (Il2CppInstr(pc) == 0xd65f03c0u) break;                    // ret
        if (Il2CppDecodeSlot(img, pc, &slot)) {
            if (nameOut && nameCap) {
                // 附近若有指向 "Namespace::Method" 字符串的 adrp/add, 一并记录(仅用于日志)
                for (unsigned k = 0; k < 8; k++) {
                    uintptr_t q = pc + k * 4;
                    const uint32_t qa = Il2CppInstr(q), qb = Il2CppInstr(q + 4);
                    if ((qa & 0x9f000000u) != 0x90000000u) continue;
                    if ((qb & 0xff800000u) != 0x91000000u) continue;
                    if (((qb >> 5) & 31) != (qb & 31) || (qa & 31) != (qb & 31)) continue;
                    uintptr_t sp = PageAddr(q, qa) + AddImm(qb);
                    if (!Il2CppInText(img, sp, 4)) continue;
                    const char* str = (const char*)sp;
                    int ok = 0;
                    for (int t = 0; t < 96 && str[t]; t++) if (str[t] == ':' && str[t + 1] == ':') { ok = 1; break; }
                    if (ok) { snprintf(nameOut, nameCap, "%s", str); break; }
                }
            }
            return slot;
        }
    }
    return NULL;
}

int Il2CppInstallIcallHook(void** slot, void* replacement, void** originalOut) {
    if (!slot) return 0;
    void* orig = *slot;
    if (!orig) return 0;
    if (originalOut) *originalOut = orig;
    *slot = replacement;
    return 1;
}

// ===================== 通用指针锁定 / 光标显示 =====================
static Il2CppPointerWantFn gIl2CppPointerWant;
static void (*gIl2CppPointerLost)(void);
static void (*gIl2CppPointerGained)(void);
static int gIl2CppPointerLocked = -1;
static int gIl2CppPointerWantLock;
static int gIl2CppPointerSkip;
static int gIl2CppPointerHideCount;
static int gIl2CppPointerInstalled;
static int gIl2CppPointerGainPending;
static double gIl2CppPointerGainAt;

static id Il2CppPointerApp(void) {
    Class cls = NSClassFromString(@"NSApplication");
    return cls ? ((id(*)(id, SEL))objc_msgSend)(cls, sel_registerName("sharedApplication")) : nil;
}
static id Il2CppPointerWindow(void) {
    id app = Il2CppPointerApp();
    if (!app) return nil;
    id win = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
    if (!win) win = ((id(*)(id, SEL))objc_msgSend)(app, sel_registerName("mainWindow"));
    return win;
}
int Il2CppPointerActive(void) {
    id app = Il2CppPointerApp();
    return app && ((BOOL(*)(id, SEL))objc_msgSend)(app, sel_registerName("isActive"));
}

void Il2CppPointerCenterCursor(void) {
    id win = Il2CppPointerWindow();
    if (!win) return;
    CGRect b = ((CGRect(*)(id, SEL))objc_msgSend)(win, sel_registerName("frame"));
    if (b.size.width < 1 || b.size.height < 1) return;
    CGRect main = CGDisplayBounds(CGMainDisplayID());
    CGWarpMouseCursorPosition(CGPointMake(CGRectGetMidX(b), CGRectGetMaxY(main) - CGRectGetMidY(b)));
    gIl2CppPointerSkip = 1;
    Il2CppLog("ptr: 已居中\n");
}

static void Il2CppPointerApply(int want) {
    want = want ? 1 : 0;
    if (want && !Il2CppPointerActive()) return;   // 失焦时绝不加锁
    gIl2CppPointerWantLock = want;
    if (want == gIl2CppPointerLocked) return;
    if (want) {
        Il2CppPointerCenterCursor();
        gIl2CppPointerSkip = 1;
        CGDisplayHideCursor(kCGDirectMainDisplay);
        gIl2CppPointerHideCount++;
        CGAssociateMouseAndMouseCursorPosition(0);
        gIl2CppPointerLocked = 1;
        Il2CppLog("ptr: 捕获 + CGAssociate(0)\n");
    } else {
        CGAssociateMouseAndMouseCursorPosition(1);
        while (gIl2CppPointerHideCount > 0) {
            CGDisplayShowCursor(kCGDirectMainDisplay);
            gIl2CppPointerHideCount--;
        }
        CGDisplayShowCursor(kCGDirectMainDisplay);
        gIl2CppPointerLocked = 0;
        Il2CppLog("ptr: 释放 + CGAssociate(1)\n");
    }
}

void Il2CppPointerSync(void) {
    const int want = gIl2CppPointerWant ? gIl2CppPointerWant() : gIl2CppPointerWantLock;
    Il2CppPointerApply(want);
}
void Il2CppPointerRelease(void) { Il2CppPointerApply(0); }
int Il2CppPointerIsLocked(void) { return gIl2CppPointerLocked == 1; }
int Il2CppPointerShouldSkipMove(void) {
    if (!gIl2CppPointerSkip) return 0;
    gIl2CppPointerSkip = 0;
    return 1;
}

void Il2CppPointerInstall(Il2CppPointerWantFn want, void (*onLost)(void), void (*onGained)(void)) {
    gIl2CppPointerWant = want;
    gIl2CppPointerLost = onLost;
    gIl2CppPointerGained = onGained;
    if (gIl2CppPointerInstalled) return;
    gIl2CppPointerInstalled = 1;

    // Application / window notifications can fire together for one focus change.
    // Losing focus releases immediately; gaining focus is coalesced to one pass.
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSString *n in @[ @"NSApplicationDidResignActiveNotification",
                           @"NSWindowDidResignKeyNotification" ]) {
        [nc addObserverForName:n object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            Il2CppPointerApply(0);
            if (gIl2CppPointerLost) gIl2CppPointerLost();
            Il2CppLog("ptr: 失焦 -> 释放锁\n");
        }];
    }
    for (NSString *n in @[ @"NSApplicationDidBecomeActiveNotification",
                           @"NSWindowDidBecomeKeyNotification" ]) {
        [nc addObserverForName:n object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            // One focus change posts both notifications, sometimes in different
            // run loop turns. Coalesce them inside a short window so a single
            // pointer warp reaches the engine.
            const double now = NSProcessInfo.processInfo.systemUptime;
            if (gIl2CppPointerGainPending || now - gIl2CppPointerGainAt < 0.2) return;
            gIl2CppPointerGainPending = 1;
            dispatch_async(dispatch_get_main_queue(), ^{
                gIl2CppPointerGainPending = 0;
                gIl2CppPointerGainAt = NSProcessInfo.processInfo.systemUptime;
                if (gIl2CppPointerGained) gIl2CppPointerGained();
                gIl2CppPointerLocked = -1;             // 强制重新应用
                Il2CppPointerSync();
                Il2CppLog("ptr: 回焦 -> 同步锁\n");
            });
        }];
    }
    // Fully event driven: setters, focus notifications and window key changes are
    // the only inputs, so no polling timer is needed.
    Il2CppLog("ptr: 通用指针锁定已安装\n");
}

// ===================== 通用 Cursor 状态 (UnityEngine.Cursor) =====================
// Install a replacement for one managed method, preferring the il2cpp internal
// call slot (UnityFramework layout) and falling back to a code-page trampoline
// when the engine is linked statically and has no slot (Image layout).

static const Il2CppImage* CursorImage(void) {
    return gIl2CppFw.textLo ? &gIl2CppFw : NULL;
}

extern "C" int DobbyHook(void* address, void* replacement, void** origin);

// Returns 1 when the method is hooked. *originalOut receives a callable pointer
// to the unhooked implementation (icall slot value, or a copied prologue).
static int HookCursorMethod(const Il2CppImage* img, const char* name, int argc,
                            void* replacement, void** originalOut) {
    void* klass = Il2CppClass("UnityEngine.CoreModule.dll", "UnityEngine", "Cursor");
    if (!klass) {
        Il2CppLogError("cursor: UnityEngine.Cursor 不存在");
        return 0;
    }
    Il2CppMethod m = { NULL, NULL };
    if (!Il2CppFindMethod(klass, name, argc, NULL, &m) || !m.info) {
        Il2CppLogError("cursor: 方法 %s 未找到", name);
        return 0;
    }
    char icall[160] = "";
    void** slot = Il2CppFindIcallSlot(img, m.info, icall, sizeof icall);
    if (slot) {
        // A slot means the UnityFramework layout: the body behind the stub is not
        // the function entry, so falling back to Dobby here would hook the wrong
        // address. Report the failure instead of installing something incorrect.
        void* orig = *slot;
        if (!Il2CppInstallIcallHook(slot, replacement, NULL)) {
            Il2CppLogError("cursor: hook %s 槽位存在但安装失败 slot=%p", name, (void*)slot);
            return 0;
        }
        if (originalOut) *originalOut = orig;
        Il2CppLog("cursor: hook %-14s icall slot=%p orig=%p (%s)\n", name, (void*)slot, orig,
                  icall[0] ? icall : "?");
        return 1;
    }
    // No slot at all (statically linked engine): let Dobby build the trampoline so
    // the replacement can still call the unhooked implementation.
    uintptr_t real = Il2CppFollowBranches((uintptr_t)m.code);
    void* origin = NULL;
    if (!real || !Il2CppInText(img, real, 16) || DobbyHook((void*)real, replacement, &origin) != 0 ||
        !origin) {
        Il2CppLogError("cursor: hook %s 失败(无槽位且 Dobby 失败)", name);
        return 0;
    }
    if (originalOut) *originalOut = origin;
    Il2CppLog("cursor: hook %-14s dobby code=%p orig=%p\n", name, (void*)real, origin);
    return 1;
}

static int gCursorVisible = 1;
static int gCursorLock;
static int gCursorDeferSync;
static int gCursorSyncPending;
static int gCursorSyncScheduled;
static int gCursorLoggedVisible = -1;
static int gCursorLoggedLock = -1;
static void (*gCursorSyncHook)(void);

// The original implementations, resolved by Il2CppCursorInstall below.
static void (*gCursorCallSetVisible)(bool);
static void (*gCursorCallSetLock)(int);

static void CursorApplySync(void) {
    Il2CppPointerSync();
    if (gCursorSyncHook) gCursorSyncHook();
}

static void CursorRequestSync(void) {
    if (!gCursorDeferSync) {
        CursorApplySync();
        return;
    }
    // The game sets visibility and lock state with two separate calls; syncing
    // between them would act on a half-updated state, so apply once next turn.
    if (gCursorSyncScheduled) return;
    gCursorSyncScheduled = 1;
    gCursorSyncPending = 1;
    dispatch_async(dispatch_get_main_queue(), ^{
        gCursorSyncScheduled = 0;
        if (!gCursorSyncPending) return;
        gCursorSyncPending = 0;
        CursorApplySync();
    });
}

static void CursorHookSetVisible(bool value) {
    gCursorVisible = value ? 1 : 0;
    if (gCursorLoggedVisible != gCursorVisible) {
        gCursorLoggedVisible = gCursorVisible;
        Il2CppLog("cursor: set_visible(%d) lockState=%d\n", gCursorVisible, gCursorLock);
    }
    CursorRequestSync();
    if (gCursorCallSetVisible) gCursorCallSetVisible(value);
}
static bool CursorHookGetVisible(void) { return gCursorVisible != 0; }
static int CursorHookGetLock(void) { return gCursorLock; }
static void CursorHookSetLock(int value) {
    gCursorLock = value;
    if (gCursorLoggedLock != gCursorLock) {
        gCursorLoggedLock = gCursorLock;
        Il2CppLog("cursor: set_lockState(%d) visible=%d\n", gCursorLock, gCursorVisible);
    }
    CursorRequestSync();
    if (gCursorCallSetLock) gCursorCallSetLock(value);
}

int Il2CppCursorVisible(void) { return gCursorVisible; }
int Il2CppCursorLockState(void) { return gCursorLock; }
int Il2CppCursorWantsLock(void) { return (!gCursorVisible || gCursorLock == 1) ? 1 : 0; }

int Il2CppCursorInstall(int deferSync, void (*onSync)(void)) {
    static int installed;
    if (installed) return 1;
    const Il2CppImage* img = CursorImage();
    if (!img) {
        Il2CppLogError("cursor: 没有可用的镜像, 跳过");
        return 0;
    }
    gCursorDeferSync = deferSync ? 1 : 0;
    gCursorSyncHook = onSync;
    int hooked = 0;
    if (HookCursorMethod(img, "set_visible", 1, (void*)CursorHookSetVisible,
                         (void**)&gCursorCallSetVisible)) hooked++;
    if (HookCursorMethod(img, "get_visible", 0, (void*)CursorHookGetVisible, NULL)) hooked++;
    if (HookCursorMethod(img, "get_lockState", 0, (void*)CursorHookGetLock, NULL)) hooked++;
    if (HookCursorMethod(img, "set_lockState", 1, (void*)CursorHookSetLock,
                         (void**)&gCursorCallSetLock)) hooked++;
    if (hooked != 4) Il2CppLogError("cursor: Cursor 状态层只安装 %d/4", hooked);
    installed = hooked == 4;
    return installed;
}

// ===================== 原生文本输入焦点 =====================
// Unity text fields are backed by UIKit's UITextField / UITextView. Watching the
// begin/end editing notifications is enough to know whether the player is typing.

#import <UIKit/UIKit.h>

static __weak UIView* gTextEditor;

void Il2CppTextInputObserve(void) {
    static int observed;
    if (observed) return;
    observed = 1;
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[ UITextFieldTextDidBeginEditingNotification,
                                       UITextViewTextDidBeginEditingNotification ]) {
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification* note) {
            gTextEditor = note.object;
            Il2CppLog("text: begin editing %s\n", [NSStringFromClass([note.object class]) UTF8String]);
        }];
    }
    for (NSNotificationName name in @[ UITextFieldTextDidEndEditingNotification,
                                       UITextViewTextDidEndEditingNotification ]) {
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification* note) {
            if (note.object == gTextEditor) gTextEditor = nil;
            Il2CppLog("text: end editing\n");
        }];
    }
    Il2CppLog("text: 文本框焦点监听已安装\n");
}

int Il2CppTextInputFocused(void) {
    UIView* editor = gTextEditor;
    if (editor && [editor isFirstResponder]) return 1;
    return 0;
}
