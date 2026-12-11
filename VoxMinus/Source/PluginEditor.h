#pragma once

#include <juce_gui_basics/juce_gui_basics.h>

#include "PluginProcessor.h"
#include "TextUTF8.h"

// 极简面板：两个旋钮 + 一个开关。配色与 Guckey 悬浮窗一致（深底 + 薄荷绿）。
class VoxMinusEditor : public juce::AudioProcessorEditor,
                       private juce::Timer
{
public:
    explicit VoxMinusEditor(VoxMinusProcessor&);
    ~VoxMinusEditor() override = default;

    void paint(juce::Graphics&) override;
    void resized() override;

private:
    void styleKnob(juce::Slider&, const juce::String& suffix) const;
    void timerCallback() override;

    VoxMinusProcessor& proc;

    juce::Slider amountSlider;
    juce::Slider lowProtectSlider;
    juce::ToggleButton tameButton { gvm::zh("高频柔化") };

    using SliderAttachment = juce::AudioProcessorValueTreeState::SliderAttachment;
    using ButtonAttachment = juce::AudioProcessorValueTreeState::ButtonAttachment;
    std::unique_ptr<SliderAttachment> amountAttachment;
    std::unique_ptr<SliderAttachment> lowProtectAttachment;
    std::unique_ptr<ButtonAttachment> tameAttachment;

    /// 缓存联动状态，避免每帧都去问线程。
    bool cachedSwitchOn = true;
    bool cachedSwitchPresent = false;

    static constexpr int kWidth = 380;
    static constexpr int kHeight = 276;

    JUCE_DECLARE_NON_COPYABLE_WITH_LEAK_DETECTOR(VoxMinusEditor)
};
