import Foundation
import SwiftUI
import UIKit
import Metal
import MetalKit
import CoreVideo

// MARK: - Viewport Transform & Coordinate Mapping

public struct ViewportTransform: Equatable, Sendable {
    public var zoomScale: CGFloat
    public var panOffset: CGSize
    public var viewSize: CGSize
    public var videoSize: CGSize

    public init(
        zoomScale: CGFloat = 1.0,
        panOffset: CGSize = .zero,
        viewSize: CGSize = CGSize(width: 1, height: 1),
        videoSize: CGSize = CGSize(width: 1920, height: 1080)
    ) {
        self.zoomScale = max(1.0, min(6.0, zoomScale))
        self.panOffset = panOffset
        self.viewSize = viewSize
        self.videoSize = videoSize
    }

    /// Computes the aspect-fit rectangle of `videoSize` inside `viewSize` (before zoom/pan).
    public func baseAspectFitRect() -> CGRect {
        let vw = max(1.0, viewSize.width)
        let vh = max(1.0, viewSize.height)
        let fw = max(1.0, videoSize.width)
        let fh = max(1.0, videoSize.height)

        let viewAspect = vw / vh
        let videoAspect = fw / fh

        let drawW: CGFloat
        let drawH: CGFloat
        if videoAspect > viewAspect {
            drawW = vw
            drawH = vw / videoAspect
        } else {
            drawH = vh
            drawW = vh * videoAspect
        }
        return CGRect(
            x: (vw - drawW) * 0.5,
            y: (vh - drawH) * 0.5,
            width: drawW,
            height: drawH
        )
    }

    /// Returns the effective video display rect in view coordinates after applying zoom around view center + pan.
    public func effectiveVideoRect() -> CGRect {
        let base = baseAspectFitRect()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        let centerX = viewSize.width * 0.5 + panOffset.width
        let centerY = viewSize.height * 0.5 + panOffset.height
        return CGRect(
            x: centerX - scaledW * 0.5,
            y: centerY - scaledH * 0.5,
            width: scaledW,
            height: scaledH
        )
    }

    /// Clamps pan offset so the zoomed content stays anchored inside the viewport.
    public mutating func clampPan() {
        zoomScale = max(1.0, min(6.0, zoomScale))
        if zoomScale <= 1.001 {
            zoomScale = 1.0
            panOffset = .zero
            return
        }
        let base = baseAspectFitRect()
        let maxPanX = max(0, (base.width * zoomScale - viewSize.width) * 0.5)
        let maxPanY = max(0, (base.height * zoomScale - viewSize.height) * 0.5)
        panOffset.width = max(-maxPanX, min(maxPanX, panOffset.width))
        panOffset.height = max(-maxPanY, min(maxPanY, panOffset.height))
    }

    /// Converts a view-space point into normalized `[0.0, 1.0] x [0.0, 1.0]` remote screen coordinates.
    public func normalizedRemotePoint(from viewPoint: CGPoint) -> CGPoint {
        let rect = effectiveVideoRect()
        guard rect.width > 0.5, rect.height > 0.5 else {
            return CGPoint(x: 0.5, y: 0.5)
        }
        let nx = (viewPoint.x - rect.minX) / rect.width
        let ny = (viewPoint.y - rect.minY) / rect.height
        return CGPoint(
            x: min(1.0, max(0.0, nx)),
            y: min(1.0, max(0.0, ny))
        )
    }

    /// Normalized NDC scale & translation for the Metal vertex shader.
    func metalScaleAndOffset() -> (scaleX: Float, scaleY: Float, offsetX: Float, offsetY: Float) {
        let rect = effectiveVideoRect()
        let vw = max(1.0, viewSize.width)
        let vh = max(1.0, viewSize.height)
        let sx = Float(rect.width / vw)
        let sy = Float(rect.height / vh)
        // Convert UIKit top-left center to Metal NDC (-1..1, +Y up)
        let ox = Float((rect.midX / vw) * 2.0 - 1.0)
        let oy = Float(1.0 - (rect.midY / vh) * 2.0)
        return (sx, sy, ox, oy)
    }
}

// MARK: - Inline Metal YCbCr (420v) -> RGB Shader

