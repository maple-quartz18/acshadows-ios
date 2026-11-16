#import "ACHaptics.h"
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 首页上的手柄振动面板：按键配置 + 强度/锐度/时长 + 测试振动。
@interface ACHapticsPanel : UIView

@property (nonatomic, strong, nullable) ACGamepadHaptics *engine;
/// 面板里最新一条诊断日志（给宿主页脚显示用，可选）。
@property (nonatomic, copy, nullable) void (^onLog)(NSString *line);

@end

NS_ASSUME_NONNULL_END
