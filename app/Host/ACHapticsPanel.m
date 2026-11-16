#import "ACHapticsPanel.h"

@interface ACHapticsPanel () <UITextFieldDelegate>
@end

@implementation ACHapticsPanel {
    UILabel *_titleLabel;
    UILabel *_stateLabel;
    UILabel *_logLabel;
    UITextField *_specField;
    UISlider *_intensitySlider;
    UISlider *_sharpnessSlider;
    UISlider *_durationSlider;
    UILabel *_intensityValue;
    UILabel *_sharpnessValue;
    UILabel *_durationValue;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) [self build];
    return self;
}

// MARK: - 布局

- (void)build {
    self.backgroundColor = [UIColor colorWithWhite:0.09 alpha:1];
    self.layer.cornerRadius = 14;

    _titleLabel = [self makeLabel:@"手柄振动 · Core Haptics" size:15 weight:UIFontWeightSemibold color:UIColor.whiteColor];
    _stateLabel = [self makeLabel:@"未连接手柄" size:13 weight:UIFontWeightRegular color:UIColor.lightGrayColor];
    _stateLabel.numberOfLines = 3;
    _logLabel = [self makeLabel:@"" size:11 weight:UIFontWeightRegular color:[UIColor colorWithWhite:0.55 alpha:1]];
    _logLabel.numberOfLines = 2;

    _specField = [[UITextField alloc] init];
    _specField.text = ACHapticsConfig.savedConfig.buttonSpec;
    _specField.placeholder = @"触发按键：all / a / a b x（空格或逗号分隔）";
    _specField.textColor = UIColor.whiteColor;
    _specField.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    _specField.backgroundColor = [UIColor colorWithWhite:0.16 alpha:1];
    _specField.layer.cornerRadius = 8;
    _specField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
    _specField.leftViewMode = UITextFieldViewModeAlways;
    _specField.returnKeyType = UIReturnKeyDone;
    _specField.delegate = self;
    _specField.translatesAutoresizingMaskIntoConstraints = NO;
    [_specField.heightAnchor constraintEqualToConstant:34].active = YES;

    _intensitySlider = [self makeSlider:1.0 action:@selector(sliderChanged:)];
    _sharpnessSlider = [self makeSlider:0.0 action:@selector(sliderChanged:)];
    _durationSlider = [self makeSlider:1.0 action:@selector(sliderChanged:)];
    _intensityValue = [self makeLabel:@"1.00" size:12 weight:UIFontWeightRegular color:UIColor.whiteColor];
    _sharpnessValue = [self makeLabel:@"0.00" size:12 weight:UIFontWeightRegular color:UIColor.whiteColor];
    _durationValue = [self makeLabel:@"500 ms" size:12 weight:UIFontWeightRegular color:UIColor.whiteColor];

    UIButton *testButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [testButton setTitle:@"测试振动" forState:UIControlStateNormal];
    testButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [testButton addTarget:self action:@selector(testTapped) forControlEvents:UIControlEventTouchUpInside];
    [testButton.heightAnchor constraintEqualToConstant:36].active = YES;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        _titleLabel, _stateLabel, _specField,
        [self rowWithTitle:@"强度" slider:_intensitySlider value:_intensityValue],
        [self rowWithTitle:@"锐度" slider:_sharpnessSlider value:_sharpnessValue],
        [self rowWithTitle:@"时长" slider:_durationSlider value:_durationValue],
        testButton, _logLabel
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-14],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-12],
    ]];

    ACHapticsConfig *config = ACHapticsConfig.savedConfig;
    [self applyConfigToControls:config];
}

- (UILabel *)makeLabel:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont monospacedSystemFontOfSize:size weight:weight];
    label.textColor = color;
    return label;
}

