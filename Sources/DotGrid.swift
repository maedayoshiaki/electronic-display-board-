import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

struct Cell: Equatable {
    let x: Int
    let y: Int
}

struct DotGrid: Codable, Equatable, Sendable {
    static let columns = 1...256
    static let rows = 1...128

    let width: Int
    let height: Int
    static let amber: UInt32 = 0xFFC052
    private(set) var pixels: [UInt32]

    init(width: Int, height: Int) {
        precondition(Self.columns.contains(width) && Self.rows.contains(height))
        self.width = width
        self.height = height
        pixels = Array(repeating: 0, count: width * height)
    }

    private enum CodingKeys: String, CodingKey { case width, height, pixels }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let width = try values.decode(Int.self, forKey: .width)
        let height = try values.decode(Int.self, forKey: .height)
        let pixels = try values.decode([UInt32].self, forKey: .pixels)
        guard Self.columns.contains(width), Self.rows.contains(height),
              pixels.count == width * height, pixels.allSatisfy({ $0 <= 0xFFFFFF }) else {
            throw BoardError.invalidGrid
        }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    subscript(x: Int, y: Int) -> UInt32 {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    mutating func draw(from start: Cell, to end: Cell, color: UInt32) {
        var x = start.x
        var y = start.y
        let dx = abs(end.x - x), dy = -abs(end.y - y)
        let stepX = x < end.x ? 1 : -1
        let stepY = y < end.y ? 1 : -1
        var error = dx + dy
        while true {
            self[x, y] = color
            if x == end.x && y == end.y { return }
            let twice = 2 * error
            if twice >= dy {
                error += dy
                x += stepX
            }
            if twice <= dx {
                error += dx
                y += stepY
            }
        }
    }

    mutating func place(_ stamp: DotGrid, at origin: Cell) {
        for y in 0..<stamp.height {
            for x in 0..<stamp.width where stamp[x, y] != 0 {
                let destinationX = x + origin.x
                let destinationY = y + origin.y
                if (0..<width).contains(destinationX), (0..<height).contains(destinationY) {
                    self[destinationX, destinationY] = stamp[x, y]
                }
            }
        }
    }

    func resized(width: Int, height: Int) -> DotGrid {
        var result = DotGrid(width: width, height: height)
        result.place(self, at: Cell(x: 0, y: 0))
        return result
    }

    func pngData() throws -> Data {
        let image = try cgImage()
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(
            output, UTType.png.identifier as CFString, 1, nil
        ) else { throw BoardError.invalidImage }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw BoardError.invalidImage }
        return output as Data
    }

    func cgImage() throws -> CGImage {
        var bytes = Data(capacity: pixels.count * 4)
        for pixel in pixels {
            bytes.append(UInt8(truncatingIfNeeded: pixel >> 16))
            bytes.append(UInt8(truncatingIfNeeded: pixel >> 8))
            bytes.append(UInt8(truncatingIfNeeded: pixel))
            bytes.append(255)
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
                    .union(.byteOrder32Big),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent
              ) else { throw BoardError.invalidImage }
        return image
    }

    static func imageAsset(from url: URL) throws -> DotGrid {
        try imageAsset(from: CGImageSourceCreateWithURL(url as CFURL, nil))
    }

    static func imageAsset(from data: Data) throws -> DotGrid {
        try imageAsset(from: CGImageSourceCreateWithData(data as CFData, nil))
    }

