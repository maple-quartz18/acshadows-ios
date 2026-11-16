// 分配审计：定位“free 了一个根本不是 malloc 给的指针”。
//
// 为什么必须放在 MacCompat 里、而且是以“链接依赖”形式加载：
// dyld 的 __interpose 只对“插桩镜像之后装载的镜像”生效。宿主主可执行文件里的
// interpose 表实测对后 dlopen 进来的 scimitar.dylib 完全无效；用 dlopen 装进来的
// 插桩镜像也一样无效。只有把 MacCompat 作为 app 的 LC_LOAD_DYLIB，它才会在启动时
// 就位，之后加载的 scimitar 才会走这里的包装函数。
//
// 只审计 C++ 的 operator new/delete（崩溃就发生在 libc++ std::string 的 delete 上）：
// 拦截 malloc/free 会牵进 Foundation、UIKit、dyld 自身，风险远大于收益。
// 默认关闭：AC_ALLOC_AUDIT=1 才记录，其余时候每个包装层只是直接转发。

#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <errno.h>
#include <malloc/malloc.h>
#include <execinfo.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <mach/mach.h>
#include <mach/vm_region.h>
#include <mach/vm_map.h>
#include <os/lock.h>
#include <new>

// 以 C++ 编译（.mm）。直接调 ::operator new/delete 让编译器自己把 C++ 运行时链上。
// 注意这里只链 libc++abi（见 tools/ios_compat.py 的 -lc++abi）：operator new/delete
// 的“定义处”在 libc++abi.dylib，而 std::string 等模板代码在 libc++.1.dylib。
// 让 libc++abi 早于 MacCompat、libc++.1 晚于 MacCompat（随 scimitar 一起加载），
// __interpose 才能既拿到 replacee 地址，又对 libc++.1 的引用生效。
// 作为插桩镜像，我们自己这些调用不会被再插桩，会落到原始实现。

#define AC_AUDIT_SLOTS (1u << 20)   // 约 100 万条记录，24MB，够覆盖启动阶段
#define AC_AUDIT_LOG_LINES 400
#define AC_AUDIT_PROBE 256          // 探测窗口：不能遇到空槽就停，否则并发插入会在链上留洞
#define AC_AUDIT_TRACE_LINES 200    // AC_AUDIT_TRACE=1 时，逐条记录 scimitar 侧的 delete
#define AC_FREE_RING (1u << 16)     // 最近 65536 次释放，用来回答“这个指针是不是第二次被释放”

typedef struct {
    void *pointer;
    size_t size;
    void *caller;      // 这一块是哪一行代码分配的（释放时用它回答“第二次 free 的是哪一次分配”）
} ACAuditSlot;

/// 每次成功释放都留一条：地址、分配点、释放点、当时的字符串内容。
/// 崩溃那个指针已经不在分配表里（malloc_size=0），唯一还能说明它来历的就是这份历史。
typedef struct {
    void *pointer;
    void *allocCaller;
    void *freeCaller;
    size_t size;
    char text[32];
} ACFreeRecord;

static ACFreeRecord *acFreeRing;
static uint32_t acFreeIndex;

static ACAuditSlot *acSlots;
static os_unfair_lock acLock = OS_UNFAIR_LOCK_INIT;
static int acEnabled = -1;
static int acTrace = -1;
static int acLogFD = -1;
static int acBadDeletes = 0;
static int acTraceLines = 0;
static __thread int acBusy;