private let kQingKongMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct ViewportUniforms {
    float2 scale;
    float2 offset;
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VertexOut qkVertexMain(
    uint vertexID [[vertex_id]],
    constant ViewportUniforms& u [[buffer(0)]]
) {
    constexpr float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 texCoords[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    VertexOut out;
    float2 scaled = positions[vertexID] * u.scale + u.offset;
    out.position = float4(scaled, 0.0, 1.0);
    out.texCoord = texCoords[vertexID];
    return out;
}

fragment float4 qkFragmentYCbCr420v(
    VertexOut in [[stage_in]],
    texture2d<float, access::sample> yTex [[texture(0)]],
    texture2d<float, access::sample> cbcrTex [[texture(1)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float yRaw = yTex.sample(s, in.texCoord).r;
    float2 cbcrRaw = cbcrTex.sample(s, in.texCoord).rg;

    // ITU-R BT.709 Video Range (Y: 16..235, Cb/Cr: 16..240)
    float y = (yRaw - (16.0 / 255.0)) * (255.0 / 219.0);
    float cb = (cbcrRaw.x - (128.0 / 255.0)) * (255.0 / 224.0);
    float cr = (cbcrRaw.y - (128.0 / 255.0)) * (255.0 / 224.0);

    float r = y + 1.5748 * cr;
    float g = y - 0.187324 * cb - 0.468124 * cr;
    float b = y + 1.8556 * cb;

    return float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0);
}
"""

private struct MetalViewportUniforms {
    var scaleX: Float
    var scaleY: Float
    var offsetX: Float
    var offsetY: Float
}

// MARK: - Metal Frame Controller & Renderer

public final class MetalDisplayController: NSObject, MTKViewDelegate, @unchecked Sendable {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestPtsUs: UInt64 = 0
    private var hasNewFrame = false
    private var viewportTransform = ViewportTransform()

    private var fpsCounter = 0
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()
    public private(set) var currentRenderFps: Double = 0
    public private(set) var latestDecodeLatencyMs: Double = 0
    public private(set) var videoResolution: CGSize = CGSize(width: 1920, height: 1080)

    public var onMetricsUpdate: (@Sendable (_ renderFps: Double, _ decodeMs: Double, _ resolution: CGSize) -> Void)?

    public override init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        super.init()
        setupMetalPipeline()
    }

    private func setupMetalPipeline() {
        guard let device else { return }

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache

        guard let library = try? device.makeLibrary(source: kQingKongMetalShaderSource, options: nil),
              let vertexFn = library.makeFunction(name: "qkVertexMain"),
              let fragmentFn = library.makeFunction(name: "qkFragmentYCbCr420v") else {
            return
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
    }

    public func attach(to view: MTKView) {
        view.device = device
        view.delegate = self
        view.preferredFramesPerSecond = 120
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.framebufferOnly = true
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.03, green: 0.03, blue: 0.04, alpha: 1.0)
        if let layer = view.layer as? CAMetalLayer {
            layer.presentsWithTransaction = false
            layer.maximumDrawableCount = 3
        }
    }

    public func submitDecodedFrame(_ pixelBuffer: CVPixelBuffer, ptsUs: UInt64, decodeMs: Double) {
        let w = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let h = CGFloat(CVPixelBufferGetHeight(pixelBuffer))

        frameLock.lock()
        latestPixelBuffer = pixelBuffer
        latestPtsUs = ptsUs
        hasNewFrame = true
        latestDecodeLatencyMs = decodeMs
        if w > 0 && h > 0 {
            videoResolution = CGSize(width: w, height: h)
            viewportTransform.videoSize = videoResolution
        }
        frameLock.unlock()
    }

    public func updateViewport(viewSize: CGSize, zoomScale: CGFloat? = nil, panOffset: CGSize? = nil) {
        frameLock.lock()
        viewportTransform.viewSize = viewSize
        if let zoomScale { viewportTransform.zoomScale = zoomScale }
        if let panOffset { viewportTransform.panOffset = panOffset }
        viewportTransform.clampPan()
        frameLock.unlock()
    }

    public func currentTransformSnapshot() -> ViewportTransform {
        frameLock.lock()
        defer { frameLock.unlock() }
        return viewportTransform
    }

    public func resetZoom() {
        frameLock.lock()
        viewportTransform.zoomScale = 1.0
        viewportTransform.panOffset = .zero
        frameLock.unlock()
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        let boundsSize = view.bounds.size
        frameLock.lock()
        if boundsSize.width > 0 && boundsSize.height > 0 {
            viewportTransform.viewSize = boundsSize
            viewportTransform.clampPan()
        }
        frameLock.unlock()
    }

    public func draw(in view: MTKView) {
        guard let commandQueue,
              let pipelineState,
              let textureCache,
              let passDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return
        }

        frameLock.lock()
        let pixelBuffer = latestPixelBuffer
        let frameWasNew = hasNewFrame
        hasNewFrame = false
        let transform = viewportTransform
        let decMs = latestDecodeLatencyMs
        let res = videoResolution
        frameLock.unlock()

        if frameWasNew {
            fpsCounter += 1
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - fpsWindowStart
            if elapsed >= 0.5 {
                let fps = Double(fpsCounter) / elapsed
                currentRenderFps = fps
                fpsCounter = 0
                fpsWindowStart = now
                onMetricsUpdate?(fps, decMs, res)
            }
        }

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        if let pixelBuffer,
           CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 {
            let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

            var yCvTex: CVMetalTexture?
            var uvCvTex: CVMetalTexture?
            let yRc = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                .r8Unorm, yW, yH, 0, &yCvTex
            )
            let uvRc = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                .rg8Unorm, uvW, uvH, 1, &uvCvTex
            )

            if yRc == kCVReturnSuccess,
               uvRc == kCVReturnSuccess,
               let yCvTex,
               let uvCvTex,
               let yTex = CVMetalTextureGetTexture(yCvTex),
               let uvTex = CVMetalTextureGetTexture(uvCvTex) {
                let (sx, sy, ox, oy) = transform.metalScaleAndOffset()
                var uniforms = MetalViewportUniforms(scaleX: sx, scaleY: sy, offsetX: ox, offsetY: oy)
                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalViewportUniforms>.stride, index: 0)
                encoder.setFragmentTexture(yTex, index: 0)
                encoder.setFragmentTexture(uvTex, index: 1)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}

// MARK: - SwiftUI MetalViewportView

public struct MetalViewportView: UIViewRepresentable {
    public let controller: MetalDisplayController

    public init(controller: MetalDisplayController) {
        self.controller = controller
    }

    public func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView()
        controller.attach(to: mtkView)
        return mtkView
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        controller.updateViewport(viewSize: uiView.bounds.size)
    }
}
