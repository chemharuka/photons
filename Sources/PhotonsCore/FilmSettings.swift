import Foundation

/// Stable FilmLab identifiers shared by the asset names, edit documents and presets.
public enum FilmStock: String, Codable, CaseIterable, Sendable {
    case portra160 = "Portra160"
    case portra400 = "Portra400"
    case ektar100 = "Ektar100"
    case vision5203 = "5203"
    case vision5207 = "5207"
    case vision5213 = "5213"
    case vision5219 = "5219"
    case e100 = "E100"
    case rvp50 = "RVP50"
    case rdpIII = "RDPIII"
    case proImage100 = "ProImage100"
    case ultraMax400 = "UltraMax400"

    /// FilmLab includes spatial response curves for ten of the twelve stocks.
    public var supportsMTF: Bool { self != .proImage100 && self != .ultraMax400 }

    public var displayName: String {
        switch self {
        case .portra160: return "Kodak Portra 160"
        case .portra400: return "Kodak Portra 400"
        case .ektar100: return "Kodak Ektar 100"
        case .vision5203: return "Kodak VISION3 50D (5203)"
        case .vision5207: return "Kodak VISION3 250D (5207)"
        case .vision5213: return "Kodak VISION3 200T (5213)"
        case .vision5219: return "Kodak VISION3 500T (5219)"
        case .e100: return "Kodak Ektachrome E100"
        case .rvp50: return "Fujifilm Velvia 50"
        case .rdpIII: return "Fujifilm Provia 100F"
        case .proImage100: return "Kodak Pro Image 100"
        case .ultraMax400: return "Kodak UltraMax 400"
        }
    }

    public var iso: Int {
        switch self {
        case .rvp50, .vision5203: return 50
        case .ektar100, .e100, .rdpIII, .proImage100: return 100
        case .portra160: return 160
        case .vision5213: return 200
        case .vision5207: return 250
        case .portra400, .ultraMax400: return 400
        case .vision5219: return 500
        }
    }
}

/// The long edge of the finished picture maps to this virtual film size.
public enum FilmFormat: String, Codable, CaseIterable, Sendable {
    case aps = "APS"
    case film135 = "135"
    case sixByNine = "6x9"
    case fourByFive = "4x5"
    case eightByTen = "8x10"

    public var longEdgeMM: Double {
        switch self {
        case .aps: return 23.6
        case .film135: return 36
        case .sixByNine: return 84
        case .fourByFive: return 127
        case .eightByTen: return 254
        }
    }

    public var displayName: String { rawValue.replacingOccurrences(of: "x", with: "×") }
}

public struct FilmSettings: Equatable, Codable, Sendable {
    public static let identity = FilmSettings()
    public static let exposureRange = -3.0 ... 3.0

    public var stock: FilmStock? {
        didSet {
            if stock == nil {
                exposure = 0
                grain = false
                format = .film135
            }
            if stock?.supportsMTF != true { mtf = false }
        }
    }

    /// Expose the film by this many stops, then compensate by the opposite
    /// amount in linear light. The user's Light exposure remains independent.
    public var exposure: Double {
        didSet { exposure = stock == nil ? 0 : Self.clamped(exposure) }
    }

    public var mtf: Bool {
        didSet {
            if stock?.supportsMTF != true { mtf = false }
        }
    }

    /// Stock-dependent grain. The global Effects card retains its own grain settings.
    public var grain: Bool {
        didSet {
            if stock == nil { grain = false }
        }
    }

    /// Keep the selection even while both spatial effects are switched off.
    public var format: FilmFormat {
        didSet {
            if stock == nil { format = .film135 }
        }
    }

    public var isIdentity: Bool { stock == nil }

    public init(stock: FilmStock? = nil, exposure: Double = 0, mtf: Bool = false,
                grain: Bool = false, format: FilmFormat = .film135) {
        self.stock = stock
        self.exposure = stock == nil ? 0 : Self.clamped(exposure)
        self.mtf = mtf && stock?.supportsMTF == true
        self.grain = grain && stock != nil
        self.format = stock == nil ? .film135 : format
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        self.init(stock: c.val("stock", FilmStock?.none), exposure: c.val("exposure", 0.0),
                  mtf: c.val("mtf", false), grain: c.val("grain", false),
                  format: c.val("format", FilmFormat.film135))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyCodingKey.self)
        try c.encodeIfPresent(stock, forKey: AnyCodingKey("stock"))
        try c.encode(exposure, forKey: AnyCodingKey("exposure"))
        if mtf { try c.encode(true, forKey: AnyCodingKey("mtf")) }
        if grain { try c.encode(true, forKey: AnyCodingKey("grain")) }
        if format != .film135 { try c.encode(format, forKey: AnyCodingKey("format")) }
    }

    private static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, exposureRange.lowerBound), exposureRange.upperBound)
    }
}
