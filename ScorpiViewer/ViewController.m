//
//  ViewController.m
//  ScorpiViewer
//
//  Created by alex fishman on 16/01/2025.
//

#import "ViewController.h"
#import "Renderer.h"
#import "Network/Network.h"
#import <fcntl.h>
#import <sys/mman.h>
#import <sys/stat.h>
#include <limits.h>
#include <math.h>
#import "hid.h"

#import <Foundation/Foundation.h>
#import "SocketClient.h"
#import "ViewerSessionClient.h"
#import "AudioClient.h"
#import "MouseLockController.h"
#import "GuestCursorOverlay.h"
#import "USBDevicesMenu.h"

#define VM_SOCK_NAME    @"/tmp/vm_sock"
#define VIRTIO_GPU_FORMAT_B8G8R8A8_UNORM 1
#define VIRTIO_GPU_FORMAT_R8G8B8A8_UNORM 67
#define SCROLL_UNITS_PER_DETENT 120.0
// Precise AppKit deltas are points; ordinary wheel deltas are line units.
#define TRACKPAD_POINTS_PER_DETENT 40.0
static NSString * const ScorpiUseMacShortcuts = @"UseMacShortcuts";
static NSString * const ScorpiLockMouseToWindow = @"LockMouseToWindow";

static NSString *
ScorpiVMSocketPath(void)
{
    NSArray<NSString *> *arguments = [[NSProcessInfo processInfo] arguments];
    NSString *envSocket = [[[NSProcessInfo processInfo] environment] objectForKey:@"SCORPI_VM_SOCKET"];
    if (envSocket.length > 0) {
        return envSocket;
    }

    for (NSUInteger i = 1; i < arguments.count; i++) {
        NSString *arg = arguments[i];

        if ([arg isEqualToString:@"--daemon-socket"] || [arg isEqualToString:@"--vm-id"]) { i++; continue; }
        if (arg.length == 0 || [arg hasPrefix:@"-"])
            continue;

        if ([arg hasPrefix:@"/"])
            return arg;
    }

    return VM_SOCK_NAME;
}

static NSString *ScorpiViewerOption(NSString *flag, NSString *environmentName) {
 NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
 for (NSUInteger i = 1; i + 1 < arguments.count; i++) {
  if ([arguments[i] isEqualToString:flag]) return arguments[i+1];
 }
 return NSProcessInfo.processInfo.environment[environmentName];
}

@implementation ViewController
{
    MTKView *_view;
    Renderer *_renderer;
    int _buttonPressed;
    NSPoint _lastGuestMousePoint;
    double _scrollRemainder;
    BOOL _lastScrollWasPrecise;
    SocketClient *_sock;
    struct Scanout _scanout;
    bool _displaySurfaceActive;
    int _displaySurfaceWidth;
    int _displaySurfaceHeight;
    bool _cursorEnabled;
    NSCursor *_currentCursor;
    NSSize _cursorImageScale;
    BOOL _cursorGeometryUpdatePending;
    NSBitmapImageRep *_cursorBitmap;
    NSPoint _cursorPixelHotspot;
    NSCursor *_emptyCursor;
    bool _cursorHidden;
    bool _hardwareCursor;
    BOOL _hasGuestCursorPosition;
    bool _mouseInside;
    NSTrackingArea *_trackingArea;
    NSTrackingArea *_cursorTrackingArea;
    NSString *_scanoutShmName;
    float _scaling;
    bool _hdpi;
    bool _programmaticResize;
    bool _resizeRequestsEnabled;
    BOOL _fullScreenTransition;
    bool _pressedKeys[256];
    bool _macShortcutKeys[256];
    uint8_t _hidModifiers;
    uint8_t _hostHidModifiers;
    BOOL _commandPending;
    BOOL _commandUsed;
    id _keyboardMonitor;
    BOOL _clipboardEnabled;
    BOOL _viewerClosed;
    BOOL _clipboardObserversInstalled;
    NSUInteger _menuTracking;
    ViewerSessionClient *_viewerSession;
    AudioClient *_audio;
    USBDevicesMenu *_usbDevices;
    MouseLockController *_mouseLock;
    BOOL _contextMenuMouseDown;
    BOOL _relativeMouseSupported;
    BOOL _relativeMouseActive;
    NSPoint _relativeRemainder;
    NSPoint _guestCursorPosition;
    GuestCursorOverlay *_guestCursorOverlay;
}

- (IBAction)toggleMouseLock:(id)sender {
    [self releaseMouseButtons];
    [self releasePressedKeys];
    _mouseLock.enabled = !_mouseLock.enabled;
    [NSUserDefaults.standardUserDefaults setBool:_mouseLock.enabled forKey:ScorpiLockMouseToWindow];
    [self refreshCursorLocation];
}

- (BOOL)hasViewerInputFocus {
    return NSApp.isActive && self.view.window.isKeyWindow;
}

- (BOOL)canForwardGuestInput {
    return !_mouseLock.enabled || (_mouseLock.isLocked && [self hasViewerInputFocus]);
}

- (NSMenu *)viewerContextMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Viewer"];
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Lock Mouse to Window"
                                               action:@selector(toggleMouseLock:) keyEquivalent:@""];
    item.target = self;
    item.state = _mouseLock.enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:item];
    return menu;
}

- (void)releaseMouseButtons {
    if (!_buttonPressed) return;
    _buttonPressed = 0;
    [self sendMouseAtGuestPoint:_lastGuestMousePoint];
}

- (void)sendMouseAtGuestPoint:(NSPoint)point {
    if (_relativeMouseActive) {
        [_sock sendRelativeMouseWithButton:_buttonPressed dx:0 dy:0 scroll:0];
        return;
    }
    _lastGuestMousePoint = point;
    [_sock sendMouseEventWithButton:_buttonPressed x:(int)point.x y:(int)point.y];
}

- (NSSize)guestDisplaySize {
    return _displaySurfaceActive ? NSMakeSize(_displaySurfaceWidth, _displaySurfaceHeight) :
        NSMakeSize(_scanout.width, _scanout.height);
}

- (void)sendRelativeMotionX:(CGFloat)dx y:(CGFloat)dy {
    if (!_relativeMouseActive || ![self canForwardGuestInput]) return;
    // Preserve subpixel trackpad movement without tying sensitivity to Retina
    // backing pixels or clamping it at the guest desktop boundary.
    _relativeRemainder.x += dx;
    _relativeRemainder.y += dy;
    int x = (int)fmax(-INT_MAX, fmin(INT_MAX, _relativeRemainder.x));
    int y = (int)fmax(-INT_MAX, fmin(INT_MAX, _relativeRemainder.y));
    _relativeRemainder.x -= x;
    _relativeRemainder.y -= y;
    if (!x && !y) return;
    [_sock sendRelativeMouseWithButton:_buttonPressed dx:x dy:y scroll:0];
    // Raw deltas are input, not cursor coordinates. Windows applies its own
    // acceleration, clipping and warps; only move_cursor updates the overlay.
}

