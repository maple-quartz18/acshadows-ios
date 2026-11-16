#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdarg.h>
#import <stdio.h>
#import <string.h>
#import <pthread.h>
#import <unistd.h>
#import <dlfcn.h>
#import <os/lock.h>
#import "ACCompat.h"

// AC Shadows 在 Mac 上是 AppKit 应用，iOS 没有 AppKit。
// 这里提供游戏实际用到的那一小块 AppKit：窗口/视图接到 UIKit 的 UIWindow + CAMetalLayer。
// 任何未实现的 selector 都记录一次日志并返回 nil，用日志驱动后续补齐。

static void ACLogv(const char *tag, NSString *format, va_list args) {
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    NSString *line = [NSString stringWithFormat:@"%s %@", tag, message];
    NSLog(@"[AC] %@", line);
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/guest-load.log"];
    });
    FILE *file = fopen(path.fileSystemRepresentation, "a");
    if (file) { fprintf(file, "%s\n", line.UTF8String); fclose(file); }
}

void ACLog(NSString *format, ...) {
    va_list args; va_start(args, format);
    ACLogv("LOG", format, args);
    va_end(args);
}

// 插桩（2026-11-04 晚）：同一个 selector 在异常上报循环里会被问上万次，逐次打点会把
// guest-load.log 冲爆（实测 20976 行淹没了 PROBE/FRAMEWORKS/LOADED）。这里按
// "类 + selector" 去重，只保留首次证据，另每 1000 次追加一行累计摘要，既能看出频率
// 又不丢信息。计数与集合都在锁内维护。
static pthread_mutex_t sACUnimplLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableSet<NSString *> *sACUnimplSeen;
static uintptr_t sACUnimplTotal;

static void ACUnimplemented(id object, SEL selector) {
    Class cls = object_isClass(object) ? (Class)object : object_getClass(object);
    BOOL isClassObject = object_isClass(object);
    // 带上类名：只打 selector 的话，" +set" 这种通用名字根本看不出是哪个类缺的实现。
    NSString *key = [NSString stringWithFormat:@"%c %s %s",
                     isClassObject ? '+' : '-',
                     class_getName(cls) ?: "?",
                     sel_getName(selector) ?: "?"];
    BOOL firstTime = NO;
    uintptr_t total = 0;
    pthread_mutex_lock(&sACUnimplLock);
    if (!sACUnimplSeen) sACUnimplSeen = [NSMutableSet set];
    total = ++sACUnimplTotal;
    if (![sACUnimplSeen containsObject:key]) {
        [sACUnimplSeen addObject:key];
        firstTime = YES;
    }
    pthread_mutex_unlock(&sACUnimplLock);

    if (firstTime) {
        // 决定性诊断：同名类可能有多个（MacCompat 的、系统 macabi 层的）。
        // 打印 cls 指针 + 所属镜像 + 该类上该 selector 现存的 IMP，
        // 与 main.m 里 NSClassFromString(@"NSApplication")=0x104dba338 对照即可定性。
        IMP existing = NULL;
        Method method = isClassObject ? class_getClassMethod((Class)object, selector)
                                      : class_getInstanceMethod(cls, selector);
        if (method) existing = method_getImplementation(method);
        Dl_info where;
        const char *image = "?";
        if (dladdr((__bridge void *)cls, &where) && where.dli_fname) image = where.dli_fname;
        ACLog(@"UNIMPL %s cls=%p image=%s existingImp=%p nsapp=%p total=%lu",
              key.UTF8String, (__bridge void *)cls,
              image, (void *)existing, (__bridge void *)objc_getClass("NSApplication"),
              (unsigned long)total);
        return;
    }
    // 累计摘要：每次 1000 次打一行，够看出"每帧一次"；总量 > 20000 后停手。
    if (total % 1000 == 0 && total <= 20000) {
        ACLog(@"UNIMPL_CUMULATIVE total=%lu latest=%s", (unsigned long)total, key.UTF8String);
    }
}

#pragma mark - 兜底 IMP

// 未知 selector 的返回值必须按真实类型分派。旧实现一律用 "@@:" 装一个 return nil 的 IMP：
// 同一个 IMP 去处理 CGRect/NSInteger 返回时，调用方会读到 x0/d0 里未初始化的寄存器，
// 这是 UB，严重时调用方拿到垃圾指针再去解引用。下面按方法签名（拿不到就按 selector
// 名推断）分派到同 ABI 的模板，结构体一律返回全 0。

static id ACReturnObject(id self, SEL _cmd) { return nil; }
static void ACReturnVoid(id self, SEL _cmd) {}
static NSInteger ACReturnInteger(id self, SEL _cmd) { return 0; }
static CGFloat ACReturnCGFloat(id self, SEL _cmd) { return 0; }
static float ACReturnFloat(id self, SEL _cmd) { return 0.0f; }
static BOOL ACReturnBool(id self, SEL _cmd) { return NO; }
static CGRect ACReturnRect(id self, SEL _cmd) { return CGRectZero; }
static CGSize ACReturnSize(id self, SEL _cmd) { return CGSizeZero; }
static CGPoint ACReturnPoint(id self, SEL _cmd) { return CGPointZero; }
static NSRange ACReturnRange(id self, SEL _cmd) { return NSMakeRange(0, 0); }

typedef struct {
    const char *name;
    const char *returnType;
} ACSelectorReturnType;

