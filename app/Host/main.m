#import <UIKit/UIKit.h>
#import <TargetConditionals.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <os/proc.h>
#import <pthread.h>
#import <fcntl.h>
#import <unistd.h>
#import <mach/mach.h>
#import <mach/thread_act.h>
#import <sys/sysctl.h>
#import <malloc/malloc.h>
#import <libkern/OSAtomic.h>
#include <signal.h>
#include <execinfo.h>
#include <string.h>
#include <sys/ucontext.h>
#include <sys/mman.h>
#include <CommonCrypto/CommonDigest.h>
#include <libkern/OSCacheControl.h>
// MacCompat.framework 没有公开头文件，这个符号在 ACAppKit.m 里实现。
void ACInstallMetalShims(id device);
#import "ACHaptics.h"
#import "ACHapticsPanel.h"
#import "ACTouchControls.h"

// AC Shadows 的 iOS 宿主：正常的 UIKit 外壳，负责把游戏自己的 main() 跑起来。
// 游戏二进制被改写成 dylib（build/game/scimitar.dylib），AppKit 由 MacCompat 兜住。

static pthread_t gGameThread;
static dispatch_source_t gSampler;

static void DumpGameThread(void);

/// 恢复/兼容开关默认全开：点图标启动拿不到 devicectl 传入的环境变量，而游戏
/// 离开这套兼容在 iOS 上根本跑不起来（无 AC_LEAK_DELETE 时 ScimitarMain 在
/// +0x270f8c 分配器校验直接崩、黑屏闪退）。需要 A/B 对比时显式传 0 关闭，
/// 例如 AC_LEAK_DELETE=0。
static BOOL ACEnvOn(const char *name) {
    const char *value = getenv(name);
    return value == NULL || value[0] != '0';
}

static void Stage(NSString *text) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/guest-load.log"];
    FILE *file = fopen(path.fileSystemRepresentation, "a");
    if (file) {
        fprintf(file, "%s\n", text.UTF8String);
        fclose(file);
    }
    NSLog(@"AC_HOST %@", text);
}

/// 致命信号（SIGBUS/SIGSEGV/SIGABRT…）的现场：崩溃报告只给偏移，而且
/// 游戏跑在 Loading Thread 上，没这份栈就只能靠猜是谁踩了内存。
/// 只做最小事：把信号号 + 出错地址 + 寄存器 + 帧指针链写进 guest-load.log，
/// 然后交回系统默认处置。
/// 崩溃现场安全读：目标可能是未映射地址，vm_read_overwrite 不会像直接解引用那样再崩一次。
static BOOL ACSafeReadBytes(uint64_t address, void *destination, size_t size) {
    vm_size_t outSize = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)address, (vm_size_t)size,
                             (vm_address_t)destination, &outSize) == KERN_SUCCESS
           && outSize == size;
}

static BOOL ACSafeReadWord(uint64_t address, uint64_t *value) {
    return ACSafeReadBytes(address, value, sizeof(*value));
}

/// 阶段 1 的 brk 打点：只在三个自己埋的 cave 地址上生效 —— 记一行现场后把
/// pc 前推 4 字节跳过 brk，目标线程原样继续（等于自带 tracepoint，不接 lldb、
/// 不空转）。其它 SIGTRAP（例如引擎分配器自己的 brk #1 失败路径）返回 0，
/// 交给下面的完整转储逻辑。
static int ACTrapProbe(int number, void *context) {
    if (number != SIGTRAP || !context) return 0;
    ucontext_t *uc = (ucontext_t *)context;
    arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
    uint64_t pc = arm_thread_state64_get_pc(*state);

    // 基址不能用 dladdr：它按"最近镜像"归属，pc 略超出范围时会错归到别的镜像
    //（实测把 scimitar 的洞穴 pc 归给 MacCompat，偏移 0x39d94c20 —— 基址一错，
    // 三个洞穴永远匹配不上，brk 落进完整崩溃路径，进程被默认处置杀死）。
    // 改为按镜像名精确扫 _dyld 表找 scimitar 的 header 地址。
    static uint64_t imageBase;
    if (!imageBase) {
        for (uint32_t index = _dyld_image_count(); index > 0; index--) {
            const char *name = _dyld_get_image_name(index - 1);
            if (name && strstr(name, "scimitar.dylib")) {
                imageBase = (uint64_t)_dyld_get_image_header(index - 1);
                break;
            }
        }
        if (!imageBase) return 0;
    }
    uint64_t offset = pc - imageBase;
    int probe;
    if (offset == 0x3878c00) probe = 0;        // A1：分配失败守卫
    else if (offset == 0x3878c10) probe = 1;   // A2：段表耗尽哨兵
    else if (offset == 0x3878c20) probe = 2;   // A3：seek 调用
    else return 0;

    static unsigned counts[3];
    unsigned seen = counts[probe]++;
    if (seen < 200) {
        char path[1024];
        const char *home = getenv("HOME");
        FILE *file = NULL;
        if (home) {
            snprintf(path, sizeof(path), "%s/Documents/guest-load.log", home);
            file = fopen(path, "a");
        }
        if (file) {
            char threadName[64] = {0};
            pthread_getname_np(pthread_self(), threadName, sizeof(threadName));
            uint64_t lr = arm_thread_state64_get_lr(*state);
            if (probe == 0) {
                fprintf(file, "TRAP A1_NEWFAIL #%u x0=%#llx x1=%#llx size=%#llx "
                        "x3=%#llx x21=%#llx lr=%#llx thread=%s\n",
                        seen + 1, (unsigned long long)state->__x[0],
                        (unsigned long long)state->__x[1],
                        (unsigned long long)state->__x[2],
                        (unsigned long long)state->__x[3],
                        (unsigned long long)state->__x[21],
                        (unsigned long long)lr, threadName[0] ? threadName : "?");
            } else if (probe == 1) {
                uint64_t walker = state->__x[0];
                uint32_t idx = 0, capRaw = 0, maxWin = 0, e0Len = 0, e0Off = 0,
                         e1Len = 0, e1Off = 0;
                uint64_t segbase = 0;
                ACSafeReadBytes(walker + 0x88, &idx, 4);
                ACSafeReadBytes(walker + 0x40, &capRaw, 4);
                ACSafeReadBytes(walker + 0xc8, &maxWin, 4);
                if (ACSafeReadWord(walker + 0x38, &segbase) && segbase) {
                    ACSafeReadBytes(segbase, &e0Len, 4);
                    ACSafeReadBytes(segbase + 4, &e0Off, 4);
                    ACSafeReadBytes(segbase + 8, &e1Len, 4);
                    ACSafeReadBytes(segbase + 12, &e1Off, 4);
                }
                fprintf(file, "TRAP A2_SEGEND #%u walker=%#llx idx=%u cap=%u "
                        "segbase=%#llx e0=%u/%#x e1=%u/%#x maxWin=%#x thread=%s\n",
                        seen + 1, (unsigned long long)walker, idx, capRaw & 0x3fffffff,
                        (unsigned long long)segbase, e0Len, e0Off, e1Len, e1Off,
                        maxWin, threadName[0] ? threadName : "?");
            } else {
                uint64_t loader = state->__x[20];
                uint64_t sp = arm_thread_state64_get_sp(*state);
                uint32_t f178 = 0, f17c = 0, f18c = 0, consumed = 0;
                uint64_t link30 = 0, wIdx = 0, wCap = 0;
                ACSafeReadBytes(sp + 0x178, &f178, 4);
                ACSafeReadBytes(sp + 0x17c, &f17c, 4);
                ACSafeReadBytes(sp + 0x18c, &f18c, 4);
                ACSafeReadBytes(loader + 0xac, &consumed, 4);
                ACSafeReadWord(loader + 0x30, &link30);
                if (link30) {
                    ACSafeReadWord(link30 + 0x88, &wIdx);
                    ACSafeReadWord(link30 + 0x40, &wCap);
                }
                fprintf(file, "TRAP A3_SEEK #%u loader=%#llx target=%#x "
                        "f178=%#x f17c=%#x f18c=%#x consumed=%#x "
                        "link30=%#llx walkerIdx=%#llx walkerCap=%#llx thread=%s\n",
                        seen + 1, (unsigned long long)loader,
                        (unsigned)state->__x[1], f178, f17c, f18c, consumed,
                        (unsigned long long)link30, (unsigned long long)wIdx,
                        (unsigned long long)wCap, threadName[0] ? threadName : "?");
                // 阶段 2-B 取证：x20 已实测就是 walker 本体（与 A2 的 walker 同值）。
                // 打印窗口相位（cursor/limit/idx/cap）+ 游标前 32 字节原始数据 +
                // 栈上完整记录字段（sp+0x160..0x1a0），用于把三个 u32 定位到流内
                // 绝对偏移并与解码器输出对齐。
                uint64_t cursor = 0, limit = 0, segIdx = 0, segCap = 0, bufA = 0;
                uint32_t cursorLow = 0;
                ACSafeReadBytes(loader + 0xa8, &cursorLow, 4);   // u32 游标位（+0xac 是 consumed）
                cursor = cursorLow;
                ACSafeReadWord(loader + 0x98, &limit);
                ACSafeReadWord(loader + 0x88, &segIdx);
                ACSafeReadWord(loader + 0x40, &segCap);
                ACSafeReadWord(loader + 0x90, &bufA);
                fprintf(file, "TRAP A3_WIN walker=%#llx cursor=%#llx limit=%#llx "
                        "idx=%llu cap=%llu bufA=%#llx thread=%s\n",
                        (unsigned long long)loader, (unsigned long long)cursor,
                        (unsigned long long)limit,
                        (unsigned long long)segIdx,
                        (unsigned long long)(segCap & 0x3fffffff), (unsigned long long)bufA,
                        threadName[0] ? threadName : "?");
                if (bufA && cursor >= bufA && cursor - bufA <= 0x40000) {
                    uint64_t start = cursor >= bufA + 48 ? cursor - 48 : bufA;
                    unsigned char bytes[48] = {0};
                    size_t want = (size_t)(cursor - start);
                    if (want > sizeof(bytes)) want = sizeof(bytes);
                    if (ACSafeReadBytes(start, bytes, want)) {
                        fprintf(file, "TRAP A3_PRECURSOR start=%#llx len=%zu: ",
                                (unsigned long long)start, want);
                        for (size_t i = 0; i < want; i++)
                            fprintf(file, "%02x", bytes[i]);
                        fprintf(file, "\n");
                    }
                }
                // 解码流开头 96 字节：manifest 段的头部（预期含子 bigfile 名字表）。
                if (bufA) {
                    unsigned char head[96] = {0};
                    if (ACSafeReadBytes(bufA, head, sizeof(head))) {
                        fprintf(file, "TRAP A3_BUFHEAD: ");
                        for (size_t i = 0; i < sizeof(head); i++)
                            fprintf(file, "%02x", head[i]);
                        fprintf(file, "\n");
                    }
                }
                uint32_t stackWords[16] = {0};
                if (ACSafeReadBytes(sp + 0x160, stackWords, sizeof(stackWords))) {
                    fprintf(file, "TRAP A3_STACK sp+0x160:");
                    for (size_t i = 0; i < 16; i++)
                        fprintf(file, " %08x", stackWords[i]);
                    fprintf(file, "\n");
                }
                // loader（=x20）的 chunk 供应层：+0xd8 当前 chunk 对象、+0xe0 源游标、
                // +0xe8 余量、+0xf0 基址；chunk 对象 +0x20 数据指针、+0x20? 偏移、
                // +0x2c 标志。用于判定"chunk 目录只有 manifest 一条"假设。
                {
                    uint64_t chunkPtr = 0, srcCursor = 0, remaining = 0, base = 0;
                    ACSafeReadWord(loader + 0xd8, &chunkPtr);
                    ACSafeReadWord(loader + 0xe0, &srcCursor);
                    ACSafeReadWord(loader + 0xe8, &remaining);
                    ACSafeReadWord(loader + 0xf0, &base);
                    fprintf(file, "TRAP A3_LOADER chunk=%#llx srccur=%#llx rem=%#llx "
                            "base=%#llx thread=%s\n",
                            (unsigned long long)chunkPtr,
                            (unsigned long long)srcCursor,
                            (unsigned long long)remaining,
                            (unsigned long long)base,
                            threadName[0] ? threadName : "?");
                    if (chunkPtr) {
                        uint64_t dataPtr = 0, off32 = 0;
                        uint32_t flags32 = 0, size32 = 0;
                        ACSafeReadWord(chunkPtr, &dataPtr);
                        ACSafeReadWord(chunkPtr + 0x20, &off32);
                        ACSafeReadBytes(chunkPtr + 0x2c, &flags32, 4);
                        ACSafeReadBytes(chunkPtr + 0x24, &size32, 4);
                        fprintf(file, "TRAP A3_CHUNK obj=%#llx data=%#llx off=%#llx "
                                "size=%#x flags=%#x\n",
                                (unsigned long long)chunkPtr,
                                (unsigned long long)dataPtr,
                                (unsigned long long)off32, size32, flags32);
                    }
                }
            }
            fclose(file);
        }
    }
    arm_thread_state64_set_pc_fptr(*state, (void *)(uintptr_t)(pc + 4));
    return 1;
}

#pragma mark - 崩溃第一现场快照（async-signal-safe）

// 旧 handler 一进来就 getenv/fopen/snprintf/dladdr，这些都不是 async-signal-safe：
// 崩溃时若别的线程正持有 malloc/stdio 锁，handler 会卡死在日志里，最关键的 pc/lr 反而丢。
// 这里在正常上下文预先把日志 fd 打开、把镜像表快照好；信号上下文里只做
// 「读寄存器 + 查表 + 手写数字转文本 + write()」，既不用 malloc 也不碰 stdio。
// 记录本身就是可读文本，不需要下次启动再解析。

#define AC_CRASH_IMAGE_LIMIT 32
#define AC_CRASH_NAME_LIMIT 64
#define AC_CRASH_TEXT_LIMIT 2048

typedef struct {
    uintptr_t base;
    char name[AC_CRASH_NAME_LIMIT];
} ACCrashImage;

static ACCrashImage sCrashImages[AC_CRASH_IMAGE_LIMIT];
static volatile int sCrashImageCount = 0;
static int sCrashLogFD = -1;
static uint32_t sCrashSequence = 0;
static pthread_t sCrashMainThread = NULL;
static BOOL sCrashPrepared = NO;

static size_t ACCrashAppendText(char *buffer, size_t capacity, size_t offset, const char *text) {
    if (!text) return offset;
    while (*text && offset + 1 < capacity) buffer[offset++] = *text++;
    return offset;
}

static size_t ACCrashAppendInt(char *buffer, size_t capacity, size_t offset, long value) {
    char digits[24];
    int length = 0;
    if (value < 0) {
        if (offset + 1 < capacity) buffer[offset++] = '-';
        value = -value;
    }
    if (value == 0) digits[length++] = '0';
    while (value > 0 && length < 20) {
        digits[length++] = (char)('0' + value % 10);
        value /= 10;
    }
    while (length > 0 && offset + 1 < capacity) buffer[offset++] = digits[--length];
    return offset;
}

static size_t ACCrashAppendHex(char *buffer, size_t capacity, size_t offset, uint64_t value) {
    char digits[17];
    int length = 0;
    if (value == 0) digits[length++] = '0';
    while (value && length < 16) {
        digits[length++] = "0123456789abcdef"[value & 0xF];
        value >>= 4;
    }
    if (offset + 2 < capacity) {
        buffer[offset++] = '0';
        buffer[offset++] = 'x';
    }
    while (length > 0 && offset + 1 < capacity) buffer[offset++] = digits[--length];
    return offset;
}

/// 地址落在哪个镜像的哪个偏移。镜像表按 base 升序不可保证，但镜像不重叠：
/// 取 base <= address 里最大的那个就是所属镜像。查表只有普通内存比较，可安全用于信号上下文。
static size_t ACCrashAppendImage(char *buffer, size_t capacity, size_t offset, uintptr_t address) {
    int count = __atomic_load_n(&sCrashImageCount, __ATOMIC_ACQUIRE);
    int best = -1;
    uintptr_t bestBase = 0;
    for (int index = 0; index < count; index++) {
        uintptr_t base = sCrashImages[index].base;
        if (base <= address && base >= bestBase) {
            bestBase = base;
            best = index;
        }
    }
    if (best < 0) return ACCrashAppendText(buffer, capacity, offset, "?");
    offset = ACCrashAppendText(buffer, capacity, offset, sCrashImages[best].name);
    offset = ACCrashAppendText(buffer, capacity, offset, "+");
    return ACCrashAppendHex(buffer, capacity, offset, address - bestBase);
}

/// 正常上下文调用：启动时一次，之后每次 dlopen 成功后刷新（scimitar 是后加载的）。
static void ACCrashRefreshImages(void) {
    ACCrashImage next[AC_CRASH_IMAGE_LIMIT];
    int count = 0;
    uint32_t total = _dyld_image_count();
    for (uint32_t index = 0; index < total && count < AC_CRASH_IMAGE_LIMIT; index++) {
        const void *header = _dyld_get_image_header(index);
        const char *path = _dyld_get_image_name(index);
        if (!header) continue;
        const char *leaf = path ? strrchr(path, '/') : NULL;
        leaf = leaf ? leaf + 1 : path;
        next[count].base = (uintptr_t)header;
        size_t length = leaf ? strlen(leaf) : 0;
        if (length >= AC_CRASH_NAME_LIMIT) length = AC_CRASH_NAME_LIMIT - 1;
        if (length) memcpy(next[count].name, leaf, length);
        next[count].name[length] = '\0';
        count++;
    }
    // 先写表项、最后发布计数：信号上下文只可能看到完整记录。
    for (int index = 0; index < count; index++) sCrashImages[index] = next[index];
    __atomic_store_n(&sCrashImageCount, count, __ATOMIC_RELEASE);
}

/// 正常上下文调用（main 安装 handler 之前）。只开一次 fd、记一次主线程身份。
static void ACCrashPrepare(void) {
    if (!sCrashPrepared) {
        sCrashMainThread = pthread_self();
    }
    if (sCrashLogFD < 0) {
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                  NSUserDomainMask, YES).firstObject;
        NSString *path = [documents stringByAppendingPathComponent:@"crash-snapshot.log"];
        sCrashLogFD = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0600);
    }
    ACCrashRefreshImages();
    sCrashPrepared = YES;
}

static void ACCrashWriteSnapshot(int number, siginfo_t *info, void *context) {
    if (sCrashLogFD < 0) return;
    ucontext_t *uc = (ucontext_t *)context;
    uint64_t pc = 0, lr = 0, sp = 0, fp = 0;
    uint64_t x[29] = {0};
    if (uc) {
        arm_thread_state64_t state = uc->uc_mcontext->__ss;
        pc = arm_thread_state64_get_pc(state);
        lr = arm_thread_state64_get_lr(state);
        sp = arm_thread_state64_get_sp(state);
        fp = arm_thread_state64_get_fp(state);
        for (int index = 0; index < 29; index++) x[index] = state.__x[index];
    }

    char text[AC_CRASH_TEXT_LIMIT];
    size_t offset = 0;
    offset = ACCrashAppendText(text, sizeof(text), offset, "ACCRASH seq=");
    offset = ACCrashAppendInt(text, sizeof(text), offset, (long)sCrashSequence);
    sCrashSequence += 1;
    offset = ACCrashAppendText(text, sizeof(text), offset, " sig=");
    offset = ACCrashAppendInt(text, sizeof(text), offset, number);
    offset = ACCrashAppendText(text, sizeof(text), offset, " code=");
    offset = ACCrashAppendInt(text, sizeof(text), offset, info ? info->si_code : 0);
    offset = ACCrashAppendText(text, sizeof(text), offset, " addr=");
    offset = ACCrashAppendHex(text, sizeof(text), offset, info ? (uintptr_t)info->si_addr : 0);
    offset = ACCrashAppendText(text, sizeof(text), offset, " tid=");
    offset = ACCrashAppendInt(text, sizeof(text), offset, (long)pthread_mach_thread_np(pthread_self()));
    offset = ACCrashAppendText(text, sizeof(text), offset, " main=");
    offset = ACCrashAppendText(text, sizeof(text), offset,
                               pthread_self() == sCrashMainThread ? "1\n" : "0\n");
    offset = ACCrashAppendText(text, sizeof(text), offset, "  pc=");
    offset = ACCrashAppendHex(text, sizeof(text), offset, pc);
    offset = ACCrashAppendText(text, sizeof(text), offset, " ");
    offset = ACCrashAppendImage(text, sizeof(text), offset, (uintptr_t)pc);
    offset = ACCrashAppendText(text, sizeof(text), offset, "\n  lr=");
    offset = ACCrashAppendHex(text, sizeof(text), offset, lr);
    offset = ACCrashAppendText(text, sizeof(text), offset, " ");
    offset = ACCrashAppendImage(text, sizeof(text), offset, (uintptr_t)lr);
    offset = ACCrashAppendText(text, sizeof(text), offset, "\n  sp=");
    offset = ACCrashAppendHex(text, sizeof(text), offset, sp);
    offset = ACCrashAppendText(text, sizeof(text), offset, " fp=");
    offset = ACCrashAppendHex(text, sizeof(text), offset, fp);
    for (int base = 0; base < 29; base += 10) {
        int end = base + 10;
        if (end > 29) end = 29;
        offset = ACCrashAppendText(text, sizeof(text), offset, "\n  x");
        offset = ACCrashAppendInt(text, sizeof(text), offset, base);
        offset = ACCrashAppendText(text, sizeof(text), offset, "..");
        offset = ACCrashAppendInt(text, sizeof(text), offset, end - 1);
        offset = ACCrashAppendText(text, sizeof(text), offset, ":");
        for (int index = base; index < end; index++) {
            offset = ACCrashAppendText(text, sizeof(text), offset, " x");
            offset = ACCrashAppendInt(text, sizeof(text), offset, index);
            offset = ACCrashAppendText(text, sizeof(text), offset, "=");
            offset = ACCrashAppendHex(text, sizeof(text), offset, x[index]);
        }
    }
    offset = ACCrashAppendText(text, sizeof(text), offset, "\n");
    // 单次 write：整条记录连续落盘，且不经过 stdio 的任何锁。
    write(sCrashLogFD, text, offset);
}

