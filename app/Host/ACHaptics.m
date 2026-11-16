#import "ACHaptics.h"

#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <dispatch/dispatch.h>
#import <sys/time.h>

static NSString *const kSpecKey = @"ac.haptics.buttonSpec";
static NSString *const kIntensityKey = @"ac.haptics.intensity";
static NSString *const kSharpnessKey = @"ac.haptics.sharpness";
static NSString *const kDurationKey = @"ac.haptics.durationMs";

// MARK: - 日志

static void ACHapticsLogLine(NSString *line) {
    fprintf(stderr, "[ACHaptics] %s\n", line.UTF8String ?: "");
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        path = [docs stringByAppendingPathComponent:@"ac-haptics.log"];
    });
    if (path.length == 0) return;
    NSDateFormatter *format = [[NSDateFormatter alloc] init];
    format.dateFormat = @"MM-dd HH:mm:ss";
    NSString *stamp = [format stringFromDate:NSDate.date];
    NSString *record = [NSString stringWithFormat:@"%@ %@\n", stamp, line];
    FILE *file = fopen(path.fileSystemRepresentation, "a");
    if (!file) return;
    fputs(record.UTF8String ?: "", file);
    fclose(file);
}

// MARK: - 别名表

@interface ACButtonAlias : NSObject
@property (nonatomic, copy) NSString *alias;
@property (nonatomic, copy, nullable) NSString *element;
@property (nonatomic) NSInteger dpadDirection;   // element 为 nil 时有效：0 上 1 下 2 左 3 右
@end

@implementation ACButtonAlias
+ (instancetype)alias:(NSString *)alias element:(nullable NSString *)element dpad:(NSInteger)dpad {
    ACButtonAlias *a = [ACButtonAlias new];
    a.alias = alias;
    a.element = element;
    a.dpadDirection = dpad;
    return a;
}
@end

static NSArray<ACButtonAlias *> *ACAliasTable(void) {
    static NSArray<ACButtonAlias *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @[
            [ACButtonAlias alias:@"a" element:@"Button A" dpad:-1],
            [ACButtonAlias alias:@"b" element:@"Button B" dpad:-1],
            [ACButtonAlias alias:@"x" element:@"Button X" dpad:-1],
            [ACButtonAlias alias:@"y" element:@"Button Y" dpad:-1],
            [ACButtonAlias alias:@"l1" element:@"Left Shoulder" dpad:-1],
            [ACButtonAlias alias:@"lb" element:@"Left Shoulder" dpad:-1],
            [ACButtonAlias alias:@"r1" element:@"Right Shoulder" dpad:-1],
            [ACButtonAlias alias:@"rb" element:@"Right Shoulder" dpad:-1],
            [ACButtonAlias alias:@"l2" element:@"Left Trigger" dpad:-1],
            [ACButtonAlias alias:@"lt" element:@"Left Trigger" dpad:-1],
            [ACButtonAlias alias:@"r2" element:@"Right Trigger" dpad:-1],
            [ACButtonAlias alias:@"rt" element:@"Right Trigger" dpad:-1],
            [ACButtonAlias alias:@"l3" element:@"Left Thumbstick Button" dpad:-1],
            [ACButtonAlias alias:@"r3" element:@"Right Thumbstick Button" dpad:-1],
            [ACButtonAlias alias:@"select" element:@"Button Share" dpad:-1],
            [ACButtonAlias alias:@"share" element:@"Button Share" dpad:-1],
            [ACButtonAlias alias:@"back" element:@"Button Share" dpad:-1],
            [ACButtonAlias alias:@"start" element:@"Button Menu" dpad:-1],
            [ACButtonAlias alias:@"menu" element:@"Button Menu" dpad:-1],
            [ACButtonAlias alias:@"options" element:@"Button Options" dpad:-1],
            [ACButtonAlias alias:@"home" element:@"Button Home" dpad:-1],
            [ACButtonAlias alias:@"ps" element:@"Button Home" dpad:-1],
            [ACButtonAlias alias:@"touchpad" element:@"DualShock Touchpad Button" dpad:-1],
            [ACButtonAlias alias:@"up" element:nil dpad:0],
            [ACButtonAlias alias:@"down" element:nil dpad:1],
            [ACButtonAlias alias:@"left" element:nil dpad:2],
            [ACButtonAlias alias:@"right" element:nil dpad:3],
        ];
    });
    return table;
}