// 只列工程里真实会问到的名字。查不到按 id 返回（与旧行为兼容），但标量/结构体不再走 id。
static const ACSelectorReturnType kACSelectorReturnTypes[] = {
    {"frame", @encode(CGRect)}, {"bounds", @encode(CGRect)},
    {"visibleFrame", @encode(CGRect)}, {"contentRect", @encode(CGRect)},
    {"contentLayoutRect", @encode(CGRect)}, {"visibleRect", @encode(CGRect)},
    {"dirtyRect", @encode(CGRect)}, {"frameRect", @encode(CGRect)},
    {"size", @encode(CGSize)}, {"contentSize", @encode(CGSize)},
    {"minSize", @encode(CGSize)}, {"maxSize", @encode(CGSize)},
    {"contentMinSize", @encode(CGSize)}, {"contentMaxSize", @encode(CGSize)},
    {"intrinsicContentSize", @encode(CGSize)}, {"contentAspectRatio", @encode(CGSize)},
    {"origin", @encode(CGPoint)}, {"center", @encode(CGPoint)},
    {"point", @encode(CGPoint)}, {"mouseLocation", @encode(CGPoint)},
    {"backingScaleFactor", @encode(CGFloat)}, {"alphaValue", @encode(CGFloat)},
    {"contentScaleFactor", @encode(CGFloat)},
    {"windowNumber", @encode(NSInteger)}, {"level", @encode(NSInteger)},
    {"tag", @encode(NSInteger)}, {"index", @encode(NSInteger)},
    {"range", @encode(NSRange)}, {"selectedRange", @encode(NSRange)},
    {"characterRange", @encode(NSRange)},
    {"visible", @encode(BOOL)}, {"hidden", @encode(BOOL)}, {"enabled", @encode(BOOL)},
    {"editable", @encode(BOOL)}, {"highlighted", @encode(BOOL)},
    {"hasShadow", @encode(BOOL)},
    {NULL, NULL},
};

static const char *ACInferredReturnType(SEL selector) {
    const char *name = sel_getName(selector);
    if (!name) return @encode(id);
    size_t length = strlen(name);
    // 单参数 setter 几乎都是 void；多参数/非 set 前缀的编码只能按 id 保守处理。
    if (length > 0 && name[length - 1] == ':' && strncmp(name, "set", 3) == 0) {
        int colons = 0;
        for (const char *cursor = name; *cursor; cursor++) {
            if (*cursor == ':') colons++;
        }
        if (colons == 1) return @encode(void);
    }
    for (const ACSelectorReturnType *entry = kACSelectorReturnTypes; entry->name; entry++) {
        if (strcmp(name, entry->name) == 0) return entry->returnType;
    }
    static const char *boolPrefixes[] = {
        "is", "has", "should", "can", "allows", "accepts", "supports", "wants", NULL
    };
    for (int index = 0; boolPrefixes[index]; index++) {
        size_t prefix = strlen(boolPrefixes[index]);
        if (strncmp(name, boolPrefixes[index], prefix) == 0) return @encode(BOOL);
    }
    return @encode(id);
}

// class_addMethod 的 types 只用于内省（arm64 派发只看 IMP 本身能否按 C ABI 返回），
// 这里用 arm64/iOS 的固定编码，避免在运行时拼字符串。
#define AC_ENCODING_CGRect "{CGRect={CGPoint=dd}{CGSize=dd}}@:"
#define AC_ENCODING_CGSize "{CGSize=dd}@:"
#define AC_ENCODING_CGPoint "{CGPoint=dd}@:"
#define AC_ENCODING_NSRange "{_NSRange=QQ}@:"

static IMP ACIMPForReturnType(const char *type, const char **encoding) {
    if (!type) { *encoding = "@@:"; return (IMP)ACReturnObject; }
    if (strcmp(type, @encode(CGRect)) == 0) { *encoding = AC_ENCODING_CGRect; return (IMP)ACReturnRect; }
    if (strcmp(type, @encode(CGSize)) == 0) { *encoding = AC_ENCODING_CGSize; return (IMP)ACReturnSize; }
    if (strcmp(type, @encode(CGPoint)) == 0) { *encoding = AC_ENCODING_CGPoint; return (IMP)ACReturnPoint; }
    if (strcmp(type, @encode(NSRange)) == 0) { *encoding = AC_ENCODING_NSRange; return (IMP)ACReturnRange; }
    switch (type[0]) {
        case 'v': *encoding = "v@:"; return (IMP)ACReturnVoid;
        case 'B': *encoding = "B@:"; return (IMP)ACReturnBool;
        case 'f': *encoding = "f@:"; return (IMP)ACReturnFloat;
        case 'd': *encoding = "d@:"; return (IMP)ACReturnCGFloat;
        case 'c': case 'C': case 's': case 'S': case 'i': case 'I':
        case 'l': case 'L': case 'q': case 'Q':
            *encoding = "q@:"; return (IMP)ACReturnInteger;
        default: *encoding = "@@:"; return (IMP)ACReturnObject;
    }
}

static IMP ACDefaultIMPForSelector(Class cls, SEL selector, BOOL classMethod, const char **encoding) {
    // resolve 阶段运行时只交了 selector。已声明/继承的方法能拿到真实签名；
    // 寄存器兜底（否则只能按名字推断 —— 这正是旧实现全 "@@:" 的根源）。
    NSMethodSignature *signature = nil;
    Class lookup = classMethod ? object_getClass(cls) : cls;
    if (lookup) {
        signature = (NSMethodSignature *)[(id)lookup instanceMethodSignatureForSelector:selector];
    }
    const char *returnType = signature ? signature.methodReturnType : ACInferredReturnType(selector);
    return ACIMPForReturnType(returnType, encoding);
}

