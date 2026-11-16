// ac_inject.m — AC Shadows 注入层（关闭 HiDPI + 管线归档 + 量测）
//
// 环境变量：
//   AC_PROFILE=0        关闭 [AC] 日志（默认开）
//   AC_FORCE_SCALE=1    关闭 HiDPI（默认）：drawable 按 1x 渲染，性能优先；=0 保持 HiDPI
//   AC_RENDER_SCALE=x   内部渲染比例（默认 1.0）。0.75 → 像素量 56%，显存/带宽同比降；画面略软
//   AC_PIPELINE_CACHE=0 关闭管线二元归档缓存（默认开）
//   AC_FG=1             预留：帧生成（本阶段只打日志，未实现）
//   AC_CURSOR_GUARD=0   关闭失焦鼠标保护（默认开：失焦后不放光标归位/锁鼠标/隐藏）
//   AC_TRACE_TRIGGER=1  对 0x101ab1348（BenchmarkStart 触发函数）做 inline hook，只读打点
//   AC_TRACE_LOADER=1   对 0x10a09daac（benchmark.dat 加载函数）做 inline hook，打印 backtrace
//   AC_TRACE_FILE=1     拦截 open/openat/fopen，凡是路径含 "benchmark" 就打印路径 + 调用栈
//   AC_PROBE_ACTION=1   只读探针：20 s 后用 action manager 查 0x9FDD3F6D 并 dump 节点
//   AC_BENCH=1          预留：自动请求跑分（实际路径未命中，勿用）

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <libkern/OSCacheControl.h>
#import <sys/mman.h>
#include <sys/syscall.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <Network/Network.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <execinfo.h>
#include <unistd.h>
#include <pthread.h>
#include <sys/uio.h>
#include <sys/syscall.h>
#include <sys/stat.h>

static int gProfile = 1;
static int gForceScale = 1;
static double gRenderScale = 1.0;   // 1.0=点对点（关 HiDPI 后）；<1 降内部渲染分辨率
static int gPipelineCache = 1;
static int gFG = 0;

static id<MTLDevice> gDev = nil;
static id<MTLBinaryArchive> gArchive = nil;
static int gArchiveAdds = 0;
static int gArchiveErrLogged = 0;

// K0 指纹去重状态（定义在归档段之后，此处先声明供统计与落盘使用）
static int gKeyCount = 0;
static int gKeysSkips = 0;
static int gKeysDirty = 0;
static int gArchiveDirty = 0;
static int gArchiveTimerOn = 0;
static void ac_keys_load(void);
static void ac_keys_save(void);

// ---------------- S0：预热基线统计（只观测，不改管线行为） ----------------
// 输出：stderr 的 WARMSTATS 行 + ~/Library/Caches/ac-inject/warmstats-<时间>.txt
// 判据：冷启动（archive=new）与热启动（archive=loaded）的创建数/耗时中位数。

enum {
    ACPipeRender = 0,
    ACPipeCompute,
    ACPipeMesh,
    ACPipeComputeFunc,
    ACPipeRenderOpt,
    ACPipeComputeFuncOpt,
    ACPipeRenderTile,
    ACPipeVariants
};

static const char *kACPipeNames[ACPipeVariants] = {
    "render(descriptor)", "compute(descriptor)", "render(mesh)", "compute(function)",
    "render(options:reflection:)", "compute(function:options:reflection:)",
    "render(tile:options:reflection:)"
};

typedef struct {
    int count;
    long long sum_us;
    long long max_us;
    int lt1ms, lt5ms, lt20ms, ge20ms;
} ACPipeStat;

static ACPipeStat gPipeStats[ACPipeVariants];
static unsigned int *gPipeDurUs = NULL;
static int gPipeDurCap = 0;
static int gPipeDurLen = 0;
static int gWarmStatsOverflow = 0;
static int gArchiveAddFail = 0;
static int gAsyncRenderCount = 0;
static int gAsyncComputeCount = 0;
static time_t gWarmStatsStartEpoch = 0;
static time_t gLastStatsDumpEpoch = 0;
static int gStatsDumpBusy = 0;
static const char *gArchiveMode = "disabled";

// S0-Lib：Metal 库来源观测（只计数/计时，完全透传，不改任何行为）
// 目的：判定引擎是运行时从源码编 AIR（newLibraryWithSource）还是加载预编译 metallib
//       （newLibraryWithData）。前者说明收益比预估大，后者说明它已做了构建时预编译。
typedef struct {
    int count;
    int fail;
    int mtlb;          // data 路径：前 4 字节为 "MTLB"（真 metallib 容器）的次数
    long long sum_us;
    long long max_us;
    long long payload; // source=累计 UTF-16 字符数；data=累计字节数
} ACLibStat;

static ACLibStat gLibSource;
static ACLibStat gLibData;
static int gLibOptLogged = 0;
static int gLibSourceLogCap = 20;
static int gLibDataLogCap = 20;

static void ac_log(const char *fmt, ...);

static void ac_warm_stats_dump(int complete);

// 分片载入观测（定义在归档实现处，dump 在前，故先声明）
static int gShardScanCount;
static int gShardLoadOk;
static int gShardLoadFail;
static double gShardLoadMs;
static long long gShardLoadBytes;
static char gShardLoadErr[192];
static int gShardRolled;                     // 本 session 切片次数（定义在归档实现处）

// ---- 指纹表 / K3 裁剪所需的提前声明（定义在归档段，dump 与 trim 都在其前使用）----
typedef struct {
    uint64_t k;
    uint32_t count;   // 被游戏请求过的次数（命中即 +1）
    int32_t shard;    // 写入时所在分片编号；旧格式迁移进来的是 -1
} ACKeyEnt;

static ACKeyEnt *gKeys;
static int gKeyCap;
static char gKeysPath[1024];
static int gEvictedShards;
static int gEvictedKeys;
static long long gTotalShardBytes;           // 全部分片字节数之和

static void ac_keys_insert(uint64_t k, int shard);
static int ac_keys_find(uint64_t k);
static void ac_archive_trim(long long budgetBytes);

// 按 10s 节流落盘（写在管线创建路径上，不依赖 GCD 定时器）
static void ac_stats_maybe_dump(void)
{
    time_t now = time(NULL);
    if (now - gLastStatsDumpEpoch < 10)
        return;
    if (__atomic_exchange_n(&gStatsDumpBusy, 1, __ATOMIC_SEQ_CST))
        return;
    gLastStatsDumpEpoch = now;
    ac_warm_stats_dump(0);
    __atomic_store_n(&gStatsDumpBusy, 0, __ATOMIC_SEQ_CST);
}

static void ac_pipe_note(int variant, long long dt_us)
{
    ac_stats_maybe_dump();
    ACPipeStat *s = &gPipeStats[variant];
    s->count++;
    s->sum_us += dt_us;
    if (dt_us > s->max_us)
        s->max_us = dt_us;
    if (dt_us < 1000)
        s->lt1ms++;
    else if (dt_us < 5000)
        s->lt5ms++;
    else if (dt_us < 20000)
        s->lt20ms++;
    else
        s->ge20ms++;
    if (gPipeDurLen < gPipeDurCap)
        gPipeDurUs[gPipeDurLen++] = (unsigned int)dt_us;
    else
        gWarmStatsOverflow++;
}

static int ac_u32_cmp(const void *a, const void *b)
{
    unsigned int x = *(const unsigned int *)a;
    unsigned int y = *(const unsigned int *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static void ac_stats_emit(FILE *a, FILE *b, const char *fmt, ...)
{
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    if (a)
        vfprintf(a, fmt, ap);
    if (b)
        vfprintf(b, fmt, ap2);
    va_end(ap2);
    va_end(ap);
}

static void ac_warm_stats_dump(int complete)
{
    int total = 0;
    long long total_us = 0;
    int lt1 = 0, lt5 = 0, lt20 = 0, ge20 = 0;
    unsigned int p50 = 0, p90 = 0, max_us = 0;

    for (int i = 0; i < ACPipeVariants; i++) {
        total += gPipeStats[i].count;
        total_us += gPipeStats[i].sum_us;
        lt1 += gPipeStats[i].lt1ms;
        lt5 += gPipeStats[i].lt5ms;
        lt20 += gPipeStats[i].lt20ms;
        ge20 += gPipeStats[i].ge20ms;
        if ((long long)gPipeStats[i].max_us > (long long)max_us)
            max_us = (unsigned int)gPipeStats[i].max_us;
    }

    if (gPipeDurLen > 0 && gPipeDurUs) {
        unsigned int *sorted = (unsigned int *)malloc(sizeof(unsigned int) * gPipeDurLen);
        if (sorted) {
            memcpy(sorted, gPipeDurUs, sizeof(unsigned int) * gPipeDurLen);
            qsort(sorted, gPipeDurLen, sizeof(unsigned int), ac_u32_cmp);
            p50 = sorted[gPipeDurLen / 2];
            p90 = sorted[(int)(gPipeDurLen * 0.9)];
            free(sorted);
        }
    }

    char path[512];
    const char *home = getenv("HOME");
    long long elapsed = gWarmStatsStartEpoch ? (long long)(time(NULL) - gWarmStatsStartEpoch) : 0;
    snprintf(path, sizeof path, "%s/Library/Caches/ac-inject/warmstats-%d.txt",
             home ? home : "/tmp", (int)getpid());
    FILE *f = fopen(path, "w");

    ac_stats_emit(stderr, f, "WARMSTATS elapsed=%llds final=%d archive=%s rolled=%d adds=%d add_fail=%d async_render=%d async_compute=%d\n",
                  elapsed, complete, gArchiveMode, gShardRolled, gArchiveAdds, gArchiveAddFail,
                  gAsyncRenderCount, gAsyncComputeCount);
    // 分片载入观测：archive=new 的真实原因看这一行（scan=目录里看到的片数，ok+fail 应等于 scan）
    ac_stats_emit(stderr, f,
                  "WARMSTATS shards scan=%d ok=%d fail=%d load_ms=%.0f bytes=%lld err=\"%s\"\n",
                  gShardScanCount, gShardLoadOk, gShardLoadFail, gShardLoadMs,
                  gShardLoadBytes, gShardLoadErr);
    // K3 裁剪观测：evicted_* 非 0 说明本 session 启动时按预算淘汰过
    ac_stats_emit(stderr, f,
                  "WARMSTATS trim evicted_shards=%d evicted_keys=%d archive_mb=%.1f\n",
                  gEvictedShards, gEvictedKeys, gTotalShardBytes / 1048576.0);
    for (int i = 0; i < ACPipeVariants; i++) {
        ACPipeStat *s = &gPipeStats[i];
        if (s->count == 0)
            continue;
        ac_stats_emit(stderr, f,
                      "WARMSTATS variant=%s count=%d avg_ms=%.2f max_ms=%.2f "
                      "lt1ms=%d lt5ms=%d lt20ms=%d ge20ms=%d\n",
                      kACPipeNames[i], s->count,
                      s->count ? (double)s->sum_us / s->count / 1000.0 : 0.0,
                      (double)s->max_us / 1000.0,
                      s->lt1ms, s->lt5ms, s->lt20ms, s->ge20ms);
    }
    ac_stats_emit(stderr, f,
                  "WARMSTATS total count=%d avg_ms=%.2f p50_ms=%.2f p90_ms=%.2f max_ms=%.2f "
                  "lt1ms=%d lt5ms=%d lt20ms=%d ge20ms=%d overflow=%d\n",
                  total,
                  total ? (double)total_us / total / 1000.0 : 0.0,
                  (double)p50 / 1000.0, (double)p90 / 1000.0, (double)max_us / 1000.0,
                  lt1, lt5, lt20, ge20, gWarmStatsOverflow);

    // 归档覆盖：capable = 会写归档的 4 个入口；unhooked = 只计时不写归档的 3 个入口
    int created_capable = gPipeStats[ACPipeRender].count + gPipeStats[ACPipeCompute].count
                        + gPipeStats[ACPipeMesh].count + gPipeStats[ACPipeComputeFunc].count;
    int unhooked = gPipeStats[ACPipeRenderOpt].count + gPipeStats[ACPipeComputeFuncOpt].count
                 + gPipeStats[ACPipeRenderTile].count;
    double coverage = created_capable ? (double)gArchiveAdds * 100.0 / (double)created_capable : 0.0;
    ac_stats_emit(stderr, f,
                  "WARMSTATS record created=%d capable=%d adds=%d add_fail=%d coverage=%.1f%% "
                  "skips=%d keys=%d unhooked=%d (render_opt=%d compute_func_opt=%d tile=%d) "
                  "async_render=%d async_compute=%d\n",
                  total, created_capable, gArchiveAdds, gArchiveAddFail, coverage,
                  gKeysSkips, gKeyCount, unhooked,
                  gPipeStats[ACPipeRenderOpt].count, gPipeStats[ACPipeComputeFuncOpt].count,
                  gPipeStats[ACPipeRenderTile].count, gAsyncRenderCount, gAsyncComputeCount);

    // 库来源判定：source=0 / data=N → 早已预编译库，我们只补 PSO 层；
    //             source=N        → 连 AIR 都在运行时编，收益比预估大
    {
        const char *verdict = "none";
        if (gLibSource.count && gLibData.count)
            verdict = "mixed";
        else if (gLibSource.count)
            verdict = "source-compiled";
        else if (gLibData.count)
            verdict = "precompiled-data";
        ac_stats_emit(stderr, f,
                      "WARMSTATS library verdict=%s source count=%d fail=%d avg_ms=%.2f "
                      "max_ms=%.2f chars=%lld | data count=%d fail=%d avg_ms=%.2f max_ms=%.2f "
                      "bytes=%lld mtlb=%d\n",
                      verdict,
                      gLibSource.count, gLibSource.fail,
                      gLibSource.count ? (double)gLibSource.sum_us / gLibSource.count / 1000.0 : 0.0,
                      (double)gLibSource.max_us / 1000.0, gLibSource.payload,
                      gLibData.count, gLibData.fail,
                      gLibData.count ? (double)gLibData.sum_us / gLibData.count / 1000.0 : 0.0,
                      (double)gLibData.max_us / 1000.0, gLibData.payload, gLibData.mtlb);
    }
    if (f) {
        fclose(f);
        ac_log("warmstats 写入 %s", path);
    }
}

static void ac_warm_stats_final(void)
{
    ac_warm_stats_dump(1);
}

static void ac_log(const char *fmt, ...)
{
    if (!gProfile)
        return;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    fprintf(stderr, "[AC] %02ld.%03ld ", ts.tv_sec % 60, ts.tv_nsec / 1000000);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
}

static long long now_us(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static int ac_env_on(const char *name, int dflt)
{
    const char *v = getenv(name);
    if (!v || !*v)
        return dflt;
    return strcmp(v, "0") != 0;
}

static void ac_hook_method(Class cls, BOOL isClassMethod, SEL sel, IMP replacement, IMP *outOrig)
{
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) {
        *outOrig = NULL;
        return;
    }
    *outOrig = method_getImplementation(m);
    method_setImplementation(m, replacement);
}

// ---------------- 管线二元归档（分片） ----------------
// 实测：新建 MTLBinaryArchive 内部 LMDB mapsize 约 48 MB，写满即 MDB_MAP_FULL，
// 且每个 archive 的 env 独立。故按 ~36 MB 软上限分片存放，所有分片一起绑定，
// 查找时驱动会遍历全部归档。

#define AC_SHARD_SOFT (40LL * 1024 * 1024)   // 实测空档约 44 MB 崩溃，留 4 MB 余量

static NSMutableArray *gAllArchives = nil;   // 全部分片（供 binaryArchives 绑定）
static NSMutableArray *gShardPaths = nil;    // 对应文件路径
static int gShardIndex = 0;                  // 当前写入分片
static int gNextShardIndex = 0;              // 下一个新建分片编号（避免覆盖已有文件）
static long long gShardSize = 0;             // 该分片最近一次成功序列化的字节数
static long long gShardNew = 0;              // 自上次落盘以来新增条数
static long long gBytesPerEntry = 0;         // 实测均值（字节/条），用于提前预判
static int gShardFailed = 0;                 // 当前分片序列化失败（真正写满）
static int gArchiveLoadedOnce = 0;           // 是否成功载入过既有分片（决定 archive 字段能不能是 "new"）
static int gLiveShardCount = 0;              // 已载入且仍存活的分片数
static int gMaxShardIdxLoaded = -1;          // 分片编号上界（keys 头部记录用）

// 每条约占字节的合理区间：低于 4 KB 说明 keys 缺失导致误算；上限放到 1 MB，
// 因为实测 ~151 KB/条是真实值（重型 render PSO 的 GPU 二进制本来就大），
// 之前的 64 KB 上限会把估算压死，导致切片判满偏晚。
static long long ac_per_clamp(long long per)
{
    if (per < 4 * 1024)
        return 4 * 1024;
    if (per > 1024 * 1024)
        return 1024 * 1024;
    return per;
}

// 用「全部分片总字节 / 全局 keys 条数」估每条占用，并做区间钳制
static void ac_per_recompute(void)
{
    if (gTotalShardBytes <= 0)
        return;
    long long n = gKeyCount > 0 ? gKeyCount : 1;
    gBytesPerEntry = ac_per_clamp(gTotalShardBytes / n);
}

// 载入观测：分片载入成功/失败计数 + 首条错误（archive=new 排查用）——定义见文件上方声明
static pthread_mutex_t gArchiveLock;
static int gArchiveLockInit = 0;

static void ac_archive_lock(void)
{
    if (!gArchiveLockInit) {
        pthread_mutexattr_t a;
        pthread_mutexattr_init(&a);
        pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&gArchiveLock, &a);
        pthread_mutexattr_destroy(&a);
        gArchiveLockInit = 1;
    }
    pthread_mutex_lock(&gArchiveLock);
}

static void ac_archive_unlock(void)
{
    if (gArchiveLockInit)
        pthread_mutex_unlock(&gArchiveLock);
}

static void ac_keys_reset(void);

static NSString *ac_archive_dir(void)
{
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/ac-inject"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return dir;
}

static NSString *ac_shard_path(int idx)
{
    return [ac_archive_dir() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"pipelines-%d.metallib", idx]];
}

static NSString *ac_archive_path(void)
{
    return ac_shard_path(gShardIndex);
}

static int ac_shard_index_of(NSString *name)
{
    if (![name hasPrefix:@"pipelines-"] || ![name hasSuffix:@".metallib"])
        return -1;
    NSString *mid = [name substringWithRange:NSMakeRange(10, name.length - 10 - 9)];
    return mid.intValue;
}

// 新建一个空分片并追加到绑定列表
static BOOL ac_shard_open_new(void)
{
    MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor alloc] init];
    NSError *err = nil;
    id<MTLBinaryArchive> ar = [gDev newBinaryArchiveWithDescriptor:d error:&err];
    if (!ar) {
        ac_log("分片新建失败: %s", err.localizedDescription.UTF8String ?: "?");
        return NO;
    }
    int idx = gNextShardIndex++;
    [gAllArchives addObject:ar];
    [gShardPaths addObject:ac_shard_path(idx)];
    gShardIndex = idx;
    gArchive = ar;
    // 状态上报要分两个维度：载入成功过就不再谎报 "new"（此前 rollover 会把 archive 覆写成 new，
    // 让"载入成功+切片"看起来像"载入失败"）；切片次数单独用 gShardRolled 记。
    if (gArchiveLoadedOnce) {
        gShardRolled++;
    } else {
        gArchiveMode = "new";
    }
    gLiveShardCount = (int)gAllArchives.count;
    gMaxShardIdxLoaded = idx;
    gShardSize = 0;
    gShardNew = 0;
    ac_log("归档分片: 使用 pipelines-%d（共 %d 片%s）", idx, (int)gAllArchives.count,
           gShardRolled ? "，本 session 已切片" : "");
    return YES;
}

