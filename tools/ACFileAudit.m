// 文件访问审计：游戏 entry() 之后约 1 秒就崩在错误清理路径里，且不抛任何 ObjC 异常。
// 这类"初始化失败"最常见的原因是某个资源/表打不开，所以先把"它到底碰了哪些文件、
// 哪些打不开"记下来。
//
// 为什么放在 ACGap 而不是宿主 main.m：
// dyld 的 __interpose 只对"在插桩镜像之后装载的镜像"生效，而主可执行文件自己装载时
// 这套表还没被处理（实测最小程序验证：主镜像里的 interpose 完全不拦后加载的 dylib）。
// ACGap 是一个独立镜像，宿主先把它 dlopen 起来，后面再装 scimitar.dylib 时
// 它对 open/openat/fopen/access/stat 的绑定就会走这里。
//
// 只读不写：原样返回结果、原样保留 errno，绝不改变游戏看到的行为。
// 由 AC_LOG_FILES=1 开启，否则每个包装层只是转发。

// 只用 libc：这个 dylib 靠 DYLD_INSERT_LIBRARIES 注入。macCatalyst 进程要求
// 插入镜像的平台是 macOS，而带 Foundation 的 macOS 版会和进程里的 iOSSupport
// 版 Foundation 冲突（插入后进程直接静默退出）。所以这里不许碰 Foundation。
#include <dlfcn.h>
#include <stdio.h>
#include <sys/stat.h>
#include <stdarg.h>
#include <stdlib.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <errno.h>
#include <time.h>

typedef int (*ACOpenFn)(const char *, int, ...);
typedef int (*ACOpenAtFn)(int, const char *, int, ...);
typedef FILE *(*ACFopenFn)(const char *, const char *);
typedef int (*ACAccessFn)(const char *, int);
typedef int (*ACStatFn)(const char *, struct stat *);

static ACOpenFn real_open;
static ACOpenAtFn real_openat;
static ACFopenFn real_fopen;
static ACAccessFn real_access;
static ACStatFn real_stat;
static ACStatFn real_lstat;

static int auditFD = -2;            // -2 未初始化，-1 关闭
static int auditLines = 0;
static int auditSeen = 0;
static double auditStart = 0;
static char gameRoot[1024];
static __thread int auditBusy;      // 防递归

static double AuditNow(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1000.0 + now.tv_nsec / 1000000.0;
}

static void AuditWrite(const char *format, ...) {
    if (auditFD < 0) return;
    char line[1400];
    int offset = snprintf(line, sizeof(line) - 2, "[%8.1fms] ", AuditNow() - auditStart);
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(line + offset, sizeof(line) - offset - 1, format, arguments);
    va_end(arguments);
    size_t length = strlen(line);
    line[length++] = '\n';
    write(auditFD, line, length);
}

static void AuditOpen(void) {
    if (auditFD != -2) return;
    auditFD = -1;
    if (!getenv("AC_LOG_FILES")) return;
    const char *home = getenv("HOME");
    if (!home) return;
    char path[1200];
    snprintf(path, sizeof(path), "%s/Documents/guest-file-audit.log", home);
    auditFD = real_open(path, O_CREAT | O_TRUNC | O_WRONLY, 0600);
    const char *root = getenv("AC_GAME_ROOT");
    snprintf(gameRoot, sizeof(gameRoot), "%s", root ?: "");
    auditStart = AuditNow();
    AuditWrite("FILE_AUDIT 开始 root=%s", gameRoot[0] ? gameRoot : "(未设置)");
}

/// 失败一律记（主线证据）；成功只记落在游戏资源目录里的（看它读到了什么）。
static int AuditWanted(const char *path, int failed) {
    if (getenv("AC_LOG_ALL")) return 1;   // 排查用：把这条通路上的所有调用都落下来
    if (failed) return 1;
    if (!path) return 0;
    if (gameRoot[0] && strstr(path, gameRoot)) return 1;
    if (strstr(path, ".app/Contents") || strstr(path, "Documents/ACShadows")) return 1;
    return 0;
}

static void AuditNote(const char *operation, const char *path, int result) {
    AuditOpen();
    if (auditFD < 0 || auditBusy) return;
    if (!auditSeen) {
        auditSeen = 1;
        AuditWrite("HOOK 首次命中 %s %s", operation, path ?: "(null)");
    }
    if (auditLines > 6000) return;
    int failed = result < 0;
    if (strcmp(operation, "ACCESS") == 0) failed = (result != 0);
    if (!AuditWanted(path, failed)) return;
    auditBusy = 1;
    int saved = errno;
    auditLines++;
    if (failed) {
        AuditWrite("%s FAIL errno=%d(%s) %s", operation, saved, strerror(saved), path ?: "(null)");
    } else {
        AuditWrite("%s ok %s", operation, path ?: "(null)");
    }
    errno = saved;
    auditBusy = 0;
}

static int HookOpen(const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list arguments;
        va_start(arguments, flags);
        mode = (mode_t)va_arg(arguments, int);
        va_end(arguments);
    }
    int result = real_open(path, flags, mode);
    AuditNote("OPEN", path, result);
    return result;
}

static int HookOpenAt(int dirfd, const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list arguments;
        va_start(arguments, flags);
        mode = (mode_t)va_arg(arguments, int);
        va_end(arguments);
    }
    int result = real_openat(dirfd, path, flags, mode);
    AuditNote("OPENAT", path, result);
    return result;
}

static FILE *HookFopen(const char *path, const char *mode) {
    FILE *result = real_fopen(path, mode);
    AuditNote("FOPEN", path, result ? 0 : -1);
    return result;
}

static int HookAccess(const char *path, int amode) {
    int result = real_access(path, amode);
    AuditNote("ACCESS", path, result);
    return result;
}

static int HookStat(const char *path, struct stat *info) {
    int result = real_stat(path, info);
    AuditNote("STAT", path, result);
    return result;
}

static int HookLstat(const char *path, struct stat *info) {
    int result = real_lstat(path, info);
    AuditNote("LSTAT", path, result);
    return result;
}

struct InterposeEntry { const void *replacement; const void *replacee; };
__attribute__((used, section("__DATA,__interpose")))
static const struct InterposeEntry interposers[] = {
    { (const void *)HookOpen,    (const void *)open },
    { (const void *)HookOpenAt,  (const void *)openat },
    { (const void *)HookFopen,   (const void *)fopen },
    { (const void *)HookAccess,  (const void *)access },
    { (const void *)HookStat,    (const void *)stat },
    { (const void *)HookLstat,   (const void *)lstat },
};

/// 原函数指针必须在任何包装层被调用前进位：本镜像的 constructor 早于后续镜像的初始化。
__attribute__((constructor)) static void ResolveOriginals(void) {
    real_open = (ACOpenFn)dlsym(RTLD_NEXT, "open");
    real_openat = (ACOpenAtFn)dlsym(RTLD_NEXT, "openat");
    real_fopen = (ACFopenFn)dlsym(RTLD_NEXT, "fopen");
    real_access = (ACAccessFn)dlsym(RTLD_NEXT, "access");
    real_stat = (ACStatFn)dlsym(RTLD_NEXT, "stat");
    real_lstat = (ACStatFn)dlsym(RTLD_NEXT, "lstat");
}
