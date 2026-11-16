#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 游戏自己的 UIWindow 挂好内容层之后发这条通知（userInfo[@"hostView"] 是承载层）。
/// 由 MacCompat 的 NSWindow shim 发，宿主在这里接。
extern NSString *const ACGameWindowAttachedNotification;

/// TouchController（iOS 26+）的宿主侧封装。
///
/// 这层只做四件事：给 TCTouchController 一块透明 MTKView 作为画布、把 UITouch 转成
/// index 喂给控件、在自己的 render pass 里调 `renderUsingRenderCommandEncoder:`、
/// 把 `connect` 产出的 GCController 交给游戏。
///
/// M1 阶段只建两个控件（左摇杆 + A 键）用来验证通路，布局细节留给 M3。
@interface ACTouchControls : NSObject

+ (instancetype)shared;

/// 建 MTKView 与 TCTouchController 并 `connect`。必须在主线程调用。
/// 调用方应在游戏 `entry()` 之前调用，保证早于游戏输入初始化。
/// 返回 NO 表示设备/系统不支持或已被开关关掉（不会留下任何副作用）。
- (BOOL)startIfSupported;

/// 把控件层挂到给定 host view 上（主线程）。重复调用安全。
- (void)attachToHostView:(UIView *)hostView;

/// 断开并移除控件层。主线程。
- (void)stop;

@property (nonatomic, readonly, getter=isRunning) BOOL running;

@end

NS_ASSUME_NONNULL_END
