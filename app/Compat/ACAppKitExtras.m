#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "ACCompat.h"

// 游戏只用到 AppKit 的少量外围类。这里给它们最小可用的实现；
// 没写的 selector 由 ACMissingDesktopObject 的兜底实现记录日志并返回 nil。

#pragma mark - 常量

CGSize NSDeviceSize = {0, 0};
NSString *const NSPasteboardTypeString = @"public.utf8-plain-text";
NSString *const NSWindowDidBecomeMainNotification = @"NSWindowDidBecomeMainNotification";
NSString *const NSWindowDidResignMainNotification = @"NSWindowDidResignMainNotification";
NSString *const NSPasteboardTypeURL = @"public.url";

void NSRectFill(CGRect rect) {}

void NSBeep(void) { ACLog(@"NSBeep"); }

#pragma mark - 颜色

@interface NSColor : ACMissingDesktopObject
@property(nonatomic) CGFloat red, green, blue, alpha;
+ (NSColor *)colorWithCalibratedRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha;
+ (NSColor *)colorWithDeviceRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha;
+ (NSColor *)colorWithSRGBRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha;
+ (NSColor *)blackColor;
+ (NSColor *)whiteColor;
+ (NSColor *)clearColor;
- (BOOL)getRed:(CGFloat *)red green:(CGFloat *)green blue:(CGFloat *)blue alpha:(CGFloat *)alpha;
@end

@implementation NSColor
+ (NSColor *)colorWithCalibratedRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha {
    NSColor *color = [NSColor new];
    color.red = red; color.green = green; color.blue = blue; color.alpha = alpha;
    return color;
}
+ (NSColor *)colorWithDeviceRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha {
    return [self colorWithCalibratedRed:red green:green blue:blue alpha:alpha];
}
+ (NSColor *)colorWithSRGBRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha {
    return [self colorWithCalibratedRed:red green:green blue:blue alpha:alpha];
}
+ (NSColor *)blackColor { return [self colorWithCalibratedRed:0 green:0 blue:0 alpha:1]; }
+ (NSColor *)whiteColor { return [self colorWithCalibratedRed:1 green:1 blue:1 alpha:1]; }
+ (NSColor *)clearColor { return [self colorWithCalibratedRed:0 green:0 blue:0 alpha:0]; }
// 游戏把光标画进"当前颜色/绘制上下文"时会发 +set（AppKit 里这是设置当前填充色）。
// iOS 上没有绘制上下文，空实现即可；缺它就会落进兜底返回 nil。
+ (void)set {}
- (void)set {}
- (BOOL)getRed:(CGFloat *)red green:(CGFloat *)green blue:(CGFloat *)blue alpha:(CGFloat *)alpha {
    if (red) *red = _red;
    if (green) *green = _green;
    if (blue) *blue = _blue;
    if (alpha) *alpha = _alpha;
    return YES;
}
@end

#pragma mark - 事件

@interface NSEvent : ACMissingDesktopObject
@property(nonatomic) NSInteger type;
@property(nonatomic) unsigned short keyCode;
@property(nonatomic) NSUInteger modifierFlags;
@property(nonatomic) CGFloat scrollingDeltaX, scrollingDeltaY;
@property(nonatomic) NSInteger buttonNumber;
@property(nonatomic) CGPoint locationInWindow;
@property(nonatomic, copy) NSString *characters;
@property(nonatomic, weak) id window;
@end

@implementation NSEvent
@end

#pragma mark - 剪贴板

@interface NSPasteboard : ACMissingDesktopObject
@property(nonatomic, strong) NSMutableDictionary *store;
+ (NSPasteboard *)generalPasteboard;
- (NSInteger)clearContents;
- (BOOL)setString:(NSString *)string forType:(NSString *)type;
- (NSString *)stringForType:(NSString *)type;
@end