// K3：按预算裁剪。AC_ARCHIVE_KEEP_MB>0 时，若全部分片字节超预算，
// 按「该分片内 keys 的累计命中次数」从低到高**整片**淘汰，并同步删掉对应 keys。
// 为什么整片而不是挑条目：MTLBinaryArchive 无法删条目，只能重建；
// 整片淘汰是注入层唯一能做的裁剪单位。
static void ac_archive_trim(long long budgetBytes)
{
    if (budgetBytes <= 0 || !gKeys || gTotalShardBytes <= budgetBytes)
        return;
    if (gMaxShardIdxLoaded < 0)
        return;

    int n = gMaxShardIdxLoaded + 1;
    long long *bytesPer = calloc((size_t)n, sizeof(long long));
    long long *weight = calloc((size_t)n, sizeof(long long));
    int *keysPer = calloc((size_t)n, sizeof(int));
    char *evict = calloc((size_t)n, sizeof(char));
    if (!bytesPer || !weight || !keysPer || !evict) {
        free(bytesPer); free(weight); free(keysPer); free(evict);
        return;
    }
    for (int i = 0; i < n; i++) {
        NSDictionary *st = [[NSFileManager defaultManager]
                            attributesOfItemAtPath:ac_shard_path(i) error:nil];
        bytesPer[i] = st ? (long long)[st fileSize] : 0;
    }
    for (int i = 0; i < gKeyCap; i++) {
        if (!gKeys[i].k)
            continue;
        int s = gKeys[i].shard;
        if (s < 0 || s >= n)
            continue;
        weight[s] += gKeys[i].count;   // 命中次数作为"值不值得留"的权重
        keysPer[s]++;
    }

    long long total = gTotalShardBytes;
    int evicted = 0;
    while (total > budgetBytes) {
        int pick = -1;
        for (int i = 0; i < n; i++) {
            if (evict[i] || bytesPer[i] <= 0)
                continue;
            if (pick < 0 || weight[i] < weight[pick] ||
                (weight[i] == weight[pick] && bytesPer[i] > bytesPer[pick]))
                pick = i;
        }
        if (pick < 0)
            break;
        evict[pick] = 1;
        total -= bytesPer[pick];
        evicted++;
        ac_log("K3 淘汰分片 pipelines-%d（%.1f MB / 权重 %lld / %d 条 keys）", pick,
               bytesPer[pick] / 1048576.0, weight[pick], keysPer[pick]);
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:ac_shard_path(pick) error:nil];
        NSString *legacy = [[ac_shard_path(pick) stringByDeletingPathExtension]
                            stringByAppendingString:@".keys"];
        [fm removeItemAtPath:legacy error:nil];
    }
    if (!evicted) {
        free(bytesPer); free(weight); free(keysPer); free(evict);
        return;
    }

    // 从绑定列表里摘掉被淘汰的分片（对象随数组移除而释放）
    for (NSInteger i = (NSInteger)gShardPaths.count - 1; i >= 0; i--) {
        int idx = ac_shard_index_of(gShardPaths[(NSUInteger)i]);
        if (idx >= 0 && idx < n && evict[idx]) {
            [gShardPaths removeObjectAtIndex:(NSUInteger)i];
            if (i < (NSInteger)gAllArchives.count)
                [gAllArchives removeObjectAtIndex:(NSUInteger)i];
        }
    }
    // 重建 keys 表：只保留未被淘汰分片的条目（shard<0 的来历不明，保守保留）
    ACKeyEnt *old = gKeys;
    int oldCap = gKeyCap;
    gKeys = (ACKeyEnt *)calloc((size_t)oldCap, sizeof(ACKeyEnt));
    if (gKeys) {
        gKeyCap = oldCap;
        gKeyCount = 0;
        for (int i = 0; i < oldCap; i++) {
            if (!old[i].k)
                continue;
            int s = old[i].shard;
            if (s >= 0 && s < n && evict[s]) {
                gEvictedKeys++;
                continue;
            }
            ac_keys_insert(old[i].k, s);
            int idx = ac_keys_find(old[i].k);
            if (idx >= 0)
                gKeys[idx].count = old[i].count;
        }
    } else {
        gKeys = old;   // 分配失败就保持原样，宁可不裁剪也不丢表
    }
    free(old);
    gTotalShardBytes = total;
    gLiveShardCount = (int)gAllArchives.count;
    gEvictedShards += evicted;
    gKeysDirty = 1;
    ac_log("K3 完成：淘汰 %d 片 / %d 条 keys，剩余 %.1f MB（预算 %.1f MB）", evicted,
           gEvictedKeys, total / 1048576.0, budgetBytes / 1048576.0);
    free(bytesPer); free(weight); free(keysPer); free(evict);
}

static void ac_archive_ensure(void)
{
    if (gArchive || !gPipelineCache || !gDev)
        return;

    if (!gAllArchives) {
        gAllArchives = [NSMutableArray array];
        gShardPaths = [NSMutableArray array];
    }

    // 扫描已有分片，按编号升序加载
    NSString *dir = ac_archive_dir();
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *n in files) {
        if (ac_shard_index_of(n) >= 0)
            [names addObject:n];
    }
    [names sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        int ia = ac_shard_index_of(a), ib = ac_shard_index_of(b);
        return ia < ib ? NSOrderedAscending : (ia > ib ? NSOrderedDescending : NSOrderedSame);
    }];

    int maxIdx = -1;
    gShardScanCount = (int)names.count;
    for (NSString *n in names) {
        NSString *p = [dir stringByAppendingPathComponent:n];
        MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor alloc] init];
        d.url = [NSURL fileURLWithPath:p];
        NSError *err = nil;
        NSDate *t0 = [NSDate date];
        id<MTLBinaryArchive> ar = [gDev newBinaryArchiveWithDescriptor:d error:&err];
        gShardLoadMs += -[t0 timeIntervalSinceNow] * 1000.0;
        if (!ar) {
            gShardLoadFail++;
            if (gShardLoadErr[0] == 0)
                snprintf(gShardLoadErr, sizeof gShardLoadErr, "%s: %s", n.UTF8String,
                         err.localizedDescription.UTF8String ?: "?");
            ac_log("分片载入失败 %s: %s", n.UTF8String,
                   err.localizedDescription.UTF8String ?: "?");
            continue;
        }
        gShardLoadOk++;
        NSDictionary *sti = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil];
        gShardLoadBytes += sti ? (long long)[sti fileSize] : 0;
        [gAllArchives addObject:ar];
        [gShardPaths addObject:p];
        int ix = ac_shard_index_of(n);
        if (ix > maxIdx)
            maxIdx = ix;
    }
    gNextShardIndex = maxIdx + 1;

    if (gAllArchives.count == 0) {
        if (!ac_shard_open_new()) {
            gArchiveMode = "create-failed";
            return;
        }
    } else {
        gShardIndex = maxIdx;   // 路径用文件编号，不是数组下标
        gArchive = [gAllArchives lastObject];
        gArchiveMode = "loaded";
        gArchiveLoadedOnce = 1;
        gLiveShardCount = (int)gAllArchives.count;
        gMaxShardIdxLoaded = maxIdx;
        // 全部分片字节数之和：per-entry 估算的分母必须是全局量，否则会被单片 keys 条数带偏
        gTotalShardBytes = 0;
        for (NSString *p in gShardPaths) {
            NSDictionary *sti = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil];
            gTotalShardBytes += sti ? (long long)[sti fileSize] : 0;
        }
        NSDictionary *st0 = [[NSFileManager defaultManager]
                             attributesOfItemAtPath:ac_archive_path() error:nil];
        gShardSize = st0 ? (long long)[st0 fileSize] : 0;
        gShardNew = 0;
        ac_log("归档载入: %d 片 / %lld MB，当前写入 pipelines-%d（%lld MB）",
               gLiveShardCount, gTotalShardBytes / (1024 * 1024), gShardIndex,
               gShardSize / (1024 * 1024));
    }
    ac_keys_load();
    // K3：超出预算就整片淘汰低价值分片（AC_ARCHIVE_KEEP_MB=0 时不裁剪）
    const char *keepMB = getenv("AC_ARCHIVE_KEEP_MB");
    long long budget = keepMB ? (long long)atoll(keepMB) : 0;
    if (budget > 0)
        ac_archive_trim(budget * 1024 * 1024);
    ac_per_recompute();
    ac_log("归档估算: 每条 %lld B（%d 条 / %lld MB）", gBytesPerEntry, gKeyCount,
           gTotalShardBytes / (1024 * 1024));
}

// 当前分片写满：切到下一片。keys 不重置——它是跨分片的全局集合，
// 一旦在切片时清空，已归档的 PSO 会被全部重加，预热直接归零。
static void ac_shard_advance(long long prevSize)
{
    ac_log("归档分片写满（%lld MB），切换下一片", prevSize / (1024 * 1024));
    ac_keys_save();            // 先把已确认的条目落盘，再换片
    if (!ac_shard_open_new())
        gArchiveMode = "create-failed";
}

static void ac_archive_save(void);

// 估算已接近上限或已写满时：先同步落盘，确认仍满再切；绝不丢内存里的条目
static void ac_shard_maybe_advance(void)
{
    if (!gArchive)
        return;
    ac_archive_lock();
    long long per = gBytesPerEntry > 0 ? gBytesPerEntry : 5000;
    long long est = gShardSize + gShardNew * per;
    if (est >= AC_SHARD_SOFT || gShardFailed) {
        ac_archive_save();
        if (gShardFailed || gShardSize >= AC_SHARD_SOFT) {
            gShardFailed = 0;
            ac_shard_advance(gShardSize);
        }
    }
    ac_archive_unlock();
}

static void ac_archive_save(void)
{
    if (!gArchive)
        return;
    ac_archive_lock();
    gArchiveDirty = 0;
    NSError *err = nil;
    NSString *path = ac_archive_path();
    if (![gArchive serializeToURL:[NSURL fileURLWithPath:path] error:&err]) {
        NSString *msg = err.localizedDescription ?: @"";
        if ([msg containsString:@"Nothing to serialize"]) {
            // 空档不是写满：不要切分片
            ac_archive_unlock();
            return;
        }
        if (!gArchiveErrLogged) {
            gArchiveErrLogged = 1;
            ac_log("归档写盘失败(分片 %d): %s", gShardIndex, msg.UTF8String);
        }
        gShardFailed = 1;   // 交给 maybe_advance 先保存判定后再切
        ac_archive_unlock();
        return;
    }
    NSDictionary *st = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    long long size = st ? (long long)[st fileSize] : 0;
    // per-entry 用**本 session 实测增量**（字节增量 / 新增条数）做 EWMA，
    // 不再拿总字节除 keys 条数反推——后者会被 keys 与条目数量不一致带偏。
    long long deltaBytes = size - gShardSize;
    long long deltaEntries = gShardNew;
    if (deltaEntries > 0 && deltaBytes > 0) {
        long long measured = deltaBytes / deltaEntries;
        if (measured >= 4096 && measured <= (1LL << 20))
            gBytesPerEntry = gBytesPerEntry > 0 ? (gBytesPerEntry * 7 + measured) / 8 : measured;
    }
    // 总量按增量维护：切片时上一片的贡献留在 gTotalShardBytes 里，不会被新片的 0 覆盖
    gTotalShardBytes += deltaBytes;
    if (gTotalShardBytes < 0)
        gTotalShardBytes = size;
    gShardSize = size;
    gShardNew = 0;
    ac_keys_save();
    ac_archive_unlock();
}

static dispatch_source_t gSaveTimer = nil;   // 必须是静态强引用：局部变量的 dispatch_source 在 ARC 下会被立即释放

static void ac_archive_schedule_save(void)
{
    gArchiveDirty = 1;
    if (gArchiveTimerOn)
        return;
    gArchiveTimerOn = 1;
    // 循环落盘：只存一次会丢掉首个 2 s 之后新增的全部条目，
    // 导致 keys 记录到「归档文件里并不存在」的 PSO。
    gSaveTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(gSaveTimer, dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC),
                              5LL * NSEC_PER_SEC, 1LL * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gSaveTimer, ^{
        if (gArchiveDirty) {
            ac_archive_save();
            ac_shard_maybe_advance();
        }
    });
    dispatch_resume(gSaveTimer);
}

// ---------------- K0：PSO 指纹去重 ----------------
// 参照 SCSKiller 的 compiled.keys：把「已写入归档的 PSO」按描述符指纹存盘，
// 下次启动命中即跳过 add。归档被删或大小变化时 keys 整体作废（保守重加）。

#define AC_FNV_OFFSET 1469598103934665603ULL
#define AC_FNV_PRIME  1099511628211ULL

static void ac_hb(uint64_t *h, const void *p, size_t n)
{
    const uint8_t *b = (const uint8_t *)p;
    for (size_t i = 0; i < n; i++) {
        *h ^= b[i];
        *h *= AC_FNV_PRIME;
    }
}

static void ac_h64(uint64_t *h, uint64_t v)
{
    ac_hb(h, &v, sizeof v);
}

static void ac_hstr(uint64_t *h, NSString *s)
{
    const char *c = s ? s.UTF8String : NULL;
    if (!c)
        c = "";
    size_t n = strlen(c);
    ac_h64(h, (uint64_t)n);
    ac_hb(h, c, n);
}

static void ac_hfn(uint64_t *h, id fn)
{
    if (fn && [fn respondsToSelector:@selector(name)])
        ac_hstr(h, [fn name]);
    else
        ac_hstr(h, nil);
}

// 8 个颜色附件：格式、写掩码、混合态全字段
static void ac_h_color_attachments(uint64_t *h, id desc)
{
    if (![desc respondsToSelector:@selector(colorAttachments)])
        return;
    id arr = [desc colorAttachments];
    if (!arr)
        return;
    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *a = [arr objectAtIndexedSubscript:i];
        if (!a) {
            ac_h64(h, 0xffffffffffffffffULL);
            continue;
        }
        ac_h64(h, (uint64_t)[a pixelFormat]);
        ac_h64(h, (uint64_t)[a writeMask]);
        ac_h64(h, [a isBlendingEnabled] ? 1 : 0);
        ac_h64(h, (uint64_t)[a rgbBlendOperation]);
        ac_h64(h, (uint64_t)[a alphaBlendOperation]);
        ac_h64(h, (uint64_t)[a sourceRGBBlendFactor]);
        ac_h64(h, (uint64_t)[a destinationRGBBlendFactor]);
        ac_h64(h, (uint64_t)[a sourceAlphaBlendFactor]);
        ac_h64(h, (uint64_t)[a destinationAlphaBlendFactor]);
    }
}

// 顶点布局：32 个属性（格式/偏移/缓冲索引）+ 32 个 layout（stride/step/rate）
static void ac_h_vertex_descriptor(uint64_t *h, id desc)
{
    if (![desc respondsToSelector:@selector(vertexDescriptor)])
        return;
    id vd = [desc vertexDescriptor];
    if (!vd) {
        ac_h64(h, 0);
        return;
    }
    ac_h64(h, 1);
    id attrs = [vd attributes];
    id layouts = [vd layouts];
    for (NSUInteger i = 0; i < 31; i++) {
        MTLVertexAttributeDescriptor *a = [attrs objectAtIndexedSubscript:i];
        if (!a) {
            ac_h64(h, 0xffffffffffffffffULL);
            continue;
        }
        ac_h64(h, (uint64_t)[a format]);
        ac_h64(h, (uint64_t)[a offset]);
        ac_h64(h, (uint64_t)[a bufferIndex]);
    }
    for (NSUInteger i = 0; i < 31; i++) {
        MTLVertexBufferLayoutDescriptor *l = [layouts objectAtIndexedSubscript:i];
        if (!l) {
            ac_h64(h, 0xffffffffffffffffULL);
            continue;
        }
        ac_h64(h, (uint64_t)[l stride]);
        ac_h64(h, (uint64_t)[l stepFunction]);
        ac_h64(h, (uint64_t)[l stepRate]);
    }
}

static uint64_t ac_fp_render(id desc, int isMesh)
{
    uint64_t h = AC_FNV_OFFSET;
    ac_h64(&h, isMesh ? 2 : 1);
    if (isMesh) {
        if ([desc respondsToSelector:@selector(meshFunction)])
            ac_hfn(&h, [desc meshFunction]);
        if ([desc respondsToSelector:@selector(objectFunction)])
            ac_hfn(&h, [desc objectFunction]);
    } else if ([desc respondsToSelector:@selector(vertexFunction)]) {
        ac_hfn(&h, [desc vertexFunction]);
    }
    if ([desc respondsToSelector:@selector(fragmentFunction)])
        ac_hfn(&h, [desc fragmentFunction]);
    if ([desc respondsToSelector:@selector(sampleCount)]) {
        NSUInteger sc = [(MTLRenderPipelineDescriptor *)desc sampleCount];
        ac_h64(&h, (uint64_t)sc);
    }
    if ([desc respondsToSelector:@selector(rasterSampleCount)])
        ac_h64(&h, (uint64_t)[(MTLMeshRenderPipelineDescriptor *)desc rasterSampleCount]);
    if ([desc respondsToSelector:@selector(depthAttachmentPixelFormat)])
        ac_h64(&h, (uint64_t)[(MTLRenderPipelineDescriptor *)desc depthAttachmentPixelFormat]);
    if ([desc respondsToSelector:@selector(stencilAttachmentPixelFormat)])
        ac_h64(&h, (uint64_t)[(MTLRenderPipelineDescriptor *)desc stencilAttachmentPixelFormat]);
    ac_h_color_attachments(&h, desc);
    if (!isMesh)
        ac_h_vertex_descriptor(&h, desc);
    else
        ac_h64(&h, 0);   // mesh 描述符没有 vertexDescriptor
    return h ? h : 1;
}

static uint64_t ac_fp_compute(id desc)
{
    uint64_t h = AC_FNV_OFFSET;
    ac_h64(&h, 3);
    if ([desc respondsToSelector:@selector(computeFunction)])
        ac_hfn(&h, [desc computeFunction]);
    if ([desc respondsToSelector:@selector(threadGroupSizeIsMultipleOfThreadExecutionWidth)])
        ac_h64(&h, [desc threadGroupSizeIsMultipleOfThreadExecutionWidth] ? 1 : 0);
    if ([desc respondsToSelector:@selector(maxTotalThreadsPerThreadgroup)])
        ac_h64(&h, (uint64_t)[desc maxTotalThreadsPerThreadgroup]);
    return h ? h : 1;
}

// 指纹表（开放寻址，k==0 视为空槽；指纹恒非 0）。类型与全局见文件上方提前声明。
static void ac_keys_path(void)
{
    if (gKeysPath[0])
        return;
    // keys 是「已进归档」的**全局**集合，跨分片有效；不再按分片分文件。
    // 按分片存会在切片时被清空，导致已归档的 PSO 全部被重加（预热归零）。
    NSString *kp = [ac_archive_dir() stringByAppendingPathComponent:@"pipelines.keys"];
    snprintf(gKeysPath, sizeof gKeysPath, "%s", kp.UTF8String ?: "/tmp/pipelines.keys");
}

static void ac_keys_reset(void)
{
    if (gKeys) {
        free(gKeys);
        gKeys = NULL;
    }
    gKeyCap = 0;
    gKeyCount = 0;
    gKeysSkips = 0;
    gKeysDirty = 0;
    gKeysPath[0] = '\0';
}

static void ac_keys_insert(uint64_t k, int shard);
static int ac_keys_find(uint64_t k);   // 返回槽位下标，未找到返回 -1

static void ac_keys_rehash(int newCap)
{
    ACKeyEnt *old = gKeys;
    int oldCap = gKeyCap;
    gKeys = (ACKeyEnt *)calloc((size_t)newCap, sizeof(ACKeyEnt));
    if (!gKeys) {
        gKeys = old;
        return;
    }
    gKeyCap = newCap;
    gKeyCount = 0;
    for (int i = 0; i < oldCap; i++)
        if (old[i].k)
            ac_keys_insert(old[i].k, old[i].shard);
    free(old);
}

static int ac_keys_find(uint64_t k)
{
    if (!gKeys || !k)
        return -1;
    uint64_t i = k % (uint64_t)gKeyCap;
    for (int n = 0; n < gKeyCap; n++) {
        if (gKeys[i].k == k)
            return (int)i;
        if (!gKeys[i].k)
            return -1;
        i = (i + 1) % (uint64_t)gKeyCap;
    }
    return -1;
}

static int ac_keys_has(uint64_t k) { return ac_keys_find(k) >= 0; }