static void ACFatalSignalHandler(int number, siginfo_t *info, void *context) {
    // 第一现场快照：只读寄存器 + 查预先构建的镜像表 + 手写十六进制 + write()。
    // 这一步先于下面所有 getenv/fopen/snprintf/dladdr，保证即使旧的分析路径卡死，
    // pc/lr/sp/fp、fault addr、线程号、命中镜像+偏移也已经落盘。
    ACCrashWriteSnapshot(number, info, context);
    if (ACTrapProbe(number, context)) return;

    char path[1024];
    const char *home = getenv("HOME");
    if (!home) return;
    snprintf(path, sizeof(path), "%s/Documents/guest-load.log", home);
    FILE *file = fopen(path, "a");
    if (!file) return;

    ucontext_t *uc = (ucontext_t *)context;
    uint64_t pc = 0, lr = 0, sp = 0, fp = 0;
    uint64_t x[29] = {0};
    if (uc) {
        arm_thread_state64_t state = uc->uc_mcontext->__ss;
        pc = arm_thread_state64_get_pc(state);
        lr = arm_thread_state64_get_lr(state);
        sp = arm_thread_state64_get_sp(state);
        fp = arm_thread_state64_get_fp(state);
        for (int index = 0; index < 29; index++) x[index] = state.__x[index];
    }
    char threadName[64] = {0};
    pthread_getname_np(pthread_self(), threadName, sizeof(threadName));

    fprintf(file, "CRASH signal=%d addr=%p code=%d thread=%s\n",
            number, info ? info->si_addr : NULL, info ? info->si_code : 0,
            threadName[0] ? threadName : "?");
    Dl_info where;
    uintptr_t imageBase = 0;
    if (dladdr((void *)pc, &where) && where.dli_fname) {
        imageBase = (uintptr_t)where.dli_fbase;
        fprintf(file, "  pc=%#llx %s+0x%llx\n", (unsigned long long)pc, where.dli_fname,
                (unsigned long long)(pc - imageBase));
    } else {
        fprintf(file, "  pc=%#llx\n", (unsigned long long)pc);
    }
    fprintf(file, "  lr=%#llx sp=%#llx fp=%#llx\n",
            (unsigned long long)lr, (unsigned long long)sp, (unsigned long long)fp);
    for (int base = 0; base < 29; base += 9) {
        int end = base + 9;
        if (end > 29) end = 29;
        fprintf(file, "  x%d..x%d:", base, end - 1);
        for (int index = base; index < end; index++) {
            fprintf(file, " x%d=%#llx", index, (unsigned long long)x[index]);
        }
        fprintf(file, "\n");
    }

    // 空容器崩溃：x19 是崩溃函数的 this，[x19] 是 vtable，vtable[-1] 指向 type_info，
    // type_info+8 是 mangled 类名。类名能把「到底哪个子系统拿到空列表」直接点出来。
    uint64_t vtable = 0;
    if (x[19] && ACSafeReadWord(x[19], &vtable) && vtable) {
        uint64_t typeinfo = 0;
        if (ACSafeReadWord(vtable - 8, &typeinfo) && typeinfo) {
            uint64_t name = 0;
            if (ACSafeReadWord(typeinfo + 8, &name) && name) {
                char text[160] = {0};
                if (ACSafeReadBytes(name, text, sizeof(text) - 1)) {
                    fprintf(file, "  RTTI this=%s\n", text);
                }
            }
        }
        uint64_t array = 0, count = 0;
        ACSafeReadWord(x[19] + 0x10, &array);
        ACSafeReadWord(x[19] + 0x18, &count);
        fprintf(file, "  container this=%#llx vtable=%#llx array=%#llx count=%llu slots=%llu\n",
                (unsigned long long)x[19], (unsigned long long)vtable,
                (unsigned long long)array, (unsigned long long)count,
                (unsigned long long)((count & 0x3fff) << 3) / 8);
        // 选择器只看元素对象的三个分数（描述符 +0xd0/+0x88/+0x100）和标志位
        // +0x36 的 bit6，把这几项打出来就能判断它为什么被跳过。
        if (array) {
            uint64_t slots = (count & 0x3fff);
            for (unsigned slot = 0; slot < 4 && slot < slots; slot++) {
                uint64_t element = 0, object = 0, id40 = 0, id50 = 0, use44 = 0;
                if (!ACSafeReadWord(array + slot * 8, &element) || !element) break;
                ACSafeReadWord(element, &object);
                ACSafeReadWord(element + 0x40, &id40);
                ACSafeReadWord(element + 0x44, &use44);
                ACSafeReadWord(element + 0x50, &id50);
                uint64_t desc = 0, flagWord = 0;
                uint64_t f88 = 0, fd0 = 0, f100 = 0;
                if (object) {
                    ACSafeReadWord(object + 0x678, &desc);
                    ACSafeReadWord(object + 0x30, &flagWord);
                    if (desc) {
                        ACSafeReadWord(desc + 0x88, &f88);
                        ACSafeReadWord(desc + 0xd0, &fd0);
                        ACSafeReadWord(desc + 0x100, &f100);
                    }
                }
                fprintf(file,
                        "  slot%d element=%#llx object=%#llx desc=%#llx flags=%#x "
                        "desc88=%d descD0=%d desc100=%d elem40=%d elem44=%d elem50=%d\n",
                        slot, (unsigned long long)element, (unsigned long long)object,
                        (unsigned long long)desc, (unsigned)((flagWord >> 0x30) & 0xff),
                        (int)(f88 & 0xffffffff), (int)(fd0 & 0xffffffff),
                        (int)(f100 & 0xffffffff), (int)(id40 & 0xffffffff),
                        (int)(use44 & 0xffffffff), (int)(id50 & 0xffffffff));
            }
        }
    }

    // 帧指针链：vm_read_overwrite 不分配内存，比 backtrace() 更适合崩溃现场。
    // 顺手记下 scimitar 的运行期基址——下面的 PEEK 要用它换算镜像内全局。
    uintptr_t scimitarBase = 0;
    uint64_t frame = fp;
    for (int index = 0; index < 32 && frame; index++) {
        uint64_t words[2] = {0, 0};
        vm_size_t outSize = 0;
        if (vm_read_overwrite(mach_task_self(), frame, sizeof(words),
                              (vm_address_t)words, &outSize) != KERN_SUCCESS
            || outSize != sizeof(words)) {
            break;
        }
        Dl_info symbol;
        if (words[1] && dladdr((void *)words[1], &symbol) && symbol.dli_fname) {
            fprintf(file, "  frame#%d fp=%#llx ret=%#llx %s+0x%llx\n",
                    index, (unsigned long long)frame, (unsigned long long)words[1],
                    symbol.dli_fname,
                    (unsigned long long)(words[1] - (uintptr_t)symbol.dli_fbase));
            if (!scimitarBase && strstr(symbol.dli_fname, "scimitar"))
                scimitarBase = (uintptr_t)symbol.dli_fbase;
        } else {
            fprintf(file, "  frame#%d fp=%#llx ret=%#llx\n",
                    index, (unsigned long long)frame, (unsigned long long)words[1]);
        }
        if (words[0] <= frame) break;
        frame = words[0];
    }

    // memcmp 家族崩溃（pc 落在 libsystem_platform 等系统库）：把比较双方的内容
    // 和 reader 上下文拍下来。bcmp 的长度在崩溃时刻已不可靠（叶子函数改写 x30），
    // 但两个操作数的内容 + cursor/end 能直接回答「在比什么、流走到哪了」。
    if (number == SIGSEGV) {
        if (x[0] && x[1]) {
            unsigned char left[48] = {0}, right[48] = {0};
            size_t leftLength = 0, rightLength = 0;
            while (leftLength < sizeof(left)
                   && ACSafeReadBytes(x[0] + leftLength, left + leftLength, 1)) leftLength++;
            while (rightLength < sizeof(right)
                   && ACSafeReadBytes(x[1] + rightLength, right + rightLength, 1)) rightLength++;
            if (leftLength || rightLength) {
                char leftText[3 * sizeof(left) + 4], rightText[3 * sizeof(right) + 4];
                for (size_t index = 0; index < sizeof(left); index++)
                    snprintf(leftText + index * 3, 4, "%02x ", left[index]);
                for (size_t index = 0; index < sizeof(right); index++)
                    snprintf(rightText + index * 3, 4, "%02x ", right[index]);
                fprintf(file, "  PEEK x0[%zu]=%s\n  PEEK x1[%zu]=%s\n",
                        leftLength, leftText, rightLength, rightText);
            }
        }
        uint64_t cursor = 0, end = 0;
        if (x[19] && ACSafeReadWord(x[19] + 0x20, &cursor)
            && ACSafeReadWord(x[19] + 0x28, &end)) {
            fprintf(file, "  PEEK ctx=%#llx cursor=%#llx end=%#llx remain=%lld\n",
                    (unsigned long long)x[19], (unsigned long long)cursor,
                    (unsigned long long)end, (long long)(end - cursor));
            // 反序列化流所在的 64KB 引擎页：开头（块的 magic/头）与结尾
            //（desync 发生处）各拍一段，对照 forge 文件就能确定块是什么、差在哪。
            uint64_t pageStart = cursor & ~0xffffULL;
            unsigned char head[96] = {0}, tail[48] = {0};
            size_t headLength = 0, tailLength = 0;
            while (headLength < sizeof(head)
                   && ACSafeReadBytes(pageStart + headLength, head + headLength, 1)) headLength++;
            uint64_t tailFrom = end > 0x30 ? end - 0x30 : end;
            while (tailLength < sizeof(tail)
                   && ACSafeReadBytes(tailFrom + tailLength, tail + tailLength, 1)) tailLength++;
            char headText[3 * sizeof(head) + 4], tailText[3 * sizeof(tail) + 4];
            for (size_t index = 0; index < sizeof(head); index++)
                snprintf(headText + index * 3, 4, "%02x ", head[index]);
            for (size_t index = 0; index < sizeof(tail); index++)
                snprintf(tailText + index * 3, 4, "%02x ", tail[index]);
            fprintf(file, "  PEEK page=%#llx head[%zu]=%s\n",
                    (unsigned long long)pageStart, headLength, headText);
            fprintf(file, "  PEEK tail(from end-0x30)[%zu]=%s\n", tailLength, tailText);
            // reader 的流对象（[ctx+0x30]，vtable+0x68 是它的 read）：
            // 用 RTTI 把类名读出来，直接点名这个流是文件流还是 HTTP 流；
            // [ctx+0x18] 是 32KB 窗口缓冲，[ctx+0x4c] 是流剩余字节数。
            uint64_t stream = 0;
            if (ACSafeReadWord(x[19] + 0x30, &stream) && stream) {
                uint64_t streamVtable = 0;
                if (ACSafeReadWord(stream, &streamVtable) && streamVtable) {
                    uint64_t typeinfo = 0, name = 0;
                    if (ACSafeReadWord(streamVtable - 8, &typeinfo) && typeinfo
                        && ACSafeReadWord(typeinfo + 8, &name) && name) {
                        char className[160] = {0};
                        if (ACSafeReadBytes(name, className, sizeof(className) - 1)) {
                            fprintf(file, "  PEEK stream=%#llx vtable=%#llx class=%s\n",
                                    (unsigned long long)stream,
                                    (unsigned long long)streamVtable, className);
                        }
                    }
                }
                uint64_t buffer = 0, remaining = 0;
                ACSafeReadWord(x[19] + 0x18, &buffer);
                ACSafeReadWord(x[19] + 0x4c, &remaining);
                fprintf(file, "  PEEK stream buffer=%#llx remaining=%llu\n",
                        (unsigned long long)buffer, (unsigned long long)remaining);
                // read 方法（vtable+0x68）的地址 + dladdr：不用 RTTI 也能定位类实现，
                // 对照反汇编即可分辨是文件流还是 HTTP 流。
                uint64_t readMethod = 0;
                if (ACSafeReadWord(streamVtable + 0x68, &readMethod) && readMethod) {
                    Dl_info method;
                    if (dladdr((void *)readMethod, &method) && method.dli_fname) {
                        fprintf(file, "  PEEK stream read=%#llx %s+0x%llx\n",
                                (unsigned long long)readMethod,
                                strstr(method.dli_fname, "scimitar") ? "scimitar" : method.dli_fname,
                                (unsigned long long)(readMethod - (uintptr_t)method.dli_fbase));
                    }
                }
                unsigned char ctxBytes[96] = {0};
                size_t ctxLength = 0;
                while (ctxLength < sizeof(ctxBytes)
                       && ACSafeReadBytes(x[19] + ctxLength, ctxBytes + ctxLength, 1)) ctxLength++;
                char ctxText[3 * sizeof(ctxBytes) + 4];
                for (size_t index = 0; index < sizeof(ctxBytes); index++)
                    snprintf(ctxText + index * 3, 4, "%02x ", ctxBytes[index]);
                fprintf(file, "  PEEK ctxBytes[%zu]=%s\n", ctxLength, ctxText);
            }
            // reader 的分发对（0x10cbc92a0：比较器函数指针 + 标志）与跨轮稳定的
            // 全局 0xBF67A98——dladdr 出来就能点名是哪个子系统在反序列化。
            if (scimitarBase) {
                uint64_t handler = 0, flag = 0, global = 0;
                ACSafeReadWord(scimitarBase + 0xcbc92a0, &handler);
                ACSafeReadWord(scimitarBase + 0xcbc92a8, &flag);
                ACSafeReadWord(scimitarBase + 0xbf67a98, &global);
                Dl_info info;
                const char *handlerName = "?";
                char handlerText[256];
                if (handler && dladdr((void *)handler, &info) && info.dli_fname) {
                    snprintf(handlerText, sizeof(handlerText), "%s+0x%llx",
                             strstr(info.dli_fname, "scimitar") ? "scimitar" : info.dli_fname,
                             (unsigned long long)(handler - (uintptr_t)info.dli_fbase));
                    handlerName = handlerText;
                }
                fprintf(file, "  PEEK dispatch handler=%#llx(%s) flag=%#llx global=%#llx\n",
                        (unsigned long long)handler, handlerName,
                        (unsigned long long)flag, (unsigned long long)global);
            }
        }
    }
    fclose(file);

    // 诊断开关：选择器在容器里找不到可用元素时会把 x22 置 0 后继续解引用
    // （游戏自身的空指针缺陷）。这里不跳过函数，而是把唯一候选直接填回 x22
    // 并让 w20 等于它的 id，代码就能走完自己的正常分支（含两次 unlock），
    // 锁的计数保持平衡、返回值也是合法 id。
    uintptr_t crashOffset = imageBase ? pc - imageBase : 0;
    if (uc && number == SIGSEGV && ACEnvOn("AC_SKIP_SELECT") && imageBase
        && (crashOffset == 0x7f64018 || crashOffset == 0x7f64068)) {
        uint64_t array = 0, first = 0, firstID = 0;
        ACSafeReadWord(x[19] + 0x10, &array);
        if (array) ACSafeReadWord(array, &first);
        if (first) {
            ACSafeReadWord(first + 0x40, &firstID);
            arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
            state->__x[22] = first;
            if ((state->__x[20] & 0xffffffffULL) == 0xffffffffULL)
                state->__x[20] = firstID & 0xffffffff;   // 让返回值是合法 id
            FILE *recover = fopen(path, "a");
            if (recover) {
                fprintf(recover,
                        "  FIX_SELECT offset=%#lx x22=%#llx w20=%#llx（唯一候选）\n",
                        (unsigned long)crashOffset, (unsigned long long)first,
                        (unsigned long long)(firstID & 0xffffffff));
                fclose(recover);
            }
            return;   // pc 不变，故障指令会重新执行
        }
    }

    // 下一个卡点：USHttpEngine 初始化时读全局 0x10bfd15d8（配置根节点）得到 null，
    // 三层调用全部按 this 解引用。这里沿帧指针上跳两级，直接从最外层函数返回，
    // 相当于这次「配置节点遍历」什么都没做，让主线程继续往下走。
    if (uc && number == SIGSEGV && ACEnvOn("AC_SKIP_HTTP") && imageBase
        && crashOffset == 0x27055d8 && x[0] == 0) {
        uint64_t f0 = fp, f1 = 0, f2 = 0;
        if (f0 && ACSafeReadWord(f0, &f1) && f1 && ACSafeReadWord(f1, &f2) && f2) {
            uint64_t prevfp = 0, ret = 0, savedX20 = 0, savedX19 = 0;
            if (ACSafeReadWord(f2, &prevfp) && ACSafeReadWord(f2 + 8, &ret)
                && ACSafeReadWord(f2 - 0x10, &savedX20)
                && ACSafeReadWord(f2 - 0x8, &savedX19) && ret) {
                arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
                state->__x[19] = savedX19;
                state->__x[20] = savedX20;
                state->__fp = prevfp;
                state->__lr = ret;
                state->__sp = f2 + 0x10;
                state->__pc = ret;
                state->__x[0] = 0;
                FILE *recover = fopen(path, "a");
                if (recover) {
                    fprintf(recover, "  SKIP_HTTP 配置根节点为 null，从 0x1027038a4 返回 %#llx\n",
                            (unsigned long long)ret);
                    fclose(recover);
                }
                return;
            }
        }
    }

    // macOS 独有的 IOKit GPU 探测（gpu-core-count）在 iOS 上拿到空属性后仍继续
    // CFNumberGetValue，于是踩空。把崩溃帧弹回调用方、按「探测失败」返回 0。
    // 后两个调用点是引擎全局单例（EngineCaps 0x10bf25df8）为空时的读崩：
    // 正常情况下宿主已在 run loop 里构造好单例，这里的恢复只是兜住
    // 「线程比引导构造先跑」的竞态，构造完成后不会再走到。
    if (uc && number == SIGSEGV && ACEnvOn("AC_SKIP_IOKIT") && fp) {
        static const uintptr_t callers[] = {0x2e9f908, 0x2631a54, 0x2184868};
        uint64_t retAddr = 0;
        Dl_info caller;
        uintptr_t callerBase = 0;
        if (ACSafeReadWord(fp + 8, &retAddr) && retAddr
            && dladdr((void *)retAddr, &caller) && caller.dli_fbase) {
            callerBase = (uintptr_t)caller.dli_fbase;
        }
        BOOL matched = NO;
        if (callerBase) {
            for (size_t index = 0; index < sizeof(callers) / sizeof(callers[0]); index++) {
                if (retAddr - callerBase == callers[index]) { matched = YES; break; }
            }
        }
        if (matched) {
            uint64_t prevfp = 0;
            ACSafeReadWord(fp, &prevfp);
            arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
            state->__fp = prevfp;
            state->__lr = retAddr;
            state->__sp = fp + 0x10;
            state->__pc = retAddr;
            state->__x[0] = 0;
            FILE *recover = fopen(path, "a");
            if (recover) {
                fprintf(recover, "  SKIP_IOKIT caller=%#lx pc=%#lx 探测失败，返回 0\n",
                        (unsigned long)(retAddr - callerBase),
                        (unsigned long)(imageBase ? pc - imageBase : 0));
                fclose(recover);
            }
            return;
        }
    }

    // 引擎的 blob 加载器（USHttpEngine 初始化链经虚分发走到）：文件打开/取大小
    // 失败时把 NULL 存进 [this+8]（0x14139dc ← 0x1413a70 失败分支），随后仍无条件
    // 读 [x8+4]/[x8+0xc]（0x1413a04 崩，addr=0x4）。对象各字段在 ctor 入口已清零，
    // 直接跳过这三条加载指令（落到 0x1413a18 的 close+收尾）就是自洽的「空文件」
    // 状态，函数正常返回。顺带扫一遍崩溃线程栈，把残留的文件名打出来——
    // 知道它想开哪个文件，才能判断是资源缺失还是路径问题。
    if (uc && number == SIGSEGV && ACEnvOn("AC_FIX_BLOB") && imageBase
        && crashOffset == 0x1413a04 && x[8] == 0) {
        FILE *recover = fopen(path, "a");
        if (recover) {
            fprintf(recover, "  FIX_BLOB offset=0x1413a04 this=%#llx 空文件，跳过加载指令\n",
                    (unsigned long long)x[19]);
            for (uint64_t scan = sp & ~7ULL; scan < sp + 0x600; scan += 8) {
                uint64_t word = 0;
                if (!ACSafeReadWord(scan, &word) || word < 0x100000000ULL) continue;
                char text[96] = {0};
                if (!ACSafeReadBytes(word, text, sizeof(text) - 1)) continue;
                size_t length = strnlen(text, sizeof(text) - 1);
                if (length < 4) continue;
                BOOL printable = YES, slash = NO;
                for (size_t index = 0; index < length; index++) {
                    unsigned char letter = (unsigned char)text[index];
                    if (letter == '/') slash = YES;
                    if (letter < 0x20 || letter > 0x7e) { printable = NO; break; }
                }
                if (printable && slash) {
                    fprintf(recover, "  FIX_BLOB 栈上字符串 [%#llx] %s\n",
                            (unsigned long long)word, text);
                }
            }
            fclose(recover);
        }
        arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
        state->__pc = imageBase + 0x1413a18;
        return;
    }

    // forge 反序列化 walk 的确定性 desync（游标=end+3）：崩溃点在 memcmp/扫描
    // 叶子函数里，此时 walk 状态已不可救（零页/0xFF 页实验都证明了越界数据
    // 只能让它多走几步再崩）。macOS 上同样的越界读到的是相邻 arena 页的
    // 真实数据，walk 把它当「读坏了」自然收尾。等价做法：整个放弃这一层
    // 调用——弹回 read 包装层（scimitar+0x317fe1c，bl reader 之后），恢复
    // 它栈上保存的 x19/x20，让包装层自己的边界检查把错误往上传。
    // 帧布局（反汇编量得）：崩溃 fp = reader/ensure 的 x29（两者都是
    // entry_sp-0x10）；wrapper 的 sp = fp+0x10，其 x20/x19 保存在
    // [fp+0x20]/[fp+0x28]，返回地址在 [fp+8]。
    // 毒化状态会级联：walk 解出的垃圾值写坏别的 ctx，后续每个 reader 调用
    // 都可能再崩。所以这里同时兜两层：
    //  1) [fp+8] 落在包装函数区间 [0x317fe1c, 0x317feb8) → 弹回该次调用；
    //  2) 崩溃 pc 就在包装函数内（它自己的无检查重试读踩空）→ 整个弹回
    //     序列化层（0x66658，bl wrapper 之后），恢复其 x19/x20。
    if (uc && number == SIGSEGV && getenv("AC_RECOVER_WALK") && fp) {
        uintptr_t scimitarBaseLocal = 0;
        uint64_t retAddr = 0, wrapperFp = 0, savedX20 = 0, savedX19 = 0;
        if (ACSafeReadWord(fp + 8, &retAddr) && ACSafeReadWord(fp, &wrapperFp)
            && ACSafeReadWord(fp + 0x20, &savedX20) && ACSafeReadWord(fp + 0x28, &savedX19)
            && retAddr) {
            Dl_info caller;
            if (dladdr((void *)retAddr, &caller) && caller.dli_fname
                && strstr(caller.dli_fname, "scimitar"))
                scimitarBaseLocal = (uintptr_t)caller.dli_fbase;
            uintptr_t retOffset = scimitarBaseLocal ? retAddr - scimitarBaseLocal : 0;
            if (retOffset >= 0x317fe1c && retOffset < 0x317feb8) {
                arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
                state->__x[19] = savedX19;
                state->__x[20] = savedX20;
                state->__fp = wrapperFp;
                state->__lr = retAddr;
                state->__sp = fp + 0x10;
                state->__pc = retAddr;
                state->__x[0] = 0;
                FILE *recover = fopen(path, "a");
                if (recover) {
                    fprintf(recover,
                            "  RECOVER_WALK 弹回 read 包装层 ret=%#lx x19=%#llx x20=%#llx\n",
                            (unsigned long)retOffset, (unsigned long long)savedX19,
                            (unsigned long long)savedX20);
                    fclose(recover);
                }
                return;
            }
        }
        // 规则 2：崩溃 pc 在包装函数内部——弹回它的调用方（序列化层）。
        if (imageBase && crashOffset >= 0x317fdf0 && crashOffset < 0x317feb8) {
            uint64_t callerRet = 0, callerFp = 0, callerX20 = 0, callerX19 = 0;
            if (ACSafeReadWord(fp, &callerFp) && callerFp
                && ACSafeReadWord(callerFp + 8, &callerRet)
                && ACSafeReadWord(callerFp - 0x10, &callerX20)
                && ACSafeReadWord(callerFp - 0x8, &callerX19) && callerRet) {
                Dl_info caller;
                if (dladdr((void *)callerRet, &caller) && caller.dli_fname
                    && strstr(caller.dli_fname, "scimitar")
                    && callerRet - (uintptr_t)caller.dli_fbase == 0x66658) {
                    arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
                    uint64_t serializerFp = 0;
                    ACSafeReadWord(callerFp, &serializerFp);
                    state->__x[19] = callerX19;
                    state->__x[20] = callerX20;
                    state->__fp = serializerFp;
                    state->__lr = callerRet;
                    state->__sp = callerFp - 0x20;
                    state->__pc = callerRet;
                    state->__x[0] = 0;
                    FILE *recover = fopen(path, "a");
                    if (recover) {
                        fprintf(recover, "  RECOVER_WALK 崩在包装层内，弹回序列化层\n");
                        fclose(recover);
                    }
                    return;
                }
            }
        }
    }

    // 引擎 64KB 页边界的越界读（反序列化 walk 在页尾多读 3~16 字节）：
    // si_code=2 说明页尾是 PROT_NONE 守护页。macOS 上引擎 arena 是连续预留的，
    // 同样的越界读到的是「相邻分配的非零数据」，比较/扫描在第一个差异处自然
    // 停止、不会崩；iOS 上 AE MemoryWrapper 每页独立 vm_allocate 且页尾带守护。
    // 全零页没有差异会让 memcmp 一路扫下去（实测烧穿 64 页），所以这里补的页
    // 用 0xFF 填充——和 macOS 的「相邻页是别的数据」对齐，让越界比较立即分出
    // 差异、walk 正常收尾。上限 64 页。
    if (uc && number == SIGSEGV && getenv("AC_MAP_ZERO") && info && info->si_addr) {
        uint64_t fault = (uint64_t)info->si_addr;
        static int mapped;
        if (mapped < 64 && (fault & 0xffffULL) == 0 && fault >= 0x100000000ULL) {
            void *placed = mmap((void *)fault, 0x10000,
                                PROT_READ | PROT_WRITE,
                                MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
            if (placed != MAP_FAILED) {
                mapped++;
                memset(placed, 0xff, 0x10000);
                FILE *recover = fopen(path, "a");
                if (recover) {
                    fprintf(recover, "  MAP_GUARD addr=%#llx 第 %d 次\n",
                            (unsigned long long)fault, mapped);
                    fclose(recover);
                }
                return;   // pc 不变，故障指令重读新页
            }
        }
    }

    // 引擎错误哨兵被解引用（0xffffdead0000000N 一族：BigArray 超限=05、
    // 配置错误=08 等）。引擎把错误码打包成哨兵指针存进结构，下游部分路径
    // 不检查直接解引用。检测到「哨兵地址上的读故障」时，把持有哨兵的寄存器
    // 指向静态零页并重执行——下游读到全零（空对象语义），错误不再致命。
    if (uc && number == SIGSEGV && ACEnvOn("AC_FIX_SENTINEL") && info && info->si_addr) {
        uint64_t fault = (uint64_t)info->si_addr;
        if ((fault & 0xffffffff00000000ULL) == 0xffffdead00000000ULL) {
            static unsigned char zeroPage[4096] __attribute__((aligned(4096)));
            static int recovered;
            if (recovered < 256) {
                arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
                int regIndex = -1;
                // 哨兵常以 [reg + 小偏移] 的形式被加载（ldr x9,[x8,#0x18]），
                // 故障地址 = 哨兵+偏移——所以匹配「寄存器值在故障地址下方 0..0xff
                // 且本身落在哨兵段」，而不是仅精确相等。
                for (int index = 0; index < 29; index++) {
                    uint64_t value = state->__x[index];
                    if ((value & 0xffffffff00000000ULL) != 0xffffdead00000000ULL) continue;
                    if (fault >= value && fault - value <= 0xff) { regIndex = index; break; }
                }
                if (regIndex >= 0) {
                    recovered++;
                    state->__x[regIndex] = (uint64_t)(uintptr_t)zeroPage;
                    FILE *recover = fopen(path, "a");
                    if (recover) {
                        fprintf(recover,
                                "  FIX_SENTINEL addr=%#llx reg=x%d 第 %d 次 → 零页\n",
                                (unsigned long long)fault, regIndex, recovered);
                        fclose(recover);
                    }
                    return;   // pc 不变，故障指令重读零页
                }
            }
        }
    }

    // 空指针写（故障地址落在零页）：上游调用失败把输出指针写成 0，下游不检查
    // 直接 stp/str。解出故障指令的基寄存器 Rn，若其值正好等于故障地址，就改
    // 指向静态零页后重执行（写入被丢弃），让调用链继续往下走。
    if (uc && number == SIGSEGV && ACEnvOn("AC_FIX_NULL") && info &&
        (uint64_t)info->si_addr < 0x1000) {
        uint64_t fault = (uint64_t)info->si_addr;
        arm_thread_state64_t *state = &uc->uc_mcontext->__ss;
        uint32_t insn = *(uint32_t *)(uintptr_t)state->__pc;
        int rn = (insn >> 5) & 0x1f;   // 基址寄存器
        int rt = insn & 0x1f;          // 数据寄存器
        if (rn < 29 && rt < 29 && state->__x[rn] == fault) {
            static unsigned char zeroPage[4096] __attribute__((aligned(4096)));
            state->__x[rn] = (uint64_t)(uintptr_t)zeroPage;
            FILE *recover = fopen(path, "a");
            if (recover) {
                fprintf(recover, "  FIX_NULL addr=%#llx rn=x%d rt=x%d → 零页\n",
                        (unsigned long long)fault, rn, rt);
                fclose(recover);
            }
            return;
        }
    }

    signal(number, SIG_DFL);
    raise(number);
}

static void ACInstallFatalSignalHandlers(void) {
    // SIGTRAP（引擎分配器的 brk #1 失败路径）也接进来：完整转储现场后再交回
    // 默认处置——否则这类死因不留任何日志（65/66 两轮就是静默死于 signal 5）。
    for (int number = 4; number <= 11; number++) {
        struct sigaction action;
        memset(&action, 0, sizeof(action));
        action.sa_sigaction = ACFatalSignalHandler;
        action.sa_flags = SA_SIGINFO;
        sigfillset(&action.sa_mask);
        sigaction(number, &action, NULL);
    }
}

#define AC_GAME_STACK_BYTES (8 * 1024 * 1024)

static NSString *GameRoot(void) {
    const char *env = getenv("AC_GAME_ROOT");
    if (env && env[0]) return @(env);
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ACShadows"];
}

/// 资源目标目录由宿主先建好：游戏和用户都预期资源在 Documents/ACShadows 下，
/// 但空目录不存在时 preflight 只会拦下来、不会自己创建。
/// 先建出来，「文件」App 里就能看到一个可以直接粘贴 174GB 资源的目标文件夹。
static void ACPrepairResourcesLayout(NSString *root);

static void ACPrepareGameDirectory(void) {
    NSString *root = GameRoot();
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL directory = NO;
    if ([manager fileExistsAtPath:root isDirectory:&directory] && directory) {
        Stage([NSString stringWithFormat:@"PREPARE root 已存在 %@", root]);
    } else {
        NSError *error = nil;
        BOOL created = [manager createDirectoryAtPath:root
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:&error];
        Stage([NSString stringWithFormat:@"PREPARE root=%@ created=%d %@",
               root, created, error ? error.localizedDescription : @""]);
    }
    ACPrepairResourcesLayout(root);
}

/// 游戏按 "Resources/..." 相对路径找资源。用户很可能把 Resources **里面的文件**
/// 直接拷进了根目录（文件数看着一样，但一个都找不到）。这种情况不必让他重拷
/// 174GB：宿主补一个 Resources -> . 的相对符号链接，两种布局就都能命中。
/// 用相对目标 "." 而不是绝对路径：容器 UUID 每次安装都会变，绝对链接会失效。
static void ACPrepairResourcesLayout(NSString *root) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSString *link = [root stringByAppendingPathComponent:@"Resources"];
    BOOL isDirectory = NO;
    if ([manager fileExistsAtPath:link isDirectory:&isDirectory]) return;   // 真目录或已有链接
    NSUInteger items = [manager contentsOfDirectoryAtPath:root error:NULL].count;
    if (items == 0) return;                                                 // 空目录先不动
    NSError *error = nil;
    [manager createSymbolicLinkAtPath:link withDestinationPath:@"." error:&error];
    Stage([NSString stringWithFormat:@"PREPARE Resources 链接 created=%d %@",
           error == nil, error ? error.localizedDescription : @""]);
}