static int ACAuditEnabled(void) {
    if (acEnabled < 0) {
        acEnabled = getenv("AC_ALLOC_AUDIT") ? 1 : 0;
        acTrace = getenv("AC_AUDIT_TRACE") ? 1 : 0;
        if (acEnabled) {
            void *memory = mmap(NULL, sizeof(ACAuditSlot) * AC_AUDIT_SLOTS,
                                PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            acSlots = (ACAuditSlot *)memory;
            if (memory == MAP_FAILED) {
                acSlots = NULL;
                acEnabled = 0;
            }
            void *ring = mmap(NULL, sizeof(ACFreeRecord) * AC_FREE_RING,
                              PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (ring != MAP_FAILED) acFreeRing = (ACFreeRecord *)ring;
        }
    }
    return acEnabled;
}

static void ACAuditWrite(const char *text) {
    // 日志文件放在容器 Documents，和 guest-load.log 同一层，方便 devicectl 拉取。
    if (acLogFD < 0) {
        const char *home = getenv("HOME");
        if (!home) return;
        char path[1024];
        snprintf(path, sizeof(path), "%s/Documents/alloc-audit.log", home);
        acLogFD = open(path, O_CREAT | O_TRUNC | O_APPEND | O_WRONLY, 0600);
        if (acLogFD < 0) return;
    }
    size_t length = strlen(text);
    write(acLogFD, text, length);
    write(acLogFD, "\n", 1);
}

static uint32_t ACAuditHash(void *pointer) {
    uintptr_t value = (uintptr_t)pointer >> 4;
    return (uint32_t)((value * 2654435761u) >> 12) & (AC_AUDIT_SLOTS - 1);
}

static void ACAuditRecord(void *pointer, size_t size, void *caller) {
    if (acBusy) return;
    acBusy = 1;
    uint32_t index = ACAuditHash(pointer);
    for (uint32_t probe = 0; probe < AC_AUDIT_PROBE; probe++) {
        ACAuditSlot *slot = &acSlots[(index + probe) & (AC_AUDIT_SLOTS - 1)];
        if (slot->pointer == NULL || slot->pointer == (void *)1) {
            os_unfair_lock_lock(&acLock);
            if (slot->pointer == NULL || slot->pointer == (void *)1) {
                slot->size = size;
                slot->caller = caller;
                slot->pointer = pointer;
                os_unfair_lock_unlock(&acLock);
                acBusy = 0;
                return;
            }
            os_unfair_lock_unlock(&acLock);
        }
    }
    acBusy = 0;
}

/// 命中则把槽填进 *out 并把槽写成墓碑(1)，返回 1；未命中返回 0。
static int ACAuditConsume(void *pointer, ACAuditSlot *out) {
    if (acBusy) return 1;   // 递归里一律放行
    acBusy = 1;
    int found = 0;
    uint32_t index = ACAuditHash(pointer);
    for (uint32_t probe = 0; probe < AC_AUDIT_PROBE; probe++) {
        ACAuditSlot *slot = &acSlots[(index + probe) & (AC_AUDIT_SLOTS - 1)];
        // 释放过的槽写成墓碑(1)而不是 NULL：否则后续探测会误判“链到此结束”，
        // CoreGraphics / CoreText 那些合法释放就会被误报成 BAD_DELETE。
        if (slot->pointer == pointer) {
            if (out) *out = *slot;
            slot->pointer = (void *)1;
            found = 1;
            break;
        }
    }
    acBusy = 0;
    return found;
}

/// "这个地址属于哪个镜像的哪个偏移" —— 崩溃栈里全是偏移，只有这样才能对上源码/符号。
static void ACAuditFormatSite(void *address, char *out, size_t length) {
    Dl_info info;
    if (dladdr(address, &info) && info.dli_fname) {
        snprintf(out, length, "%s+0x%llx", (const char *)info.dli_fname,
                 (unsigned long long)((uintptr_t)address - (uintptr_t)info.dli_fbase));
        return;
    }
    snprintf(out, length, "%p(no image)", address);
}

/// 只关心这几类镜像：游戏本体、libc++（std::string 的 append/grow 就在这里）、
/// 以及我们自己的 shim。CoreGraphics / CoreText 那些每次启动都刷几十条，
/// 会把 AC_AUDIT_LOG_LINES 配额提前用光，真正的记录反而被吞掉（上一轮就是这样）。
static int ACAuditInteresting(void *address) {
    Dl_info info;
    if (!dladdr(address, &info) || !info.dli_fname) return 1;   // 认不出来就记下来
    const char *name = info.dli_fname;
    return strstr(name, "scimitar") || strstr(name, "libc++") || strstr(name, "MacCompat");
}

/// 每次命中记录的释放都进环形历史。必须在真正 free 之前调用 —— 那时内存还没被回收，
/// 还能把字符串内容拍下来；等到崩溃那一刻再读，内容早被别的分配覆盖了。
static void ACAuditRememberFree(void *pointer, ACAuditSlot *slot, void *caller) {
    if (!acFreeRing) return;
    uint32_t index = __atomic_fetch_add(&acFreeIndex, 1, __ATOMIC_RELAXED);
    ACFreeRecord *record = &acFreeRing[index & (AC_FREE_RING - 1)];
    record->pointer = pointer;
    record->allocCaller = slot->caller;
    record->freeCaller = caller;
    record->size = slot->size;
    size_t limit = slot->size < 31 ? slot->size : 31;
    size_t count = 0;
    const unsigned char *bytes = (const unsigned char *)pointer;
    for (; count < limit; count++) {
        unsigned char value = bytes[count];
        record->text[count] = (value >= 0x20 && value < 0x7f) ? (char)value : '.';
    }
    record->text[count] = '\0';
}

/// 在释放历史里找一个指针上一次被释放的时间点。NULL 表示这段时间内没被释放过。
static ACFreeRecord *ACAuditFindFree(void *pointer) {
    if (!acFreeRing) return NULL;
    uint32_t current = __atomic_load_n(&acFreeIndex, __ATOMIC_RELAXED);
    uint32_t count = current < AC_FREE_RING ? current : AC_FREE_RING;
    for (uint32_t back = 1; back <= count; back++) {
        ACFreeRecord *record = &acFreeRing[(current - back) & (AC_FREE_RING - 1)];
        if (record->pointer == pointer) return record;
    }
    return NULL;
}

/// 这块到底是谁给的？这决定了"吞掉"是正确还是掩盖：
/// 1) 记录表里有它、且已经在释放历史里 —— use-after-free，吞掉正是唯一正确做法；
/// 2) 记录表里有它、历史里没有 —— 记录表被启动期海量分配挤掉，无法判定；
/// 3) 记录表里根本没有它 —— 不是 libc++ operator new 给的，来自引擎池 / arena，
///    这种内存本来就不能按单块归还。
static void ACAuditReportOwnership(void *pointer) {
    char line[768];
    if (!acSlots || !ACAuditEnabled()) {
        ACAuditWrite("  OWNERSHIP 未开启分配审计（需 AC_ALLOC_AUDIT=1，本轮无法判定归属）");
        return;
    }
    ACAuditSlot slot = {0};
    int found = 0;
    uint32_t index = ACAuditHash(pointer);
    for (uint32_t probe = 0; probe < AC_AUDIT_PROBE; probe++) {
        ACAuditSlot *candidate = &acSlots[(index + probe) & (AC_AUDIT_SLOTS - 1)];
        if (candidate->pointer == pointer) {
            slot = *candidate;
            found = 1;
            break;
        }
    }
    if (!found) {
        ACAuditWrite("  OWNERSHIP 记录表里没有这块：不是 libc++ operator new 分配的，"
                     "来自引擎池 / arena（单块无法归还，吞掉即正确）");
        return;
    }
    char site[256];
    ACAuditFormatSite(slot.caller, site, sizeof(site));
    ACFreeRecord *history = ACAuditFindFree(pointer);
    if (history) {
        char freeSite[256];
        ACAuditFormatSite(history->freeCaller, freeSite, sizeof(freeSite));
        snprintf(line, sizeof(line),
                 "  OWNERSHIP 这块 size=%zu 分配于 %s，并且已于 %s 释放过 → use-after-free，吞掉即正确",
                 slot.size, site, freeSite);
    } else {
        snprintf(line, sizeof(line),
                 "  OWNERSHIP 这块 size=%zu 分配于 %s，但记录表里没有它的释放（可能被启动期分配挤掉）",
                 slot.size, site);
    }
    ACAuditWrite(line);
}

/// 坏指针落在哪个更大的分配内部？如果它落在某个 1MB 级别的块里，
/// 说明 std::string 的 __begin_ 指向的是池/竞技场内部的地址（不是块首），
/// 于是 libc++ 拿着它去 free 必然失败 —— 那问题就在“谁给了 std::string 这个指针”。
static void ACAuditReportContainer(void *pointer) {
    ACAuditSlot *container = NULL;
    for (uint32_t index = 0; acSlots && index < AC_AUDIT_SLOTS; index++) {
        ACAuditSlot *slot = &acSlots[index];
        if (!slot->pointer || slot->pointer == (void *)1) continue;
        char *start = (char *)slot->pointer;
        if ((char *)pointer > start && (char *)pointer < start + slot->size) {
            container = slot;
        }
    }
    char line[1024];
    if (container) {
        char site[256];
        ACAuditFormatSite(container->caller, site, sizeof(site));
        snprintf(line, sizeof(line), "  CONTAINER 该地址落在 size=%zu 的块内部，这块分配于 %s",
                 container->size, site);
    } else {
        const char *zone = "(不在任何 malloc zone 范围内)";
        malloc_zone_t *owner = malloc_zone_from_ptr(pointer);
        if (owner && owner->zone_name) zone = owner->zone_name;
        snprintf(line, sizeof(line), "  CONTAINER 没有任何已记录分配包含它；zone=%s", zone);
    }
    ACAuditWrite(line);
}

/// 这个地址到底映射在哪？malloc zone 查不到就说明它不是堆块；
/// 这里再问一次虚拟内存：是否已映射、读写执行权限、以及这块区域多大，
/// 用来区分“指向 mmap 的 arena / 文件的镜像 / 干脆是从未映射的野地址”。
static void ACAuditReportRegion(void *pointer) {
    vm_address_t address = (vm_address_t)(uintptr_t)pointer;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objectName = MACH_PORT_NULL;
    kern_return_t result = vm_region_64(mach_task_self(), &address, &regionSize,
                                       VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                       &infoCount, &objectName);
    char line[1024];
    if (result == KERN_SUCCESS) {
        vm_address_t end = address + regionSize;
        int inside = (vm_address_t)(uintptr_t)pointer >= address &&
                     (vm_address_t)(uintptr_t)pointer < end;
        snprintf(line, sizeof(line),
                 "  REGION %s [%p, %p) size=%lluKB prot=%c%c%c shared=%d res=%d",
                 inside ? "命中" : "不含该地址(后面的区域)",
                 (void *)address, (void *)end,
                 (unsigned long long)regionSize / 1024,
                 (info.protection & VM_PROT_READ) ? 'r' : '-',
                 (info.protection & VM_PROT_WRITE) ? 'w' : '-',
                 (info.protection & VM_PROT_EXECUTE) ? 'x' : '-',
                 info.shared, info.reserved);
        ACAuditWrite(line);
    } else {
        snprintf(line, sizeof(line), "  REGION 未映射 (vm_region_64 kr=%d)", (int)result);
        ACAuditWrite(line);
    }

    // 能不能读？游戏把 string 对象放进自有 arena 时，这块通常是可读的，
    // 读出来就能看到“它其实是某个结构体内部地址”还是“一片空白”。
    unsigned char bytes[32];
    vm_size_t readSize = 0;
    result = vm_read_overwrite(mach_task_self(), (vm_address_t)(uintptr_t)pointer,
                               sizeof(bytes), (vm_address_t)bytes, &readSize);
    if (result == KERN_SUCCESS && readSize == sizeof(bytes)) {
        char hex[3 * sizeof(bytes) + 1];
        char text[sizeof(bytes) + 1];
        for (size_t index = 0; index < sizeof(bytes); index++) {
            snprintf(hex + index * 3, 4, "%02x ", bytes[index]);
            text[index] = (bytes[index] >= 0x20 && bytes[index] < 0x7f) ? (char)bytes[index] : '.';
        }
        text[sizeof(bytes)] = '\0';
        snprintf(line, sizeof(line), "  PEEKBYTES %s|%s|", hex, text);
        ACAuditWrite(line);
    } else {
        snprintf(line, sizeof(line), "  PEEKBYTES 不可读 (kr=%d read=%llu)", (int)result,
                 (unsigned long long)readSize);
        ACAuditWrite(line);
    }
}


/// 崩溃报告只给偏移，而这份栈能直接把“哪一层把野指针传下来”摆出来。
static void ACAuditReportBadDelete(void *pointer, void *caller) {
    if (acBadDeletes >= AC_AUDIT_LOG_LINES) return;
    acBadDeletes++;

    char site[256], line[1024];
    ACAuditFormatSite(caller, site, sizeof(site));
    ACFreeRecord *history = ACAuditFindFree(pointer);
    snprintf(line, sizeof(line), "BAD_DELETE ptr=%p freeSite=%s malloc_size=%zu %s",
             pointer, site, malloc_size(pointer),
             history ? "已在释放历史中" : "释放历史里没有");
    ACAuditWrite(line);

    if (history) {
        char alloc[256], firstFree[256];
        ACAuditFormatSite(history->allocCaller, alloc, sizeof(alloc));
        ACAuditFormatSite(history->freeCaller, firstFree, sizeof(firstFree));
        snprintf(line, sizeof(line), "  SECOND_FREE 第一次释放于 %s，该块分配于 %s size=%zu",
                 firstFree, alloc, history->size);
        ACAuditWrite(line);
        snprintf(line, sizeof(line), "  ORIGINAL_TEXT \"%s\"", history->text);
        ACAuditWrite(line);
    }
    ACAuditReportContainer(pointer);
    ACAuditReportRegion(pointer);

    void *frames[16];
    int depth = backtrace(frames, 16);
    ACAuditWrite("  BACKTRACE:");
    for (int index = 0; index < depth; index++) {
        char frameSite[256];
        ACAuditFormatSite(frames[index], frameSite, sizeof(frameSite));
        snprintf(line, sizeof(line), "  #%d %s", index, frameSite);
        ACAuditWrite(line);
    }
}

/// AC_AUDIT_TRACE=1 时逐条记录 scimitar 侧的释放，用来确认“插桩到底有没有命中游戏本身”。
/// 之前审计日志里一条 scimitar 记录都没有，必须先分清是“没插到”还是“没走到”。
static void ACAuditTraceDelete(void *pointer, const char *kind, void *caller, ACAuditSlot *slot) {
    if (!acTrace || acTraceLines >= AC_AUDIT_TRACE_LINES) return;
    if (!ACAuditInteresting(caller)) return;
    char site[256], alloc[256];
    ACAuditFormatSite(caller, site, sizeof(site));
    ACAuditFormatSite(slot->caller, alloc, sizeof(alloc));
    char line[512];
    snprintf(line, sizeof(line), "TRACE %s ptr=%p freeSite=%s allocSize=%zu allocSite=%s",
             kind, pointer, site, slot->size, alloc);
    acTraceLines++;
    ACAuditWrite(line);
}

/// 宿主兜底。默认开启：对“明确不是活着的 malloc 块”的 delete 不转发给 libmalloc ——
/// 这类释放无论转不转发都不会真正释放任何东西，但转发会让 libmalloc 判定
/// “freed was not allocated” 并 abort 掉整个进程。显式设 AC_DELETE_GUARD=0 才关闭，
/// 便于做 A/B 对照。这是“宿主帮游戏完成工作”：错误释放路径由宿主兜住，游戏才能继续跑。
static int acGuardEnabled = -1;
static int acDroppedDeletes = 0;
/// 已经确认出问题的映射区间：同一片引擎 arena 里再出现同样的坏指针时，
/// 两次整数比较就能判定，不必再问 malloc_size。
/// （malloc_size 是每个 delete 都要付的成本，这里是唯一能省掉它的地方。）
static uintptr_t acBadRegionLow, acBadRegionHigh;
/// 完整现场（backtrace / arena 取证）默认一份都不写：这几百微秒到几毫秒的取证
/// （16 帧回溯、每帧 dladdr、100 万槽扫描、两次内核调用）换来的结论已经拿到过
/// —— 指针来自引擎 arena，不属于 libc++ 也不属于 MemoryWrapper 池。
/// 需要重新取证时显式设 AC_BAD_DELETE_REPORTS=1（或更大）。
static int acBadDeleteReports = -1;

static int ACAuditReportLimit(void) {
    if (acBadDeleteReports < 0) {
        const char *value = getenv("AC_BAD_DELETE_REPORTS");
        acBadDeleteReports = value ? atoi(value) : 0;
    }
    return acBadDeleteReports;
}

/// 记下这次坏指针所在的映射区间，让后续同类坏释放走零开销快路径。
static void ACAuditRememberBadRegion(void *pointer) {
    if (acBadRegionHigh) return;
    vm_address_t address = (vm_address_t)(uintptr_t)pointer;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objectName = MACH_PORT_NULL;
    kern_return_t result = vm_region_64(mach_task_self(), &address, &regionSize,
                                       VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                       &infoCount, &objectName);
    if (result != KERN_SUCCESS || (uintptr_t)pointer < (uintptr_t)address) return;
    acBadRegionLow = (uintptr_t)address;
    acBadRegionHigh = (uintptr_t)address + regionSize;
}

static int ACAuditGuardDrop(void *pointer) {
    if (acGuardEnabled < 0) {
        const char *value = getenv("AC_DELETE_GUARD");
        acGuardEnabled = (value && value[0] == '0') ? 0 : 1;
    }
    if (!acGuardEnabled || !pointer) return 0;
    uintptr_t address = (uintptr_t)pointer;
    // 这条是零开销快路径：已知 arena 页里的释放一定是局部的，直接吞，不再查 malloc_size。
    if (acBadRegionHigh && address >= acBadRegionLow && address < acBadRegionHigh) return 1;
    // malloc_size 对“活着的 malloc 块”恒大于 0；返回 0 说明这个地址不是任何块的块首。
    return malloc_size(pointer) == 0;
}

/// 交还给游戏自有分配器。
///
// libmemorywrapper_f.dylib 导出 AE_Mem_Alloc/Free/GetAllocatedSize 与 AE_SysPage_*，
// 但它不注册 malloc zone、也没有 __DATA,__interpose：游戏的内存池对 libmalloc 完全不可见。
// 于是"引擎池分配 + libc++ operator delete 释放"必然触发 libmalloc 的
// "freed was not allocated" 并 abort 整个进程。
//
// 正确的修法不是吞掉（吞掉只是不崩、页不还），而是把释放交还给真正的主人：
// 先问 GetAllocatedSize 这块归不归它，归它就 AE_Mem_Free（真正还池），
// 不归它才退回兜底吞掉。
//
// 为什么不能用 AE_MemoryWrapper_IsInitialized 做闸门（上一版就错在这里）：
// 反汇编 0x530 处它检查的是 __bss+0x40C0 —— 那是 EalSysPageAcquireInterface 写进去的
// “页接口”指针，不是 mem 接口。页接口没拿到时它返回 0，但 mem 接口（__bss+0x4000 起
// 的那张函数表）可能早已装好、分配一直在用。实测就是这种情况：IsInitialized()==0，
// 而坏指针确实来自 64KB 的引擎页。
// 所以这里改成直接看 mem 接口表里的两个转发槽是否已填：
//   AE_Mem_Free(0x574 -> __bss+0x30)、AE_Mem_GetAllocatedSize(0x57c -> __bss+0x48)。
// 槽为空 ⇒ 游戏根本没装过 mem 接口 ⇒ 任何指针都不可能来自这个池，直接判 miss。
// 槽已填 ⇒ 才允许调用（此时 br 目标非零，调用安全）。
//
// AC_ENGINE_MODE=off 关闭；=probe 只记录会还多少、不动手；默认 free 真正交还。
// AC_ENGINE_FREE=0 等同 off（兼容上一版的开关）。
typedef int (*ACEngineReadyFn)(void);
typedef size_t (*ACEngineSizeFn)(const void *);
typedef void (*ACEngineReleaseFn)(void *);

static ACEngineReadyFn acEngineReady;
static ACEngineSizeFn acEngineSize;
static ACEngineReleaseFn acEngineRelease;
static int acEngineState = -1;    // -1 未探测，0 不可用，1 可用
static int acEngineMode = 2;      // 0 关闭，1 只探测，2 真正交还
static int acEngineEvents = 0;
static int acEngineFrees = 0;
static __thread int acEngineBusy;

/// GetAllocatedSize 报出来的 size 是否可信：非零、不超过 16MB、且指针 + size
/// 都落在同一个已映射区间里。不满足就不要 Free —— 宁可继续吞，也不能拿一个
/// 乱猜的 size 去动引擎的空闲链表。
static int ACEngineSizePlausible(const void *pointer, size_t size) {
    if (size == 0 || size > (16u << 20)) return 0;
    vm_address_t address = (vm_address_t)(uintptr_t)pointer;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objectName = MACH_PORT_NULL;
    kern_return_t result = vm_region_64(mach_task_self(), &address, &regionSize,
                                       VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                       &infoCount, &objectName);
    if (result != KERN_SUCCESS) return 0;
    return (uintptr_t)pointer >= (uintptr_t)address &&
           (uintptr_t)pointer + size <= (uintptr_t)address + regionSize;
}

static void ACEngineProbe(const char *kind) {
    if (acEngineState >= 0) return;
    acEngineState = 0;
    char line[420];
    const char *mode = getenv("AC_ENGINE_MODE");
    const char *legacy = getenv("AC_ENGINE_FREE");
    if (legacy && legacy[0] == '0') acEngineMode = 0;
    else if (mode && strcmp(mode, "off") == 0) acEngineMode = 0;
    else if (mode && strcmp(mode, "probe") == 0) acEngineMode = 1;
    else acEngineMode = 2;
    if (acEngineMode == 0) {
        snprintf(line, sizeof(line), "  ENGINE_API 已关闭（AC_ENGINE_MODE=off），%s 只走兜底吞掉", kind);
        ACAuditWrite(line);
        return;
    }

    // 用 RTLD_DEFAULT：libmemorywrapper 是游戏自己的依赖，已经随 scimitar 装载。
    void *ready = dlsym(RTLD_DEFAULT, "AE_MemoryWrapper_IsInitialized");
    void *size = dlsym(RTLD_DEFAULT, "AE_Mem_GetAllocatedSize");
    void *release = dlsym(RTLD_DEFAULT, "AE_Mem_Free");
    if (!ready || !size || !release) {
        snprintf(line, sizeof(line),
                 "  ENGINE_API 未找到 AE_Mem_*（libmemorywrapper 未加载），%s 仍按兜底吞掉", kind);
        ACAuditWrite(line);
        return;
    }
    acEngineReady = (ACEngineReadyFn)ready;
    acEngineSize = (ACEngineSizeFn)size;
    acEngineRelease = (ACEngineReleaseFn)release;

    // 接口表的转发槽：用已解析符号的地址回推，槽与符号同属一个镜像，
    // 差值是反汇编里量出来的固定偏移（0x574-0x30、0x57c-0x48）。
    Dl_info info;
    if (!dladdr(size, &info) || !info.dli_fname || !strstr(info.dli_fname, "libmemorywrapper")) {
        snprintf(line, sizeof(line),
                 "  ENGINE_API AE_Mem_* 不在 libmemorywrapper（%s），%s 仍按兜底吞掉",
                 (info.dli_fname ? info.dli_fname : "?"), kind);
        ACAuditWrite(line);
        return;
    }
    uintptr_t *freeSlot = (uintptr_t *)((uintptr_t)release - (0x574 - 0x30));
    uintptr_t *sizeSlot = (uintptr_t *)((uintptr_t)size - (0x57c - 0x48));
    uintptr_t freeTarget = *freeSlot;
    uintptr_t sizeTarget = *sizeSlot;
    int initialized = acEngineReady();
    snprintf(line, sizeof(line),
             "  ENGINE_API %s freeSlot=%p sizeSlot=%p freeTarget=0x%llx sizeTarget=0x%llx "
             "IsInitialized=%d（该函数查的是页接口，不代表 mem 接口）",
             kind, (void *)freeSlot, (void *)sizeSlot,
             (unsigned long long)freeTarget, (unsigned long long)sizeTarget, initialized);
    ACAuditWrite(line);
    if (freeSlot + 3 != sizeSlot || freeTarget == 0 || sizeTarget == 0) {
        snprintf(line, sizeof(line),
                 "  ENGINE_API 结论：游戏从未安装 MemoryWrapper 的 mem 接口（转发目标为空，"
                 "布局%s），%s 的指针不可能来自该池；宿主没有可交还的分配器，只能按兜底吞掉",
                 (freeSlot + 3 == sizeSlot) ? "正常" : "异常", kind);
        ACAuditWrite(line);
        return;
    }
    acEngineState = 1;
    snprintf(line, sizeof(line),
             "  ENGINE_API mem 接口已装好，%s 会先问 GetAllocatedSize 再交还（mode=%s）",
             kind, acEngineMode == 1 ? "probe" : "free");
    ACAuditWrite(line);
}

/// 1 表示这次释放已经处理完（交还给引擎）；0 表示这个指针不归引擎池，交给兜底逻辑。
static int ACEngineTryRelease(void *pointer, const char *kind) {
    if (acEngineBusy) return 0;
    ACEngineProbe(kind);
    char line[360];
    if (acEngineState != 1) {
        if (acEngineEvents < 4) {
            acEngineEvents++;
            snprintf(line, sizeof(line),
                     "  ENGINE_MISS %s ptr=%p 引擎接口不可用，无法判定归属，仍按兜底吞掉",
                     kind, pointer);
            ACAuditWrite(line);
        }
        return 0;
    }

    acEngineBusy = 1;
    size_t engineSize = acEngineSize(pointer);
    int plausible = ACEngineSizePlausible(pointer, engineSize);
    if (!plausible) {
        acEngineBusy = 0;
        if (acEngineEvents < 8) {
            acEngineEvents++;
            snprintf(line, sizeof(line),
                     "  ENGINE_MISS %s ptr=%p GetAllocatedSize=%zu（0 或超出所在区间），不归引擎池",
                     kind, pointer, engineSize);
            ACAuditWrite(line);
        }
        return 0;
    }
    if (acEngineMode != 2) {
        acEngineBusy = 0;
        if (acEngineEvents < 8) {
            acEngineEvents++;
            snprintf(line, sizeof(line),
                     "  ENGINE_PROBE %s ptr=%p size=%zu（probe 模式不动手，仍吞掉）",
                     kind, pointer, engineSize);
            ACAuditWrite(line);
        }
        return 0;
    }
    acEngineRelease(pointer);
    acEngineBusy = 0;
    acEngineFrees++;
    snprintf(line, sizeof(line),
             "  ENGINE_FREE %s ptr=%p size=%zu 已交还给游戏分配器（真正归还，不再泄漏）",
             kind, pointer, engineSize);
    ACAuditWrite(line);
    return 1;
}

/// 所有 delete 变体共用的一步：先查记录表；命中的进释放历史，未命中的才取证。
/// 返回 1 表示这次释放已经被宿主处理掉（调用方不要再转发给 ::operator delete）。
static int ACAuditCheckDelete(void *pointer, void *caller, const char *kind) {
    if (!pointer) return 0;

    if (ACAuditGuardDrop(pointer)) {
        // 不是 malloc 块首：先试着交还给游戏自己的分配器（真正的主人），
        // 交还成功就不再泄漏；确实不归它才退回"吞掉但不转发给 libmalloc"。
        if (ACEngineTryRelease(pointer, kind)) return 1;
        acDroppedDeletes++;
        ACAuditRememberBadRegion(pointer);
        // 现场取证默认 0 份（AC_BAD_DELETE_REPORTS 可恢复）：这里不再回溯、不再扫表，
        // 只把“坏区间”记下来，让同类释放走两次整数比较的快路径。
        if (acDroppedDeletes <= ACAuditReportLimit()) {
            ACAuditReportBadDelete(pointer, caller);
            ACAuditReportOwnership(pointer);
            char line[256];
            snprintf(line, sizeof(line),
                     "  GUARD_DROP 第 %d 次：已吞掉这次非法 %s，未转发给 libmalloc（进程继续）",
                     acDroppedDeletes, kind);
            ACAuditWrite(line);
        }
        return 1;
    }

    if (!acSlots || !ACAuditEnabled()) return 0;
    ACAuditSlot slot = {0};
    if (ACAuditConsume(pointer, &slot)) {
        ACAuditRememberFree(pointer, &slot, caller);
        if (acTrace) ACAuditTraceDelete(pointer, kind, caller, &slot);
        return 0;
    }
    // 未命中有两种：记录表被启动期海量分配打满（1M 槽不够用，malloc_size 仍 > 0），
    // 以及指针根本不是一个活着的 malloc 块（malloc_size == 0）。只有后者是真问题，
    // 且它已经被上面的 GUARD 吞掉；这里不再重复记录，避免日志里出现两份同一现场。
    return 0;
}

static void *ACAuditNew(size_t size) {
    void *pointer = ::operator new(size);
    if (pointer && ACAuditEnabled()) ACAuditRecord(pointer, size, __builtin_return_address(0));
    return pointer;
}

static void *ACAuditNewArray(size_t size) {
    void *pointer = ::operator new[](size);
    if (pointer && ACAuditEnabled()) ACAuditRecord(pointer, size, __builtin_return_address(0));
    return pointer;
}

static void ACAuditDelete(void *pointer) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete")) return;
    ::operator delete(pointer);
}

static void ACAuditDeleteArray(void *pointer) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete[]")) return;
    ::operator delete[](pointer);
}