// 命中：说明游戏这次又请求了这条 PSO，是"值得保留"的直接信号
static void ac_keys_hit(uint64_t k)
{
    int idx = ac_keys_find(k);
    if (idx < 0)
        return;
    if (gKeys[idx].count < 0xffffu) {
        gKeys[idx].count++;
        gKeysDirty = 1;
    }
}

static void ac_keys_insert(uint64_t k, int shard)
{
    if (!gKeys || !k)
        return;
    int idx = ac_keys_find(k);
    if (idx >= 0) {
        if (gKeys[idx].count < 0xffffu) {
            gKeys[idx].count++;
            gKeysDirty = 1;
        }
        return;
    }
    if (gKeyCount * 10 >= gKeyCap * 7)
        ac_keys_rehash(gKeyCap * 2);
    uint64_t i = k % (uint64_t)gKeyCap;
    while (gKeys[i].k)
        i = (i + 1) % (uint64_t)gKeyCap;
    gKeys[i].k = k;
    gKeys[i].count = 1;
    gKeys[i].shard = shard;
    gKeyCount++;
    gKeysDirty = 1;
}

// 从旧版「每分片一份 keys」迁移：把 pipelines-*.keys 全部并进全局集合（只做一次）
static void ac_keys_migrate_legacy(void)
{
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:ac_archive_dir()
                                                                       error:nil];
    int n = 0, nf = 0;
    for (NSString *name in files) {
        if (![name hasPrefix:@"pipelines-"] || ![name hasSuffix:@".keys"])
            continue;
        NSString *p = [ac_archive_dir() stringByAppendingPathComponent:name];
        FILE *lf = fopen(p.UTF8String, "r");
        if (!lf)
            continue;
        char line[256];
        while (fgets(line, sizeof line, lf)) {
            if (line[0] == 'v')     // 头部（v1 <bytes>）跳过
                continue;
            uint64_t k = strtoull(line, NULL, 16);
            if (k) {
                ac_keys_insert(k, -1);
                n++;
            }
        }
        fclose(lf);
        nf++;
    }
    if (n > 0) {
        gKeysDirty = 1;
        ac_log("keys: 从 %d 个旧分片文件迁移 %d 条", nf, n);
    }
}

static void ac_keys_load(void)
{
    if (gKeys)
        return;
    ac_keys_path();
    gKeyCap = 1 << 16;
    gKeys = (ACKeyEnt *)calloc((size_t)gKeyCap, sizeof(ACKeyEnt));
    if (!gKeys) {
        gKeyCap = 0;
        return;
    }

    FILE *f = fopen(gKeysPath, "r");
    if (!f) {
        // 首次升级到全局 keys：尝试从旧的 pipelines-*.keys 迁移，避免 2.7 万条记录白丢
        ac_keys_migrate_legacy();
        if (gKeyCount == 0)
            ac_log("keys: 无记录，本次将全量重加");
        return;
    }
    char line[256];
    if (fgets(line, sizeof line, f) && line[0] != 'v')
        rewind(f);                  // 没有头部的旧格式：从头读
    char fmt[8] = "v2";
    if (line[0] == 'v')
        sscanf(line, "%7s", fmt);
    BOOL v3 = (strcmp(fmt, "v3") == 0);
    int n = 0;
    while (fgets(line, sizeof line, f)) {
        if (line[0] == 'v')
            continue;
        if (v3) {
            unsigned long long key = 0;
            unsigned cnt = 1;
            int shard = -1;
            if (sscanf(line, "%llx %u %d", &key, &cnt, &shard) >= 1 && key) {
                ac_keys_insert((uint64_t)key, shard);
                int idx = ac_keys_find((uint64_t)key);
                if (idx >= 0 && cnt > 1)
                    gKeys[idx].count = cnt > 0xffffu ? 0xffffu : cnt;
                n++;
            }
        } else {
            uint64_t k = strtoull(line, NULL, 16);
            if (k) {
                ac_keys_insert(k, -1);
                n++;
            }
        }
    }
    fclose(f);
    gKeysDirty = 0;
    // 头部只作信息记录：跨 session 的归档会持续增长，用大小做校验会把 keys 反复作废
    ac_log("keys: 载入 %d 条（%s，分片 %d 片 / %lld 字节）", n, v3 ? "v3" : "v2/旧",
           gLiveShardCount, gTotalShardBytes);
}

static void ac_keys_save(void)
{
    if (!gKeys || !gKeysDirty)
        return;
    ac_keys_path();
    FILE *f = fopen(gKeysPath, "w");
    if (!f)
        return;
    // v3：<指纹> <命中次数> <所属分片>。次数用于 K3 裁剪，分片用于淘汰时同步删 keys。
    fprintf(f, "v3 %d %d\n", gLiveShardCount, gMaxShardIdxLoaded);
    for (int i = 0; i < gKeyCap; i++)
        if (gKeys[i].k)
            fprintf(f, "%016llx %u %d\n", (unsigned long long)gKeys[i].k, gKeys[i].count,
                    gKeys[i].shard);
    fclose(f);
    gKeysDirty = 0;
    ac_log("keys: 写入 %d 条（分片 %d 片 / %lld 字节）", gKeyCount, gLiveShardCount,
           gTotalShardBytes);
}

static void ac_archive_add_render(id desc)
{
    if (!gArchive)
        return;
    uint64_t fp = 0;
    @try {
        fp = ac_fp_render(desc, 0);
    } @catch (NSException *e) {
        ac_log("指纹渲染失败，跳过去重: %s", e.reason.UTF8String ?: "?");
    }
    ac_archive_lock();
    if (fp && ac_keys_has(fp)) {
        ac_keys_hit(fp);
        gKeysSkips++;
        ac_archive_unlock();
        return;
    }
    ac_shard_maybe_advance();
    NSError *err = nil;
    if (![gArchive addRenderPipelineFunctionsWithDescriptor:desc error:&err]) {
        gArchiveAddFail++;
        if (!gArchiveErrLogged) {
            gArchiveErrLogged = 1;
            ac_log("归档 addRender 失败: %s", err.localizedDescription.UTF8String ?: "?");
        }
        ac_archive_unlock();
        return;
    }
    gArchiveAdds++;
    gShardNew++;
    ac_keys_insert(fp, gShardIndex);
    ac_archive_schedule_save();
    ac_archive_unlock();
}

static void ac_archive_add_compute(id desc)
{
    if (!gArchive)
        return;
    uint64_t fp = 0;
    @try {
        fp = ac_fp_compute(desc);
    } @catch (NSException *e) {
        ac_log("指纹计算失败，跳过去重: %s", e.reason.UTF8String ?: "?");
    }
    ac_archive_lock();
    if (fp && ac_keys_has(fp)) {
        ac_keys_hit(fp);
        gKeysSkips++;
        ac_archive_unlock();
        return;
    }
    ac_shard_maybe_advance();
    NSError *err = nil;
    if (![gArchive addComputePipelineFunctionsWithDescriptor:desc error:&err]) {
        gArchiveAddFail++;
        if (!gArchiveErrLogged) {
            gArchiveErrLogged = 1;
            ac_log("归档 addCompute 失败: %s", err.localizedDescription.UTF8String ?: "?");
        }
        ac_archive_unlock();
        return;
    }
    gArchiveAdds++;
    gShardNew++;
    ac_keys_insert(fp, gShardIndex);
    ac_archive_schedule_save();
    ac_archive_unlock();
}

static void ac_archive_add_mesh(id desc)
{
    if (!gArchive)
        return;
    uint64_t fp = 0;
    @try {
        fp = ac_fp_render(desc, 1);
    } @catch (NSException *e) {
        ac_log("指纹 mesh 失败，跳过去重: %s", e.reason.UTF8String ?: "?");
    }
    ac_archive_lock();
    if (fp && ac_keys_has(fp)) {
        ac_keys_hit(fp);
        gKeysSkips++;
        ac_archive_unlock();
        return;
    }
    ac_shard_maybe_advance();
    NSError *err = nil;
    if (![gArchive addMeshRenderPipelineFunctionsWithDescriptor:desc error:&err]) {
        gArchiveAddFail++;
        if (!gArchiveErrLogged) {
            gArchiveErrLogged = 1;
            ac_log("归档 addMesh 失败: %s", err.localizedDescription.UTF8String ?: "?");
        }
        ac_archive_unlock();
        return;
    }
    gArchiveAdds++;
    gShardNew++;
    ac_keys_insert(fp, gShardIndex);
    ac_archive_schedule_save();
    ac_archive_unlock();
}

static void ac_bind_archive(id desc)
{
    if (!gAllArchives || gAllArchives.count == 0)
        return;
    if ([desc respondsToSelector:@selector(setBinaryArchives:)])
        [desc setBinaryArchives:gAllArchives];
}

// ---------------- 管线创建钩子 ----------------

typedef id (*RenderPipeFn)(id, SEL, id, NSError **);
static RenderPipeFn g_origRenderPipe = NULL;

static id hook_render_pipeline(id self, SEL _cmd, id desc, NSError **err)
{
    ac_archive_ensure();
    ac_bind_archive(desc);
    long long t0 = now_us();
    id ps = g_origRenderPipe(self, _cmd, desc, err);
    long long dt = now_us() - t0;
    ac_pipe_note(ACPipeRender, dt);
    ac_log("renderPipeline %s %.2fms", ps ? "ok" : "FAIL", dt / 1000.0);
    if (ps)
        ac_archive_add_render(desc);
    return ps;
}

typedef id (*ComputePipeFn)(id, SEL, id, NSError **);
static ComputePipeFn g_origComputePipe = NULL;

static id hook_compute_pipeline(id self, SEL _cmd, id desc, NSError **err)
{
    ac_archive_ensure();
    ac_bind_archive(desc);
    long long t0 = now_us();
    id ps = g_origComputePipe(self, _cmd, desc, err);
    long long dt = now_us() - t0;
    ac_pipe_note(ACPipeCompute, dt);
    ac_log("computePipeline %s %.2fms", ps ? "ok" : "FAIL", dt / 1000.0);
    if (ps)
        ac_archive_add_compute(desc);
    return ps;
}

// mesh 管线（游戏实际在用 newRenderPipelineStateWithMeshDescriptor:options:reflection:error:）
typedef id (*MeshPipeFn)(id, SEL, id, NSUInteger, id *, NSError **);
static MeshPipeFn g_origMeshPipe = NULL;

static id hook_mesh_pipeline(id self, SEL _cmd, id desc, NSUInteger options, id *reflection, NSError **err)
{
    ac_archive_ensure();
    ac_bind_archive(desc);
    long long t0 = now_us();
    id ps = g_origMeshPipe(self, _cmd, desc, options, reflection, err);
    long long dt = now_us() - t0;
    ac_pipe_note(ACPipeMesh, dt);
    ac_log("meshPipeline %s %.2fms", ps ? "ok" : "FAIL", dt / 1000.0);
    if (ps)
        ac_archive_add_mesh(desc);
    return ps;
}

// 老式 compute 入口（游戏实际在用 newComputePipelineStateWithFunction:error:）：
// 它没有 descriptor 可挂 binaryArchives，这里改写成 descriptor 版本再走归档。
typedef id (*ComputeFuncFn)(id, SEL, id, NSError **);
static ComputeFuncFn g_origComputeFunc = NULL;

static id hook_compute_function(id self, SEL _cmd, id fn, NSError **err)
{
    if (g_origComputePipe) {
        ac_archive_ensure();
        MTLComputePipelineDescriptor *d = [[MTLComputePipelineDescriptor alloc] init];
        d.computeFunction = fn;
        ac_bind_archive(d);
        long long t0 = now_us();
        id ps = g_origComputePipe(self, @selector(newComputePipelineStateWithDescriptor:error:), d, err);
        long long dt = now_us() - t0;
        ac_pipe_note(ACPipeComputeFunc, dt);
        ac_log("computePipeline(func) %s %.2fms", ps ? "ok" : "FAIL", dt / 1000.0);
        if (ps)
            ac_archive_add_compute(d);
        return ps;
    }
    long long t0 = now_us();
    id ps = g_origComputeFunc(self, _cmd, fn, err);
    ac_pipe_note(ACPipeComputeFunc, now_us() - t0);
    return ps;
}

// S0 观测：其余创建入口纯透传（不挂归档、不改行为），只为拿准基线覆盖面
typedef id (*PipeOptFn)(id, SEL, id, NSUInteger, id *, NSError **);
static PipeOptFn g_origRenderPipeOpt = NULL;
static PipeOptFn g_origComputeFuncOpt = NULL;
static PipeOptFn g_origRenderTile = NULL;

static id hook_render_pipeline_opt(id self, SEL _cmd, id desc, NSUInteger options, id *reflection, NSError **err)
{
    long long t0 = now_us();
    id ps = g_origRenderPipeOpt(self, _cmd, desc, options, reflection, err);
    ac_pipe_note(ACPipeRenderOpt, now_us() - t0);
    return ps;
}

static id hook_compute_function_opt(id self, SEL _cmd, id fn, NSUInteger options, id *reflection, NSError **err)
{
    long long t0 = now_us();
    id ps = g_origComputeFuncOpt(self, _cmd, fn, options, reflection, err);
    ac_pipe_note(ACPipeComputeFuncOpt, now_us() - t0);
    return ps;
}

static id hook_render_pipeline_tile(id self, SEL _cmd, id desc, NSUInteger options, id *reflection, NSError **err)
{
    long long t0 = now_us();
    id ps = g_origRenderTile(self, _cmd, desc, options, reflection, err);
    ac_pipe_note(ACPipeRenderTile, now_us() - t0);
    return ps;
}

typedef id (*PipeAsyncFn)(id, SEL, id, void (^)(id, NSError *));
static PipeAsyncFn g_origRenderAsync = NULL;
static PipeAsyncFn g_origComputeAsyncDesc = NULL;
static PipeAsyncFn g_origComputeAsyncFunc = NULL;

static id hook_render_async(id self, SEL _cmd, id desc, void (^handler)(id, NSError *))
{
    gAsyncRenderCount++;
    return g_origRenderAsync(self, _cmd, desc, handler);
}

static id hook_compute_async_desc(id self, SEL _cmd, id desc, void (^handler)(id, NSError *))
{
    gAsyncComputeCount++;
    return g_origComputeAsyncDesc(self, _cmd, desc, handler);
}

static id hook_compute_async_func(id self, SEL _cmd, id fn, void (^handler)(id, NSError *))
{
    gAsyncComputeCount++;
    return g_origComputeAsyncFunc(self, _cmd, fn, handler);
}

// ---------------- S0-Lib：库来源观测钩子（纯透传，只计数/计时） ----------------

static void ac_lib_note(ACLibStat *s, long long dt_us, int ok)
{
    s->count++;
    s->sum_us += dt_us;
    if (dt_us > s->max_us)
        s->max_us = dt_us;
    if (!ok)
        s->fail++;
}

typedef id (*LibSourceFn)(id, SEL, id, id, NSError **);
static LibSourceFn g_origLibSource = NULL;

static id hook_library_source(id self, SEL _cmd, id src, id options, NSError **err)
{
    long long t0 = now_us();
    id lib = g_origLibSource(self, _cmd, src, options, err);
    long long dt = now_us() - t0;
    ac_lib_note(&gLibSource, dt, lib != nil);

    NSUInteger chars = 0;
    if (src && [(id)src isKindOfClass:[NSString class]])
        chars = [(NSString *)src length];
    gLibSource.payload += (long long)chars;

    if (gLibSourceLogCap > 0) {
        gLibSourceLogCap--;
        ac_log("librarySource %s %.2fms chars=%lu", lib ? "ok" : "FAIL", dt / 1000.0,
               (unsigned long)chars);
    }
    // 首次记录一次编译选项：与 -Os（MTLLibraryOptimizationLevelSize）议题对照
    if (!gLibOptLogged && options) {
        gLibOptLogged = 1;
        long lv = -1, ol = -1;
        if ([(id)options respondsToSelector:@selector(languageVersion)])
            lv = (long)[(MTLCompileOptions *)options languageVersion];
        if ([(id)options respondsToSelector:@selector(optimizationLevel)])
            ol = (long)[(MTLCompileOptions *)options optimizationLevel];
        ac_log("librarySource options languageVersion=%ld optimizationLevel=%ld", lv, ol);
    }
    return lib;
}

typedef id (*LibDataFn)(id, SEL, id, NSError **);
static LibDataFn g_origLibData = NULL;

static id hook_library_data(id self, SEL _cmd, id data, NSError **err)
{
    long long t0 = now_us();
    id lib = g_origLibData(self, _cmd, data, err);
    long long dt = now_us() - t0;
    ac_lib_note(&gLibData, dt, lib != nil);

    NSUInteger bytes = 0;
    BOOL isMTLB = NO;
    if (data && [(id)data isKindOfClass:[NSData class]]) {
        NSData *d = (NSData *)data;
        bytes = d.length;
        if (bytes >= 4)
            isMTLB = memcmp(d.bytes, "MTLB", 4) == 0;
    }
    gLibData.payload += (long long)bytes;
    if (isMTLB)
        gLibData.mtlb++;

    if (gLibDataLogCap > 0) {
        gLibDataLogCap--;
        ac_log("libraryData %s %.2fms bytes=%lu magic=%s", lib ? "ok" : "FAIL", dt / 1000.0,
               (unsigned long)bytes, isMTLB ? "MTLB" : "?");
    }
    return lib;
}

// ---------------- MetalFX scaler 观测 ----------------

static Class g_scalerCls = Nil;
static IMP g_origEncode = NULL;

static void ac_fg_after_scaler(id s, id cb);

static int gFrameLogCap = 60;

static void hook_encode(id self, SEL _cmd, id<MTLCommandBuffer> cb)
{
    ((void (*)(id, SEL, id))g_origEncode)(self, _cmd, cb);
    ac_fg_after_scaler(self, cb);
    if (gFrameLogCap <= 0)
        return;
    gFrameLogCap--;
    ac_log("scaler encode in=%lux%lu out=%lux%lu color=%ld depth=%ld motion=%ld",
           (unsigned long)[self inputWidth], (unsigned long)[self inputHeight],
           (unsigned long)[self outputWidth], (unsigned long)[self outputHeight],
           (long)[self colorTextureFormat], (long)[self depthTextureFormat],
           (long)[self motionTextureFormat]);
}

static Class ac_find_temporal_scaler_class(void)
{
    Class named = NSClassFromString(@"_MFXTemporalScalingEffectV4");
    if (named)
        return named;

    int count = objc_getClassList(NULL, 0);
    if (count <= 0)
        return Nil;
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    count = objc_getClassList(classes, count);
    Class found = Nil;
    Protocol *p = @protocol(MTLFXTemporalScaler);
    for (int i = 0; i < count; i++) {
        if (class_conformsToProtocol(classes[i], p)) {
            found = classes[i];
            break;
        }
    }
    free(classes);
    return found;
}

// ---------------- 帧生成（AC_FG=1 才启用） ----------------

static id<MTLFXFrameInterpolator> gInterp = nil;
static id<MTLTexture> gInterpOut = nil;
static id<CAMetalDrawable> gFGDrawable = nil;
static IMP g_origPresent = NULL;
static Class g_cbCls = Nil;
static long long gLastEncodeUs = 0;
static int gFGPresents = 0;

static id<MTLTexture> ac_make_tex(MTLPixelFormat fmt, NSUInteger w, NSUInteger h)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    return [gDev newTextureWithDescriptor:td];
}

static void ac_present_hook(id self, SEL _cmd, id<CAMetalDrawable> d)
{
    // 真帧照常上屏
    ((void (*)(id, SEL, id))g_origPresent)(self, _cmd, d);

    if (!gFG || !gInterpOut || !gFGDrawable)
        return;

    id<CAMetalDrawable> extra = gFGDrawable;
    gFGDrawable = nil;
    id<MTLTexture> outTex = gInterpOut;
    id<MTLCommandBuffer> gameCb = self;

    // 等真帧命令缓冲完成后，再在同一个 queue 上提交插值帧，保证顺序
    [gameCb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        id<MTLCommandBuffer> cb = [done.commandQueue commandBuffer];
        if (!cb)
            return;
        NSUInteger w = MIN(outTex.width, extra.texture.width);
        NSUInteger h = MIN(outTex.height, extra.texture.height);
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:outTex
                   sourceSlice:0
                   sourceLevel:0
                  sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(w, h, 1)
                     toTexture:extra.texture
              destinationSlice:0
              destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb presentDrawable:extra];
        [cb commit];
        if (++gFGPresents % 30 == 1)
            ac_log("FG present #%d %lux%lu", gFGPresents, (unsigned long)w, (unsigned long)h);
    }];
}

