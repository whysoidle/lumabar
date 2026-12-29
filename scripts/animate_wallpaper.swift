import Foundation
import Metal
import CoreGraphics
import ImageIO
import AVFoundation
import CoreVideo

// Seamless 16s QHD (2560x1440 @ 30fps) Metal Live Wallpaper Generator
// Tailored for Chureito Pagoda + Mt. Fuji + Sakura at Dusk

let metalSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    uint width;
    uint height;
    float phase; // [0, 1) exact periodic loop phase
};

constant float TWO_PI = 6.28318530718;

// Periodic 2D hash & value noise (tileable on integer period P)
float hash21(float2 p) {
    p = fract(p * float2(234.34, 435.345));
    p += dot(p, p + 34.23);
    return fract(p.x * p.y);
}

float periodicNoise(float2 p, float2 period) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);

    float2 i00 = fmod(i, period);
    if (i00.x < 0.0) i00.x += period.x;
    if (i00.y < 0.0) i00.y += period.y;

    float2 i10 = fmod(i00 + float2(1.0, 0.0), period);
    float2 i01 = fmod(i00 + float2(0.0, 1.0), period);
    float2 i11 = fmod(i00 + float2(1.0, 1.0), period);

    float a = hash21(i00);
    float b = hash21(i10);
    float c = hash21(i01);
    float d = hash21(i11);
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float periodicFbm(float2 p, float2 period) {
    float v = 0.0;
    float amp = 0.52;
    float2 freq = float2(1.0);
    for (int i = 0; i < 4; i++) {
        v += amp * periodicNoise(p * freq, period * freq);
        freq *= 2.0;
        amp *= 0.5;
    }
    return v;
}

// Delicate sakura petal SDF (notched oval/teardrop)
float sakuraPetalSDF(float2 p, float2 size, float flipScale) {
    // Foreshorten horizontally as petal tumbles in 3D
    float2 q = float2(p.x / max(size.x * flipScale, 0.0004), p.y / size.y);
    // Slight organic curve
    q.x += 0.14 * q.y * q.y;
    // Taper bottom, subtle notch at top
    float taper = mix(0.68, 1.12, smoothstep(-1.0, 0.7, q.y));
    q.x /= taper;
    float d = length(q) - 1.0;
    // Classic cherry blossom notch at tip (y > 0.55)
    float notch = exp(-pow(q.x * 5.2, 2.0)) * smoothstep(0.45, 1.05, q.y) * 0.28;
    return d + notch;
}