- (void)installMouseLock {
    if (_mouseLock) return;
    _mouseLock = [[MouseLockController alloc] initWithView:self.view];
    _mouseLock.enabled = [NSUserDefaults.standardUserDefaults boolForKey:ScorpiLockMouseToWindow];
    __weak ViewController *weakSelf = self;
    if (_relativeMouseSupported) {
        _mouseLock.relativeMotionHandler = ^(CGFloat dx, CGFloat dy) {
            [weakSelf sendRelativeMotionX:dx y:dy];
        };
    }
    _mouseLock.lockChangedHandler = ^(BOOL locked) {
        ViewController *controller = weakSelf;
        if (!controller) return;
        if (locked) {
            controller->_relativeMouseActive = controller->_relativeMouseSupported;
            controller->_relativeRemainder = NSZeroPoint;
            if (!controller->_hasGuestCursorPosition)
                controller->_guestCursorPosition = controller->_lastGuestMousePoint;
            [controller activateInputResponder];
        } else {
            [controller releaseMouseButtons];
            [controller releasePressedKeys];
            controller->_relativeMouseActive = NO;
            controller->_guestCursorOverlay.hidden = YES;
            [controller restoreHostCursor];
        }
        [controller refreshCursorLocation];
    };
}

- (void)updateViewerState:(NSNotification *)notification {
    if ([notification.name isEqualToString:NSWindowWillCloseNotification]) {
        _viewerClosed = YES;
        [_audio stop];
        [_viewerSession stop];
        return;
    }
    NSWindow *window = self.view.window;
    BOOL focused = !_viewerClosed && NSApp.isActive && !window.isMiniaturized &&
                   (window.isKeyWindow || (_menuTracking > 0 && window.isMainWindow));
    [_viewerSession setFocused:focused clipboardEnabled:_clipboardEnabled];
}

- (void)viewerFocusChanged:(NSNotification *)notification {
    // Evaluate after AppKit finishes updating key/main window state. Menus
    // belong to the focused Viewer and must not interrupt context-menu paste.
    dispatch_async(dispatch_get_main_queue(), ^{ [self updateViewerState:nil]; });
}

- (void)viewerMenuTracking:(NSNotification *)notification {
    if ([notification.name isEqualToString:NSMenuDidBeginTrackingNotification]) _menuTracking++;
    else if (_menuTracking > 0) _menuTracking--;
    [self viewerFocusChanged:notification];
}

- (void)installUSBDevicesMenuWithSocket:(NSString *)socket vmID:(NSString *)vmID {
    // Older versions of macOS have no way to give a USB device to a VM.
    if (@available(macOS 27.0, *)) {
        NSMenu *deviceMenu = [NSApp.mainMenu itemWithTitle:@"Device"].submenu;
        if (_usbDevices) [_usbDevices.menuItem.menu removeItem:_usbDevices.menuItem];
        _usbDevices = [[USBDevicesMenu alloc] initWithDaemonSocket:socket vmID:vmID];
        __weak ViewController *weakSelf = self;
        _usbDevices.errorHandler = ^(NSString *title, NSString *message) {
            NSWindow *window = weakSelf.view.window;
            if (!window) return;
            NSAlert *alert = [NSAlert new];
            alert.messageText = title;
            alert.informativeText = message;
            [alert beginSheetModalForWindow:window completionHandler:nil];
        };
        [deviceMenu addItem:_usbDevices.menuItem];
    }
}

- (IBAction)toggleAudio:(id)sender {
    _audio.enabled = !_audio.enabled;
}

- (IBAction)toggleShareClipboard:(id)sender {
    _clipboardEnabled = !_clipboardEnabled;
    [self updateViewerState:nil];
}

- (BOOL)useMacShortcuts {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSUserDefaults.standardUserDefaults registerDefaults:@{ScorpiUseMacShortcuts: @YES}];
    });
    return [NSUserDefaults.standardUserDefaults boolForKey:ScorpiUseMacShortcuts];
}

- (IBAction)toggleUseMacShortcuts:(id)sender {
    [self releasePressedKeys];
    [NSUserDefaults.standardUserDefaults setBool:![self useMacShortcuts]
                                        forKey:ScorpiUseMacShortcuts];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(toggleAudio:)) {
        item.state = _audio.available && _audio.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        return _audio.available;
    }
    if (item.action == @selector(toggleShareClipboard:)) {
        item.state = _clipboardEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    } else if (item.action == @selector(toggleUseMacShortcuts:)) {
        item.state = [self useMacShortcuts] ? NSControlStateValueOn : NSControlStateValueOff;
    } else if (item.action == @selector(toggleMouseLock:)) {
        item.state = _mouseLock.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        return _mouseLock != nil;
    }
    return YES;
}

- (IBAction)paste:(id)sender {
    if (![self canForwardGuestInput]) return;
    // The daemon owns clipboard synchronization; send only the guest shortcut.
    [_sock sendKeyEventWithDown:1 hidcode:0x19 mods:0x01];
    [_sock sendKeyEventWithDown:0 hidcode:0x19 mods:_hidModifiers];
}

- (BOOL)isMacShortcut:(NSEvent *)event {
    NSEventModifierFlags flags = event.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagControl |
         NSEventModifierFlagOption | NSEventModifierFlagShift);
    if (flags != NSEventModifierFlagCommand)
        return NO;
    NSString *key = event.charactersIgnoringModifiers.lowercaseString;
    return key.length == 1 && [@"cxvazfw" containsString:key];
}

- (void)installKeyboardMonitor {
    if (_keyboardMonitor)
        return;
    __weak ViewController *weakSelf = self;
    _keyboardMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskKeyUp)
        handler:^NSEvent *(NSEvent *event) {
            ViewController *controller = weakSelf;
            if (!controller || event.window != controller.view.window ||
                event.window.firstResponder != controller)
                return event;
            if (![controller canForwardGuestInput]) return event;
            if (event.type == NSEventTypeKeyUp) {
                // AppKit can consume Command-key releases on its menu path.
                // Release the held HID key even if Command was released first.
                if (event.keyCode < sizeof(macToHidKeyMap) / sizeof(macToHidKeyMap[0]) &&
                    controller->_pressedKeys[macToHidKeyMap[event.keyCode]]) {
                    [controller keyUp:event];
                    return nil;
                }
                return event;
            }
            if (event.modifierFlags & NSEventModifierFlagCommand)
                controller->_commandUsed = YES;
            // Route these keys before AppKit's menu equivalents. With the
            // option off they retain their ordinary Windows-key modifiers.
            if ([controller isMacShortcut:event]) {
                [controller keyDown:event];
                return nil;
            }
            return event;
        }];
}

- (BOOL)acceptsFirstResponder
{
    return YES;
}

- (BOOL)becomeFirstResponder
{
    NSWindow *window = self.view.window;
    if (window)
        window.acceptsMouseMovedEvents = YES;
    return YES;
}

- (BOOL)resignFirstResponder
{
    [self releasePressedKeys];
    return YES;
}