static ACButtonAlias *ACMatchAlias(NSString *token) {
    for (ACButtonAlias *candidate in ACAliasTable()) {
        if ([candidate.alias caseInsensitiveCompare:token] == NSOrderedSame) return candidate;
    }
    return nil;
}

// MARK: - 配置

@implementation ACHapticsConfig

+ (double)maxDurationMs { return 1000.0; }

+ (ACHapticsConfig *)defaults {
    ACHapticsConfig *config = [ACHapticsConfig new];
    config.buttonSpec = @"all";
    config.intensity = 1.0;
    config.sharpness = 0.0;
    config.durationMs = 500.0;
    return config;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        ACHapticsConfig *fallback = nil;
        (void)fallback;
        _buttonSpec = @"all";
        _intensity = 1.0;
        _sharpness = 0.0;
        _durationMs = 500.0;
    }
    return self;
}

- (ACHapticsConfig *)normalized {
    ACHapticsConfig *config = [ACHapticsConfig new];
    NSString *spec = [self.buttonSpec stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    config.buttonSpec = spec ?: @"";
    config.intensity = MIN(MAX(self.intensity, 0), 1);
    config.sharpness = MIN(MAX(self.sharpness, 0), 1);
    config.durationMs = MIN(MAX(self.durationMs, 0), ACHapticsConfig.maxDurationMs);
    return config;
}

- (id)copyWithZone:(NSZone *)zone {
    ACHapticsConfig *copy = [ACHapticsConfig new];
    copy.buttonSpec = self.buttonSpec;
    copy.intensity = self.intensity;
    copy.sharpness = self.sharpness;
    copy.durationMs = self.durationMs;
    return copy;
}

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:ACHapticsConfig.class]) return NO;
    ACHapticsConfig *other = object;
    return [other.buttonSpec isEqualToString:self.buttonSpec] &&
           other.intensity == self.intensity &&
           other.sharpness == self.sharpness &&
           other.durationMs == self.durationMs;
}

+ (instancetype)savedConfig {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    ACHapticsConfig *saved = [ACHapticsConfig defaults];
    if ([defaults objectForKey:kSpecKey]) saved.buttonSpec = [defaults stringForKey:kSpecKey];
    if ([defaults objectForKey:kIntensityKey]) saved.intensity = [defaults doubleForKey:kIntensityKey];
    if ([defaults objectForKey:kSharpnessKey]) saved.sharpness = [defaults doubleForKey:kSharpnessKey];
    if ([defaults objectForKey:kDurationKey]) saved.durationMs = [defaults doubleForKey:kDurationKey];
    return [saved normalized];
}

static dispatch_block_t sPendingPersist;

- (void)schedulePersist {
    ACHapticsConfig *snapshot = [self normalized];
    if (sPendingPersist) dispatch_block_cancel(sPendingPersist);
    __block dispatch_block_t block = nil;
    block = dispatch_block_create(DISPATCH_BLOCK_INHERIT_QOS_CLASS, ^{
        [ACHapticsConfig writeConfig:snapshot];
        if (sPendingPersist == block) sPendingPersist = nil;
    });
    sPendingPersist = block;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), block);
}

+ (void)flushPersist {
    if (sPendingPersist) {
        dispatch_block_cancel(sPendingPersist);
        sPendingPersist = nil;
    }
}

+ (void)writeConfig:(ACHapticsConfig *)config {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:config.buttonSpec forKey:kSpecKey];
    [defaults setDouble:config.intensity forKey:kIntensityKey];
    [defaults setDouble:config.sharpness forKey:kSharpnessKey];
    [defaults setDouble:config.durationMs forKey:kDurationKey];
}

@end

// MARK: - 状态快照

@implementation ACHapticsState

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:ACHapticsState.class]) return NO;
    ACHapticsState *other = object;
    return other.connected == self.connected &&
           [other.vendorName isEqualToString:self.vendorName] &&
           [other.productCategory isEqualToString:self.productCategory] &&
           other.availability == self.availability &&
           other.configured == self.configured &&
           other.matchedElements == self.matchedElements &&
           other.totalElements == self.totalElements &&
           other.pressed == self.pressed &&
           other.fireCount == self.fireCount &&
           other.lastFire.timeIntervalSince1970 == self.lastFire.timeIntervalSince1970;
}

