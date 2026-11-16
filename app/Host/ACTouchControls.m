#import "ACTouchControls.h"

#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdarg.h>
#import <stdio.h>
#import <strings.h>

#if __has_include(<TouchController/TouchController.h>)
#import <TouchController/TouchController.h>
#define AC_HAS_TOUCHCONTROLLER_HEADERS 1
#endif

NSString *const ACGameWindowAttachedNotification = @"ACGameWindowAttached";

// MARK: - 日志

/// 写 stderr + Documents/ac-touch.log。设备上没法看控制台，日志文件是唯一证据。
static void ACTCLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "[ACTC] %s\n", line.UTF8String ?: "");

    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                  NSUserDomainMask, YES).firstObject;
        path = [documents stringByAppendingPathComponent:@"ac-touch.log"];
    });
    if (path.length == 0) return;
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"MM-dd HH:mm:ss";
    NSString *stamp = [formatter stringFromDate:NSDate.date];
    FILE *file = fopen(path.fileSystemRepresentation, "a");
    if (!file) return;
    fprintf(file, "%s %s\n", stamp.UTF8String ?: "", line.UTF8String ?: "");
    fclose(file);
}

static BOOL ACTCEnabled(void) {
    const char *value = getenv("AC_TOUCH_CONTROL");
    if (!value || !value[0]) return YES;                       // 默认开
    return strcasecmp(value, "0") != 0 && strcasecmp(value, "off") != 0;
}

// MARK: - 游戏对 GCController 的查询探针

/// 游戏只要在启动/运行中查过 `GCController.controllers`，这里就会留下调用方镜像名。
/// 这是「控件能不能驱动游戏」唯一不靠猜的证据，所以默认开启（AC_TC_PROBE=0 可关）。
static IMP acOriginalControllersIMP;
static NSInteger acControllersProbeLogs;
static void ACInstallControllersProbe(void) {
    Class controllerClass = NSClassFromString(@"GCController");
    if (!controllerClass) { ACTCLog(@"PROBE 找不到 GCController 类"); return; }
    Method method = class_getClassMethod(controllerClass, @selector(controllers));
    if (!method) { ACTCLog(@"PROBE +[GCController controllers] 不是 ObjC 方法，跳过"); return; }

    acOriginalControllersIMP = method_getImplementation(method);
    __block IMP original = acOriginalControllersIMP;
    IMP replacement = imp_implementationWithBlock(^id(id target) {
        id result = ((id (*)(id, SEL))original)(target, @selector(controllers));
        if (acControllersProbeLogs < 12) {
            acControllersProbeLogs += 1;
            Dl_info info = {0};
            void *caller = __builtin_return_address(0);
            const char *image = (dladdr(caller, &info) != 0 && info.dli_fname)
                                    ? info.dli_fname : "?";
            ACTCLog(@"PROBE controllers 调用 #%ld 来自 %s count=%lu",
                    (long)acControllersProbeLogs, image,
                    (unsigned long)([result isKindOfClass:NSArray.class]
                                        ? [(NSArray *)result count] : 0));
        }
        return result;
    });
    method_setImplementation(method, replacement);
    ACTCLog(@"PROBE 已挂到 +[GCController controllers]");
}

// MARK: - 触摸层

@class ACTouchSurfaceView;

@interface ACTouchControls () <MTKViewDelegate>
@end

@interface ACTouchSurfaceView : MTKView
@end

// MARK: - 实现

@implementation ACTouchControls {
    id _controller;                 // TCTouchController，弱链接后用 id 持有，避免类型可见性问题
    ACTouchSurfaceView *_surface;
    id<MTLCommandQueue> _queue;
    BOOL _started;
    BOOL _running;
    BOOL _attachedOnce;
    BOOL _loggedFirstFrame;
    CGPoint _stickCenter;           // M2 自检用：控件创建时的实际位置
    CGPoint _buttonCenter;
    __unsafe_unretained UITouch *_touchSlots[10];
}

