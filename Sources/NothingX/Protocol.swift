import Foundation

/// Protocole de contrôle Nothing (RFCOMM « NT LINK »). Voir Protocol.md.
enum NT {
    /// UUID du service SDP « NT LINK » (AEAC4A03-DFF5-498F-843A-34487CF133EB).
    static let serviceUUID: [UInt8] = [0xAE, 0xAC, 0x4A, 0x03, 0xDF, 0xF5, 0x49, 0x8F,
                                       0x84, 0x3A, 0x34, 0x48, 0x7C, 0xF1, 0x33, 0xEB]
    /// RFCOMM channel to open when no SDP record carries NT LINK. The Headphone (1) Pro serves the
    /// same protocol on channel 15 without advertising it; the official app falls back to 15 too.
    static let fallbackChannel: UInt8 = 15

    enum Cmd {
        static let readDeviceInfo: UInt16 = 0xC006
        static let readBattery: UInt16 = 0xC007
        static let readANC: UInt16 = 0xC01E
        static let readEQPreset: UInt16 = 0xC01F
        static let readFirmware: UInt16 = 0xC042
        static let readCustomEQ: UInt16 = 0xC04D
        static let readBassBoost: UInt16 = 0xC04E
        static let readSpatial: UInt16 = 0xC04F
        static let readGestures: UInt16 = 0xC018
        static let setANC: UInt16 = 0xF00F
        static let setEQPreset: UInt16 = 0xF010
        // Headphone (1) Pro (from an iPhone capture of the official app, firmware 1.0.1.58).
        /// EQ mode: `[0]` simple (device presets via `F010`, one byte), `[1]` advanced (curves).
        static let readEQMode: UInt16 = 0xC04C
        static let setEQMode: UInt16 = 0xF04F
        /// Second curve the official app writes with every advanced preset (same format as `F050`).
        static let setSecondEQ: UInt16 = 0xF06D
        /// Spatial sound mode: `[1, mode]`, `[0, 0]` = off. The app sends `F05D [1]` just before.
        static let setSpatialMode: UInt16 = 0xF079
        static let spatialPrime: UInt16 = 0xF05D
        static let setCustomEQ: UInt16 = 0xF050
        static let setBassBoost: UInt16 = 0xF051
        static let setSpatial: UInt16 = 0xF052
        static let setGestures: UInt16 = 0xF003
        /// Starts the head-orientation stream (`E015`, ~9.5 Hz, until the channel closes).
        static let startHeadStream: UInt16 = 0xC058
        static let notifyANC: UInt16 = 0xE003
        static let notifyHeadPose: UInt16 = 0xE015
    }
}

struct Frame {
    var cmd: UInt16
    var opId: UInt8
    var payload: [UInt8]
}

enum Codec {
    private static let crc16Table: [UInt16] = (0..<256).map { i in
        var crc = UInt16(i)
        for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1 }
        return crc
    }

    /// CRC16 Modbus (polynôme réfléchi 0xA001, init 0xFFFF).
    static func crc16(_ bytes: some Sequence<UInt8>) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for b in bytes {
            crc = (crc >> 8) ^ crc16Table[Int((crc ^ UInt16(b)) & 0xFF)]
        }
        return crc
    }

    static func encode(cmd: UInt16, opId: UInt8, payload: [UInt8]) -> [UInt8] {
        let n = UInt16(payload.count)
        var out: [UInt8] = [0x55, 0x60, 0x01, UInt8(cmd & 0xFF), UInt8(cmd >> 8),
                            UInt8(n & 0xFF), UInt8(n >> 8), opId] + payload
        let crc = crc16(out)
        out += [UInt8(crc & 0xFF), UInt8(crc >> 8)]
        return out
    }
}

/// Reassembles frames from the RFCOMM byte stream (resynchronises on 0x55 and validates the CRC).
struct FrameParser {
    private var buffer: [UInt8] = []

    mutating func reset() { buffer.removeAll() }