- (void)releasePressedKeys
{
    _scrollRemainder = 0;
    for (NSUInteger hid = 1; hid < sizeof(_pressedKeys) / sizeof(_pressedKeys[0]); hid++) {
        if (_pressedKeys[hid]) {
            [_sock sendKeyEventWithDown:0 hidcode:(uint8_t)hid mods:0];
            _pressedKeys[hid] = false;
        }
        _macShortcutKeys[hid] = false;
    }
    if (_hidModifiers)
        [_sock sendKeyEventWithDown:0 hidcode:0 mods:0];
    _hidModifiers = 0;
    _hostHidModifiers = 0;
    _commandPending = NO;
    _commandUsed = NO;
}

- (void)activateInputResponder
{
    NSWindow *window = self.view.window;
    if (!window)
        return;

    window.acceptsMouseMovedEvents = YES;
    if (window.firstResponder != self)
        [window makeFirstResponder:self];
}

- (CGFloat)currentBackingScale
{
    // Guest pixels follow the configured HDPI policy for both transports.
    // An IOSurface contains guest pixels; using it does not opt into the
    // physical Mac monitor's Retina density (including over Screen Sharing).
    return _hdpi ? [self nativeBackingScale] : 1.0;
}

- (CGFloat)nativeBackingScale
{
    // The window's native pixel density is independent of guest HDPI policy.
    NSWindow *window = self.view.window;
    if (window && window.backingScaleFactor > 0)
        return window.backingScaleFactor;

    NSScreen *screen = window.screen ?: [NSScreen mainScreen];
    if (screen && screen.backingScaleFactor > 0)
        return screen.backingScaleFactor;

    return 1.0;
}

- (void)updateBackingScale
{
    _scaling = [self currentBackingScale];
}

- (NSSize)viewPixelSize
{
    [self updateBackingScale];

    NSRect bounds = self.view.bounds;
    return NSMakeSize(bounds.size.width * _scaling,
                      bounds.size.height * _scaling);
}

- (void) notify: (NSDictionary *) data {
    NSString *event = data[@"event"];
    if ([event  isEqual: @"set_scanout"]) {
        [self setScanout: data[@"data"]];
    } else if ([event  isEqual: @"unset_scanout"]) {
        [_mouseLock unlock];
        [self releaseScanout];
    } else if ([event isEqual: @"set_display_surface"]) {
        [self setDisplaySurface:data[@"data"]];
    } else if ([event isEqual: @"unset_display_surface"]) {
        [_mouseLock unlock];
        _displaySurfaceActive = false;
        _displaySurfaceWidth = 0;
        _displaySurfaceHeight = 0;
        [_renderer clearDisplaySurface];
        [self updateGuestCursor];
    } else if ([event  isEqual: @"update_scanout"]) {
        [_renderer updateTexture];
    } else if ([event  isEqual: @"update_cursor"]) {
        _hardwareCursor = true;
        [self setCursor: data[@"data"]];
    } else if ([event  isEqual: @"move_cursor"]) {
        [self moveCursor: data[@"data"]];
    } else if ([event  isEqual: @"hide_cursor"]) {
        _hardwareCursor = true;
        [self hideCursor];
    }
}

- (void)setDisplaySurface:(NSDictionary *)data
{
    if (!data)
        return;

    uint64_t surfaceID = [data[@"surface_id"] unsignedLongLongValue];
    int width = [data[@"width"] intValue];
    int height = [data[@"height"] intValue];
    int sourceWidth = [data[@"source_width"] intValue];
    int sourceHeight = [data[@"source_height"] intValue];
    if (!sourceWidth) sourceWidth = width;
    if (!sourceHeight) sourceHeight = height;
    int format = data[@"format"] ? [data[@"format"] intValue] :
        VIRTIO_GPU_FORMAT_B8G8R8A8_UNORM;

    if (surfaceID == 0 || width <= 0 || height <= 0 ||
        sourceWidth <= 0 || sourceHeight <= 0) {
        NSLog(@"Invalid display surface id=%llu size=%dx%d",
              surfaceID, width, height);
        return;
    }

    BOOL resizeNeeded = !_displaySurfaceActive ||
        _displaySurfaceWidth != width ||
        _displaySurfaceHeight != height;

    [self releaseScanout];
    _displaySurfaceActive = true;
    _displaySurfaceWidth = width;
    _displaySurfaceHeight = height;
    [_renderer updateDisplaySurfaceWithID:surfaceID
                                    width:width
                                   height:height
                              sourceWidth:sourceWidth
                             sourceHeight:sourceHeight
                                   format:format];
    [self updateGuestCursor];

    if (resizeNeeded) {
        // Let AppKit finish attaching the window to its screen before
        // converting the IOSurface's pixel dimensions to content points.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self->_displaySurfaceActive ||
                self->_displaySurfaceWidth != width ||
                self->_displaySurfaceHeight != height) {
                return;
            }
            [self resizeWindowToWidth:width height:height];
        });
    }
}

- (void) onDisconnected {
    [_mouseLock invalidate];
    [_audio stop];
    [_viewerSession stop];
    [self restoreHostCursor];
    [self releaseScanout];
    _displaySurfaceActive = false;
    _displaySurfaceWidth = 0;
    _displaySurfaceHeight = 0;
    [_renderer stop];
    [NSApp terminate:self];
}

- (BOOL)preservesFullScreenFrame {
    return _fullScreenTransition ||
        (self.view.window.styleMask & NSWindowStyleMaskFullScreen) != 0;
}

- (void)windowFullScreenChanged:(NSNotification *)notification {
    if (notification.object != self.view.window)
        return;

    _fullScreenTransition =
        [notification.name isEqualToString:NSWindowWillEnterFullScreenNotification] ||
        [notification.name isEqualToString:NSWindowWillExitFullScreenNotification];
}

- (NSRect)visibleScreenFrame {
    NSScreen *screen = self.view.window.screen ?: NSScreen.mainScreen;
    return screen ? screen.visibleFrame : NSZeroRect;
}

- (void)resizeWindowToWidth:(int)width height:(int)height {
    NSWindow *window = self.view.window;
    if (window) {
        // AppKit owns the frame throughout native fullscreen and its animations.
        // The renderer stretches each guest texture across the existing view.
        if ([self preservesFullScreenFrame]) {
            _resizeRequestsEnabled = true;
            return;
        }
        [self updateBackingScale];
        CGFloat widthInPoints = width / _scaling;
        CGFloat heightInPoints = height / _scaling;

        NSRect contentRect = NSMakeRect(0, 0, widthInPoints, heightInPoints);

        NSRect visibleFrame = [self visibleScreenFrame];
        if (!NSIsEmptyRect(visibleFrame) && widthInPoints > 0 && heightInPoints > 0) {
            NSSize available = [window contentRectForFrameRect:visibleFrame].size;
            CGFloat fit = MIN(1.0, MIN(available.width / widthInPoints,
                                      available.height / heightInPoints));
            contentRect.size = NSMakeSize(widthInPoints * fit, heightInPoints * fit);
        }
        NSRect frameRect = [window frameRectForContentRect:contentRect];
        frameRect.origin = window.frame.origin;
        if (!NSIsEmptyRect(visibleFrame)) {
            frameRect.origin.x = MAX(NSMinX(visibleFrame),
                MIN(frameRect.origin.x, NSMaxX(visibleFrame) - frameRect.size.width));
            frameRect.origin.y = MAX(NSMinY(visibleFrame),
                MIN(frameRect.origin.y, NSMaxY(visibleFrame) - frameRect.size.height));
        }

        _programmaticResize = true;
        [window setFrame:frameRect display:YES animate:NO];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_programmaticResize = false;
            self->_resizeRequestsEnabled = true;
        });
        //[window setStyleMask:window.styleMask & ~NSWindowStyleMaskResizable];

        NSLog(@"New window frame: %@", NSStringFromRect(window.frame));

        //if (_currentCursor)
         //   [_currentCursor set];
    } else {
        NSLog(@"Window not found. Cannot resize.");
    }
}

