import XCTest
@testable import Guckey

final class CoreLogicTests: XCTestCase {

    // MARK: 强度映射

    func testIntensityMappingEndpointsAndInversion() {
        var mapping = IntensityMapping(zeroPercentValue: 10,
                                       hundredPercentValue: 110,
                                       invert: false)
        XCTAssertEqual(mapping.ccValue(for: 0), 10)
        XCTAssertEqual(mapping.ccValue(for: 100), 110)
        XCTAssertEqual(mapping.ccValue(for: 50), 60)
        mapping.invert = true
        XCTAssertEqual(mapping.ccValue(for: 0), 110)
        XCTAssertEqual(mapping.ccValue(for: 100), 10)
        // 越界百分比应被钳制
        XCTAssertEqual(mapping.ccValue(for: -20), 110)
        XCTAssertEqual(mapping.ccValue(for: 500), 10)
    }

    func testReverseParameterMappingViaEndpoints() {
        // Retune Speed 这类反向语义：0% → 127，100% → 0，无需 invert 标志
        let mapping = IntensityMapping(zeroPercentValue: 127,
                                       hundredPercentValue: 0,
                                       invert: false)
        XCTAssertEqual(mapping.ccValue(for: 0), 127)
        XCTAssertEqual(mapping.ccValue(for: 100), 0)
    }

    // MARK: DSP

    func testYINDetectsA4() {
        let sampleRate = 12_000.0
        let frequency = 440.0
        let count = 1024
        let samples = (0..<count).map { i -> Float in
            Float(sin(2.0 * Double.pi * frequency * Double(i) / sampleRate))
        }
        guard let f0 = YINPitchEstimator.estimate(samples, sampleRate: sampleRate) else {
            return XCTFail("YIN 未能估计出基频")
        }
        XCTAssertEqual(f0, frequency, accuracy: 8.0)
        let estimate = YINPitchEstimator.estimateWithClarity(samples, sampleRate: sampleRate)
        XCTAssertGreaterThan(estimate?.clarity ?? 0, 0.9)
    }

    func testAntiAliasDecimatorAttenuatesFoldedHighFrequency() {
        let inputRate = 48_000.0
        let count = 4096
        let samples = (0..<count).map { i -> Float in
            let low = sin(2.0 * Double.pi * 440.0 * Double(i) / inputRate)
            let high = sin(2.0 * Double.pi * 10_000.0 * Double(i) / inputRate)
            return Float(0.25 * low + 0.5 * high)
        }
        var decimator = AntiAliasDecimator()
        var output: [Float] = []
        let outputRate = decimator.decimate(samples, from: inputRate, factor: 4, into: &output)

        XCTAssertEqual(outputRate, 12_000)
        XCTAssertEqual(output.count, 1024)

        // 10 kHz 在未滤波的 12 kHz 抽稀结果中会折叠成 2 kHz。
        let stable = output.dropFirst(256)
        var real = 0.0
        var imag = 0.0
        for (index, sample) in stable.enumerated() {
            let phase = 2.0 * Double.pi * 2_000.0 * Double(index) / outputRate
            real += Double(sample) * cos(phase)
            imag += Double(sample) * sin(phase)
        }
        let amplitude = 2.0 * sqrt(real * real + imag * imag) / Double(stable.count)
        XCTAssertLessThan(amplitude, 0.08, "抗混叠低通应显著压住折叠到 2 kHz 的高频能量")
    }

    func testKeyProfileMatchesSyntheticCMajorChroma() {
        // 构造 C 大调音阶占优的色度向量
        var chroma = [Double](repeating: 0.05, count: 12)
        for pc in KeySignature(root: .C, mode: .major).scalePitchClasses {
            chroma[pc] += 0.25
        }
        chroma[0] += 0.15   // 主音更突出
        guard let match = KeyProfileMatcher.bestKey(chroma: chroma) else {
            return XCTFail("未产生调性匹配")
        }
        XCTAssertEqual(match.key.root, .C)
        XCTAssertEqual(match.key.mode, .major)
        // 置信度即皮尔逊相关系数，干净色度应显著大于 0.7
        XCTAssertGreaterThan(match.confidence, 0.7)
    }

    func testKeyProfileTiesUseDeterministicKeyOrder() {
        let match = KeyProfileMatcher.bestKey(chroma: [Double](repeating: 1, count: 12))
        XCTAssertEqual(match?.key.id, KeySignature.all.map(\.id).min())
    }

    func testBandPassChromaIgnoresOutOfBandEnergy() {
        guard let analyzer = FFTChromaAnalyzer() else { return XCTFail("FFT 初始化失败") }
        let rate = 44_100.0
        let count = 4096
        // 1 kHz 正弦：落在默认 60–500 Hz 带通之外 → 色度应当是平的（每级 1/12），没有明显峰
        let samples = (0..<count).map { i -> Float in
            Float(sin(2.0 * Double.pi * 1000.0 * Double(i) / rate))
        }
        let chroma = analyzer.chroma(frame: samples, sampleRate: rate, bandLow: 60, bandHigh: 500)
        XCTAssertLessThan(chroma.max() ?? 1, 0.2, "带外能量不应形成明显色度峰")

        // 220 Hz（A3）在带内，应把能量集中在 A 这个音级
        let inBand = (0..<count).map { i -> Float in
            Float(sin(2.0 * Double.pi * 220.0 * Double(i) / rate))
        }
        let chroma2 = analyzer.chroma(frame: inBand, sampleRate: rate, bandLow: 60, bandHigh: 500)
        let peak = chroma2.enumerated().max { $0.element < $1.element }?.offset
        XCTAssertEqual(peak, PitchClass.A.rawValue)
    }