/// 首页要显示的资源摘要：目标目录路径 + 文件数 + 总大小。
/// 游戏崩过一次后首页会一直留着，用户需要一眼看出"资源到底找到没有"，
/// 而不是只能去翻日志。
static NSString *ACDescribeResources(NSString *root) {
    NSFileManager *manager = NSFileManager.defaultManager;
    unsigned long long bytes = 0;
    NSUInteger count = 0;
    for (NSString *entry in [manager enumeratorAtPath:root]) {
        if ([entry hasPrefix:@"."]) continue;   // 与 PreflightProblem 同口径：忽略点文件
        NSString *path = [root stringByAppendingPathComponent:entry];
        NSDictionary *attributes = [manager attributesOfItemAtPath:path error:NULL];
        if (!attributes) continue;
        if ([attributes[NSFileType] isEqualToString:NSFileTypeDirectory]) continue;
        NSNumber *size = (NSNumber *)attributes[NSFileSize];
        bytes += size.unsignedLongLongValue;
        count++;
    }
    return [NSString stringWithFormat:@"%@\n%lu 个文件，%.1f GB",
            root.lastPathComponent, (unsigned long)count, bytes / 1073741824.0];
}

/// 启动标记：写于调用游戏 main() 之前，正常返回后删除。
/// 启动时如果它还在，说明上一次启动在 main() 里被系统杀掉（没走到返回），
/// 那时再自动重试只会把首页一起拖进同一个致命故障里。
static NSString *LaunchMarker(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ac-launch-marker"];
}

/// 返回 nil 表示可以启动；否则返回一句用户能看懂的拒绝理由。
static NSString *PreflightProblem(NSString *root) {
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL directory = NO;
    if (![manager fileExistsAtPath:root isDirectory:&directory]) return @"资源目录不存在";
    if (!directory) return @"资源路径不是目录";
    NSArray<NSString *> *items = [manager contentsOfDirectoryAtPath:root error:NULL];
    // 只数真实资源条目：忽略点文件（.keep 占位、Finder 带进的 .DS_Store 等）和
    // 宿主自己补的 Resources 符号链接——否则一个 3 字节占位文件（连带它触发生成的
    // Resources 链接）就会让空目录被误判为"数据在场"，引擎无 boot.forge 可挂直接
    // 进哨兵崩溃（2026-11-06 实测踩坑，点文件过滤后仍被 Resources 链接绕过一次）。
    items = [items filteredArrayUsingPredicate:
             [NSPredicate predicateWithFormat:
              @"NOT SELF BEGINSWITH '.' AND SELF != 'Resources'"]];
    if (items.count == 0) return @"资源目录是空的";
    if ([manager fileExistsAtPath:LaunchMarker()]) return @"上次启动没有返回（游戏 main 内被系统终止）";
    return nil;
}

@class ACController;

@interface ACHostThread : NSObject
@property(nonatomic, strong) NSDictionary *result;
@property(nonatomic) BOOL done;
@property(nonatomic, weak) ACController *controller;
@end

@interface ACController : UIViewController
@property(nonatomic, strong) UITextView *status;
@property(nonatomic) BOOL started;
@property(nonatomic, strong) ACGamepadHaptics *haptics;
@property(nonatomic, strong) ACHapticsPanel *panel;
@property(nonatomic, strong) UIButton *launchButton;
@property(nonatomic, strong) ACHostThread *worker;
@property(nonatomic) BOOL userIntent;
@property(nonatomic, strong) id notActiveToken;
@property(nonatomic, strong) id activeToken;
- (void)start;
- (void)showStatus:(NSString *)text;
@end

static NSDictionary *LaunchGame(void);

#pragma mark - 真机验证（AC_VERIFY=1，由 tools/device-verify.sh 驱动）

// 回归验证上一轮的四项修复：H1/H2/M2（UIKit 访问收敛主队列）、H3（兜底 IMP 按
// 返回类型分派）、触控槽位 phase-2 无条件释放、H4（崩溃第一现场快照）。
// 只在 AC_VERIFY=1 显式开启时运行，跑完直接返回，不起游戏。
// 结果写 Documents/ac-verify.log，每行「ACVERIFY <用例> PASS|FAIL|SKIP <细节>」，
// 末尾 SUMMARY 行供脚本判分。AC_VERIFY_CRASH=1 时最后主动触发一次崩溃，
// 由下一轮启动的 V8 检查 crash-snapshot.log 是否留全了现场。

static int sVerifyPass, sVerifyFail, sVerifySkip;
static id sVerifyWindow;   // V1 创建的 NSWindow shim，V5 复用

static FILE *ACVerifyFile(void) {
    static FILE *file;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ac-verify.log"];
        file = fopen(path.fileSystemRepresentation, "a");
        if (file) {
            const char *armed = getenv("AC_VERIFY_CRASH");
            fprintf(file, "ACVERIFY RUN begin crash-armed=%d\n", armed && armed[0] != '0');
            fflush(file);
        }
    });
    return file;
}

static void ACVerifyRecord(NSString *verdict, NSString *name, NSString *format, ...) {
    if ([verdict isEqualToString:@"PASS"]) {
        sVerifyPass++;
    } else if ([verdict isEqualToString:@"FAIL"]) {
        sVerifyFail++;
    } else if ([verdict isEqualToString:@"SKIP"]) {
        sVerifySkip++;
    }
    va_list arguments;
    va_start(arguments, format);
    NSString *detail = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSString *line = [NSString stringWithFormat:@"ACVERIFY %@ %@ %@", name, verdict, detail];
    FILE *file = ACVerifyFile();
    if (file) {
        fprintf(file, "%s\n", line.UTF8String ?: "");
        fflush(file);
    }
    NSLog(@"AC_HOST %@", line);
}

/// 主线程等 group 完成，期间保持 run loop 运转——主队列上的 UIKit 落地块
/// （窗口 attach、layer 尺寸同步）才有机会执行。
static void ACVerifyPumpMainUntil(dispatch_group_t group) {
    while (dispatch_group_wait(group, DISPATCH_TIME_NOW) != 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }
}

// MacCompat 的类对宿主不可见，全部走 runtime + 显式签名的 objc_msgSend。
typedef id (*ACSendId)(id, SEL);
typedef CGRect (*ACSendRect)(id, SEL);
typedef CGFloat (*ACSendCGFloat)(id, SEL);
typedef NSInteger (*ACSendInteger)(id, SEL);
typedef BOOL (*ACSendBool)(id, SEL);
typedef void (*ACSendSetRect)(id, SEL, CGRect);
typedef void (*ACSendSetView)(id, SEL, id);
typedef NSInteger (*ACSendSlot)(id, SEL, UITouch *, BOOL);
typedef void (*ACSendRelease)(id, SEL, NSInteger);
typedef void (*ACSendForward)(id, SEL, NSSet<UITouch *> *, NSInteger, UIView *);
typedef BOOL (*ACSendHasControl)(id, SEL, CGPoint);

/// V1/V2（H1）：游戏线程 setFrame 后数值必须立即可读回（pending 值）；
/// 高频 off-main 读写期间主线程照常消化主队列块、不崩、不死锁。
static void ACVerifyWindowFrame(void) {
    Class windowClass = NSClassFromString(@"NSWindow");
    Class viewClass = NSClassFromString(@"NSView");
    if (!windowClass || !viewClass) {
        ACVerifyRecord(@"SKIP", @"V1-frame-readback", @"NSWindow/NSView 类不存在（非 MacCompat 环境）");
        return;
    }
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            ACSendId sendId = (ACSendId)objc_msgSend;
            ACSendRect sendRect = (ACSendRect)objc_msgSend;
            ACSendSetRect setFrame = (ACSendSetRect)objc_msgSend;
            ACSendSetView setContentView = (ACSendSetView)objc_msgSend;
            id window = ((id (*)(id, SEL, CGRect, NSUInteger, NSUInteger, BOOL))objc_msgSend)(
                [windowClass alloc], @selector(initWithContentRect:styleMask:backing:defer:),
                CGRectMake(0, 0, 1920, 1080), 0, 2, NO);
            sVerifyWindow = window;
            id view = [[viewClass alloc] init];
            setContentView(window, @selector(setContentView:), view);

            // V1：setFrame 后同线程立即读回（H1 的同步读回契约）。
            CGRect target = CGRectMake(40, 60, 1280, 720);
            setFrame(window, @selector(setFrame:), target);
            CGRect readBack = sendRect(window, @selector(frame));
            CGRect contentBounds = sendRect(sendId(window, @selector(contentView)), @selector(bounds));
            BOOL ok = CGRectEqualToRect(readBack, target)
                      && contentBounds.size.width == target.size.width
                      && contentBounds.size.height == target.size.height;
            ACVerifyRecord(ok ? @"PASS" : @"FAIL", @"V1-frame-readback",
                           @"window.frame=%@ contentView.bounds=%@ 目标=%@",
                           NSStringFromCGRect(readBack), NSStringFromCGRect(contentBounds),
                           NSStringFromCGRect(target));

            // V2：模拟游戏每帧调布局——200 次 off-main setFrame，逐次读回。
            for (int i = 0; i < 200; i++) {
                CGRect size = CGRectMake(0, 0, 800 + i, 600 + i % 7);
                setFrame(window, @selector(setFrame:), size);
                if (!CGRectEqualToRect(sendRect(window, @selector(frame)), size)) {
                    ACVerifyRecord(@"FAIL", @"V2-frame-hammer", @"第 %d 次读回不一致", i);
                    dispatch_group_leave(group);
                    return;
                }
            }
            ACVerifyRecord(@"PASS", @"V2-frame-hammer", @"200 次 off-main setFrame 读回全一致");
        }
        dispatch_group_leave(group);
    });
    ACVerifyPumpMainUntil(group);
}