@implementation ACMissingDesktopObject
+ (BOOL)resolveInstanceMethod:(SEL)selector {
    ACUnimplemented(self, selector);
    const char *encoding = NULL;
    IMP imp = ACDefaultIMPForSelector(self, selector, NO, &encoding);
    BOOL added = class_addMethod(self, selector, imp, encoding);
    // 与类方法侧对等的插桩：只有 reportException: 值得逐次记录（风暴入口）。
    // added=0 说明该方法已在册却仍走到 resolve —— 这本身就是关键证据。
    if (strcmp(sel_getName(selector), "reportException:") == 0) {
        ACLog(@"RESOLVE -[%s reportException:] cls=%p added=%d imp=%p enc=%s",
              class_getName(self) ?: "?", (__bridge void *)self,
              (int)added, (void *)imp, encoding ?: "?");
    }
    return YES;
}
+ (BOOL)resolveClassMethod:(SEL)selector {
    ACUnimplemented(self, selector);
    const char *encoding = NULL;
    IMP imp = ACDefaultIMPForSelector(self, selector, YES, &encoding);
    BOOL added = class_addMethod(object_getClass(self), selector, imp, encoding);
    // 插桩：只有 reportException: 值得逐次记录（它是每帧风暴的入口）。
    if (strcmp(sel_getName(selector), "reportException:") == 0) {
        ACLog(@"RESOLVE +[%s reportException:] cls=%p meta=%p added=%d imp=%p enc=%s",
              class_getName(self) ?: "?", (__bridge void *)self,
              (__bridge void *)object_getClass(self),
              (int)added, (void *)imp, encoding ?: "?");
    }
    return YES;
}
@end

#pragma mark - UIKit 参数缓存

// UIKit 只该在主线程碰。这里用一把锁 + 一组标量/结构体缓存，供游戏线程只读：
// - 主屏 scale/bounds（CGRect 32 字节，跨线程直接读写会撕裂）
// - applicationState（isActive 的唯一数据源）
// - shim 视图/窗口的 frame（数值部分；CALayer 一律在主队列改）
// 填充入口必须在主线程调用（attach 的主队列 block 里），首次读之前没填充时才
// dispatch_sync 到主队列补一次，保证游戏线程永远不直接摸 UIKit。
static os_unfair_lock sUIKitCacheLock = OS_UNFAIR_LOCK_INIT;
static CGFloat sMainScreenScale = 0;
static CGRect sMainScreenBounds = {0, 0, 0, 0};
static BOOL sApplicationActive = NO;
static BOOL sUIKitCacheReady = NO;

static void ACSetApplicationActive(BOOL active) {
    os_unfair_lock_lock(&sUIKitCacheLock);
    sApplicationActive = active;
    os_unfair_lock_unlock(&sUIKitCacheLock);
}

/// 只能在主线程执行。填充 UIKit 参数，并挂上激活/失活通知维持 applicationState 缓存。
static void ACUIKitCacheFillOnMain(void) {
    CGFloat scale = UIScreen.mainScreen.scale;
    CGRect bounds = UIScreen.mainScreen.bounds;
    BOOL active = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) { ACSetApplicationActive(YES); }];
        [center addObserverForName:UIApplicationWillResignActiveNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) { ACSetApplicationActive(NO); }];
    });
    os_unfair_lock_lock(&sUIKitCacheLock);
    sMainScreenScale = scale;
    sMainScreenBounds = bounds;
    sApplicationActive = active;
    sUIKitCacheReady = YES;
    os_unfair_lock_unlock(&sUIKitCacheLock);
}

static void ACUIKitCacheEnsure(void) {
    os_unfair_lock_lock(&sUIKitCacheLock);
    BOOL ready = sUIKitCacheReady;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    if (ready) return;
    if (NSThread.isMainThread) {
        ACUIKitCacheFillOnMain();
    } else {
        // 只在 attach 之前会走到这里（正常路径由 ac_attachIfNeeded 在主队列填充）。
        dispatch_sync(dispatch_get_main_queue(), ^{ ACUIKitCacheFillOnMain(); });
    }
}

static CGFloat ACMainScreenScale(void) {
    ACUIKitCacheEnsure();
    os_unfair_lock_lock(&sUIKitCacheLock);
    CGFloat scale = sMainScreenScale;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return scale;
}

static CGRect ACMainScreenBounds(void) {
    ACUIKitCacheEnsure();
    os_unfair_lock_lock(&sUIKitCacheLock);
    CGRect bounds = sMainScreenBounds;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return bounds;
}

#pragma mark - 屏幕

@interface NSScreen : ACMissingDesktopObject
@property(nonatomic) CGRect frame;
@property(nonatomic) CGRect visibleFrame;
@property(nonatomic, strong) NSDictionary *deviceDescription;
@end

@implementation NSScreen
+ (NSScreen *)mainScreen {
    static NSScreen *screen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        screen = [NSScreen new];
        screen.frame = ACMainScreenBounds();
        screen.visibleFrame = screen.frame;
        screen.deviceDescription = @{@"NSScreenNumber": @1, @"NSDeviceSize": [NSValue valueWithCGSize:screen.frame.size]};
    });
    return screen;
}
+ (NSArray<NSScreen *> *)screens { return @[self.mainScreen]; }
- (CGFloat)backingScaleFactor { return ACMainScreenScale(); }
// 游戏会拿显示器名字做日志/配置项，iOS 没有对应 API，给个稳定值即可。
- (NSString *)localizedName { return @"iPad Display"; }
// 游戏实际是按类方法调的（+[NSScreen localizedName]），两个入口都给。
+ (NSString *)localizedName { return @"iPad Display"; }
@end