    mutating func feed(_ data: [UInt8]) -> [Frame] {
        buffer.append(contentsOf: data)
        var frames: [Frame] = []
        var pos = 0
        while pos < buffer.count {
            guard let start = buffer[pos...].firstIndex(of: 0x55) else {
                pos = buffer.count
                break
            }
            pos = start
            // The control bytes differ by message kind (`60 01` for replies and most events, `20 03` for the
            // head-tracking stream), so only the CRC decides whether a candidate frame is real.
            let remaining = buffer.count - pos
            if remaining < 10 { break }
            let len = Int(buffer[pos + 5]) | Int(buffer[pos + 6]) << 8
            if len > 2048 { pos += 1; continue }
            let total = 8 + len + 2
            if remaining < total { break }
            let crcOffset = pos + total - 2
            let crc = UInt16(buffer[crcOffset]) | UInt16(buffer[crcOffset + 1]) << 8
            if Codec.crc16(buffer[pos..<crcOffset]) != crc { pos += 1; continue }
            frames.append(Frame(cmd: UInt16(buffer[pos + 3]) | UInt16(buffer[pos + 4]) << 8,
                                opId: buffer[pos + 7],
                                payload: Array(buffer[(pos + 8)..<crcOffset])))
            pos += total
        }
        if pos >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
        } else if pos > 0 {
            buffer.removeFirst(pos)
        }
        return frames
    }
}

// MARK: - Noise control

enum ANCKind: CaseIterable {
    case anc, transparency, off
    var label: String {
        switch self {
        case .anc: String(localized: "ANC")
        case .transparency: String(localized: "Transparency")
        case .off: String(localized: "Off")
        }
    }
}

enum ANCLevel: UInt8, CaseIterable {
    case high = 1, mid = 2, low = 3, adaptive = 4
    var label: String {
        switch self {
        case .high: String(localized: "High")
        case .mid: String(localized: "Mid")
        case .low: String(localized: "Low")
        case .adaptive: String(localized: "Adaptive")
        }
    }
}

enum ANCState {
    static let off: UInt8 = 5
    static let transparency: UInt8 = 7

    static func kind(of raw: UInt8) -> ANCKind {
        switch raw {
        case off: .off
        case transparency: .transparency
        default: .anc
        }
    }
}

// MARK: - Equalizer

/// EQ presets as shown in the app. The headphone does not expose the curves of its built-in presets
/// (only the custom profile can be read), so each preset here is an explicit 8-band curve that the
/// app writes to the custom slot (device preset 5). "Balanced" uses the device's own preset 0.
/// Bands: 55 / 110 / 220 / 440 / 1320 / 3300 / 6600 / 13200 Hz.
enum EQPreset: CaseIterable {
    case balanced, bass, treble, voice, custom

    var label: String {
        switch self {
        case .balanced: String(localized: "Balanced")
        case .bass: String(localized: "More bass")
        case .treble: String(localized: "More treble")
        case .voice: String(localized: "Voice")
        case .custom: String(localized: "Custom")
        }
    }

    /// Curve in dB; `nil` for Custom (the user's own saved curve).
    var gains: [Float]? {
        switch self {
        case .balanced: [0, 0, 0, 0, 0, 0, 0, 0]
        case .bass: [6, 5, 3, 1, 0, 0, 0, 0]
        case .treble: [0, 0, 0, 0, 1, 3, 5, 6]
        case .voice: [-3, -2, 0, 2, 4, 3, 0, -2]
        case .custom: nil
        }
    }

    /// Device preset values: 0 = balanced, 5 = custom curve (the others are accepted but not used).
    static let deviceBalanced: UInt8 = 0
    static let deviceCustom: UInt8 = 5
}

/// Headphone (1) Pro EQ presets, as in the official app. Simple ones are device presets (`F010`);
/// advanced ones are curves the app writes itself (`F050` + `F06D`), copied from its traffic.
enum ProPreset: String, CaseIterable {
    case balanced, moreBass, moreTreble, moreVocals, moreDetail
    case electronica, grime, bass, britishRock, neoJazz

