#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <os/lock.h>
#include <stdarg.h>
#import <stdio.h>
#import "ACCompat.h"

#ifdef AC_GAP_BUILD
// 薄层单独链接时没有 MacCompat 里的 ACLog，这里给一份最小实现，
// 避免 ACGap 反过来依赖 MacCompat（那会把整套 shim 又拉进来）。
void ACLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "[ACGap] %s\n", message.UTF8String ?: "");
}
#endif

// CoreGraphics 的"iOS/Catalyst 上不存在或少几个符号"补齐层。
//
// 为什么单独一个文件：
// 这些符号是最典型的"返回指针/返回码"陷阱 —— 自动兜底 stub 是 `void f(void)`，
// 返回值是调用前 x0 的残留值，游戏把垃圾当 CFArrayRef/CFTypeRef 枚举或 CFRelease，
// 就会在 operator delete 里读到 0xffffdead 这类毒化指针。
//
// 为什么单独一个 framework（ACGap）：
// iPad 走 MacCompat（本文件也会被编进去），Catalyst 走系统 AppKit；
// 但 Catalyst 上 CoreGraphics/SystemConfiguration 仍缺这些符号，
// 需要一份不定义任何 AppKit 类的薄转发层，否则会出现
// "Class NSMenu is implemented in both AppKit and MacCompat" 这种双份类。

#pragma mark - 常量

CFStringRef kCGWindowName = NULL;
CFStringRef kCGWindowOwnerName = NULL;
CFStringRef kCGDisplayShowDuplicateLowResolutionModes = NULL;

#pragma mark - 窗口枚举

/// 判断"是不是系统 AppKit"：只有真 AppKit 才定义 NSWindowController，
/// MacCompat shim 不定义它（判据与 app/Host/main.m 的 ACInstallHostWindow /
/// shimAppKit 一致）。本函数回答"是否真的在 macOS 系统 AppKit 上"，
/// 不回答"能不能走 AppKit 式窗口路径"——后者见 ACAppKitLayerAvailable。
static BOOL ACHasRealAppKit(void) {
    return NSClassFromString(@"NSWindowController") != Nil;
}

/// 判断"有没有可用的 AppKit 等价层"：Catalyst 上是系统 AppKit，iPad 上是
/// 启动期即链接的 MacCompat shim（Base.xcconfig 把 MacCompat 设为
/// iphoneos 构建的链接依赖，所以本函数在 iPad 上同样返回真——这是刻意的
/// 运行期行为，不能改：游戏在 iPad 上也会轮询 CGWindowListCopyWindowInfo
/// 等宿主预建的窗口，见 app/Host/main.m 的 ACInstallHostWindow；把这里改成
/// 只认系统 AppKit 会让 iPad 走 NULL 分支，被游戏当成"取窗口列表失败"
/// 进入错误清理路径，正是此前追过的崩溃链）。
/// 要区分"系统 AppKit / MacCompat shim"用 ACHasRealAppKit()。
static BOOL ACAppKitLayerAvailable(void) {
    if (ACHasRealAppKit()) return YES;                   // Catalyst：系统 AppKit
    return NSClassFromString(@"NSApplication") != Nil;   // iPad：MacCompat shim 也定义 NSApplication
}

// 游戏在启动期用"屏幕上的窗口列表"来定位/校准自己的窗口，而且会反复轮询。
// 两个平台都必须把宿主预建好的窗口如实报出去（Catalyst 是真 AppKit 窗口，
// iPad 是 MacCompat shim 登记进 NSApplication.windows 的窗口）：
// 报空列表游戏就停在轮询里，报 NULL 会被当成"取列表失败"走进错误清理路径。
// 这里用运行时消息而不是编译期 AppKit 符号：本文件会同时编进 MacCompat（iPad）
// 和只链 UIKit 的 ACGap 薄层（Catalyst）；只有在"既没有系统 AppKit 也没有
// MacCompat"的进程里这个探测才会落空。
// 关键：这个函数会被游戏在**非主线程**（DH主线程之外的工作线程）反复调用，
// 而 AppKit 的 -[NSApplication windows] 不是线程安全的。直接在调用线程上访问
// AppKit 会让窗口对象处于半损坏状态，游戏随后在 operator delete 里读到
// 0xffffdead 毒化指针（崩溃点就在这次调用之后几毫秒）。
// 因此改成"主线程定时快照 + 任意线程只读缓存"。
// 快照的读写配对锁：主线程定时器换新，游戏线程（可能是任意工作线程）读取。
// 曾经是"裸读指针、事后 CFRetain"——读方 retain 之前，写方可能已经 CFRelease 了
// 旧数组（游戏每秒查上百次 vs 快照 10Hz，交错窗口极小但长期运行可命中；一旦命中
// 就是 use-after-free，且现场会伪装成游戏侧崩溃）。不变量：读者必须在锁内完成
// retain 再放锁；写者在锁内换指针、放锁之后才 release 旧数组——放锁那一刻起，
// 不存在"拿到旧指针但还没 retain"的读者。
static CFArrayRef sWindowSnapshot;
static os_unfair_lock sSnapshotLock = OS_UNFAIR_LOCK_INIT;
static CFIndex sLastWindowCount = -1;      // 只有主线程（定时器 handler）访问
static dispatch_source_t sWindowTimer;