static void ac_fg_after_scaler(id<MTLFXTemporalScaler> s, id<MTLCommandBuffer> cb)
{
    if (!gFG || !s.outputTexture)
        return;

    long long t = now_us();
    float dt = gLastEncodeUs ? (float)(t - gLastEncodeUs) / 1e6f : 1.0f / 30.0f;
    gLastEncodeUs = t;

    if (!gInterp) {
        MTLFXFrameInterpolatorDescriptor *fd = [[MTLFXFrameInterpolatorDescriptor alloc] init];
        fd.scaler = s;
        fd.colorTextureFormat = s.outputTextureFormat;
        fd.outputTextureFormat = s.outputTextureFormat;
        fd.depthTextureFormat = s.depthTextureFormat;
        fd.motionTextureFormat = s.motionTextureFormat;
        fd.inputWidth = s.inputWidth;
        fd.inputHeight = s.inputHeight;
        fd.outputWidth = s.outputWidth;
        fd.outputHeight = s.outputHeight;
        fd.requiresPrevColorTexture = NO;

        gInterp = [fd newFrameInterpolatorWithDevice:gDev];
        if (!gInterp) {
            ac_log("FG: 创建 interpolator 失败（%lux%lu -> %lux%lu fmt=%ld）",
                   (unsigned long)s.inputWidth, (unsigned long)s.inputHeight,
                   (unsigned long)s.outputWidth, (unsigned long)s.outputHeight,
                   (long)s.outputTextureFormat);
            gFG = 0;
            return;
        }
        gInterpOut = ac_make_tex(s.outputTextureFormat, s.outputWidth, s.outputHeight);
        ac_log("FG: interpolator 就绪 %lux%lu -> %lux%lu",
               (unsigned long)s.inputWidth, (unsigned long)s.inputHeight,
               (unsigned long)s.outputWidth, (unsigned long)s.outputHeight);
    }

    if (!gInterpOut)
        return;

    gInterp.colorTexture = s.outputTexture;
    gInterp.depthTexture = s.depthTexture;
    gInterp.motionTexture = s.motionTexture;
    gInterp.motionVectorScaleX = s.motionVectorScaleX;
    gInterp.motionVectorScaleY = s.motionVectorScaleY;
    gInterp.jitterOffsetX = s.jitterOffsetX;
    gInterp.jitterOffsetY = s.jitterOffsetY;
    gInterp.deltaTime = dt;
    gInterp.shouldResetHistory = NO;
    gInterp.outputTexture = gInterpOut;
    [gInterp encodeToCommandBuffer:cb];

    if (g_cbCls == Nil) {
        g_cbCls = object_getClass(cb);
        IMP o = NULL;
        ac_hook_method(g_cbCls, NO, @selector(presentDrawable:), (IMP)ac_present_hook, &o);
        g_origPresent = o;
        ac_log("FG: presentDrawable 钩子 %s", o ? "ok" : "missing");
    }
}

// ---------------- 登录助手（AC_LOGIN_USER=<账号> 才启用） ----------------

static NSPanel *gLoginPanel = nil;
static id gKeyMonitor = nil;
static NSString *gLoginUser = nil;
static NSString *gLoginPass = nil;
static BOOL gLoginDone = NO;

static void ac_after(NSTimeInterval t, dispatch_block_t b)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), b);
}

static void ac_send_key(NSString *chars, unsigned short code, NSEventType type)
{
    NSWindow *w = [NSApp keyWindow];
    NSInteger wn = w ? w.windowNumber : 0;
    NSEvent *e = [NSEvent keyEventWithType:type
                                  location:NSZeroPoint
                             modifierFlags:0
                                 timestamp:NSProcessInfo.processInfo.systemUptime
                              windowNumber:wn
                                   context:nil
                                characters:chars
                   charactersIgnoringModifiers:chars
                                 isARepeat:NO
                                   keyCode:code];
    [NSApp sendEvent:e];
}

static id ac_find_webview_in(NSView *v)
{
    if (!v)
        return nil;
    if ([NSStringFromClass(object_getClass(v)) containsString:@"WKWebView"])
        return v;
    for (NSView *s in v.subviews) {
        id r = ac_find_webview_in(s);
        if (r) return r;
    }
    return nil;
}

static __weak WKWebView *gWebView = nil;
static IMP g_origWVInit = NULL;

static BOOL gLoginArmed = NO;
static void ac_do_login(void);

static void ac_arm_auto_login(void)
{
    if (gLoginDone)
        return;
    if (gWebView)
        ac_after(1.5, ^{ ac_do_login(); });
    else
        // 没捕获到 webview 也照样触发，交给 ac_do_login 内部兜底
        ac_after(6.0, ^{ ac_do_login(); });
}

static id hook_wv_init(id self, SEL _cmd, NSRect frame, WKWebViewConfiguration *cfg)
{
    id r = ((id (*)(id, SEL, NSRect, id))g_origWVInit)(self, _cmd, frame, cfg);
    if (r) {
        gWebView = r;
        ac_log("login: 捕获 WKWebView 实例");
        if (gLoginArmed)
            ac_after(1.5, ^{ ac_do_login(); });
    }
    return r;
}

static id ac_find_webview(void)
{
    if (gWebView)
        return gWebView;
    for (NSWindow *w in NSApp.windows) {
        id r = ac_find_webview_in(w.contentView);
        if (r) return r;
    }
    return nil;
}

static void ac_login_via_js(id wv, NSString *user, NSString *pass)
{
    NSError *err = nil;
    NSData *jd = [NSJSONSerialization dataWithJSONObject:@[user, pass ?: @""] options:0 error:&err];
    if (!jd) {
        ac_log("login-js: JSON 构造失败 %s", err.localizedDescription.UTF8String);
        return;
    }
    NSString *arg = [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding];
    NSString *fill = [NSString stringWithFormat:
        @"(function(){var c=%@,u=c[0],p=c[1];"
         "function set(el,v){el.focus();el.value=v;"
         "el.dispatchEvent(new Event('input',{bubbles:true}));"
         "el.dispatchEvent(new Event('change',{bubbles:true}));}"
         "var e=document.querySelector('input[type=email],input[autocomplete=username],input[name*=email i],input[name*=user i]');"
         "if(!e)return 'no-email-field';"
         "set(e,u);"
         "var pw=document.querySelector('input[type=password]');"
         "if(pw)set(pw,p);"
         "return pw?'filled-both':'filled-email';})()", arg];

    [wv evaluateJavaScript:fill completionHandler:^(id result, NSError *e2) {
        ac_log("login-js: fill -> %s（err=%s）",
               [result description].UTF8String, e2 ? e2.localizedDescription.UTF8String : "none");
        if (!result || [result description].length == 0)
            return;

        NSString *submit =
            @"(function(){var b=document.querySelector('button[type=submit],input[type=submit]');"
             "if(b){b.click();return 'clicked-submit';}"
             "var p=document.querySelector('input[type=password]')||document.activeElement;"
             "if(p){var ev=new KeyboardEvent('keydown',{key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true});"
             "p.dispatchEvent(ev);return 'enter-keydown';}"
             "return 'no-submit';})()";
        [wv evaluateJavaScript:submit completionHandler:^(id r2, NSError *e3) {
            ac_log("login-js: submit -> %s（err=%s）",
                   [r2 description].UTF8String, e3 ? e3.localizedDescription.UTF8String : "none");
        }];
    }];
}

static void ac_do_login(void)
{
    if (gLoginDone || gLoginUser.length == 0)
        return;
    gLoginDone = YES;
    [gLoginPanel orderOut:nil];
    if (gKeyMonitor) {
        [NSEvent removeMonitor:gKeyMonitor];
        gKeyMonitor = nil;
    }

    ac_after(0.4, ^{
        id wv = ac_find_webview();
        if (wv) {
            ac_log("login: 找到 WKWebView（%s），走 JS 注入",
                   NSStringFromClass(object_getClass(wv)).UTF8String);
            ac_login_via_js(wv, gLoginUser, gLoginPass);
            return;
        }
        ac_log("login: 未找到 WKWebView，回退按键事件");
        ac_log("login: 窗口数=%lu", (unsigned long)NSApp.windows.count);
        for (NSWindow *w in NSApp.windows)
            ac_log("login:   win %s content=%s",
                   NSStringFromClass(object_getClass(w)).UTF8String,
                   NSStringFromClass(object_getClass(w.contentView)).UTF8String);
        [NSApp activateIgnoringOtherApps:YES];
        ac_send_key(gLoginUser, 0, NSEventTypeKeyDown);
        ac_send_key(gLoginUser, 0, NSEventTypeKeyUp);
        ac_log("login: 已输入账号");

        ac_after(0.3, ^{
            if (gLoginPass.length == 0) {
                ac_send_key(@"\r", 36, NSEventTypeKeyDown);
                ac_send_key(@"\r", 36, NSEventTypeKeyUp);
                ac_log("login: 无密码，直接回车");
                return;
            }
            // 同一页面：账号 -> Tab -> 密码 -> 回车
            ac_send_key(@"\t", 48, NSEventTypeKeyDown);
            ac_send_key(@"\t", 48, NSEventTypeKeyUp);
            ac_log("login: Tab 切到密码框");

            ac_after(0.2, ^{
                ac_send_key(gLoginPass, 0, NSEventTypeKeyDown);
                ac_send_key(gLoginPass, 0, NSEventTypeKeyUp);
                ac_log("login: 已输入密码");

                ac_after(0.2, ^{
                    ac_send_key(@"\r", 36, NSEventTypeKeyDown);
                    ac_send_key(@"\r", 36, NSEventTypeKeyUp);
                    ac_log("login: 回车提交");
                });
            });
        });
    });
}

static void ac_pad_tick(void)
{
    static BOOL wasDown = NO;
    BOOL down = NO;
    for (GCController *c in [GCController controllers]) {
        id pad = (id)c.extendedGamepad ?: (id)c.microGamepad;
        if ([pad respondsToSelector:@selector(buttonA)] && [[pad buttonA] isPressed]) {
            down = YES;
            break;
        }
    }
    if (down && !wasDown)
        ac_do_login();
    wasDown = down;
}

static void ac_login_setup(void)
{
    const char *u = getenv("AC_LOGIN_USER");
    if (!u || !*u)
        return;
    gLoginUser = [NSString stringWithUTF8String:u];
    const char *p = getenv("AC_LOGIN_PASS");
    if (p && *p)
        gLoginPass = [NSString stringWithUTF8String:p];

    // 捕获 WKWebView 的创建，避免依赖窗口层级搜索
    if (class_getInstanceMethod([WKWebView class], @selector(initWithFrame:configuration:))) {
        IMP o = NULL;
        ac_hook_method([WKWebView class], NO, @selector(initWithFrame:configuration:),
                       (IMP)hook_wv_init, &o);
        g_origWVInit = o;
        ac_log("login: WKWebView 创建钩子 %s", o ? "ok" : "missing");
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        NSRect r = NSMakeRect(0, 0, 460, 66);
        gLoginPanel = [[NSPanel alloc] initWithContentRect:r
                                                  styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        gLoginPanel.level = NSFloatingWindowLevel;
        gLoginPanel.opaque = NO;
        gLoginPanel.backgroundColor = [NSColor colorWithWhite:0 alpha:0.82];
        gLoginPanel.ignoresMouseEvents = YES;
        gLoginPanel.hasShadow = YES;

        NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(14, 14, 432, 38)];
        tf.bezeled = NO;
        tf.drawsBackground = NO;
        tf.editable = NO;
        tf.selectable = NO;
        tf.textColor = [NSColor whiteColor];
        tf.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
        tf.stringValue = gLoginPass.length
            ? [NSString stringWithFormat:@"按手柄 A 键自动登录（账号 %@ + 密码）", gLoginUser]
            : [NSString stringWithFormat:@"按手柄 A 键进入登录（账号 %@）", gLoginUser];
        gLoginPanel.contentView = [[NSView alloc] initWithFrame:r];
        [gLoginPanel.contentView addSubview:tf];

        NSScreen *sc = [NSScreen mainScreen];
        NSRect vf = sc.visibleFrame;
        [gLoginPanel setFrameOrigin:NSMakePoint(NSMaxX(vf) - 480, NSMaxY(vf) - 90)];
        [gLoginPanel orderFrontRegardless];

        gKeyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                           handler:^NSEvent *(NSEvent *e) {
            if (e.keyCode == 49) {   // space
                ac_do_login();
                return nil;
            }
            return e;
        }];

        // 手柄 A 键轮询（键盘焦点丢失时仍可用）
        [NSTimer scheduledTimerWithTimeInterval:1.0 / 30.0
                                        repeats:YES
                                          block:^(NSTimer *t) { ac_pad_tick(); }];

        // 无需硬件：直接自动触发一次登录
        gLoginArmed = YES;
        ac_arm_auto_login();
        ac_log("login: 已武装自动登录（无需手柄/键盘），等待 webview 就绪");
        ac_log("login: 提示已显示，等待手柄 A / 空格（账号 %s，密码 %s）",
               gLoginUser.UTF8String, gLoginPass.length ? "已提供" : "未提供");
    });
}

// ---------------- 离线模式（AC_OFFLINE=1：拦 connect，只放行 loopback） ----------------

static int gOffline = 0;
static long long gLastOfflineLogUs = 0;

static int (*ac_real_connect)(int, const struct sockaddr *, int) = NULL;
static int gConnectResolved = 0;

static BOOL ac_is_loopback(const struct sockaddr *sa)
{
    if (!sa)
        return YES;
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *in4 = (const struct sockaddr_in *)sa;
        uint32_t a = ntohl(in4->sin_addr.s_addr);
        return (a == 0x7f000001u) || ((a & 0xff000000u) == 0x7f000000u)
            || a == 0x00000000u;
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)sa;
        return in6->sin6_addr.__u6_addr.__u6_addr32[0] == 0
            && in6->sin6_addr.__u6_addr.__u6_addr32[1] == 0
            && (in6->sin6_addr.__u6_addr.__u6_addr32[2] == 0
                || in6->sin6_addr.__u6_addr.__u6_addr32[2] == htonl(0x00007f00u))
            ;
    }
    return NO;   // AF_UNIX 等交给原函数
}

static int ac_connect(int fd, const struct sockaddr *sa, int len)
{
    if (!gConnectResolved) {
        gConnectResolved = 1;
        void *p = dlsym(RTLD_NEXT, "connect");
        if (p && p != (void *)(uintptr_t)&ac_connect) {
            ac_real_connect = (int (*)(int, const struct sockaddr *, int))p;
        } else {
            // interpose 场景下 RTLD_NEXT 可能解析回自身，曾导致 3300 层递归崩溃
            ac_log("connect: RTLD_NEXT 解析为自身，改用 syscall 兜底");
        }
    }
    if (gOffline && sa && (sa->sa_family == AF_INET || sa->sa_family == AF_INET6)) {
        if (!ac_is_loopback(sa)) {
            long long t = now_us();
            if (t - gLastOfflineLogUs > 1000000) {
                gLastOfflineLogUs = t;
                char buf[64] = "?";
                if (sa->sa_family == AF_INET) {
                    const struct sockaddr_in *in4 = (const struct sockaddr_in *)sa;
                    snprintf(buf, sizeof buf, "%s:%d",
                             inet_ntoa(in4->sin_addr), ntohs(in4->sin_port));
                }
                ac_log("offline: 拦截 connect -> %s", buf);
            }
            errno = ECONNREFUSED;
            return -1;
        }
    }
    if (ac_real_connect)
        return ac_real_connect(fd, sa, len);
    return (int)syscall(SYS_connect, fd, sa, len);
}

#define AC_INTERPOSE(rep, orig)                                              \
    __attribute__((used)) static struct {                                    \
        const void *replacement;                                             \
        const void *replacee;                                                \
    } _ac_interpose_##orig __attribute__((section("__DATA,__interpose"))) =  \
        { (const void *)(uintptr_t)&rep, (const void *)(uintptr_t)&orig };

AC_INTERPOSE(ac_connect, connect)

// 让可达性检测认为"没有网络接口"（模拟拔网线）
static Boolean (*ac_real_sc_flags)(SCNetworkReachabilityRef, SCNetworkReachabilityFlags *) = NULL;
static int gSCResolved = 0;

static Boolean ac_sc_flags(SCNetworkReachabilityRef target, SCNetworkReachabilityFlags *flags)
{
    if (!gSCResolved) {
        gSCResolved = 1;
        void *p = dlsym(RTLD_NEXT, "SCNetworkReachabilityGetFlags");
        if (p && p != (void *)(uintptr_t)&ac_sc_flags)
            ac_real_sc_flags = (Boolean (*)(SCNetworkReachabilityRef, SCNetworkReachabilityFlags *))p;
    }
    if (gOffline) {
        if (flags)
            *flags = 0;
        return true;
    }
    if (ac_real_sc_flags)
        return ac_real_sc_flags(target, flags);
    if (flags)
        *flags = 0;
    return false;
}

// SCNetworkReachability 在 macOS 14.4 起标记为 deprecated，但游戏仍在用它判断联网状态；
// 这里只是拦截符号，不需要走新 API，屏蔽该条告警即可。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
AC_INTERPOSE(ac_sc_flags, SCNetworkReachabilityGetFlags)
#pragma clang diagnostic pop

static nw_path_status_t (*ac_real_nw_status)(nw_path_t) = NULL;
static int gNWResolved = 0;

static nw_path_status_t ac_nw_status(nw_path_t path)
{
    if (!gNWResolved) {
        gNWResolved = 1;
        void *p = dlsym(RTLD_NEXT, "nw_path_get_status");
        if (p && p != (void *)(uintptr_t)&ac_nw_status)
            ac_real_nw_status = (nw_path_status_t (*)(nw_path_t))p;
    }
    if (gOffline)
        return nw_path_status_unsatisfied;
    if (ac_real_nw_status)
        return ac_real_nw_status(path);
    return nw_path_status_unsatisfied;
}

AC_INTERPOSE(ac_nw_status, nw_path_get_status)

// ---------------- 失焦鼠标保护 ----------------
// 窗口模式下游戏持续 CGWarpMouseCursorPosition / 解除鼠标关联，并在失焦后仍隐藏光标，
// 导致光标被反复拽回游戏窗口、其他窗口点不动。这里只在“游戏不是当前活动应用”时
// 拦截这三类调用并恢复系统光标；游戏在前台时行为不变。

static int gAppActive = 1;
static int gCursorGuard = 1;
static int gCursorGuardInstalled = 0;
static int gCursorSkipLogged = 0;

static CGError (*ac_real_warp)(CGPoint) = NULL;
static CGError (*ac_real_associate)(int32_t) = NULL;
static CGError (*ac_real_hide_cursor)(CGDirectDisplayID) = NULL;
static CGError (*ac_real_show_cursor)(CGDirectDisplayID) = NULL;
static int gCursorResolved = 0;

static CGError ac_warp(CGPoint p);
static CGError ac_associate(int32_t connected);
static CGError ac_hide_cursor(CGDirectDisplayID display);

static void ac_cursor_resolve(void)
{
    if (gCursorResolved)
        return;
    gCursorResolved = 1;
    void *p;
    p = dlsym(RTLD_NEXT, "CGWarpMouseCursorPosition");
    if (p && p != (void *)(uintptr_t)&ac_warp)
        ac_real_warp = (CGError (*)(CGPoint))p;
    p = dlsym(RTLD_NEXT, "CGAssociateMouseAndMouseCursorPosition");
    if (p && p != (void *)(uintptr_t)&ac_associate)
        ac_real_associate = (CGError (*)(int32_t))p;
    p = dlsym(RTLD_NEXT, "CGDisplayHideCursor");
    if (p && p != (void *)(uintptr_t)&ac_hide_cursor)
        ac_real_hide_cursor = (CGError (*)(CGDirectDisplayID))p;
    p = dlsym(RTLD_NEXT, "CGDisplayShowCursor");
    if (p)
        ac_real_show_cursor = (CGError (*)(CGDirectDisplayID))p;
}

