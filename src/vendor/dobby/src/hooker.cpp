// ============================================================
// dobby::Hooker — 自包含 Inline Hook (ARM64 / macOS + iOS)
// 原理: 函数头 16B 复制到 trampoline + PC-rel 重定位; 函数头改写绝对跳转.
//   函数头: ldr x16, #8 ; br x16 ; .quad target
//   trampoline: 原 4 条指令(16B, 经 RelocateArm64 修正) + 跳回序列
// 本源码只面向 macOS / iOS (Apple), 不再保留 ARM32/thumb 代码.
// ============================================================
#include "hooker.h"
#include "logger.h"
#include "stealth.h"
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <stdio.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/mach_vm.h>
#include <mach/vm_statistics.h>

namespace dobby {

// ---- Darwin: 写代码页 / 就近分配 trampoline ----
// macOS/iOS 的代码页被签名保护, 直接 mprotect(PROT_WRITE) 会 EACCES(errno 13).
// 必须用 vm_protect(..., VM_PROT_COPY): 内核先 COW 一份私有页再改权限, 写完改回 RX.
static int WriteCode(void *addr, const void *src, size_t len) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    const uintptr_t pg = (uintptr_t)addr & ~(page - 1);
    const size_t plen = ((uintptr_t)addr + len - pg + page - 1) & ~(page - 1);
    vm_map_t self = mach_task_self();
    kern_return_t kr = vm_protect(self, (vm_address_t)pg, plen, false,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) return -1;
    memcpy(addr, src, len);
    __builtin___clear_cache((char *)addr, (char *)addr + len);
    kr = vm_protect(self, (vm_address_t)pg, plen, false, VM_PROT_READ | VM_PROT_EXECUTE);
    if (kr != KERN_SUCCESS) return -1;
    return 0;
}

struct HookSlot {
    void *target;
    void *replace;
    void *trampoline;   // 原指令副本(重定位后) + 跳回
    size_t head_len;
    uint8_t orig_head[16];   // 原始函数头 (Unhook 时还原用)
};