@end

// MARK: - 引擎

@implementation ACGamepadHaptics {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    NSLock *_configLock;
    ACHapticsConfig *_config;            // 受 _configLock 保护

    // 以下状态只在 _queue 上访问。
    NSString *_lastSpec;
    NSArray<NSString *> *_elementNames;
    NSInteger _dpadDirection;
    BOOL _allMode;
    BOOL _loggedDpadSkip;
    BOOL _loggedEmptySpec;
    BOOL _loggedNoController;
    BOOL _loggedNoHaptics;
    BOOL _loggedMissingElement;
    BOOL _loggedNoPlayer;
    BOOL _prevPressed;
    double _nextAllowed;
    NSInteger _fireCount;
    NSDate *_lastFire;
    __weak GCController *_lastController;
    __weak GCController *_engineOwner;
    CHHapticEngine *_engine;
    NSUInteger _engineGeneration;
    ACHapticsState *_lastPublished;
}

- (instancetype)initWithConfig:(ACHapticsConfig *)config {
    self = [super init];
    if (self) {
        _config = [config normalized];
        _queue = dispatch_queue_create("dev.acshadows.gamepad.haptics", DISPATCH_QUEUE_SERIAL);
        _configLock = [NSLock new];
        _lastSpec = @"\0";      // 与空配置区分，确保首个 tick 就解析
        _elementNames = @[];
        _dpadDirection = -1;
        _lastPublished = [ACHapticsState new];
    }
    return self;
}

- (ACHapticsConfig *)config {
    [_configLock lock];
    ACHapticsConfig *config = _config;
    [_configLock unlock];
    return config;
}

- (void)updateConfig:(ACHapticsConfig *)config {
    [_configLock lock];
    _config = [config normalized];
    [_configLock unlock];
}

- (void)start {
    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        ACGamepadHaptics *self = weakSelf;
        if (!self || self->_timer) return;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (uint64_t)(NSEC_PER_SEC / 60), (uint64_t)(5 * NSEC_PER_MSEC));
        dispatch_source_set_event_handler(timer, ^{ [weakSelf tick]; });
        self->_timer = timer;
        dispatch_resume(timer);
    });
}

- (void)stop {
    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        ACGamepadHaptics *self = weakSelf;
        if (!self) return;
        dispatch_source_cancel(self->_timer);
        self->_timer = nil;
        [self disposeEngine];
        self->_prevPressed = NO;
        self->_nextAllowed = 0;
        self->_fireCount = 0;
        self->_lastFire = nil;
    });
}

- (ACHapticsConfig *)snapshotConfig {
    [_configLock lock];
    ACHapticsConfig *config = _config;
    [_configLock unlock];
    return config;
}

// MARK: 配置解析

- (void)resolveSpec:(NSString *)raw {
    _elementNames = @[];
    _dpadDirection = -1;
    _allMode = NO;
    _loggedDpadSkip = NO;
    _loggedEmptySpec = NO;
    _loggedMissingElement = NO;

    NSString *spec = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (spec.length == 0) return;

    ACButtonAlias *single = ACMatchAlias(spec);
    if (single) {
        if (single.element) {
            _elementNames = @[single.element];
        } else {
            _dpadDirection = single.dpadDirection;
        }
        return;
    }
    if ([spec caseInsensitiveCompare:@"all"] == NSOrderedSame) {
        _allMode = YES;
        return;
    }

    // 列表模式：只有「每一项都是别名或 all」才按列表解释；否则整串是一个原始
    // GCInput 名称。原始名本身常含空格（"Button A"），按空格切会拆出不存在的元素。
    NSArray<NSString *> *tokens = [spec componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet characterSetWithCharactersInString:@" ,"]];
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (NSString *token in tokens) {
        if (token.length) [clean addObject:token];
    }
    BOOL allKnown = clean.count > 0;
    for (NSString *token in clean) {
        if ([token caseInsensitiveCompare:@"all"] != NSOrderedSame && !ACMatchAlias(token)) {
            allKnown = NO;
            break;
        }
    }
    if (!allKnown) {
        _elementNames = @[spec];
        return;
    }

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *token in clean) {
        if ([token caseInsensitiveCompare:@"all"] == NSOrderedSame) {
            _allMode = YES;
            continue;
        }
        ACButtonAlias *alias = ACMatchAlias(token);
        if (!alias) continue;
        if (alias.element) {
            [names addObject:alias.element];
        } else if (!_loggedDpadSkip) {
            _loggedDpadSkip = YES;
            [self log:[NSString stringWithFormat:@"列表中的方向键 %@ 已忽略（方向键只能单独配置）", token]];
        }
    }
    _elementNames = names.copy;
}