    var label: String {
        switch self {
        case .balanced: String(localized: "Balanced")
        case .moreBass: String(localized: "More bass")
        case .moreTreble: String(localized: "More treble")
        case .moreVocals: String(localized: "More vocals")
        case .moreDetail: String(localized: "More detail")
        case .electronica: String(localized: "Electronica")
        case .britishRock: String(localized: "British rock")
        case .grime: String(localized: "Grime")
        case .bass: String(localized: "Bass")
        case .neoJazz: String(localized: "Neo jazz")
        }
    }

    /// Fits a five-way segmented row: the "More" of the simple presets is implied by their caption.
    var shortLabel: String {
        switch self {
        case .moreBass: String(localized: "Bass")
        case .moreTreble: String(localized: "Treble")
        case .moreVocals: String(localized: "Vocals")
        case .moreDetail: String(localized: "Detail")
        default: label
        }
    }

    static let simple: [ProPreset] = [.balanced, .moreBass, .moreTreble, .moreVocals, .moreDetail]
    static let advanced: [ProPreset] = [.electronica, .grime, .bass, .britishRock, .neoJazz]

    /// `F010` value of a simple preset.
    var device: UInt8? {
        switch self {
        case .balanced: 0
        case .moreBass: 3
        case .moreTreble: 2
        case .moreVocals: 1
        case .moreDetail: 7
        default: nil
        }
    }

    /// `F050` and `F06D` payloads of an advanced preset, copied from the official app's traffic.
    var curves: (main: [UInt8], second: [UInt8])? {
        switch self {
        case .electronica: (Self.hex("0003000000000100000000000048420000803f010000000000007a430000803f010000000000007a450000803f"),
                            Self.hex("000200000000010000803f0040ce450000803f010000803f00606a469a99993e"))
        case .grime: (Self.hex("000200000000010000004000000c420000803f010000c03f0000fa440000803f"),
                      Self.hex("00010000000001000080bf00606a469a99993e"))
        case .bass: (Self.hex("000300000000010000004000005c429a99193f01000080bf0040b5450000003f01000080bf0080a2440000803f"),
                     Self.hex("000100000000010000c0bf00204b469a99993e"))
        case .britishRock: (Self.hex("000300000000010000803f00005c433333b33f010000803f000048443333b33f010000803f00404e450000803f"),
                            Self.hex("000300000000010000004000e0ab450000c03f01000080bf00d004463333333f01000000c000204b460000803f"))
        case .neoJazz: (Self.hex("000200000000010000803f00005c430000803f010000c0bf0040b5450000003f"),
                        Self.hex("00020000000001000000c00040ce450000003f010000003f005043469a99993e"))
        default: nil
        }
    }

    private static func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return out
    }
}

/// Headphone (1) Pro spatial sound modes (`F079 [1, mode]`).
enum ProSpatial: UInt8, CaseIterable {
    case off = 0, standard = 1, studio = 5, liveHouse = 4, concertHall = 3, club = 2

    /// `F079` payload: `[0, 0]` when off, `[1, mode]` otherwise.
    var payload: [UInt8] { self == .off ? [0, 0] : [1, rawValue] }

    var label: String {
        switch self {
        case .off: String(localized: "Off")
        case .standard: String(localized: "Standard")
        case .studio: String(localized: "Studio")
        case .liveHouse: String(localized: "Live house")
        case .concertHall: String(localized: "Concert hall")
        case .club: String(localized: "Club")
        }
    }
}

struct EQBand: Identifiable, Equatable {
    var id: Int
    var type: UInt8   // 0 = low-shelf, 1 = peaking, 2 = high-shelf
    var gain: Float   // dB
    var freq: Float   // Hz
    var q: Float
}

struct EQProfile: Equatable {
    var profile: UInt8
    var gain: Float
    var bands: [EQBand]

    private static func float(_ p: [UInt8], _ o: Int) -> Float {
        Float(bitPattern: UInt32(p[o]) | UInt32(p[o + 1]) << 8 | UInt32(p[o + 2]) << 16 | UInt32(p[o + 3]) << 24)
    }

    private static func bytes(_ f: Float) -> [UInt8] {
        let b = f.bitPattern
        return [UInt8(b & 0xFF), UInt8((b >> 8) & 0xFF), UInt8((b >> 16) & 0xFF), UInt8(b >> 24)]
    }

