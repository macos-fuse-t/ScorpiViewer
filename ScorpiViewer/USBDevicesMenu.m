#import "USBDevicesMenu.h"
#import "DaemonRequest.h"

static const NSTimeInterval RefreshInterval = 1;
static const NSTimeInterval ListTimeout = 6;
// The daemon waits for macOS and the hypervisor.
static const NSTimeInterval ChangeTimeout = 20;

static NSString *text(NSDictionary *device, NSString *key) {
    id value = device[key];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

@implementation USBDevicesMenu {
    NSString *_socket, *_vmID;
    NSArray<NSDictionary *> *_devices;
    NSString *_problem;
    NSMutableDictionary<NSString *, NSString *> *_changing; // device to what it does
    BOOL _open, _listing, _scheduled;
}

- (instancetype)initWithDaemonSocket:(NSString *)path vmID:(NSString *)vmID {
    if ((self = [super init])) {
        _socket = [path copy];
        _vmID = [vmID copy];
        _changing = [NSMutableDictionary dictionary];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"USB Devices"];
        menu.autoenablesItems = NO;
        menu.delegate = self;
        _menuItem = [[NSMenuItem alloc] initWithTitle:menu.title action:nil keyEquivalent:@""];
        _menuItem.submenu = menu;
        [self rebuild];
    }
    return self;
}

- (void)menuWillOpen:(NSMenu *)menu {
    _open = YES;
    [self refresh];
}

- (void)menuDidClose:(NSMenu *)menu {
    _open = NO;
}

// The list stays current while the menu is open: a device can be plugged in.
- (void)refresh {
    if (_listing) return;
    _listing = YES;
    NSString *socket = _socket;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSDictionary *data = ScorpiDaemonRequest(socket, @"GET", @"/v1/usb", nil, ListTimeout, &error);
        dispatch_async(dispatch_get_main_queue(), ^{ [self listed:data error:error]; });
    });
}

- (void)listed:(NSDictionary *)data error:(NSError *)error {
    NSMutableArray *devices = [NSMutableArray array];
    id list = data[@"usb_devices"];
    if ([list isKindOfClass:NSArray.class])
        for (id device in list)
            if ([device isKindOfClass:NSDictionary.class] && text(device, @"id").length)
                [devices addObject:device];
    _listing = NO;
    NSString *problem = error.localizedDescription;
    if (![devices isEqual:_devices] || !(problem == _problem || [problem isEqual:_problem])) {
        _devices = devices;
        _problem = problem;
        [self rebuild];
    }
    if (!_open || _scheduled) return;
    _scheduled = YES;
    __weak USBDevicesMenu *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(RefreshInterval * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        USBDevicesMenu *menu = weakSelf;
        if (!menu) return;
        menu->_scheduled = NO;
        if (menu->_open) [menu refresh];
    });
}

- (void)addNote:(NSString *)title {
    NSMenuItem *item = [_menuItem.submenu addItemWithTitle:title action:nil keyEquivalent:@""];
    item.enabled = NO;
}

- (void)rebuild {
    NSMenu *menu = _menuItem.submenu;
    BOOL macHasOne = NO;
    [menu removeAllItems];
    for (NSDictionary *device in _devices) {
        NSString *identifier = text(device, @"id"), *state = text(device, @"state");
        NSString *name = text(device, @"name").length ? text(device, @"name") : identifier;
        NSString *note = _changing[identifier];
        BOOL attached = [state isEqual:@"attached"];
        BOOL ours = attached && [text(device, @"vm_id") isEqual:_vmID];
        BOOL usable = !note && (ours || [state isEqual:@"available"]);
        if (!note && attached && !ours)
            note = [NSString stringWithFormat:@"in use by %@", text(device, @"vm")];
        if (!attached && ![state isEqual:@"available"]) {
            macHasOne = YES;
            note = note ?: @"in use by this Mac";
        }
        NSMenuItem *item = [menu addItemWithTitle:note ? [NSString stringWithFormat:@"%@ (%@)", name, note] : name
                                           action:ours ? @selector(detach:) : @selector(attach:)
                                    keyEquivalent:@""];
        item.target = self;
        item.representedObject = device;
        item.toolTip = identifier;
        item.state = ours ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = usable;
    }
    if (_problem)
        [self addNote:_problem];
    else if (!_devices)
        [self addNote:@"Looking for Devices…"];
    else if (!_devices.count)
        [self addNote:@"No USB Devices"];
    if (macHasOne) {
        [menu addItem:NSMenuItem.separatorItem];
        [self addNote:@"To use a device of this Mac, choose “Use with Scorpi” for it"];
        [self addNote:@"in the menu bar, under Virtual Machine Accessories"];
    }
}

- (void)attach:(NSMenuItem *)item {
    [self change:item.representedObject attach:YES];
}

- (void)detach:(NSMenuItem *)item {
    [self change:item.representedObject attach:NO];
}

- (void)change:(NSDictionary *)device attach:(BOOL)attach {
    NSString *identifier = text(device, @"id"), *socket = _socket;
    NSString *name = text(device, @"name").length ? text(device, @"name") : identifier;
    if (_changing[identifier]) return;
    _changing[identifier] = attach ? @"attaching" : @"detaching";
    [self rebuild];
    NSString *path = ScorpiDaemonVMPath(_vmID, attach ? @"/usb" : [@"/usb/" stringByAppendingString:identifier]);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSDictionary *data = ScorpiDaemonRequest(socket, attach ? @"POST" : @"DELETE", path,
                                                 attach ? @{@"device": identifier} : nil, ChangeTimeout, &error);
        NSString *problem = error.localizedDescription;
        id result = data[@"usb_device"];
        if (attach && [result isKindOfClass:NSDictionary.class] && [text(result, @"state") isEqual:@"waiting"])
            problem = @"The VM has not got the device from macOS yet. It gets the device if macOS gives it within 2 minutes.";
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_changing removeObjectForKey:identifier];
            [self rebuild];
            [self refresh];
            if (problem && self.errorHandler)
                self.errorHandler([NSString stringWithFormat:attach ? @"Cannot attach %@" : @"Cannot detach %@", name], problem);
        });
    });
}
@end