#pragma mark - 视图

@class NSWindow;

@interface NSView : ACMissingDesktopObject
@property(nonatomic) CGRect frame;
@property(nonatomic) CGRect bounds;
@property(nonatomic, weak) NSView *superview;
@property(nonatomic, strong) CALayer *layer;
@property(nonatomic) BOOL wantsLayer;
@property(nonatomic, weak) id window;
@property(nonatomic, readonly) NSWindow *nsWindow;
// 只落数值（_frame/_bounds），不碰 CALayer；供跨线程写入后立即读回。
- (void)ac_applyFrameValue:(CGRect)frame;
@end

@implementation NSView {
    NSMutableArray<NSView *> *_subviews;
    CALayer *_layer;
    CGRect _frame;   // 受 sUIKitCacheLock 保护
    CGRect _bounds;  // 受 sUIKitCacheLock 保护
}

- (instancetype)initWithFrame:(CGRect)rect {
    self = [super init];
    if (self) { _frame = rect; _bounds = CGRectMake(0, 0, rect.size.width, rect.size.height); }
    return self;
}
- (instancetype)init { return [self initWithFrame:CGRectZero]; }
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(id)event { return YES; }
- (CGFloat)backingScaleFactor { return ACMainScreenScale(); }
- (CGRect)frame {
    os_unfair_lock_lock(&sUIKitCacheLock);
    CGRect frame = _frame;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return frame;
}
- (void)ac_applyFrameValue:(CGRect)frame {
    os_unfair_lock_lock(&sUIKitCacheLock);
    _frame = frame;
    _bounds = CGRectMake(0, 0, frame.size.width, frame.size.height);
    os_unfair_lock_unlock(&sUIKitCacheLock);
}
- (void)setFrame:(CGRect)frame {
    [self ac_applyFrameValue:frame];
    os_unfair_lock_lock(&sUIKitCacheLock);
    CALayer *layer = _layer;
    NSArray<NSView *> *children = [_subviews copy];
    os_unfair_lock_unlock(&sUIKitCacheLock);
    CGRect layerFrame = CGRectMake(0, 0, frame.size.width, frame.size.height);
    if (layer) {
        // CALayer 只允许在主队列改：游戏线程写 frame 时先落数值（上面已落，可立刻读回），
        // 图层尺寸异步搬到主队列，避免与 UIKit 的图层树事务并发。
        if (NSThread.isMainThread) {
            layer.frame = layerFrame;
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{ layer.frame = layerFrame; });
        }
    }
    for (NSView *child in children) {
        child.frame = child.frame;
    }
}
- (CGRect)bounds {
    os_unfair_lock_lock(&sUIKitCacheLock);
    CGRect bounds = _bounds;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return bounds;
}
- (void)setBounds:(CGRect)bounds {
    os_unfair_lock_lock(&sUIKitCacheLock);
    _bounds = bounds;
    os_unfair_lock_unlock(&sUIKitCacheLock);
}
- (CALayer *)layer {
    os_unfair_lock_lock(&sUIKitCacheLock);
    CALayer *layer = _layer;
    CGRect frame = _frame;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    if (!layer) {
        layer = [CALayer layer];
        layer.contentsScale = ACMainScreenScale();
        layer.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
        os_unfair_lock_lock(&sUIKitCacheLock);
        if (!_layer) _layer = layer;
        layer = _layer;
        os_unfair_lock_unlock(&sUIKitCacheLock);
    }
    return layer;
}
- (void)setLayer:(CALayer *)layer {
    os_unfair_lock_lock(&sUIKitCacheLock);
    _layer = layer;
    CGRect frame = _frame;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    layer.contentsScale = ACMainScreenScale();
    layer.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
}
- (void)addSubview:(NSView *)view {
    if (!view) return;
    os_unfair_lock_lock(&sUIKitCacheLock);
    if (!_subviews) _subviews = [NSMutableArray array];
    [(NSMutableArray *)_subviews addObject:view];
    os_unfair_lock_unlock(&sUIKitCacheLock);
    view.superview = self;
    [[self layer] addSublayer:view.layer];
}
- (void)removeFromSuperview {
    NSView *parent = self.superview;
    if (parent) {
        os_unfair_lock_lock(&sUIKitCacheLock);
        [(NSMutableArray *)parent->_subviews removeObject:self];
        os_unfair_lock_unlock(&sUIKitCacheLock);
        [self.layer removeFromSuperlayer];
        self.superview = nil;
    }
}
- (NSArray<NSView *> *)subviews {
    os_unfair_lock_lock(&sUIKitCacheLock);
    NSArray<NSView *> *subviews = _subviews ? [_subviews copy] : @[];
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return subviews;
}
- (NSWindow *)nsWindow { return (NSWindow *)self.window; }
- (void)setNeedsDisplay:(BOOL)flag {}
- (void)setNeedsDisplayInRect:(CGRect)rect {}
- (void)display {}
- (void)updateTrackingAreas {}
- (void)viewDidChangeBackingProperties {}
- (void)viewDidMoveToWindow {}
- (CGPoint)convertPoint:(CGPoint)point fromView:(NSView *)view { return point; }
- (CGPoint)convertPoint:(CGPoint)point toView:(NSView *)view { return point; }
- (CGRect)convertRect:(CGRect)rect fromView:(NSView *)view { return rect; }
- (CGRect)convertRect:(CGRect)rect toView:(NSView *)view { return rect; }
@end