/// V3（M2）：主屏缓存并发读取无撕裂、值恒定。
static void ACVerifyScreenCache(void) {
    Class screenClass = NSClassFromString(@"NSScreen");
    if (!screenClass) {
        ACVerifyRecord(@"SKIP", @"V3-screen-cache", @"NSScreen 类不存在");
        return;
    }
    ACSendId sendId = (ACSendId)objc_msgSend;
    ACSendRect sendRect = (ACSendRect)objc_msgSend;
    ACSendCGFloat sendCGFloat = (ACSendCGFloat)objc_msgSend;
    id screen = sendId(screenClass, @selector(mainScreen));
    CGRect refFrame = sendRect(screen, @selector(frame));
    CGRect refVisible = sendRect(screen, @selector(visibleFrame));
    CGFloat refScale = sendCGFloat(screen, @selector(backingScaleFactor));

    dispatch_group_t group = dispatch_group_create();
    __block volatile int torn = 0;
    for (int thread = 0; thread < 8; thread++) {
        dispatch_group_enter(group);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (int i = 0; i < 2000; i++) {
                if (!CGRectEqualToRect(sendRect(screen, @selector(frame)), refFrame)
                    || !CGRectEqualToRect(sendRect(screen, @selector(visibleFrame)), refVisible)
                    || sendCGFloat(screen, @selector(backingScaleFactor)) != refScale) {
                    __atomic_fetch_add(&torn, 1, __ATOMIC_RELAXED);
                }
            }
            dispatch_group_leave(group);
        });
    }
    ACVerifyPumpMainUntil(group);
    int bad = torn;
    BOOL ok = bad == 0 && refScale > 0 && refFrame.size.width > 0
              && CGRectEqualToRect(refFrame, refVisible);
    ACVerifyRecord(ok ? @"PASS" : @"FAIL", @"V3-screen-cache",
                   @"8 线程 x2000 读 frame/visibleFrame/scale=%.1f，撕裂 %d 次，frame=%@",
                   refScale, bad, NSStringFromCGRect(refFrame));
}

/// V4（H2）：isActive 只读缓存——并发读必须一致且不碰 UIKit（不崩、不死锁）。
static void ACVerifyIsActive(void) {
    Class appClass = NSClassFromString(@"NSApplication");
    if (!appClass) {
        ACVerifyRecord(@"SKIP", @"V4-isactive-cache", @"NSApplication 类不存在");
        return;
    }
    ACSendId sendId = (ACSendId)objc_msgSend;
    ACSendBool sendBool = (ACSendBool)objc_msgSend;
    id app = sendId(appClass, @selector(sharedApplication));
    BOOL reference = sendBool(app, @selector(isActive));

    dispatch_group_t group = dispatch_group_create();
    __block volatile int mismatch = 0;
    for (int thread = 0; thread < 4; thread++) {
        dispatch_group_enter(group);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (int i = 0; i < 1000; i++) {
                if (sendBool(app, @selector(isActive)) != reference) {
                    __atomic_fetch_add(&mismatch, 1, __ATOMIC_RELAXED);
                }
            }
            dispatch_group_leave(group);
        });
    }
    ACVerifyPumpMainUntil(group);
    int bad = mismatch;
    ACVerifyRecord(bad == 0 ? @"PASS" : @"FAIL", @"V4-isactive-cache",
                   @"isActive=%d（前台期应为 1），4 线程 x1000 并发读不一致 %d 次"
                   @"（若中途切后台会误报）", reference, bad);
}

/// V5（残留竞争）：主线程换 contentView 与后台并发读不崩。
/// 修复前自动合成的 getter 无锁读 _contentView，换视图瞬间会拿到悬垂指针。
static void ACVerifyContentViewRace(void) {
    if (!sVerifyWindow) {
        ACVerifyRecord(@"SKIP", @"V5-contentview-race", @"V1 未创建窗口（前置用例被跳过）");
        return;
    }
    Class viewClass = NSClassFromString(@"NSView");
    ACSendId sendId = (ACSendId)objc_msgSend;
    ACSendRect sendRect = (ACSendRect)objc_msgSend;
    ACSendSetView setContentView = (ACSendSetView)objc_msgSend;

    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            for (int i = 0; i < 2000; i++) {
                id content = sendId(sVerifyWindow, @selector(contentView));
                if (content) (void)sendRect(content, @selector(frame));
            }
        }
        dispatch_group_leave(group);
    });
    dispatch_group_enter(group);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            for (int i = 0; i < 200; i++) {
                setContentView(sVerifyWindow, @selector(setContentView:), [[viewClass alloc] init]);
            }
        }
        dispatch_group_leave(group);
    });
    ACVerifyPumpMainUntil(group);
    ACVerifyRecord(@"PASS", @"V5-contentview-race", @"200 次换 contentView + 2000 次并发读，无崩溃");
}

/// V6（H3）：兜底 IMP 必须按返回类型分派，结构体/浮点/整数全 0、BOOL 为 NO、
/// 对象为 nil——而不是一律 @@: 让调用方读寄存器残留值。
static void ACVerifyFallbackIMP(void) {
    Class base = NSClassFromString(@"ACMissingDesktopObject");
    if (!base) {
        ACVerifyRecord(@"SKIP", @"V6-fallback-imp", @"ACMissingDesktopObject 类不存在");
        return;
    }
    Class ghost = objc_allocateClassPair(base, "ACVerifyGhost", 0);
    if (!ghost) {
        ACVerifyRecord(@"SKIP", @"V6-fallback-imp", @"ACVerifyGhost 已存在（重复运行？）");
        return;
    }
    objc_registerClassPair(ghost);
    id object = [ghost new];

    ACSendRect sendRect = (ACSendRect)objc_msgSend;
    ACSendCGFloat sendCGFloat = (ACSendCGFloat)objc_msgSend;
    ACSendInteger sendInteger = (ACSendInteger)objc_msgSend;
    ACSendBool sendBool = (ACSendBool)objc_msgSend;
    ACSendId sendId = (ACSendId)objc_msgSend;
    CGRect frame = sendRect(object, @selector(frame));              // 名表 → CGRect
    CGRect visibleFrame = sendRect(object, @selector(visibleFrame));
    CGFloat alpha = sendCGFloat(object, @selector(alphaValue));     // 名表 → CGFloat
    NSInteger windowNumber = sendInteger(object, @selector(windowNumber));  // → NSInteger
    BOOL hidden = sendBool(object, @selector(hidden));              // 名表 → BOOL
    BOOL inferred = sendBool(object, @selector(isShiny));           // is 前缀推断 → BOOL
    id mystery = sendId(object, @selector(mysterySelector));        // 默认 → 对象 nil
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(object, @selector(setFlavor:), (NSInteger)7);

    BOOL zeroed = CGRectEqualToRect(frame, CGRectZero)
                  && CGRectEqualToRect(visibleFrame, CGRectZero)
                  && alpha == 0 && windowNumber == 0
                  && hidden == NO && inferred == NO && mystery == nil;
    BOOL registered = class_getInstanceMethod(ghost, @selector(frame)) != NULL
                      && class_getInstanceMethod(ghost, @selector(setFlavor:)) != NULL;
    ACVerifyRecord(zeroed && registered ? @"PASS" : @"FAIL", @"V6-fallback-imp",
                   @"frame/visibleFrame=%@/%@ alpha=%.1f windowNumber=%ld hidden=%d "
                   @"isShiny=%d mystery=%@ 方法已注册=%d",
                   NSStringFromCGRect(frame), NSStringFromCGRect(visibleFrame), alpha,
                   (long)windowNumber, hidden, inferred, mystery, registered);
}

/// V7a：触控槽位原语——占满/降级（-1 不挤掉已有槽位）/释放后可复用/越界释放安全。
static void ACVerifyTouchSlots(void) {
    id controls = [ACTouchControls shared];
    ACSendSlot slotForTouch = (ACSendSlot)objc_msgSend;
    ACSendRelease releaseSlot = (ACSendRelease)objc_msgSend;
    SEL slotSelector = sel_registerName("slotForTouch:create:");
    SEL releaseSelector = sel_registerName("releaseSlot:");

    NSMutableArray<NSObject *> *dummies = [NSMutableArray array];
    NSMutableSet<NSNumber *> *indices = [NSMutableSet set];
    NSObject *first = nil;
    NSInteger firstIndex = -1;
    NSInteger placed = 0;
    for (int i = 0; i < 12 && placed < 10; i++) {
        NSObject *dummy = [NSObject new];
        [dummies addObject:dummy];
        NSInteger index = slotForTouch(controls, slotSelector, (UITouch *)dummy, YES);
        if (index >= 0 && index < 10) {
            [indices addObject:@(index)];
            if (!first) { first = dummy; firstIndex = index; }
            placed++;
        }
    }
    // 槽满后再要必须降级为 -1，且不能挤掉已占的槽位。
    NSObject *extra = [NSObject new];
    NSInteger overflow = slotForTouch(controls, slotSelector, (UITouch *)extra, YES);
    NSInteger kept = first ? slotForTouch(controls, slotSelector, (UITouch *)first, NO) : -1;
    // 全部释放后槽位必须可复用。
    for (NSNumber *index in indices) releaseSlot(controls, releaseSelector, index.integerValue);
    NSInteger reused = slotForTouch(controls, slotSelector, (UITouch *)extra, YES);
    releaseSlot(controls, releaseSelector, reused);
    // 越界释放不得崩。
    releaseSlot(controls, releaseSelector, -1);
    releaseSlot(controls, releaseSelector, 10);

    BOOL ok = placed >= 9 && indices.count == (NSUInteger)placed && overflow == -1
              && kept == firstIndex && reused >= 0;
    ACVerifyRecord(ok ? @"PASS" : @"FAIL", @"V7a-slot-primitives",
                   @"占位 %ld 个且索引唯一=%ld 第 11 个=%ld（期望 -1）原槽位保持=%ld "
                   @"释放后复用=%ld 越界释放安全",
                   (long)placed, (long)indices.count, (long)overflow, (long)kept, (long)reused);
}

/// V7b（本轮修复点）：forwardTouches 走完整通路——began 占槽、ended（phase 2）
/// 无条件释放。修复前 phase==2 的释放被 handled=YES 短路，槽位只增不减。
static CGPoint sVerifyTouchPoint;
static CGPoint ACVerifyTouchLocation(id self, SEL _cmd, UIView *view) {
    return sVerifyTouchPoint;
}

static void ACVerifyTouchSlotE2E(void) {
    id controls = [ACTouchControls shared];
    if (![controls isRunning] && ![controls startIfSupported]) {
        ACVerifyRecord(@"SKIP", @"V7b-slot-e2e",
                       @"TouchController 不可用（<iOS 26 或 AC_TOUCH_CONTROL=off）");
        return;
    }
    // connect 之后控件异步发布，等一下再扫控制点。
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ dispatch_group_leave(group); });
    ACVerifyPumpMainUntil(group);

    ACSendHasControl hasControl = (ACSendHasControl)objc_msgSend;
    CGRect bounds = UIScreen.mainScreen.bounds;
    CGPoint control = CGPointZero;
    BOOL found = NO;
    for (CGFloat x = 8; !found && x < bounds.size.width; x += 16) {
        for (CGFloat y = 8; !found && y < bounds.size.height; y += 16) {
            CGPoint point = CGPointMake(x, y);
            if (hasControl(controls, @selector(hasControlAtPoint:), point)) {
                control = point;
                found = YES;
            }
        }
    }
    if (!found) {
        ACVerifyRecord(@"SKIP", @"V7b-slot-e2e", @"网格扫描未找到控件（未发布或被隐藏）");
        return;
    }

    Class touchClass = objc_allocateClassPair(UITouch.class, "ACVerifyTouch", 0);
    if (!touchClass) {
        ACVerifyRecord(@"SKIP", @"V7b-slot-e2e", @"ACVerifyTouch 已存在（重复运行？）");
        return;
    }
    objc_registerClassPair(touchClass);
    class_addMethod(touchClass, @selector(locationInView:), (IMP)ACVerifyTouchLocation,
                    "{CGPoint=dd}@:@");
    sVerifyTouchPoint = control;

    ACSendSlot slotForTouch = (ACSendSlot)objc_msgSend;
    ACSendForward forward = (ACSendForward)objc_msgSend;
    SEL slotSelector = sel_registerName("slotForTouch:create:");
    NSMutableArray<UITouch *> *touches = [NSMutableArray array];
    for (int i = 0; i < 10; i++) {
        // 只 alloc 不 init：槽位逻辑只做指针比较，locationInView: 已被覆写。
        UITouch *touch = [touchClass alloc];
        [touches addObject:touch];
        forward(controls, @selector(forwardTouches:phase:view:),
                [NSSet setWithObject:touch], 0, nil);
    }
    NSInteger held = slotForTouch(controls, slotSelector, touches[0], NO);
    if (held < 0) {
        ACVerifyRecord(@"SKIP", @"V7b-slot-e2e",
                       @"began 未被控件吃下（handleTouchBeganAtPoint 返回 NO），无法验证释放路径");
        return;
    }
    for (UITouch *touch in touches) {
        forward(controls, @selector(forwardTouches:phase:view:),
                [NSSet setWithObject:touch], 2, nil);
    }
    // 修复点：phase 2 无条件释放后，同触摸必须查不到槽位（旧逻辑这里仍返回原 index）。
    NSInteger released = slotForTouch(controls, slotSelector, touches[0], NO);
    ACVerifyRecord(released == -1 ? @"PASS" : @"FAIL", @"V7b-slot-e2e",
                   @"10 指 began 后槽位=%ld，ended 后=%ld（期望 -1）控制点=%.0f,%.0f",
                   (long)held, (long)released, control.x, control.y);
}

/// V8（H4）：核对 crash-snapshot.log 里的历史快照——每条必须有
/// sig/tid/addr 头行和 pc/lr/sp + 镜像+偏移（能定位 scimitar+0x…）。
static void ACVerifyCrashSnapshot(void) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/crash-snapshot.log"];
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!content.length) {
        ACVerifyRecord(@"SKIP", @"V8-crash-snapshot",
                       @"crash-snapshot.log 不存在或为空（还没崩过；AC_VERIFY_CRASH=1 触发后下轮检查）");
        return;
    }
    NSArray<NSString *> *lines = [content componentsSeparatedByString:@"\n"];
    NSInteger entries = 0, complete = 0;
    BOOL header = NO, pc = NO, offset = NO;
    NSString *lastHeader = nil;
    for (NSString *line in lines) {
        if ([line hasPrefix:@"ACCRASH"]) {
            if (header) { if (pc && offset) complete++; }
            header = YES; pc = NO; offset = NO;
            entries++;
            lastHeader = line;
        } else if (header) {
            if ([line containsString:@"pc="]) pc = YES;
            if ([line containsString:@"+0x"]) offset = YES;
        }
    }
    if (header && pc && offset) complete++;
    ACVerifyRecord(entries > 0 && complete == entries ? @"PASS" : @"FAIL", @"V8-crash-snapshot",
                   @"历史快照 %ld 条字段完整 %ld 条，末条头行：%@",
                   (long)entries, (long)complete, lastHeader ?: @"(无)");
}

/// V9（H4 主动触发）：仅在 AC_VERIFY_CRASH=1 时调用。快照是 handler 第一行，
/// 无论后面被哪个恢复补丁拦截都应已落盘。
static void ACVerifyTriggerCrash(void) {
    ACVerifyRecord(@"INFO", @"V9-crash-trigger",
                   @"raise(SIGSEGV) 中；若被恢复补丁拦截则改 abort()，下一轮 V8 检查快照");
    FILE *file = ACVerifyFile();
    if (file) fflush(file);
    raise(SIGSEGV);
    // 能走到这里说明信号被恢复补丁吃掉了——快照已在 handler 第一行写出。
    ACVerifyRecord(@"INFO", @"V9-crash-trigger", @"SIGSEGV 被拦截，改用 abort()");
    if (file) fflush(file);
    sleep(1);
    abort();
}

static void ACRunDeviceVerify(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            // 主线程编排；「游戏线程」视角的用例在后台线程跑，主线程 pump
            // runloop 让主队列的 UIKit 落地块得以执行。
            ACVerifyWindowFrame();      // V1 + V2（H1）
            ACVerifyScreenCache();      // V3（M2）
            ACVerifyIsActive();         // V4（H2）
            ACVerifyContentViewRace();  // V5（残留竞争）
            ACVerifyFallbackIMP();      // V6（H3）
            ACVerifyTouchSlots();       // V7a（槽位原语）
            ACVerifyTouchSlotE2E();     // V7b（phase 2 无条件释放）
            ACVerifyCrashSnapshot();    // V8（H4 快照核对）
            FILE *file = ACVerifyFile();
            if (file) {
                fprintf(file, "ACVERIFY SUMMARY pass=%d fail=%d skip=%d\n",
                        sVerifyPass, sVerifyFail, sVerifySkip);
                fprintf(file, "ACVERIFY RUN end\n");
                fflush(file);
            }
            NSLog(@"AC_HOST ACVERIFY SUMMARY pass=%d fail=%d skip=%d",
                  sVerifyPass, sVerifyFail, sVerifySkip);
            const char *armed = getenv("AC_VERIFY_CRASH");
            if (armed && armed[0] != '0') ACVerifyTriggerCrash();
        });
    });
}

/// 打印"游戏会拿来做降级判断"的那几组环境值。
/// 目的不是好看，而是让"某个探测值把游戏带进失败分支"这件事在日志里直接可见 ——
/// 之前的崩溃（BSS 空洞地址被 delete）几乎都是初始化失败后的错误清理路径。
static void StageEnvironmentProbes(void);
static void ACAlignLocale(void);

/// entry() 之后那 1 秒里若抛出 ObjC 异常，通常直接点名"哪个文件/表打不开"。
/// 两条通路都要挂：未被捕获的异常，以及 AppKit 在事件循环里捕获后上报的异常。
static void ACReportException(NSString *source, NSException *exception) {
    NSArray<NSString *> *stack = exception.callStackSymbols;
    NSUInteger depth = MIN(stack.count, (NSUInteger)8);
    Stage([NSString stringWithFormat:@"EXCEPTION[%@] %@: %@", source,
           exception.name ?: @"?", exception.reason ?: @"?"]);
    for (NSUInteger index = 0; index < depth; index++) {
        Stage([NSString stringWithFormat:@"EXCEPTION[%@]   %@", source, stack[index]]);
    }
}

static void ACHandleUncaughtException(NSException *exception) {
    ACReportException(@"uncaught", exception);
}

static void ACInstallExceptionLogging(void) {
    Stage(@"EXCEPTION 安装[1/4] 挂 uncaught handler 之前");
    NSSetUncaughtExceptionHandler(&ACHandleUncaughtException);
    Stage(@"EXCEPTION 安装[2/4] uncaught handler 已挂，开始探测 NSApplication 类");
    // AppKit 会在 run loop 里捕获异常并走 reportException:，这条不经过 uncaught handler。
    Class appClass = NSClassFromString(@"NSApplication");
    Stage([NSString stringWithFormat:@"EXCEPTION 安装[3/4] appClass=%p", (void *)appClass]);
    if (!appClass) {
        Stage(@"EXCEPTION 安装：没有 NSApplication，跳过 reportException hook");
        return;
    }
    Method method = class_getInstanceMethod(appClass, @selector(reportException:));
    Method classMethod = class_getClassMethod(appClass, @selector(reportException:));
    Stage([NSString stringWithFormat:@"EXCEPTION 安装[4/4] 实例方法=%p 类方法=%p",
          (void *)method, (void *)classMethod]);
    if (!method) {
        // 这是 19:27 那轮的卡点：类方法缺失期间系统每帧调 +reportException:，
        // 实例方法始终没有 → 这里直接 return，「EXCEPTION 记录已安装」从未打印。
        Stage(@"EXCEPTION 安装：实例方法不存在，跳过 hook（类方法见上）");
        return;
    }
    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^void(id app, NSException *exception) {
        ACReportException(@"appkit", exception);
        ((void (*)(id, SEL, NSException *))original)(app, @selector(reportException:), exception);
    });
    method_setImplementation(method, replacement);
    Stage(@"EXCEPTION 记录已安装（uncaught + NSApplication reportException:）");
}

/// 语言对齐：日志里 `lang=en / preferred=zh-Hans-TW` 是不一致的，
/// 游戏很可能按其中某一个去拼本地化/资源路径，拿到不存在的那条就走失败分支。
/// 这里统一成 app 里真实存在的首选本地化（通常是 en），并复查一遍。
static void ACAlignLocale(void) {
    NSString *bundleLanguage = NSBundle.mainBundle.preferredLocalizations.firstObject ?: @"en";
    NSString *localeIdentifier = [bundleLanguage isEqualToString:@"en"] ? @"en_US" : bundleLanguage;
    NSMutableDictionary *volatileDomain = [NSMutableDictionary dictionary];
    volatileDomain[@"AppleLanguages"] = @[bundleLanguage];
    volatileDomain[@"AppleLocale"] = localeIdentifier;
    [NSUserDefaults.standardUserDefaults setVolatileDomain:volatileDomain
                                                    forName:NSArgumentDomain];
    Stage([NSString stringWithFormat:@"LOCALE 对齐 -> %@ / %@", bundleLanguage, localeIdentifier]);
    NSLocale *locale = NSLocale.currentLocale;
    Stage([NSString stringWithFormat:@"LOCALE 复查 lang=%@ region=%@ preferred=%@",
           [locale objectForKey:NSLocaleLanguageCode] ?: @"?",
           [locale objectForKey:NSLocaleCountryCode] ?: @"?",
           NSLocale.preferredLanguages.firstObject ?: @"?"]);
}

/// 读一个 sysctl 字符串值；设备上可能没有该键（iOS 上 machdep.cpu.brand_string
/// 常常不存在），取不到就返回 nil，日志里显示成 "?"。
static NSString *ACSysctlString(const char *name) {
    char buffer[256];
    size_t size = sizeof(buffer) - 1;
    if (sysctlbyname(name, buffer, &size, NULL, 0) != 0) return nil;
    buffer[size] = '\0';
    return @(buffer);
}

