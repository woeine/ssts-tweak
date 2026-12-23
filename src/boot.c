#include <stdint.h>
#include <stddef.h>
#include <mach-o/dyld.h>

/*
 * C 侧胶水（iOS 6.1）：
 *
 * 宿主被 hook 的函数 0x100119f90 是 TranscriptStore 上的一个方法：
 *   参数：x0..x5 = 3 个 String（每个 16B → 2 寄存器），x8 = sret 缓冲（EP? 0x80B），
 *        x20 = swiftself（TranscriptStore self）
 *   原前 3 条指令：stp d9,d8,[sp,#-0x70]! / stp x28,x27,[sp,#0x10] / stp x26,x25,[sp,#0x20]
 *
 * 主二进制里被改为：adrp x16, slot ; ldr x16,[x16] ; br x16
 * slot 指向 ssts61_hook_entry（本文件）。它把 swiftself 当第 4 个参数（x6）传给
 * Swift 实现 ssts61_hook_swift（符号 _ssts61_hook_swift）。
 *
 * Swift 实现若判定插件稿未命中，则调用 orig_call_with_self（本文件）：
 *   参数保持 (String a, String b, String c, UInt64 selfVal) 的 Swift 寄存器布局
 *   （x0..x5 = a/b/c，x6 = selfVal，x8 = sret），我们把 x6 放回 x20（swiftself），
 *   保存并恢复 Swift 自己的 x20，再经 orig_load_trampoline 重放原 3 条指令后跳到
 *   原函数 +12（0x100119f9c）。
 */

void *g_orig_target = 0;

__attribute__((naked)) void orig_load_trampoline(void) {
    __asm__ volatile(
        "stp d9, d8, [sp, #-0x70]!\n\t"
        "stp x28, x27, [sp, #0x10]\n\t"
        "stp x26, x25, [sp, #0x20]\n\t"
        "adrp x16, _g_orig_target@PAGE\n\t"
        "ldr x16, [x16, _g_orig_target@PAGEOFF]\n\t"
        "br x16\n\t"
    );
}

/* slot 直接指向这里：把宿主 swiftself（x20）变为第 4 个参数，x0..x5 / x8 原样透传 */
__attribute__((naked)) void ssts61_hook_entry(void) {
    __asm__ volatile(
        "mov x6, x20\n\t"
        "b _ssts61_hook_swift\n\t"
    );
}

/* Swift 回调原生实现：x0..x5 = 3 Strings, x6 = selfVal, x8 = sret */
__attribute__((naked)) void orig_call_with_self(void) {
    __asm__ volatile(
        "sub sp, sp, #0x20\n\t"
        "stp x29, x30, [sp, #0x10]\n\t"
        "str x20, [sp]\n\t"
        "mov x20, x6\n\t"
        "bl _orig_load_trampoline\n\t"
        "ldr x20, [sp]\n\t"
        "ldp x29, x30, [sp, #0x10]\n\t"
        "add sp, sp, #0x20\n\t"
        "ret\n\t"
    );
}

/* 主程序 slide：dylib 的 Swift 侧经此获取镜像基址（避免 @_silgen_name 处理 dyld 符号） */
uint64_t ssts61_main_slide(void) {
    const struct mach_header *h = _dyld_get_image_header(0);
    return (uint64_t)(uintptr_t)h - 0x100000000ULL;
}

void ssts61_set_orig(void *p) { g_orig_target = p; }
void ssts61_set_slot(void *slot, void *fn) { *(void **)slot = fn; }

extern void ssts61_hook_swift(void);   /* Swift 实现（@_silgen_name） */
void *ssts61_hook_addr(void) { return (void *)&ssts61_hook_entry; }

extern void ssts61_boot(void);

__attribute__((constructor)) static void ssts61_ctor(void) { ssts61_boot(); }

/* ---- Pro 解锁桥：通过宿主 KeyPath 调用 Combine Published 静态下标 ---- */
// 调用 swift_getKeyPath 的导入桩：x0=图案地址，x1=args(0)
void *ssts61_get_keypath(void *stub, void *pattern) {
    void *(*fn)(void *, void *) = (void *(*)(void *, void *))stub;
    return fn(pattern, 0);
}

// x0=fn, x1=self, x2=kp1, x3=kp2, x4=out（x8 为泛型返回值间接缓冲）
// 注意：blr 会覆盖 x30，naked 函数必须先保存 x30（否则 callee 返回后 ret 跳到自身死循环）
__attribute__((naked)) void ssts61_call_get(void) {
    __asm__ volatile(
        "stp x29, x30, [sp, #-0x10]!\n\t"
        "mov x8, x4\n\t"
        "mov x9, x0\n\t"
        "mov x0, x1\n\t"
        "mov x1, x2\n\t"
        "mov x2, x3\n\t"
        "blr x9\n\t"
        "ldp x29, x30, [sp], #0x10\n\t"
        "ret\n\t"
    );
}

// x0=fn, x1=&newValue, x2=self, x3=kp1, x4=kp2
__attribute__((naked)) void ssts61_call_set(void) {
    __asm__ volatile(
        "stp x29, x30, [sp, #-0x10]!\n\t"
        "mov x9, x0\n\t"
        "mov x0, x1\n\t"
        "mov x1, x2\n\t"
        "mov x2, x3\n\t"
        "mov x3, x4\n\t"
        "blr x9\n\t"
        "ldp x29, x30, [sp], #0x10\n\t"
        "ret\n\t"
    );
}

// 调用 swift_release 桩释放 KeyPath 对象：x0=stub, x1=obj
void ssts61_release(void *stub, void *p) {
    void (*fn)(void *) = (void (*)(void *))stub;
    fn(p);
}

/* ---- 诊断 hook：SenseVoiceRunner init(0x1000efcc8) 入口记录参数 -------- */
void *g_model_orig = 0;
void ssts61_set_model_orig(void *p) { g_model_orig = p; }

extern void ssts61_log_model_args(void *regs);

__attribute__((naked)) void ssts61_model_init_entry(void) {
    __asm__ volatile(
        "stp x29, x30, [sp, #-0x50]!\n\t"
        "stp x0, x1, [sp, #0x10]\n\t"
        "stp x2, x3, [sp, #0x20]\n\t"
        "stp x4, x5, [sp, #0x30]\n\t"
        "stp x6, x7, [sp, #0x40]\n\t"
        "add x0, sp, #0x10\n\t"
        "bl _ssts61_log_model_args\n\t"
        "ldp x6, x7, [sp, #0x40]\n\t"
        "ldp x4, x5, [sp, #0x30]\n\t"
        "ldp x2, x3, [sp, #0x20]\n\t"
        "ldp x0, x1, [sp, #0x10]\n\t"
        "ldp x29, x30, [sp], #0x50\n\t"
        "b _ssts61_model_tramp\n\t"
    );
}

__attribute__((naked)) void ssts61_model_tramp(void) {
    __asm__ volatile(
        "str x28, [sp, #-0x60]!\n\t"
        "stp x27, x26, [sp, #0x10]\n\t"
        "stp x25, x24, [sp, #0x20]\n\t"
        "adrp x16, _g_model_orig@PAGE\n\t"
        "ldr x16, [x16, _g_model_orig@PAGEOFF]\n\t"
        "br x16\n\t"
    );
}

void *ssts61_model_hook_addr(void) { return (void *)&ssts61_model_init_entry; }

// 调用 swift_retain 桩：x0=stub, x1=obj
void ssts61_retain(void *stub, void *p) {
    void (*fn)(void *) = (void (*)(void *))stub;
    fn(p);
}