    static func decode(_ p: [UInt8]) -> EQProfile? {
        guard p.count >= 6 else { return nil }
        let n = Int(p[1])
        guard p.count >= 6 + n * 13 else { return nil }
        var bands: [EQBand] = []
        var o = 6
        for i in 0..<n {
            bands.append(EQBand(id: i, type: p[o], gain: float(p, o + 1), freq: float(p, o + 5), q: float(p, o + 9)))
            o += 13
        }
        return EQProfile(profile: p[0], gain: float(p, 2), bands: bands)
    }

    func encode() -> [UInt8] {
        var out: [UInt8] = [profile, UInt8(bands.count)] + Self.bytes(gain)
        for b in bands { out += [b.type] + Self.bytes(b.gain) + Self.bytes(b.freq) + Self.bytes(b.q) }
        return out
    }
}

// MARK: - Spatial audio

/// `C04F` → `[on, headTracking]` ; `F052` prend le même format.
/// Le firmware ignore (en accusant réception) les écritures d'EQ non plat ou de basses
/// tant que l'audio spatial est actif : voir `HeadphoneModel.setSpatial`.
struct SpatialState: Equatable {
    var on: Bool
    var headTracking: Bool

    static func decode(_ p: [UInt8]) -> SpatialState? {
        guard let first = p.first else { return nil }
        return SpatialState(on: first != 0, headTracking: p.count > 1 && p[1] != 0)
    }

    func encode() -> [UInt8] { [on ? 1 : 0, headTracking ? 1 : 0] }
}

// MARK: - Gestures

/// Une ligne de la table `C018` : `[side, button, gesture, action]` (4 octets).
/// Sur le Headphone (1), `side` vaut toujours 0x06 (appareil unique).
struct GestureBinding: Identifiable, Equatable {
    var side: UInt8
    var button: UInt8
    var gesture: UInt8
    var action: UInt8

    var id: Int { Int(button) << 8 | Int(gesture) }

    static func decodeTable(_ p: [UInt8]) -> [GestureBinding] {
        guard let count = p.first else { return [] }
        var rows: [GestureBinding] = []
        for i in 0..<Int(count) {
            let o = 1 + 4 * i
            guard o + 4 <= p.count else { break }
            rows.append(GestureBinding(side: p[o], button: p[o + 1], gesture: p[o + 2], action: p[o + 3]))
        }
        return rows
    }

    /// Payload `F003` : `[01, side, button, gesture, action]`.
    func encodeSet() -> [UInt8] { [1, side, button, gesture, action] }

    // Libellés : 0x01/0x0A et les gestes 0x01/0x07 sont déduits de la table réelle
    // (roller / bouton, appui / triple appui) ; les actions 08/09/16 sont mesurées
    // sur d'autres modèles (AVRCP), 0B est supposée être « contrôle du bruit ».
    static func controlName(_ b: UInt8) -> String {
        switch b {
        case 0x01: String(localized: "Roller")
        case 0x0A: String(localized: "Button")
        default: String(format: String(localized: "Control 0x%02X"), b)
        }
    }

    static func gestureName(_ g: UInt8) -> String {
        switch g {
        case 0x01: String(localized: "Press")
        case 0x02: String(localized: "Single press")
        case 0x03: String(localized: "Double press")
        case 0x07: String(localized: "Triple press")
        case 0x09: String(localized: "Press and hold")
        default: String(format: String(localized: "Gesture 0x%02X"), g)
        }
    }

    static let knownActions: [UInt8] = [0x01, 0x09, 0x08, 0x16, 0x0B]

    static func actionName(_ a: UInt8) -> String {
        switch a {
        case 0x01: String(localized: "None")
        case 0x08: String(localized: "Next track")
        case 0x09: String(localized: "Play / pause")
        case 0x16: String(localized: "Previous track")
        case 0x0B: String(localized: "Noise control")
        default: String(format: String(localized: "Action 0x%02X"), a)
        }
    }
}

