// 用法:
//   ./capN                 连续创建 4 个空归档，各自填到写满，观察每片容量是否衰减
//   ./capN load [dir]      诊断既有分片能否载入（默认 ~/Library/Caches/ac-inject）
// 编译（产物不要提交，放 /tmp 即可）:
//   clang -fobjc-arc -framework Foundation -framework Metal -o /tmp/capN tools/capN.m
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <mach/mach.h>

static NSString *kSrc = @"#include <metal_stdlib>\n"
                          "using namespace metal;\n"
                          "vertex float4 vmain(uint vid [[vertex_id]]) { return float4(vid,0,0,1); }\n"
                          "fragment float4 fmain() { return float4(1,0,0,1); }\n";

static double rssMB(void)
{
    struct mach_task_basic_info info;
    mach_msg_type_number_t n = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &n) != KERN_SUCCESS)
        return -1;
    return info.resident_size / 1048576.0;
}

// phys_footprint 才是任务真实占用（RSS 会把可回收的文件页也算进来）
static double footprintMB(void)
{
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS)
        return -1;
    return vi.phys_footprint / 1048576.0;
}

// 用与 ac_inject.m 相同的方式（MTLBinaryArchiveDescriptor.url）逐个载入分片
static int runLoad(NSString *dir)
{
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { fprintf(stderr, "no device\n"); return 1; }
    printf("device: %s unified=%d  dir=%s\n", dev.name.UTF8String,
           (int)dev.hasUnifiedMemory, dir.UTF8String);

    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray *shards = [NSMutableArray array];
    for (NSString *n in files) {
        if (![n hasPrefix:@"pipelines-"] || ![n hasSuffix:@".metallib"]) continue;
        NSString *mid = [n substringWithRange:NSMakeRange(10, n.length - 10 - 9)];
        [shards addObject:@[mid.intValue ? @(mid.intValue) : @(0), n]];
    }
    [shards sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [a[0] compare:b[0]];
    }];

    printf("shards=%lu  rss0=%.0f MB footprint0=%.0f MB metal_alloc0=%.1f MB\n",
           (unsigned long)shards.count, rssMB(), footprintMB(),
           dev.currentAllocatedSize / 1048576.0);
    printf("  recommendedMaxWorkingSetSize=%.0f MB\n",
           dev.recommendedMaxWorkingSetSize / 1048576.0);
    NSMutableArray *keep = [NSMutableArray array];   // 持有引用，保证内存数字真实
    int ok = 0, fail = 0;
    double totalMs = 0;
    for (NSArray *e in shards) {
        NSString *n = e[1];
        NSString *p = [dir stringByAppendingPathComponent:n];
        long long sz = [[[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil] fileSize];
        MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor alloc] init];
        d.url = [NSURL fileURLWithPath:p];
        NSError *err = nil;
        NSDate *t0 = [NSDate date];
        id<MTLBinaryArchive> ar = [dev newBinaryArchiveWithDescriptor:d error:&err];
        double ms = -[t0 timeIntervalSinceNow] * 1000.0;
        totalMs += ms;
        if (ar) {
            [keep addObject:ar];
            ok++;
            printf("  %-24s %7.1f MB %7.0f ms OK   rss=%.0f fp=%.0f metal=%.1f MB\n",
                   n.UTF8String, sz / 1048576.0, ms, rssMB(), footprintMB(),
                   dev.currentAllocatedSize / 1048576.0);
        } else {
            fail++;
            printf("  %-24s %7.1f MB %7.0f ms FAIL %s\n", n.UTF8String, sz / 1048576.0, ms,
                   err.localizedDescription.UTF8String ?: "?");
            printf("      domain=%s code=%ld userInfo=%s\n", err.domain.UTF8String ?: "?",
                   (long)err.code, err.userInfo.description.UTF8String ?: "?");
        }
    }
    printf("SUMMARY ok=%d fail=%d load_ms=%.0f rss=%.0f MB fp=%.0f MB metal=%.1f MB kept=%lu\n",
           ok, fail, totalMs, rssMB(), footprintMB(),
           dev.currentAllocatedSize / 1048576.0, (unsigned long)keep.count);

    // 释放全部归档，看内存是否真的能还回去（决定"用完即放"策略是否可行）
    double beforeFp = footprintMB(), beforeMetal = dev.currentAllocatedSize / 1048576.0;
    [keep removeAllObjects];
    @autoreleasepool { }
    sleep(1);
    printf("RELEASED  fp %.0f -> %.0f MB  metal %.1f -> %.1f MB\n",
           beforeFp, footprintMB(), beforeMetal, dev.currentAllocatedSize / 1048576.0);
    return fail > 0 ? 1 : 0;
}