static CGError ac_warp(CGPoint p)
{
    ac_cursor_resolve();
    if (gCursorGuard && !gAppActive) {
        if (!gCursorSkipLogged) {
            gCursorSkipLogged = 1;
            ac_log("失焦：拦截光标归位（CGWarpMouseCursorPosition）");
        }
        return kCGErrorSuccess;
    }
    return ac_real_warp ? ac_real_warp(p) : kCGErrorFailure;
}

static CGError ac_associate(int32_t connected)
{
    ac_cursor_resolve();
    if (gCursorGuard && !gAppActive && connected == 0) {
        connected = 1;   // 失焦时不允许系统锁定鼠标
        if (!gCursorSkipLogged) {
            gCursorSkipLogged = 1;
            ac_log("失焦：阻止解除鼠标关联（CGAssociateMouseAndMouseCursorPosition）");
        }
    }
    return ac_real_associate ? ac_real_associate(connected) : kCGErrorFailure;
}

static CGError ac_hide_cursor(CGDirectDisplayID display)
{
    ac_cursor_resolve();
    if (gCursorGuard && !gAppActive)
        return kCGErrorSuccess;
    return ac_real_hide_cursor ? ac_real_hide_cursor(display) : kCGErrorFailure;
}

static void ac_cursor_restore(void)
{
    ac_cursor_resolve();
    if (ac_real_associate)
        ac_real_associate(1);
    if (ac_real_show_cursor)
        ac_real_show_cursor(kCGDirectMainDisplay);
    [NSCursor unhide];
}

static IMP g_origNSCursorHide = NULL;

static void ac_nscursor_hide(id self, SEL _cmd)
{
    if (gCursorGuard && !gAppActive)
        return;
    if (g_origNSCursorHide)
        ((void (*)(id, SEL))g_origNSCursorHide)(self, _cmd);
}

static void ac_cursor_guard_install(void)
{
    if (gCursorGuardInstalled)
        return;
    gCursorGuardInstalled = 1;
    gAppActive = [NSApplication sharedApplication].isActive ? 1 : 0;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:NSApplicationDidResignActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    gAppActive = 0;
                    ac_cursor_restore();
                    ac_log("失焦：恢复鼠标关联并显示光标");
                }];
    [nc addObserverForName:NSApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    gAppActive = 1;
                }];
}

AC_INTERPOSE(ac_warp, CGWarpMouseCursorPosition)
AC_INTERPOSE(ac_associate, CGAssociateMouseAndMouseCursorPosition)
AC_INTERPOSE(ac_hide_cursor, CGDisplayHideCursor)

// ---------------- AC_TRACE_TRIGGER：BenchmarkStart 触发点只读打点 ----------------
// 目标 0x101ab1348（相对 vmaddr 0x100000000）：读 [this+0x59] → 查动作
// id=0x9FDD3F6D → 执行。只记录入参与状态，不改逻辑：入口 16 字节跳到本 dylib，
// 打印后经 trampoline 执行被搬走的前 4 条指令，再回原函数 +0x10。

typedef uint64_t (*AcTriggerOrigFn)(uint64_t, uint64_t, uint64_t, uint64_t,
                                    uint64_t, uint64_t, uint64_t, uint64_t);

static int gTraceTrigger = 0;
static int gTraceLoader = 0;
static int gBenchAuto = 0;          // AC_BENCH=1：菜单就绪后自动请求开始跑分
static int gBenchFired = 0;
static time_t gBenchSince = 0;
static int gTriggerPatched = 0;
static int gTriggerCalls = 0;
static uint64_t gTriggerTramp = 0;
static uint64_t gFindTramp = 0;
static uint64_t gExecTramp = 0;
static int gFindHits = 0;
static int gExecHits = 0;
static int gProbeAction = 0;
static uint64_t gProbeManager = 0;
static uint64_t gLastFindMgr = 0;   // 游戏调用 FindActionById 时实际使用的 manager

#define AC_BENCH_ACTION_ID 0x9FDD3F6DULL

// 通用 arm64 inline hook：入口 16 字节改成 ldr/br 跳板，trampoline 执行被搬走的
// 4 条指令后跳回 +0x10。要求前 4 条指令非 PC 相对（调用点已逐条核对）。
static int ac_inline_hook(uintptr_t fn, void *hook, uint64_t *trampOut, uint32_t expect)
{
    if (*(uint32_t *)fn != expect) {
        ac_log("inline hook: 入口不匹配 fn=0x%llx 实际=0x%08x 期望=0x%08x",
               (unsigned long long)fn, *(uint32_t *)fn, expect);
        return 0;
    }
    uint8_t *t = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (t == MAP_FAILED)
        return 0;
    memcpy(t, (void *)fn, 16);
    ((uint32_t *)t)[4] = 0x58000050;                  // ldr x16, #8
    ((uint32_t *)t)[5] = 0xd61f0200;                  // br  x16
    *(uint64_t *)(t + 24) = fn + 16;
    sys_icache_invalidate(t, 32);
    mprotect(t, 4096, PROT_READ | PROT_EXEC);
    *trampOut = (uint64_t)t;

    vm_address_t page = fn & ~((uintptr_t)vm_page_size - 1);
    kern_return_t kr = vm_protect(mach_task_self(), page, vm_page_size, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        ac_log("inline hook: vm_protect 失败 kr=%d fn=0x%llx", kr, (unsigned long long)fn);
        return 0;
    }
    uint32_t patch[4];
    patch[0] = 0x58000050;
    patch[1] = 0xd61f0200;
    *(uint64_t *)&patch[2] = (uint64_t)hook;
    memcpy((void *)fn, patch, 16);
    sys_icache_invalidate((void *)fn, 16);
    vm_protect(mach_task_self(), page, vm_page_size, FALSE,
               VM_PROT_READ | VM_PROT_EXECUTE);
    return 1;
}

static uintptr_t ac_scimitar_base(void)
{
    // 按可执行文件名精确匹配（basename == "scimitar"）；之前用 strstr 会误中
    // 其它镜像，导致 slide 算错、钩子打到无关函数。
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm)
            continue;
        const char *slash = strrchr(nm, '/');
        if (slash && strcmp(slash + 1, "scimitar") == 0) {
            uintptr_t h = (uintptr_t)_dyld_get_image_header(i);
            ac_log("scimitar 镜像[%u] header=0x%llx", i, (unsigned long long)h);
            return h;
        }
    }
    return 0;
}

// 直接执行 BenchmarkStart 动作：
// manager = *(0x10bf26350)（构造器 0x1029617e0 注册 Bench 动作所用的同一张表）
// node = FindActionById(manager, 0x9FDD3F6D)
// 有节点则 exec(manager, 1, node, 1)，与游戏自己执行动作的调用形态一致
static void ac_bench_exec_try(void)
{
    uintptr_t base = ac_scimitar_base();
    if (!base) {
        ac_log("bench-exec: 找不到 scimitar 基址");
        return;
    }
    // 优先用钩子观测到的 manager（游戏自己用的那个）；退回到全局表
    void *mgr = (void *)(uintptr_t)gLastFindMgr;
    if (!mgr) {
        mgr = *(void **)(base + 0xbf26350);
        ac_log("bench-exec: 使用全局表 manager=%p", mgr);
    } else {
        ac_log("bench-exec: 使用观测 manager=%p", mgr);
    }
    if (!mgr || (uintptr_t)mgr < 0x100000000ULL || (uintptr_t)mgr % 8) {
        ac_log("bench-exec: manager 无效，放弃");
        return;
    }
    typedef void *(*FindFn)(void *, uint32_t);
    FindFn find = (FindFn)(base + 0x17de1d0);
    void *node = find(mgr, 0x9FDD3F6Du);
    ac_log("bench-exec: node=%p", node);
    if (!node) {
        ac_log("bench-exec: 节点不存在（benchmark 未注册到该 manager）");
        return;
    }
    typedef void (*ExecFn)(void *, uint32_t, void *, uint32_t);
    ExecFn ex = (ExecFn)(base + 0x17de5c8);
    ac_log("bench-exec: 调用 exec(manager,1,node,1)");
    ex(mgr, 1, node, 1);
    ac_log("bench-exec: exec 返回");
}

static void ac_trigger_note(uint64_t obj)
{
    if (!obj)
        return;
    uint64_t flag = 0, p60 = 0;
    if (obj >= 0x100000000ULL) {
        flag = *(uint8_t *)(obj + 0x59);
        p60 = *(uint64_t *)(obj + 0x60);
    }
    ac_log("trigger obj=0x%llx flag59=%llu p60=0x%llx calls=%d",
           (unsigned long long)obj, (unsigned long long)flag,
           (unsigned long long)p60, gTriggerCalls);
}

static void ac_trigger_hook(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                            uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7)
{
    gTriggerCalls++;
    if (gTriggerCalls <= 12 || (a0 >= 0x100000000ULL && *(uint8_t *)(a0 + 0x59)))
        ac_trigger_note(a0);

    // AC_BENCH=1：等菜单稳定后，把这个对象的“已请求”标志置 1，原函数随后
    // 会自己走完 FindActionById + 执行流程（不直接调内部函数，避免参数猜错）。
    if (gBenchAuto && !gBenchFired && a0 >= 0x100000000ULL &&
        gBenchSince && time(NULL) - gBenchSince >= 20) {
        uint8_t *flag = (uint8_t *)(a0 + 0x59);
        if (*flag == 0) {
            *flag = 1;
            gBenchFired = 1;
            ac_log("bench: 已置位 obj+0x59（obj=0x%llx）", (unsigned long long)a0);
        }
    }
    ((AcTriggerOrigFn)gTriggerTramp)(a0, a1, a2, a3, a4, a5, a6, a7);
}

static uint64_t ac_find_hook(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                             uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7)
{
    if (gProbeAction && !gProbeManager && a0 >= 0x100000000ULL)
        gProbeManager = a0;
    // 记录游戏真正使用过的 action manager（可能是每页面一个实例）
    if (a0 >= 0x100000000ULL && (a0 & 7) == 0)
        gLastFindMgr = a0;
    if (a1 == AC_BENCH_ACTION_ID) {
        gFindHits++;
        ac_log("find benchmark manager=0x%llx hits=%d",
               (unsigned long long)a0, gFindHits);
    } else if (gFindHits < 40) {
        gFindHits++;
        ac_log("find id=0x%x manager=0x%llx n=%d",
               (unsigned)a1, (unsigned long long)a0, gFindHits);
    }
    return ((AcTriggerOrigFn)gFindTramp)(a0, a1, a2, a3, a4, a5, a6, a7);
}

static uint64_t ac_exec_hook(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                             uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7)
{
    uint64_t id = 0;
    if (a2 >= 0x100000000ULL)
        id = *(uint32_t *)(a2 + 0x44);
    if (id == AC_BENCH_ACTION_ID) {
        gExecHits++;
        ac_log("exec benchmark manager=0x%llx flag=%llu node=0x%llx arg3=%llu hits=%d",
               (unsigned long long)a0, (unsigned long long)a1,
               (unsigned long long)a2, (unsigned long long)a3, gExecHits);
    } else if (gExecHits < 40) {
        gExecHits++;
        ac_log("exec id=0x%llx manager=0x%llx flag=%llu arg3=%llu n=%d",
               (unsigned long long)id, (unsigned long long)a0,
               (unsigned long long)a1, (unsigned long long)a3, gExecHits);
    }
    return ((AcTriggerOrigFn)gExecTramp)(a0, a1, a2, a3, a4, a5, a6, a7);
}

// ---------------- AC_PROBE_ACTION：只读探测跑分 action 节点 ----------------
// 复用 FindActionById 钩子记下的 manager，延时 20 s 只查询一次 0x9FDD3F6D，
// 校验后 dump 节点前 0x40 字节与其中的 __TEXT 指针；不执行任何动作。

static int ac_probe_once(void)
{
    uintptr_t base = ac_scimitar_base();
    if (!base || !gFindTramp)
        return 0;

    // GetActionManager 的真实实现（0x17de2a4）：
    //   g = *(uint64_t *)(base + 0xbf24180)
    //   manager = *(uint64_t *)(g + 0x420)   // 为 0 表示尚未就绪
    if (!gProbeManager) {
        uint64_t g = *(uint64_t *)(base + 0xbf24180);
        if (g >= 0x100000000ULL && g < 0x800000000000ULL) {
            uint64_t mgr = *(uint64_t *)(g + 0x420);
            if (mgr >= 0x100000000ULL && mgr < 0x800000000000ULL) {
                gProbeManager = mgr;
                ac_log("probe: manager=0x%llx (g=0x%llx)",
                       (unsigned long long)mgr, (unsigned long long)g);
            }
        }
    }
    if (!gProbeManager)
        return 0;
    void *node = ((void *(*)(void *, uint32_t))gFindTramp)((void *)gProbeManager,
                                                           (uint32_t)AC_BENCH_ACTION_ID);
    ac_log("probe: find(0x%x) -> node=0x%llx", (unsigned)AC_BENCH_ACTION_ID,
           (unsigned long long)(uintptr_t)node);
    if ((uintptr_t)node < 0x100000000ULL) {
        ac_log("probe: 节点为空或非法，结束");
        return 1;
    }
    uint32_t id = *(uint32_t *)((uintptr_t)node + 0x44);
    ac_log("probe: node+0x44 id=0x%x %s", id,
           id == (uint32_t)AC_BENCH_ACTION_ID ? "(匹配)" : "(不匹配)");
    for (int i = 0; i < 8; i++) {
        uint64_t w = *(uint64_t *)((uintptr_t)node + i * 8);
        if (base && w >= base && w < base + 0x10000000ULL)
            ac_log("probe: [node+0x%x]=0x%llx TEXT off=0x%llx", i * 8,
                   (unsigned long long)w, (unsigned long long)(w - base));
        else
            ac_log("probe: [node+0x%x]=0x%llx", i * 8, (unsigned long long)w);
    }
    return 1;
}

static void *ac_probe_thread(void *arg)
{
    (void)arg;
    for (int i = 0; i < 60; i++) {
        sleep(10);
        if (ac_probe_once())
            return NULL;
    }
    ac_log("probe: 600 s 内未拿到 manager，放弃");
    return NULL;
}

static int (*ac_real_open)(const char *, int, ...) = NULL;
static int (*ac_real_openat)(int, const char *, int, ...) = NULL;
static int gTraceFile = 0;
static int gFileHits = 0;

// write-fd 追踪：跑分结果文件是启动时打开、结束时复用同一 fd 写入的，
// 所以只有 hook write 才能拿到「完成侧」的调用栈。
static int gResultFd = -1;
static int gWriteHits = 0;
static long long gWriteBytes = 0;

static int ac_path_result(const char *p)
{
    return p && strstr(p, "benchmark_session_results") != NULL;
}

static int ac_path_bench(const char *p)
{
    if (!p)
        return 0;
    for (const char *s = p; *s; s++)
        if ((*s == 'b' || *s == 'B') && strncasecmp(s, "benchmark", 9) == 0)
            return 1;
    return 0;
}

static void ac_file_trace(const char *path, const char *how)
{
    if (!gTraceFile || !ac_path_bench(path) || gFileHits >= 200)
        return;
    gFileHits++;
    uintptr_t base = ac_scimitar_base();
    void *bt[20];
    int n = backtrace(bt, 20);
    ac_log("file#%d %s %s", gFileHits, how, path);
    for (int i = 0; i < n; i++) {
        uint64_t a = (uint64_t)bt[i];
        if (base && a >= base && a < base + 0x40000000ULL)
            ac_log("  bt#%d off=0x%llx", i, (unsigned long long)(a - base));
    }
}

static int ac_open(const char *path, int flags, ...)
{
    va_list ap;
    va_start(ap, flags);
    int mode = va_arg(ap, int);
    va_end(ap);
    if (gTraceTrigger && path && strstr(path, "benchmark"))
        ac_log("open(benchmark): %s", path);
    ac_file_trace(path, "open");
    int fd = -1;
    if (ac_real_open)
        fd = ac_real_open(path, flags, mode);
    else
        // interpose 在构造器之前就可能被调用：不能用 dlsym（会递归），直接走 syscall
        fd = (int)syscall(SYS_open, path, flags, mode);
    if (gTraceFile && fd >= 0 && ac_path_result(path)) {
        gResultFd = fd;
        ac_log("write-trace: 结果文件 fd=%d 已记录", fd);
    }
    return fd;
}

static ssize_t (*ac_real_write)(int, const void *, size_t) = NULL;

static void ac_write_trace(int fd, size_t n, const char *how)
{
    if (!gTraceFile || gResultFd < 0 || fd != gResultFd || n == 0)
        return;
    gWriteHits++;
    if (gWriteHits > 6)
        return;
    gWriteBytes += (long long)n;
    uintptr_t base = ac_scimitar_base();
    void *bt[20];
    int c = backtrace(bt, 20);
    ac_log("write#%d %s fd=%d n=%zu total=%lld", gWriteHits, how, fd, n, gWriteBytes);
    for (int i = 0; i < c; i++) {
        uint64_t a = (uint64_t)bt[i];
        if (base && a >= base && a < base + 0x40000000ULL)
            ac_log("  bt#%d off=0x%llx", i, (unsigned long long)(a - base));
    }
}

static ssize_t ac_write(int fd, const void *buf, size_t n)
{
    ac_write_trace(fd, n, "write");
    if (ac_real_write)
        return ac_real_write(fd, buf, n);
    return (ssize_t)syscall(SYS_write, fd, buf, n);
}

static ssize_t (*ac_real_pwrite)(int, const void *, size_t, off_t) = NULL;

static ssize_t ac_pwrite(int fd, const void *buf, size_t n, off_t off)
{
    ac_write_trace(fd, n, "pwrite");
    if (ac_real_pwrite)
        return ac_real_pwrite(fd, buf, n, off);
    return (ssize_t)syscall(SYS_pwrite, fd, buf, n, off);
}

static ssize_t (*ac_real_writev)(int, const struct iovec *, int) = NULL;

static ssize_t ac_writev(int fd, const struct iovec *iov, int cnt)
{
    size_t total = 0;
    for (int i = 0; i < cnt; i++)
        total += iov[i].iov_len;
    ac_write_trace(fd, total, "writev");
    if (ac_real_writev)
        return ac_real_writev(fd, iov, cnt);
    return (ssize_t)syscall(SYS_writev, fd, iov, cnt);
}

static ssize_t (*ac_real_wnc)(int, const void *, size_t) = NULL;

static ssize_t ac_wnc(int fd, const void *buf, size_t n)
{
    ac_write_trace(fd, n, "__write_nocancel");
    return ac_real_wnc ? ac_real_wnc(fd, buf, n) : (ssize_t)syscall(SYS_write, fd, buf, n);
}

static int (*ac_real_close)(int) = NULL;

static int ac_close(int fd)
{
    ac_write_trace(fd, 1, "close");
    if (fd == gResultFd)
        gResultFd = -1;   // fd 会被系统复用，关闭后必须解除绑定，避免误判
    if (ac_real_close)
        return ac_real_close(fd);
    return (int)syscall(SYS_close, fd);
}

static int ac_openat(int dirfd, const char *path, int flags, ...)
{
    va_list ap;
    va_start(ap, flags);
    int mode = va_arg(ap, int);
    va_end(ap);
    ac_file_trace(path, "openat");
    int fd = -1;
    if (ac_real_openat)
        fd = ac_real_openat(dirfd, path, flags, mode);
    else
        fd = (int)syscall(SYS_openat, dirfd, path, flags, mode);
    if (gTraceFile && fd >= 0 && ac_path_result(path)) {
        gResultFd = fd;
        ac_log("write-trace: 结果文件 fd=%d 已记录(openat)", fd);
    }
    return fd;
}