- (UISlider *)makeSlider:(double)value action:(SEL)action {
    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = 0;
    slider.maximumValue = 1;
    slider.value = (float)value;
    [slider addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    [slider.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
    return slider;
}

- (UIStackView *)rowWithTitle:(NSString *)title slider:(UISlider *)slider value:(UILabel *)value {
    UILabel *name = [self makeLabel:title size:12 weight:UIFontWeightRegular color:UIColor.lightGrayColor];
    [name.widthAnchor constraintEqualToConstant:38].active = YES;
    [value.widthAnchor constraintEqualToConstant:62].active = YES;
    value.textAlignment = NSTextAlignmentRight;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[name, slider, value]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.alignment = UIStackViewAlignmentCenter;
    return row;
}

// MARK: - 配置同步

- (void)applyConfigToControls:(ACHapticsConfig *)config {
    _specField.text = config.buttonSpec;
    _intensitySlider.value = (float)config.intensity;
    _sharpnessSlider.value = (float)config.sharpness;
    _durationSlider.value = (float)(config.durationMs / ACHapticsConfig.maxDurationMs);
    [self refreshValueLabels];
}

- (ACHapticsConfig *)configFromControls {
    ACHapticsConfig *config = [ACHapticsConfig defaults];
    config.buttonSpec = _specField.text ?: @"";
    config.intensity = _intensitySlider.value;
    config.sharpness = _sharpnessSlider.value;
    config.durationMs = _durationSlider.value * ACHapticsConfig.maxDurationMs;
    return [config normalized];
}

- (void)refreshValueLabels {
    _intensityValue.text = [NSString stringWithFormat:@"%.2f", _intensitySlider.value];
    _sharpnessValue.text = [NSString stringWithFormat:@"%.2f", _sharpnessSlider.value];
    _durationValue.text = [NSString stringWithFormat:@"%.0f ms", _durationSlider.value * ACHapticsConfig.maxDurationMs];
}

- (void)pushConfig {
    ACHapticsConfig *config = [self configFromControls];
    [self.engine updateConfig:config];
    // 持久化统一走防抖，进后台时由宿主调 flushPersist 兜底。
    [config schedulePersist];
    [self refreshValueLabels];
}

- (void)sliderChanged:(id)sender {
    if (sender == _durationSlider) {
        // 0~1 ms 视为瞬时脉冲，滑到最左时显示成"瞬时"更清楚
        double ms = _durationSlider.value * ACHapticsConfig.maxDurationMs;
        _durationValue.text = ms <= 1 ? @"瞬时" : [NSString stringWithFormat:@"%.0f ms", ms];
        [self.engine updateConfig:[self configFromControls]];
        [[self configFromControls] schedulePersist];
        return;
    }
    [self pushConfig];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    [self pushConfig];
    return YES;
}

- (void)testTapped {
    [self pushConfig];
    [self.engine fireNow];
}

// MARK: - 状态展示

- (void)setEngine:(ACGamepadHaptics *)engine {
    _engine = engine;
    if (!engine) return;
    __weak typeof(self) weakSelf = self;
    engine.onState = ^(ACHapticsState *state) { [weakSelf applyState:state]; };
    engine.onLog = ^(NSString *line) {
        ACHapticsPanel *panel = weakSelf;
        if (!panel) return;
        panel->_logLabel.text = line;
        if (panel.onLog) panel.onLog(line);
    };
    [self applyConfigToControls:engine.config];
}

- (void)applyState:(ACHapticsState *)state {
    if (!state.connected) {
        _stateLabel.text = @"未连接手柄 —— 接上 DualSense / Xbox Series 手柄后可振动";
        return;
    }
    NSString *availability = @"振动: 不支持";
    if (state.availability == ACHapticsAvailabilitySupported) availability = @"振动: 支持";
    NSString *match = @"按键: 未配置";
    if (state.configured && state.totalElements > 0) {
        match = (state.matchedElements == state.totalElements) ? @"按键: 存在"
              : (state.matchedElements == 0 ? @"按键: 找不到"
                 : [NSString stringWithFormat:@"按键: %ld/%ld 命中", (long)state.matchedElements, (long)state.totalElements]);
    }
    _stateLabel.text = [NSString stringWithFormat:@"%@ / %@\n%@ / %@\n已触发 %ld 次%@",
                        state.vendorName, state.productCategory, availability, match, (long)state.fireCount,
                        state.pressed ? @" · 按下中" : @""];
}

@end