// MARK: - Device settings (low latency, codec, dual connection, adaptive ANC, in-ear detection, find)

extension NT.Cmd {
    static let readLowLatency: UInt16 = 0xC041
    static let readCodec: UInt16 = 0xC029
    static let readDualConnection: UInt16 = 0xC027
    static let readAdaptiveANC: UInt16 = 0xC055
    /// Feature table: `count, (featureId, flag) × count`.
    static let readFeatureFlags: UInt16 = 0xC00E
    static let setLowLatency: UInt16 = 0xF040
    static let setCodec: UInt16 = 0xF01C
    static let setDualConnection: UInt16 = 0xF01A
    static let setAdaptiveANC: UInt16 = 0xF059
    static let setFeatureFlag: UInt16 = 0xF004
    /// Rings the headphone. No read counterpart.
    static let findHeadphone: UInt16 = 0xF002
}

/// Payload helpers for the simple one-byte device settings. Pure functions, easy to unit test.
enum DeviceSetting {
    /// One-byte on/off read (`C027`, `C055`): any non-zero value is on.
    static func decodeFlag(_ p: [UInt8]) -> Bool? {
        p.first.map { $0 != 0 }
    }

    static func encodeFlag(_ on: Bool) -> [UInt8] { [on ? 1 : 0] }

    /// Low latency is `1` = on, `2` = off (not 0/1); anything else is unknown.
    static func decodeLowLatency(_ p: [UInt8]) -> Bool? {
        switch p.first {
        case 1: true
        case 2: false
        default: nil
        }
    }

    static func encodeLowLatency(_ on: Bool) -> [UInt8] { [on ? 1 : 2] }
}

/// `C029` / `F01C`. The firmware ACKs any value 0...3 but only 0 and 2 mean something on this headphone.
/// Changing it makes the headphone drop the RFCOMM link to renegotiate A2DP.
enum AudioCodec: UInt8, CaseIterable {
    case standard = 0   // AAC / SBC
    case ldac = 2

    static func decode(_ p: [UInt8]) -> AudioCodec? { p.first.flatMap(AudioCodec.init(rawValue:)) }

    func encode() -> [UInt8] { [rawValue] }

    var label: String {
        switch self {
        case .standard: String(localized: "Standard")
        case .ldac: String(localized: "LDAC")
        }
    }
}

/// The `C00E` feature table: `count, (featureId, flag) × count`. `F004` writes one entry at a time.
struct DeviceFeatureTable: Equatable {
    struct Entry: Equatable {
        var id: UInt8
        var flag: UInt8
    }

    var entries: [Entry]

    /// Feature `01` is in-ear detection. It is the only one the app writes.
    static let inEarDetection: UInt8 = 0x01

    /// Tolerates a truncated table (keeps the complete pairs) but rejects an empty payload.
    static func decode(_ p: [UInt8]) -> DeviceFeatureTable? {
        guard let count = p.first else { return nil }
        var entries: [Entry] = []
        for i in 0..<Int(count) {
            let o = 1 + 2 * i
            guard o + 2 <= p.count else { break }
            entries.append(Entry(id: p[o], flag: p[o + 1]))
        }
        return DeviceFeatureTable(entries: entries)
    }

    func flag(_ id: UInt8) -> Bool? {
        entries.first(where: { $0.id == id }).map { $0.flag != 0 }
    }

    var inEarDetectionOn: Bool? { flag(Self.inEarDetection) }

    /// `F004` payload for a single flag: `[count = 1, featureId, value]`. Other flags are never sent.
    static func encodeSet(feature: UInt8, on: Bool) -> [UInt8] { [1, feature, on ? 1 : 0] }

    static func encodeInEarDetection(on: Bool) -> [UInt8] { encodeSet(feature: inEarDetection, on: on) }
}

/// `F002 [side, on]`. `side` is `06` for a single-unit headphone (as for battery, wear and gestures);
/// not verified for this command.
enum FindMyHeadphone {
    static let side: UInt8 = 0x06

    static func payload(on: Bool) -> [UInt8] { [side, on ? 1 : 0] }
}
