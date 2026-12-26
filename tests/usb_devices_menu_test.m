// The USB Devices menu against a small daemon on a Unix socket.
#import "../ScorpiViewer/USBDevicesMenu.h"
#include <assert.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static NSString *listAnswer, *changeAnswer;
static int changeStatus = 200;
static NSMutableArray<NSString *> *changes;

static void serve(int listener) {
    while (YES) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0) return;
        @autoreleasepool {
            NSMutableData *data = [NSMutableData data];
            NSString *request = nil;
            NSUInteger want = NSUIntegerMax;
            while (data.length < want) {
                char buffer[4096];
                ssize_t n = read(fd, buffer, sizeof(buffer));
                if (n <= 0) break;
                [data appendBytes:buffer length:n];
                request = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                NSUInteger end = NSMaxRange([request rangeOfString:@"\r\n\r\n"]);
                if ([request rangeOfString:@"\r\n\r\n"].location == NSNotFound) continue;
                NSRange length = [request rangeOfString:@"Content-Length: "];
                want = end + (length.location == NSNotFound ? 0 :
                              [request substringFromIndex:NSMaxRange(length)].integerValue);
            }
            BOOL list = [request hasPrefix:@"GET /v1/usb "];
            __block NSString *body;
            __block int status = 200;
            dispatch_sync(dispatch_get_main_queue(), ^{
                body = list ? listAnswer : changeAnswer;
                if (list) return;
                status = changeStatus;
                NSString *line = [request componentsSeparatedByString:@" HTTP"][0];
                NSString *sent = [request componentsSeparatedByString:@"\r\n\r\n"][1];
                [changes addObject:[line stringByAppendingString:sent.length ? [@" " stringByAppendingString:sent] : @""]];
            });
            NSData *bytes = [body dataUsingEncoding:NSUTF8StringEncoding];
            NSString *head = [NSString stringWithFormat:@"HTTP/1.1 %d X\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                              status, (unsigned long)bytes.length];
            write(fd, head.UTF8String, strlen(head.UTF8String));
            write(fd, bytes.bytes, bytes.length);
            close(fd);
        }
    }
}

static BOOL eventually(BOOL (^condition)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!condition()) {
        if (end.timeIntervalSinceNow < 0) return NO;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return YES;
}