- (NSCursor*) createCursorFromBuffer: (const uint8_t *) buffer width: (int) width height: (int) height
                              stride: (int) stride format: (int) format
                            hotspotX: (int) hotspotX hotspotY: (int) hotspotY
{
    if (!buffer || width <= 0 || height <= 0)
        return nil;

    if (stride < width * 4)
        stride = width * 4;

    NSMutableData *rgbaData = [NSMutableData dataWithLength:(NSUInteger)width * height * 4];
    uint8_t *rgba = (uint8_t *)rgbaData.mutableBytes;
    for (int y = 0; y < height; y++) {
        const uint8_t *src = buffer + ((size_t)y * stride);
        uint8_t *dst = rgba + ((size_t)y * width * 4);
        for (int x = 0; x < width; x++) {
            uint8_t r;
            uint8_t g;
            uint8_t b;
            uint8_t a;
            const uint8_t *pixel = src + ((size_t)x * 4);

            if (format == VIRTIO_GPU_FORMAT_B8G8R8A8_UNORM) {
                b = pixel[0];
                g = pixel[1];
                r = pixel[2];
                a = pixel[3];
            } else {
                r = pixel[0];
                g = pixel[1];
                b = pixel[2];
                a = pixel[3];
            }

            dst[0] = (uint8_t)(((uint16_t)r * a) / 255);
            dst[1] = (uint8_t)(((uint16_t)g * a) / 255);
            dst[2] = (uint8_t)(((uint16_t)b * a) / 255);
            dst[3] = a;
            dst += 4;
        }
    }

    // Create a CGColorSpace for RGBA
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    
    // Create a CGContext from the buffer
    CGContextRef context = CGBitmapContextCreate(
        rgba, width, height, 8, width * 4, colorSpace,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );

    // Release color space
    CGColorSpaceRelease(colorSpace);

    if (!context) {
        NSLog(@"Failed to create CGContext.");
        return nil;
    }

    // Create a CGImage from the context
    CGImageRef imageRef = CGBitmapContextCreateImage(context);
    CGContextRelease(context);

    if (!imageRef) {
        NSLog(@"Failed to create CGImage.");
        return nil;
    }

    _cursorBitmap = [[NSBitmapImageRep alloc] initWithCGImage:imageRef];
    _cursorPixelHotspot = NSMakePoint(hotspotX, hotspotY);
    CGImageRelease(imageRef);
    return [self cursorForImageScale:[self cursorImageScale]];
}

// Cursor dimensions and hotspots arrive in guest framebuffer pixels. Match
// their presentation to the image, including fit-to-window and fullscreen
// stretching; the monitor's backing scale alone does not describe that mapping.
- (NSSize)cursorImageScale
{
    NSSize guest = [self guestDisplaySize];
    NSSize view = self.view.bounds.size;
    if (guest.width > 0 && guest.height > 0 && view.width > 0 && view.height > 0)
        return NSMakeSize(guest.width / view.width, guest.height / view.height);
    CGFloat scale = [self currentBackingScale];
    return NSMakeSize(scale, scale);
}

- (NSCursor *)cursorForImageScale:(NSSize)scale
{
    if (!_cursorBitmap) return nil;
    NSSize pointSize = NSMakeSize(_cursorBitmap.pixelsWide / scale.width,
                                 _cursorBitmap.pixelsHigh / scale.height);
    NSImage *image = [[NSImage alloc] initWithSize:pointSize];
    // Both the image and the bitmap representation must describe the same
    // point size. Keep the source pixels separate: NSCursor can rasterize its
    // image for the local screen, which must not become our next source.
    NSBitmapImageRep *bitmap = [_cursorBitmap copy];
    bitmap.size = pointSize;
    // Supply a standard-density representation as well as the original
    // guest pixels. Cursor consumers such as Screen Sharing may request 1x
    // even while the local display uses 2x. Every representation describes
    // the same point rectangle; changing the bitmap density must not change
    // the physical cursor's size or hotspot.
    NSInteger standardWidth = MAX(1, (NSInteger)ceil(pointSize.width));
    NSInteger standardHeight = MAX(1, (NSInteger)ceil(pointSize.height));
    if (bitmap.pixelsWide > standardWidth || bitmap.pixelsHigh > standardHeight) {
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(NULL, standardWidth,
            standardHeight, 8, 0, colorSpace, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(colorSpace);
        if (context) {
            CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
            CGContextDrawImage(context,
                CGRectMake(0, 0, standardWidth, standardHeight), bitmap.CGImage);
            CGImageRef standardImage = CGBitmapContextCreateImage(context);
            if (standardImage) {
                NSBitmapImageRep *standard = [[NSBitmapImageRep alloc] initWithCGImage:standardImage];
                standard.size = pointSize;
                [image addRepresentation:standard];
                CGImageRelease(standardImage);
            }
            CGContextRelease(context);
        }
    }
    [image addRepresentation:bitmap];
    NSCursor *cursor = [[NSCursor alloc] initWithImage:image
        hotSpot:NSMakePoint(_cursorPixelHotspot.x / scale.width, _cursorPixelHotspot.y / scale.height)];
    if (cursor) _cursorImageScale = scale;
    return cursor;
}

- (NSCursor *)emptyCursor
{
    if (!_emptyCursor) {
        NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(1, 1)];
        _emptyCursor = [[NSCursor alloc] initWithImage:image hotSpot:NSZeroPoint];
    }
    return _emptyCursor;
}

- (void) hideCursor
{
    NSLog(@"hideCursor");
    _cursorEnabled = false;
    _currentCursor = [self emptyCursor];
    [self updateGuestCursor];
}

- (void) showCursorIfHidden
{
    if (_cursorHidden) {
        [NSCursor unhide];
        _cursorHidden = FALSE;
    }
}