    // MARK: 歌曲标识归一化

    func testNormalizerStripsNoiseSuffixes() {
        let variants = [
            ("晴天 (伴奏)", "周杰伦"),
            ("晴天【Live】", "周杰伦"),
            ("晴天 - Remix", "周杰伦"),
            ("晴天 (Cover)", "周杰伦"),
            ("晴天（高音质）", "周杰伦"),
            ("晴天 (HQ) (FLAC)", "周杰伦"),
            ("晴天", "周杰伦")
        ]
        let keys = Set(variants.map { SongIdentityNormalizer.key(title: $0.0, artist: $0.1) })
        XCTAssertEqual(keys.count, 1, "干扰词必须被剥离到同一个键：\(keys)")
        XCTAssertEqual(keys.first, "周杰伦_晴天")
    }

    func testNormalizerHandlesFullWidthAndPunctuation() {
        let a = SongIdentityNormalizer.key(title: "Ａ-Lin 的《给我一个理由忘记》", artist: "A-Lin")
        let b = SongIdentityNormalizer.key(title: "给我一个理由忘记", artist: "alin")
        XCTAssertEqual(a, b)
    }

    func testNormalizerDropsPlatformSuffixAndMultipleArtists() {
        let identity = SongIdentityNormalizer.identity(fromRawTitle: "晴天 - 周杰伦 - QQ音乐")
        XCTAssertEqual(identity.storageKey, "周杰伦_晴天")
        let multi = SongIdentityNormalizer.key(title: "因为爱情", artist: "陈奕迅/王菲")
        XCTAssertEqual(multi, "陈奕迅_因为爱情")
    }

    /// 窗口标题无法确定「歌名 - 歌手」还是「歌手 - 歌名」，反向键必须能兜住。
    func testAlternateKeyCoversSwappedOrder() {
        let identity = SongIdentityNormalizer.identity(fromRawTitle: "周杰伦 - 晴天")
        XCTAssertEqual(identity.storageKey, "晴天_周杰伦")
        XCTAssertEqual(identity.alternateStorageKey, "周杰伦_晴天")
    }

    /// 悬浮窗要显示流媒体原样全名，但匹配键必须还是归一化那套。
    func testPlatformNameKeepsStreamingFormWithoutTouchingKey() {
        let identity = SongIdentity(rawTitle: "Shape of You (feat. Tove Lo)",
                                    rawArtist: "Ed Sheeran")
        XCTAssertEqual(identity.platformName, "Shape of You (feat. Tove Lo) - Ed Sheeran")
        XCTAssertFalse(identity.platformName.contains("shapeofyou"), "展示名不能是归一化产物")
        // 原始值不参与键计算：同一个键仍然是全小写、无空格
        XCTAssertEqual(identity.storageKey, SongIdentityNormalizer.key(title: identity.title,
                                                                     artist: identity.artist))
        XCTAssertFalse(identity.storageKey.contains(" "))
    }

    /// 没有原始值时退回归一化值，不能显示成空。
    func testPlatformNameFallsBackWhenRawMissing() {
        let identity = SongIdentity(title: "晴天", artist: "周杰伦")
        XCTAssertEqual(identity.platformName, "晴天 - 周杰伦")
        XCTAssertEqual(SongIdentity(title: "", artist: "").platformName, "未识别到歌曲 / 音源")
    }

    /// 加上 rawArtist 前后，主键必须一模一样（防回归）。
    func testRawFieldsDoNotAffectStorageKey() {
        let withRaw = SongIdentity(rawTitle: "晴天 (Live)", rawArtist: "周杰伦")
        let withoutRaw = SongIdentity(title: "晴天", artist: "周杰伦")
        XCTAssertEqual(withRaw.storageKey, withoutRaw.storageKey)
        XCTAssertEqual(withRaw.alternateStorageKey, withoutRaw.alternateStorageKey)
        XCTAssertEqual(withRaw.displayName, withoutRaw.displayName, "日志/决策用的 displayName 不受影响")
    }

    func testLevenshteinAndTolerance() {
        XCTAssertEqual(SongIdentityNormalizer.levenshtein("abc", "abc"), 0)
        XCTAssertEqual(SongIdentityNormalizer.levenshtein("abc", "abd"), 1)
        XCTAssertEqual(SongIdentityNormalizer.levenshtein("", "abc"), 3)
        XCTAssertEqual(SongIdentityNormalizer.fuzzyTolerance(for: 3), 1)
        XCTAssertEqual(SongIdentityNormalizer.fuzzyTolerance(for: 10), 2)
        XCTAssertGreaterThanOrEqual(SongIdentityNormalizer.fuzzyTolerance(for: 30), 2)
    }

    func testKeySignatureParsing() {
        XCTAssertEqual(KeySignature.parse(root: "A", scale: "minor")?.displayName, "A Minor")
        XCTAssertEqual(KeySignature.parse(root: "a#", scale: "Major")?.root, .ASharp)
        XCTAssertEqual(KeySignature.parse(root: "9", scale: "0")?.displayName, "A Major")
        XCTAssertEqual(KeySignature.parse(root: "A Minor", scale: nil)?.mode, .minor)
        XCTAssertNil(KeySignature.parse(root: "H", scale: "major"))
    }
}
