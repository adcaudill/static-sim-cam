import CoreGraphics
import Foundation
import SSCRender

/// Renders a source exactly as the injected dylib will, so agents and humans
/// can preview (or golden-file test) the frame without a simulator.
public enum FrameRenderer {
    public static func renderPNG(source: Source, width: Int, height: Int, to path: String) throws {
        let config = CameraConfig(width: width, height: height, sources: ["back": source])
        let objcConfig = try SSCConfig(jsonData: config.encoded())
        let image = try SSCRenderer.copyImage(for: objcConfig.source(forPosition: "back"),
                                              width: width, height: height)
        try SSCRenderer.writePNG(image, toPath: path)
    }
}