static void ac_trace_trigger_install(void)
{
    uintptr_t base = ac_scimitar_base();
    if (!base) {
        ac_log("trace-trigger: 未找到 scimitar 镜像，跳过");
        return;
    }
    void *po = dlsym(RTLD_NEXT, "open");
    if (po && po != (void *)(uintptr_t)&ac_open)
        ac_real_open = (int (*)(const char *, int, ...))po;

    int trig = ac_inline_hook(base + 0x1ab1348, (void *)ac_trigger_hook, &gTriggerTramp, 0xd10143ff);
    int find = ac_inline_hook(base + 0x17de1d0, (void *)ac_find_hook, &gFindTramp, 0xd10103ff);
    int exec = ac_inline_hook(base + 0x17de5c8, (void *)ac_exec_hook, &gExecTramp, 0xd10103ff);
    gTriggerPatched = trig;
    ac_log("trace-trigger: trigger=%d find=%d exec=%d base=0x%llx",
           trig, find, exec, (unsigned long long)base);
}

AC_INTERPOSE(ac_open, open)
AC_INTERPOSE(ac_openat, openat)
AC_INTERPOSE(ac_write, write)
AC_INTERPOSE(ac_pwrite, pwrite)
AC_INTERPOSE(ac_writev, writev)
AC_INTERPOSE(ac_close, close)

// ---------------- 跑分启动链追踪（benchmark.dat 加载） ----------------
// 0x10a09daac：参数含 "benchmark/benchmark.dat"，读盘成功才继续解析。
// 在它入口抓 x30 + backtrace，一次跑分即可拿到真正的启动调用栈。

static uint64_t gLoaderTramp = 0;
static int gLoaderHits = 0;

static void ac_loader_hook(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                           uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7)
{
    uint64_t lr;
    __asm__ volatile("mov %0, x30" : "=r"(lr));   // 入口处 x30 仍是上层返回地址
    gLoaderHits++;
    uintptr_t base = ac_scimitar_base();
    ac_log("loader#%d a0=0x%llx a1=0x%llx lr=0x%llx lr_off=0x%llx", gLoaderHits,
           (unsigned long long)a0, (unsigned long long)a1,
           (unsigned long long)lr, (unsigned long long)(lr - base));

    if (gTraceLoader) {
        void *bt[24];
        int n = backtrace(bt, 24);
        for (int i = 0; i < n; i++) {
            uint64_t a = (uint64_t)bt[i];
            if (a >= base && a < base + 0x40000000ULL)
                ac_log("  bt#%d off=0x%llx", i, (unsigned long long)(a - base));
            else
                ac_log("  bt#%d sys=0x%llx", i, (unsigned long long)a);
        }
    }
    ((AcTriggerOrigFn)gLoaderTramp)(a0, a1, a2, a3, a4, a5, a6, a7);
}

static void ac_trace_loader_install(void)
{
    uintptr_t base = ac_scimitar_base();
    if (!base) {
        ac_log("trace-loader: 未找到 scimitar 镜像，跳过");
        return;
    }
    int ok = ac_inline_hook(base + 0xa09daac, (void *)ac_loader_hook, &gLoaderTramp, 0xd10203ff);
    ac_log("trace-loader: loader=%d base=0x%llx", ok, (unsigned long long)base);
}

// ---------------- CAMetalLayer 钩子 ----------------

typedef id (*NextDrawableFn)(id, SEL);
static NextDrawableFn g_origNextDrawable = NULL;
static long long gLastPresentUs = 0;
static int gScaleLogged = 0;

static id hook_next_drawable(id self, SEL _cmd)
{
    if (gCursorGuard)
        ac_cursor_guard_install();
    CAMetalLayer *layer = (CAMetalLayer *)self;
    // gRenderScale 决定 drawable 的实际像素量：1.0 = 关 HiDPI 后点对点（原能力），
    // <1.0 = 进一步降内部渲染分辨率（Core Animation 负责放大到窗口，画面变软但显存/带宽降）。
    if (gForceScale) {
        double want = gRenderScale > 0 ? gRenderScale : 1.0;
        if (fabs(layer.contentsScale - want) > 0.001) {
            if (!gScaleLogged) {
                gScaleLogged = 1;
                ac_log("渲染缩放：contentsScale %.2f -> %.2f", (double)layer.contentsScale, want);
            }
            layer.contentsScale = want;
        }
    }

    id drawable = g_origNextDrawable(self, _cmd);
    if (gFG && drawable && !gFGDrawable)
        gFGDrawable = g_origNextDrawable(self, _cmd);
    if (drawable && gFrameLogCap > 0) {
        gFrameLogCap--;
        long long t = now_us();
        ac_log("nextDrawable %lux%lu scale=%.2f dt=%lldus",
               (unsigned long)[drawable texture].width, (unsigned long)[drawable texture].height,
               (double)layer.contentsScale, gLastPresentUs ? t - gLastPresentUs : 0);
        gLastPresentUs = t;
    }
    return drawable;
}

// ---------------- 进程内伪造 GCController（虚拟手柄，无需 entitlement） ----------------
// macOS 禁止 IOHIDUserDevice：创建需要 com.apple.developer.hid.virtual.device（Apple 签发，
// root/关 SIP 均无效，已实测）。故改为在游戏进程内把 +[GCController controllers] / +current
// 换成返回自造代理对象，由游戏自己轮询按键状态。开关 AC_PAD=1，命令 socket 默认 /tmp/acpad.sock。

@interface ACPadButton : NSObject
@property (nonatomic, assign) BOOL isPressed;
@property (nonatomic, assign) BOOL isTouched;
@property (nonatomic, assign) float value;
@property (nonatomic, copy) id pressedChangedHandler;
@property (nonatomic, copy) id valueChangedHandler;
@end
@implementation ACPadButton
@end

@interface ACPadAxis : NSObject
@property (nonatomic, assign) float value;
@property (nonatomic, copy) id valueChangedHandler;
@end
@implementation ACPadAxis
@end

@interface ACPadDpad : NSObject
@property (nonatomic, strong) ACPadButton *up, *down, *left, *right;
@property (nonatomic, strong) ACPadAxis *xAxis, *yAxis;
@property (nonatomic, copy) id valueChangedHandler;
@end
@implementation ACPadDpad
- (instancetype)init
{
    if ((self = [super init])) {
        _up = [[ACPadButton alloc] init]; _down = [[ACPadButton alloc] init];
        _left = [[ACPadButton alloc] init]; _right = [[ACPadButton alloc] init];
        _xAxis = [[ACPadAxis alloc] init]; _yAxis = [[ACPadAxis alloc] init];
    }
    return self;
}
@end

@interface ACPadExtended : NSObject
@property (nonatomic, weak) id controller;
@property (nonatomic, strong) ACPadButton *buttonA, *buttonB, *buttonX, *buttonY;
@property (nonatomic, strong) ACPadButton *leftShoulder, *rightShoulder;
@property (nonatomic, strong) ACPadButton *leftTrigger, *rightTrigger;
@property (nonatomic, strong) ACPadButton *buttonMenu, *buttonOptions, *buttonHome;
@property (nonatomic, strong) ACPadButton *leftThumbstickButton, *rightThumbstickButton;
@property (nonatomic, strong) ACPadDpad *dpad, *leftThumbstick, *rightThumbstick;
@property (nonatomic, copy) id valueChangedHandler;
@end
@implementation ACPadExtended
- (instancetype)init
{
    if ((self = [super init])) {
        _buttonA = [[ACPadButton alloc] init]; _buttonB = [[ACPadButton alloc] init];
        _buttonX = [[ACPadButton alloc] init]; _buttonY = [[ACPadButton alloc] init];
        _leftShoulder = [[ACPadButton alloc] init]; _rightShoulder = [[ACPadButton alloc] init];
        _leftTrigger = [[ACPadButton alloc] init]; _rightTrigger = [[ACPadButton alloc] init];
        _buttonMenu = [[ACPadButton alloc] init]; _buttonOptions = [[ACPadButton alloc] init];
        _buttonHome = [[ACPadButton alloc] init];
        _leftThumbstickButton = [[ACPadButton alloc] init];
        _rightThumbstickButton = [[ACPadButton alloc] init];
        _dpad = [[ACPadDpad alloc] init];
        _leftThumbstick = [[ACPadDpad alloc] init];
        _rightThumbstick = [[ACPadDpad alloc] init];
    }
    return self;
}
@end

@interface ACPadController : NSObject
@property (nonatomic, strong) ACPadExtended *extendedGamepad;
@property (nonatomic, copy) NSString *vendorName;
@property (nonatomic, copy) NSString *productCategory;
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, assign) NSInteger playerIndex;
@property (nonatomic, assign) BOOL isAttachedToDevice;
@property (nonatomic, strong) id handlerQueue;
@property (nonatomic, assign) id controllerPausedHandler;
@end
@implementation ACPadController
- (instancetype)init
{
    if ((self = [super init])) {
        _extendedGamepad = [[ACPadExtended alloc] init];
        _extendedGamepad.controller = self;
        _vendorName = @"AC Virtual Pad";
        _productCategory = @"MFi";
        _identifier = @"ac-virtual-pad";
        _playerIndex = 0;
        _isAttachedToDevice = YES;
        _handlerQueue = (id)dispatch_get_main_queue();
    }
    return self;
}
// 真实 GCController 对不支持的形态返回 nil；游戏如果查询这些不会崩
- (id)gamepad { return nil; }
- (id)microGamepad { return nil; }
- (id)motion { return nil; }
- (id)input { return nil; }
- (id)physicalInputProfile { return self.extendedGamepad; }
- (id)battery { return nil; }
- (id)haptics { return nil; }
- (id)light { return nil; }
- (BOOL)isSnapshot { return NO; }
@end

static ACPadController *gFakePad = nil;
static int gPadCalls = 0;
static int gPadLogCap = 40;

@interface GCController (ACPad)
+ (NSArray *)ac_pad_controllers;
+ (id)ac_pad_current;
@end

@implementation GCController (ACPad)
+ (NSArray *)ac_pad_controllers
{
    gPadCalls++;
    NSArray *real = [self ac_pad_controllers];   // 交换后即为原始实现
    if (gPadLogCap > 0) {
        gPadLogCap--;
        ac_log("pad: +[GCController controllers] 被调用 #%d（真实=%lu）",
               gPadCalls, (unsigned long)real.count);
    }
    if (!gFakePad)
        return real;
    return @[ gFakePad ];
}
+ (id)ac_pad_current
{
    if (gFakePad)
        return gFakePad;
    return [self ac_pad_current];
}
@end

static ACPadButton *ac_pad_button_named(NSString *name)
{
    ACPadExtended *e = gFakePad.extendedGamepad;
    NSDictionary *map = @{
        @"a": e.buttonA, @"b": e.buttonB, @"x": e.buttonX, @"y": e.buttonY,
        @"lb": e.leftShoulder, @"rb": e.rightShoulder,
        @"lt": e.leftTrigger, @"rt": e.rightTrigger,
        @"menu": e.buttonMenu, @"options": e.buttonOptions, @"home": e.buttonHome,
        @"up": e.dpad.up, @"down": e.dpad.down,
        @"left": e.dpad.left, @"right": e.dpad.right,
    };
    return map[name.lowercaseString];
}

static void ac_pad_set(NSString *name, BOOL pressed)
{
    ACPadButton *b = ac_pad_button_named(name);
    if (!b) {
        ac_log("pad: 未知按键 %s", name.UTF8String);
        return;
    }
    // 引擎的 dpad 是逐帧轮询，按键多半走回调：状态改完必须主动调 handler，
    // 否则肩键/菜单键按下去游戏什么都收不到。回调统一投递到 main（与 handlerQueue 一致）。
    dispatch_async(dispatch_get_main_queue(), ^{
        b.isPressed = pressed;
        b.value = pressed ? 1.0f : 0.0f;
        id h = b.pressedChangedHandler;
        if (h)
            ((void (^)(id, float, BOOL))h)(b, b.value, pressed);
        id vh = b.valueChangedHandler;
        if (vh)
            ((void (^)(id, float, BOOL))vh)(b, b.value, pressed);
        ACPadExtended *e = gFakePad.extendedGamepad;
        id ph = e.valueChangedHandler;
        if (ph)
            ((void (^)(id, id))ph)(e, b);
        ac_log("pad: %s = %d（handler: btn=%d prof=%d）", name.UTF8String, (int)pressed,
               h ? 1 : 0, ph ? 1 : 0);
    });
}

static void *ac_pad_socket_main(void *arg)
{
    const char *path = (const char *)arg;
    unlink(path);
    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    if (srv < 0) { ac_log("pad: socket 失败"); return NULL; }
    struct sockaddr_un a = {0};
    a.sun_family = AF_UNIX;
    snprintf(a.sun_path, sizeof a.sun_path, "%s", path);
    if (bind(srv, (struct sockaddr *)&a, sizeof a) < 0) { ac_log("pad: bind 失败"); return NULL; }
    listen(srv, 4);
    chmod(path, 0666);
    ac_log("pad: 监听 %s", path);
    for (;;) {
        int cli = accept(srv, NULL, NULL);
        if (cli < 0) continue;
        char line[256];
        ssize_t n;
        while ((n = read(cli, line, sizeof line - 1)) > 0) {
            line[n] = 0;
            char cmd[32] = {0}, arg1[64] = {0};
            sscanf(line, "%31s %63s", cmd, arg1);
            NSString *c = @(cmd);
            if ([c isEqualToString:@"press"])
                ac_pad_set(@(arg1), YES);
            else if ([c isEqualToString:@"release"])
                ac_pad_set(@(arg1), NO);
            else if ([c isEqualToString:@"tap"]) {
                ac_pad_set(@(arg1), YES);
                usleep(40 * 1000);
                ac_pad_set(@(arg1), NO);
            } else if ([c isEqualToString:@"state"]) {
                ac_log("pad: 调用次数=%d A=%d dpad.down=%d", gPadCalls,
                       (int)gFakePad.extendedGamepad.buttonA.isPressed,
                       (int)gFakePad.extendedGamepad.dpad.down.isPressed);
            }
            const char *ok = "ok\n";
            write(cli, ok, 3);
        }
        close(cli);
    }
    return NULL;
}

static void ac_pad_install(void)
{
    Class cls = objc_getClass("GCController");
    if (!cls) {
        ac_log("pad: 未找到 GCController 类，跳过");
        return;
    }
    gFakePad = [[ACPadController alloc] init];

    SEL s1 = @selector(controllers), s2 = @selector(ac_pad_controllers);
    Method m1 = class_getClassMethod(cls, s1);
    Method m2 = class_getClassMethod(cls, s2);
    if (m1 && m2)
        method_exchangeImplementations(m1, m2);
    else
        ac_log("pad: controllers 交换失败 m1=%p m2=%p", m1, m2);

    SEL s3 = @selector(current), s4 = @selector(ac_pad_current);
    Method m3 = class_getClassMethod(cls, s3);
    Method m4 = class_getClassMethod(cls, s4);
    if (m3 && m4)
        method_exchangeImplementations(m3, m4);

    const char *sock = getenv("AC_PAD_SOCK") ? getenv("AC_PAD_SOCK") : "/tmp/acpad.sock";
    pthread_t th;
    pthread_create(&th, NULL, ac_pad_socket_main, (void *)sock);
    pthread_detach(th);

    // 游戏只绑定 GCControllerDidConnect/Disconnect 两个通知（实测无 GCController 类符号），
    // 靠通知拿 note.object。启动阶段未知何时注册观察者，故错峰多发几次（同一对象，重复无害）。
    static const double kDelays[] = {3, 8, 15, 25, 40, 60};
    for (int i = 0; i < (int)(sizeof kDelays / sizeof kDelays[0]); i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDelays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"GCControllerDidConnectNotification" object:gFakePad];
            ac_log("pad: 已发 GCControllerDidConnectNotification (%.0f s)", kDelays[i]);
        });
    }
    ac_log("pad: 伪造手柄已安装（vendor=AC Virtual Pad）");
}

// ---------------- 纹理 usage 统计 / 保住 Apple GPU 无损压缩 ----------------
// Apple GPU 的 lossless compression 在以下情况被关闭：
//   ① usage 含 MTLTextureUsageShaderWrite      —— 需要可写，放弃压缩
//   ② usage 含 MTLTextureUsagePixelFormatView  —— 同一内存要以多种格式解释
//   ③ storageMode 非 private                   —— CPU 可访问，绕过压缩
// 前两条是引擎最常见的"无脑加 flag"来源。本段先只统计（AC_TEXSTATS=1），
// 清理默认关（AC_TEXCLEAN / AC_TEXCLEAN_VIEW），便于 A/B。

#define AC_TEX_BUCKETS 8

typedef struct {
    int count;
    long long bytes;
} ACTexBucket;

static ACTexBucket gTexBuckets[AC_TEX_BUCKETS];
static const char *kTexBucketName[AC_TEX_BUCKETS] = {
    "read-only", "read+rt", "shaderWrite", "pixelFmtView",
    "write+view", "unknown", "rt-only", "other"
};

static int gTexStats = 0;
static int gTexClean = 0;
static int gTexCleanView = 0;
static int gTexCount = 0;
static long long gTexBytes = 0;
static int gTexNonPrivate = 0;
static int gTexCleanHits = 0;
static time_t gTexLastDump = 0;

// ---- heap 归属统计：容量、placement 纹理字节、按 heap 实例归属 ----
static int gHeapCount = 0;                   // 已创建的 heap 数
static long long gHeapCapBytes = 0;          // 所有 heap 的容量之和
static long long gHeapTexBytes = 0;          // 落在 heap 里的纹理字节（按描述符估算）
static int gHeapTexCount = 0;
static NSMutableSet *gHeapClassesDone = nil; // 已挂钩的 heap 具体类（允许出现多个）
static NSHashTable *gHeaps = nil;            // 弱引用，dump 时遍历存活 heap
static pthread_mutex_t gTexLock = PTHREAD_MUTEX_INITIALIZER;
static char kACHeapAccKey;                   // 关联对象：该 heap 上累计的纹理字节
static char kACHeapBufAccKey;                // 关联对象：该 heap 上累计的 buffer 字节
static int gHeapBufCount = 0;
static long long gHeapBufBytes = 0;
static char kACHeapBufOffMapKey;             // 关联对象：该 heap 上 offset→len 映射（去重口径）