- (void)updateGuestCursor
{
    // Shapes can precede the display or move between backing scales. Rebuild
    // from guest pixels, with matching image/representation point sizes, so
    // NSCursor's local rasterization cannot accumulate scaling on reuse.
    NSSize scale = [self cursorImageScale];
    if (_cursorEnabled && _currentCursor && _cursorBitmap &&
        !NSEqualSizes(_cursorImageScale, scale)) {
        _currentCursor = [self cursorForImageScale:scale];
    }
    BOOL showOverlay = _relativeMouseActive && _mouseLock.isLocked &&
        _hardwareCursor && _cursorEnabled && _currentCursor && [self hasViewerInputFocus];
    if (showOverlay) {
        if (!_guestCursorOverlay) {
            _guestCursorOverlay = [[GuestCursorOverlay alloc] initWithFrame:self.view.bounds];
            _guestCursorOverlay.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [self.view addSubview:_guestCursorOverlay];
        }
        [_guestCursorOverlay showCursor:_currentCursor atGuestPoint:_guestCursorPosition
                             guestSize:[self guestDisplaySize] cursorScale:_cursorImageScale];
    } else if (_guestCursorOverlay && !_guestCursorOverlay.isHidden) {
        _guestCursorOverlay.hidden = YES;
    }
    [self updateHostCursor];
}

- (void)updateHostCursor
{
    if (_relativeMouseActive && _mouseLock.isLocked) {
        if (!_cursorHidden) { [NSCursor hide]; _cursorHidden = true; }
        return;
    }
    if (_mouseLock.enabled && !_mouseLock.isLocked) {
        [self showCursorIfHidden];
        if (_mouseInside)
            [[NSCursor arrowCursor] set];
        return;
    }
    // AppKit can reset the cursor after mouseEntered. Apply it in
    // cursorUpdate too, and never install a guest cursor outside the view.
    if (!_mouseInside || (!_scanout.enabled && !_displaySurfaceActive)) {
        [self showCursorIfHidden];
        if (_mouseInside)
            [[NSCursor arrowCursor] set];
    } else if (_hardwareCursor) {
        [self showCursorIfHidden];
        [(_currentCursor ?: [self emptyCursor]) set];
    } else if (!_cursorHidden) {
        [NSCursor hide];
        _cursorHidden = true;
    }
}

- (void)refreshCursorLocation
{
    NSWindow *window = self.view.window;
    NSPoint point = [self.view convertPoint:window.mouseLocationOutsideOfEventStream
                                   fromView:nil];
    _mouseInside = window.isKeyWindow && NSPointInRect(point, self.view.visibleRect);
    [self updateGuestCursor];
}

- (void)restoreHostCursor
{
    _mouseInside = false;
    [self showCursorIfHidden];
    [[NSCursor arrowCursor] set];
}

- (void) setCursor: (NSDictionary *)data
{
    struct CursorScanout cursor;

    if (!_hardwareCursor)
        return;

    NSString *shmName = data[@"shm_name"];
    NSLog(@"setCursor %@", shmName);

    cursor.width = [data[@"width"] intValue];
    cursor.height = [data[@"height"] intValue];
    cursor.stride = data[@"stride"] ? [data[@"stride"] intValue] : cursor.width * 4;
    cursor.pixelFormat = data[@"format"] ? [data[@"format"] intValue] : VIRTIO_GPU_FORMAT_R8G8B8A8_UNORM;
    cursor.hot_x = [data[@"hot_x"] intValue];
    cursor.hot_y = [data[@"hot_y"] intValue];
    
    if (!shmName) {
        NSLog(@"Failed to retrieve shared memory name");
        return;
    }

    if (cursor.width <= 0 || cursor.height <= 0) {
        NSLog(@"Invalid cursor size %dx%d", cursor.width, cursor.height);
        return;
    }
    if (cursor.stride < cursor.width * 4) {
        NSLog(@"Invalid cursor stride %d for width %d", cursor.stride, cursor.width);
        return;
    }

    int shmFd = shm_open([shmName UTF8String], O_RDONLY, 0);
    if (shmFd < 0) {
        NSLog(@"shm_open failed");
        return;
    }

    cursor.size = (size_t)cursor.stride * cursor.height;
    cursor.base_ptr = mmap(NULL, cursor.size, PROT_READ, MAP_SHARED, shmFd, 0);
    
    close(shmFd);

    if (cursor.base_ptr == MAP_FAILED) {
        NSLog(@"mmap failed");
        return;
    }

    NSCursor *nextCursor = [self createCursorFromBuffer:cursor.base_ptr
                            width: cursor.width
                            height:cursor.height
                            stride:cursor.stride
                            format:cursor.pixelFormat
                            hotspotX:cursor.hot_x
                            hotspotY:cursor.hot_y];
    munmap(cursor.base_ptr, cursor.size);

    if (!nextCursor) {
        return;
    }
    
    _cursorEnabled = true;
    _currentCursor = nextCursor;
    [self updateGuestCursor];
}

- (void) moveCursor: (NSDictionary *)data
{
    _guestCursorPosition = NSMakePoint([data[@"x"] doubleValue], [data[@"y"] doubleValue]);
    _hasGuestCursorPosition = YES;
    if (_relativeMouseActive) [self updateGuestCursor];
}

- (void) releaseScanout
{
    if (_scanout.enabled && _scanout.base_ptr) {
        if (!_displaySurfaceActive)
            [_renderer stop];
        munmap(_scanout.base_ptr, _scanout.size);
        bzero(&_scanout, sizeof(_scanout));
        _scanoutShmName = nil;
    }
    [self updateGuestCursor];
}

- (void) initDisplay: (NSDictionary *)data
{
    _hasGuestCursorPosition = NO;
    _relativeMouseSupported = [data[@"relative_mouse"] boolValue];
    _hdpi = data[@"hdpi"] ? [ data[@"hdpi"] boolValue] : false;

    id hardwareCursor = data[@"hardware_mouse"];
    _hardwareCursor = hardwareCursor ? [hardwareCursor boolValue] : true;
    NSDictionary *displaySurface = data[@"display_surface"];
    if (displaySurface &&
        [displaySurface[@"active"] boolValue] &&
        [displaySurface[@"surface_id"] unsignedLongLongValue] != 0) {
        [self setDisplaySurface:displaySurface];
    } else {
        NSDictionary *scanout = data[@"scanout"];
        if (scanout) {
            if (scanout[@"shm_name"] && ![scanout[@"shm_name"] isEqual: @""])
                [self setScanout: scanout];
        }
    }

    NSDictionary *mouse_scanout = data[@"mouse_scanout"];
    if (mouse_scanout) {
        if (mouse_scanout[@"x"] && mouse_scanout[@"y"])
            [self moveCursor:mouse_scanout];
        if (_hardwareCursor &&
            mouse_scanout[@"shm_name"] &&
            ![mouse_scanout[@"shm_name"]  isEqual: @""])
            [self setCursor: mouse_scanout];
        else
            [self hideCursor];
    }
}