- (BOOL)isConfigured {
    return _dpadDirection >= 0 || _allMode || _elementNames.count > 0;
}

// MARK: 轮询

- (void)tick {
    ACHapticsConfig *config = [self snapshotConfig];
    if (![_lastSpec isEqualToString:config.buttonSpec]) {
        _lastSpec = config.buttonSpec.copy;
        [self resolveSpec:config.buttonSpec];
    }

    GCController *controller = GCController.current ?: GCController.controllers.firstObject;
    if (!controller) {
        // 手柄拔掉后没有触发对象，引擎留着只是占资源；接上下一个柄时按需重建。
        [self disposeEngine];
        _lastController = nil;
        _prevPressed = NO;
        _nextAllowed = 0;
        _fireCount = 0;
        _lastFire = nil;
        if (!_loggedNoController) {
            _loggedNoController = YES;
            [self log:@"没有检测到手柄，连接后自动开始轮询"];
        }
        [self publish:[self emptyState]];
        return;
    }
    _loggedNoController = NO;

    [self logControllerStateIfNeeded:controller config:config];

    if (![self isConfigured]) {
        _prevPressed = NO;
        if (!_loggedEmptySpec) {
            _loggedEmptySpec = YES;
            [self log:@"触发按键为空 —— 填别名（a b x y…）、多个用空格分隔，或 all"];
        }
        [self publish:[self stateForController:controller pressed:NO]];
        return;
    }

    BOOL pressed = [self isPressed:controller];
    if (_lastController != controller) {
        // 换柄时新柄的当前按键只当基线，不算上升沿；旧柄挣来的去抖窗口一并作废。
        _lastController = controller;
        _prevPressed = pressed;
        _nextAllowed = 0;
    }

    double now = [self now];
    if (pressed && !_prevPressed && now >= _nextAllowed) {
        _nextAllowed = now + 0.12;
        [self fire:controller config:config];
    }
    _prevPressed = pressed;
    [self publish:[self stateForController:controller pressed:pressed]];
}

- (double)now {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec * 1e-6;
}

- (BOOL)isPressed:(GCController *)controller {
    GCPhysicalInputProfile *profile = controller.physicalInputProfile;
    if (!profile) return NO;
    if (_dpadDirection >= 0) {
        GCControllerDirectionPad *pad = profile.dpads[GCInputDirectionPad];
        if (!pad) return NO;
        GCControllerButtonInput *direction = (_dpadDirection == 0) ? pad.up :
                                            (_dpadDirection == 1) ? pad.down :
                                            (_dpadDirection == 2) ? pad.left : pad.right;
        return direction.isPressed;
    }
    if (_allMode) {
        for (GCControllerButtonInput *button in profile.buttons.allValues) {
            if (button.isPressed) return YES;
        }
        return NO;
    }
    for (NSString *name in _elementNames) {
        if (profile.buttons[name].isPressed) return YES;
    }
    return NO;
}

// MARK: 状态

- (ACHapticsState *)emptyState {
    ACHapticsState *state = [ACHapticsState new];
    state.configured = [self isConfigured];
    state.vendorName = @"";
    state.productCategory = @"";
    state.availability = ACHapticsAvailabilityUnknown;
    return state;
}

- (NSInteger)elementCount:(GCController *)controller matched:(NSInteger *)matched {
    GCPhysicalInputProfile *profile = controller.physicalInputProfile;
    if (_dpadDirection >= 0) {
        *matched = profile.dpads[GCInputDirectionPad] != nil ? 1 : 0;
        return 1;
    }
    if (_allMode) {
        NSInteger count = profile.buttons.count;
        *matched = count;
        return count;
    }
    NSInteger found = 0;
    for (NSString *name in _elementNames) {
        if (profile.buttons[name]) found += 1;
    }
    *matched = found;
    return _elementNames.count;
}

