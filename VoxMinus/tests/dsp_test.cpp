// 脱离 DAW 的数值测试：验证「中置消除 / 音质不误伤 / 低频保护 / 高频柔化 / 零延迟直通」。
// 编译：clang++ -std=c++17 -O2 tests/dsp_test.cpp -o /tmp/vox_test && /tmp/vox_test

#include "../Source/VocalCutDSP.h"

#include <cmath>
#include <cstdio>
#include <vector>

namespace {

constexpr double kSampleRate = 48000.0;

struct StereoSine {
    double freq;
    double leftGain;   // 左声道幅度
    double rightGain;  // 右声道幅度
};

// 生成正弦：左右同相 = 居中，一边静音 = 单边
void render(const std::vector<StereoSine>& partials, int numSamples,
            std::vector<float>& left, std::vector<float>& right) {
    left.assign(numSamples, 0.f);
    right.assign(numSamples, 0.f);
    for (const auto& p : partials) {
        for (int i = 0; i < numSamples; ++i) {
            const double t = i / kSampleRate;
            const float v = static_cast<float>(std::sin(2.0 * M_PI * p.freq * t) * 0.25);
            left[i] += static_cast<float>(v * p.leftGain);
            right[i] += static_cast<float>(v * p.rightGain);
        }
    }
}

double rms(const std::vector<float>& v, int start) {
    double sum = 0.0;
    int n = 0;
    for (size_t i = static_cast<size_t>(start); i < v.size(); ++i) {
        sum += static_cast<double>(v[i]) * v[i];
        ++n;
    }
    return n > 0 ? std::sqrt(sum / n) : 0.0;
}

int failures = 0;

void expect(bool ok, const char* what, double got, double want, double tol) {
    std::printf("%s  %-46s got=%.4f want≈%.4f (tol %.3f)\n",
                ok ? "[ ok ]" : "[FAIL]", what, got, want, tol);
    if (!ok) ++failures;
}

/// 跑一遍并返回双声道总 RMS 的变化比例。
double ratioOf(const std::vector<StereoSine>& partials, float amount, bool tame,
               double crossover = vox::VoxMinus::defaultCrossoverHz) {
    const int n = 48000;
    std::vector<float> l, r;
    render(partials, n, l, r);
    const double inL = rms(l, 0), inR = rms(r, 0);
    const double inRms = std::sqrt((inL * inL + inR * inR) / 2.0);

    vox::VoxMinus dsp;
    dsp.prepare(kSampleRate);
    dsp.setCrossover(crossover);
    dsp.process(l.data(), r.data(), n, amount, tame);

    const int settle = 12000;
    const double outL = rms(l, settle), outR = rms(r, settle);
    const double outRms = std::sqrt((outL * outL + outR * outR) / 2.0);
    return inRms > 0 ? outRms / inRms : 0.0;
}

/// 只返回左声道的幅度比例（单边信号要看单声道，双声道 RMS 会被反相的那一份干扰）。
double leftRatioOf(const std::vector<StereoSine>& partials, float amount, bool tame,
                   double crossover = vox::VoxMinus::defaultCrossoverHz) {
    const int n = 48000;
    std::vector<float> l, r;
    render(partials, n, l, r);
    const double inL = rms(l, 0);
    vox::VoxMinus dsp;
    dsp.prepare(kSampleRate);
    dsp.setCrossover(crossover);
    dsp.process(l.data(), r.data(), n, amount, tame);
    return inL > 0 ? rms(l, 12000) / inL : 0.0;
}

} // namespace