+ (instancetype)shared {
    static ACTouchControls *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [ACTouchControls new]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // 通知早于窗口挂载也可能先到，所以观察者放在 init，不依赖 start 的顺序。
        __weak typeof(self) weakSelf = self;
        [NSNotificationCenter.defaultCenter addObserverForName:ACGameWindowAttachedNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *note) {
            UIView *host = note.userInfo[@"hostView"];
            if ([host isKindOfClass:UIView.class]) [weakSelf attachToHostView:host];
        }];
    }
    return self;
}

- (BOOL)isRunning { return _running; }

- (BOOL)startIfSupported {
    if (!NSThread.isMainThread) {
        ACTCLog(@"start 必须在主线程调用，忽略");
        return NO;
    }
    if (_started) return _running;
    _started = YES;

    if (!ACTCEnabled()) {
        ACTCLog(@"AC_TOUCH_CONTROL=off，不创建触控控件");
        return NO;
    }

#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        if (!TCTouchController.isSupported) {
            ACTCLog(@"M1 TCTouchController.isSupported = NO（本机不支持，直接放弃）");
            return NO;
        }
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) { ACTCLog(@"M1 MTLCreateSystemDefaultDevice 失败"); return NO; }

        _queue = [device newCommandQueue];

        CGRect bounds = UIScreen.mainScreen.bounds;
        ACTouchSurfaceView *surface = [[ACTouchSurfaceView alloc] initWithFrame:bounds device:device];
        surface.opaque = NO;
        surface.backgroundColor = UIColor.clearColor;
        surface.layer.opaque = NO;
        surface.clearColor = MTLClearColorMake(0, 0, 0, 0);
        surface.preferredFramesPerSecond = 60;
        surface.multipleTouchEnabled = YES;
        surface.delegate = self;
        _surface = surface;

        TCTouchControllerDescriptor *descriptor =
            [[TCTouchControllerDescriptor alloc] initWithMTKView:surface];
        TCTouchController *controller = [[TCTouchController alloc] initWithDescriptor:descriptor];
        _controller = controller;
        ACTCLog(@"M1 TCTouchController 创建 ok device=%@ size=%.0fx%.0f drawable=%.0fx%.0f",
                device.name, surface.bounds.size.width, surface.bounds.size.height,
                surface.drawableSize.width, surface.drawableSize.height);

        // M1 只放两个控件：左摇杆 + A 键。它们的位置同时用来验证 offset 的符号方向。
        TCThumbstickDescriptor *stick = [TCThumbstickDescriptor new];
        stick.label = TCControlLabel.leftThumbstick;
        stick.size = CGSizeMake(160, 160);
        stick.stickSize = CGSizeMake(64, 64);
        stick.anchor = TCControlLayoutAnchorBottomLeft;
        stick.anchorCoordinateSystem = TCControlLayoutAnchorCoordinateSystemRelative;
        stick.offset = CGPointMake(150, -150);
        stick.hidesWhenNotPressed = NO;
        stick.backgroundContents = [TCControlContents thumbstickBackgroundContentsOfSize:stick.size
                                                                              controller:controller];
        stick.stickContents = [TCControlContents thumbstickStickContentsOfSize:stick.stickSize
                                                                     controller:controller];
        TCThumbstick *addedStick = [controller addThumbstickWithDescriptor:stick];

        TCButtonDescriptor *button = [TCButtonDescriptor new];
        button.label = TCControlLabel.buttonA;
        button.size = CGSizeMake(72, 72);
        button.anchor = TCControlLayoutAnchorBottomRight;
        button.anchorCoordinateSystem = TCControlLayoutAnchorCoordinateSystemRelative;
        button.offset = CGPointMake(-130, -130);
        button.contents = [TCControlContents buttonContentsForSystemImageNamed:@"circle.fill"
                                                                         size:button.size
                                                                        shape:TCControlContentsButtonShapeCircle
                                                                   controller:controller];
        TCButton *addedButton = [controller addButtonWithDescriptor:button];

        ACTCLog(@"M1 控件 stick=%d position=%.0f,%.0f button=%d position=%.0f,%.0f",
                addedStick != nil,
                addedStick ? addedStick.position.x : -1, addedStick ? addedStick.position.y : -1,
                addedButton != nil,
                addedButton ? addedButton.position.x : -1, addedButton ? addedButton.position.y : -1);

        [controller connect];
        _running = YES;

        ACTCLog(@"M1 connect 完成 isConnected=%d", controller.isConnected);
        [self logControllerState:@"after-connect"];

        // connect 之后系统会异步发布控制器；1.5 s 再看一眼，能区分「立刻可见」和「稍后可见」。
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [weakSelf logControllerState:@"after-1.5s"]; });

        // M2：游戏窗口可能很久不出现（甚至在死循环里不出来），覆盖层不能一直等着。
        // 建立后 1 s 还没挂到游戏 host view，就先挂到当前 key window，
        // 之后游戏窗口一旦建好，通知仍会把它挪到真正的 host view 上。
        _stickCenter = addedStick.position;
        _buttonCenter = addedButton.position;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [weakSelf attachToFallbackHost]; });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [weakSelf attachToFallbackHost]; });

        // M2 自检：合成触摸喂给控制器，再读回 GCController 的按键/轴值。
        // 这是「控件真的能产生输入」唯一的机械证明，不依赖游戏是否进入可玩状态。
        if (getenv("AC_TC_SELFTEST") && strcasecmp(getenv("AC_TC_SELFTEST"), "0") != 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [weakSelf runSelfTest]; });
        }

        if (getenv("AC_TC_PROBE") && strcasecmp(getenv("AC_TC_PROBE"), "0") == 0) {
            ACTCLog(@"AC_TC_PROBE=0，不挂 controllers 探针");
        } else {
            ACInstallControllersProbe();
        }

        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(controllerDidConnect:)
                                                   name:GCControllerDidConnectNotification
                                                 object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(controllerDidDisconnect:)
                                                   name:GCControllerDidDisconnectNotification
                                                 object:nil];
        return YES;
    }
    ACTCLog(@"M1 系统低于 iOS 26，TouchController 不可用");
    return NO;