- (ACHapticsState *)stateForController:(GCController *)controller pressed:(BOOL)pressed {
    NSInteger matched = 0;
    NSInteger total = [self elementCount:controller matched:&matched];
    ACHapticsState *state = [ACHapticsState new];
    state.connected = YES;
    state.vendorName = controller.vendorName ?: @"未知手柄";
    state.productCategory = controller.productCategory ?: @"";
    state.availability = controller.haptics ? ACHapticsAvailabilitySupported : ACHapticsAvailabilityUnsupported;
    state.configured = [self isConfigured];
    state.matchedElements = matched;
    state.totalElements = total;
    state.pressed = pressed;
    state.fireCount = _fireCount;
    state.lastFire = _lastFire;
    return state;
}

- (void)publish:(ACHapticsState *)state {
    if (_lastPublished && [_lastPublished isEqual:state]) return;
    _lastPublished = state;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onState) self.onState(state);
    });
}

- (void)log:(NSString *)line {
    ACHapticsLogLine(line);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onLog) self.onLog(line);
    });
}

- (void)logControllerStateIfNeeded:(GCController *)controller config:(ACHapticsConfig *)config {
    NSInteger matched = 0;
    NSInteger total = [self elementCount:controller matched:&matched];
    NSString *elementText = @"未配置";
    if ([self isConfigured] && total > 0) {
        elementText = matched == total ? @"存在" : (matched == 0 ? @"找不到" : [NSString stringWithFormat:@"%ld/%ld 命中", (long)matched, (long)total]);
    }
    static NSString *lastLine;
    NSString *line = [NSString stringWithFormat:@"%@ / %@ / 振动:%@ / 按键 \"%@\":%@",
                      controller.vendorName ?: @"?", controller.productCategory ?: @"",
                      controller.haptics ? @"支持" : @"不支持",
                      config.buttonSpec.length ? config.buttonSpec : @"(未设置)", elementText];
    if ([line isEqualToString:lastLine]) return;
    lastLine = line;
    [self log:[@"手柄: " stringByAppendingString:line]];

    if (!controller.haptics && !_loggedNoHaptics) {
        _loggedNoHaptics = YES;
        [self log:@"该手柄没有 GCDeviceHaptics 引擎，振动无法工作（DualSense / Xbox Series 手柄才支持）"];
    }
    if ([self isConfigured] && matched < total && !_loggedMissingElement) {
        _loggedMissingElement = YES;
        NSArray<NSString *> *names = controller.physicalInputProfile.buttons.allKeys;
        if (names.count) {
            [self log:[NSString stringWithFormat:@"有元素名不匹配；此手柄可用按键: %@",
                       [[names subarrayWithRange:NSMakeRange(0, MIN(names.count, 10))] componentsJoinedByString:@", "]]];
        }
    }
}

// MARK: 触发

- (void)fireNow {
    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        ACGamepadHaptics *self = weakSelf;
        if (!self) return;
        ACHapticsConfig *config = [self snapshotConfig];
        GCController *controller = GCController.current ?: GCController.controllers.firstObject;
        if (!controller) {
            [self log:@"没有连接手柄"];
            return;
        }
        if (!controller.haptics) {
            [self log:@"当前手柄不支持 GCDeviceHaptics 振动"];
            return;
        }
        [self fire:controller config:config];
        // 测试按钮只补一次振动，不应把「当前按键」显示改成松开；
        // 同时把基线对齐真实状态，避免一直被按住的键在下一次 tick 再触发一次。
        BOOL pressed = [self isPressed:controller];
        self->_prevPressed = pressed;
        self->_lastController = controller;
        [self publish:[self stateForController:controller pressed:pressed]];
    });
}