// NSImage 的实现在 ACAppKitExtras.m；这里只需要声明，供窗口图标那几处发消息。
@interface NSImage : NSObject
+ (instancetype)initWithSize:(CGSize)size;
- (instancetype)initWithSize:(CGSize)size;
@end

#pragma mark - 窗口

@interface NSWindow : ACMissingDesktopObject
@property(nonatomic) CGRect frame;
@property(nonatomic) NSUInteger styleMask;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) NSView *contentView;
@property(nonatomic, readonly) NSScreen *screen;
@property(nonatomic, readonly) CGFloat backingScaleFactor;
@property(nonatomic, getter=isVisible) BOOL visible;
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)mask backing:(NSUInteger)backing defer:(BOOL)flag;
- (void)makeKeyAndOrderFront:(id)sender;
- (void)orderFront:(id)sender;
- (void)orderOut:(id)sender;
- (void)makeKeyWindow;
- (void)close;
- (void)setContentSize:(CGSize)size;
- (void)center;
- (void)setAcceptsMouseMovedEvents:(BOOL)value;
@end

// 所有 shim NSWindow 的登记表。游戏启动后靠 CGWindowListCopyWindowInfo 反复轮询
// "我的窗口出现了没有"，而 -[NSApplication windows] 是那张快照的唯一来源；
// 不登记的话快照永远是 0 个窗口，游戏就会一直卡在轮询里（实测每轮 300+ 次同一条日志）。
static NSMutableArray<NSWindow *> *ACWindowRegistry(void) {
    static NSMutableArray *windows;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ windows = [NSMutableArray array]; });
    return windows;
}

static NSInteger ACNextWindowNumber(void) {
    static NSInteger number = 0;
    @synchronized([NSWindow class]) { return ++number; }
}

@interface ACGameRootController : UIViewController @end
@implementation ACGameRootController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
- (BOOL)shouldAutorotate { return YES; }
@end

@implementation NSWindow {
    UIWindow *_uiWindow;   // 主线程独享：只在主队列 block 里读写
    BOOL _attached;
    NSInteger _windowNumber;
    CGRect _frame;         // 受 sUIKitCacheLock 保护
    NSView *_contentView;  // 受 sUIKitCacheLock 保护（读写都显式加锁，不走自动合成）
}

- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)mask backing:(NSUInteger)backing defer:(BOOL)flag {
    self = [super init];
    if (self) {
        _frame = rect;
        _styleMask = mask;
        _title = @"AC Shadows";
        _windowNumber = ACNextWindowNumber();
        @synchronized(ACWindowRegistry()) { [ACWindowRegistry() addObject:self]; }
        ACLog(@"NSWindow init %@ mask=%lu", NSStringFromCGRect(rect), (unsigned long)mask);
    }
    return self;
}
- (instancetype)init {
    return [self initWithContentRect:CGRectMake(0, 0, 1920, 1080) styleMask:0 backing:2 defer:NO];
}
- (NSScreen *)screen { return [NSScreen mainScreen]; }
- (CGFloat)backingScaleFactor { return ACMainScreenScale(); }
- (CGRect)frame {
    os_unfair_lock_lock(&sUIKitCacheLock);
    CGRect frame = _frame;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return frame;
}
// 显式 getter：自动合成的 getter 会无锁读 _contentView，而主线程的 setContentView:
// 可能同时把它换掉（旧对象随即释放），游戏线程拿到的是未经锁保护的指针。
- (NSView *)contentView {
    os_unfair_lock_lock(&sUIKitCacheLock);
    NSView *view = _contentView;   // 锁内取强引用，解锁后即使被替换也不会悬垂
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return view;
}
- (void)setContentView:(NSView *)view {
    os_unfair_lock_lock(&sUIKitCacheLock);
    _contentView = view;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    view.window = self;
    [self ac_attachIfNeeded];
}
- (void)setContentSize:(CGSize)size {
    CGRect frame = self.frame;
    self.frame = CGRectMake(frame.origin.x, frame.origin.y, size.width, size.height);
}
- (void)setFrame:(CGRect)frame {
    os_unfair_lock_lock(&sUIKitCacheLock);
    _frame = frame;
    NSView *content = _contentView;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    CGRect contentRect = CGRectMake(0, 0, frame.size.width, frame.size.height);
    // 数值先落定，contentView.bounds 立刻可读回；真正碰 UIWindow / root view bounds /
    // CALayer 的部分全部搬到主队列，游戏线程不再跨线程读 UIKit。
    [content ac_applyFrameValue:contentRect];
    if (!content) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        content.frame = contentRect;
        UIWindow *window = self->_uiWindow;   // 只在主线程读
        if (window) content.layer.frame = window.rootViewController.view.bounds;
    });
}
- (void)ac_attachIfNeeded {
    if (_attached) return;
    _attached = YES;
    // UIKit 只能在主线程碰：connectedScenes 是主线程会增删的活集合，在游戏线程上
    // fast-enumerate 它，一旦与主线程的 scene 变动交错就是 "collection mutated
    // during enumeration" 崩溃。scene 枚举必须和 UIWindow 创建一起放进主队列 block
    //（此前只有创建是异步的、枚举留在游戏线程，正是 D2 要修的半套改造）。
    dispatch_async(dispatch_get_main_queue(), ^{
        // 主屏参数/applicationState 唯一填充点（游戏线程只读缓存）。
        ACUIKitCacheFillOnMain();
        NSView *content = nil;
        os_unfair_lock_lock(&sUIKitCacheLock);
        content = self->_contentView;
        os_unfair_lock_unlock(&sUIKitCacheLock);
        UIWindowScene *scene = nil;
        for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
            if ([candidate isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)candidate; break; }
        }
        UIWindow *window = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        window.backgroundColor = UIColor.blackColor;
        UIViewController *controller = [ACGameRootController new];
        UIView *host = [[UIView alloc] initWithFrame:window.bounds];
        host.backgroundColor = UIColor.blackColor;
        controller.view = host;
        window.rootViewController = controller;
        window.hidden = NO;
        [window makeKeyAndVisible];
        self->_uiWindow = window;
        NSView *resolved = content;
        if (resolved) {
            resolved.window = self;
            resolved.frame = host.bounds;
            resolved.layer.frame = host.bounds;
            [host.layer addSublayer:resolved.layer];
        }
        // 触控控件层要挂在承载游戏图层的那同一个 UIView 上，宿主才能把 MTKView 叠在最上面。
        // 通知名与 app/Host/ACTouchControls.h 里的 ACGameWindowAttachedNotification 保持一致。
        [[NSNotificationCenter defaultCenter] postNotificationName:@"ACGameWindowAttached"
                                                            object:window
                                                          userInfo:@{@"hostView": host}];
        ACLog(@"NSWindow attached %@ layer=%@", NSStringFromCGSize(host.bounds.size), resolved.layer);
    });
}
- (void)makeKeyAndOrderFront:(id)sender { [self ac_attachIfNeeded]; self.visible = YES; }
- (void)orderFront:(id)sender { [self ac_attachIfNeeded]; self.visible = YES; }
- (void)orderOut:(id)sender { self.visible = NO; }
- (void)makeKeyWindow {}
- (void)close {}
- (void)center {}
- (void)setAcceptsMouseMovedEvents:(BOOL)value {}