static CFArrayRef ACBuildWindowSnapshot(void) {   // 必须在主线程调用
    Class appClass = NSClassFromString(@"NSApplication");
    if (appClass == Nil) return NULL;   // 防御分支：正常构建两平台都到不了（见 ACAppKitLayerAvailable）
    id app = ((id (*)(id, SEL))objc_msgSend)(appClass, @selector(sharedApplication));
    NSArray *windows = ((id (*)(id, SEL))objc_msgSend)(app, @selector(windows));
    if (windows.count == 0) return CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
    NSString *ownerName = NSProcessInfo.processInfo.processName ?: @"ACShadows";
    NSNumber *ownerPID = @(NSProcessInfo.processInfo.processIdentifier);
    CFMutableArrayRef list = CFArrayCreateMutable(NULL, (CFIndex)windows.count, &kCFTypeArrayCallBacks);
    for (id window in windows) {
        CGRect frame = ((CGRect (*)(id, SEL))objc_msgSend)(window, @selector(frame));
        // windowNumber / level 返回 NSInteger 而非对象：按 id 取到的是整数，
        // 存进字典后会被 ARC 当对象 retain/release，崩溃点就变成 objc_retain(0x8e3)。
        NSInteger number = ((NSInteger (*)(id, SEL))objc_msgSend)(window, @selector(windowNumber));
        NSString *title = ((id (*)(id, SEL))objc_msgSend)(window, @selector(title));
        NSInteger layer = ((NSInteger (*)(id, SEL))objc_msgSend)(window, @selector(level));
        NSDictionary *bounds = @{ @"X": @(CGRectGetMinX(frame)),
                                  @"Y": @(CGRectGetMinY(frame)),
                                  @"Width": @(CGRectGetWidth(frame)),
                                  @"Height": @(CGRectGetHeight(frame)) };
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[(__bridge id)kCGWindowOwnerName] = ownerName;
        entry[@"kCGWindowOwnerPID"] = ownerPID;
        entry[@"kCGWindowNumber"] = @(number);
        entry[@"kCGWindowLayer"] = @(layer);
        entry[@"kCGWindowBounds"] = bounds;
        if (title.length) entry[(__bridge id)kCGWindowName] = title;
        CFArrayAppendValue(list, (__bridge CFTypeRef)entry);
    }
    return list;
}

