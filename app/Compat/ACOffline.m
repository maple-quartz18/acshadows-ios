// ACOffline.m —— iOS 侧离线网络伪造（移植自 mac/inject 的已验证语义）
//
// 为什么不用 __interpose：宿主主可执行文件的 interpose 表对后 dlopen 的 scimitar.dylib
// 无效（见 ACAllocAudit.mm 开头的实测注释）。iOS 也没有 DYLD_INSERT_LIBRARIES。
// 所以这里用 fishhook 式做法：MacCompat 作为 scimitar.dylib 的依赖先初始化，
// 在 constructor 里把 scimitar 镜像的符号指针直接改写到本文件的实现。
//
// 语义与 Mac 侧 ac_inject.m 完全一致（那边已在真机验证过）：
//   connect                → 回环(127/8、::1)放行；AF_UNIX 放行；其余 errno=ECONNREFUSED 返回 -1
//   SCNetworkReachabilityGetFlags → flags=0（不可达）
//   nw_path_get_status     → nw_path_status_unsatisfied
//
// 开关：环境变量 AC_OFFLINE=1。未设置时**完全不动**（不替换任何指针），避免误伤在线路径。

#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <stdint.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <netinet/in.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <mach/vm_param.h>
#include <Network/Network.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <libkern/OSCacheControl.h>

// ---------------- 原实现 ----------------

typedef int (*ACConnectFn)(int, const struct sockaddr *, socklen_t);
typedef Boolean (*ACReachFn)(SCNetworkReachabilityRef, SCNetworkReachabilityFlags *);
typedef nw_path_status_t (*ACNWStatusFn)(nw_path_t);

static ACConnectFn sRealConnect;
static ACReachFn sRealReach;
static ACNWStatusFn sRealNWStatus;
static int sOffline;
static int sLogged[8];

static void ACOfflineLogOnce(int slot, const char *message)
{
    if (slot >= 0 && slot < 8 && !sLogged[slot]) {
        sLogged[slot] = 1;
        NSLog(@"[ACOffline] %s", message);
    }
}

/// 回环与本地地址不拦：游戏的本地 IPC / 埋点不该被离线开关影响
static int ACIsLoopback(const struct sockaddr *sa)
{
    if (!sa)
        return 1;
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *in4 = (const struct sockaddr_in *)sa;
        uint32_t host = ntohl(in4->sin_addr.s_addr);
        return (host >> 24) == 127;
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)sa;
        static const uint8_t kLoopback[16] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
        return memcmp(&in6->sin6_addr, kLoopback, 16) == 0;
    }
    return 0;
}

// ---------------- 替换实现 ----------------

// syscall(SYS_connect) 是 dlsym 失败时的兜底：直接用系统调用绕开被改写的符号，
// 否则会递归回本函数。syscall 在 iOS 上被标记废弃，但这里是唯一不依赖符号的路径。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static int ACHookedConnect(int fd, const struct sockaddr *sa, socklen_t len)
{
    // AF_UNIX / 其它族交给原函数
    if (sa && sa->sa_family != AF_INET && sa->sa_family != AF_INET6)
        return sRealConnect ? sRealConnect(fd, sa, len) : (int)syscall(SYS_connect, fd, sa, len);

    if (sOffline && !ACIsLoopback(sa)) {
        ACOfflineLogOnce(0, "拦截 connect（离线模式）");
        errno = ECONNREFUSED;
        return -1;
    }
    if (sRealConnect)
        return sRealConnect(fd, sa, len);
    return (int)syscall(SYS_connect, fd, sa, len);
}

#pragma clang diagnostic pop

static Boolean ACHookedReachabilityGetFlags(SCNetworkReachabilityRef target,
                                           SCNetworkReachabilityFlags *flags)
{
    if (sOffline) {
        ACOfflineLogOnce(1, "SCNetworkReachabilityGetFlags → 不可达");
        if (flags)
            *flags = 0;
        return true;
    }
    return sRealReach ? sRealReach(target, flags) : false;
}

static nw_path_status_t ACHookedNWPathStatus(nw_path_t path)
{
    if (sOffline) {
        ACOfflineLogOnce(2, "nw_path_get_status → unsatisfied");
        return nw_path_status_unsatisfied;
    }
    return sRealNWStatus ? sRealNWStatus(path) : nw_path_status_unsatisfied;
}

// ---------------- fishhook：改写指定镜像的符号指针 ----------------

#define AC_MAX_SYMBOLS 3

typedef struct {
    const char *name;
    void *replacement;
} ACMapEntry;