// 窗口状态与窗口句柄字段：渲染器初始化会逐项询问，任一为假就判失败；
// windowNumber/level 同时是 CGWindowListCopyWindowInfo 快照里那两个字段的来源，
// 走兜底（返回 nil）会被当成 0，窗口看起来就像"编号 0 的幽灵窗口"。
- (BOOL)isKeyWindow { return _attached; }
- (BOOL)isMainWindow { return _attached; }
- (BOOL)isVisible { return _visible; }
- (BOOL)isOpaque { return YES; }
- (CGFloat)alphaValue { return 1.0; }
- (void)setAlphaValue:(CGFloat)value {}
- (void)setOpaque:(BOOL)value {}
- (void)setHasShadow:(BOOL)value {}
- (void)setLevel:(NSInteger)level {}
- (void)setReleasedWhenClosed:(BOOL)value {}
- (void)setColorSpace:(id)colorSpace {}
- (NSUInteger)occlusionState { return 2; }   // NSWindowOcclusionStateVisible
- (NSInteger)windowNumber { return _windowNumber; }
- (NSInteger)level { return 0; }
- (CGRect)contentRectForFrameRect:(CGRect)frame { return frame; }
- (CGRect)frameRectForContentRect:(CGRect)rect { return rect; }
@end

#pragma mark - 窗口图标（桌面专有的视觉属性，iOS 上没有对应物）

// 游戏会拿窗口图标/最小化缩略图这些桌面概念；iOS 上全部做成无害的 setter，
// 关键是不能落进兜底分支——兜底只对未知 selector 返回 nil，而 setter 返回 nil 看似无事，
// 却会让后续读取该属性的代码拿到错类型。
@implementation NSWindow (ACIcon)
- (void)setRepresentation:(NSImage *)image {}
- (NSImage *)representation { return [[NSImage alloc] initWithSize:CGSizeMake(64, 64)]; }
- (void)setMiniwindowImage:(NSImage *)image {}
- (void)setMiniwindowTitle:(NSString *)title {}
- (void)setDocumentEdited:(BOOL)edited {}
- (BOOL)isDocumentEdited { return NO; }
- (void)setMovableByWindowBackground:(BOOL)value {}
- (void)setHidesOnDeactivate:(BOOL)value {}
- (void)setSharingType:(NSUInteger)type {}
@end

#pragma mark - 视图控制器

@interface NSViewController : ACMissingDesktopObject
@property(nonatomic, strong) NSView *view;
- (instancetype)initWithNibName:(NSString *)name bundle:(id)bundle;
@end

@implementation NSViewController
- (instancetype)initWithNibName:(NSString *)name bundle:(id)bundle {
    self = [super init];
    if (self) { _view = [[NSView alloc] initWithFrame:CGRectZero]; }
    return self;
}
@end

#pragma mark - 应用

@interface NSApplication : ACMissingDesktopObject
@property(nonatomic, weak) id delegate;
@property(nonatomic) NSUInteger presentationOptions;
+ (NSApplication *)sharedApplication;
- (BOOL)isActive;
// 真实 AppKit 的形态：异常上报入口是实例方法（类方法一并保留作双保险）。
- (void)reportException:(NSException *)exception;
- (void)run;
- (void)stop:(id)sender;
- (void)terminate:(id)sender;
- (void)activateIgnoringOtherApps:(BOOL)flag;
- (NSInteger)activationPolicy;
- (BOOL)setActivationPolicy:(NSInteger)policy;
- (NSArray *)windows;
- (id)keyWindow;
- (id)mainWindow;
@end

