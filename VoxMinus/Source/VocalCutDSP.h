// Guckey VoxMinus —— 中置声道消除内核
//
// 纯 C++17，不依赖 JUCE，便于脱离 DAW 做数值测试。
//
// 原理：立体声拆成 M/S（M 是居中的成分，人声、贝斯、底鼓都在这里），
// 从左右声道里减去中置的一部分，居中的歌声随之消失。零延迟：只用 IIR，不做前瞻。
//
// 重建公式必须是减法：L' = L - k·M，R' = R - k·M。
// 早先版本写成 L' = g·M + (2-g)·S —— S 本来已经在 L = M + S 里，
// 多加一份等于把侧信号放大到 2.4 倍，听感就是「薄、空、高频刺」。这是本插件最大的一个坑。
//
// 三段分频，各段处理强度不同，这是「像伴唱而不是像被挖空」的关键：
//   · 低频（< 低频保护点，默认 240 Hz）：几乎完全不动。底鼓和贝斯都在这里，
//     一刀切下去鼓就软了 —— 早期固定在 150 Hz 就是被这样抱怨的。
//     这里用 8 阶 LR 而不是 4 阶：4 阶在 240 Hz 分频时，180 Hz 的鼓已经被削掉 2.4 dB，
//     「保护」只做了一半。
//   · 中频（低频保护点 … 10 kHz）：按「消音强度」全消，人声的全部内容都在这一段。
//   · 高频（> 10 kHz）：只消一部分，保留一点中置空气感，避免镲片孤立得发亮。
// 再加一处商业伴唱里的常规做法：侧信号高频搁架衰减（柔化）。
// 人声一走，镲片和气声的遮蔽没了，不压就刺。

#pragma once

#include <cmath>

namespace vox {

// MARK: - RBJ 双二阶

struct Biquad {
    double b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0;
    double z1 = 0.0, z2 = 0.0;
    double targetB0 = 0.0, targetB1 = 0.0, targetB2 = 0.0;
    double targetA1 = 0.0, targetA2 = 0.0;
    double coefficientAlpha = 1.0;
    bool smoothing = false;

    void reset() { z1 = z2 = 0.0; }

    /// 只换系数、保留内部状态；alpha < 1 时在音频线程逐采样插值，避免分频点变化产生 click。
    void setCoefficients(const Biquad& o, double alpha = 1.0) noexcept {
        coefficientAlpha = alpha;
        if (alpha >= 0.999)
        {
            b0 = o.b0; b1 = o.b1; b2 = o.b2; a1 = o.a1; a2 = o.a2;
            smoothing = false;
        }
        else
        {
            targetB0 = o.b0; targetB1 = o.b1; targetB2 = o.b2;
            targetA1 = o.a1; targetA2 = o.a2;
            smoothing = true;
        }
    }

    inline float process(float x) noexcept {
        if (smoothing)
        {
            b0 += (targetB0 - b0) * coefficientAlpha;
            b1 += (targetB1 - b1) * coefficientAlpha;
            b2 += (targetB2 - b2) * coefficientAlpha;
            a1 += (targetA1 - a1) * coefficientAlpha;
            a2 += (targetA2 - a2) * coefficientAlpha;
            if (std::abs(b0 - targetB0) < 1e-9 && std::abs(b1 - targetB1) < 1e-9
                && std::abs(b2 - targetB2) < 1e-9 && std::abs(a1 - targetA1) < 1e-9
                && std::abs(a2 - targetA2) < 1e-9)
                smoothing = false;
        }
        const double y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return static_cast<float>(y);
    }

    static Biquad lowPass(double sampleRate, double freq, double q) {
        const double w0 = 2.0 * M_PI * freq / sampleRate;
        const double cosw = std::cos(w0);
        const double alpha = std::sin(w0) / (2.0 * q);
        const double a0 = 1.0 + alpha;
        Biquad f;
        f.b0 = (1.0 - cosw) / 2.0 / a0;
        f.b1 = (1.0 - cosw) / a0;
        f.b2 = f.b0;
        f.a1 = -2.0 * cosw / a0;
        f.a2 = (1.0 - alpha) / a0;
        return f;
    }