// 只拦四个基础 operator 会产生大量假阳性：系统库经常用 nothrow / 对齐 / 带尺寸的
// 变体分配，再用普通 delete 释放（或反过来）。这些变体必须一起拦，否则审计日志
// 全是 CoreEmoji/libprotobuf 的噪音，真正的 scimitar 记录会被淹没。
static void *ACAuditNewNoThrow(size_t size, const std::nothrow_t &tag) {
    void *pointer = ::operator new(size, tag);
    if (pointer && ACAuditEnabled()) ACAuditRecord(pointer, size, __builtin_return_address(0));
    return pointer;
}

static void *ACAuditNewArrayNoThrow(size_t size, const std::nothrow_t &tag) {
    void *pointer = ::operator new[](size, tag);
    if (pointer && ACAuditEnabled()) ACAuditRecord(pointer, size, __builtin_return_address(0));
    return pointer;
}

static void *ACAuditNewAligned(size_t size, std::align_val_t align) {
    void *pointer = ::operator new(size, align);
    if (pointer && ACAuditEnabled()) ACAuditRecord(pointer, size, __builtin_return_address(0));
    return pointer;
}

static void *ACAuditNewArrayAligned(size_t size, std::align_val_t align) {
    void *pointer = ::operator new[](size, align);
    if (pointer && ACAuditEnabled()) ACAuditRecord(pointer, size, __builtin_return_address(0));
    return pointer;
}