int main(int argc, char **argv)
{
    if (argc > 1 && strcmp(argv[1], "load") == 0) {
        @autoreleasepool {
            NSString *dir = argc > 2 ? [NSString stringWithUTF8String:argv[2]]
                                     : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/ac-inject"];
            return runLoad(dir);
        }
    }
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no device\n"); return 1; }
        printf("device: %s\n", dev.name.UTF8String);

        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&err];
        if (!lib) { printf("library: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLFunction> vf = [lib newFunctionWithName:@"vmain"];
        id<MTLFunction> ff = [lib newFunctionWithName:@"fmain"];

        MTLPixelFormat fmts[] = { MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Unorm_sRGB,
            MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB, MTLPixelFormatRGBA16Float,
            MTLPixelFormatRGBA32Float, MTLPixelFormatR16Float, MTLPixelFormatR32Float,
            MTLPixelFormatRG16Float, MTLPixelFormatRGB10A2Unorm, MTLPixelFormatRG11B10Float,
            MTLPixelFormatB5G6R5Unorm, MTLPixelFormatR8Unorm, MTLPixelFormatRG8Unorm,
            MTLPixelFormatRGBA16Unorm, MTLPixelFormatRG32Float };
        int nf = sizeof(fmts) / sizeof(fmts[0]);
        NSUInteger samples[] = {1, 2, 4};
        int blendOps[] = {MTLBlendOperationAdd, MTLBlendOperationSubtract, MTLBlendOperationMin, MTLBlendOperationMax};
        int blendFac[] = {MTLBlendFactorOne, MTLBlendFactorZero, MTLBlendFactorSourceAlpha,
                          MTLBlendFactorOneMinusSourceAlpha, MTLBlendFactorDestinationAlpha,
                          MTLBlendFactorSourceColor};
        int nOp = 4, nFac = 6;

        for (int round = 0; round < 4; round++) {
            NSError *e0 = nil;
            MTLBinaryArchiveDescriptor *ad = [[MTLBinaryArchiveDescriptor alloc] init];
            id<MTLBinaryArchive> ar = [dev newBinaryArchiveWithDescriptor:ad error:&e0];
            if (!ar) { printf("round %d archive: %s\n", round, e0.localizedDescription.UTF8String); break; }

            long long added = 0, okSize = 0;
            int failed = 0;
            NSDate *t0 = [NSDate date];

            for (int f = 0; f < nf && !failed; f++)
            for (int s = 0; s < 3 && !failed; s++)
            for (int op = 0; op < nOp && !failed; op++)
            for (int sf = 0; sf < nFac && !failed; sf++)
            for (int df = 0; df < nFac && !failed; df++)
            for (int dep = 0; dep < 4 && !failed; dep++) {
                MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
                d.vertexFunction = vf;
                d.fragmentFunction = ff;
                d.rasterSampleCount = samples[s];
                d.colorAttachments[0].pixelFormat = fmts[f];
                d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
                d.colorAttachments[0].blendingEnabled = YES;
                d.colorAttachments[0].rgbBlendOperation = blendOps[op];
                d.colorAttachments[0].alphaBlendOperation = blendOps[(op + dep) % nOp];
                d.colorAttachments[0].sourceRGBBlendFactor = blendFac[sf];
                d.colorAttachments[0].destinationRGBBlendFactor = blendFac[df];
                d.colorAttachments[0].sourceAlphaBlendFactor = blendFac[sf];
                d.colorAttachments[0].destinationAlphaBlendFactor = blendFac[df];
                d.depthAttachmentPixelFormat = dep == 0 ? MTLPixelFormatInvalid :
                    dep == 1 ? MTLPixelFormatDepth32Float :
                    dep == 2 ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatDepth16Unorm;

                NSError *e2 = nil;
                id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:d error:&e2];
                if (!ps) continue;
                if (![ar addRenderPipelineFunctionsWithDescriptor:d error:&e2]) {
                    failed = 1;
                    break;
                }
                added++;

                if (added % 1000 == 0) {
                    NSError *e3 = nil;
                    NSString *p = [NSString stringWithFormat:@"/tmp/capN-%d.metallib", round];
                    BOOL ok = [ar serializeToURL:[NSURL fileURLWithPath:p] error:&e3];
                    NSDictionary *st = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil];
                    long long sz = st ? (long long)[st fileSize] : 0;
                    printf("round %d added=%lld serialize=%s size=%lld (%.1f MB) %.0fs\n",
                           round, added, ok ? "ok" : "FAIL", sz, sz / 1048576.0,
                           -[t0 timeIntervalSinceNow]);
                    if (!ok) {
                        printf("round %d STOP at added=%lld: %s\n", round, added,
                               e3.localizedDescription.UTF8String);
                        failed = 1;
                        break;
                    }
                    okSize = sz;
                }
            }
            printf("ROUND %d FINAL: added=%lld lastOkSize=%lld (%.1f MB)\n",
                   round, added, okSize, okSize / 1048576.0);
        }
    }
    return 0;
}