@implementation NSPasteboard
+ (NSPasteboard *)generalPasteboard {
    static NSPasteboard *pasteboard;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pasteboard = [NSPasteboard new]; pasteboard.store = [NSMutableDictionary dictionary]; });
    return pasteboard;
}
- (NSInteger)clearContents {
    [self.store removeAllObjects];
    UIPasteboard.generalPasteboard.string = nil;
    return 0;
}
- (BOOL)setString:(NSString *)string forType:(NSString *)type {
    if (!string || !type) return NO;
    self.store[type] = string;
    // 桥到系统剪贴板：iOS 上真正的全局剪贴板是 UIPasteboard，
    // 只写进程内字典会让"复制"静默失效（假成功），其他 app 粘贴不到内容。
    if ([type isEqualToString:NSPasteboardTypeString]) {
        UIPasteboard.generalPasteboard.string = string;
    }
    return YES;
}
- (NSString *)stringForType:(NSString *)type {
    if (!type) return nil;
    NSString *local = self.store[type];
    if (local) return local;
    // 读也走 UIPasteboard，游戏内"粘贴"才能拿到其他 app 复制的内容。
    // 注意 iOS 16+ 读系统剪贴板会触发"允许粘贴"权限弹窗（系统标准行为，写不弹）。
    if ([type isEqualToString:NSPasteboardTypeString]) {
        return UIPasteboard.generalPasteboard.string;
    }
    return nil;
}
@end

#pragma mark - 菜单

@class NSMenu;

@interface NSMenuItem : ACMissingDesktopObject
@property(nonatomic, copy) NSString *title;
@property(nonatomic, strong) NSMenu *submenu;
+ (NSMenuItem *)menuItemWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key;
- (instancetype)initWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key;
@end

@implementation NSMenuItem
+ (NSMenuItem *)menuItemWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key {
    return [[self alloc] initWithTitle:title action:action keyEquivalent:key];
}
- (instancetype)initWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key {
    self = [super init];
    if (self) { _title = [title copy]; }
    return self;
}
@end

#pragma mark - 菜单

@interface NSMenu : ACMissingDesktopObject
@property(nonatomic, strong) NSMutableArray<NSMenuItem *> *items;
- (instancetype)initWithTitle:(NSString *)title;
- (NSMenuItem *)addItemWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key;
- (void)addItem:(NSMenuItem *)item;
- (NSArray<NSMenuItem *> *)itemArray;
@end

@implementation NSMenu
- (instancetype)initWithTitle:(NSString *)title {
    self = [super init];
    if (self) { _items = [NSMutableArray array]; }
    return self;
}
- (NSMenuItem *)addItemWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key {
    NSMenuItem *item = [NSMenuItem menuItemWithTitle:title action:action keyEquivalent:key];
    [self.items addObject:item];
    return item;
}
- (void)addItem:(NSMenuItem *)item { if (item) [self.items addObject:item]; }
- (NSArray<NSMenuItem *> *)itemArray { return self.items; }
@end

#pragma mark - 其余外围类

@interface NSFont : ACMissingDesktopObject
+ (NSFont *)systemFontOfSize:(CGFloat)size;
+ (NSFont *)boldSystemFontOfSize:(CGFloat)size;
@property(nonatomic) CGFloat pointSize;
@end
@implementation NSFont
+ (NSFont *)systemFontOfSize:(CGFloat)size { NSFont *font = [NSFont new]; font.pointSize = size; return font; }
+ (NSFont *)boldSystemFontOfSize:(CGFloat)size { return [self systemFontOfSize:size]; }
@end