id NSApp;

// 插桩（2026-11-04 晚）：`+[NSApplication reportException:]` 是系统 run loop 捕获异常后
// 的调用入口，而 MacCompat 从来没有实现过它 —— 每次调用都抛 unrecognized selector，
// 异常再被 run loop 捕获又调回来，形成每帧一次的自激循环（19:27 那轮 20976 行 UNIMPL）。
// 下面给出显式实现：只记录异常 name/reason/callStack 后吞掉（与旧兜底返回 nil 语义一致），
// 目的是把"谁在每帧抛什么异常"暴露出来，同时终止递归。
// 真实 AppKit 的形态是实例方法 -[NSApplication reportException:]（系统 run loop
// 捕获异常后调它）。2026-11-05 真机日志定性：本轮 UNIMPL 全走 resolveInstanceMethod
// （类方法侧 RESOLVE 插桩 0 行，existingImp= 非空证明类方法已在册）→ 风暴是实例侧
// 查找失败的自激循环。所以类方法 + 实例方法都要有，且共用限流日志。
static uintptr_t sACReportExceptionCount;

static void ACLogReportException(NSException *exception) {
    uintptr_t index = __atomic_add_fetch(&sACReportExceptionCount, 1, __ATOMIC_RELAXED);
    // 限流：前 5 次全量，之后每 200 次一行，避免又一次把日志冲爆。
    if (index > 5 && index % 200 != 0) return;
    @try {
        ACLog(@"REPORTEXC #%lu name=%@ reason=%@", (unsigned long)index,
              exception.name ?: @"(nil)", exception.reason ?: @"(nil)");
        NSArray<NSString *> *stack = exception.callStackSymbols;
        NSUInteger depth = MIN(stack.count, (NSUInteger)14);
        for (NSUInteger frame = 0; frame < depth; frame++) {
            ACLog(@"REPORTEXC   %@", stack[frame]);
        }
    } @catch (NSException *inner) {
        ACLog(@"REPORTEXC #%lu 读取异常信息时二次抛出 %@: %@", (unsigned long)index,
              inner.name ?: @"?", inner.reason ?: @"?");
    }
}

@implementation NSApplication {
    BOOL _shouldTerminate;
    pthread_mutex_t _runLock;
    pthread_cond_t _runCondition;
}
- (void)reportException:(NSException *)exception {
    ACLogReportException(exception);
}
+ (void)reportException:(NSException *)exception {
    ACLogReportException(exception);
}
+ (NSApplication *)sharedApplication {
    static NSApplication *application;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ application = [NSApplication new]; });
    return application;
}
- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_runLock, NULL);
        pthread_cond_init(&_runCondition, NULL);
    }
    return self;
}
- (BOOL)isActive {
    // applicationState 只在主线程读（见 ACUIKitCacheFillOnMain 的通知维护）。
    ACUIKitCacheEnsure();
    os_unfair_lock_lock(&sUIKitCacheLock);
    BOOL active = sApplicationActive;
    os_unfair_lock_unlock(&sUIKitCacheLock);
    return active;
}
- (void)run {
    // 宿主的主线程跑 UIKit，这里是被游戏 main() 在自己的线程上调用的"AppKit 主循环"。
    // 不能纯阻塞：引擎会在这个线程的 run loop 上挂 timer/source，纯 pthread 等待会让
    // 那些回调永不触发，游戏停在初始化之后。改成按 50ms 节拍驱动本线程的 CFRunLoop
    //（CFRunLoop 在 iOS 上同样可用，不是 macOS 独占）；线程没有 source 时 run loop
    // 会立刻 Finished，这时补一小段睡眠，避免把 CPU 钉满。
    _shouldTerminate = NO;
    ACLog(@"NSApplication run loop 开始");
    int bootstrapTicks = 0;
    // 默认开启引导构造（点图标启动没有环境变量，不引导则 Loading Thread 读到
    // null 单例直接崩）；显式设 AC_BOOTSTRAP_ENGINE=0 才跳过。
    const char *bootstrapEnv = getenv("AC_BOOTSTRAP_ENGINE");
    BOOL bootstrapped = bootstrapEnv != NULL && bootstrapEnv[0] == '0';
    while (!_shouldTerminate) {
        @autoreleasepool {
            CFOptionFlags result = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
            if (result == kCFRunLoopRunFinished) usleep(20000);
        }
        // 引擎的两个全局单例必须在 main 起来、线程堆就绪后才能构造；
        // 宿主不自己造，游戏里没人造，后续线程就会读到 null。这里每 4 拍试一次，
        // 直到构造成功（ACBootstrapEngineObjects 在堆没就绪时会返回 NO）。
        if (!bootstrapped && ++bootstrapTicks % 4 == 0) {
            BOOL (*hook)(void) = (BOOL (*)(void))dlsym(RTLD_DEFAULT, "ACBootstrapEngineObjects");
            if (!hook) {
                if (bootstrapTicks == 4) ACLog(@"BOOTSTRAP 宿主钩子不可见");
            } else if (hook()) {
                bootstrapped = YES;
            }
        }
    }
    ACLog(@"NSApplication run loop 结束");
}
- (void)stop:(id)sender {
    [self ac_requestTermination];
}
- (void)terminate:(id)sender {
    ACLog(@"NSApplication terminate");
    [self ac_requestTermination];
}
- (void)ac_requestTermination {
    pthread_mutex_lock(&_runLock);
    _shouldTerminate = YES;
    pthread_cond_broadcast(&_runCondition);
    pthread_mutex_unlock(&_runLock);
}
- (void)activateIgnoringOtherApps:(BOOL)flag {}
- (NSInteger)activationPolicy { return 0; }   // NSApplicationActivationPolicyRegular
- (BOOL)setActivationPolicy:(NSInteger)policy { return YES; }
- (NSArray *)windows {
    // 快照必须非空：游戏启动后会一直轮询 CGWindowListCopyWindowInfo 等自己的窗口，
    // 这里返回 @[] 就等于告诉它"窗口还不存在"，整条启动链就停在这一步。
    @synchronized(ACWindowRegistry()) { return [ACWindowRegistry() copy]; }
}
- (id)keyWindow {
    @synchronized(ACWindowRegistry()) { return ACWindowRegistry().firstObject; }
}
- (id)mainWindow {
    @synchronized(ACWindowRegistry()) { return ACWindowRegistry().firstObject; }
}
@end