    static Biquad highPass(double sampleRate, double freq, double q) {
        const double w0 = 2.0 * M_PI * freq / sampleRate;
        const double cosw = std::cos(w0);
        const double alpha = std::sin(w0) / (2.0 * q);
        const double a0 = 1.0 + alpha;
        Biquad f;
        f.b0 = (1.0 + cosw) / 2.0 / a0;
        f.b1 = -(1.0 + cosw) / a0;
        f.b2 = f.b0;
        f.a1 = -2.0 * cosw / a0;
        f.a2 = (1.0 - alpha) / a0;
        return f;
    }

    /// RBJ 高频搁架。gainDb < 0 就是衰减。
    static Biquad highShelf(double sampleRate, double freq, double gainDb, double slope = 0.8) {
        const double A = std::pow(10.0, gainDb / 40.0);
        const double w0 = 2.0 * M_PI * freq / sampleRate;
        const double cosw = std::cos(w0);
        const double alpha = std::sin(w0) / 2.0 * std::sqrt((A + 1.0 / A) * (1.0 / slope - 1.0) + 2.0);
        const double twoSqrtAAlpha = 2.0 * std::sqrt(A) * alpha;
        const double a0 = (A + 1.0) - (A - 1.0) * cosw + twoSqrtAAlpha;
        Biquad f;
        f.b0 = A * ((A + 1.0) + (A - 1.0) * cosw + twoSqrtAAlpha) / a0;
        f.b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosw) / a0;
        f.b2 = A * ((A + 1.0) + (A - 1.0) * cosw - twoSqrtAAlpha) / a0;
        f.a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosw) / a0;
        f.a2 = ((A + 1.0) - (A - 1.0) * cosw - twoSqrtAAlpha) / a0;
        return f;
    }
};

// MARK: - 处理核心

class VoxMinus {
public:
    /// 低频保护分频点：这以下几乎完全不动（底鼓 / 贝斯）。
    /// 150 Hz 只护住了基频，鼓的「力量感」在 150–300 Hz，所以默认放到 240。
    static constexpr double defaultCrossoverHz = 240.0;
    static constexpr double minCrossoverHz = 80.0;
    static constexpr double maxCrossoverHz = 450.0;

    /// 中/高频分界：人声的齿音、气声都在这条线下面，全部按强度消；
    /// 它上面主要是镲片的空气感，全消会让伴奏突然变亮变刺。
    static constexpr double airSplitHz = 10000.0;

    /// 高频段实际消掉的比例（相对「消音强度」）。1 = 一样狠，0 = 完全不动。
    static constexpr float airCancelRatio = 0.55f;

    /// 侧信号柔化：高频搁架衰减量。人声走了，镲片的遮蔽没了，得压一点。
    static constexpr double tameFreqHz = 6500.0;
    static constexpr double tameGainDb = -4.5;

    /// 整体能量补偿上限：只削中置后 RMS 会掉，最多补这么多（约 +1.7 dB）。
    /// 不能再大 —— 低频是被「保护」下来的、一个小节都没少，补太多会直接轰。
    static constexpr float makeupAmount = 0.22f;

    void prepare(double sampleRate) {
        sampleRate_ = sampleRate > 0 ? sampleRate : 44100.0;
        crossoverHz_ = defaultCrossoverHz;
        coefficientAlpha_ = 1.0;
        updateSplitFilters();
        airLP1_ = airLP2_ = Biquad::lowPass(sampleRate_, airSplitHz, 0.7071067811865476);
        airHP1_ = airHP2_ = Biquad::highPass(sampleRate_, airSplitHz, 0.7071067811865476);
        shelfS_ = Biquad::highShelf(sampleRate_, tameFreqHz, tameGainDb);
        reset();
        // 参数平滑时间常数 ~12 ms，拧旋钮时不出拉链噪声
        smoothCoef_ = 1.0f - std::exp(-1.0f / (0.012f * static_cast<float>(sampleRate_)));
        coefficientAlpha_ = 1.0 - std::exp(-1.0 / (0.005 * sampleRate_));
        gain_ = 1.0f;
        tame_ = 0.0f;
    }

    void reset() {
        for (auto& f : lowLP_) f.reset();
        for (auto& f : lowHP_) f.reset();
        airLP1_.reset(); airLP2_.reset();
        airHP1_.reset(); airHP2_.reset();
        shelfS_.reset();
    }

