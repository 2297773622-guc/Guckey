#pragma once

#include <atomic>
#include <limits>

#include <juce_audio_processors/juce_audio_processors.h>

#include "VocalCutDSP.h"

// Guckey VoxMinus —— 插入效果器：压掉立体声里「居中」的成分，也就是人声。
// 纯 IIR 处理，零延迟（不前瞻、不分块），可以直接装在伴奏轨道上用。
class VoxMinusProcessor : public juce::AudioProcessor
{
public:
    VoxMinusProcessor();
    ~VoxMinusProcessor() override;

    // MARK: AudioProcessor
    void prepareToPlay(double sampleRate, int samplesPerBlock) override;
    void releaseResources() override {}
    bool isBusesLayoutSupported(const BusesLayout& layouts) const override;
    void processBlock(juce::AudioBuffer<float>&, juce::MidiBuffer&) override;

    juce::AudioProcessorEditor* createEditor() override;
    bool hasEditor() const override { return true; }

    const juce::String getName() const override { return "Guckey VoxMinus"; }
    bool acceptsMidi() const override { return false; }
    bool producesMidi() const override { return false; }
    bool isMidiEffect() const override { return false; }
    double getTailLengthSeconds() const override { return 0.0; }

    int getNumPrograms() override { return 1; }
    int getCurrentProgram() override { return 0; }
    void setCurrentProgram(int) override {}
    const juce::String getProgramName(int) override { return {}; }
    void changeProgramName(int, const juce::String&) override {}

    void getStateInformation(juce::MemoryBlock& destData) override;
    void setStateInformation(const void* data, int sizeInBytes) override;

    juce::AudioProcessorValueTreeState apvts;

    static constexpr const char* kAmountId = "amount";
    static constexpr const char* kLowProtectId = "lowProtect";
    static constexpr const char* kAirTameId = "airTame";

    // MARK: 与 Guckey 的联动开关
    //
    // Studio One 的插入效果器收不到 MIDI，所以「悬浮窗那个按钮控制宿主内插件」不能走 CC。
    // 走一条最省事的路：Guckey 往下面这个文件写 1 / 0，插件每 100 ms 读一次。
    // 不需要 MIDI 学习、不需要宿主配合、也不需要辅助功能权限。
    //
    // 一次性交互，100 ms 的响应完全够用；音频线程只读一个 atomic，不做任何 IO。
    static juce::File switchFile();
    bool isSwitchOn() const;
    /// 文件是否存在且仍新鲜 —— 编辑器用它区分「Guckey 没在跑」和「Guckey 把它关了」。
    bool hasSwitchFile() const;

private:
    static juce::AudioProcessorValueTreeState::ParameterLayout createLayout();

    /// 后台轮询开关文件。默认「开」，所以没有 Guckey 时插件照常工作。
    class SwitchWatcher : private juce::Thread
    {
    public:
        SwitchWatcher() : juce::Thread("VoxMinusSwitch") { startThread(juce::Thread::Priority::normal); }
        ~SwitchWatcher() override { stopThread(600); }

        bool value() const noexcept { return on.load(std::memory_order_relaxed); }
        bool present() const noexcept { return found.load(std::memory_order_relaxed); }

    private:
        void run() override
        {
            const auto file = VoxMinusProcessor::switchFile();
            // AppState 会定期刷新 mtime；超过 15 秒没有更新即视为 Guckey 已退出/崩溃。
            constexpr double staleAfterSeconds = 15.0;
            while (!threadShouldExit())
            {
                const bool exists = file.existsAsFile();
                const double ageSeconds = exists
                    ? juce::Time::getCurrentTime().toMilliseconds() / 1000.0
                        - file.getLastModificationTime().toMilliseconds() / 1000.0
                    : std::numeric_limits<double>::infinity();
                const bool fresh = exists && ageSeconds <= staleAfterSeconds;
                bool next = true;
                if (fresh)
                {
                    const auto text = file.loadFileAsString().trim().toLowerCase();
                    next = !(text == "0" || text == "off" || text == "false");
                }
                found.store(fresh, std::memory_order_relaxed);
                on.store(next, std::memory_order_relaxed);
                wait(100);
            }
        }

        std::atomic<bool> on { true };
        std::atomic<bool> found { false };
    };

    vox::VoxMinus dsp;
    SwitchWatcher switchWatcher;
    bool bypassed = false;

    JUCE_DECLARE_NON_COPYABLE_WITH_LEAK_DETECTOR(VoxMinusProcessor)
};
