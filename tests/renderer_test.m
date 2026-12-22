// Exercise actual AppKit invalidation and native Metal drawing without a VM.
#import "../ScorpiViewer/Renderer.h"
#include <assert.h>

static NSString *shaderSource;

@interface Renderer (TestSetup)
- (void)setupPipeline;
- (void)_updateTexture;
@end

@interface CountingRenderer : Renderer
@property NSUInteger presentations;
@property NSUInteger uploads;
@end

@implementation CountingRenderer
- (void)setupPipeline {
    id<MTLDevice> device = [self valueForKey:@"device"];
    MTKView *view = [self valueForKey:@"view"];
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:shaderSource options:nil error:&error];
    assert(library && !error);
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"vertex_main"];
    desc.fragmentFunction = [library newFunctionWithName:@"fragment_main"];
    desc.colorAttachments[0].pixelFormat = view.colorPixelFormat;
    id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    assert(pipeline && !error);
    [self setValue:pipeline forKey:@"pipelineState"];
    desc.fragmentFunction = [library newFunctionWithName:@"fragment_linear"];
    pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    assert(pipeline && !error);
    [self setValue:pipeline forKey:@"linearPipelineState"];
}
- (void)_updateTexture {
    ++_uploads;
    [super _updateTexture];
}
- (void)drawInMTKView:(MTKView *)view {
    BOOL drawable = view.currentRenderPassDescriptor != nil;
    [super drawInMTKView:view];
    if (drawable) ++_presentations;
}
@end

static void Pump(NSTimeInterval seconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (end.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]
                inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
            [NSApp updateWindows];
        }
    }
}