    /// 低频保护的截止频率（Hz），钳制到 80…450。
    void setCrossover(double hz) {
        const double clamped = hz < minCrossoverHz ? minCrossoverHz
                          : (hz > maxCrossoverHz ? maxCrossoverHz : hz);
        if (std::abs(clamped - crossoverHz_) < 0.01) return;
        crossoverHz_ = clamped;
        updateSplitFilters();
    }

    /// 逐块处理。零延迟：第 0 个采样就有输出。
    /// - amount：0 = 原样直通，1 = 完全去掉中置成分
    /// - airTame：高频柔化（只在实际消音时起作用）
    void process(float* left, float* right, int numSamples,
                 float amount, bool airTame) noexcept {
        if (left == nullptr || right == nullptr || numSamples <= 0) return;

        const float targetGain = 1.0f - clamp01(amount);
        const float targetTame = airTame ? 1.0f : 0.0f;

        for (int i = 0; i < numSamples; ++i) {
            gain_ += (targetGain - gain_) * smoothCoef_;
            tame_ += (targetTame - tame_) * smoothCoef_;

            const float l = left[i];
            const float r = right[i];
            const float m = 0.5f * (l + r);
            const float s = 0.5f * (l - r);

            // 低频保护分频（LR8：两个四阶 Butterworth 级联，低+高相加平坦）
            float lowM = m;
            for (auto& f : lowLP_) lowM = f.process(lowM);
            float rest = m;
            for (auto& f : lowHP_) rest = f.process(rest);

            // 中/高频再分一次（4 阶够用）
            const float midM = airLP2_.process(airLP1_.process(rest));
            const float highM = airHP2_.process(airHP1_.process(rest));

            // 高频段留一部分中置，别把镲片和齿音残余一起抬出来
            const float highGain = gain_ + (1.0f - gain_) * (1.0f - airCancelRatio);

            // 减法重建：L' = L - (1-g)·「要消掉的中置」
            const float mKept = lowM + gain_ * midM + highGain * highM;

            // 侧信号柔化（只在实际消音时介入，直通时不能染色）
            const float depth = 1.0f - gain_;
            const float sTamed = shelfS_.process(s);
            const float sOut = s + (sTamed - s) * (tame_ * depth);

            const float makeup = 1.0f + makeupAmount * depth;
            left[i] = (mKept + sOut) * makeup;
            right[i] = (mKept - sOut) * makeup;
        }
    }

    float currentGain() const noexcept { return gain_; }
    double crossover() const noexcept { return crossoverHz_; }

private:
    static float clamp01(float v) noexcept { return v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v); }

    /// 4 阶 Butterworth = 两个 Q 为 0.5412 / 1.3066 的二阶级联；
    /// 再各自级联一次就是 8 阶 Linkwitz-Riley。
    void updateSplitFilters() {
        constexpr double q1 = 0.541196100146197;
        constexpr double q2 = 1.306562964876377;
        const auto lo1 = Biquad::lowPass(sampleRate_, crossoverHz_, q1);
        const auto lo2 = Biquad::lowPass(sampleRate_, crossoverHz_, q2);
        const auto hi1 = Biquad::highPass(sampleRate_, crossoverHz_, q1);
        const auto hi2 = Biquad::highPass(sampleRate_, crossoverHz_, q2);
        lowLP_[0].setCoefficients(lo1, coefficientAlpha_);
        lowLP_[1].setCoefficients(lo2, coefficientAlpha_);
        lowLP_[2].setCoefficients(lo1, coefficientAlpha_);
        lowLP_[3].setCoefficients(lo2, coefficientAlpha_);
        lowHP_[0].setCoefficients(hi1, coefficientAlpha_);
        lowHP_[1].setCoefficients(hi2, coefficientAlpha_);
        lowHP_[2].setCoefficients(hi1, coefficientAlpha_);
        lowHP_[3].setCoefficients(hi2, coefficientAlpha_);
    }

    double sampleRate_ = 44100.0;
    double crossoverHz_ = defaultCrossoverHz;
    float smoothCoef_ = 0.003f;
    double coefficientAlpha_ = 1.0;
    float gain_ = 1.0f;
    float tame_ = 0.0f;

    Biquad lowLP_[4], lowHP_[4];             // 低频保护分频（LR8）
    Biquad airLP1_, airLP2_, airHP1_, airHP2_; // 10 kHz 分频（LR4）
    Biquad shelfS_;                          // 侧信号高频柔化
};

} // namespace vox