static const ACMapEntry *ACFindEntry(const char *symbol)
{
    static const ACMapEntry kMap[AC_MAX_SYMBOLS] = {
        {"_connect", (void *)ACHookedConnect},
        {"_SCNetworkReachabilityGetFlags", (void *)ACHookedReachabilityGetFlags},
        {"_nw_path_get_status", (void *)ACHookedNWPathStatus},
    };
    for (int i = 0; i < AC_MAX_SYMBOLS; i++)
        if (strcmp(kMap[i].name, symbol) == 0)
            return &kMap[i];
    return NULL;
}

/// 让包含 addr 的页可写；返回页首地址与页长，失败返回 NULL
static void *ACMakeWritable(const void *addr, size_t *outLen)
{
    long pageSize = sysconf(_SC_PAGESIZE);
    uintptr_t page = (uintptr_t)addr & ~(uintptr_t)(pageSize - 1);
    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)page, (vm_size_t)pageSize, false,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS)
        return NULL;
    if (outLen)
        *outLen = (size_t)pageSize;
    return (void *)page;
}

static void ACRebindImage(const struct mach_header_64 *header, intptr_t slide)
{
    if (!header || header->magic != MH_MAGIC_64)
        return;

    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const struct segment_command_64 *linkedit = NULL;

    const uint8_t *cursor = (const uint8_t *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const struct load_command *)cursor;
        if (cmd->cmd == LC_SYMTAB)
            symtab = (const struct symtab_command *)cmd;
        else if (cmd->cmd == LC_DYSYMTAB)
            dysymtab = (const struct dysymtab_command *)cmd;
        else if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strcmp(seg->segname, SEG_LINKEDIT) == 0)
                linkedit = seg;
        }
        cursor += cmd->cmdsize;
    }
    if (!symtab || !dysymtab || !linkedit)
        return;

    const intptr_t linkeditBase = slide + (intptr_t)linkedit->vmaddr - (intptr_t)linkedit->fileoff;
    const struct nlist_64 *symbols = (const struct nlist_64 *)(linkeditBase + symtab->symoff);
    const char *strings = (const char *)(linkeditBase + symtab->stroff);
    const uint32_t *indirect = (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);

    int rebound = 0;
    cursor = (const uint8_t *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const struct load_command *)cursor;
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            const struct section_64 *sections =
                (const struct section_64 *)((const uint8_t *)seg + sizeof(*seg));
            for (uint32_t s = 0; s < seg->nsects; s++) {
                const struct section_64 *sec = &sections[s];
                // 只处理符号指针表：lazy（延迟绑定）与 non-lazy（已绑定）
                if (strcmp(sec->sectname, "__la_symbol_ptr") != 0 &&
                    strcmp(sec->sectname, "__nl_symbol_ptr") != 0)
                    continue;
                uint32_t count = sec->size / sizeof(void *);
                void **slots = (void **)(slide + (intptr_t)sec->addr);
                for (uint32_t k = 0; k < count; k++) {
                    uint32_t symIndex = indirect[sec->reserved1 + k];
                    if (symIndex == INDIRECT_SYMBOL_LOCAL || symIndex == INDIRECT_SYMBOL_ABS)
                        continue;
                    const char *name = strings + symbols[symIndex].n_un.n_strx;
                    const ACMapEntry *entry = ACFindEntry(name);
                    if (!entry)
                        continue;
                    size_t pageLen = 0;
                    if (ACMakeWritable((const void *)&slots[k], &pageLen)) {
                        slots[k] = entry->replacement;
                        sys_icache_invalidate(&slots[k], sizeof(void *));
                        rebound++;
                    }
                }
            }
        }
        cursor += cmd->cmdsize;
    }
    if (rebound > 0)
        NSLog(@"[ACOffline] scimitar 镜像已改写 %d 个符号指针", rebound);
}

__attribute__((constructor)) static void ACOfflineInit(void)
{
    const char *flag = getenv("AC_OFFLINE");
    sOffline = (flag && flag[0] == '1');
    if (!sOffline) {
        NSLog(@"[ACOffline] AC_OFFLINE!=1，保持在线行为（不替换任何符号）");
        return;
    }

    // 真实实现：用 RTLD_DEFAULT（不是 RTLD_NEXT——iOS 上 RTLD_NEXT 在自身镜像里会解析回自己）
    sRealConnect = (ACConnectFn)dlsym(RTLD_DEFAULT, "connect");
    sRealReach = (ACReachFn)dlsym(RTLD_DEFAULT, "SCNetworkReachabilityGetFlags");
    sRealNWStatus = (ACNWStatusFn)dlsym(RTLD_DEFAULT, "nw_path_get_status");

    uint32_t count = _dyld_image_count();
    int hit = 0;
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "scimitar"))
            continue;
        const struct mach_header *header = _dyld_get_image_header(i);
        ACRebindImage((const struct mach_header_64 *)header, _dyld_get_image_vmaddr_slide(i));
        hit++;
    }
    if (!hit)
        NSLog(@"[ACOffline] 未找到 scimitar 镜像（加载顺序变了？），离线拦截未生效");
}