/// 只有真的实现了这个 selector 才发消息：`isLowPower`/`isHeadless` 是 macOS 侧的
/// MTLDevice 属性，iOS 的 AGXG17GDevice 上根本不存在。直接写 `device.isLowPower`
/// 在 iPad 上会抛 NSInvalidArgumentException，把我们自己的探测代码变成闪退原因。
static int ACProbeFlag(id object, SEL selector) {
    if (![object respondsToSelector:selector]) return -1;
    return (int)((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

/// 把系统里所有已注册的 malloc zone 打出来（名称 + 统计）。
/// 目的：崩溃是“释放了一个不归 malloc 管的指针”，要确认引擎是否注册了自己的
/// 分配 zone（AE/Eal），导致“A 区域分配、默认 zone 释放”。AC_DUMP_ZONES=1 开启。
static void ACDumpMallocZones(void) {
    if (!getenv("AC_DUMP_ZONES")) return;
    vm_address_t *addresses = NULL;
    unsigned count = 0;
    malloc_get_all_zones(mach_task_self(), NULL, &addresses, &count);
    Stage([NSString stringWithFormat:@"ZONES count=%u", count]);
    for (unsigned index = 0; index < count; index++) {
        malloc_zone_t *zone = ((malloc_zone_t **)addresses)[index];
        const char *name = zone && zone->zone_name ? zone->zone_name : "(unnamed)";
        Stage([NSString stringWithFormat:@"ZONE[%u] %s %p", index, name, zone]);
        if (zone) malloc_zone_print(zone, 0);
    }
}

/// 打印镜像装载顺序，并点名三个关键镜像的序号：
/// MacCompat（插桩镜像）、libc++abi（operator delete 的定义处）、libc++.1（std::string）。
/// dyld 的 __interpose 只对“插桩镜像之后装载的镜像”生效，而且 replacee 的地址必须在
/// 插桩镜像装载时就已解析出来——所以 MacCompat 必须排在 libc++abi 之后、libc++.1 之前。
/// 这个顺序光看 otool -L 猜不出来（dyld 按依赖闭包深度优先装载），只能运行时打印。
static void ACDumpImages(NSString *tag) {
    NSMutableString *names = [NSMutableString string];
    NSInteger compat = -1, abi = -1, cxx = -1;
    uint32_t count = _dyld_image_count();
    for (uint32_t index = 0; index < count; index++) {
        const char *path = _dyld_get_image_name(index);
        if (!path) continue;
        NSString *leaf = @(path).lastPathComponent;
        if ([leaf isEqualToString:@"MacCompat"]) compat = index;
        if ([leaf isEqualToString:@"libc++abi.dylib"]) abi = index;
        if ([leaf isEqualToString:@"libc++.1.dylib"]) cxx = index;
        [names appendFormat:@"\n  [%u] %@", index, leaf];
    }
    Stage([NSString stringWithFormat:@"IMAGES[%@] count=%u compat=%ld abi=%ld cxx=%ld%@",
           tag, count, (long)compat, (long)abi, (long)cxx, names]);
}

static void StageEnvironmentProbes(void) {
    // 插桩（2026-11-04 晚）：19:27 那轮 LOCALE 之后既没有 PROBE 也没有后续行，
    // 无法判断是"没进函数"还是"进了但 Metal 查询卡住"。首尾两行把它切开。
    Stage(@"PROBE 开始（Metal 设备查询）");
    // Metal：设备名、Metal 版本族、显存上限。MacCompat/ACGap 不参与，直接问系统。
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Stage(@"PROBE metal 设备查询返回");
    if (device) {
        NSString *family = @"?";
        if ([device supportsFamily:MTLGPUFamilyApple9]) family = @"Apple9";
        else if ([device supportsFamily:MTLGPUFamilyApple8]) family = @"Apple8";
        else if ([device supportsFamily:MTLGPUFamilyMetal3]) family = @"Metal3";
        Stage([NSString stringWithFormat:@"PROBE metal=%@ family=%@ workingSet=%.0fMB",
               device.name, family, device.recommendedMaxWorkingSetSize / 1048576.0]);
        Stage([NSString stringWithFormat:@"PROBE metal-low-power=%d headless=%d unified=%d",
               ACProbeFlag(device, @selector(isLowPower)),
               ACProbeFlag(device, @selector(isHeadless)),
               ACProbeFlag(device, @selector(hasUnifiedMemory))]);
    } else {
        Stage(@"PROBE metal=nil（拿不到默认 Metal 设备）");
    }

    // 屏幕：点/像素/刷新率。游戏用它决定渲染尺寸，拿到 0 会直接触发降级。
    UIScreen *screen = UIScreen.mainScreen;
    Stage([NSString stringWithFormat:@"PROBE screen bounds=%.0fx%.0f scale=%.2f native=%.0fx%.0f maxFPS=%ld",
           screen.bounds.size.width, screen.bounds.size.height, screen.scale,
           screen.nativeBounds.size.width, screen.nativeBounds.size.height,
           (long)screen.maximumFramesPerSecond]);

    // 语言/地区：SDK 里拿不到会走"未知语言"分支，进而拼出奇怪的路径字符串。
    NSLocale *locale = NSLocale.currentLocale;
    Stage([NSString stringWithFormat:@"PROBE locale lang=%@ region=%@ preferred=%@",
           [locale objectForKey:NSLocaleLanguageCode] ?: @"?",
           [locale objectForKey:NSLocaleCountryCode] ?: @"?",
           NSLocale.preferredLanguages.firstObject ?: @"?"]);
    Stage([NSString stringWithFormat:@"PROBE bundle locale=%@ onMac=%d",
           NSBundle.mainBundle.preferredLocalizations.firstObject ?: @"?",
           (int)NSProcessInfo.processInfo.isiOSAppOnMac]);

    // 硬件需求表是按 [芯片名][机型标识] 两级键查的（Resources/mac_hardware_requirements.json），
    // 这两个值游戏自己从系统里取；宿主把它们直接打进日志，
    // 以后"某个选项灰着"时，先对照这两行看游戏到底有没有命中表项。
    NSString *chip = ACSysctlString("machdep.cpu.brand_string");
    NSString *model = ACSysctlString("hw.model");
    NSString *machine = ACSysctlString("hw.machine");
    Stage([NSString stringWithFormat:@"PROBE hw chip=%@ model=%@ machine=%@",
           chip ?: @"?", model ?: @"?", machine ?: @"?"]);

    // 网络可达性：离线判定是游戏是否进入"离线提示"的关键开关。
    SCNetworkReachabilityRef reach = SCNetworkReachabilityCreateWithName(NULL, "example.com");
    SCNetworkReachabilityFlags flags = 0;
    if (reach) {
        SCNetworkReachabilityGetFlags(reach, &flags);
        CFRelease(reach);
    }
    Stage([NSString stringWithFormat:@"PROBE network flags=%#x reachable=%d wwan=%d",
           flags, (flags & kSCNetworkReachabilityFlagsReachable) != 0,
           (flags & kSCNetworkReachabilityFlagsIsWWAN) != 0]);
}

/// 宿主自己建窗口：Catalyst 走系统 AppKit，iPad 走启动期链接的 MacCompat shim
/// （Base.xcconfig 里 MacCompat 是 iphoneos 构建的链接依赖，NSWindow/NSView 两边都有）。

/// 不能再"完全交给游戏自己建"：游戏建窗口前会先枚举窗口列表（CGWindowListCopyWindowInfo），
/// 拿到空列表就走"没有可用窗口 → 初始化失败 → 错误清理"，那条清理路径正是
/// `operator delete` 崩在 BSS 空洞地址的地方。这里先把带 CAMetalLayer 的窗口摆上去，
/// 保证游戏开始枚举时能看到一个可用窗口。
///
/// 全程走 objc_msgSend 而不是 #import <AppKit/AppKit.h>：同一份 main.m 既要编给 iPad
/// （只有 MacCompat 的 shim 类）也要编给 Catalyst（系统 AppKit）。
/// TARGET_OS_MACCATALYST 在本工程里没有生效（见前面 rpath 那个坑），所以用运行时探测。
/// 平台区分不能用 NSWindow/NSView（两边都存在），要看 NSWindowController——
/// 只有系统 AppKit 才定义它；为 nil 即 MacCompat shim。下面的 skip 分支只剩防御意义，
/// 正常构建两边都到不了。
static id gHostWindow;

/// 宿主先往图层里提交一帧（纯清屏），让 CAMetalLayer 真的"有可用的 drawable"。
/// 只是创建图层、从不提交的话，`nextDrawable` 一直是 nil —— 渲染器初始化时
/// 检查这一点就会判失败，然后走进它的错误清理路径（也就是我们一直在追的那条崩溃）。
static void ACPrimeLayerWithOneFrame(id layer, id<MTLDevice> device) {
    id queue = ((id (*)(id, SEL))objc_msgSend)(device, @selector(newCommandQueue));
    if (!queue) {
        Stage(@"WINDOW newCommandQueue 失败");
        return;
    }
    id drawable = ((id (*)(id, SEL))objc_msgSend)(layer, @selector(nextDrawable));
    if (!drawable) {
        Stage(@"WINDOW nextDrawable 为 nil（图层还没准备好）");
        return;
    }
    Class passClass = NSClassFromString(@"MTLRenderPassDescriptor");
    id descriptor = ((id (*)(id, SEL))objc_msgSend)(passClass, @selector(renderPassDescriptor));
    id attachments = ((id (*)(id, SEL))objc_msgSend)(descriptor, @selector(colorAttachments));
    id attachment = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(attachments,
                                                               @selector(objectAtIndexedSubscript:), 0);
    id texture = ((id (*)(id, SEL))objc_msgSend)(drawable, @selector(texture));
    ((void (*)(id, SEL, id))objc_msgSend)(attachment, @selector(setTexture:), texture);
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(attachment, @selector(setLoadAction:), 2 /* clear */);
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(attachment, @selector(setStoreAction:), 1 /* store */);
    MTLClearColor clear = {0.04, 0.05, 0.08, 1.0};
    ((void (*)(id, SEL, MTLClearColor))objc_msgSend)(attachment, @selector(setClearColor:), clear);

    id buffer = ((id (*)(id, SEL))objc_msgSend)(queue, @selector(commandBuffer));
    id encoder = ((id (*)(id, SEL, id))objc_msgSend)(buffer,
                                                     @selector(renderCommandEncoderWithDescriptor:),
                                                     descriptor);
    ((void (*)(id, SEL))objc_msgSend)(encoder, @selector(endEncoding));
    ((void (*)(id, SEL, id))objc_msgSend)(buffer, @selector(presentDrawable:), drawable);
    ((void (*)(id, SEL))objc_msgSend)(buffer, @selector(commit));
    // 同步等它完成：这一步就是"宿主替游戏把渲染前置工作做完"，之后图层才算真正可用。
    ((void (*)(id, SEL))objc_msgSend)(buffer, @selector(waitUntilCompleted));
    Stage([NSString stringWithFormat:@"WINDOW 首帧已提交 layer=%dx%d",
           (int)((CGSize (*)(id, SEL))objc_msgSend)(layer, @selector(drawableSize)).width,
           (int)((CGSize (*)(id, SEL))objc_msgSend)(layer, @selector(drawableSize)).height]);
}

/// 让图层的 contentsScale / drawableSize 跟 contentView 的实际 bounds 对齐。
/// 改过 frame 之后图层自己的 contentsScale 可能不是屏幕 scale（实测读回 1.09，
/// drawable 变成 2240 而不是 2048），渲染器按它算 render target 就会尺寸错位。
static void ACBindLayerToView(id view) {
    id layer = ((id (*)(id, SEL))objc_msgSend)(view, @selector(layer));
    if (!layer) return;
    CGFloat scale = 0;
    id window = ((id (*)(id, SEL))objc_msgSend)(view, @selector(window));
    if (window) scale = ((CGFloat (*)(id, SEL))objc_msgSend)(window, @selector(backingScaleFactor));
    if (scale <= 0) {
        Class screenClass = NSClassFromString(@"NSScreen");
        if (screenClass) {
            id screen = ((id (*)(id, SEL))objc_msgSend)(screenClass, @selector(mainScreen));
            if (screen) scale = ((CGFloat (*)(id, SEL))objc_msgSend)(screen, @selector(backingScaleFactor));
        }
    }
    if (scale <= 0) scale = 2.0;
    CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(view, @selector(bounds));
    ((void (*)(id, SEL, CGFloat))objc_msgSend)(layer, @selector(setContentsScale:), scale);
    CGSize size = CGSizeMake(bounds.size.width * scale, bounds.size.height * scale);
    ((void (*)(id, SEL, CGSize))objc_msgSend)(layer, @selector(setDrawableSize:), size);
}

static void ACInstallHostWindow(void) {
    Class windowClass = NSClassFromString(@"NSWindow");
    Class viewClass = NSClassFromString(@"NSView");
    if (!windowClass || !viewClass) {
        // 防御分支：正常构建下 iPad（MacCompat shim）与 Catalyst（系统 AppKit）
        // 都能取到这两个类，到不了这里。
        Stage(@"WINDOW skip（既无系统 AppKit 也无 MacCompat shim）");
        return;
    }
    // 两边都要宿主先把窗口摆好：游戏启动后靠 CGWindowListCopyWindowInfo 轮询
    // "窗口出现了没有"，一直读到 0 个窗口就停在轮询里（iPad 上实测每轮 300+ 次）。
    // 之前的判断是"iPad 上游戏自己会建窗"——日志证明这个假设不成立，游戏一次 NSWindow 都没建。
    // 用 NSWindowController 只用来区分"系统 AppKit / MacCompat shim"，两者都要预建。
    BOOL shimAppKit = NSClassFromString(@"NSWindowController") == Nil;

    CGRect frame = CGRectMake(0, 0, 1280, 720);
    Class screenClass = NSClassFromString(@"NSScreen");
    if (screenClass) {
        id screen = ((id (*)(id, SEL))objc_msgSend)(screenClass, @selector(mainScreen));
        if (screen) frame = ((CGRect (*)(id, SEL))objc_msgSend)(screen, @selector(frame));
    }

    id window = ((id (*)(id, SEL, CGRect, NSUInteger, NSUInteger, BOOL))objc_msgSend)(
        ((id (*)(id, SEL))objc_msgSend)(windowClass, @selector(alloc)),
        @selector(initWithContentRect:styleMask:backing:defer:),
        frame, 15 /* titled|closable|miniaturizable|resizable */, 2 /* buffered */, NO);
    if (!window) {
        Stage(@"WINDOW 创建失败");
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setTitle:), @"AC Shadows");

    id view = ((id (*)(id, SEL, CGRect))objc_msgSend)(
        ((id (*)(id, SEL))objc_msgSend)(viewClass, @selector(alloc)),
        @selector(initWithFrame:), frame);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(view, @selector(setWantsLayer:), YES);

    // 让 view 的 backing layer 就是 CAMetalLayer：游戏的渲染器会直接拿 view.layer。
    Class metalLayerClass = NSClassFromString(@"CAMetalLayer");
    if (metalLayerClass) {
        id layer = ((id (*)(id, SEL))objc_msgSend)(metalLayerClass, @selector(layer));
        CGFloat scale = 2.0;
        if (screenClass) {
            id screen = ((id (*)(id, SEL))objc_msgSend)(screenClass, @selector(mainScreen));
            if (screen) scale = ((CGFloat (*)(id, SEL))objc_msgSend)(screen, @selector(backingScaleFactor));
        }
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(layer, @selector(setContentsScale:), scale);
        CGSize drawable = CGSizeMake(frame.size.width * scale, frame.size.height * scale);
        ((void (*)(id, SEL, CGSize))objc_msgSend)(layer, @selector(setDrawableSize:), drawable);
        // 渲染器初始化时常见的三个判定点，宿主先替它配好：
        // framebufferOnly=NO 允许读回、3 个 drawable 够它做三缓冲、不同步等待事务。
        ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, @selector(setFramebufferOnly:), NO);
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(layer, @selector(setMaximumDrawableCount:), 3);
        ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, @selector(setPresentsWithTransaction:), NO);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (device) ACInstallMetalShims(device);   // macOS-only 的 MTLDevice 属性补成无操作
        if (device) ((void (*)(id, SEL, id))objc_msgSend)(layer, @selector(setDevice:), device);
        ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(setLayer:), layer);
        Stage([NSString stringWithFormat:@"WINDOW CAMetalLayer %.0fx%.0f scale=%.1f device=%d",
               drawable.width, drawable.height, scale, device != nil]);
        if (device) ACPrimeLayerWithOneFrame(layer, device);
    } else {
        Stage(@"WINDOW 没有 CAMetalLayer（只有普通图层）");
    }

    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setContentView:), view);

    // 渲染器拿到 drawable 之后还会问这一组"窗口是否可用"，任意一项为假就会判失败。
    // 宿主把这套状态一次性置成"可用"：不透明、正常层、sRGB、alpha=1、无需用户手动缩放。
    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setOpaque:), YES);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setHasShadow:), YES);
    ((void (*)(id, SEL, CGFloat))objc_msgSend)(window, @selector(setAlphaValue:), 1.0);
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(window, @selector(setLevel:), 0 /* normal */);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setAcceptsMouseMovedEvents:), YES);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setReleasedWhenClosed:), NO);
    Class colorSpaceClass = NSClassFromString(@"NSColorSpace");
    if (colorSpaceClass) {
        id colorSpace = ((id (*)(id, SEL))objc_msgSend)(colorSpaceClass, @selector(sRGBColorSpace));
        if (colorSpace) ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setColorSpace:), colorSpace);
    }
    // contentView 尺寸要和窗口内容区一致（渲染器常直接用它建 render target）
    CGRect content = ((CGRect (*)(id, SEL, CGRect))objc_msgSend)(window,
                                                                @selector(contentRectForFrameRect:),
                                                                frame);
    ((void (*)(id, SEL, CGRect))objc_msgSend)(view, @selector(setFrame:), content);

    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(makeKeyAndOrderFront:), nil);
    gHostWindow = window;
    Stage(shimAppKit ? @"WINDOW 预建完成（MacCompat shim）" : @"WINDOW 预建完成（系统 AppKit）");

    // 图层尺寸必须在窗口真正上屏之后、按 contentView 的**实际** bounds 来定。
    // 上屏前用 contentRectForFrameRect 算出来是 2048x1120，AppKit 随后把 contentView
    // 定成 2048x1024，drawableSize 就多出一截（4096x2240）。渲染器按自己看到的
    // contentView 建 render target，两边尺寸对不上就容易在初始化里判失败。
    ACBindLayerToView(view);
    dispatch_async(dispatch_get_main_queue(), ^{ ACBindLayerToView(view); });

    Class appClass = NSClassFromString(@"NSApplication");
    if (appClass) {
        id app = ((id (*)(id, SEL))objc_msgSend)(appClass, @selector(sharedApplication));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(app, @selector(activateIgnoringOtherApps:), YES);
    }

    // 打一张状态表：以后哪一项又变成 NO/false，日志里直接能看出来。
    BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isVisible));
    BOOL key = ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isKeyWindow));
    BOOL main = ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isMainWindow));
    NSUInteger occlusion = ((NSUInteger (*)(id, SEL))objc_msgSend)(window, @selector(occlusionState));
    CGFloat alpha = ((CGFloat (*)(id, SEL))objc_msgSend)(window, @selector(alphaValue));
    CGRect viewFrame = ((CGRect (*)(id, SEL))objc_msgSend)(view, @selector(frame));
    CGSize layerSize = ((CGSize (*)(id, SEL))objc_msgSend)(
        ((id (*)(id, SEL))objc_msgSend)(view, @selector(layer)), @selector(drawableSize));
    Stage([NSString stringWithFormat:
           @"WINDOW 状态 visible=%d key=%d main=%d occlusion=%#lx alpha=%.2f "
           @"contentView=%.0fx%.0f drawable=%.0fx%.0f",
           visible, key, main, (unsigned long)occlusion, alpha,
           viewFrame.size.width, viewFrame.size.height, layerSize.width, layerSize.height]);
    Stage([NSString stringWithFormat:@"WINDOW 就绪 frame=%.0fx%.0f", frame.size.width, frame.size.height]);
}

static NSString *DescribeAddress(uint64_t address) {
    Dl_info info;
    if (dladdr((const void *)address, &info) != 0 && info.dli_fname) {
        // 只报"镜像内偏移"。导出符号极少（scimitar 只有个位数），dladdr 找到的
        // 最近符号往往是几公里外的常驻符号，名字和 +偏移 都不可用；
        // 偏移直接减 dli_fbase，拿到后就能用 objdump --start-address 反汇编。
        NSString *image = [NSString stringWithUTF8String:info.dli_fname].lastPathComponent;
        return [NSString stringWithFormat:@"%@@+0x%llx", image,
                (unsigned long long)(address - (uint64_t)info.dli_fbase)];
    }
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)address];
}

/// scimitar.dylib 的加载基址（Mach-O 头地址，vmaddr 为 0 时就是镜像基址）。
/// 引擎的分配器登记表全在 BSS 里（文件里根本没有这些字节），只能按偏移读运行时内存。
static uint64_t ACGameImageBase(void) {
    static uint64_t base;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t index = 0; index < _dyld_image_count(); index++) {
            const char *name = _dyld_get_image_name(index);
            if (!name) continue;
            NSString *last = [NSString stringWithUTF8String:name].lastPathComponent;
            if ([last isEqualToString:@"scimitar.dylib"]) {
                base = (uint64_t)(uintptr_t)_dyld_get_image_header(index);
                break;
            }
        }
    });
    return base;
}

/// 读一个字；寄存器里的值可能是任意东西，直接解引用会把宿主带崩。
static uint64_t ACReadWord(uint64_t address, BOOL *ok) {
    uint64_t value = 0;
    vm_size_t outSize = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), address, sizeof(value),
                                         (vm_address_t)&value, &outSize);
    if (ok) *ok = (kr == KERN_SUCCESS && outSize == sizeof(value));
    return value;
}

/// 读一段 BSS 里的可见字符（引擎把诊断串 snprintf 进固定缓冲区，不读就永远看不到）。
static NSString *ACReadText(uint64_t address, int maxBytes) {
    if (maxBytes > 200) maxBytes = 200;
    uint8_t bytes[200] = {0};
    vm_size_t outSize = 0;
    if (vm_read_overwrite(mach_task_self(), address, (vm_size_t)maxBytes,
                          (vm_address_t)bytes, &outSize) != KERN_SUCCESS) {
        return @"<读不到>";
    }
    NSMutableString *text = [NSMutableString string];
    for (int index = 0; index < maxBytes && bytes[index]; index++) {
        [text appendFormat:@"%c", (bytes[index] >= 0x20 && bytes[index] < 0x7f) ? bytes[index] : '.'];
    }
    return text.length ? text : @"<空>";
}