static void ACAuditDeleteNoThrow(void *pointer, const std::nothrow_t &tag) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete(nothrow)")) return;
    ::operator delete(pointer, tag);
}

static void ACAuditDeleteArrayNoThrow(void *pointer, const std::nothrow_t &tag) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete[](nothrow)")) return;
    ::operator delete[](pointer, tag);
}

static void ACAuditDeleteAligned(void *pointer, std::align_val_t align) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete(aligned)")) return;
    ::operator delete(pointer, align);
}

static void ACAuditDeleteArrayAligned(void *pointer, std::align_val_t align) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete[](aligned)")) return;
    ::operator delete[](pointer, align);
}

static void ACAuditDeleteSized(void *pointer, size_t size) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete(sized)")) return;
    ::operator delete(pointer, size);
}

static void ACAuditDeleteArraySized(void *pointer, size_t size) {
    if (ACAuditCheckDelete(pointer, __builtin_return_address(0), "delete[](sized)")) return;
    ::operator delete[](pointer, size);
}

struct ACInterposePair { const void *replacement; const void *replacee; };
__attribute__((used, section("__DATA,__interpose")))
static const struct ACInterposePair acAllocInterposers[] = {
    { (const void *)ACAuditNew,        (const void *)static_cast<void *( *)(size_t)>(&::operator new) },
    { (const void *)ACAuditNewArray,   (const void *)static_cast<void *( *)(size_t)>(&::operator new[]) },
    { (const void *)ACAuditDelete,     (const void *)static_cast<void ( *)(void *)>(&::operator delete) },
    { (const void *)ACAuditDeleteArray,(const void *)static_cast<void ( *)(void *)>(&::operator delete[]) },
    { (const void *)ACAuditNewNoThrow,        (const void *)static_cast<void *( *)(size_t, const std::nothrow_t &)>(&::operator new) },
    { (const void *)ACAuditNewArrayNoThrow,   (const void *)static_cast<void *( *)(size_t, const std::nothrow_t &)>(&::operator new[]) },
    { (const void *)ACAuditDeleteNoThrow,     (const void *)static_cast<void ( *)(void *, const std::nothrow_t &)>(&::operator delete) },
    { (const void *)ACAuditDeleteArrayNoThrow,(const void *)static_cast<void ( *)(void *, const std::nothrow_t &)>(&::operator delete[]) },
    { (const void *)ACAuditNewAligned,        (const void *)static_cast<void *( *)(size_t, std::align_val_t)>(&::operator new) },
    { (const void *)ACAuditNewArrayAligned,   (const void *)static_cast<void *( *)(size_t, std::align_val_t)>(&::operator new[]) },
    { (const void *)ACAuditDeleteAligned,     (const void *)static_cast<void ( *)(void *, std::align_val_t)>(&::operator delete) },
    { (const void *)ACAuditDeleteArrayAligned,(const void *)static_cast<void ( *)(void *, std::align_val_t)>(&::operator delete[]) },
    { (const void *)ACAuditDeleteSized,       (const void *)static_cast<void ( *)(void *, size_t)>(&::operator delete) },
    { (const void *)ACAuditDeleteArraySized,  (const void *)static_cast<void ( *)(void *, size_t)>(&::operator delete[]) },
};