__attribute__((constructor)) static void ACStartWindowSnapshot(void) {
    // 存在 AppKit 等价层（Catalyst 的系统 AppKit / iPad 的 MacCompat shim）才需要
    // 窗口快照：两边都得靠它把宿主预建窗口报给游戏的轮询。
    if (!ACAppKitLayerAvailable()) return;
    sWindowTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                          dispatch_get_main_queue());
    // 100ms 而不是 250ms：游戏在 entry() 之后约 100ms 就会来取窗口列表，
    // 快照太慢会让它第一次就读到空数组（宿主要替游戏把这件事先做完）。
    dispatch_source_set_timer(sWindowTimer, DISPATCH_TIME_NOW,
                              (uint64_t)(100 * NSEC_PER_MSEC), (uint64_t)(10 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(sWindowTimer, ^{
        CFArrayRef fresh = ACBuildWindowSnapshot();
        if (!fresh) return;
        os_unfair_lock_lock(&sSnapshotLock);
        CFArrayRef old = sWindowSnapshot;
        sWindowSnapshot = fresh;
        os_unfair_lock_unlock(&sSnapshotLock);
        if (old) CFRelease(old);
        // 只在窗口数变化时打一行，方便确认"游戏到底看没看见我们的窗口"。
        CFIndex count = CFArrayGetCount(fresh);
        if (count != sLastWindowCount) {
            sLastWindowCount = count;
            ACLog(@"窗口快照更新：%ld 个窗口", (long)count);
        }
    });
    dispatch_resume(sWindowTimer);
}

static NSString *ACFrameDescription(void *address) {
    Dl_info info = {0};
    if (!dladdr(address, &info) || !info.dli_fname) return nil;
    return [NSString stringWithFormat:@"%@+0x%llx",
            [@(info.dli_fname) lastPathComponent],
            (unsigned long long)((uintptr_t)address - (uintptr_t)info.dli_fbase)];
}

CFArrayRef CGWindowListCopyWindowInfo(uint32_t option, uint32_t relativeToWindow) {
    // 前几次调用把"谁在问、从哪条线程来"记下来：游戏在 run loop 里反复轮询窗口，
    // 只记结果无法区分"等窗口出现"和"每帧都读一次窗口状态"，
    // 拿到完整调用栈才能定位是哪个子系统的等待循环。
    static int sCallerLogs;
    static long sQueryCount;
    long query = __atomic_add_fetch(&sQueryCount, 1, __ATOMIC_RELAXED);
    if (sCallerLogs < 4) {
        sCallerLogs++;
        void *caller = __builtin_return_address(0);
        Dl_info info = {0};
        NSThread *thread = NSThread.currentThread;
        NSString *threadName = thread.isMainThread ? @"main"
                              : (thread.name ?: @"worker");
        if (dladdr(caller, &info) && info.dli_fname) {
            ACLog(@"CGWindowListCopyWindowInfo 调用方 %@+0x%llx option=%u rel=%u thread=%@ 第%ld次",
                  [@(info.dli_fname) lastPathComponent],
                  (unsigned long long)((uintptr_t)caller - (uintptr_t)info.dli_fbase),
                  option, relativeToWindow, threadName, query);
        }
        if (sCallerLogs == 2) {
            NSMutableString *stack = [NSMutableString string];
            for (NSNumber *number in NSThread.callStackReturnAddresses) {
                NSString *frame = ACFrameDescription((void *)number.unsignedLongLongValue);
                if (frame) [stack appendFormat:@"%@ <- ", frame];
            }
            ACLog(@"CGWindowListCopyWindowInfo 调用栈 %@", stack);
        }
    }
    (void)option; (void)relativeToWindow;
    if (!ACAppKitLayerAvailable()) {
        // 防御分支：正常构建下两个平台都有 AppKit 等价层，到不了这里。
        ACLog(@"CGWindowListCopyWindowInfo -> NULL（没有 AppKit 等价层）");
        return NULL;
    }
    // 空数组而不是 NULL：游戏把 NULL 当成"取窗口列表失败"，会走错误清理路径。
    // 读 + retain 必须在同一把锁里完成（见 sSnapshotLock 处的不变量说明）。
    os_unfair_lock_lock(&sSnapshotLock);
    CFArrayRef snapshot = sWindowSnapshot;
    if (snapshot) CFRetain(snapshot);
    os_unfair_lock_unlock(&sSnapshotLock);
    if (!snapshot) {
        ACLog(@"CGWindowListCopyWindowInfo 被调用时快照还没建好");
        return CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
    }
    CFIndex count = CFArrayGetCount(snapshot);
    // 游戏一秒能问上百次，逐次写盘会把日志写到几十 MB，改成每 100 次一行。
    if (query % 100 == 1) {
        ACLog(@"CGWindowListCopyWindowInfo -> %ld 个窗口（第 %ld 次）", (long)count, query);
    }
    return snapshot;   // 锁内已 +1，所有权归调用方（Copy 语义）
}

// 显示器重配置回调：登记成空实现即可，返回值必须是 0（kCGErrorSuccess）。
int CGDisplayRegisterReconfigurationCallback(void *callback, void *userInfo) { return 0; }
int CGDisplayRemoveReconfigurationCallback(void *callback, void *userInfo) { return 0; }

#pragma mark - 显示器模式

static CGSize ACScreenPoints = {1920, 1080};
static CGSize ACScreenPixels = {3840, 2160};
static CGFloat ACScreenScale = 2.0;
static double ACScreenRefresh = 60.0;

__attribute__((constructor)) static void ACSnapshotScreenMetrics(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIScreen *screen = UIScreen.mainScreen;
        if (!screen) return;
        ACScreenPoints = screen.bounds.size;
        ACScreenScale = screen.scale;
        ACScreenPixels = CGSizeMake(ACScreenPoints.width * ACScreenScale,
                                    ACScreenPoints.height * ACScreenScale);
        if (@available(iOS 10.0, *)) ACScreenRefresh = MAX(screen.maximumFramesPerSecond, 60);
    });
}

static CFStringRef kACModeWidth = NULL, kACModeHeight = NULL, kACModeRefresh = NULL;

