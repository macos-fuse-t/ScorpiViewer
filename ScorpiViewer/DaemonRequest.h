#import <Foundation/Foundation.h>

// The path of a VM in the daemon's API, with an optional rest such as "/usb".
NSString *ScorpiDaemonVMPath(NSString *vmID, NSString *rest);

// One request to the Scorpi daemon. Blocks; do not call it on the main thread.
// Returns the "data" of the answer, or nil and the daemon's error message.
NSDictionary *ScorpiDaemonRequest(NSString *socket, NSString *method, NSString *path,
                                  NSDictionary *body, NSTimeInterval timeout, NSError **error);