__attribute__((constructor)) static void ACInstallApplication(void) {
    NSApp = [NSApplication sharedApplication];
}

// 引擎在 main() 里调用它。iOS 上 UIKit 的主循环由宿主 app 负责，
// 这里只把 AppKit 的“启动完成”回调补上，然后阻塞到进程结束。
int NSApplicationMain(int argc, const char *argv[]) {
    ACLog(@"NSApplicationMain argc=%d", argc);
    NSApplication *application = [NSApplication sharedApplication];
    id delegate = application.delegate;
    ACLog(@"NSApplicationMain delegate=%@", delegate);
    NSNotification *willFinish = [NSNotification notificationWithName:@"NSApplicationWillFinishLaunchingNotification" object:application];
    NSNotification *didFinish = [NSNotification notificationWithName:@"NSApplicationDidFinishLaunchingNotification" object:application];
    SEL willSelector = @selector(applicationWillFinishLaunching:);
    SEL didSelector = @selector(applicationDidFinishLaunching:);
    ACLog(@"NSApplicationMain will=%d did=%d",
          [delegate respondsToSelector:willSelector], [delegate respondsToSelector:didSelector]);
    if ([delegate respondsToSelector:willSelector]) {
        ACLog(@"-> applicationWillFinishLaunching:");
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, willSelector, willFinish);
        ACLog(@"<- applicationWillFinishLaunching:");
    }
    if ([delegate respondsToSelector:didSelector]) {
        ACLog(@"-> applicationDidFinishLaunching:");
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, didSelector, didFinish);
        ACLog(@"<- applicationDidFinishLaunching:");
    }
    ACLog(@"NSApplicationMain entering run loop");
    [application run];
    ACLog(@"NSApplicationMain run loop exited");
    return 0;
}

#pragma mark - NSBundle（AppKit 追加的资源查找接口）

// NSBundle 是 Foundation 的真实类，不能靠 ACMissingDesktopObject 兜底，
// 所以 AppKit 额外加的那几个 selector 必须显式补。游戏启动时会调
// -[NSBundle URLForImageResource:]（找窗口图标一类资源），iOS 上没有实现就会抛
// unrecognized selector 直接杀进程。
@implementation NSBundle (ACAppKit)

- (NSURL *)URLForImageResource:(NSString *)name {
    if (name.length == 0) return nil;
    NSString *path = [self pathForResource:name ofType:nil];
    if (!path) path = [self pathForResource:name ofType:@"png"];
    if (!path) path = [self pathForResource:name ofType:@"tiff"];
    if (!path) path = [self pathForResource:name ofType:@"icns"];
    ACLog(@"NSBundle URLForImageResource:%@ -> %@", name, path ?: @"nil");
    return path ? [NSURL fileURLWithPath:path] : nil;
}

@end

#pragma mark - 应用图标

@implementation NSApplication (ACIcon)
- (void)setApplicationIconImage:(NSImage *)image {}
- (NSImage *)applicationIconImage { return [[NSImage alloc] initWithSize:CGSizeMake(64, 64)]; }
@end

#pragma mark - MTLDevice 容错

// 游戏的 Metal 初始化会调用 macOS 才有的 MTLDevice 属性：
// -setShouldMaximizeConcurrentCompilation: 在 iOS 的 AGXG17GDevice 上不存在，
// 直接发消息会抛 NSInvalidArgumentException 并中断窗口/渲染器初始化。
// 这里只补这一对（不要用通用兜底：某些 selector 的返回值必须非空，
// 一律返回 nil 反而会让 Metal 内部逻辑踩空）。
static void ACMetalSetMaximizeConcurrentCompilation(id self, SEL _cmd, BOOL value) {}
static BOOL ACMetalShouldMaximizeConcurrentCompilation(id self, SEL _cmd) { return NO; }

void ACInstallMetalShims(id device) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!device) return;
        Class cls = object_getClass(device);    // 具体设备类，如 AGXG17GDevice
        BOOL addedA = class_addMethod(cls, @selector(setShouldMaximizeConcurrentCompilation:),
                                      (IMP)ACMetalSetMaximizeConcurrentCompilation, "v@:B");
        BOOL addedB = class_addMethod(cls, @selector(shouldMaximizeConcurrentCompilation),
                                      (IMP)ACMetalShouldMaximizeConcurrentCompilation, "B@:");
        ACLog(@"MTLDevice 兼容 device=%s setter=%d getter=%d", class_getName(cls), addedA, addedB);
    });
}
