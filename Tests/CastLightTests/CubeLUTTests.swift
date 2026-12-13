import Testing
import Metal
@testable import CastLight

struct CubeLUTTests {
    @Test func parsesValidCubeAndNormalizesDomain() throws {
        let cube = """
        TITLE "Test LUT"
        LUT_3D_SIZE 2
        DOMAIN_MIN 0.0 0.0 0.0
        DOMAIN_MAX 2.0 2.0 2.0
        0.0 0.0 0.0
        2.0 0.0 0.0
        0.0 2.0 0.0
        2.0 2.0 0.0
        0.0 0.0 2.0
        2.0 0.0 2.0
        0.0 2.0 2.0
        2.0 2.0 2.0
        """
        let parsed = try #require(CubeLUT.parseCube(text: cube))
        #expect(parsed.size == 2)
        #expect(parsed.data.count == 8 * 4)
        // Last entry (1,1,1) normalized from 2.0 -> 1.0
        #expect(abs(parsed.data[7 * 4 + 0] - 1.0) < 1e-4)
        #expect(abs(parsed.data[7 * 4 + 1] - 1.0) < 1e-4)
        #expect(abs(parsed.data[7 * 4 + 2] - 1.0) < 1e-4)
    }

    @Test func builtInPresetsCreate3DTextures() throws {
        let dev = try #require(MTLCreateSystemDefaultDevice())
        for preset in [LUTPreset.viceWarmth, .filmicContrast, .vividHDR, .deepOLED] {
            let tex = try #require(CubeLUT.loadTexture(preset: preset, customPath: "", device: dev))
            #expect(tex.textureType == .type3D)
            #expect(tex.width == 33 && tex.height == 33 && tex.depth == 33)
        }
    }
}