// iOS 没有 NSImage。游戏用它做窗口图标/光标图，只关心"对象存在 + 尺寸"，
// 真正上屏的是 CAMetalLayer，所以这里只保留尺寸与构造入口。
@interface NSImage : ACMissingDesktopObject
@property(nonatomic) CGSize size;
+ (NSImage *)imageNamed:(NSString *)name;
+ (instancetype)initWithSize:(CGSize)size;
- (instancetype)initWithSize:(CGSize)size;
- (instancetype)initWithContentsOfFile:(NSString *)path;
- (instancetype)initWithContentsOfURL:(NSURL *)url;
- (BOOL)isValid;
- (NSData *)TIFFRepresentation;
@end
@implementation NSImage
+ (NSImage *)imageNamed:(NSString *)name { return [NSImage new]; }
+ (instancetype)initWithSize:(CGSize)size { return [[NSImage alloc] initWithSize:size]; }
- (instancetype)initWithSize:(CGSize)size {
    self = [super init];
    if (self) _size = size;
    return self;
}
- (instancetype)init { return [self initWithSize:CGSizeMake(64, 64)]; }
- (instancetype)initWithContentsOfFile:(NSString *)path { return [self initWithSize:CGSizeMake(64, 64)]; }
- (instancetype)initWithContentsOfURL:(NSURL *)url { return [self initWithSize:CGSizeMake(64, 64)]; }
- (BOOL)isValid { return YES; }
- (NSData *)TIFFRepresentation { return nil; }
// 游戏会把光标图先拷进"绘制上下文"再取像素；iOS 上没有 NSImage 的绘制上下文，
// 这里把整段 lockFocus/unlockFocus 变成空操作即可，不能让它落进兜底（兜底返回 nil）。
- (void)lockFocus {}
- (void)unlockFocus {}
- (void)lockFocusFlipped:(BOOL)value {}
+ (void)lockFocus {}
+ (void)unlockFocus {}
- (void)drawAtPoint:(CGPoint)point fromRect:(CGRect)fromRect operation:(NSUInteger)op fraction:(CGFloat)fraction {}
- (void)setFlipped:(BOOL)value {}
@end

// 触屏上没有指针：NSCursor 只需要"存在且可被调用"，所有视觉操作都是空实现。
// 但 selector 必须齐全——缺一个 +arrowCursor 就会落进兜底返回 nil，
// 游戏随后把它当光标对象继续发消息，行为会变得不可预测。
@interface NSCursor : ACMissingDesktopObject
@property(nonatomic, strong) NSImage *image;
@property(nonatomic) CGPoint hotSpot;
+ (NSCursor *)currentCursor;
+ (NSCursor *)currentSystemCursor;
+ (NSCursor *)arrowCursor;
+ (NSCursor *)pointingHandCursor;
+ (NSCursor *)IBeamCursor;
+ (NSCursor *)crosshairCursor;
+ (NSCursor *)closedHandCursor;
+ (NSCursor *)openHandCursor;
+ (instancetype)initWithImage:(NSImage *)image hotSpot:(CGPoint)hotSpot;
- (instancetype)initWithImage:(NSImage *)image hotSpot:(CGPoint)hotSpot;
- (void)set;
- (void)push;
- (void)pop;
+ (void)hide;
+ (void)unhide;
+ (void)setHiddenUntilMouseMoves:(BOOL)value;
@end
@implementation NSCursor
+ (NSCursor *)shared {
    static NSCursor *cursor;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cursor = [[NSCursor alloc] initWithImage:[NSImage imageNamed:@"arrow"]
                                                           hotSpot:CGPointZero]; });
    return cursor;
}
+ (NSCursor *)currentCursor { return [NSCursor shared]; }
+ (NSCursor *)currentSystemCursor { return [NSCursor shared]; }
+ (NSCursor *)arrowCursor { return [NSCursor shared]; }
+ (NSCursor *)pointingHandCursor { return [NSCursor shared]; }
+ (NSCursor *)IBeamCursor { return [NSCursor shared]; }
+ (NSCursor *)crosshairCursor { return [NSCursor shared]; }
+ (NSCursor *)closedHandCursor { return [NSCursor shared]; }
+ (NSCursor *)openHandCursor { return [NSCursor shared]; }
+ (instancetype)initWithImage:(NSImage *)image hotSpot:(CGPoint)hotSpot {
    return [[NSCursor alloc] initWithImage:image hotSpot:hotSpot];
}
- (instancetype)initWithImage:(NSImage *)image hotSpot:(CGPoint)hotSpot {
    self = [super init];
    if (self) { _image = image; _hotSpot = hotSpot; }
    return self;
}
- (void)set {}
+ (void)set {}
- (void)push {}
- (void)pop {}
+ (void)hide {}
+ (void)unhide {}
+ (void)setHiddenUntilMouseMoves:(BOOL)value {}
@end

