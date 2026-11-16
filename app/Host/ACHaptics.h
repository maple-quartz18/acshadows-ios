#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 手柄振动配置。字段集合刻意保持和上游 `emu/app/Compat/GamepadHaptics.m` 一致：
/// 只有触发按键、强度、锐度、时长四项，不再加波形/包络/多段 pattern。
@interface ACHapticsConfig : NSObject

/// 触发按键：单个别名（a b x y …）、"all"、或空格/逗号分隔的列表；
/// 也接受原始 GCInput 元素名（如 "Button A"）。
@property (nonatomic, copy) NSString *buttonSpec;
/// 振动强度 0...1
@property (nonatomic) double intensity;
/// 振动锐度 0...1（越低越闷，越高越脆）
@property (nonatomic) double sharpness;
/// 持续时间（毫秒）。0~1 ms 视为瞬时脉冲。
@property (nonatomic) double durationMs;

/// 时长上限。UI 滑杆与钳制共用这一个常量，避免上限写两份导致钳制失效。
@property (class, readonly) double maxDurationMs;
/// 默认值：all / 1.0 / 0 / 500 ms（对齐上游 cfg 值）。
@property (class, readonly) ACHapticsConfig *defaults;

- (ACHapticsConfig *)normalized;

/// 从 UserDefaults 读回上次的配置（没有则返回默认值）。
+ (instancetype)savedConfig;
/// 防抖持久化：0.3 s 内多次改动只写一次；进后台时用 `flushPersist` 兜底。
- (void)schedulePersist;
+ (void)flushPersist;

@end

typedef NS_ENUM(NSInteger, ACHapticsAvailability) {
    /// 还没检测到手柄，不能当成"不支持"渲染，否则"没接柄"看起来像出错。
    ACHapticsAvailabilityUnknown = 0,
    ACHapticsAvailabilitySupported,
    ACHapticsAvailabilityUnsupported,
};

@interface ACHapticsState : NSObject

@property (nonatomic) BOOL connected;
@property (nonatomic, copy) NSString *vendorName;
@property (nonatomic, copy) NSString *productCategory;
@property (nonatomic) ACHapticsAvailability availability;
@property (nonatomic) BOOL configured;
@property (nonatomic) NSInteger matchedElements;
@property (nonatomic) NSInteger totalElements;
@property (nonatomic) BOOL pressed;
@property (nonatomic) NSInteger fireCount;
@property (nonatomic, strong, nullable) NSDate *lastFire;

@end

/// 60 Hz 轮询手柄输入，在按键上升沿用 Core Haptics 播一段触觉。
///
/// 沿用上游验证过的四条结论（不要改回去）：
/// 1. 轮询 `GCController.current`，不注册 `pressedChangedHandler`（该槽位是
///    "最后设置者拥有"，会和其它输入路径互相抢占）；
/// 2. 只认上升沿 + 0.12 s 去抖，否则按住键会被触发 60 次/秒；
/// 3. `CHHapticEngine` 长驻并显式重建，`resetHandler` / `stoppedHandler` 必须
///    校验实例身份，旧引擎的回调不能动新引擎；
/// 4. 换手柄时把 `prevPressed` 对齐成基线、并作废旧柄的去抖窗口。
@interface ACGamepadHaptics : NSObject

/// 状态变化回调（主线程）。
@property (nonatomic, copy, nullable) void (^onState)(ACHapticsState *state);
/// 诊断日志（主线程），只在状态变化/首次失败时产生。
@property (nonatomic, copy, nullable) void (^onLog)(NSString *line);

@property (nonatomic, strong, readonly) ACHapticsConfig *config;

- (instancetype)initWithConfig:(ACHapticsConfig *)config NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// 开始轮询（进前台调用）。
- (void)start;
/// 停止轮询并释放振动引擎（进后台调用）。
- (void)stop;
/// 更新配置（线程安全，可随时调用）。
- (void)updateConfig:(ACHapticsConfig *)config;
/// 界面上的"测试振动"：不等按键，直接打一次。
- (void)fireNow;

@end

NS_ASSUME_NONNULL_END