// ---------------------------------------------------------------------------
// 文件打开追踪（AC_TRACE_OPEN=1）：USHttpEngine 的初始化链会加载一个配置 blob，
// 打开失败后引擎把 NULL 当数据用、在反序列化 VM 里踩空。要知道它想开哪个文件，
// 最直接的办法就是把 scimitar 发起的每一次 open/fopen（连同结果）记进 guest-load.log。
// 只记 scimitar 的调用（dladdr 判定调用方），系统框架的文件操作不记，避免刷屏。
// ---------------------------------------------------------------------------

extern "C" {
int open(const char *, int, ...);
FILE *fopen(const char *, const char *);
}

static int acTraceOpenEnabled = -1;
static int acTraceOpenLines = 0;
static int acRedirectLines = 0;
static __thread int acTraceOpenBusy;

static int ACTraceOpenWanted(void *caller) {
    if (acTraceOpenEnabled < 0)
        acTraceOpenEnabled = getenv("AC_TRACE_OPEN") ? 1 : 0;
    if (!acTraceOpenEnabled || acTraceOpenBusy) return 0;
    if (acTraceOpenLines >= 3000) return 0;
    Dl_info info;
    if (!dladdr(caller, &info) || !info.dli_fname) return 0;
    return strstr(info.dli_fname, "scimitar") != NULL;
}