// ===================== ARM64 (AArch64) =====================
// PC 相对指令的重定位 (B/BL imm26, ADR/ADRP/LDR literal).
// 修正不了返回 false -> 该函数不适合 hook.
// ARM64 PC-rel 重定位 (B/BL imm26, ADR, ADRP, LDR literal).
// 输出可"变长": B/BL 超出 ±128MB 时展开为绝对跳转 (ldr x16,#8; br x16; .quad target = 16B).
// 返回实际写入的输出字节数, 失败返回 0.
// 输入: src[0..len) 为原函数头; src_pc/dst_pc 分别是源/目标基址.
// ARM64 PC-rel 重定位: 全部绝对化 (照旧版 InstructionRelocationARM64 的做法).
// 任何 PC-rel 指令都展开成不依赖 PC 位置的绝对操作, 所以 trampoline 放哪都行.
//
// 输出为变长序列, 返回实际写入的字节数 (失败返回 0):
//   B             : ldr x16, #8 ; br x16 ; .quad target               (16B)
//   BL            : ldr x16, #12 ; blr x16 ; b #+12 ; .quad target    (20B)
//   B.cond        : 条件反转跳过 ; ldr x16, #8 ; br x16 ; .quad target  (20B)
//   CBZ/CBNZ      : 反转条件跳过 ; ldr x16, #8 ; br x16 ; .quad target  (20B)
//   TBZ/TBNZ      : 反转条件跳过 ; ldr x16, #8 ; br x16 ; .quad target  (20B)
//   ADR           : mov xd, target  (4 条 movz/movk 组成 64 位)          (16B)
//   ADRP          : mov xd, page(target)                                (16B)
//   LDR literal   : mov x16, target ; ldr rt, [x16]                     (20B)
//   其它          : 原样复制                                            (4B)
static size_t RelocateArm64(unsigned char *dst, const unsigned char *src,
                            size_t len, uintptr_t src_pc, uintptr_t dst_pc) {
    (void)dst_pc;
    size_t out = 0;

    // 写 64 位立即数到 Xr: movz + 3x movk (16 字节)
    auto emit_mov64 = [&](unsigned rd, uint64_t val) {
        const uint32_t movz = 0xD2800000u;   // movz xd, #imm16, lsl #0
        uint32_t w0 = movz | (uint32_t)(rd & 0x1F) | (uint32_t)((val & 0xFFFFULL) << 5);
        uint32_t w1 = 0xF2A00000u | (uint32_t)(rd & 0x1F) | (uint32_t)(((val >> 16) & 0xFFFFULL) << 5);
        uint32_t w2 = 0xF2C00000u | (uint32_t)(rd & 0x1F) | (uint32_t)(((val >> 32) & 0xFFFFULL) << 5);
        uint32_t w3 = 0xF2E00000u | (uint32_t)(rd & 0x1F) | (uint32_t)(((val >> 48) & 0xFFFFULL) << 5);
        *(uint32_t *)(dst + out)     = w0;
        *(uint32_t *)(dst + out + 4) = w1;
        *(uint32_t *)(dst + out + 8) = w2;
        *(uint32_t *)(dst + out + 12) = w3;
        out += 16;
    };
    // 绝对跳转: ldr x16, #8 ; br x16 ; .quad target                    (16B)
    // with_lr (原指令是 BL) 必须保留返回地址, 展开成 20 字节:
    //   blr 会把 x30 指向紧随其后的字, 若那里是 .quad 数据, callee 一 ret
    // 就把数据当指令执行 -> 崩溃. 因此在数据字前放一条 b 跳到序列之后,
    // 让 ret 落到下一条被重定位的指令:
    //   ldr x16, #12 ; blr x16 ; b #+12 ; .quad target
    auto emit_abs_branch = [&](uint64_t target, bool with_lr) {
        if (with_lr) {
            *(uint32_t *)(dst + out)      = 0x58000070u;    // ldr x16, #12
            *(uint32_t *)(dst + out + 4)  = 0xD63F0200u;    // blr x16  (x30 -> out+8)
            *(uint32_t *)(dst + out + 8)  = 0x14000003u;    // b #+12   (ret 落点 -> out+20)
            *(uint64_t *)(dst + out + 12) = target;
            out += 20;
        } else {
            *(uint32_t *)(dst + out)     = 0x58000050u;     // ldr x16, #8
            *(uint32_t *)(dst + out + 4) = 0xD61F0200u;     // br x16
            *(uint64_t *)(dst + out + 8) = target;
            out += 16;
        }
    };

    for (size_t i = 0; i + 4 <= len; i += 4) {
        const uint32_t insn = *(const uint32_t *)(src + i);
        const uintptr_t insn_src = src_pc + i;

        // ---- B / BL (imm26) ----
        const uint32_t op6 = insn & 0xFC000000u;
        if (op6 == 0x14000000u || op6 == 0x94000000u) {
            int32_t off = (int32_t)(insn & 0x03FFFFFFu);
            if (off & 0x02000000) off -= 0x04000000;
            const uint64_t target = insn_src + (intptr_t)off * 4;
            emit_abs_branch(target, op6 == 0x94000000u);
            continue;
        }
        // ---- B.cond (imm19 + cond) ----
        if ((insn & 0xFF000010u) == 0x54000000u) {
            int32_t off = (int32_t)((insn >> 5) & 0x7FFFF);
            if (off & 0x40000) off -= 0x80000;
            const uint64_t target = insn_src + (intptr_t)off * 4;
            const uint32_t cond = insn & 0xFu;
            // 条件反转, 跳过后面的绝对跳转 (跳过 20 字节 = 5 条指令)
            uint32_t inv = (cond ^ 1u) | 0x54000000u;
            inv |= (uint32_t)((20 >> 2) << 5);   // imm19 = 5 (跳过 4+16 字节)
            *(uint32_t *)(dst + out) = inv;
            out += 4;
            emit_abs_branch(target, false);
            continue;
        }
        // ---- CBZ / CBNZ (sf 24, op 24) ----
        if ((insn & 0x7E000000u) == 0x34000000u) {
            int32_t off = (int32_t)((insn >> 5) & 0x7FFFF);
            if (off & 0x40000) off -= 0x80000;
            const uint64_t target = insn_src + (intptr_t)off * 4;
            const uint32_t rt = insn & 0x1F;
            const bool is64 = (insn >> 31) & 1;
            const bool is_nz = (insn >> 24) & 1;   // CBNZ
            // 反转: CBZ -> CBNZ, CBNZ -> CBZ; 跳过 20 字节
            uint32_t inv = (uint32_t)(is64 ? 0xB4000000u : 0x34000000u);
            inv |= (uint32_t)(is_nz ? 0x00u : 0x01000000u);   // toggle op bit 24 (CBZ<->CBNZ)
            inv |= rt | (uint32_t)((20 >> 2) << 5);   // 跳过 4+16 字节
            *(uint32_t *)(dst + out) = inv;
            out += 4;
            emit_abs_branch(target, false);
            continue;
        }
        // ---- TBZ / TBNZ ----
        if ((insn & 0x7E000000u) == 0x36000000u) {
            // 分支偏移是 imm14 = bits[18:5] (字单位). bits[23:19] 是 b40 (位号低
            // 5 位), 绝不能混进偏移 —— 否则位号会被当成偏移高位, 目标地址全错.
            int32_t off = (int32_t)((insn >> 5) & 0x3FFF);
            if (off & 0x2000) off -= 0x4000;
            const uint64_t target = insn_src + (intptr_t)off * 4;
            const uint32_t rt = insn & 0x1F;
            const uint32_t bit = ((insn >> 19) & 0x1F) | (((insn >> 31) & 1) << 5);
            const bool is_nz = (insn >> 24) & 1;
            uint32_t inv = 0x36000000u | (uint32_t)(is_nz ? 0x00000000u : 0x01000000u);
            inv |= ((bit & 0x1F) << 19) | (uint32_t)((bit >> 5) << 31);
            inv |= rt | (uint32_t)((20 >> 2) << 5);   // 跳过 4+16 字节
            *(uint32_t *)(dst + out) = inv;
            out += 4;
            emit_abs_branch(target, false);
            continue;
        }
        // ---- ADR ----
        if ((insn & 0x9F000000u) == 0x10000000u) {
            uint32_t immlo = (insn >> 29) & 3, immhi = (insn >> 5) & 0x7FFFF;
            int64_t imm = ((int64_t)((immhi << 2 | immlo) & 0x1FFFFF) << 43) >> 43;   // 21-bit sign extend
            const uint64_t target = insn_src + (intptr_t)imm;
            const uint32_t rd = insn & 0x1F;
            emit_mov64(rd, target);
            continue;
        }
        // ---- ADRP ----
        if ((insn & 0x9F000000u) == 0x90000000u) {
            uint32_t immlo = (insn >> 29) & 3, immhi = (insn >> 5) & 0x7FFFF;
            int64_t imm = ((int64_t)((immhi << 2 | immlo) & 0x1FFFFF) << 43) >> 43;   // 21-bit sign extend
            const uint64_t target_page = (uint64_t)((insn_src & ~0xFFFULL) + (intptr_t)(imm << 12));
            const uint32_t rd = insn & 0x1F;
            emit_mov64(rd, target_page);
            continue;
        }
        // ---- LDR literal (V=0, 通用寄存器) ----
        // 掩码包含 V(bit26): 只处理 V=0 的通用寄存器加载, V=1(SIMD) 保守失败.
        if ((insn & 0x3F000000u) == 0x18000000u) {
            int32_t off = (int32_t)((insn >> 5) & 0x7FFFF);
            if (off & 0x40000) off -= 0x80000;
            const uint64_t target = insn_src + (intptr_t)off * 4;
            const uint32_t rt = insn & 0x1F;
            const uint32_t opc = (insn >> 30) & 3;
            if (opc == 3) {
                // PRFM literal: 纯预取提示, 无副作用, 改 NOP 即可.
                *(uint32_t *)(dst + out) = 0xD503201Fu;   // nop
                out += 4;
                continue;
            }
            if (opc == 2) {
                // 128 位 (SIMD) literal load: 通用寄存器装不下, 保守失败.
                return 0;
            }
            emit_mov64(16, target);                       // mov x16, target
            // ldr rt, [x16] (32 位 opc=00, 64 位 opc=01)
            const uint32_t ldr = (opc == 0) ? (0xB9400000u | rt)    // ldr wt
                                            : (0xF9400000u | rt);   // ldr xt
            *(uint32_t *)(dst + out) = ldr;
            out += 4;
            continue;
        }
        // ---- 其它指令: 与 PC 无关, 原样复制 ----
        *(uint32_t *)(dst + out) = insn;
        out += 4;
    }
    return out;
}

