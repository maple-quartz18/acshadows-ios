#import <Foundation/Foundation.h>

void ACLog(NSString *format, ...);

// 兜底基类：没实现的 selector 记录一次日志并返回 nil，便于按日志逐个补齐。
@interface ACMissingDesktopObject : NSObject
@end