static CFTypeRef ACMakeDisplayMode(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kACModeWidth = (CFStringRef)CFBridgingRetain(@"width");
        kACModeHeight = (CFStringRef)CFBridgingRetain(@"height");
        kACModeRefresh = (CFStringRef)CFBridgingRetain(@"refresh");
    });
    CGFloat scale = ACScreenScale > 0 ? ACScreenScale : 1.0;
    int width = (int)llround(ACScreenPoints.width * scale);
    int height = (int)llround(ACScreenPoints.height * scale);
    NSNumber *widthNumber = @(width);
    NSNumber *heightNumber = @(height);
    NSNumber *refreshNumber = @(ACScreenRefresh);
    const void *keys[] = { kACModeWidth, kACModeHeight, kACModeRefresh };
    const void *values[] = { (__bridge const void *)widthNumber,
                             (__bridge const void *)heightNumber,
                             (__bridge const void *)refreshNumber };
    return CFDictionaryCreate(NULL, keys, values, 3,
                              &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

CFArrayRef CGDisplayCopyAllDisplayModes(uint32_t displayID, CFDictionaryRef options) {
    CFTypeRef mode = ACMakeDisplayMode();
    const void *values[] = { mode };
    CFArrayRef array = CFArrayCreate(NULL, values, 1, &kCFTypeArrayCallBacks);
    CFRelease(mode);
    ACLog(@"[CG] CGDisplayCopyAllDisplayModes(%u) -> 1 个模式 %.0fx%.0f",
          displayID, ACScreenPixels.width, ACScreenPixels.height);
    return array;
}

CFTypeRef CGDisplayCopyDisplayMode(uint32_t displayID) {
    ACLog(@"[CG] CGDisplayCopyDisplayMode(%u)", displayID);
    return ACMakeDisplayMode();
}

static double ACModeValue(CFTypeRef mode, CFStringRef key, double fallback) {
    if (!mode || !key) return fallback;
    if (CFGetTypeID(mode) != CFDictionaryGetTypeID()) return fallback;
    CFNumberRef number = (CFNumberRef)CFDictionaryGetValue((CFDictionaryRef)mode, key);
    double value = fallback;
    if (number) CFNumberGetValue(number, kCFNumberDoubleType, &value);
    return value;
}

unsigned long CGDisplayModeGetWidth(CFTypeRef mode) {
    return (unsigned long)ACModeValue(mode, kACModeWidth, ACScreenPixels.width);
}
unsigned long CGDisplayModeGetHeight(CFTypeRef mode) {
    return (unsigned long)ACModeValue(mode, kACModeHeight, ACScreenPixels.height);
}
double CGDisplayModeGetRefreshRate(CFTypeRef mode) {
    return ACModeValue(mode, kACModeRefresh, ACScreenRefresh);
}
CGSize CGDisplayScreenSize(uint32_t displayID) {
    // 物理尺寸（毫米）：按 264 ppi 反推，只为让游戏拿到一个非零值
    double inch = 264.0;
    return CGSizeMake(ACScreenPixels.width / inch * 25.4, ACScreenPixels.height / inch * 25.4);
}

#pragma mark - 事件 / 鼠标（桌面专有，触屏上没有对应物）

CFTypeRef CGEventSourceCreate(uint32_t stateID) {
    // 游戏会把这个返回值当成真实对象保存，并在输入子系统初始化时用它参与
    // "按优先级选一个"的容器；返回 NULL 会让那个容器保持空，随后空指针 +0x50 崩溃。
    // 给一个真实的 CF 对象（支持 CFRetain/CFRelease，不会被后续调用解引用）。
    static CFStringRef sEventSource;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sEventSource = CFStringCreateWithCString(NULL, "ac-event-source", kCFStringEncodingUTF8);
    });
    ACLog(@"[CG] CGEventSourceCreate(%u) -> %p", stateID, (void *)sEventSource);
    return CFRetain(sEventSource);
}

double CGEventGetDoubleValueField(CFTypeRef event, uint32_t field) { return 0; }

void CGEventSourceSetLocalEventsSuppressionInterval(CFTypeRef source, double interval) {}

int CGAssociateMouseAndMouseCursorPosition(int connected) { return 0; }

int CGWarpMouseCursorPosition(CGPoint position) { return 0; }

#pragma mark - 常量初始化

__attribute__((constructor)) static void ACInitGapConstants(void) {
    kCGWindowName = (CFStringRef)CFBridgingRetain(@"kCGWindowName");
    kCGWindowOwnerName = (CFStringRef)CFBridgingRetain(@"kCGWindowOwnerName");
    kCGDisplayShowDuplicateLowResolutionModes =
        (CFStringRef)CFBridgingRetain(@"kCGDisplayShowDuplicateLowResolutionModes");
}