- (void)fire:(GCController *)controller config:(ACHapticsConfig *)config {
    GCDeviceHaptics *haptics = controller.haptics;
    if (!haptics) {
        [self log:@"触发时手柄没有 GCDeviceHaptics 引擎，跳过本次"];
        return;
    }
    if (_engineOwner != controller) {
        [self disposeEngine];
        _engineOwner = controller;
    }
    if (!_engine) {
        if (![self makeEngine:haptics]) return;
    }

    CHHapticEventParameter *intensityParameter = [[CHHapticEventParameter alloc]
        initWithParameterID:CHHapticEventParameterIDHapticIntensity value:(float)config.intensity];
    CHHapticEventParameter *sharpnessParameter = [[CHHapticEventParameter alloc]
        initWithParameterID:CHHapticEventParameterIDHapticSharpness value:(float)config.sharpness];
    NSArray<CHHapticEventParameter *> *parameters = @[intensityParameter, sharpnessParameter];
    CHHapticEvent *event;
    if (config.durationMs <= 1) {
        event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                              parameters:parameters
                                            relativeTime:0];
    } else {
        event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                              parameters:parameters
                                            relativeTime:0
                                                duration:config.durationMs / 1000.0];
    }
    NSError *error = nil;
    CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:&error];
    if (!pattern) {
        [self log:[NSString stringWithFormat:@"CHHapticPattern 构造失败（强度 %.2f 锐度 %.2f 时长 %.0f ms）",
                   config.intensity, config.sharpness, config.durationMs]];
        return;
    }

    BOOL played = NO;
    id<CHHapticPatternPlayer> player = [_engine createPlayerWithPattern:pattern error:&error];
    if (player) {
        NSError *startError = nil;
        if ([player startAtTime:CHHapticTimeImmediate error:&startError]) played = YES;
    }
    if (!played) {
        // 引擎可能已停止（系统回收/切换音频路由），重启一次再试。
        [_engine startAndReturnError:nil];
        player = [_engine createPlayerWithPattern:pattern error:&error];
        if (player) {
            NSError *startError = nil;
            if ([player startAtTime:CHHapticTimeImmediate error:&startError]) {
                played = YES;
            } else if (!_loggedNoPlayer) {
                _loggedNoPlayer = YES;
                [self log:[NSString stringWithFormat:@"player.start 失败: %@", startError.localizedDescription ?: @"?"]];
            }
        } else if (!_loggedNoPlayer) {
            _loggedNoPlayer = YES;
            [self log:[NSString stringWithFormat:@"makePlayer 失败: %@", error.localizedDescription ?: @"?"]];
        }
    }
    // 没真的播出去就不要记入「已触发」，否则界面上的次数会骗人。
    if (!played) return;
    _fireCount += 1;
    _lastFire = NSDate.date;
}

- (BOOL)makeEngine:(GCDeviceHaptics *)haptics {
    CHHapticEngine *engine = [haptics createEngineWithLocality:GCHapticsLocalityDefault];
    if (!engine) {
        [self log:@"createEngine(withLocality:) 失败"];
        return NO;
    }
    _engineGeneration += 1;
    NSUInteger generation = _engineGeneration;
    _engine = engine;
    __weak typeof(self) weakSelf = self;
    __weak CHHapticEngine *weakEngine = engine;
    dispatch_queue_t queue = _queue;
    // 系统重置（音频路由切换、来电、媒体服务重启）：直接重启，不丢后续触发。
    // 弱捕获并校验实例身份：换手柄时旧引擎的回调不能去动新引擎。
    engine.resetHandler = ^{
        dispatch_async(queue, ^{
            ACGamepadHaptics *self = weakSelf;
            CHHapticEngine *target = weakEngine;
            if (!self || !target || self->_engineGeneration != generation) return;
            NSError *error = nil;
            if (![target startAndReturnError:&error]) {
                [self log:[NSString stringWithFormat:@"引擎重置后重启失败: %@", error.localizedDescription ?: @"?"]];
            }
        });
    };
    // 系统主动停止（手柄断连、闲置回收等）：把引用置空，下次触发自然重建。
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        dispatch_async(queue, ^{
            ACGamepadHaptics *self = weakSelf;
            if (!self || self->_engineGeneration != generation) return;
            [self disposeEngine];
            [self log:[NSString stringWithFormat:@"振动引擎被系统停止（reason %ld），下次触发时重建", (long)reason]];
        });
    };
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) {
        [self log:[NSString stringWithFormat:@"振动引擎启动失败: %@", error.localizedDescription ?: @"?"]];
        _engine = nil;
        return NO;
    }
    return YES;
}

- (void)disposeEngine {
    _engineGeneration += 1;
    [_engine stopWithCompletionHandler:nil];
    _engine = nil;
    _engineOwner = nil;
    _loggedNoPlayer = NO;
}

@end