// 通用累加：把 bytes 记到 heap 的指定关联键上（纹理与 buffer 分开记，才能看出谁占的）
static void ac_heap_accum_add_key(id heap, void *key, long long bytes)
{
    if (!heap || bytes <= 0)
        return;
    NSNumber *cur = objc_getAssociatedObject(heap, key);
    objc_setAssociatedObject(heap, key, @(cur.longLongValue + bytes),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 峰值与最大单纹理：footprint 逼近 working set 才是真卡顿源，平均值会掩盖它
#define AC_TEX_TOP_N 8
typedef struct {
    long long bytes;
    unsigned w, h, depth, fmt;
    int bucket;
} ACTexBig;
static ACTexBig gTexTop[AC_TEX_TOP_N];
static int gTexTopCount = 0;
static double gPeakFootprintMB = 0;
static long long gTexNoteSeq = 0;

// 存活资源：弱引用表保证不延长生命周期，dump 时用 allocatedSize 求真实驻留
static NSHashTable *gLiveTex = nil;
static NSHashTable *gLiveBuf = nil;
static char kACLiveBucketKey;   // 关联对象：该纹理创建时所属 bucket
static char kACLiveBytesKey;    // 关联对象：该纹理按描述符估算的字节

static int ac_tex_bucket(MTLTextureUsage u);
static unsigned ac_tex_bpp(MTLPixelFormat f);
static long long ac_tex_aligned_bytes(MTLTextureDescriptor *td);
static char kACBufLenKey;       // 关联对象：buffer 的请求长度（dump 在前，先声明）
static char kACBufDevKey;       // 关联对象：该 buffer 由 device 直接创建（非 heap 内）
static char kACTexDevKey;       // 关联对象：该纹理由 device 直接创建（非 heap 内）

static void ac_live_register_texture(id tex, id desc)
{
    if (!tex || !desc)
        return;
    MTLTextureDescriptor *td = (MTLTextureDescriptor *)desc;
    int b = ac_tex_bucket(td.usage);
    objc_setAssociatedObject(tex, &kACLiveBucketKey, @(b), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 按 Metal 的对齐口径记账：placement heap 内资源的 allocatedSize 会返回整块 heap，
    // 而 w*h*bpp 会低估行对齐/填充，所以用 heapTextureSizeAndAlign。
    long long bytes = ac_tex_aligned_bytes(td);
    objc_setAssociatedObject(tex, &kACLiveBytesKey, @(bytes), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    pthread_mutex_lock(&gTexLock);
    if (!gLiveTex)
        gLiveTex = [NSHashTable weakObjectsHashTable];
    [gLiveTex addObject:tex];
    pthread_mutex_unlock(&gTexLock);
}

static void ac_live_register_buffer(id buf)
{
    if (!buf)
        return;
    pthread_mutex_lock(&gTexLock);
    if (!gLiveBuf)
        gLiveBuf = [NSHashTable weakObjectsHashTable];
    [gLiveBuf addObject:buf];
    pthread_mutex_unlock(&gTexLock);
}

static void ac_tex_top_consider(long long bytes, unsigned w, unsigned h, unsigned depth,
                                unsigned fmt, int bucket)
{
    // 只在能进前 N 时做插入，保持按 bytes 降序
    if (gTexTopCount == AC_TEX_TOP_N && bytes <= gTexTop[AC_TEX_TOP_N - 1].bytes)
        return;
    int pos = gTexTopCount < AC_TEX_TOP_N ? gTexTopCount : AC_TEX_TOP_N - 1;
    while (pos > 0 && gTexTop[pos - 1].bytes < bytes) {
        gTexTop[pos] = gTexTop[pos - 1];
        pos--;
    }
    gTexTop[pos] = (ACTexBig){bytes, w, h, depth, fmt, bucket};
    if (gTexTopCount < AC_TEX_TOP_N)
        gTexTopCount++;
}

// 每 256 次采样一次 footprint（syscall 不进热路径）
static void ac_tex_sample_footprint(void)
{
    if (++gTexNoteSeq % 256 != 0)
        return;
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS)
        return;
    double mb = vi.phys_footprint / 1048576.0;
    if (mb > gPeakFootprintMB)
        gPeakFootprintMB = mb;
}

// 用 Metal 自己的对齐口径算实际占用：heapTextureSizeAndAlign 会算上行对齐/填充，
// 比 w*h*bpp 更接近真实显存。拿不到设备或调用失败时才回退到描述符估算。
static long long ac_tex_aligned_bytes(MTLTextureDescriptor *td)
{
    if (gDev) {
        @try {
            MTLSizeAndAlign sa = [gDev heapTextureSizeAndAlignWithDescriptor:td];
            if (sa.size > 0)
                return (long long)sa.size;
        } @catch (NSException *e) {
        }
    }
    return (long long)td.width * (long long)td.height
         * (long long)(td.depth ? td.depth : 1)
         * (long long)(td.arrayLength ? td.arrayLength : 1)
         * (long long)ac_tex_bpp(td.pixelFormat);
}

static long long ac_buf_aligned_bytes(NSUInteger len, MTLResourceOptions opt)
{
    if (gDev && len > 0) {
        @try {
            MTLSizeAndAlign sa = [gDev heapBufferSizeAndAlignWithLength:len options:opt];
            if (sa.size > 0)
                return (long long)sa.size;
        } @catch (NSException *e) {
        }
    }
    return (long long)len;
}

static unsigned ac_tex_bpp(MTLPixelFormat f)
{
    switch (f) {
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm:
    case MTLPixelFormatR8Uint:  case MTLPixelFormatR8Sint:
    case MTLPixelFormatA8Unorm:
        return 1;
    case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm:
    case MTLPixelFormatR16Float: case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRG8Snorm: case MTLPixelFormatDepth16Unorm:
        return 2;
    case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float:
    case MTLPixelFormatRG32Uint:    case MTLPixelFormatRGBA32Uint:
        return 8;
    case MTLPixelFormatRGBA32Float:
        return 16;
    default:
        return 4;   // BGRA8 / RGBA8 / RGB10A2 / R32Float / D32 等
    }
}

static int ac_tex_bucket(MTLTextureUsage u)
{
    if (u == MTLTextureUsageUnknown)
        return 5;
    int w = (u & MTLTextureUsageShaderWrite) != 0;
    int v = (u & MTLTextureUsagePixelFormatView) != 0;
    int r = (u & MTLTextureUsageRenderTarget) != 0;
    int s = (u & MTLTextureUsageShaderRead) != 0;
    if (w && v) return 4;
    if (w)      return 2;
    if (v)      return 3;
    if (r && s) return 1;
    if (r)      return 6;
    if (s)      return 0;
    return 7;
}

static void ac_tex_dump(void)
{
    char path[512];
    const char *home = getenv("HOME");
    snprintf(path, sizeof path, "%s/Library/Caches/ac-inject/texstats-%d.txt",
             home ? home : "/tmp", (int)getpid());
    FILE *f = fopen(path, "w");

    ac_stats_emit(stderr, f,
                  "TEXSTATS total=%d bytes=%.1fMB nonprivate=%d cleaned=%d flags(cleanW=%d cleanView=%d)\n",
                  gTexCount, (double)gTexBytes / 1048576.0, gTexNonPrivate,
                  gTexCleanHits, gTexClean, gTexCleanView);
    // VRAM 口径：Metal 真正分配的字节 vs 系统给本进程推荐的 working set 上限
    task_vm_info_data_t vi;
    mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
    double fpMB = -1;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vn) == KERN_SUCCESS)
        fpMB = vi.phys_footprint / 1048576.0;
    ac_stats_emit(stderr, f,
                  "TEXSTATS vram metal_alloc=%.1fMB max_working_set=%.1fMB footprint=%.1fMB peak_footprint=%.1fMB\n",
                  gDev ? gDev.currentAllocatedSize / 1048576.0 : -1,
                  gDev ? gDev.recommendedMaxWorkingSetSize / 1048576.0 : -1, fpMB,
                  gPeakFootprintMB);

    // heap 归属：容量 vs 其中 placement 纹理占了多少，够不够撑满一眼可见
    pthread_mutex_lock(&gTexLock);
    int heapN = gHeapCount;
    long long heapCap = gHeapCapBytes;
    long long heapTex = gHeapTexBytes;
    int heapTexN = gHeapTexCount;
    NSArray *liveHeaps = gHeaps ? gHeaps.allObjects : @[];
    pthread_mutex_unlock(&gTexLock);
    // Metal 侧的权威口径：usedSize 是 heap 里真实已分配字节（不用描述符估算）
    long long heapUsed = 0, heapLiveCap = 0;
    for (id<MTLHeap> h in liveHeaps) {
        heapUsed += (long long)h.usedSize;
        heapLiveCap += (long long)h.size;
    }
    // 注意口径：placement_tex 是**累计分配量**（纹理反复创建销毁会一直累加），
    // 不能除以 heap 容量，所以不输出 util；想看驻留请用 metal_alloc / footprint。
    ac_stats_emit(stderr, f,
                  "TEXSTATS heap count=%d cap_cum=%.1fMB tex_cum=%d/%.1fMB buf_cum=%d/%.1fMB live=%lu\n",
                  heapN, (double)heapCap / 1048576.0, heapTexN,
                  (double)heapTex / 1048576.0, gHeapBufCount,
                  (double)gHeapBufBytes / 1048576.0, (unsigned long)liveHeaps.count);
    // usedSize 对 placement heap（type=1）不统计，恒为 0，所以只在有值时才报填充率
    if (heapUsed > 0)
        ac_stats_emit(stderr, f,
                      "TEXSTATS heap used_total=%.1fMB live_cap=%.1fMB fill=%.1f%%\n",
                      (double)heapUsed / 1048576.0, (double)heapLiveCap / 1048576.0,
                      heapLiveCap > 0 ? 100.0 * (double)heapUsed / (double)heapLiveCap : 0.0);
    else
        ac_stats_emit(stderr, f,
                      "TEXSTATS heap used_total=n/a live_cap=%.1fMB (placement heap 不报 usedSize)\n",
                      (double)heapLiveCap / 1048576.0);
    // 每个存活 heap 一行（按占用倒序，最多 10 个），用于定位"哪个 heap 吞了显存"
    NSMutableArray *rows = [NSMutableArray array];
    for (id<MTLHeap> h in liveHeaps) {
        NSNumber *accT = objc_getAssociatedObject(h, &kACHeapAccKey);
        long long b = accT ? accT.longLongValue : 0;
        // buffer 用 offset→len 的去重口径：同一次分配被记两遍时这里会收敛回真实值
        NSDictionary *bm = objc_getAssociatedObject(h, &kACHeapBufOffMapKey);
        long long bb = 0, maxEnd = 0;
        int nb = 0;
        for (NSNumber *k in bm) {
            long long o = k.longLongValue, l = [bm[k] longLongValue];
            bb += l;
            nb++;
            if (o + l > maxEnd)
                maxEnd = o + l;
        }
        [rows addObject:@[@(b), @(h.size), @(h.usedSize), @(h.type), @(h.storageMode), @(bb),
                          @(maxEnd), @(nb)]];
    }
    [rows sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [b[1] compare:a[1]];
    }];
    int shown = 0, overCount = 0;
    for (NSArray *r in rows) {
        if (shown++ >= 10)
            break;
        long long cap = [r[1] longLongValue], bb = [r[5] longLongValue];
        long long maxEnd = [r[6] longLongValue];
        // 自洽校验：offset+len 的最大值不能超过容量；bytes 之和也不应超过容量
        const char *flag = "";
        if (maxEnd > cap || bb > cap) {
            flag = " OVER";
            overCount++;
        }
        ac_stats_emit(stderr, f,
                      "TEXSTATS heaprow cap=%.1fMB tex=%.1fMB buf=%.1fMB n=%ld maxend=%.1fMB type=%ld storage=%ld%s\n",
                      cap / 1048576.0, [r[0] longLongValue] / 1048576.0, bb / 1048576.0,
                      (long)[r[7] integerValue], maxEnd / 1048576.0,
                      (long)[r[3] integerValue], (long)[r[4] integerValue], flag);
    }
    if (overCount)
        ac_stats_emit(stderr, f,
                      "TEXSTATS heaprow warn: %d/%d 个 heap 的 buffer 记账超过容量，口径仍不可信\n",
                      overCount, shown);
    // 存活资源：这才是"5393 MB 到底是谁"的答案（allocatedSize 为 Metal 真实占用）
    long long liveTexBytes = 0, liveBufBytes = 0;
    long long liveByBucket[AC_TEX_BUCKETS];
    int liveByBucketCount[AC_TEX_BUCKETS];
    memset(liveByBucket, 0, sizeof liveByBucket);
    memset(liveByBucketCount, 0, sizeof liveByBucketCount);
    int liveTexCount = 0, liveBufCount = 0;
    pthread_mutex_lock(&gTexLock);
    NSArray *liveTexArr = gLiveTex ? gLiveTex.allObjects : @[];
    NSArray *liveBufArr = gLiveBuf ? gLiveBuf.allObjects : @[];
    pthread_mutex_unlock(&gTexLock);
    long long devTexBytes = 0;
    int devTexCount = 0;
    for (id<MTLTexture> t in liveTexArr) {
        NSNumber *lb = objc_getAssociatedObject(t, &kACLiveBytesKey);
        long long sz = lb ? lb.longLongValue : (long long)t.allocatedSize;
        liveTexCount++;
        liveTexBytes += sz;
        if (objc_getAssociatedObject(t, &kACTexDevKey)) {
            devTexBytes += sz;
            devTexCount++;
        }
        NSNumber *bk = objc_getAssociatedObject(t, &kACLiveBucketKey);
        int b = bk ? bk.intValue : AC_TEX_BUCKETS - 1;
        if (b < 0 || b >= AC_TEX_BUCKETS)
            b = AC_TEX_BUCKETS - 1;
        liveByBucket[b] += sz;
        liveByBucketCount[b]++;
    }
    for (id<MTLBuffer> buf in liveBufArr) {
        // 只累计 device 直接创建的 buffer：heap 内的内存已含在 heap 容量里，再加一遍就是重复
        if (!objc_getAssociatedObject(buf, &kACBufDevKey))
            continue;
        liveBufCount++;
        NSNumber *ln = objc_getAssociatedObject(buf, &kACBufLenKey);
        liveBufBytes += ln ? ln.longLongValue : (long long)buf.allocatedSize;
    }
    // heap 内 buffer：按各 heap 的 offset→len 去重求和（仅作信息，不参与 other 计算）
    long long heapBufLive = 0;
    int heapBufLiveN = 0;
    for (id<MTLHeap> h in liveHeaps) {
        NSDictionary *bm = objc_getAssociatedObject(h, &kACHeapBufOffMapKey);
        for (NSNumber *k in bm) {
            heapBufLive += [bm[k] longLongValue];
            heapBufLiveN++;
        }
    }
    // 口径修正：heap 容量本身就占着 metal_alloc，其中放什么不再额外计入。
    // 所以 other = metal_alloc - heap 容量 - heap 外的纹理/buffer（device 直建）。
    long long otherBytes = gDev ? (gDev.currentAllocatedSize - heapLiveCap - devTexBytes
                                   - liveBufBytes) : -1;
    char otherStr[64];
    if (otherBytes < 0)
        snprintf(otherStr, sizeof otherStr, "n/a(仍重复)");
    else
        snprintf(otherStr, sizeof otherStr, "%.1fMB", otherBytes / 1048576.0);
    ac_stats_emit(stderr, f,
                  "TEXSTATS live metal_alloc=%.1fMB heap_cap=%.1fMB dev_tex=%d/%.1fMB dev_buf=%d/%.1fMB other=%s\n",
                  gDev ? gDev.currentAllocatedSize / 1048576.0 : -1,
                  heapLiveCap / 1048576.0, devTexCount, (double)devTexBytes / 1048576.0,
                  liveBufCount, (double)liveBufBytes / 1048576.0, otherStr);
    ac_stats_emit(stderr, f,
                  "TEXSTATS live inside_heap tex_all=%.1fMB buf_all=%.1fMB (已含在 heap_cap 内，勿重复相加)\n",
                  (double)liveTexBytes / 1048576.0, (double)heapBufLive / 1048576.0);
    for (int i = 0; i < AC_TEX_BUCKETS; i++) {
        if (!liveByBucketCount[i])
            continue;
        ac_stats_emit(stderr, f, "TEXSTATS live bucket=%s count=%d bytes=%.1fMB\n",
                      kTexBucketName[i], liveByBucketCount[i],
                      (double)liveByBucket[i] / 1048576.0);
    }
    // 最大的单个纹理：常驻占用到底被谁吃掉，看这里比看 bucket 更直接
    for (int i = 0; i < gTexTopCount; i++) {
        ac_stats_emit(stderr, f,
                      "TEXSTATS big tex=%.1fMB %ux%u depth=%u fmt=%u bucket=%s\n",
                      (double)gTexTop[i].bytes / 1048576.0, gTexTop[i].w, gTexTop[i].h,
                      gTexTop[i].depth, gTexTop[i].fmt,
                      kTexBucketName[gTexTop[i].bucket]);
    }
    for (int i = 0; i < AC_TEX_BUCKETS; i++) {
        if (!gTexBuckets[i].count)
            continue;
        ac_stats_emit(stderr, f, "TEXSTATS bucket=%s count=%d bytes=%.1fMB\n",
                      kTexBucketName[i], gTexBuckets[i].count,
                      (double)gTexBuckets[i].bytes / 1048576.0);
    }
    if (f)
        fclose(f);
}

static void ac_tex_maybe_dump(void)
{
    time_t now = time(NULL);
    if (now - gTexLastDump < 10)
        return;
    gTexLastDump = now;
    ac_tex_dump();
}

// 统计/清理的共用实现：各创建入口都先过这里；返回按描述符估算的字节数
static long long ac_tex_note(id desc)
{
    if (!desc)
        return 0;
    MTLTextureDescriptor *td = (MTLTextureDescriptor *)desc;
    MTLTextureUsage u = td.usage;
    MTLPixelFormat fmt = td.pixelFormat;
    NSUInteger w = td.width, h = td.height, d = td.depth;
    NSUInteger arr = td.arrayLength;
    MTLStorageMode sm = td.storageMode;
    long long bytes = ac_tex_aligned_bytes(td);

    int b = ac_tex_bucket(u);
    pthread_mutex_lock(&gTexLock);
    gTexBuckets[b].count++;
    gTexBuckets[b].bytes += bytes;
    gTexCount++;
    gTexBytes += bytes;
    if (sm != MTLStorageModePrivate)
        gTexNonPrivate++;
    ac_tex_top_consider(bytes, (unsigned)w, (unsigned)h, (unsigned)d, (unsigned)fmt, b);
    pthread_mutex_unlock(&gTexLock);
    ac_tex_sample_footprint();

    MTLTextureUsage nu = u;
    if (gTexClean && (u & MTLTextureUsageShaderWrite)) {
        nu &= ~MTLTextureUsageShaderWrite;
        gTexCleanHits++;
        ac_log("tex: 清 ShaderWrite fmt=%lu %lux%lu usage=0x%lx",
              (unsigned long)fmt, (unsigned long)w, (unsigned long)h, (unsigned long)u);
    } else if (gTexCleanView && (u & MTLTextureUsagePixelFormatView)) {
        nu &= ~MTLTextureUsagePixelFormatView;
        gTexCleanHits++;
        ac_log("tex: 清 PixelFormatView fmt=%lu %lux%lu usage=0x%lx",
              (unsigned long)fmt, (unsigned long)w, (unsigned long)h, (unsigned long)u);
    }
    if (nu != u)
        td.usage = nu;

    ac_tex_maybe_dump();
    return bytes;
}

typedef id (*NewTexDescFn)(id, SEL, id);
static NewTexDescFn g_origNewTexDesc = NULL;

