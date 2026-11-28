import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct AnimationFrame: Codable, Equatable, Sendable {
    var grid: DotGrid
    var milliseconds: Int = 500
    private(set) var image: FrameImage?

    init(grid: DotGrid, milliseconds: Int = 500) {
        self.grid = grid
        self.milliseconds = milliseconds
    }

    mutating func placeImage(_ source: DotGrid) throws {
        let placed = FrameImage(source: source)
        grid = try placed.render(width: grid.width, height: grid.height)
        image = placed
    }

    mutating func adjustImage(_ placement: ImagePlacement) throws {
        guard var image else { return }
        image.placement = placement
        grid = try image.render(width: grid.width, height: grid.height)
        self.image = image
    }

    mutating func applyPixelEdits(_ edited: DotGrid, previous: DotGrid) {
        if image != nil {
            for index in edited.pixels.indices where edited.pixels[index] != previous.pixels[index] {
                image?.overrides[index] = edited.pixels[index]
            }
        }
        grid = edited
    }

    mutating func resize(width: Int, height: Int) throws {
        guard var image else {
            grid = grid.resized(width: width, height: height)
            return
        }
        var overrides: [Int: UInt32] = [:]
        for (index, pixel) in image.overrides {
            let x = index % grid.width
            let y = index / grid.width
            if x < width && y < height { overrides[y * width + x] = pixel }
        }
        image.overrides = overrides
        grid = try image.render(width: width, height: height)
        self.image = image
    }
}

struct ImagePlacement: Codable, Equatable, Sendable {
    static let scales = 10...400
    static let horizontal = -256...256
    static let vertical = -128...128

    var scale = 100
    var x = 0
    var y = 0

    var isValid: Bool {
        Self.scales.contains(scale) && Self.horizontal.contains(x) && Self.vertical.contains(y)
    }
}

struct FrameImage: Codable, Equatable, Sendable {
    let source: DotGrid
    var placement = ImagePlacement()
    var overrides: [Int: UInt32] = [:]

    func render(width: Int, height: Int) throws -> DotGrid {
        var result = try DotGrid.image(
            source.cgImage(), width: width, height: height,
            scalePercent: placement.scale, offsetX: placement.x, offsetY: placement.y
        )
        for (index, color) in overrides {
            result[index % width, index / width] = color
        }
        return result
    }

    func isValid(for grid: DotGrid) -> Bool {
        placement.isValid && overrides.allSatisfy { index, color in
            grid.pixels.indices.contains(index) && color <= 0xFFFFFF
        }
    }
}

struct AnimationProject: Codable, Equatable, Sendable {
    static let maxFrames = 96
    static let duration = 50...60_000
    var frames: [AnimationFrame]

    init(grid: DotGrid) {
        frames = [AnimationFrame(grid: grid)]
    }

    init(frames: [AnimationFrame]) throws {
        guard let first = frames.first, frames.count <= Self.maxFrames, frames.allSatisfy({
            $0.grid.width == first.grid.width && $0.grid.height == first.grid.height
                && Self.duration.contains($0.milliseconds)
                && $0.image?.isValid(for: $0.grid) != false
        }) else { throw AnimationError.invalidProject }
        self.frames = frames
    }

    private enum CodingKeys: String, CodingKey { case frames }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(frames: container.decode([AnimationFrame].self, forKey: .frames))
    }

    static func decodeProject(_ data: Data) throws -> AnimationProject {
        let decoder = JSONDecoder()
        if let grid = try? decoder.decode(DotGrid.self, from: data) {
            return AnimationProject(grid: grid)
        }
        return try decoder.decode(AnimationProject.self, from: data)
    }
}

enum AnimationImport {
    static func load(_ url: URL, width: Int, height: Int) async throws -> AnimationProject {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           CGImageSourceGetType(source) == UTType.gif.identifier as CFString {
            return try gif(source, width: width, height: height)
        }
        let asset = AVURLAsset(url: url)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0 else { throw AnimationError.noVideo }
        guard seconds <= Double(AnimationProject.duration.upperBound * AnimationProject.maxFrames) / 1000
        else { throw AnimationError.tooLong }
        let count = min(AnimationProject.maxFrames, max(1, Int(ceil(seconds * 8))))
        let interval = seconds / Double(count)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width * 2, height: height * 2)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var frames: [AnimationFrame] = []
        for index in 0..<count {
            try Task.checkCancellation()
            let time = CMTime(seconds: (Double(index) + 0.5) * interval, preferredTimescale: 60_000)
            let image = try await generator.image(at: time).image
            frames.append(AnimationFrame(
                grid: try DotGrid.image(image, width: width, height: height),
                milliseconds: milliseconds(interval)
            ))
        }
        return try AnimationProject(frames: frames)
    }

    private static func gif(_ source: CGImageSource, width: Int, height: Int) throws -> AnimationProject {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw AnimationError.noVideo }
        let groupCount = min(count, AnimationProject.maxFrames)
        var frames: [AnimationFrame] = []
        for group in 0..<groupCount {
            try Task.checkCancellation()
            let start = group * count / groupCount
            let end = (group + 1) * count / groupCount
            var seconds = 0.0
            for index in start..<end {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                    ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1
                seconds += delay.isFinite && delay > 0 ? delay : 0.1
            }
            guard seconds <= Double(AnimationProject.duration.upperBound) / 1000 else {
                throw AnimationError.tooLong
            }
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, start, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height) * 2
            ] as CFDictionary) else { throw AnimationError.noVideo }
            frames.append(AnimationFrame(
                grid: try DotGrid.image(image, width: width, height: height),
                milliseconds: milliseconds(seconds)
            ))
        }
        return try AnimationProject(frames: frames)
    }

    private static func milliseconds(_ seconds: Double) -> Int {
        min(AnimationProject.duration.upperBound,
            max(AnimationProject.duration.lowerBound, Int((seconds * 1000).rounded())))
    }
}

enum AnimationError: LocalizedError {
    case invalidProject, noVideo, tooLong

    var errorDescription: String? {
        switch self {
        case .invalidProject: "フレーム数、グリッドサイズ、または表示時間が正しくありません。"
        case .noVideo: "動画の映像フレームを読み込めませんでした。"
        case .tooLong: "動画またはフレームの表示時間が長すぎます。短くしてから取り込んでください。"
        }
    }
}