int main() {
    // 1) 居中 1 kHz（人声主体）：全消 -> 几乎归零
    {
        const double ratio = ratioOf({{1000.0, 1.0, 1.0}}, 1.0f, true);
        expect(ratio < 0.05, "居中 1kHz 全消 -> 残留 < 5%", ratio, 0.0, 0.05);
    }

    // 2) 单边 1 kHz：左声道按减法公式应剩一半（S），再乘能量补偿 1.22。
    // 这是 L - k·M 的数学结果，不是误伤 —— 旧版把 S 又加一遍才导致侧信号被放大 2.4 倍。
    {
        const double ratio = leftRatioOf({{1000.0, 1.0, 0.0}}, 1.0f, false);
        expect(std::abs(ratio - 0.61) < 0.05, "单边 1kHz 左声道 -> 0.5×1.22", ratio, 0.61, 0.05);
    }

    // 3) 居中 60 Hz 贝斯：低频保护内，一个小节都不该少（还带 1.22 的能量补偿）
    {
        const double ratio = ratioOf({{60.0, 1.0, 1.0}}, 1.0f, true);
        expect(ratio > 1.10 && ratio < 1.35, "居中 60Hz -> 低频完整保留", ratio, 1.22, 0.13);
    }

    // 4) 鼓的「力量感」在 150–300 Hz：默认 240 Hz 保护点必须放过 180 Hz
    {
        const double kept = ratioOf({{180.0, 1.0, 1.0}}, 1.0f, true, 240.0);
        expect(kept > 1.02, "180Hz @保护点240 -> 基本平直", kept, 1.11, 0.09);
    }

    // 5) 同一段 180 Hz，把保护点降到 80 Hz：应当被消掉（证明分频点真的起作用）
    {
        const double killed = ratioOf({{180.0, 1.0, 1.0}}, 1.0f, true, 80.0);
        expect(killed < 0.10, "180Hz @保护点80 -> 被消掉", killed, 0.0, 0.10);
    }

    // 6) 消音强度 0：原样直通（零染色）
    {
        const double ratio = ratioOf({{1000.0, 0.8, 0.6}, {150.0, 0.5, 0.5}}, 0.0f, true);
        expect(std::abs(ratio - 1.0) < 0.01, "强度 0 -> 直通误差 < 1%", ratio, 1.0, 0.01);
    }

    // 7) 高频柔化：单边 8 kHz 的侧信号应当被压下去（治「刺耳」）
    {
        const double off = leftRatioOf({{8000.0, 1.0, 0.0}}, 1.0f, false);
        const double on  = leftRatioOf({{8000.0, 1.0, 0.0}}, 1.0f, true);
        expect(on < off * 0.85, "8kHz 侧信号 +柔化 -> 明显衰减", on / off, 0.6, 0.25);
    }

    // 8) 高频段保留部分中置：>10 kHz 的居中内容不该被全部挖空
    {
        const double ratio = ratioOf({{14000.0, 1.0, 1.0}}, 1.0f, false);
        expect(ratio > 0.30, "14kHz 居中 -> 保留一部分（不挖空）", ratio, 0.55, 0.25);
    }

    // 9) 零延迟：第一个采样就有输出（不是先吐 0）
    {
        const int n = 64;
        std::vector<float> l(n, 0.f), r(n, 0.f);
        l[0] = 0.5f; r[0] = 0.5f;
        vox::VoxMinus dsp;
        dsp.prepare(kSampleRate);
        dsp.process(l.data(), r.data(), n, 1.0f, true);
        expect(std::abs(l[0]) + std::abs(r[0]) > 0.1f, "第 0 个采样即有输出（无前瞻）",
               std::abs(l[0]) + std::abs(r[0]), 0.5, 0.4);
    }

    // 10) 极端参数不崩、不出 NaN，也不产生爆音级别的幅度
    {
        std::vector<float> l(512, 0.3f), r(512, -0.2f);
        vox::VoxMinus dsp;
        dsp.prepare(kSampleRate);
        dsp.process(l.data(), r.data(), 512, 2.0f, true);
        bool ok = true;
        for (int i = 0; i < 512; ++i) {
            if (!std::isfinite(l[i]) || !std::isfinite(r[i])) { ok = false; break; }
            if (std::abs(l[i]) > 4.0f || std::abs(r[i]) > 4.0f) { ok = false; break; }
        }
        expect(ok, "越界参数被钳制、无 NaN / 无爆音", ok ? 1.0 : 0.0, 1.0, 0.0);
    }

    std::printf("\n%s  失败 %d 项\n", failures == 0 ? "全部通过" : "有失败", failures);
    return failures == 0 ? 0 : 1;
}