#else
    ACTCLog(@"M1 编译期没有 TouchController 头文件，跳过");
    return NO;
#endif
}

- (void)logControllerState:(NSString *)tag {
#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        TCTouchController *controller = _controller;
        GCController *gameController = controller.controller;
        NSArray<NSString *> *names = gameController.physicalInputProfile.buttons.allKeys;
        ACTCLog(@"M1[%@] isConnected=%d vendor=%@ category=%@ buttons=%lu %@ controllers=%lu current=%@",
                tag, controller.isConnected,
                gameController.vendorName ?: @"?", gameController.productCategory ?: @"?",
                (unsigned long)names.count,
                [[names subarrayWithRange:NSMakeRange(0, MIN(names.count, 8u))]
                    componentsJoinedByString:@","],
                (unsigned long)GCController.controllers.count,
                GCController.current.productCategory ?: @"-");
    }
#endif
}

- (void)controllerDidConnect:(NSNotification *)note {
    GCController *controller = note.object;
    ACTCLog(@"NOTIFY didConnect vendor=%@ category=%@", controller.vendorName ?: @"?",
            controller.productCategory ?: @"?");
}

- (void)controllerDidDisconnect:(NSNotification *)note {
    GCController *controller = note.object;
    ACTCLog(@"NOTIFY didDisconnect vendor=%@ category=%@", controller.vendorName ?: @"?",
            controller.productCategory ?: @"?");
}