- (void) setScanout: (NSDictionary *)data
{
    if (_displaySurfaceActive)
        return;

    NSString *shmName = data[@"shm_name"];
    struct Scanout nextScanout;

    bzero(&nextScanout, sizeof(nextScanout));
    nextScanout.width = [data[@"width"] intValue];
    nextScanout.height = [data[@"height"] intValue];
    nextScanout.backingWidth = data[@"backing_width"] ?
        [data[@"backing_width"] intValue] : 0;
    nextScanout.backingHeight = data[@"backing_height"] ?
        [data[@"backing_height"] intValue] : 0;
    nextScanout.size = data[@"shm_size"] ? [data[@"shm_size"] longValue] : 0;
    nextScanout.stride = [data[@"stride"] intValue];
    nextScanout.pixelFormat = [data[@"format"] intValue];
    nextScanout.redrawOnTimer = data[@"redrawOnTimer"] ?[data[@"redrawOnTimer"] boolValue] : false;
    NSLog(@"setScanout: %d %d, format %d", nextScanout.width, nextScanout.height, nextScanout.pixelFormat);

    if (nextScanout.width <= 0 || nextScanout.height <= 0) {
        NSLog(@"Invalid scanout size %dx%d",
              nextScanout.width, nextScanout.height);
        return;
    }
    if (nextScanout.stride <= 0)
        nextScanout.stride = roundup2(nextScanout.width * 4, 32);
    if (nextScanout.stride < nextScanout.width * 4) {
        NSLog(@"Invalid scanout stride %d for width %d",
              nextScanout.stride, nextScanout.width);
        return;
    }
    if (!nextScanout.size)
        nextScanout.size =
            (size_t)nextScanout.stride * nextScanout.height;
    size_t minimumSize =
        (size_t)nextScanout.stride * nextScanout.height;
    if (nextScanout.height != 0 &&
        minimumSize / (size_t)nextScanout.height !=
            (size_t)nextScanout.stride) {
        NSLog(@"Invalid scanout size overflow stride %d height %d",
              nextScanout.stride, nextScanout.height);
        return;
    }
    if (nextScanout.size < minimumSize) {
        NSLog(@"Invalid scanout shm size %zu for %dx%d stride %d",
              nextScanout.size,
              nextScanout.width,
              nextScanout.height,
              nextScanout.stride);
        return;
    }

    if (!shmName) {
        NSLog(@"Failed to retrieve shared memory name");
        return;
    }

    int shmFd = shm_open([shmName UTF8String], O_RDONLY, 0);
    if (shmFd < 0) {
        NSLog(@"shm_open failed");
        return;
    }

    struct stat shmStat;
    if (fstat(shmFd, &shmStat) != 0) {
        NSLog(@"fstat failed for shared memory %@", shmName);
        close(shmFd);
        return;
    }
    if (shmStat.st_size > 0 &&
        (uint64_t)nextScanout.size > (uint64_t)shmStat.st_size) {
        NSLog(@"Invalid scanout shm size %zu larger than object %lld",
              nextScanout.size,
              (long long)shmStat.st_size);
        close(shmFd);
        return;
    }

    if (_scanout.enabled &&
        _scanout.base_ptr &&
        [_scanoutShmName isEqualToString:shmName] &&
        _scanout.width == nextScanout.width &&
        _scanout.height == nextScanout.height &&
        _scanout.backingWidth == nextScanout.backingWidth &&
        _scanout.backingHeight == nextScanout.backingHeight &&
        _scanout.stride == nextScanout.stride &&
        _scanout.pixelFormat == nextScanout.pixelFormat &&
        _scanout.size == nextScanout.size &&
        _scanout.redrawOnTimer == nextScanout.redrawOnTimer) {
        close(shmFd);
        [_renderer updateTexture];
        return;
    }

    BOOL resizeNeeded = !_scanout.enabled ||
        _scanout.width != nextScanout.width ||
        _scanout.height != nextScanout.height;

    [self releaseScanout];

    nextScanout.base_ptr =  mmap(NULL, nextScanout.size, PROT_READ, MAP_SHARED, shmFd, 0);
    
    close(shmFd);

    if (nextScanout.base_ptr == MAP_FAILED) {
        NSLog(@"mmap failed");
        return;
    }
    nextScanout.enabled = true;
    _scanout = nextScanout;
    _scanoutShmName = [shmName copy];

    [_renderer updateScanout: _scanout];
    [self updateGuestCursor];
    if (resizeNeeded) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self resizeWindowToWidth:self->_scanout.width height:self->_scanout.height];
        });
    }
}

- (void)viewDidAppear
{
    [super viewDidAppear];

    self.view.wantsLayer = YES;
    self.view.layer.backgroundColor = NSColor.blackColor.CGColor;
    
    bzero(&_scanout, sizeof(_scanout));
    _displaySurfaceActive = false;
    _displaySurfaceWidth = 0;
    _displaySurfaceHeight = 0;
    _programmaticResize = false;
    _resizeRequestsEnabled = false;

    _sock = [[SocketClient alloc] init];
    if (![_sock connectToSocket: ScorpiVMSocketPath()]) {
        NSLog(@"Failed to connect");
        return;
    }
    _sock.delegate = self;
    _clipboardEnabled = YES;
    NSString *daemonSocket = ScorpiViewerOption(@"--daemon-socket", @"SCORPI_DAEMON_SOCKET");
    NSString *vmID = ScorpiViewerOption(@"--vm-id", @"SCORPI_VM_ID");
    if (daemonSocket.length > 0 && vmID.length > 0) {
        [_audio stop];
        _audio = [[AudioClient alloc] initWithDaemonSocket:daemonSocket vmID:vmID];
        [_audio start];
        [self installUSBDevicesMenuWithSocket:daemonSocket vmID:vmID];
        _viewerSession = [[ViewerSessionClient alloc] initWithSocket:daemonSocket vmID:vmID];
        [self updateViewerState:nil];
        [_viewerSession start];
    }

    if ([self.view isKindOfClass:[MTKView class]]) {
        _view = (MTKView *)self.view;
    } else {
        _view = [[MTKView alloc] initWithFrame:self.view.bounds];
        _view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        self.view = _view;
    }
    _view.device = MTLCreateSystemDefaultDevice();

    if(!_view.device)
    {
        NSLog(@"Metal is not supported on this device");
        self.view = [[NSView alloc] initWithFrame:self.view.frame];
        return;
    }

    _renderer = [[Renderer alloc] initWithMetalKitView:_view];

    // Wake a powered-off guest display before asking for its framebuffer.
    [_sock sendMouseEventWithButton:0 x:0 y:0];

    NSDictionary *data = [_sock requestScanout];
    if (data) {
        [self initDisplay: data];
    }

    [self updateBackingScale];
    NSLog(@"Backing scale factor: %f", _scaling);

    NSWindow *window = self.view.window;
    if (!window) {
        NSLog(@"Window is nil. Ensure the view is attached to a window.");
        return;
    }

    // Set the drawable size to match the view's bounds in real pixels
    NSSize pixelSize = [self viewPixelSize];
    _view.drawableSize = CGSizeMake(pixelSize.width, pixelSize.height);
    
    [_renderer mtkView:_view drawableSizeWillChange:_view.drawableSize];
    _view.delegate = _renderer;

    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSWindowDidBecomeKeyNotification
                                                  object:_view.window];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(windowDidBecomeKey:)
                                                 name:NSWindowDidBecomeKeyNotification
                                               object:_view.window];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSWindowDidResignKeyNotification
                                                  object:_view.window];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(windowDidResignKey:)
                                                 name:NSWindowDidResignKeyNotification
                                               object:_view.window];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSWindowDidChangeBackingPropertiesNotification
                                                  object:_view.window];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(windowDidChangeBackingProperties:)
                                                 name:NSWindowDidChangeBackingPropertiesNotification
                                               object:_view.window];
    for (NSNotificationName name in @[NSWindowWillEnterFullScreenNotification,
                                      NSWindowDidEnterFullScreenNotification,
                                      NSWindowWillExitFullScreenNotification,
                                      NSWindowDidExitFullScreenNotification]) {
        [[NSNotificationCenter defaultCenter] removeObserver:self name:name object:window];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(windowFullScreenChanged:)
                                                     name:name object:window];
    }
    [self activateInputResponder];
    [self installKeyboardMonitor];
    [self installMouseLock];
    [self refreshCursorLocation];
    if (!_clipboardObserversInstalled) {
        _clipboardObserversInstalled = YES;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(updateViewerState:) name:NSWindowWillCloseNotification object:window];
        [center addObserver:self selector:@selector(viewerFocusChanged:) name:NSApplicationDidBecomeActiveNotification object:NSApp];
        [center addObserver:self selector:@selector(viewerFocusChanged:) name:NSApplicationDidResignActiveNotification object:NSApp];
        [center addObserver:self selector:@selector(viewerMenuTracking:) name:NSMenuDidBeginTrackingNotification object:nil];
        [center addObserver:self selector:@selector(viewerMenuTracking:) name:NSMenuDidEndTrackingNotification object:nil];
    }
    [self updateViewerState:nil];
}