static void ACTraceOpenLog(const char *kind, const char *path, long result,
                           int errorCode, void *caller) {
    acTraceOpenBusy = 1;
    static int logFD = -1;
    if (logFD < 0) {
        const char *home = getenv("HOME");
        if (!home) { acTraceOpenBusy = 0; return; }
        char logPath[1024];
        snprintf(logPath, sizeof(logPath), "%s/Documents/guest-load.log", home);
        logFD = open(logPath, O_CREAT | O_APPEND | O_WRONLY, 0600);
        if (logFD < 0) { acTraceOpenBusy = 0; return; }
    }
    Dl_info info;
    char site[192] = "?";
    if (dladdr(caller, &info) && info.dli_fname)
        snprintf(site, sizeof(site), "scimitar+0x%llx",
                 (unsigned long long)((uintptr_t)caller - (uintptr_t)info.dli_fbase));
    char line[1200];
    int length = snprintf(line, sizeof(line),
                          "TRACE_OPEN %s %s -> %ld errno=%d @%s\n",
                          kind, path ? path : "(null)", result, errorCode, site);
    if (length > 0) write(logFD, line, (size_t)length);
    acTraceOpenLines++;
    acTraceOpenBusy = 0;
}

/// 重定向日志：不看调用方、不受 AC_TRACE_OPEN 限制——路径重定向本身就是
/// 「宿主替游戏完成路径翻译」，必须始终可见（前 64 条）。
static void ACRedirectLog(const char *from, const char *to) {
    if (acRedirectLines >= 64) return;
    acRedirectLines++;
    acTraceOpenBusy = 1;
    static int logFD = -1;
    if (logFD < 0) {
        const char *home = getenv("HOME");
        if (!home) { acTraceOpenBusy = 0; return; }
        char logPath[1024];
        snprintf(logPath, sizeof(logPath), "%s/Documents/guest-load.log", home);
        logFD = open(logPath, O_CREAT | O_APPEND | O_WRONLY, 0600);
        if (logFD < 0) { acTraceOpenBusy = 0; return; }
    }
    char line[2048];
    int length = snprintf(line, sizeof(line), "OPEN_REDIRECT %s\n  -> %s\n", from, to);
    if (length > 0) write(logFD, line, (size_t)length);
    acTraceOpenBusy = 0;
}