kernel void renderFrame(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write>  dstTex [[texture(1)]],
    constant Uniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.width || gid.y >= u.height) return;

    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 res = float2(float(u.width), float(u.height));
    float2 uv = (float2(gid) + 0.5) / res;
    float aspect = res.x / res.y;
    float ph = u.phase; // [0, 1)
    float ang = ph * TWO_PI;

    // Sample unperturbed base image for clean masking
    float3 baseOrig = srcTex.sample(linSamp, uv).rgb;
    float baseLuma = dot(baseOrig, float3(0.299, 0.587, 0.114));

    // ---- 1. Subtle Foreground Sakura Wind Breeze ----
    // Mask: lower canopy + bright pink/white blossom pixels (keeps dark pagoda & Mt Fuji rock-steady!)
    float sakuraZoneY = smoothstep(0.58, 0.78, uv.y);
    // Protect pagoda upper/mid core (x in 0.47..0.72, y < 0.80)
    float pagodaCore = (1.0 - smoothstep(0.44, 0.50, uv.x) * (1.0 - smoothstep(0.70, 0.76, uv.x)) * (1.0 - smoothstep(0.74, 0.84, uv.y)));
    float blossomBright = smoothstep(0.16, 0.34, baseLuma);
    float windMask = sakuraZoneY * pagodaCore * blossomBright;

    // Silky multi-harmonic periodic wave (100% seamless at ph=0 & ph=1)
    float w1 = sin(ang * 1.0 + uv.x * 9.5 + uv.y * 5.0);
    float w2 = sin(ang * 2.0 - uv.x * 16.0 + uv.y * 11.0) * 0.45;
    float w3 = cos(ang * 3.0 + uv.x * 24.0 - uv.y * 8.0) * 0.2;
    float2 breezeDisp = float2((w1 + w2 + w3) * 0.00072, (w1 * 0.5 - w2 * 0.4) * 0.00052) * windMask;

    float3 col = srcTex.sample(linSamp, clamp(uv + breezeDisp, 0.0, 1.0)).rgb;

    // ---- 2. Drifting Twilight Clouds (behind pagoda spire & roofs!) ----
    // Approximate sky horizon line across image (Fuji peak at x~0.23 y~0.47, right ridge rises to y~0.44)
    float fujiBump = exp(-pow((uv.x - 0.23) / 0.14, 2.0)) * 0.11;
    float rightHill = smoothstep(0.72, 1.02, uv.x) * 0.16;
    float horizonY = 0.57 - fujiBump - rightHill;

    float inSky = 1.0 - smoothstep(horizonY - 0.07, horizonY + 0.02, uv.y);
    // Pagoda silhouette is dark (luma < 0.17), sky is brighter -> clouds naturally stay BEHIND pagoda!
    float behindPagoda = smoothstep(0.12, 0.23, baseLuma);
    float skyMask = inSky * behindPagoda;

    if (skyMask > 0.002) {
        // Tileable drift: shift by exactly 1 period over ph in [0,1)
        float2 period1 = float2(6.0, 4.0);
        float2 cloudUV1 = float2(uv.x * 3.6 - ph * 1.0, uv.y * 2.4 + 0.15 * sin(ang));
        float n1 = periodicFbm(cloudUV1, period1);

        float2 period2 = float2(8.0, 6.0);
        float2 cloudUV2 = float2(uv.x * 5.5 - ph * 2.0, uv.y * 3.6 - 0.10 * cos(ang));
        float n2 = periodicFbm(cloudUV2, period2);

        float cloudWisp = smoothstep(0.46, 0.80, n1 * 0.65 + n2 * 0.35);
        // Warm sunset tint on right, cool plum-violet on left
        float rightWarmth = smoothstep(0.25, 0.92, uv.x);
        float3 cloudTint = mix(float3(0.40, 0.24, 0.36), float3(1.0, 0.66, 0.56), rightWarmth);
        float altitudeFade = smoothstep(0.0, 0.24, uv.y) * (1.0 - smoothstep(0.42, 0.58, uv.y));
        col += cloudTint * cloudWisp * skyMask * altitudeFade * 0.095;
    }

    // ---- 3. Soft Drifting Mist on Right Hillside ----
    float2 mistCenter = float2(0.89, 0.63);
    float mistDist = length((uv - mistCenter) * float2(1.0, 0.72));
    float mistEnv = exp(-mistDist * mistDist * 26.0);
    if (mistEnv > 0.005) {
        float2 mp = float2(4.0, 4.0);
        float mNoise = periodicFbm(float2(uv.x * 5.0 - ph * 1.0, uv.y * 5.0 + ph * 1.0), mp);
        float3 mistCol = float3(0.95, 0.55, 0.44);
        col += mistCol * smoothstep(0.38, 0.78, mNoise) * mistEnv * 0.085;
    }

    // ---- 4. Subtle Sunset Glow Breathing & Red Lantern Flicker ----
    // Right horizon warm dusk glow breath (1 gentle cycle)
    float sunsetDist = length((uv - float2(0.98, 0.43)) * float2(0.75, 1.0));
    float sunsetGlow = exp(-sunsetDist * sunsetDist * 3.8) * behindPagoda;
    float breath = 0.5 + 0.5 * sin(ang);
    col += float3(1.0, 0.58, 0.42) * sunsetGlow * (breath * 0.042);

    // Warm red lantern #1 (right railing, x=0.803, y=0.885)
    float flicker1 = 0.5 + 0.30 * sin(ang * 2.0 + 0.4) + 0.14 * sin(ang * 5.0 + 1.9) + 0.06 * sin(ang * 9.0);
    float dL1 = length((uv - float2(0.803, 0.885)) * float2(aspect, 1.0));
    col += float3(1.0, 0.24, 0.14) * exp(-dL1 * dL1 * 520.0) * (0.14 + 0.18 * flicker1);
    col += float3(1.0, 0.48, 0.28) * exp(-dL1 * dL1 * 65.0)  * (0.04 + 0.04 * flicker1);

    // Warm red lantern #2 (bottom-left sakura, x=0.158, y=0.958)
    float flicker2 = 0.5 + 0.28 * cos(ang * 2.0 + 1.1) + 0.15 * sin(ang * 4.0 + 2.6) + 0.07 * cos(ang * 7.0);
    float dL2 = length((uv - float2(0.158, 0.958)) * float2(aspect, 1.0));
    col += float3(1.0, 0.26, 0.15) * exp(-dL2 * dL2 * 450.0) * (0.12 + 0.16 * flicker2);
    col += float3(1.0, 0.46, 0.26) * exp(-dL2 * dL2 * 60.0)  * (0.03 + 0.04 * flicker2);

    // ---- 5. Distant Valley City Lights Shimmer (Fujiyoshida below Mt. Fuji) ----
    if (uv.x < 0.42 && uv.y > 0.62 && uv.y < 0.77 && baseLuma > 0.28) {
        float2 cell = floor(uv * float2(340.0, 190.0));
        float h = hash21(cell);
        if (h > 0.78) {
            float tw = 0.5 + 0.5 * sin(ang * (2.0 + floor(h * 4.0)) + h * 40.0);
            float valleyFade = smoothstep(0.62, 0.66, uv.y) * (1.0 - smoothstep(0.72, 0.77, uv.y)) * (1.0 - smoothstep(0.36, 0.42, uv.x));
            col += float3(1.0, 0.82, 0.68) * tw * valleyFade * 0.16 * smoothstep(0.28, 0.52, baseLuma);
        }
    }

    dstTex.write(float4(clamp(col, 0.0, 1.0), 1.0), gid);
}
"""

struct Uniforms {
    var width: UInt32
    var height: UInt32
    var phase: Float
}

func loadTexture(device: MTLDevice, path: String, targetW: Int, targetH: Int) throws -> MTLTexture {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        throw NSError(domain: "Animate", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to load source image"])
    }

    // High-quality Lanczos/bicubic downsample into RGBA8 sRGB-linear buffer at exact target resolution
    let bytesPerRow = targetW * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * targetH)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixels,
        width: targetW,
        height: targetH,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "Animate", code: 2, userInfo: [NSLocalizedDescriptionKey: "CGContext init failed"])
    }
    ctx.interpolationQuality = .high
    ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm,
        width: targetW,
        height: targetH,
        mipmapped: false
    )
    desc.usage = [.shaderRead]
    guard let tex = device.makeTexture(descriptor: desc) else {
        throw NSError(domain: "Animate", code: 3, userInfo: [NSLocalizedDescriptionKey: "MTLTexture init failed"])
    }
    tex.replace(
        region: MTLRegionMake2D(0, 0, targetW, targetH),
        mipmapLevel: 0,
        withBytes: pixels,
        bytesPerRow: bytesPerRow
    )
    return tex
}

func savePreviewJPEG(bgraPixels: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, path: String) {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let provider = CGDataProvider(data: Data(bytes: bgraPixels, count: bytesPerRow * height) as CFData),
          let cgImg = CGImage(
              width: width,
              height: height,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: bytesPerRow,
              space: colorSpace,
              bitmapInfo: bitmapInfo,
              provider: provider,
              decode: nil,
              shouldInterpolate: true,
              intent: .defaultIntent
          ) else { return }

    let outURL = URL(fileURLWithPath: path)
    if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "public.jpeg" as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, cgImg, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
}

func main() throws {
    let args = CommandLine.arguments
    guard args.count >= 3 else {
        print("Usage: animate_wallpaper <input.jpg> <output.mp4> [preview_dir]")
        exit(1)
    }
    let inputPath = args[1]
    let outputPath = args[2]
    let previewDir = args.count >= 4 ? args[3] : nil

    let width = 2560
    let height = 1440
    let fps: Int32 = 30
    let durationSec = 16
    let totalFrames = Int(fps) * durationSec // 480 frames

    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue() else {
        throw NSError(domain: "Animate", code: 10, userInfo: [NSLocalizedDescriptionKey: "Metal device unavailable"])
    }

    let library = try device.makeLibrary(source: metalSource, options: nil)
    guard let fn = library.makeFunction(name: "renderFrame") else {
        throw NSError(domain: "Animate", code: 11, userInfo: [NSLocalizedDescriptionKey: "Kernel not found"])
    }
    let pipeline = try device.makeComputePipelineState(function: fn)

    print("Loading & downsampling 8K source to \(width)x\(height)...")
    let srcTex = try loadTexture(device: device, path: inputPath, targetW: width, targetH: height)

    let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm,
        width: width,
        height: height,
        mipmapped: false
    )
    dstDesc.usage = [.shaderWrite]
    dstDesc.storageMode = .shared
    guard let dstTex = device.makeTexture(descriptor: dstDesc) else {
        throw NSError(domain: "Animate", code: 12, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate dstTex"])
    }

    let outURL = URL(fileURLWithPath: outputPath)
    try? FileManager.default.removeItem(at: outURL)

    let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: 16_000_000,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoMaxKeyFrameIntervalKey: 30,
        ]
    ]
    let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    writerInput.expectsMediaDataInRealTime = false

    let pbAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: writerInput,
        sourcePixelBufferAttributes: pbAttrs
    )

    guard writer.canAdd(writerInput) else {
        throw NSError(domain: "Animate", code: 13, userInfo: [NSLocalizedDescriptionKey: "Cannot add AVAssetWriterInput"])
    }
    writer.add(writerInput)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)

    guard let pool = adaptor.pixelBufferPool else {
        throw NSError(domain: "Animate", code: 14, userInfo: [NSLocalizedDescriptionKey: "PixelBufferPool unavailable"])
    }

    let tgW = pipeline.threadExecutionWidth
    let tgH = max(1, pipeline.maxTotalThreadsPerThreadgroup / tgW)
    let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
    let threadsPerGrid = MTLSize(width: width, height: height, depth: 1)

    let t0 = Date()
    print("Rendering \(totalFrames) frames (\(durationSec)s @ \(fps)fps) on \(device.name)...")

    for frameIdx in 0..<totalFrames {
        while !writerInput.isReadyForMoreMediaData {
            usleep(1000)
        }

        var uniforms = Uniforms(
            width: UInt32(width),
            height: UInt32(height),
            phase: Float(frameIdx) / Float(totalFrames)
        )

        autoreleasepool {
            guard let cmdBuf = queue.makeCommandBuffer(),
                  let enc = cmdBuf.makeComputeCommandEncoder() else { return }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(srcTex, index: 0)
            enc.setTexture(dstTex, index: 1)
            enc.setBytes(&uniforms, length: MemoryLayout<Uniforms>.size, index: 0)
            enc.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
            enc.endEncoding()
            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()

            var pbOpt: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
            guard let pb = pbOpt else { return }

            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                dstTex.getBytes(
                    base,
                    bytesPerRow: bpr,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0
                )
                if let pdir = previewDir, (frameIdx == 0 || frameIdx == 240 || frameIdx == totalFrames - 1) {
                    let fname = String(format: "%@/preview_%03d.jpg", pdir, frameIdx)
                    savePreviewJPEG(bgraPixels: base, width: width, height: height, bytesPerRow: bpr, path: fname)
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
            adaptor.append(pb, withPresentationTime: pts)
        }

        if (frameIdx + 1) % 120 == 0 {
            print("  \(frameIdx + 1)/\(totalFrames) frames...")
        }
    }

    writerInput.markAsFinished()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting {
        sem.signal()
    }
    sem.wait()

    if writer.status != .completed {
        throw writer.error ?? NSError(domain: "Animate", code: 15, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter failed"])
    }

    let elapsed = Date().timeIntervalSince(t0)
    let sizeBytes = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? Int64) ?? 0
    let sizeMB = Double(sizeBytes) / (1024.0 * 1024.0)
    print(String(format: "Done in %.1fs -> %@ (%.1f MB)", elapsed, outputPath, sizeMB))
}

do {
    try main()
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