/// 按 __ZdlPv 自己的寻址方式查一个地址的 allocatorId（chunk = addr>>31，页 = (addr>>16)&0x7fff）。
static NSString *ACLedgerByte(uint64_t address) {
    uint64_t base = ACGameImageBase();
    if (!base) return @"无基址";
    uint64_t ledger = ACReadWord(base + 0xCD98750, NULL);
    if (!ledger) return @"ledger=0";
    uint64_t chunk = (address >> 31) & 0xffff;
    uint64_t map = ACReadWord(ledger + chunk * 8, NULL);
    if (!map) return [NSString stringWithFormat:@"ledger[%llu]=NULL", (unsigned long long)chunk];
    uint64_t index = ((address >> 16) & 0x7fff) * 2;
    uint8_t byte = 0xff;
    vm_size_t outSize = 0;
    if (vm_read_overwrite(mach_task_self(), map + index, 1,
                          (vm_address_t)&byte, &outSize) != KERN_SUCCESS) {
        return @"map 读不到";
    }
    return [NSString stringWithFormat:@"ledger[%llu] id=%d",
            (unsigned long long)chunk, (int)byte];
}

/// 一段字（每 8 字节）摊成一行：读不到的位置打 ??，用来判断段表里到底是
/// "有效指针"还是"垃圾/未映射"，比逐个 ACReadWord 拼字符串省事。
static NSString *ACWordDump(uint64_t address, int count) {
    if (count > 16) count = 16;
    NSMutableString *text = [NSMutableString stringWithFormat:@"@%#llx:",
                             (unsigned long long)address];
    for (int index = 0; index < count; index++) {
        uint64_t value = 0;
        if (ACSafeReadBytes(address + index * 8, &value, sizeof(value))) {
            [text appendFormat:@" %#llx", (unsigned long long)value];
        } else {
            [text appendString:@" ??"];
        }
    }
    return text;
}

/// 一段字节按十六进制摊成一行：用来在 256KB 读取窗口的尾部找记录边界。
static NSString *ACByteDump(uint64_t address, int count) {
    if (count > 128) count = 128;
    NSMutableString *text = [NSMutableString stringWithFormat:@"@%#llx:",
                             (unsigned long long)address];
    for (int index = 0; index < count; index++) {
        unsigned char byte = 0;
        if (ACSafeReadBytes(address + index, &byte, 1)) {
            [text appendFormat:@" %02x", byte];
        } else {
            [text appendString:@" ??"];
        }
    }
    return text;
}

/// 窗口里最后一个非零字节的下一个偏移（全零返回 0）。用来判断"数据在段尾自然结束"
/// 还是"后半段是零填充、消费者把零当记录吃到了窗口尾巴"。
static uint32_t ACLastNonZeroOffset(uint64_t base, uint32_t window) {
    if (!base) return 0;
    unsigned char chunk[4096];
    uint32_t last = 0;
    for (uint32_t offset = 0; offset < window; offset += (uint32_t)sizeof(chunk)) {
        uint32_t span = window - offset;
        if (span > sizeof(chunk)) span = (uint32_t)sizeof(chunk);
        if (!ACSafeReadBytes(base + offset, chunk, span)) continue;
        for (uint32_t index = 0; index < span; index++) {
            if (chunk[index]) last = offset + index + 1;
        }
    }
    return last;
}

/// __ZdlPv 靠一张"2GB 分块 + 每 64KB 一个 16 位 allocatorId"的表判断指针归谁；
/// id=0xff 表示这一页没登记，于是走慢路径（snprintf + 日志 + 兜底 free）。
/// 如果整张表几乎全是 0xff，就说明内存提供方没把页登记进去，而不是某一次 double free。
static NSString *ACAllocatorMapStats(void) {
    uint64_t base = ACGameImageBase();
    if (!base) return @" MAP 找不到 scimitar 基址";
    NSMutableString *text = [NSMutableString string];
    BOOL ok = NO;
    uint64_t allocatorFlag = ACReadWord(base + 0xCD98710, &ok);   // __Znwm 的"分配器就绪"字节
    uint64_t ledger = ACReadWord(base + 0xCD98750, &ok);          // 分块表指针数组
    uint64_t leakFlag = ACReadWord(base + 0xCD9FA38, &ok);        // __ZdlPv 的"别记账"开关
    [text appendFormat:@" MAP newFlag=%d ledger=%#llx leakFlag=%d slow=\"%@\"",
     (int)(allocatorFlag & 0xff), (unsigned long long)ledger, (int)(leakFlag & 0xff),
     ACReadText(base + 0xCD6D5E1, 180)];   // __ZdlPv 慢路径的 snprintf 目标缓冲
    if (!ledger) return text;
    for (int chunk = 0; chunk < 8; chunk++) {
        uint64_t map = ACReadWord(ledger + chunk * 8, &ok);
        if (!ok || !map) {
            [text appendFormat:@" chunk%d=NULL", chunk];
            continue;
        }
        int known = 0;
        long first = -1;
        for (int page = 0; page < 16; page++) {
            uint8_t bytes[0x1000];
            vm_size_t outSize = 0;
            kern_return_t kr = vm_read_overwrite(mach_task_self(), map + page * 0x1000,
                                                 sizeof(bytes), (vm_address_t)bytes, &outSize);
            if (kr != KERN_SUCCESS || outSize != sizeof(bytes)) break;
            for (int index = 0; index < 0x1000; index++) {
                if (bytes[index] == 0xff) continue;
                known++;
                if (first < 0) first = (long)page * 0x1000 + index;
            }
        }
        [text appendFormat:@" chunk%d known=%d first=%#lx", chunk, known, first];
    }
    return text;
}

/// __ZdlPv 的第一道闸门：base+0xCD9FA38 这个字节非 0 时，delete 直接返回（不记账、
/// 不落日志、也不释放）。这是纯数据写入（BSS），不碰代码页 —— 之前试过直接改
/// 代码页（cmp/b.ne → movz/b），进程在几秒内被系统 SIGKILL：iOS 27 的 TXM 不允许
/// 执行被改写过的签名代码，这条路在真机上行不通。
/// 置 1 是一次"全部 delete 变空操作"的诊断：用它确认 id=255 慢路径（snprintf 日志
/// 风暴 + 兜底释放）是不是把 Loading Thread 拖成 100% CPU 的唯一原因，代价是泄漏。
static void ACLeakDeletes(void) {
    uint64_t base = ACGameImageBase();
    if (!base) {
        Stage(@"LEAK 找不到 scimitar 基址");
        return;
    }
    uint8_t *flag = (uint8_t *)(uintptr_t)(base + 0xCD9FA38);
    uint8_t old = flag[0];
    flag[0] = 1;
    Stage([NSString stringWithFormat:@"LEAK deleteFlag %d -> 1（__ZdlPv 变空操作）", (int)old]);
}

static void DumpGameThread(void) {
    if (!gGameThread) return;
    mach_port_t thread = pthread_mach_thread_np(gGameThread);
    arm_thread_state64_t state;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count) != KERN_SUCCESS) {
        Stage(@"SAMPLE thread_get_state failed");
        return;
    }
    uint64_t pc = arm_thread_state64_get_pc(state);
    uint64_t fp = arm_thread_state64_get_fp(state);
    uint64_t lr = arm_thread_state64_get_lr(state);
    NSMutableString *text = [NSMutableString stringWithFormat:@"SAMPLE pc=%@ lr=%@",
                             DescribeAddress(pc), DescribeAddress(lr)];
    uint64_t frame = fp;
    for (int depth = 0; depth < 12 && frame; depth++) {
        uint64_t words[2] = {0, 0};
        vm_size_t outSize = 0;
        kern_return_t kr = vm_read_overwrite(mach_task_self(), frame, sizeof(words),
                                             (vm_address_t)words, &outSize);
        if (kr != KERN_SUCCESS || outSize != sizeof(words)) break;
        if (words[1]) [text appendFormat:@" <- %@", DescribeAddress(words[1])];
        if (words[0] <= frame) break;
        frame = words[0];
    }
    Stage(text);
    NSLog(@"AC_HOST %@", text);
}

static NSString *ACFrames(uint64_t framePointer, int depth) {
    NSMutableString *text = [NSMutableString string];
    uint64_t frame = framePointer;
    for (int index = 0; index < depth && frame; index++) {
        uint64_t words[2] = {0, 0};
        vm_size_t outSize = 0;
        kern_return_t kr = vm_read_overwrite(mach_task_self(), frame, sizeof(words),
                                             (vm_address_t)words, &outSize);
        if (kr != KERN_SUCCESS || outSize != sizeof(words)) break;
        if (words[1]) [text appendFormat:@" <- %@", DescribeAddress(words[1])];
        if (words[0] <= frame) break;
        frame = words[0];
    }
    return text;
}

/// 阻塞在内核原语时，参数寄存器里就是"在等谁"：__ulock_wait2 的 x1 是
/// libc++ mutex 的字地址，__psynch_cvwait 的 x0/x1 是 cond/mutex。
/// 读回那个字的值，就能区分"没人持有、只是空转"和"被别的线程占着"。
static NSString *ACWaitTarget(const arm_thread_state64_t *state) {
    uint64_t pc = arm_thread_state64_get_pc(*state);
    NSString *where = DescribeAddress(pc);
    uint64_t address = 0;
    NSString *kind = nil;
    if ([where containsString:@"__ulock_wait2"]) {
        kind = @"ulock";
        address = state->__x[0];
    } else if ([where containsString:@"__psynch_cvwait"] || [where containsString:@"__psynch_mutexwait"]) {
        kind = @"psynch";
        address = state->__x[0];
    } else if ([where containsString:@"libsystem_kernel"]) {
        // 符号名常常拿不到（叶子 syscall 桩 dladdr 也可能不报名字），
        // 但 pthread 系列的锁原语第一个参数永远是锁对象：
        // os_unfair_lock_lock / pthread_mutex_lock / __psynch_cvwait 都是 x0。
        // 之前按 ulock 的位序去读 x1，读的其实是 mgen/ugen 标志（0x10100000200）。
        kind = @"kern";
        address = state->__x[0];
    }
    if (!kind || !address) return nil;
    uint32_t words[16] = {0};
    vm_size_t outSize = 0;
    if (vm_read_overwrite(mach_task_self(), (vm_address_t)address, sizeof(words),
                          (vm_address_t)words, &outSize) != KERN_SUCCESS
        || outSize < sizeof(uint32_t) * 8) {
        return [NSString stringWithFormat:@" wait=%@@%p?（读不出）", kind, (void *)address];
    }
    NSMutableString *text = [NSMutableString stringWithFormat:@" wait=%@@%p", kind, (void *)address];
    for (int index = 0; index < 8; index++) [text appendFormat:@" %08x", words[index]];
    if ([kind isEqualToString:@"ulock"]) {
        // os_unfair_lock 的字低 2 位是状态，高位是持有者线程 id：
        // 拿到 owner 就能去线程表里点名"谁拿着锁没放"。
        [text appendFormat:@" state=%u owner=%u", words[0] & 3, words[0] >> 2];
    } else {
        // pthread_mutex_t / pthread_cond_t 的首字是 __sig 而不是状态字，
        // __opaque 里的 owner 偏移随系统版本变，按位序硬解释会读错。
        // 所以不猜：把 64 字节摊开，再把所有"像 tid 的 32 位值"列成 cand，
        // 和 TIDS 存活表对照——落在表里是正常排队，落在表外就是持有者已死。
        [text appendString:@" cand="];
        for (int index = 0; index < 16; index++) {
            uint32_t value = words[index];
            if (value > 64 && value < 0x01000000) [text appendFormat:@"%u@%d ", value, index];
        }
    }
    return text;
}

/// 卡在 __ZdlPv 慢路径上的线程，pc 连续三次都定格在同一条 `str` 上，
/// 很像"这条指令每次都缺页/写只读页，异常被某个 handler 吞掉后又重试"。
/// 光看 pc 分不清，于是把三个关键信号的当前处置打印出来：
/// 如果 SIGSEGV/SIGBUS 的 handler 落在 scimitar 里（游戏自己装的），
/// 那 100% CPU 就是"吞异常 + 重试"的原地循环，而不是真的在跑加载。
static NSString *ACSignalHandlerDescription(int number) {
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    if (sigaction(number, NULL, &action) != 0) return @"?";
    void *handler = (action.sa_flags & SA_SIGINFO)
                        ? (void *)(uintptr_t)action.sa_sigaction
                        : (void *)(uintptr_t)action.sa_handler;
    if (handler == (void *)SIG_DFL) return @"DFL";
    if (handler == (void *)SIG_IGN) return @"IGN";
    return DescribeAddress((uint64_t)(uintptr_t)handler);
}

/// 一段地址的读写执行权限：判断"那个被写入的指针"到底指在只读段还是堆上。
static NSString *ACRegionProtection(uint64_t address) {
    vm_address_t region = (vm_address_t)address;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objectName = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64,
                     (vm_region_info_t)&info, &infoCount, &objectName) != KERN_SUCCESS) {
        return @"未映射";
    }
    return [NSString stringWithFormat:@"%c%c%c",
            (info.protection & VM_PROT_READ) ? 'r' : '-',
            (info.protection & VM_PROT_WRITE) ? 'w' : '-',
            (info.protection & VM_PROT_EXECUTE) ? 'x' : '-'];
}

/// 游戏停在 `NSApplication run` 时，只采 game 线程只能看到"它闲着"，
/// 真正卡住的是哪条线程（或根本没起）得把全部线程摊开看。
static void DumpAllThreads(void) {
    thread_act_array_t list = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &list, &count) != KERN_SUCCESS || !list) return;
    Stage([NSString stringWithFormat:@"THREADS 共 %u 条", (unsigned)count]);
    NSMutableString *aliveTids = [NSMutableString string];
    for (mach_msg_type_number_t index = 0; index < count; index++) {
        thread_t thread = list[index];
        arm_thread_state64_t state;
        mach_msg_type_number_t stateCount = ARM_THREAD_STATE64_COUNT;
        NSString *name = @"?";
        thread_extended_info_data_t extended;
        mach_msg_type_number_t extendedCount = THREAD_EXTENDED_INFO_COUNT;
        if (thread_info(thread, THREAD_EXTENDED_INFO, (thread_info_t)&extended,
                        &extendedCount) == KERN_SUCCESS && extended.pth_name[0]) {
            name = @(extended.pth_name);
        }
        if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state,
                             &stateCount) != KERN_SUCCESS) {
            Stage([NSString stringWithFormat:@"THREAD[%u] %@ 读不到状态", (unsigned)index, name]);
            continue;
        }
        // tid 用来对上 ulock 字里的 owner；user+system 累计时间跨三次转储
        // 若一动不动，说明这条线程根本没被调度（不是"在跑"，是"被停住了"）。
        thread_identifier_info_data_t identifier;
        mach_msg_type_number_t identifierCount = THREAD_IDENTIFIER_INFO_COUNT;
        uint64_t tid = 0;
        if (thread_info(thread, THREAD_IDENTIFIER_INFO, (thread_info_t)&identifier,
                        &identifierCount) == KERN_SUCCESS) {
            tid = identifier.thread_id;
        }
        if (tid) [aliveTids appendFormat:@"%llu ", (unsigned long long)tid];
        thread_basic_info_data_t basic;
        mach_msg_type_number_t basicCount = THREAD_BASIC_INFO_COUNT;
        long long cpuMicros = -1;
        int suspendCount = -1;
        if (thread_info(thread, THREAD_BASIC_INFO, (thread_info_t)&basic, &basicCount) == KERN_SUCCESS) {
            cpuMicros = (long long)basic.user_time.seconds * 1000000 + basic.user_time.microseconds
                      + (long long)basic.system_time.seconds * 1000000 + basic.system_time.microseconds;
            suspendCount = (int)basic.suspend_count;
        }
        // Loading Thread 卡在 __ZdlPv 慢路径上时，只报 pc/x19 看不出"到底在算谁"：
        // 把全部寄存器摊开，再顺着 x19（= 被 free 块的 p-8）读周边 4 个字，
        // 就能判断头部的 magic 是不是被覆盖、或这个块根本不是我们分配的。
        NSMutableString *extra = [NSMutableString string];
        if ([name isEqualToString:@"Loading Thread"]) {
            [extra appendString:@"\n  REG"];
            for (int index = 0; index < 29; index++) {
                [extra appendFormat:@" x%d=%#llx", index, (unsigned long long)state.__x[index]];
            }
            [extra appendFormat:@" sp=%#llx fp=%#llx",
             (unsigned long long)state.__sp, (unsigned long long)state.__fp];
            // a18 假设：首个 Loading Thread 短读异常退出时没放锁，锁落在
            // [x21]+0x1a8。把对象头、该槽、前后格一起摊开，和 wait= 交叉判定
            // "槽里仍是 locked" 还是 "已经 unlocked 但等错了地方"。
            uint64_t lockOwner = state.__x[21];
            [extra appendFormat:@"\n  LOCK x21=%#llx +1a0=%#llx +1a8=%#llx +1b0=%#llx",
             (unsigned long long)lockOwner,
             (unsigned long long)ACReadWord(lockOwner + 0x1a0, NULL),
             (unsigned long long)ACReadWord(lockOwner + 0x1a8, NULL),
             (unsigned long long)ACReadWord(lockOwner + 0x1b0, NULL)];
            uint64_t probe = state.__x[19];
            [extra appendFormat:@"\n  HDR blk=%#llx @-8=%#llx @+0=%#llx @+8=%#llx @+16=%#llx",
             (unsigned long long)probe,
             (unsigned long long)ACReadWord(probe - 8, NULL),
             (unsigned long long)ACReadWord(probe, NULL),
             (unsigned long long)ACReadWord(probe + 8, NULL),
             (unsigned long long)ACReadWord(probe + 16, NULL)];
            // x0 是这条链上唯一还活着的堆指针；先看它在登记表里的 id，
            // 再看被删块 x19 的 id —— 两者一起就能区分"全局未登记"与"单块已损坏"。
            [extra appendFormat:@"\n  LEDGER x0:%@ x19:%@",
             ACLedgerByte(state.__x[0]), ACLedgerByte(state.__x[19])];
            [extra appendString:@"\n  STK"];
            for (int index = 0; index < 8; index++) {
                [extra appendFormat:@" %#llx", (unsigned long long)ACReadWord(state.__sp + index * 8, NULL)];
            }
            // 慢路径 0x270f88 会从 gMergedGlobals 旁边这个槽取一个指针再写它；
            // 如果槽里是 0xffffdead… 这类墓碑值，那条 `str` 必然落到未映射地址。
            uint64_t slot = ACReadWord(ACGameImageBase() + 0xCA87F10, NULL);
            [extra appendFormat:@"\n  SLOT %#llx -> %@ [%@]", (unsigned long long)slot,
             slot ? DescribeAddress(slot) : @"0", ACRegionProtection(slot)];
        }
        // a17 的一次性取证探针：把 Fix2 的短读分支改成 `b .`（构建期写进
        // dylib 0x103878b4c，原指令 `b 0x10801d928`）。命中时该线程原地空转，
        // 于是不接 lldb 也能拿到「首次短读/越过流尾」那一刻的 walker 现场：
        // x19 = walker 对象，x8/x9 = 刚加载的 cursor/limit（[+0xa8]/[+0x98]），
        // +0x88 = 段号 idx，+0x40 = 段数 cap。
        uint64_t imageBase = ACGameImageBase();
        // 注意：DescribeAddress 的偏移是相对 mach-o 头（runtime 基址约 0x10xxxxxxx），
        // 所以这里的常量是 dylib 内偏移 0x3878b4c，不是反汇编里的 VMA 0x103878b4c。
        uint64_t pcOffset = imageBase
            ? (uint64_t)((uintptr_t)arm_thread_state64_get_pc(state) - imageBase) : 0;
        if (imageBase && pcOffset == 0x3878B4C) {
            uint64_t walker = state.__x[19];
            [extra appendFormat:@"\n  SPIN walker=%#llx x0=%#llx x1=%#llx x2=%#llx x20=%#llx cursor(+a8)=%#x limit(+98)=%#x",
             (unsigned long long)walker, (unsigned long long)state.__x[0],
             (unsigned long long)state.__x[1], (unsigned long long)state.__x[2],
             (unsigned long long)state.__x[20],
             (unsigned)(ACReadWord(walker + 0xA8, NULL) & 0xFFFFFFFF),
             (unsigned)(ACReadWord(walker + 0x98, NULL) & 0xFFFFFFFF)];
            for (uint64_t slot2 = 0x30; slot2 <= 0xB0; slot2 += 8) {
                [extra appendFormat:@" +%#llx=%#llx", (unsigned long long)slot2,
                 (unsigned long long)ACReadWord(walker + slot2, NULL)];
            }
            // 明细只打一次：段表 + 两块 256KB 缓冲的头尾，用来回答两件事——
            // ①idx=cap 是"段表确实只有 1 段"还是"段表指针本身无效"；
            // ②窗口在当前段末尾是被记录边界正好切开，还是切在记录中间（desync 起点）。
            static BOOL dumpedSpinDetail = NO;
            if (!dumpedSpinDetail) {
                dumpedSpinDetail = YES;
                uint64_t segTable = ACReadWord(walker + 0x38, NULL);
                uint64_t subObject = ACReadWord(walker + 0x30, NULL);
                [extra appendFormat:@"\n  SEGTBL %@", ACWordDump(segTable, 8)];
                [extra appendFormat:@"\n  SUBOBJ %@", ACWordDump(subObject, 8)];
                // 两个窗口子结构：+0x90 = {ptr, +0x98 len}，+0xa0 = {ptr, +0xa8 游标, +0xac len}。
                // 消费者（F2 及其 refill 调用方）用的是 +0xa0 这一组，所以它是"当前窗口"。
                uint64_t window = ACReadWord(walker + 0x98, NULL) & 0xFFFFFFFF;
                uint64_t bufA = ACReadWord(walker + 0x90, NULL);
                uint64_t bufB = ACReadWord(walker + 0xA0, NULL);
                if (window >= 64 && window <= 0x40000) {
                    // 关键判据：窗口尾部那 64 字节全 0，但游标已经走到 window 尽头。
                    // 找"最后一个非零字节"就能区分：数据在此处自然结束（段正好满）还是
                    // 后半段整片是零填充（解析器把零当记录一路吃到了窗口尾巴）。
                    uint32_t lastA = ACLastNonZeroOffset(bufA, (uint32_t)window);
                    uint32_t lastB = ACLastNonZeroOffset(bufB, (uint32_t)window);
                    [extra appendFormat:@"\n  WIN len=%#llx cur=%#x lastNZ(+90)=%#x lastNZ(+a0)=%#x",
                     (unsigned long long)window,
                     (unsigned)(ACReadWord(walker + 0xA8, NULL) & 0xFFFFFFFF), lastA, lastB];
                    [extra appendFormat:@"\n  BUFA head %@", ACByteDump(bufA, 32)];
                    [extra appendFormat:@"\n  BUFB head %@", ACByteDump(bufB, 32)];
                    if (lastB >= 32 && lastB <= window) {
                        [extra appendFormat:@"\n  BUFB end-32 %@", ACByteDump(bufB + lastB - 32, 32)];
                        [extra appendFormat:@"\n  BUFB end+0 %@", ACByteDump(bufB + lastB, 32)];
                    }
                }
            }
        }
        Stage([NSString stringWithFormat:@"THREAD[%u] %@ tid=%llu cpu=%lldms suspend=%d pc=%@ lr=%@ x0=%#llx x1=%#llx x19=%#llx%@%@%@",
               (unsigned)index, name, tid, cpuMicros / 1000, suspendCount,
               DescribeAddress(arm_thread_state64_get_pc(state)),
               DescribeAddress(arm_thread_state64_get_lr(state)),
               (unsigned long long)state.__x[0], (unsigned long long)state.__x[1],
               (unsigned long long)state.__x[19],
               ACWaitTarget(&state) ?: @"",
               ACFrames(arm_thread_state64_get_fp(state), 16),
               extra]);
    }
    // a18 的判据就是这张表：wait= 里 cand 的某个值若不在 TIDS 里，
    // 说明锁的持有者线程已经退出却没解锁（泄漏），而不是还活着在排队。
    Stage([NSString stringWithFormat:@"TIDS alive [%@]", aliveTids]);
    Stage(ACAllocatorMapStats());
    Stage([NSString stringWithFormat:@"SIG ABRT=%@ BUS=%@ SEGV=%@",
           ACSignalHandlerDescription(SIGABRT),
           ACSignalHandlerDescription(SIGBUS),
           ACSignalHandlerDescription(SIGSEGV)]);
    vm_deallocate(mach_task_self(), (vm_address_t)list, count * sizeof(thread_act_t));
}

