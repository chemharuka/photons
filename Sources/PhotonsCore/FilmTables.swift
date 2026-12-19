import Compression
import Foundation
import Metal

/// A render graph only needs its current stock. Slider changes reuse the texture.
/// The baked grid format is defined in scripts/generate-film-tables.py.
final class FilmTables {
    private static let edge = 97
    private typealias Pixel = SIMD4<UInt16>
    private var current: (stock: FilmStock, texture: MTLTexture)?
    var cachedTexture: MTLTexture? { current?.texture }

    func texture(for stock: FilmStock, device: MTLDevice) throws -> MTLTexture {
        if let current, current.stock == stock, current.texture.device === device {
            return current.texture
        }
        guard let url = Bundle.module.url(forResource: stock.rawValue, withExtension: "film",
                                          subdirectory: "FilmData") else {
            throw RenderError.executeFailed("Missing FilmLab grid for \(stock.rawValue)")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let n = Self.edge
        let pixels = try Self.unpack(data, stock: stock)
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Unorm
        desc.width = n
        desc.height = n
        desc.depth = n
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("FilmLab \(stock.rawValue)")
        }
        texture.label = "FilmLab \(stock.rawValue)"
        let rowBytes = n * MemoryLayout<Pixel>.stride
        pixels.withUnsafeBytes { bytes in
            // The grid is ordered [r][g][b]. Metal reads it at (b, g, r).
            texture.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: rowBytes, bytesPerImage: n * rowBytes)
        }
        current = (stock, texture)
        return texture
    }

    private static func unpack(_ data: Data, stock: FilmStock) throws -> [Pixel] {
        let badGrid = RenderError.executeFailed("Invalid FilmLab grid for \(stock.rawValue)")
        let magic = "FL01".utf8
        guard data.count > magic.count, data.starts(with: magic) else { throw badGrid }
        let count = edge * edge * edge
        // One extra element makes a too-long DEFLATE result detectable.
        var pixels = [Pixel](repeating: .zero, count: count + 1)
        let size = pixels.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                compression_decode_buffer(
                    output.bindMemory(to: UInt8.self).baseAddress!, output.count,
                    input.bindMemory(to: UInt8.self).baseAddress! + magic.count,
                    input.count - magic.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard size == count * MemoryLayout<Pixel>.stride else { throw badGrid }
        // Integrate first differences on the three axes. Every line starts
        // with an absolute value. Overflow is intentional in both directions.
        for step in [1, edge, edge * edge] {
            let block = step * edge
            for base in stride(from: 0, to: count, by: block) {
                for i in (base + step)..<(base + block) {
                    pixels[i] = pixels[i] &+ pixels[i - step]
                }
            }
        }
        return pixels
    }
}