static void click(NSMenuItem *item) {
    assert(item.enabled);
    [NSApp sendAction:item.action to:item.target from:item];
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        changes = [NSMutableArray array];
        char dir[] = "/tmp/scorpi-usb-menu-XXXXXX";
        assert(mkdtemp(dir));
        NSString *path = [@(dir) stringByAppendingString:@"/s"];
        struct sockaddr_un addr = {.sun_family = AF_UNIX};
        strlcpy(addr.sun_path, path.UTF8String, sizeof(addr.sun_path));
        int listener = socket(AF_UNIX, SOCK_STREAM, 0);
        assert(bind(listener, (struct sockaddr *)&addr, sizeof(addr)) == 0 && listen(listener, 8) == 0);
        dispatch_async(dispatch_get_global_queue(0, 0), ^{ serve(listener); });

        listAnswer = @"{\"data\":{\"usb_devices\":["
            "{\"id\":\"0951:1666\",\"name\":\"Stick\",\"state\":\"available\"},"
            "{\"id\":\"3151:3020\",\"name\":\"Mouse\",\"state\":\"attached\",\"vm_id\":\"vm_1\",\"vm\":\"dev\"},"
            "{\"id\":\"0529:0620\",\"name\":\"Token\",\"state\":\"attached\",\"vm_id\":\"vm_2\",\"vm\":\"other\"},"
            "{\"id\":\"05ac:12a8\",\"name\":\"\",\"state\":\"mac\"},17]}}";
        USBDevicesMenu *usb = [[USBDevicesMenu alloc] initWithDaemonSocket:path vmID:@"vm_1"];
        NSMenu *menu = usb.menuItem.submenu;
        __block NSString *problem = nil;
        usb.errorHandler = ^(NSString *title, NSString *message) {
            problem = [NSString stringWithFormat:@"%@: %@", title, message];
        };
        [usb menuWillOpen:menu];
        assert(eventually(^{ return (BOOL)(menu.numberOfItems == 4); }));
        NSArray<NSMenuItem *> *items = menu.itemArray;
        assert([items[0].title isEqual:@"Stick"] && items[0].enabled && items[0].state == NSControlStateValueOff);
        assert([items[1].title isEqual:@"Mouse"] && items[1].enabled && items[1].state == NSControlStateValueOn);
        assert([items[2].title isEqual:@"Token (in use by other)"] && !items[2].enabled && items[2].state == NSControlStateValueOff);
        assert([items[3].title isEqual:@"05ac:12a8 (in use by this Mac)"] && !items[3].enabled);
        assert([items[3].toolTip containsString:@"Use with Scorpi"] && [items[0].toolTip isEqual:@"0951:1666"]);

        // Attach. The item cannot be chosen twice.
        changeAnswer = @"{\"data\":{\"usb_device\":{\"id\":\"0951:1666\",\"state\":\"attached\"}}}";
        click(items[0]);
        assert([menu.itemArray[0].title isEqual:@"Stick (attaching)"] && !menu.itemArray[0].enabled);
        assert(eventually(^{ return menu.itemArray[0].enabled; }));
        assert([changes isEqual:@[@"POST /v1/vms/vm_1/usb {\"device\":\"0951:1666\"}"]] && !problem);

        // Detach, with an error of the daemon.
        [changes removeAllObjects];
        changeStatus = 409;
        changeAnswer = @"{\"error\":{\"code\":\"x\",\"message\":\"not now\"}}";
        click(menu.itemArray[1]);
        assert(eventually(^{ return (BOOL)(problem != nil); }));
        assert([problem isEqual:@"Cannot detach Mouse: not now"]);
        assert([changes isEqual:@[@"DELETE /v1/vms/vm_1/usb/3151:3020"]]);
        // An open menu keeps its items.
        assert([menu.itemArray isEqual:items]);

        // Two disks with the same name differ in their port.
        [changes removeAllObjects];
        changeStatus = 200;
        listAnswer = @"{\"data\":{\"usb_devices\":["
            "{\"id\":\"18a5:0480:3-1\",\"name\":\"USB DISK\",\"state\":\"attached\",\"vm_id\":\"vm_1\",\"vm\":\"dev\"},"
            "{\"id\":\"18a5:0480:3-2\",\"name\":\"USB DISK\",\"state\":\"available\"},"
            "{\"id\":\"0951:1666:1-1\",\"name\":\"Stick\",\"state\":\"available\"}]}}";
        assert(eventually(^{ return (BOOL)(menu.numberOfItems == 3); }));
        assert([menu.itemArray[0].title isEqual:@"USB DISK, Port 3-1"] && menu.itemArray[0].state == NSControlStateValueOn);
        assert([menu.itemArray[1].title isEqual:@"USB DISK, Port 3-2"] && menu.itemArray[1].state == NSControlStateValueOff);
        assert([menu.itemArray[2].title isEqual:@"Stick"]);
        click(menu.itemArray[0]);
        assert(eventually(^{ return (BOOL)(changes.count == 1 && menu.itemArray[0].enabled); }));
        assert([changes isEqual:@[@"DELETE /v1/vms/vm_1/usb/18a5:0480:3-1"]]);

        // The open menu follows the devices.
        listAnswer = @"{\"data\":{\"usb_devices\":[]}}";
        assert(eventually(^{ return (BOOL)(menu.numberOfItems == 1 && [menu.itemArray[0].title isEqual:@"No USB Devices"]); }));
        [usb menuDidClose:menu];

        // Without the daemon it says so.
        USBDevicesMenu *alone = [[USBDevicesMenu alloc] initWithDaemonSocket:@"/tmp/scorpi-usb-menu-none" vmID:@"vm_1"];
        [alone menuWillOpen:alone.menuItem.submenu];
        assert(eventually(^{ return [alone.menuItem.submenu.itemArray[0].title hasPrefix:@"Scorpi does not answer"]; }));
        [alone menuDidClose:alone.menuItem.submenu];

        unlink(path.UTF8String);
        rmdir(dir);
        puts("USB devices menu test passed");
    }
    return 0;
}