- (void)attachToHostView:(UIView *)hostView {
    if (!NSThread.isMainThread) {
        ACTCLog(@"attach 必须在主线程，忽略");
        return;
    }
    if (!_surface || !hostView) {
        ACTCLog(@"attach 跳过 surface=%d host=%d", _surface != nil, hostView != nil);
        return;
    }
    if (_surface.superview == hostView) return;
    _surface.frame = hostView.bounds;
    _surface.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [hostView addSubview:_surface];
    // 新加进层级后 MTKView 才会产生 drawable；尺寸必须同步一次给 TCTouchController。
    [self syncSizes];
    if (!_attachedOnce) {
        _attachedOnce = YES;
        ACTCLog(@"attach ok host=%@ bounds=%.0fx%.0f", NSStringFromClass(hostView.class),
                hostView.bounds.size.width, hostView.bounds.size.height);
    }
}

/// 游戏窗口还没出现时的兜底：挂到当前 key window 的根视图上。
/// 游戏窗口一旦建好会发通知，attachToHostView: 会把覆盖层挪过去。
- (void)attachToFallbackHost {
    if (!_surface || _surface.superview) return;
    UIWindow *key = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) { key = window; break; }
        }
        if (key) break;
    }
    UIView *host = key.rootViewController.view;
    ACTCLog(@"M2 attach 兜底 window=%d host=%@", key != nil, NSStringFromClass(host.class));
    [self attachToHostView:host];
}

/// M2 自检：合成触摸 → 读回 GCController 的按键/轴值。
- (void)runSelfTest {
#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        TCTouchController *controller = _controller;
        GCExtendedGamepad *pad = controller.controller.extendedGamepad;
        if (!controller || !pad) { ACTCLog(@"M2 SELFTEST 跳过（controller/pad 为空）"); return; }

        // A 键：按下后立即读一次、200 ms 后再读一次，然后抬起。
        [controller handleTouchBeganAtPoint:_buttonCenter index:0];
        ACTCLog(@"M2 SELFTEST buttonA pressed(即时)=%d", pad.buttonA.isPressed);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ACTCLog(@"M2 SELFTEST buttonA pressed(200ms)=%d 期望 1", pad.buttonA.isPressed);
            [controller handleTouchEndedAtPoint:self->_buttonCenter index:0];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                ACTCLog(@"M2 SELFTEST buttonA pressed(抬起后)=%d 期望 0", pad.buttonA.isPressed);
            });
        });

        // 左摇杆：中心按下 → 右上方拖动。
        [controller handleTouchBeganAtPoint:_stickCenter index:1];
        CGPoint drag = CGPointMake(_stickCenter.x + 45, _stickCenter.y - 45);
        [controller handleTouchMovedAtPoint:drag index:1];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ACTCLog(@"M2 SELFTEST leftThumbstick x=%.2f y=%.2f 期望 x>0",
                    pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value);
            [controller handleTouchEndedAtPoint:drag index:1];
        });

        // hitTest 门限：控件中心必须命中（拦下触摸），屏幕空白处必须放行给下层。
        CGPoint empty = CGPointMake(_surface.bounds.size.width * 0.5, _surface.bounds.size.height * 0.5);
        ACTCLog(@"M2 HITTEST stick=%d button=%d empty=%d 期望 1/1/0",
                [self hasControlAtPoint:_stickCenter], [self hasControlAtPoint:_buttonCenter],
                [self hasControlAtPoint:empty]);
    }
#endif
}

- (void)syncSizes {
#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        TCTouchController *controller = _controller;
        if (!controller || !_surface) return;
        controller.size = _surface.bounds.size;
        controller.drawableSize = _surface.drawableSize;
    }
#endif
}

- (void)stop {
#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        TCTouchController *controller = _controller;
        [controller disconnect];
    }
#endif
    [_surface removeFromSuperview];
    _surface = nil;
    _controller = nil;
    _running = NO;
    ACTCLog(@"stop");
}

// MARK: MTKViewDelegate

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    [self syncSizes];
}