@interface NSImageView : ACMissingDesktopObject
@property(nonatomic, strong) NSImage *image;
@end
@implementation NSImageView
@end

@interface NSTextField : ACMissingDesktopObject
@property(nonatomic, copy) NSString *stringValue;
@end
@implementation NSTextField
@end

@interface NSTrackingArea : ACMissingDesktopObject
@end
@implementation NSTrackingArea
@end

@interface NSAlert : ACMissingDesktopObject
@property(nonatomic, copy) NSString *messageText;
+ (NSAlert *)alertWithMessageText:(NSString *)message defaultButton:(NSString *)defaultButton
            alternateButton:(NSString *)alternate otherButton:(NSString *)other informativeText:(NSString *)text;
- (NSInteger)runModal;
@end
@implementation NSAlert
+ (NSAlert *)alertWithMessageText:(NSString *)message defaultButton:(NSString *)defaultButton
            alternateButton:(NSString *)alternate otherButton:(NSString *)other informativeText:(NSString *)text {
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    return alert;
}
// 返回值契约（AppKit 常量）：NSAlertFirstButtonReturn = 1（默认按钮）、
// NSAlertSecondButtonReturn = 0（备用/取消按钮）。iOS 上没有模态对话框 UI，
// 固定按第二按钮作答：无 UI 时宁可不替用户确认默认动作，
// 也让调用方能感知"这不是一次正常的用户确认"。
- (NSInteger)runModal { return 0; /* NSAlertSecondButtonReturn */ }
@end

@interface NSOpenPanel : ACMissingDesktopObject
+ (NSOpenPanel *)openPanel;
- (NSInteger)runModal;
@end
@implementation NSOpenPanel
+ (NSOpenPanel *)openPanel { return [NSOpenPanel new]; }
// iOS 的文件选择要走 UIDocumentPickerController 的异步用户流程，
// 无法在 runModal 的同步契约里复刻。固定返回 NSModalResponseCancel(0)：
// 诚实告知"没有选中任何文件"，让调用方走"用户取消"分支，而不是当成成功。
- (NSInteger)runModal { return 0; /* NSModalResponseCancel */ }
@end

@interface NSWorkspaceOpenConfiguration : ACMissingDesktopObject
+ (instancetype)configuration;
@end
@implementation NSWorkspaceOpenConfiguration
+ (instancetype)configuration { return [NSWorkspaceOpenConfiguration new]; }
@end

@interface NSWorkspace : ACMissingDesktopObject
+ (NSWorkspace *)sharedWorkspace;
- (void)openURL:(NSURL *)url configuration:(NSWorkspaceOpenConfiguration *)configuration
    completionHandler:(void (^)(id app, NSError *error))handler;
@end
@implementation NSWorkspace
+ (NSWorkspace *)sharedWorkspace { static NSWorkspace *workspace; static dispatch_once_t once; dispatch_once(&once, ^{ workspace = [NSWorkspace new]; }); return workspace; }
- (void)openURL:(NSURL *)url configuration:(NSWorkspaceOpenConfiguration *)configuration
    completionHandler:(void (^)(id app, NSError *error))handler {
    // iOS 上没有 NSWorkspace / LaunchServices 对应物。回调 (nil, nil) 是"假成功"，
    // 调用方会把"打开外部资源"当成已完成；改成如实回调 NSError。
    ACLog(@"NSWorkspace openURL %@（iOS 不可用，回调错误）", url);
    if (!handler) return;
    NSError *error = [NSError errorWithDomain:@"ACMacCompat.NSWorkspace"
                                         code:1
                                     userInfo:@{
        NSLocalizedDescriptionKey: @"NSWorkspace 在 iOS 上不可用，无法打开该 URL",
        NSLocalizedFailureReasonErrorKey: @"MacCompat shim 不提供打开外部资源的能力"
    }];
    handler(nil, error);
}
@end