- (void)dealloc
{
    _mouseLock.lockChangedHandler = nil;
    [_mouseLock invalidate];
    if (_keyboardMonitor)
        [NSEvent removeMonitor:_keyboardMonitor];
    [_audio stop];
    [_viewerSession stop];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)windowDidBecomeKey:(NSNotification *)notification
{
    if (notification.object == self.view.window) {
        [self activateInputResponder];
        [self refreshCursorLocation];
        [self viewerFocusChanged:notification];
    }
}

- (void)windowDidResignKey:(NSNotification *)notification
{
    if (notification.object == self.view.window) {
        [_mouseLock unlock];
        [self releasePressedKeys];
        [self restoreHostCursor];
        [self viewerFocusChanged:notification];
    }
}

- (void)windowDidChangeBackingProperties:(NSNotification *)notification
{
    if (notification.object != self.view.window)
        return;

    [self updateBackingScale];
    NSSize pixelSize = [self viewPixelSize];
    _view.drawableSize = CGSizeMake(pixelSize.width, pixelSize.height);
    [self updateGuestCursor];
}

- (void)viewDidLayout {
    [super viewDidLayout];
    // Layout can run inside AppKit's cursor-tracking/display cycle. Coalesce
    // presentation changes onto the next turn rather than invalidating the
    // overlay while AppKit is processing that cycle.
    if (_cursorEnabled && _cursorBitmap && !_cursorGeometryUpdatePending) {
        _cursorGeometryUpdatePending = YES;
        __weak ViewController *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            ViewController *controller = weakSelf;
            if (!controller) return;
            controller->_cursorGeometryUpdatePending = NO;
            [controller updateGuestCursor];
        });
    }
    [_mouseLock updateBounds];

    if (_trackingArea) {
        [self.view removeTrackingArea: _trackingArea];
    }
    if (_cursorTrackingArea)
        [self.view removeTrackingArea:_cursorTrackingArea];

    _trackingArea = [[NSTrackingArea alloc] initWithRect:self.view.bounds
        options:(NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
                 NSTrackingActiveAlways /*| NSTrackingInVisibleRect*/)
        owner:self
        userInfo:nil];

    [self.view addTrackingArea:_trackingArea];
    // NSTrackingActiveAlways does not support cursorUpdate events.
    _cursorTrackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:(NSTrackingCursorUpdate | NSTrackingActiveInKeyWindow |
                 NSTrackingInVisibleRect)
        owner:self userInfo:nil];
    [self.view addTrackingArea:_cursorTrackingArea];
    
    NSSize pixelSize = [self viewPixelSize];
    _view.drawableSize = CGSizeMake(pixelSize.width, pixelSize.height);
    int width = (int)pixelSize.width;
    int height = (int)pixelSize.height;
    if (_resizeRequestsEnabled && !_programmaticResize &&
        ![self preservesFullScreenFrame] &&
        _scanout.enabled && !_scanout.redrawOnTimer &&
        (_scanout.width != width || _scanout.height != height)) {
        [_sock requestResize:width y:height];
    }
}


- (uint8_t)hidModifiersForEvent:(NSEvent *)event {
    uint8_t modifiers = 0;
    // Translate modifier flags
    if (event.modifierFlags & NSEventModifierFlagControl) {
        modifiers |= 0x01; // Left Control
    }
    if (event.modifierFlags & NSEventModifierFlagShift) {
        modifiers |= 0x02; // Left Shift
    }
    if (event.modifierFlags & NSEventModifierFlagOption) {
        modifiers |= 0x04; // Left Alt
    }
    if (event.modifierFlags & NSEventModifierFlagCommand) {
        modifiers |= 0x08; // Left Command
    }

    return modifiers;
}

- (void)flagsChanged:(NSEvent *)event {
    if (![self canForwardGuestInput]) return;
    // AppKit sends modifier-only presses/releases here, not through keyUp.
    // HID usage zero updates the modifier byte without changing held keys.
    uint8_t hostModifiers = [self hidModifiersForEvent:event];
    BOOL commandPressed = (hostModifiers & 0x08) && !(_hostHidModifiers & 0x08);
    BOOL commandReleased = !(hostModifiers & 0x08) && (_hostHidModifiers & 0x08);
    if (commandPressed) {
        _commandPending = [self useMacShortcuts];
        _commandUsed = NO;
    }
    if (hostModifiers & 0x07)
        _commandUsed = YES;
    if (commandReleased && _commandPending && !_commandUsed) {
        // A Command tap still opens Start. Defer it until release so a
        // translated shortcut never briefly presses the Windows key.
        [_sock sendKeyEventWithDown:0 hidcode:0 mods:(_hidModifiers | 0x08)];
    }
    if (commandReleased)
        _commandPending = NO;
    _hostHidModifiers = hostModifiers;
    _hidModifiers = [self guestModifiers];
    [_sock sendKeyEventWithDown:0 hidcode:0 mods:_hidModifiers];
}

- (uint8_t)guestModifiers {
    if (![self useMacShortcuts] || !(_hostHidModifiers & 0x08))
        return _hostHidModifiers;
    BOOL shortcutHeld = NO;
    BOOL otherKeyHeld = NO;
    for (NSUInteger hid = 1; hid < sizeof(_pressedKeys); hid++) {
        if (_pressedKeys[hid]) {
            if (_macShortcutKeys[hid]) shortcutHeld = YES;
            else otherKeyHeld = YES;
        }
    }
    if (shortcutHeld)
        return (_hostHidModifiers & ~0x08) | 0x01;
    if (otherKeyHeld)
        return _hostHidModifiers;
    return _hostHidModifiers & ~0x08;
}