@implementation ACHostThread
- (void)runLaunch:(id)unused {
    @autoreleasepool {
        self.result = LaunchGame();
    }
    self.done = YES;
}
@end

@implementation ACController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
- (BOOL)shouldAutorotate { return YES; }
- (BOOL)prefersStatusBarHidden { return YES; }

- (void)viewDidLoad {
    [super viewDidLoad];
    ACPrepareGameDirectory();
    self.view.backgroundColor = UIColor.blackColor;
    self.status = [[UITextView alloc] init];
    self.status.editable = NO;
    self.status.backgroundColor = UIColor.blackColor;
    self.status.textColor = UIColor.lightGrayColor;
    self.status.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightRegular];
    self.status.text = @"AC Shadows iOS 宿主启动中…";
    self.status.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.status];

    // 手柄振动面板：挂在"不起动游戏"的首页上，游戏跑起来之前就能用。
    self.haptics = [[ACGamepadHaptics alloc] initWithConfig:[ACHapticsConfig savedConfig]];
    self.panel = [[ACHapticsPanel alloc] init];
    self.panel.translatesAutoresizingMaskIntoConstraints = NO;
    self.panel.engine = self.haptics;
    [self.view addSubview:self.panel];

    self.launchButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.launchButton setTitle:@"启动游戏" forState:UIControlStateNormal];
    self.launchButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.launchButton.backgroundColor = [UIColor colorWithWhite:0.16 alpha:1];
    self.launchButton.layer.cornerRadius = 10;
    [self.launchButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.launchButton addTarget:self action:@selector(launchTapped) forControlEvents:UIControlEventTouchUpInside];
    self.launchButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.launchButton.heightAnchor constraintEqualToConstant:40].active = YES;
    [self.view addSubview:self.launchButton];

    UILayoutGuide *area = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.status.leadingAnchor constraintEqualToAnchor:area.leadingAnchor constant:24],
        [self.status.trailingAnchor constraintEqualToAnchor:area.trailingAnchor constant:-24],
        [self.status.topAnchor constraintEqualToAnchor:area.topAnchor constant:16],
        [self.status.bottomAnchor constraintEqualToAnchor:self.launchButton.topAnchor constant:-8],
        [self.launchButton.leadingAnchor constraintEqualToAnchor:area.leadingAnchor constant:24],
        [self.launchButton.trailingAnchor constraintEqualToAnchor:area.trailingAnchor constant:-24],
        [self.launchButton.bottomAnchor constraintEqualToAnchor:self.panel.topAnchor constant:-10],
        [self.panel.leadingAnchor constraintEqualToAnchor:area.leadingAnchor constant:24],
        [self.panel.trailingAnchor constraintEqualToAnchor:area.trailingAnchor constant:-24],
        [self.panel.bottomAnchor constraintEqualToAnchor:area.bottomAnchor constant:-12]
    ]];

    // 进后台停轮询并释放振动引擎（iOS 会停掉引擎），回前台重开。
    __weak typeof(self) weakSelf = self;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    self.notActiveToken = [center addObserverForName:UIApplicationWillResignActiveNotification
                                              object:nil
                                               queue:NSOperationQueue.mainQueue
                                          usingBlock:^(NSNotification *note) {
        [weakSelf.haptics stop];
        [ACHapticsConfig flushPersist];
    }];
    self.activeToken = [center addObserverForName:UIApplicationDidBecomeActiveNotification
                                            object:nil
                                             queue:NSOperationQueue.mainQueue
                                        usingBlock:^(NSNotification *note) {
        [weakSelf.haptics start];
    }];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.haptics start];
    // 首页明确写着「点启动游戏开始」，就不能自己抢跑：自动启动会让按钮永远无法
    // 成为真正的触发器（用户点下去只命中 started 直接返回，看起来就是按键没反应）。
    // 这里只做资源/残留检查并把结果写到首页，真正启动交给按钮。
    if (self.started) return;
    [self preflightOK];
}

- (void)launchTapped {
    // 先落一条日志：按钮到底有没有收到这次触摸，和"收到了但没启动"必须能区分开。
    Stage(@"BUTTON 启动游戏 点击");
    if (self.started) {
        if (self.worker && self.worker.done) {
            // 游戏线程已经结束，但 started 还挂着 —— 按钮不能因此永久失效。
            self.started = NO;
            Stage(@"BUTTON 游戏线程已结束，重置状态后重试");
        } else {
            // 游戏确实已经在跑（哪怕画面还没出来）。重复点不能起第二个线程，
            // 但必须给出明确反馈，而不是静默什么都不做。
            [self showStatus:@"游戏已经在启动中（正在加载）。\n\n"
                          @"不需要重复点击；如果长时间没有画面，请从后台关掉本 app 重新打开。"];
            Stage(@"BUTTON 游戏已在启动中，忽略重复点击");
            return;
        }
    }
    // 用户手动点「启动游戏」就是对上次中断的明确重试信号：先把残留标记清掉。
    // 自动启动路径不动这个标记，避免“崩一次→开机自动重试→再崩一次”的循环。
    NSString *marker = LaunchMarker();
    if ([NSFileManager.defaultManager fileExistsAtPath:marker]) {
        [NSFileManager.defaultManager removeItemAtPath:marker error:NULL];
        Stage(@"MARKER 手动重试，已清除上次中断标记");
    }
    self.userIntent = YES;
    if (![self preflightOK]) { self.userIntent = NO; return; }
    [self start];
}

/// 检查资源/上次启动残留，不满足就把理由写进首页并返回 NO。
- (BOOL)preflightOK {
    NSString *root = GameRoot();
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL directory = NO;
    BOOL exists = [manager fileExistsAtPath:root isDirectory:&directory];
    NSUInteger items = exists && directory ? [manager contentsOfDirectoryAtPath:root error:NULL].count : 0;
    BOOL hasResources = directory && items > 0;
    // 游戏按 "Resources/..." 相对路径找资源，所以 Documents/ACShadows 下面
    // 必须有一个叫 Resources 的**子目录**。整份文件夹拷进来和"把里面的文件
    // 散着拷进来"在文件数上看起来都正常，但后者游戏一个都找不到。
    BOOL isResourcesDirectory = NO;
    NSString *resourcesRoot = [root stringByAppendingPathComponent:@"Resources"];
    BOOL hasResourcesFolder = [manager fileExistsAtPath:resourcesRoot isDirectory:&isResourcesDirectory]
                              && isResourcesDirectory;
    NSString *summary = hasResources ? ACDescribeResources(root) : nil;

    NSString *layoutWarning = hasResourcesFolder ? @"" :
        @"\n\n注意：根目录下缺少 Resources 子目录。\n"
        @"请把 ACShadows-Contents/Resources 这个文件夹整体粘贴到上面的目录，\n"
        @"让路径变成 …/ACShadows/Resources/DataMacOS_*.forge。";

    NSString *problem = PreflightProblem(root);
    if (!problem) {
        // 资源就绪时首页也要写清楚"已找到"，因为崩溃后首页会一直停在这里，
        // 用户第一眼要能确认拷贝是成功的，而不是看到一片沉默。
        [self showStatus:[NSString stringWithFormat:
                          @"已找到游戏资源包\n\n%@%@\n\n点「启动游戏」开始。",
                          summary ?: root, layoutWarning]];
        Stage([NSString stringWithFormat:@"PREFLIGHT OK root=%@ items=%lu resourcesDir=%d",
               root, (unsigned long)items, hasResourcesFolder]);
        return YES;
    }

    NSString *hint;
    if (hasResources) {
        // 资源在，只是上次启动没正常返回：这时首页必须明确写"已找到资源包"。
        hint = [NSString stringWithFormat:
                @"已找到游戏资源包\n\n%@%@\n\n上次启动没有正常返回（游戏在 entry 里被系统终止）。\n"
                @"点「启动游戏」重试；重试前会清掉中断标记。", summary, layoutWarning];
    } else {
        hint = [NSString stringWithFormat:
                @"未找到游戏资源包：%@\n\n"
                @"资源目录：%@\n"
                @"把 Mac 上 Assassin's Creed Shadows.app 的 Contents/Resources 整个文件夹\n"
                @"拷到上面的目录后，点「启动游戏」再试。\n\n"
                @"首页保持可用，不会去调用游戏 main()。",
                problem, root];
    }
    [self showStatus:hint];
    Stage([NSString stringWithFormat:@"PREFLIGHT SKIP %@ root=%@ items=%lu resourcesDir=%d",
           problem, root, (unsigned long)items, hasResourcesFolder]);
    return NO;
}

- (void)showStatus:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{ self.status.text = text; });
}

- (void)start {
    // AC_VERIFY=1：真机验证模式（tools/device-verify.sh 驱动）。跑完 H1-H4
    // 回归后直接返回，不起游戏；结果在 Documents/ac-verify.log。
    const char *verify = getenv("AC_VERIFY");
    if (verify && verify[0] != '0') {
        ACRunDeviceVerify();
        return;
    }
    // AC_LAUNCH_IMMEDIATELY：本机 Catalyst 从终端直接 exec 时拿不到"前台活跃"状态，
    // 只用于试运行，设备上不会设置这个变量。
    BOOL force = getenv("AC_LAUNCH_IMMEDIATELY") != NULL || ACEnvOn("AC_FORCE_RETRY");
    // 用户手动点按钮时，点击本身就是"现在就启动"的明确意图：此时不再看 scene 的
    // activationState（分屏/刚回前台时它常常还是 inactive），否则就会静默不启动。
    BOOL userIntent = self.userIntent;
    self.userIntent = NO;
    if (self.started) return;
    if (!force && !userIntent &&
        self.view.window.windowScene.activationState != UISceneActivationStateForegroundActive) {
        Stage(@"START SKIP 前台未激活（非用户点击路径）");
        return;
    }
    // 调试/远程重试用：显式要求“这是重试”，清掉上次中断的标记再走 preflight。
    // 普通启动路径不动它，避免崩一次就自动无限重试。
    if (force) {
        NSString *marker = LaunchMarker();
        if ([NSFileManager.defaultManager fileExistsAtPath:marker]) {
            [NSFileManager.defaultManager removeItemAtPath:marker error:NULL];
            Stage(@"MARKER 强制重试，已清除上次中断标记");
        }
    }
    NSString *problem = PreflightProblem(GameRoot());
    if (problem) {
        [self preflightOK];
        return;
    }
    self.started = YES;
    UIApplication.sharedApplication.idleTimerDisabled = YES;

    // 走到这里说明 main() 阶段 preflight 没过、回落到了 UIKit 首页。
    // 此时主线程已被 UIApplicationMain 占用，再调游戏 main() 只会让 AppKit 重入失败，
    // 所以只能提示重启（重启后 main() 会直接进游戏）。
    // iPad 上 MacCompat 的 NSApplicationMain 是自写的，不存在这个问题。
    // 判别仍必须用 NSWindowController：iPad 现在启动期就加载了 MacCompat，
    // NSApplication 在两边都有，拿它判断会把 iPad 误判成 Catalyst 而直接罢跑。
    if (NSClassFromString(@"NSWindowController") != Nil) {
        Stage(@"CATALYST_RELAUNCH_REQUIRED");
        self.started = NO;
        [self showStatus:@"资源检查已通过。\n\nMac Catalyst 下需要退出并重新打开一次 app：\n"
                   @"游戏会在 main() 里直接接管主线程（真实 AppKit 的 NSApplicationMain\n"
                   @"不能和 UIKit 的主循环嵌套）。"];
        return;
    }

    ACHostThread *worker = [ACHostThread new];
    worker.controller = self;
    self.worker = worker;
    NSThread *thread = [[NSThread alloc] initWithTarget:worker selector:@selector(runLaunch:) object:nil];
    thread.stackSize = AC_GAME_STACK_BYTES;
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    thread.name = @"ac.game-entry";
    [thread start];
    // 注意：不能用 thread.executing 判断——线程尚未真正启动时它也可能是 NO，
    // 宿主主循环会提前退出，导致 app 失去前台窗口被系统杀掉。
    while (!worker.done) {
        // CFRunLoopRunInMode 不接受 kCFRunLoopCommonModes（会被判为非法模式并立即返回）
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }
    NSDictionary *result = worker.result ?: @{@"error": @"游戏线程结束但没有报告"};
    // 游戏已经返回：复位状态，否则「启动游戏」按钮会永久失效（点击命中 started 直接返回）。
    self.started = NO;
    [self showStatus:[NSString stringWithFormat:@"游戏停止。\n\n%@", result[@"error"] ?: result]];
    Stage([NSString stringWithFormat:@"STOPPED %@", result]);
}
@end

/// 用 dyld 的镜像表找某个文件的 mach_header。
/// 不能用 `dlopen` 的返回值当镜像基址：dyld4 起它是不透明句柄，
/// 拿它加偏移算出来的"入口"会落在未映射地址，一调用就跳飞。
static void *FindImageHeader(NSString *leafName) {
    for (uint32_t index = 0; index < _dyld_image_count(); index++) {
        const char *path = _dyld_get_image_name(index);
        if (!path) continue;
        if ([@(path).lastPathComponent isEqualToString:leafName]) {
            return (void *)_dyld_get_image_header(index);
        }
    }
    return NULL;
}

#pragma mark - Aegir 内存包装器（libmemorywrapper_f.dylib）提供方接口

// AE_MemoryWrapper_Init(memInterface, syspageInterface) 的语义是"把两张提供方函数表
// 拷进库里，再用 syspage 表的 acquire 换回一个接口对象"，库自己不实现分配。
// macOS 上这两张表由 scimitar 的 AegirLoader 提供；iOS 上加载器还没跑到，
// 于是 AE_MemoryWrapper_IsInitialized 一直是 0，libaegir 里每次 AE_SysPage_*
// 都直接返回 0（见 libmemorywrapper_f 的 AE_SysPage_AllocPages：gInterface 为空即 ret 0）。
//
// 表结构是从 libmemorywrapper_f 的反汇编读出的：
//   eal_mem_dll_interface      0x98 = init, shutdown, alloc, allocCtx, realloc,
//                                      reallocCtx, free, freeCtx, (0x40 空), getAllocatedSize
//   eal_syspage_dll_interface  0x20 = init, shutdown, acquire, release
//   acquire 返回的 eal_syspage_interface 4 项 = allocPages, freePages, protect, query
static int ACAegirMemInit(uint32_t version) { (void)version; return 1; }
static void ACAegirMemShutdown(void) {}

static void *ACAegirMemAlloc(uint32_t size, uint32_t align, uint32_t tag, int flags) {
    (void)align; (void)tag; (void)flags;
    return malloc(size);
}
static void *ACAegirMemAllocCtx(uint32_t size, uint32_t align, uint32_t tag, int flags,
                                void **context) {
    (void)context;
    return ACAegirMemAlloc(size, align, tag, flags);
}
static void *ACAegirMemRealloc(void *pointer, uint32_t size, uint32_t align, uint32_t tag) {
    (void)align; (void)tag;
    return realloc(pointer, size);
}
static void *ACAegirMemReallocCtx(void *pointer, uint32_t size, uint32_t align,
                                  const void *context) {
    (void)context;
    return realloc(pointer, size);
}
static void ACAegirMemFree(void *pointer) { free(pointer); }
static void ACAegirMemFreeCtx(void *pointer, const void *context) {
    (void)context;
    free(pointer);
}
static uint32_t ACAegirMemSize(const void *pointer) {
    return pointer ? (uint32_t)malloc_size(pointer) : 0;
}

static vm_size_t ACAegirRoundPages(uintptr_t bytes) {
    vm_size_t page = vm_page_size ? vm_page_size : 16384;
    return (vm_size_t)((bytes + page - 1) / page * page);
}
// 引擎的 "sys page" 是整页虚拟内存，用 vm_allocate/vm_deallocate 提供的才是真页。
static void *ACAegirPageAlloc(uintptr_t size, uintptr_t p1, uintptr_t p2, uintptr_t handle) {
    (void)p1; (void)p2; (void)handle;
    vm_address_t address = 0;
    if (vm_allocate(mach_task_self(), &address, ACAegirRoundPages(size),
                    VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        return NULL;
    }
    return (void *)address;
}
static int ACAegirPageFree(uintptr_t address, uintptr_t size, uintptr_t p2, uintptr_t handle) {
    (void)p2; (void)handle;
    if (address) vm_deallocate(mach_task_self(), (vm_address_t)address, ACAegirRoundPages(size));
    return 0;
}
static int ACAegirPageProtect(uintptr_t address, uintptr_t size, uintptr_t protection,
                              uintptr_t handle) {
    (void)address; (void)size; (void)protection; (void)handle;
    return 0;
}
static int ACAegirPageQuery(uintptr_t address, uintptr_t out, uintptr_t p2, uintptr_t handle) {
    (void)address; (void)out; (void)p2; (void)handle;
    return 0;
}

static void *gACAegirSysPageInterface[4] = {
    (void *)ACAegirPageAlloc, (void *)ACAegirPageFree,
    (void *)ACAegirPageProtect, (void *)ACAegirPageQuery,
};

static int ACAegirSysPageAcquire(int magic, void *context, void **outInterface,
                                 void **outHandle) {
    (void)magic; (void)context;
    // outInterface 就是 gMergedGlobals+8，IsInitialized 判的就是它非空。
    if (outInterface) *outInterface = (void *)gACAegirSysPageInterface;
    if (outHandle) *outHandle = (void *)gACAegirSysPageInterface;
    return 0;
}
static int ACAegirSysPageRelease(int magic, void *context, void *interface, void *handle) {
    (void)magic; (void)context; (void)interface; (void)handle;
    return 0;
}

static void *gACAegirSysPageDllInterface[4] = {
    (void *)ACAegirMemInit, (void *)ACAegirMemShutdown,
    (void *)ACAegirSysPageAcquire, (void *)ACAegirSysPageRelease,
};
static void *gACAegirMemInterface[19] = {
    (void *)ACAegirMemInit,     (void *)ACAegirMemShutdown,
    (void *)ACAegirMemAlloc,    (void *)ACAegirMemAllocCtx,
    (void *)ACAegirMemRealloc,  (void *)ACAegirMemReallocCtx,
    (void *)ACAegirMemFree,     (void *)ACAegirMemFreeCtx,
    NULL,                       (void *)ACAegirMemSize,
};

/// 引擎启动早期有两个全局单例，macOS 上由引擎自己在初始化阶段 new 出来，
/// 但 iOS 上更早的一步探测失败后整段初始化被跳过，之后的线程（USHttpEngine、
/// Loading Thread）每次读全局都拿到 null，然后按 this 解引用。
/// 这两个 ctor 的入参就是「已分配的对象」（ctor 内部把 this 写回全局），
/// 所以宿主等 main 跑起来、引擎线程堆就绪后，在游戏线程的 run loop 里替它构造一次。
/// 对象最小尺寸由 ctor 写到的最大偏移决定：0x138（caps）、0x68（PlayerOptions）。
__attribute__((visibility("default"), used))
BOOL ACBootstrapEngineObjects(void) {
    uint64_t base = ACGameImageBase();
    if (!base) {
        Stage(@"BOOTSTRAP 找不到 scimitar 基址");
        return NO;
    }
    // 构造过程内部走引擎自己的 operator new，它需要当前线程的堆上下文
    //（全局 [0x10cd9f2b8]）。这个堆是 main 里初始化出来的，所以宿主只能在
    // main 跑起来之后再构造；堆还没就绪就下一拍再试。
    uint64_t heap = ACReadWord(base + 0xcd9f2b8, NULL);
    if (!heap) {
        static BOOL logged;
        if (!logged) {
            logged = YES;
            Stage(@"BOOTSTRAP 引擎线程堆尚未就绪，稍后重试");
        }
        return NO;
    }
    struct {
        uint64_t slot;
        uint64_t ctor;
        size_t bytes;
        const char *name;
    } items[] = {
        {0xbf25df8, 0x2c7104c, 0x200, "EngineCaps"},
        {0xbfd15d8, 0x2cd4338, 0x100, "PlayerOptions"},
    };
    for (size_t index = 0; index < sizeof(items) / sizeof(items[0]); index++) {
        uint64_t slot = base + items[index].slot;
        uint64_t existing = ACReadWord(slot, NULL);
        if (existing) {
            Stage([NSString stringWithFormat:@"BOOTSTRAP %s 已存在 %#llx",
                   items[index].name, (unsigned long long)existing]);
            continue;
        }
        void *memory = calloc(1, items[index].bytes);
        if (!memory) {
            Stage([NSString stringWithFormat:@"BOOTSTRAP %s 分配失败", items[index].name]);
            continue;
        }
        Stage([NSString stringWithFormat:@"BOOTSTRAP %s 开始构造 ctor=%#llx",
               items[index].name, (unsigned long long)(base + items[index].ctor)]);
        void *(*ctor)(void *) = (void *(*)(void *))(uintptr_t)(base + items[index].ctor);
        void *object = ctor(memory);
        uint64_t stored = ACReadWord(slot, NULL);
        Stage([NSString stringWithFormat:@"BOOTSTRAP %s ctor=%p object=%p stored=%#llx",
               items[index].name, ctor, object, (unsigned long long)stored]);
    }
    return YES;
}

/// 设备上的 boot.forge 与本地是否逐字节一致？拷贝 174GB 时若有比特损坏，
/// 解压器输出就会缺字节、反序列化 walk 确定性 desync（现在正好差 3 字节）。
/// 宿主对关键切片算 SHA256 写进日志，与本地对照即可定位（desync 发生在
/// 文件头 ~33KB 的读取里，所以头两个 64KB 切片最关键）。
static void ACHashBootForgeSlices(void) {
    NSString *path = [GameRoot() stringByAppendingPathComponent:@"DataMacOS_boot.forge"];
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!file) {
        Stage(@"HASH boot.forge 打不开");
        return;
    }
    unsigned long long size = [file seekToEndOfFile];
    struct { unsigned long long offset; unsigned int length; } slices[] = {
        {0, 0x10000}, {0x10000, 0x10000}, {0x100000, 0x1000},
        {0x40000000ULL, 0x1000}, {0x280000000ULL, 0x1000},
        {size > 0x10000 ? size - 0x10000 : 0, 0x1000},
    };
    for (size_t index = 0; index < sizeof(slices) / sizeof(slices[0]); index++) {
        [file seekToFileOffset:slices[index].offset];
        NSData *data = [file readDataOfLength:slices[index].length];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
        NSMutableString *text = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
        for (int byte = 0; byte < CC_SHA256_DIGEST_LENGTH; byte++)
            [text appendFormat:@"%02x", digest[byte]];
        Stage([NSString stringWithFormat:@"HASH boot.forge off=%#llx len=%lu size=%llu sha256=%@",
               slices[index].offset, (unsigned long)data.length, size, text]);
    }
    [file closeFile];
}