/// macOS 的 app bundle 是 <bundle>/Contents/Resources/，iOS 没有 Contents 层、
/// bundle 只读。游戏按 macOS 布局拼出的资源路径在 iOS 容器里必然 ENOENT。
/// 174GB 的资源（.forge/ShaderData.bin/…）在容器的 Documents/ACShadows/ 下，
/// 打不开 bundle 路径时改写成容器路径重试一次。
static int ACBuildRedirect(char *buffer, size_t capacity, const char *path) {
    static const char marker[] = "/ACShadows.app/Contents/Resources/";
    const char *hit = path ? strstr(path, marker) : NULL;
    if (!hit) return 0;
    const char *home = getenv("HOME");
    if (!home) return 0;
    const char *rest = hit + sizeof(marker) - 1;
    int length = snprintf(buffer, capacity, "%s/Documents/ACShadows/%s", home, rest);
    return length > 0 && (size_t)length < capacity;
}

extern "C" int ac_open(const char *path, int oflag, mode_t mode);
extern "C" int ac_open(const char *path, int oflag, mode_t mode) {
    void *caller = __builtin_return_address(0);
    int trace = ACTraceOpenWanted(caller);
    int result = open(path, oflag, mode);   // 无 O_CREAT 时 mode 被忽略，多传无害
    if (result < 0 && path && errno == ENOENT) {
        char redirected[2048];
        if (ACBuildRedirect(redirected, sizeof(redirected), path)) {
            int retried = open(redirected, oflag, mode);
            if (retried >= 0) {
                ACRedirectLog(path, redirected);
                return retried;
            }
        }
    }
    if (trace) ACTraceOpenLog("open", path, result, result >= 0 ? 0 : errno, caller);
    return result;
}

