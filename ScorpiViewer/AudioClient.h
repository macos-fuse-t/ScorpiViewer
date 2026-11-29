#import <Foundation/Foundation.h>

@interface AudioClient : NSObject
- (instancetype)initWithDaemonSocket:(NSString *)path vmID:(NSString *)vmID;
@property (atomic, readonly) BOOL available;
@property (atomic) BOOL enabled;
- (void)start;
- (void)stop;
@end