    private static func imageAsset(from source: CGImageSource?) throws -> DotGrid {
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.columns.upperBound * 2
        ] as CFDictionary) else { throw BoardError.invalidImage }
        let scale = min(
            1, CGFloat(Self.columns.upperBound) / CGFloat(image.width),
            CGFloat(Self.rows.upperBound) / CGFloat(image.height)
        )
        return try Self.image(
            image, width: max(1, Int((CGFloat(image.width) * scale).rounded())),
            height: max(1, Int((CGFloat(image.height) * scale).rounded()))
        )
    }

    static func image(
        _ image: CGImage, width: Int, height: Int,
        scalePercent: Int = 100, offsetX: Int = 0, offsetY: Int = 0
    ) throws -> DotGrid {
        let scale = min(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
            * CGFloat(scalePercent) / 100
        let imageWidth = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let imageHeight = max(1, Int((CGFloat(image.height) * scale).rounded()))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        try rgba.withUnsafeMutableBytes { buffer in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: width * 4, space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                          | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                throw BoardError.invalidImage
            }
            context.interpolationQuality = scale < 1 ? .high : .none
            let top = (height - imageHeight) / 2 + offsetY
            context.draw(image, in: CGRect(
                x: (width - imageWidth) / 2 + offsetX, y: height - top - imageHeight,
                width: imageWidth, height: imageHeight
            ))
        }
        var result = DotGrid(width: width, height: height)
        result.pixels = stride(from: 0, to: rgba.count, by: 4).map { index in
            UInt32(rgba[index]) << 16 | UInt32(rgba[index + 1]) << 8 | UInt32(rgba[index + 2])
        }
        return result
    }

    static func text(
        _ string: String, maxWidth: Int, maxHeight: Int, fontSize: Int, color: UInt32
    ) -> DotGrid? {
        let value = String(string.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
        guard !value.isEmpty else { return nil }
        let rows = value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)

        for size in stride(from: min(fontSize, maxHeight), through: 1, by: -1) {
            let font = NSFont(name: "HiraginoSans-W6", size: CGFloat(size))
                ?? NSFont.systemFont(ofSize: CGFloat(size), weight: .semibold)
            let lines = rows.map { row in
                CTLineCreateWithAttributedString(NSAttributedString(
                    string: String(row), attributes: [.font: font, .foregroundColor: NSColor.white]
                ))
            }
            let bounds = lines.map { CTLineGetBoundsWithOptions($0, .useGlyphPathBounds).integral }
            let visible = bounds.indices.filter { !bounds[$0].isEmpty }
            guard let last = visible.last else { return nil }
            let width = Int(visible.map { bounds[$0].width }.max() ?? 0)
            let rowHeight = ceil(font.ascender - font.descender + max(font.leading, 0))
            func baseline(_ index: Int) -> CGFloat { CGFloat(last - index) * rowHeight }
            let top = visible.map { baseline($0) + bounds[$0].maxY }.max() ?? 0
            let bottom = visible.map { baseline($0) + bounds[$0].minY }.min() ?? 0
            let height = Int(top - bottom)
            guard width > 0, height > 0, width <= maxWidth, height <= maxHeight else { continue }
            var gray = [UInt8](repeating: 0, count: width * height)
            let rendered = gray.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = grayContext(buffer, width: width, height: height) else { return false }
                context.setShouldSmoothFonts(false)
                for index in visible {
                    let box = bounds[index]
                    context.textPosition = CGPoint(
                        x: floor((CGFloat(width) - box.width) / 2) - box.minX,
                        y: baseline(index) - bottom
                    )
                    CTLineDraw(lines[index], context)
                }
                return true
            }
            guard rendered else { return nil }
            var result = DotGrid(width: width, height: height)
            result.pixels = gray.map { $0 >= 103 ? color : 0 }
            if result.pixels.contains(where: { $0 != 0 }) { return result }
        }
        return nil
    }

    static func experiment(width: Int = 64, height: Int = 64) -> DotGrid {
        var grid = DotGrid(width: width, height: height)
        if let text = text(
            "実験中", maxWidth: max(1, width - 8),
            maxHeight: max(1, height - 2), fontSize: 32, color: amber
        ) {
            grid.place(text, at: grid.center(for: text))
        }
        return grid
    }

    func center(for stamp: DotGrid) -> Cell {
        Cell(x: (width - stamp.width) / 2, y: (height - stamp.height) / 2)
    }

    private static func grayContext(
        _ buffer: UnsafeMutableRawBufferPointer, width: Int, height: Int
    ) -> CGContext? {
        CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
    }
}

enum BoardError: LocalizedError {
    case invalidGrid
    case invalidImage

    var errorDescription: String? {
        switch self {
        case .invalidGrid: "グリッドのサイズまたはドットデータが正しくありません。"
        case .invalidImage: "画像を読み込み、または書き出せませんでした。"
        }
    }
}