static void AssertIdle(CountingRenderer *renderer) {
    Pump(0.15); // Finish pending invalidations before checking idle time.
    NSUInteger before = renderer.presentations;
    Pump(0.25);
    assert(renderer.presentations == before);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        shaderSource = [NSString stringWithContentsOfFile:@(argv[1])
            encoding:NSUTF8StringEncoding error:nil];
        assert(shaderSource);
        shaderSource = [shaderSource stringByReplacingOccurrencesOfString:
            @"#import \"ShaderTypes.h\"" withString:@""];
        [NSApplication sharedApplication];
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device);
        MTKView *view = [[MTKView alloc] initWithFrame:NSMakeRect(0, 0, 96, 64) device:device];
        CountingRenderer *renderer = [[CountingRenderer alloc] initWithMetalKitView:view];
        NSWindow *window = [[NSWindow alloc] initWithContentRect:view.frame
            styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.contentView = view;
        [window orderFront:nil];
        assert(view.paused && view.enableSetNeedsDisplay);
        AssertIdle(renderer);

        IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
            (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
            (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA')});
        assert(surface);
        IOSurfaceLock(surface, 0, NULL);
        memset(IOSurfaceGetBaseAddress(surface), 0xff, IOSurfaceGetAllocSize(surface));
        IOSurfaceUnlock(surface, 0, NULL);
        NSUInteger before = renderer.presentations;
        for (unsigned i = 0; i < 32; ++i)
            [renderer updateDisplaySurfaceWithID:IOSurfaceGetID(surface) width:16 height:16 format:87];
        Pump(0.15);
        assert(renderer.presentations == before + 1); // Burst and repeated IDs coalesce.
        AssertIdle(renderer);

        before = renderer.presentations;
        [renderer updateTexture]; // IOSurface compatibility update must do nothing.
        Pump(0.15);
        assert(renderer.presentations == before);
        [renderer updateDisplaySurfaceWithID:IOSurfaceGetID(surface) width:16 height:16 format:87];
        Pump(0.15);
        assert(renderer.presentations == before + 1); // Same ID remains a new frame.

        before = renderer.presentations;
        [view setNeedsDisplay:YES]; // Exposure must repaint existing contents.
        Pump(0.15);
        assert(renderer.presentations == before + 1);
        before = renderer.presentations;
        view.drawableSize = CGSizeMake(80, 48);
        Pump(0.15);
        assert(renderer.presentations > before);
        AssertIdle(renderer);

        uint32_t pixels[16 * 16] = {0};
        struct Scanout scanout = {.width = 16, .height = 16, .stride = 64,
            .base_ptr = pixels, .size = sizeof(pixels), .enabled = true};
        [renderer updateScanout:scanout];
        Pump(0.15);
        assert(view.paused && view.enableSetNeedsDisplay);
        before = renderer.presentations;
        NSUInteger uploads = renderer.uploads;
        for (unsigned i = 0; i < 32; ++i) {
            pixels[0] = i;
            [renderer updateTexture];
        }
        assert(renderer.uploads == uploads); // Upload waits for the coalesced draw.
        Pump(0.15);
        assert(renderer.presentations == before + 1 && renderer.uploads == uploads + 1);
        uint32_t pixel = 0;
        id<MTLTexture> texture = [renderer valueForKey:@"texture"];
        [texture getBytes:&pixel bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
        assert(pixel == 31); // Latest contents, not an earlier notification.
        AssertIdle(renderer);

        scanout.redrawOnTimer = true;
        [renderer updateScanout:scanout];
        assert(!view.paused && !view.enableSetNeedsDisplay);
        before = renderer.presentations;
        Pump(0.2);
        assert(renderer.presentations >= before + 3); // Legacy timer still animates.
        [renderer updateDisplaySurfaceWithID:IOSurfaceGetID(surface) width:16 height:16 format:87];
        assert(view.paused && view.enableSetNeedsDisplay);
        AssertIdle(renderer);
        [renderer clearDisplaySurface];
        AssertIdle(renderer);
        [renderer updateScanout:scanout];
        [renderer stop];
        assert(view.paused && view.enableSetNeedsDisplay);
        AssertIdle(renderer);
        assert([renderer valueForKey:@"texture"] == nil);

        // Half-float swap-chain surfaces retain all channels when imported.
        IOSurfaceRef halfSurface = IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
            (id)kIOSurfaceBytesPerElement: @8, (id)kIOSurfaceBytesPerRow: @128,
            (id)kIOSurfacePixelFormat: @((uint32_t)'RGhA')});
        assert(halfSurface);
        const uint16_t halfPixel[] = {0x4000, 0x3800, 0x3400, 0x3c00}; // 2, .5, .25, 1.
        IOSurfaceLock(halfSurface, 0, NULL);
        for (unsigned y = 0; y < 16; ++y)
            for (unsigned x = 0; x < 16; ++x)
                memcpy((uint8_t *)IOSurfaceGetBaseAddress(halfSurface) +
                    y * IOSurfaceGetBytesPerRow(halfSurface) + x * sizeof(halfPixel),
                    halfPixel, sizeof(halfPixel));
        IOSurfaceUnlock(halfSurface, 0, NULL);
        before = renderer.presentations;
        [renderer updateDisplaySurfaceWithID:IOSurfaceGetID(halfSurface) width:16 height:16 format:10];
        texture = [renderer valueForKey:@"texture"];
        assert(texture && texture.pixelFormat == MTLPixelFormatRGBA16Float);
        uint16_t halfReadback[4] = {0};
        [texture getBytes:halfReadback bytesPerRow:sizeof(halfReadback)
            fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
        assert(memcmp(halfPixel, halfReadback, sizeof(halfPixel)) == 0);

        // FP16 surfaces hold linear scRGB; the 8-bit drawable must receive
        // sRGB-encoded values, saturated: (2, .5, .25) -> (255, 188, 137).
        MTLTextureDescriptor *targetDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:view.colorPixelFormat width:16 height:16 mipmapped:NO];
        targetDesc.usage = MTLTextureUsageRenderTarget;
        targetDesc.storageMode = MTLStorageModeShared;
        id<MTLTexture> target = [device newTextureWithDescriptor:targetDesc];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:[renderer valueForKey:@"linearPipelineState"]];
        [encoder setFragmentTexture:texture atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        uint8_t encoded[4] = {0};
        [target getBytes:encoded bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(8, 8, 1, 1) mipmapLevel:0];
        assert(view.colorPixelFormat == MTLPixelFormatBGRA8Unorm);
        assert(encoded[2] == 255 && abs(encoded[1] - 188) <= 1 &&
               abs(encoded[0] - 137) <= 1 && encoded[3] == 255);
        Pump(0.15);
        assert(renderer.presentations == before + 1);
        AssertIdle(renderer);
        [renderer stop];
        CFRelease(halfSurface);

        view.delegate = nil;
        [window close];
        CFRelease(surface);
        puts("renderer redraw test: PASS (idle, coalescing, repeated surfaces, resize, scanout and timer transitions, FP16 sRGB encoding)");
    }
}