- (void) send_event: (NSEvent *)event down: (bool) down {
    if (![self canForwardGuestInput]) return;
    uint16_t macKeyCode = event.keyCode;
    if (macKeyCode >= sizeof(macToHidKeyMap) / sizeof(macToHidKeyMap[0]))
        return;
    uint8_t hidKeyCode = macToHidKeyMap[macKeyCode];
    if (hidKeyCode == 0) {
        NSLog(@"Unmapped key: %d", macKeyCode);
        return;
    }
    if (_pressedKeys[hidKeyCode] == down)
        return;
    if (event.modifierFlags & NSEventModifierFlagCommand)
        _commandUsed = YES;
    _pressedKeys[hidKeyCode] = down;
    _macShortcutKeys[hidKeyCode] = down && [self useMacShortcuts] && [self isMacShortcut:event];
    _hostHidModifiers = [self hidModifiersForEvent:event];
    _hidModifiers = [self guestModifiers];
    [_sock sendKeyEventWithDown:down hidcode:hidKeyCode mods:_hidModifiers];
}

- (void) keyDown:(NSEvent *)event {
    // The guest implements repeat from the held HID state. In particular,
    // ignore repeats after focus returns until a fresh physical key-down.
    if (event.isARepeat)
        return;
    [self send_event: event down: true];
}

- (void) keyUp:(NSEvent *)event {
    [self send_event: event down: false];
}

- (void)mouseEntered:(NSEvent *)event {
    _mouseInside = true;
    [self updateGuestCursor];
}

- (void)cursorUpdate:(NSEvent *)event {
    _mouseInside = true;
    // AppKit may call this while updating tracking regions in its display
    // cycle. Changing overlay visibility or invalidating drawing here causes
    // a recursive display cycle. Guest updates and lock transitions own it.
    [self updateHostCursor];
}

- (void)mouseExited:(NSEvent *)event {
    if (_mouseLock.isLocked) return;
    [self restoreHostCursor];
}

- (BOOL)locationFromEvent:(NSEvent *)event point:(NSPoint *)point {
    NSPoint locationInWindow = [event locationInWindow];
    NSPoint locationInView = [self.view convertPoint:locationInWindow fromView:nil];
    if (_mouseLock.isLocked)
        locationInView = _mouseLock.locationInView;
    return [self convertViewPoint:locationInView toGuestPoint:point];
}

- (BOOL)convertViewPoint:(NSPoint)locationInView toGuestPoint:(NSPoint *)point {
    NSRect bounds = self.view.bounds;

    if (!NSPointInRect(locationInView, bounds))
        return NO;

    if (bounds.size.width <= 0 || bounds.size.height <= 0)
        return NO;

    CGFloat targetWidth = _scanout.enabled && _scanout.width > 0
        ? _scanout.width
        : _displaySurfaceActive && _displaySurfaceWidth > 0
        ? _displaySurfaceWidth
        : bounds.size.width * [self currentBackingScale];
    CGFloat targetHeight = _scanout.enabled && _scanout.height > 0
        ? _scanout.height
        : _displaySurfaceActive && _displaySurfaceHeight > 0
        ? _displaySurfaceHeight
        : bounds.size.height * [self currentBackingScale];

    locationInView.x = ((locationInView.x - bounds.origin.x) / bounds.size.width) * targetWidth;
    locationInView.y = (1.0 - ((locationInView.y - bounds.origin.y) / bounds.size.height)) * targetHeight;

    CGFloat maxX = targetWidth - 1;
    CGFloat maxY = targetHeight - 1;
    if (maxX < 0 || maxY < 0)
        return NO;
    locationInView.x = MIN(MAX(locationInView.x, 0), maxX);
    locationInView.y = MIN(MAX(locationInView.y, 0), maxY);

    *point = locationInView;
    return YES;
}

- (void)mouseMoved:(NSEvent *)event {
    if (![self canForwardGuestInput]) return;
    if (_relativeMouseActive) return; // Capture monitor already forwarded the delta.
    NSPoint locationInView;
    if (![self locationFromEvent:event point:&locationInView])
        return;
    [self sendMouseAtGuestPoint:locationInView];
}

- (void)mouseDragged:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)rightMouseDragged:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)mouseDown:(NSEvent *)event {
    [self activateInputResponder];
    if (![self canForwardGuestInput]) return;

    NSPoint location;
    if (![self locationFromEvent:event point:&location])
        return;
    _buttonPressed |= 1;
    [self sendMouseAtGuestPoint:location];
}

- (void)mouseUp:(NSEvent *)event {
    if (![self canForwardGuestInput]) return;
    NSPoint location;
    if (![self locationFromEvent:event point:&location])
        return;
    _buttonPressed &= ~1;
    [self sendMouseAtGuestPoint:location];
}

- (void)rightMouseDown:(NSEvent *)event {
    [self activateInputResponder];
    _contextMenuMouseDown = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
    if (_contextMenuMouseDown) {
        [_mouseLock unlock];
        [self releaseMouseButtons];
        [self releasePressedKeys];
        [NSMenu popUpContextMenu:[self viewerContextMenu] withEvent:event forView:self.view];
        return;
    }
    if (![self canForwardGuestInput]) return;

    NSPoint location;
    if (![self locationFromEvent:event point:&location])
        return;
    _buttonPressed |= 2;
    [self sendMouseAtGuestPoint:location];
}

- (void)rightMouseUp:(NSEvent *)event {
    if (_contextMenuMouseDown) {
        _contextMenuMouseDown = NO;
        return;
    }
    if (![self canForwardGuestInput]) return;
    NSPoint location;
    if (![self locationFromEvent:event point:&location])
        return;
    _buttonPressed &= ~2;
    [self sendMouseAtGuestPoint:location];
}

- (void)scrollWheel:(NSEvent *)event {
    if (![self canForwardGuestInput]) return;
    NSPoint location;
    if (![self locationFromEvent:event point:&location])
        return;

    BOOL precise = event.hasPreciseScrollingDeltas;
    if (precise != _lastScrollWasPrecise || (event.phase & NSEventPhaseBegan))
        _scrollRemainder = 0;
    _lastScrollWasPrecise = precise;

    double delta = event.scrollingDeltaY * SCROLL_UNITS_PER_DETENT;
    if (precise)
        delta /= TRACKPAD_POINTS_PER_DETENT;
    if (!isfinite(delta))
        return;

    // Keep fractional counts and accept momentum events without a threshold.
    double total = delta + _scrollRemainder;
    int counts = (int)fmax(-INT_MAX, fmin(INT_MAX, trunc(total)));
    _scrollRemainder = total - trunc(total);
    if (counts && _relativeMouseActive)
        [_sock sendRelativeMouseWithButton:_buttonPressed dx:0 dy:0 scroll:counts];
    else if (counts)
        [_sock sendScrollEventWithButton:_buttonPressed
                                      x:(int)location.x y:(int)location.y
                                  delta:counts];
}


@end