/// 修复 forge 反序列化 walk 的确定性 desync（游标=end+3）。
/// 根因链：read-u32 处理器在 ensure() 无法补给数据时的重试【不复查边界】，
/// 游标被推过 end，之后 walk 解析垃圾值、写坏引擎状态（级联崩溃，信号恢复
/// 救不回来——毒化发生在第一次崩溃之前）。
/// 补丁（构建期已写进 build/game/scimitar.dylib 的文件字节，随正常签名安装）：
/// ensure()（scimitar+0x161ad4）在流耗尽（chunk==0）时，在窗口缓冲伪造 4 字节
/// 零并置 cursor/end=buffer/buffer+4。零是这条记录格式的终止符（464 字节 blob
/// 尾部整段是零）——walk 读到零字段后干净收尾，等价于 macOS 上读相邻 arena
/// 数据后的自然结束。写入点是 ensure 的栈 cookie 检查块（0x161b54 起 6 条指令），
/// epilogue（0x161b6c 起）原样衔接。运行期这里只做只读校验：确认补丁字节
/// 确实随镜像进了内存（iOS 不允许运行期改已签名代码页，所以必须构建期打）。
static void ACVerifyEnsurePatch(uint64_t base) {
    // ensure 伪造零终止符（0x161b54）+ reader 三处（0x3cb884 负 leftover 跳过
    // memmove、0x3cb8f0/0x3cb974 流干走 tag-0 终止）——都是构建期文件补丁。
    struct { uint64_t offset; uint32_t expect; const char *name; } sites[] = {
        {0x161b54, 0x350000d5, "ensure 零终止"},
        {0x3cb884, 0x37f800f4, "reader 负leftover守卫"},
        {0x3cb8f0, 0x34fff234, "reader pathA 流干终止"},
        {0x3cb974, 0x34ffee14, "reader pathB 流干终止"},
    };
    for (size_t index = 0; index < sizeof(sites) / sizeof(sites[0]); index++) {
        uint32_t word = 0;
        if (ACSafeReadBytes(base + sites[index].offset, &word, sizeof(word))) {
            // 注意 %s：name 是 C 字符串，误用 %@ 会把它当 ObjC 对象发消息，
            // 在 libobjc 里 SIGTRAP（65-67 三轮的静默死亡就是这个）。
            Stage([NSString stringWithFormat:@"PATCH %s %@（0x%08x）",
                   sites[index].name,
                   word == sites[index].expect ? @"已生效" : @"未生效！",
                   word]);
        }
    }
}

static NSDictionary *LaunchGame(void) {
    NSString *root = GameRoot();
    Stage([NSString stringWithFormat:@"START root=%@", root]);
    if (getenv("AC_HASH_BOOT")) ACHashBootForgeSlices();
    // 兜底：即使调用方漏了 preflight，也不在资源不可用时去调游戏 main()。
    // 资源缺失时游戏会在 main 内部跳到非法地址，被系统以 CODESIGNING/Invalid Page
    // 直接杀掉整个进程，首页一起没了。
    NSString *problem = PreflightProblem(root);
    if (problem) {
        Stage([NSString stringWithFormat:@"ABORT %@", problem]);
        return @{@"error": [@"资源未就绪：" stringByAppendingString:problem]};
    }
    [[NSData data] writeToFile:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/guest-console.log"] atomically:YES];

    NSString *console = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/guest-console.log"];
    int fd = open(console.fileSystemRepresentation, O_CREAT | O_TRUNC | O_WRONLY, 0600);
    if (fd >= 0) {
        dup2(fd, STDOUT_FILENO);
        dup2(fd, STDERR_FILENO);
        close(fd);
        setvbuf(stdout, NULL, _IONBF, 0);
        setvbuf(stderr, NULL, _IONBF, 0);
    }
    setenv("AC_HOSTED", "1", 1);
    ACAlignLocale();
    ACInstallExceptionLogging();
    // 宿主自己的探测绝不能成为闪退原因：任何探测抛异常都只记日志，继续往下走。
    @try {
        StageEnvironmentProbes();
    } @catch (NSException *exception) {
        ACReportException(@"probe", exception);
    }

    NSFileManager *manager = NSFileManager.defaultManager;
    if ([manager fileExistsAtPath:root]) {
        [manager changeCurrentDirectoryPath:root];
        setenv("AC_GAME_ROOT", root.fileSystemRepresentation, 1);
    } else {
        Stage([NSString stringWithFormat:@"资源目录还不存在: %@", root]);
    }

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSString *frameworks = NSBundle.mainBundle.privateFrameworksPath;
    Stage([NSString stringWithFormat:@"FRAMEWORKS %@ available=%.0fMB",
           frameworks, os_proc_available_memory() / 1048576.0]);

    NSString *compat = [frameworks stringByAppendingPathComponent:@"MacCompat.framework/MacCompat"];
    // 系统自带 AppKit（Mac Catalyst）就让游戏直接绑它：之前硬加载 shim，同名类一半绑到
    // 系统实现（日志里那个 AppKit._NSGlassEffectWindow）、一半绑到我们的，makeKeyWindow
    // 返回 NO，启动序列半成功半失败。iPad 上没有 AppKit，才需要 shim。
    // 用运行时探测而不是 TARGET_OS_MACCATALYST：后者在这个 macabi 构建里没有生效。
    // 注意判别必须用 NSWindowController：iPad 构建现在会把 MacCompat 作为链接依赖
    // 在启动时加载，NSApplication 在两边都存在，只有真 AppKit 才有 NSWindowController。
    BOOL systemAppKit = NSClassFromString(@"NSWindowController") != Nil;
    if (systemAppKit) {
        Stage(@"SKIP MacCompat（使用系统自带 AppKit）");
        result[@"compatLoaded"] = @YES;
    } else {
        void *compatHandle = dlopen(compat.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        result[@"compatLoaded"] = @(compatHandle != NULL);
        if (!compatHandle) {
            result[@"error"] = @(dlerror() ?: "MacCompat 加载失败");
            Stage(result[@"error"]);
            return result;
        }
        Stage(@"LOADED MacCompat (NSApp 已就绪)");
    }

    // MacCompat / 预加载库 都可能晚于启动：刷新崩溃镜像表，保证 scimitar+0x 能落盘。
    ACCrashRefreshImages();

    NSString *game = [frameworks stringByAppendingPathComponent:@"scimitar.dylib"];
    // 这两个库不在 scimitar 的 LC_LOAD_DYLIB 里，但游戏自己会 dlopen（二进制的
    // AegirLoader 里写着 "libaegir_f.dylib"/"libmemorywrapper_f.dylib" 与对应 dlsym 名字）。
    // 它拼的是 macOS 的 ../MacOS/ 路径，iOS 上不存在，所以先按完整路径预加载驻留，
    // 让游戏运行期按名字加载时直接命中已驻留的镜像。
    void *memoryHandle = NULL;
    for (NSString *name in @[@"libmemorywrapper_f.dylib", @"libaegir_f.dylib"]) {
        NSString *path = [frameworks stringByAppendingPathComponent:name];
        void *handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        Stage([NSString stringWithFormat:@"PRELOAD %@ -> %s", name, handle ? "ok" : (dlerror() ?: "fail")]);
        if (handle && [name isEqualToString:@"libmemorywrapper_f.dylib"]) memoryHandle = handle;
    }
    // 引擎的自定义内存层是否真的装好了：没装好的话，分配来自一个分配器、
    // 释放走 libc++ 的 operator delete，就会以 "pointer being freed was not allocated"
    // 的形式在 malloc 里 abort —— 那正是 iPad 上现在这条崩溃。
    if (memoryHandle) {
        int (*isInitialized)(void) = (int (*)(void))dlsym(memoryHandle, "AE_MemoryWrapper_IsInitialized");
        Stage([NSString stringWithFormat:@"PROBE AE initialized=%d", isInitialized ? isInitialized() : -1]);
    }

    // 内存包装器：给它两张提供方函数表，让它真正进入 initialized 状态。
    // 注意这里不再替游戏调 AEABI_Init：那个函数进门前就先 ldaddal 占住 once-guard
    // （aegir 全局 +0x3c42808），首次初始化失败（缺 scimitar 自己提供的 6 个接口指针，
    // 返回 0x2001）时并不回滚，之后游戏真正的初始化只会走"已初始化"分支、
    // 拿到 handle=NULL。宁可把 ABI 初始化留给游戏自己，也不要把它的状态搞坏。
    if (memoryHandle) {
        int (*wrapperInit)(void *, void *) =
            (int (*)(void *, void *))dlsym(memoryHandle, "AE_MemoryWrapper_Init");
        int (*isInitialized)(void) =
            (int (*)(void))dlsym(memoryHandle, "AE_MemoryWrapper_IsInitialized");
        if (wrapperInit) {
            int code = wrapperInit(gACAegirMemInterface, gACAegirSysPageDllInterface);
            Stage([NSString stringWithFormat:@"AE MemoryWrapper_Init rc=%d initialized=%d",
                   code, isInitialized ? isInitialized() : -1]);
        } else {
            Stage(@"AE MemoryWrapper_Init 符号不存在");
        }
    }
    Stage(@"AE ABI_Init 交给游戏自己的 AegirLoader");
    ACDumpMallocZones();
    ACDumpImages(@"before-game");
    ACCrashRefreshImages();

    void *handle = dlopen(game.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    result[@"gameLoaded"] = @(handle != NULL);
    if (!handle) {
        result[@"error"] = @(dlerror() ?: "scimitar.dylib 加载失败");
        Stage(result[@"error"]);
        return result;
    }
    Stage(@"LOADED scimitar.dylib");
    ACDumpImages(@"after-game");
    // scimitar 的镜像此时才出现在 dyld 表里：刷新后再发生的崩溃就能解析成 scimitar+0x。
    ACCrashRefreshImages();
    ACVerifyEnsurePatch(ACGameImageBase());
    // AC_LEAK_DELETE 默认开启：点图标启动没有环境变量也要生效（无它则游戏
    // main 里的非法 delete 会让 ScimitarMain 在 +0x270f8c 崩）。A/B 时设 0 关闭。
    if (ACEnvOn("AC_LEAK_DELETE")) ACLeakDeletes();

    int (*entry)(int, char **) = (int (*)(int, char **))dlsym(handle, "main");
    if (!entry) {
        // MH_EXECUTE 转 dylib 后 main 可能不在导出表里，用 retarget 记录的入口偏移；
        // 基址必须来自 dyld 镜像表，dlopen 返回值不能当基址用。
        unsigned long long offset = getenv("AC_ENTRY_OFFSET") ? strtoull(getenv("AC_ENTRY_OFFSET"), NULL, 10) : 46212252ull;
        void *header = FindImageHeader(@"scimitar.dylib");
        if (!header) header = FindImageHeader(@"scimitar");
        if (!header) {
            Stage(@"找不到 scimitar 镜像，无法定位入口");
            return @{@"error": @"找不到 scimitar 镜像头"};
        }
        entry = (int (*)(int, char **))((char *)header + offset);
        Stage([NSString stringWithFormat:@"MAIN_FROM_ENTRYOFF 0x%llx header=%p", offset, header]);
    } else {
        Stage(@"MAIN_FROM_DLSYM");
    }
    result[@"mainCalled"] = @YES;
    char program[] = "scimitar";
    char *arguments[] = {program, NULL};
    ACInstallHostWindow();
    {
        // 入口是否真的落在已映射、可执行的段里：跳飞时这两个值就是唯一的物证
        Dl_info handleInfo = {0}, entryInfo = {0};
        dladdr(handle, &handleInfo);
        dladdr((void *)entry, &entryInfo);
        vm_address_t region = (vm_address_t)entry;
        vm_size_t regionSize = 0;
        vm_region_basic_info_data_64_t info;
        mach_port_t object = MACH_PORT_NULL;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        kern_return_t status = vm_region_64(mach_task_self(), &region, &regionSize,
                                            VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                            &count, &object);
        Stage([NSString stringWithFormat:@"MAIN_CALL handle=%p base=%p entry=%p inImage=%d "
               @"region=%d start=%p size=%u prot=%d",
               handle, handleInfo.dli_fbase, entry, entryInfo.dli_fbase != NULL,
               status, (void *)region, (unsigned)regionSize, status == KERN_SUCCESS ? info.protection : -1]);
    }
    // 先落盘标记：main() 若在内部被系统杀掉，下次启动就能从这份残留里看出来，
    // 不会又一次把首页拖进同一个致命故障。
    [@"in flight" writeToFile:LaunchMarker() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    gGameThread = pthread_self();
    // 前 30 秒按 50ms 采样游戏线程的 PC/栈：崩溃发生在 MAIN_CALL 之后约 1 秒，
    // 粗采只能看到"崩了"，看不出它当时正在做哪一段初始化。30 秒后退回 3 秒一采。
    // 全线程转储放在 2s/10s/30s：单次快照无法区分"卡死"和"还在加载"，
    // 对比同一线程三次 PC 才能看出它到底推不推进。
    [NSThread detachNewThreadWithBlock:^{
        BOOL reclaimed = NO;
        for (int index = 0; index < 600; index++) {
            [NSThread sleepForTimeInterval:0.05];
            if (!gGameThread) return;
            DumpGameThread();
            // 游戏在初始化里把 SIGABRT/SIGBUS/SIGSEGV 全换成了 scimitar 自己的 handler
            // （实测三条都是 scimitar@+0x4caf168），而且它会让缺页指令原地下一次重试，
            // 于是"一次崩溃"变成 100% CPU 的死循环、永远看不到栈。AC_OWN_SIGNALS=1
            // 时把宿主的 handler 收回来，让真正的信号把现场写进日志后同归于尽。
            if (!reclaimed && ACEnvOn("AC_OWN_SIGNALS")) {
                ACInstallFatalSignalHandlers();
                reclaimed = YES;
                Stage(@"SIGNALS 已收回宿主 handler（去掉游戏的吞异常重试）");
            }
            if (index == 40 || index == 200 || index == 599) DumpAllThreads();
        }
        int slow = 0;
        while (YES) {
            [NSThread sleepForTimeInterval:3.0];
            if (!gGameThread) break;
            DumpGameThread();
            // 30 秒后的长尾里每 60 秒再摊开一次全线程：加载线程的 x19 变不变，
            // 决定它是"在遍历新指针"还是"同一个指针反复 free"。
            if (++slow % 20 == 0) DumpAllThreads();
        }
    }];
    // 调试窗口：AC_DEBUG_WAIT=<秒> 时在进游戏前停一会儿，好让 lldb 来得及附加。
    // 崩溃发生在 MAIN_CALL 之后约 130 ms，正常启动追不上。
    const char *wait = getenv("AC_DEBUG_WAIT");
    if (wait && wait[0]) {
        Stage([@"DEBUG_WAIT " stringByAppendingString:@(wait)]);
        sleep((unsigned)atoi(wait));
    }
    // TouchController 探针（iOS 26+）：必须在游戏输入初始化之前建立并 connect，
    // 否则游戏那一侧已经枚举完手柄了。建视图/connect 只能在主线程，
    // 而 LaunchGame 在 iPad 上跑在 ACHostThread，所以这里同步切一次主线程。
    if (NSThread.isMainThread) {
        [[ACTouchControls shared] startIfSupported];
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            [[ACTouchControls shared] startIfSupported];
        });
    }

    int code = entry(1, arguments);
    result[@"returnCode"] = @(code);
    [NSFileManager.defaultManager removeItemAtPath:LaunchMarker() error:NULL];
    Stage([NSString stringWithFormat:@"MAIN_RETURN %d", code]);
    return result;
}

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation SceneDelegate
- (void)sceneDidBecomeActive:(UIScene *)scene { [(ACController *)self.window.rootViewController start]; }
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [ACController new];
    [self.window makeKeyAndVisible];
    UIWindowSceneGeometryPreferencesIOS *geometry =
        [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskAll];
    [(UIWindowScene *)scene requestGeometryUpdateWithPreferences:geometry errorHandler:^(NSError *error) {
        NSLog(@"Orientation: %@", error);
    }];
}
@end

@interface ACAppDelegate : UIResponder <UIApplicationDelegate> @end
@implementation ACAppDelegate
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *configuration = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:session.role];
    configuration.delegateClass = SceneDelegate.class;
    return configuration;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // 越早装越好：游戏的任何一次致命信号都要能留下返回地址栈。
        // 先把快照日志 fd 和镜像表准备好，handler 里就只剩寄存器 + write()。
        ACCrashPrepare();
        ACInstallFatalSignalHandlers();
        // AC_LOG_FRESH=1：一次运行只留一份从头的日志。
        // 容器的 guest-load.log 是追加写，几十次调试会叠在一个文件里，
        // 分不清哪些行属于哪次启动。
        if (getenv("AC_LOG_FRESH") && getenv("AC_LOG_FRESH")[0] == '1') {
            for (NSString *name in @[@"guest-load.log", @"guest-console.log"]) {
                NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
                                  [@"Documents/" stringByAppendingString:name]];
                [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
            }
        }
        // 先把资源目录建出来，再走任何 preflight：目录不存在时宁可留个空目录，
        // 也不要让用户去「文件」App 里手动创建（那正好是我们能替游戏做的事）。
        ACPrepareGameDirectory();
        // Mac Catalyst：系统自带 AppKit，游戏自己的 main() 内部就是真 NSApplicationMain，
        // 它必须独占主线程。若先跑 UIApplicationMain 再嵌套调用，AppKit 会判重入，
        // -[NSApplication run] 立刻返回 —— 游戏 main() 秒退，NSApp.windows 始终为 0，
        // 进程停在宿主的事件循环里空转（采样已确认）。
        // 因此这里在 preflight 通过时直接交给游戏，连UIKit 都不起来。
        // 同上：MacCompat 现在是启动期链接依赖，NSApplication 在 iPad 上也有，
        // 只有系统真 AppKit 才走“直接接管主线程”的 Catalyst 路径。
        if (NSClassFromString(@"NSWindowController") != Nil) {
            NSString *problem = PreflightProblem(GameRoot());
            if (!problem) {
                NSLog(@"AC_HOST DIRECT_LAUNCH root=%@", GameRoot());
                NSDictionary *result = LaunchGame();
                NSLog(@"AC_HOST DIRECT_LAUNCH_RETURN %@", result);
                return result[@"error"] ? 1 : 0;
            }
            NSLog(@"AC_HOST DIRECT_LAUNCH_SKIPPED %@（回落 UIKit 首页；补好资源后要重启 app）", problem);
        }
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ACAppDelegate.class));
    }
}