extern "C" FILE *ac_fopen(const char *path, const char *mode);
extern "C" FILE *ac_fopen(const char *path, const char *mode) {
    void *caller = __builtin_return_address(0);
    int trace = ACTraceOpenWanted(caller);
    FILE *result = fopen(path, mode);
    if (!result && path && errno == ENOENT) {
        char redirected[2048];
        if (ACBuildRedirect(redirected, sizeof(redirected), path)) {
            FILE *retried = fopen(redirected, mode);
            if (retried) {
                ACRedirectLog(path, redirected);
                return retried;
            }
        }
    }
    if (trace) ACTraceOpenLog("fopen", path, result ? 1 : -1,
                              result ? 0 : errno, caller);
    return result;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct ACInterposePair acFileInterposers[] = {
    { (const void *)ac_open,  (const void *)open },
    { (const void *)ac_fopen, (const void *)fopen },
};

// ---------------------------------------------------------------------------
// 假 CPU/机型（AC_FAKE_CPU=1）：forge 反序列化 walk 确定性差 3 字节，同代码
// 同数据在 Mac 上正常——差异只能来自运行环境。两个候选：
//  1) 解压器按 hw.optional.* 选 SIMD 路径（Mac 与 iPad 芯片特性集合不同）；
//  2) macOS 构建按 hw.model（"iPad17,2" vs "Mac15,x"）走了非 Mac 分支。
// 这里把可选特性全部报告为“不支持”（保留 neon/floatingpoint 基线），
// 并把 hw.model 伪装成 Mac 机型，观察 desync 是否消失。
// ---------------------------------------------------------------------------

extern "C" {
int sysctlbyname(const char *, void *, size_t *, void *, size_t);
}

static int acFakeCpuEnabled = -1;

extern "C" int ac_sysctlbyname(const char *name, void *oldp, size_t *oldlenp,
                               void *newp, size_t newlen);
extern "C" int ac_sysctlbyname(const char *name, void *oldp, size_t *oldlenp,
                               void *newp, size_t newlen) {
    if (acFakeCpuEnabled < 0)
        acFakeCpuEnabled = getenv("AC_FAKE_CPU") ? 1 : 0;
    int result = sysctlbyname(name, oldp, oldlenp, newp, newlen);
    if (!acFakeCpuEnabled || result != 0 || !name) return result;
    if (strcmp(name, "hw.model") == 0) {
        static const char model[] = "Mac15,41";
        if (!oldp) {
            if (oldlenp) *oldlenp = sizeof(model);
            return 0;
        }
        if (oldlenp && *oldlenp > 0) {
            size_t limit = *oldlenp < sizeof(model) ? *oldlenp : sizeof(model);
            memcpy(oldp, model, limit);
            *oldlenp = limit;
            return 0;
        }
        return result;
    }
    if (strncmp(name, "hw.optional.", 12) != 0) return result;
    if (strcmp(name, "hw.optional.floatingpoint") == 0
        || strcmp(name, "hw.optional.neon") == 0) return result;
    // 其余可选特性一律报告“不支持”，逼库回落到最保守的路径。
    if (oldp && oldlenp && *oldlenp >= sizeof(int)) {
        *(int *)oldp = 0;
        *oldlenp = sizeof(int);
        return 0;
    }
    if (!oldp && oldlenp) {
        *oldlenp = sizeof(int);
        return 0;
    }
    return result;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct ACInterposePair acSysctlInterposers[] = {
    { (const void *)ac_sysctlbyname, (const void *)sysctlbyname },
};