static id hook_new_texture_desc(id self, SEL _cmd, id desc)
{
    ac_tex_note(desc);
    id tex = g_origNewTexDesc(self, _cmd, desc);
    ac_live_register_texture(tex, desc);
    if (tex)
        objc_setAssociatedObject(tex, &kACTexDevKey, @1, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return tex;
}

// device 侧：带 IOSurface / 共享纹理的变体
typedef id (*NewTexIOSurfaceFn)(id, SEL, id, void *, NSUInteger);
static NewTexIOSurfaceFn g_origNewTexIOS = NULL;

static id hook_new_texture_iosurface(id self, SEL _cmd, id desc, void *surf, NSUInteger plane)
{
    ac_tex_note(desc);
    id tex = g_origNewTexIOS(self, _cmd, desc, surf, plane);
    ac_live_register_texture(tex, desc);
    if (tex)
        objc_setAssociatedObject(tex, &kACTexDevKey, @1, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return tex;
}

typedef id (*NewSharedTexFn)(id, SEL, id);
static NewSharedTexFn g_origNewSharedTex = NULL;

static id hook_new_shared_texture(id self, SEL _cmd, id desc)
{
    ac_tex_note(desc);
    id tex = g_origNewSharedTex(self, _cmd, desc);
    ac_live_register_texture(tex, desc);
    if (tex)
        objc_setAssociatedObject(tex, &kACTexDevKey, @1, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return tex;
}

// heap 侧：引擎实际走的就是这里。多个 heap 具体类各自保存自己的原始 IMP，
// 所以用「类对象上的关联对象」存 IMP，而不是一个全局变量（否则第二个类会调错原实现）。
typedef id (*HeapNewTexFn)(id, SEL, id);
typedef id (*HeapNewTexOffFn)(id, SEL, id, NSUInteger);
static char kACHeapOrigKey;
static char kACHeapOrigOffKey;

static void ac_heap_note_text(id heap, id desc, long long bytes);
static void ac_heap_note_buffer(id heap, long long bytes);
static void ac_heap_note_buffer_off(id heap, NSUInteger off, NSUInteger len, void **mapKey);

static id hook_heap_texture(id self, SEL _cmd, id desc)
{
    long long bytes = ac_tex_note(desc);
    ac_heap_note_text(self, desc, bytes);
    NSValue *v = objc_getAssociatedObject(object_getClass(self), &kACHeapOrigKey);
    HeapNewTexFn orig = v ? (HeapNewTexFn)[v pointerValue] : NULL;
    id tex = orig ? orig(self, _cmd, desc) : nil;
    ac_live_register_texture(tex, desc);
    return tex;
}

static id hook_heap_texture_offset(id self, SEL _cmd, id desc, NSUInteger off)
{
    long long bytes = ac_tex_note(desc);
    ac_heap_note_text(self, desc, bytes);
    NSValue *v = objc_getAssociatedObject(object_getClass(self), &kACHeapOrigOffKey);
    HeapNewTexOffFn orig = v ? (HeapNewTexOffFn)[v pointerValue] : NULL;
    id tex = orig ? orig(self, _cmd, desc, off) : nil;
    ac_live_register_texture(tex, desc);
    return tex;
}

// buffer 侧：VRAM 里除了纹理还有顶点/索引/常量缓冲，不统计就永远算不平账
typedef id (*NewBufFn)(id, SEL, NSUInteger, MTLResourceOptions);
static NewBufFn g_origDevBuf = NULL;
static char kACHeapOrigBufKey;
// placement heap 里的 buffer，allocatedSize 返回的是**整个 heap** 的大小（实测 608MB 的 heap
// 里两个 buffer 各报 608MB），拿它累加会重复计数并把 other 算成负数。所以按请求长度记账。
// （kACBufLenKey 已在文件上方声明）

static void ac_note_buf_len(id buf, NSUInteger len)
{
    if (buf)
        objc_setAssociatedObject(buf, &kACBufLenKey, @((long long)len),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 非 offset 版内部会调 offset 版（两个 hook 串在同一次调用上），
// 用「是否已记账」标记去重，否则同一个 buffer 会被记两遍。
static int ac_buf_note_once(id buf, NSUInteger len)
{
    if (!buf)
        return 0;
    if (objc_getAssociatedObject(buf, &kACBufLenKey))
        return 0;
    ac_note_buf_len(buf, len);
    return 1;
}

static long long ac_buf_bytes(id buf, NSUInteger fallbackLen)
{
    NSNumber *ln = buf ? objc_getAssociatedObject(buf, &kACBufLenKey) : nil;
    if (ln)
        return ln.longLongValue;
    return (long long)fallbackLen;
}

static id hook_new_buffer_len(id self, SEL _cmd, NSUInteger len, MTLResourceOptions opt)
{
    id buf = g_origDevBuf(self, _cmd, len, opt);
    ac_note_buf_len(buf, len);
    if (buf)
        objc_setAssociatedObject(buf, &kACBufDevKey, @1, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ac_live_register_buffer(buf);
    return buf;
}

static id hook_heap_buffer_len(id self, SEL _cmd, NSUInteger len, MTLResourceOptions opt)
{
    NSValue *v = objc_getAssociatedObject(object_getClass(self), &kACHeapOrigBufKey);
    NewBufFn orig = v ? (NewBufFn)[v pointerValue] : NULL;
    id buf = orig ? orig(self, _cmd, len, opt) : nil;
    ac_live_register_buffer(buf);
    if (ac_buf_note_once(buf, len))
        ac_heap_note_buffer(self, (long long)len);
    return buf;
}

// placement heap 上引擎用的是带 offset 的变体，不挂这条 buffer 统计永远是 0
typedef id (*HeapNewBufOffFn)(id, SEL, NSUInteger, MTLResourceOptions, NSUInteger);
static char kACHeapOrigBufOffKey;

static id hook_heap_buffer_len_off(id self, SEL _cmd, NSUInteger len, MTLResourceOptions opt,
                                   NSUInteger off)
{
    NSValue *v = objc_getAssociatedObject(object_getClass(self), &kACHeapOrigBufOffKey);
    HeapNewBufOffFn orig = v ? (HeapNewBufOffFn)[v pointerValue] : NULL;
    id buf = orig ? orig(self, _cmd, len, opt, off) : nil;
    ac_live_register_buffer(buf);
    if (ac_buf_note_once(buf, len)) {
        ac_heap_note_buffer(self, (long long)len);                 // 累计口径
        ac_heap_note_buffer_off(self, off, len, (void **)&kACHeapBufOffMapKey);  // 去重口径
    }
    return buf;
}

// 把 placement 纹理按字节记到所属 heap 上（弱引用表 + 关联对象，无强持有）
static void ac_heap_note_text(id heap, id desc, long long bytes)
{
    if (!heap || !desc || bytes <= 0)
        return;
    pthread_mutex_lock(&gTexLock);
    gHeapTexCount++;
    gHeapTexBytes += bytes;
    if (!gHeaps)
        gHeaps = [NSHashTable weakObjectsHashTable];
    [gHeaps addObject:heap];
    pthread_mutex_unlock(&gTexLock);
    ac_heap_accum_add_key(heap, &kACHeapAccKey, bytes);
}

// 把 placement buffer 按字节记到所属 heap 上：heap 里除了纹理还有 buffer，
// 不分开记就无法判断"608 MB 的 heap 是装满 buffer 还是空预留"。
static void ac_heap_note_buffer(id heap, long long bytes)
{
    if (!heap || bytes <= 0)
        return;
    pthread_mutex_lock(&gTexLock);
    gHeapBufCount++;
    gHeapBufBytes += bytes;
    if (!gHeaps)
        gHeaps = [NSHashTable weakObjectsHashTable];
    [gHeaps addObject:heap];
    pthread_mutex_unlock(&gTexLock);
    ac_heap_accum_add_key(heap, &kACHeapBufAccKey, bytes);
}

// 按 offset 记账：placement heap 里每个资源占唯一 offset，同一 offset 覆盖即去重，
// 这样"同一次分配被两个 hook 各记一遍"或"引擎按整块 heap 申请 buffer"都能分辨出来。
static void ac_heap_note_buffer_off(id heap, NSUInteger off, NSUInteger len, void **mapKey)
{
    if (!heap || len == 0)
        return;
    pthread_mutex_lock(&gTexLock);
    NSMutableDictionary *m = objc_getAssociatedObject(heap, mapKey);
    if (!m) {
        m = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(heap, mapKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    m[@(off)] = @((long long)len);
    if (!gHeaps)
        gHeaps = [NSHashTable weakObjectsHashTable];
    [gHeaps addObject:heap];
    pthread_mutex_unlock(&gTexLock);
}

// 每出现一个新的 heap 具体类就补挂一次（引擎可能有多个子类）
typedef id (*NewHeapFn)(id, SEL, id);
static NewHeapFn g_origNewHeap = NULL;

static void ac_heap_hook_if_needed(id heap)
{
    Class hc = object_getClass(heap);
    NSString *name = @(class_getName(hc));
    pthread_mutex_lock(&gTexLock);
    BOOL seen = [gHeapClassesDone containsObject:name];
    if (!seen) {
        if (!gHeapClassesDone)
            gHeapClassesDone = [NSMutableSet set];
        [gHeapClassesDone addObject:name];
    }
    pthread_mutex_unlock(&gTexLock);
    if (seen)
        return;

    IMP o1 = NULL, o2 = NULL;
    ac_hook_method(hc, NO, @selector(newTextureWithDescriptor:),
                   (IMP)hook_heap_texture, &o1);
    if (o1)
        objc_setAssociatedObject(hc, &kACHeapOrigKey, [NSValue valueWithPointer:o1],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ac_hook_method(hc, NO, @selector(newTextureWithDescriptor:offset:),
                   (IMP)hook_heap_texture_offset, &o2);
    if (o2)
        objc_setAssociatedObject(hc, &kACHeapOrigOffKey, [NSValue valueWithPointer:o2],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    IMP o3 = NULL;
    ac_hook_method(hc, NO, @selector(newBufferWithLength:options:),
                   (IMP)hook_heap_buffer_len, &o3);
    if (o3)
        objc_setAssociatedObject(hc, &kACHeapOrigBufKey, [NSValue valueWithPointer:o3],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    IMP o4 = NULL;
    ac_hook_method(hc, NO, @selector(newBufferWithLength:options:offset:),
                   (IMP)hook_heap_buffer_len_off, &o4);
    if (o4)
        objc_setAssociatedObject(hc, &kACHeapOrigBufOffKey, [NSValue valueWithPointer:o4],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ac_log("tex: heap 类 %s 已挂（desc=%s offset=%s buffer=%s bufferOff=%s）", class_getName(hc),
           o1 ? "ok" : "miss", o2 ? "ok" : "miss", o3 ? "ok" : "miss", o4 ? "ok" : "miss");
}

static id hook_new_heap(id self, SEL _cmd, id desc)
{
    id heap = g_origNewHeap(self, _cmd, desc);
    if (heap) {
        NSUInteger cap = ((id<MTLHeap>)heap).size;
        pthread_mutex_lock(&gTexLock);
        gHeapCount++;
        gHeapCapBytes += (long long)cap;
        if (!gHeaps)
            gHeaps = [NSHashTable weakObjectsHashTable];
        [gHeaps addObject:heap];
        pthread_mutex_unlock(&gTexLock);
        ac_heap_hook_if_needed(heap);
    }
    return heap;
}

static void ac_tex_install(Class devCls)
{
    IMP o = NULL;
    ac_hook_method(devCls, NO, @selector(newTextureWithDescriptor:),
                   (IMP)hook_new_texture_desc, &o);
    g_origNewTexDesc = (NewTexDescFn)o;

    IMP oIOS = NULL;
    ac_hook_method(devCls, NO, @selector(newTextureWithDescriptor:iosurface:plane:),
                   (IMP)hook_new_texture_iosurface, &oIOS);
    g_origNewTexIOS = (NewTexIOSurfaceFn)oIOS;

    IMP oShared = NULL;
    ac_hook_method(devCls, NO, @selector(newSharedTextureWithDescriptor:),
                   (IMP)hook_new_shared_texture, &oShared);
    g_origNewSharedTex = (NewSharedTexFn)oShared;

    IMP oHeap = NULL;
    ac_hook_method(devCls, NO, @selector(newHeapWithDescriptor:),
                   (IMP)hook_new_heap, &oHeap);
    g_origNewHeap = (NewHeapFn)oHeap;

    IMP oBuf = NULL;
    ac_hook_method(devCls, NO, @selector(newBufferWithLength:options:),
                   (IMP)hook_new_buffer_len, &oBuf);
    g_origDevBuf = (NewBufFn)oBuf;

    ac_log("tex: 已挂 device(desc=%s iosurf=%s shared=%s heap=%s) stats=%d cleanW=%d cleanView=%d",
           o ? "ok" : "miss", oIOS ? "ok" : "miss", oShared ? "ok" : "miss",
           oHeap ? "ok" : "miss", gTexStats, gTexClean, gTexCleanView);
}

// ---------------- 安装 ----------------

__attribute__((constructor))
static void ac_init(void)
{

    gProfile = ac_env_on("AC_PROFILE", 1);
    gForceScale = ac_env_on("AC_FORCE_SCALE", 1);
    // AC_RENDER_SCALE=0.75 → drawable 像素量降到 56%（显存/带宽同比降，画面略软）
    {
        const char *rs = getenv("AC_RENDER_SCALE");
        if (rs && *rs) {
            double v = atof(rs);
            if (v > 0.1 && v <= 2.0)
                gRenderScale = v;
        }
    }
    gPipelineCache = ac_env_on("AC_PIPELINE_CACHE", 1);
    gFG = ac_env_on("AC_FG", 0);
    gOffline = ac_env_on("AC_OFFLINE", 0);
    gCursorGuard = ac_env_on("AC_CURSOR_GUARD", 1);
    gBenchAuto = ac_env_on("AC_BENCH", 0);
    if (gBenchAuto)
        gBenchSince = time(NULL);
    // AC_EXEC_BENCH=秒：到点后直接用 FindActionById + exec 执行 BenchmarkStart
    {
        const char *v = getenv("AC_EXEC_BENCH");
        if (v && v[0]) {
            double t = atof(v);
            if (t <= 0)
                t = 25.0;
            ac_log("exec-bench: 将在 %.0f 秒后尝试执行 BenchmarkStart", t);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                ac_bench_exec_try();
            });
        }
    }
    gTraceTrigger = ac_env_on("AC_TRACE_TRIGGER", 0);
    gTraceLoader = ac_env_on("AC_TRACE_LOADER", 0);
    gTraceFile = ac_env_on("AC_TRACE_FILE", 0);
    gProbeAction = ac_env_on("AC_PROBE_ACTION", 0);
    gTexStats = ac_env_on("AC_TEXSTATS", 0);
    gTexClean = ac_env_on("AC_TEXCLEAN", 0);
    gTexCleanView = ac_env_on("AC_TEXCLEAN_VIEW", 0);
    if (ac_env_on("AC_PAD", 0))
        ac_pad_install();
    if (gTraceFile) {
        void *p = dlsym(RTLD_NEXT, "openat");
        if (p && p != (void *)(uintptr_t)&ac_openat)
            ac_real_openat = (int (*)(int, const char *, int, ...))p;
        // fopen 不再 interpose（dlsym 拿不到真实现，open+fdopen 兜底会改变缓冲语义）
        ac_log("trace-file: openat=%d", ac_real_openat ? 1 : 0);
    }
    gWarmStatsStartEpoch = time(NULL);

    gPipeDurCap = 65536;
    gPipeDurUs = (unsigned int *)calloc((size_t)gPipeDurCap, sizeof(unsigned int));

    ac_log("inject init profile=%d forceScale=%d pipelineCache=%d fg=%d",
           gProfile, gForceScale, gPipelineCache, gFG);
    if (gFG)
        ac_log("AC_FG=1 帧生成已启用（实验：interpolator + 双 present，默认关）");

    dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY);

    gDev = MTLCreateSystemDefaultDevice();
    if (!gDev) {
        ac_log("没有 Metal 设备");
        return;
    }

    // 步骤 1：管线归档 + 编译耗时
    if (gPipelineCache) {
        ac_archive_ensure();
        Class devCls = object_getClass(gDev);
        IMP orig = NULL;
        ac_hook_method(devCls, NO, @selector(newRenderPipelineStateWithDescriptor:error:),
                       (IMP)hook_render_pipeline, &orig);
        g_origRenderPipe = (RenderPipeFn)orig;
        if (!orig)
            ac_log("renderPipeline 钩子安装失败");
        IMP orig2 = NULL;
        ac_hook_method(devCls, NO, @selector(newComputePipelineStateWithDescriptor:error:),
                       (IMP)hook_compute_pipeline, &orig2);
        g_origComputePipe = (ComputePipeFn)orig2;
        if (!orig2)
            ac_log("computePipeline 钩子安装失败（可能走的是别的变体）");

        IMP origMesh = NULL;
        ac_hook_method(devCls, NO,
                       @selector(newRenderPipelineStateWithMeshDescriptor:options:reflection:error:),
                       (IMP)hook_mesh_pipeline, &origMesh);
        g_origMeshPipe = (MeshPipeFn)origMesh;
        if (!origMesh)
            ac_log("meshPipeline 钩子安装失败");

        IMP origFunc = NULL;
        ac_hook_method(devCls, NO, @selector(newComputePipelineStateWithFunction:error:),
                       (IMP)hook_compute_function, &origFunc);
        g_origComputeFunc = (ComputeFuncFn)origFunc;
        if (!origFunc)
            ac_log("computePipeline(func) 钩子安装失败");

        // S0：其余创建入口仅观测（透传，不挂归档）
        IMP origOpt = NULL;
        ac_hook_method(devCls, NO, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:),
                       (IMP)hook_render_pipeline_opt, &origOpt);
        g_origRenderPipeOpt = (PipeOptFn)origOpt;
        if (!origOpt)
            ac_log("观测: render(options:reflection:) 缺失");

        IMP origFuncOpt = NULL;
        ac_hook_method(devCls, NO, @selector(newComputePipelineStateWithFunction:options:reflection:error:),
                       (IMP)hook_compute_function_opt, &origFuncOpt);
        g_origComputeFuncOpt = (PipeOptFn)origFuncOpt;
        if (!origFuncOpt)
            ac_log("观测: compute(function:options:reflection:) 缺失");

        IMP origTile = NULL;
        ac_hook_method(devCls, NO, @selector(newRenderPipelineStateWithTileDescriptor:options:reflection:error:),
                       (IMP)hook_render_pipeline_tile, &origTile);
        g_origRenderTile = (PipeOptFn)origTile;
        if (!origTile)
            ac_log("观测: render(tile:options:reflection:) 缺失");

        IMP origAsyncRender = NULL;
        ac_hook_method(devCls, NO, @selector(newRenderPipelineStateWithDescriptor:completionHandler:),
                       (IMP)hook_render_async, &origAsyncRender);
        g_origRenderAsync = (PipeAsyncFn)origAsyncRender;
        if (!origAsyncRender)
            ac_log("观测: render(async) 缺失");

        IMP origAsyncCD = NULL;
        ac_hook_method(devCls, NO, @selector(newComputePipelineStateWithDescriptor:completionHandler:),
                       (IMP)hook_compute_async_desc, &origAsyncCD);
        g_origComputeAsyncDesc = (PipeAsyncFn)origAsyncCD;
        if (!origAsyncCD)
            ac_log("观测: compute(descriptor async) 缺失");

        IMP origAsyncCF = NULL;
        ac_hook_method(devCls, NO, @selector(newComputePipelineStateWithFunction:completionHandler:),
                       (IMP)hook_compute_async_func, &origAsyncCF);
        g_origComputeAsyncFunc = (PipeAsyncFn)origAsyncCF;
        if (!origAsyncCF)
            ac_log("观测: compute(function async) 缺失");

        atexit(ac_archive_save);
    }

    // 步骤 0.4：库来源观测（只计数，不改行为；与 pipelineCache 开关无关）
    {
        Class devCls = object_getClass(gDev);
        IMP oSrc = NULL;
        ac_hook_method(devCls, NO, @selector(newLibraryWithSource:options:error:),
                       (IMP)hook_library_source, &oSrc);
        g_origLibSource = (LibSourceFn)oSrc;
        IMP oData = NULL;
        ac_hook_method(devCls, NO, @selector(newLibraryWithData:error:),
                       (IMP)hook_library_data, &oData);
        g_origLibData = (LibDataFn)oData;
        ac_log("库来源观测 source=%d data=%d", oSrc ? 1 : 0, oData ? 1 : 0);
    }

    // 步骤 0.5：纹理 usage 统计（无损压缩诊断）
    if (gTexStats || gTexClean || gTexCleanView)
        ac_tex_install(object_getClass(gDev));

    // 步骤 0：drawable 钳制 + present 节奏
    IMP orig3 = NULL;
    ac_hook_method([CAMetalLayer class], NO, @selector(nextDrawable), (IMP)hook_next_drawable, &orig3);
    g_origNextDrawable = (NextDrawableFn)orig3;
    if (!orig3)
        ac_log("nextDrawable 钩子安装失败");

    // 观测 MetalFX scaler
    g_scalerCls = ac_find_temporal_scaler_class();
    if (g_scalerCls) {
        ac_hook_method(g_scalerCls, NO, @selector(encodeToCommandBuffer:), (IMP)hook_encode, &g_origEncode);
        ac_log("hooked scaler class %s (encode=%s)", class_getName(g_scalerCls),
               g_origEncode ? "ok" : "missing");
    } else {
        ac_log("未找到 MTLFXTemporalScaler 具体类");
    }

    ac_login_setup();
    if (gTraceTrigger || gBenchAuto || gProbeAction)
        ac_trace_trigger_install();
    if (gTraceLoader)
        ac_trace_loader_install();
    if (gProbeAction) {
        pthread_t th;
        if (pthread_create(&th, NULL, ac_probe_thread, NULL) == 0)
            pthread_detach(th);
        ac_log("probe: 已安排 20 s 后查询 action 节点");
    }
    IMP origNSCursorHide = NULL;
    ac_hook_method([NSCursor class], YES, @selector(hide), (IMP)ac_nscursor_hide, &origNSCursorHide);
    g_origNSCursorHide = origNSCursorHide;
    if (!origNSCursorHide)
        ac_log("NSCursor hide 钩子安装失败");
    atexit(ac_warm_stats_final);
    ac_log("install done");
}