- (void)drawInMTKView:(MTKView *)view {
#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        TCTouchController *controller = _controller;
        if (!controller) return;
        controller.size = view.bounds.size;
        controller.drawableSize = view.drawableSize;

        MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
        if (!pass || !_queue) return;
        id<MTLCommandBuffer> buffer = [_queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
        [controller renderUsingRenderCommandEncoder:encoder];
        [encoder endEncoding];
        [buffer presentDrawable:view.currentDrawable];
        [buffer commit];
        if (!_loggedFirstFrame) {
            _loggedFirstFrame = YES;
            ACTCLog(@"M2 首帧渲染 ok size=%.0fx%.0f drawable=%.0fx%.0f",
                    view.bounds.size.width, view.bounds.size.height,
                    view.drawableSize.width, view.drawableSize.height);
        }
    }
#endif
}

- (BOOL)hasControlAtPoint:(CGPoint)point {
#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        TCTouchController *controller = _controller;
        return controller && [controller controlAtPoint:point] != nil;
    }
#endif
    return NO;
}

// MARK: 触摸槽位

- (NSInteger)slotForTouch:(UITouch *)touch create:(BOOL)create {
    // UITouch 由 UIKit 在整个手势期间持有；槽位只做地址映射，事件结束/取消时清空，
    // 因此这里保持 __unsafe_unretained（不能给 C 数组做 weak，也不需要额外 retain）。
    for (NSInteger index = 0; index < 10; index++) {
        if (_touchSlots[index] == touch) return index;
    }
    if (!create) return -1;
    for (NSInteger index = 0; index < 10; index++) {
        if (_touchSlots[index] == nil) {
            _touchSlots[index] = touch;
            return index;
        }
    }
    return -1;
}

- (void)releaseSlot:(NSInteger)index {
    if (index >= 0 && index < 10) _touchSlots[index] = nil;
}

// MARK: 触摸转发

- (void)forwardTouches:(NSSet<UITouch *> *)touches
                  phase:(NSInteger)phase          // 0 began / 1 moved / 2 ended
                   view:(UIView *)view {
#ifdef AC_HAS_TOUCHCONTROLLER_HEADERS
    if (@available(iOS 26.0, *)) {
        TCTouchController *controller = _controller;
        if (!controller) return;
        for (UITouch *touch in touches) {
            // create 只在 began 为 YES：moved/ended 遇到未知触摸说明 began 被别的视图
            // 吃掉了，此时不建槽、直接丢弃，避免槽位被没有结束事件的触摸占死。
            NSInteger index = [self slotForTouch:touch create:(phase == 0)];
            if (index < 0) {
                ACTCLog(@"touch phase=%ld 无可用槽位，丢弃该事件", (long)phase);
                continue;
            }
            CGPoint point = [touch locationInView:view];
            BOOL handled = NO;
            if (phase == 0) {
                handled = [controller handleTouchBeganAtPoint:point index:index];
            } else if (phase == 1) {
                [controller handleTouchMovedAtPoint:point index:index];
                handled = YES;
            } else {
                [controller handleTouchEndedAtPoint:point index:index];
                handled = YES;
            }
            if (phase == 2) {
                // 结束/取消无条件释放：旧逻辑的 `if (!handled)` 在 phase==2 永远不成立
                // （handled 恒为 YES），槽位只增不减，10 次触摸后所有新触摸都被丢弃。
                [self releaseSlot:index];
            } else if (!handled) {
                ACTCLog(@"touch %ld 未被控件吃下（index=%ld point=%.0f,%.0f）",
                        (long)phase, (long)index, point.x, point.y);
                [self releaseSlot:index];
            }
        }
    }
#endif
}

@end

@implementation ACTouchSurfaceView

/// 只有落在控件上的触摸才拦下来，其余返回 nil 让给下层（游戏图层 / 宿主 UI）。
/// 否则这块全屏视图会把所有触摸都吞掉。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (event.type != UIEventTypeTouches) return nil;
    if (![[ACTouchControls shared] hasControlAtPoint:point]) return nil;
    return self;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[ACTouchControls shared] forwardTouches:touches phase:0 view:self];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[ACTouchControls shared] forwardTouches:touches phase:1 view:self];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[ACTouchControls shared] forwardTouches:touches phase:2 view:self];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [[ACTouchControls shared] forwardTouches:touches phase:2 view:self];
}

@end
