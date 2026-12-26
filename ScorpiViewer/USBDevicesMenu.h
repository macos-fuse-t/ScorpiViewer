#import <Cocoa/Cocoa.h>

// The menu Device > USB Devices: the USB devices of this Mac. A device that the
// user gave to Scorpi can be attached to this VM and detached again.
@interface USBDevicesMenu : NSObject <NSMenuDelegate>
@property (nonatomic, readonly) NSMenuItem *menuItem;
@property (nonatomic, copy) void (^errorHandler)(NSString *title, NSString *message);
- (instancetype)initWithDaemonSocket:(NSString *)path vmID:(NSString *)vmID;
@end
