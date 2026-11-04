#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <assert.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device);
        size_t pitch = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, 16);
        NSDictionary *properties = @{
            (id)kIOSurfaceWidth: @4, (id)kIOSurfaceHeight: @4,
            (id)kIOSurfaceBytesPerElement: @4,
            (id)kIOSurfaceBytesPerRow: @(pitch),
            (id)kIOSurfaceAllocSize: @(pitch * 4),
            (id)kIOSurfacePixelFormat: @(0x42475241u)
        };
        IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
        assert(surface && IOSurfaceLock(surface, 0, NULL) == kIOReturnSuccess);
        for (size_t y = 0; y < 4; ++y) {
            uint32_t *row = (uint32_t *)((uint8_t *)IOSurfaceGetBaseAddress(surface) + y * pitch);
            for (size_t x = 0; x < 4; ++x)
                row[x] = x < 2 && y < 2 ? 0xffff0000u : 0xff0000ffu;
        }
        assert(IOSurfaceUnlock(surface, 0, NULL) == kIOReturnSuccess);

        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
            width:2 height:2 mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> cropped = [device newTextureWithDescriptor:descriptor
            iosurface:surface plane:0];
        assert(cropped && cropped.width == 2 && cropped.height == 2);

        NSError *error = nil;
        NSString *source = [NSString stringWithContentsOfFile:
            [NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:&error];
        assert(source && !error);
        source = [source stringByReplacingOccurrencesOfString:@"#import \"ShaderTypes.h\""
            withString:@""];
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
        assert(library && !error);
        MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
        pipeline.vertexFunction = [library newFunctionWithName:@"vertex_main"];
        pipeline.fragmentFunction = [library newFunctionWithName:@"fragment_main"];
        pipeline.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
        assert(state && !error);

        descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
            width:8 height:8 mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> output = [device newTextureWithDescriptor:descriptor];
        assert(output);
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = output;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> command = [queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:state];
        [encoder setFragmentTexture:cropped atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        assert(command.status == MTLCommandBufferStatusCompleted && !command.error);
        uint32_t pixels[64] = {};
        [output getBytes:pixels bytesPerRow:32 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
        for (size_t i = 0; i < 64; ++i) assert(pixels[i] == 0xffff0000u);
        CFRelease(surface);
        puts("PASS: native IOSurface crop preserves stride and scales through the existing viewer shader");
    }
    return 0;
}