static HookSlot g_slots[128];
static int g_slot_count = 0;
static int FindSlot(void *target) {
    for (int i = 0; i < g_slot_count; i++)
        if (g_slots[i].target == target) return i;
    return -1;
}

int Hooker::Hook(void *target, void *replace, void **origin) {
    if (!target || !replace) return DOBBY_ERR_INVALID;
    uintptr_t fn = (uintptr_t)target;
    if (FindSlot(target) >= 0) return DOBBY_ERR_ALREADY;
    if (g_slot_count >= (int)(sizeof(g_slots)/sizeof(g_slots[0]))) return DOBBY_ERR_FAILED;

    const size_t HEAD = 16;
    // trampoline 放在任意位置即可: RelocateArm64 把所有 PC-rel 指令绝对化.
    unsigned char *tramp = (unsigned char *)mmap(nullptr, 0x1000,
        PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
    if (tramp == MAP_FAILED) return DOBBY_ERR_FAILED;
    Stealth::DisguisePage(tramp, 0x1000);

    // 保存原始函数头 (Unhook 时还原用)
    uint8_t orig_head[16];
    memcpy(orig_head, (const void *)fn, HEAD);

    const size_t reloc_len = RelocateArm64(tramp, (const unsigned char *)fn, HEAD, fn, (uintptr_t)tramp);
    if (reloc_len == 0) {
        munmap(tramp, 0x1000);
        return DOBBY_ERR_UNSUPPORTED;
    }
    // trampoline 尾: 跳回 fn+HEAD (绝对跳转)
    *(uint32_t *)(tramp + reloc_len)     = 0x58000050u;   // ldr x16, #8
    *(uint32_t *)(tramp + reloc_len + 4) = 0xD61F0200u;   // br x16
    *(uint64_t *)(tramp + reloc_len + 8) = (uint64_t)(fn + HEAD);
    if (vm_protect(mach_task_self(), (vm_address_t)tramp, 0x1000, false,
                   VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
        munmap(tramp, 0x1000);
        return DOBBY_ERR_FAILED;
    }

    // 函数头改写: 代码页受签名保护, 用 vm_protect(VM_PROT_COPY) 先 COW 再写.
    uint32_t head[4];
    head[0] = 0x58000050u;
    head[1] = 0xD61F0200u;
    uint64_t rep = (uint64_t)(uintptr_t)replace;
    memcpy(&head[2], &rep, 8);
    if (WriteCode((void *)fn, head, HEAD) != 0) {
        munmap(tramp, 0x1000);
        return DOBBY_ERR_FAILED;
    }
    Stealth::SnapshotIntegrity(target, *(uint32_t *)tramp);

    HookSlot &s = g_slots[g_slot_count++];
    s.target = target; s.replace = replace; s.trampoline = tramp; s.head_len = HEAD;
    memcpy(s.orig_head, orig_head, HEAD);
    if (origin) *origin = (void *)tramp;
    DOBBY_LOG_I("hooked %p -> %p (arm64, trampoline %p)", target, replace, tramp);
    return DOBBY_OK;
}

int Hooker::Unhook(void *target) {
    int idx = FindSlot(target);
    if (idx < 0) { DOBBY_LOG_W("unhook: slot not found %p", target); return DOBBY_ERR_NOT_FOUND; }
    HookSlot &s = g_slots[idx];
    uintptr_t fn = (uintptr_t)target;
    // 还原原指令: 写回原始函数头 (不是 trampoline 里重定位后的字节).
    // 用 WriteCode (vm_protect VM_PROT_COPY) 写入代码页.
    WriteCode((void *)fn, s.orig_head, s.head_len);
    munmap(s.trampoline, 0x1000);
    g_slots[idx] = g_slots[--g_slot_count];
    DOBBY_LOG_I("unhooked %p (trampoline released)", target);
    return DOBBY_OK;
}

} // namespace dobby
