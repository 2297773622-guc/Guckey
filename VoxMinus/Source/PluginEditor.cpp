#include "PluginEditor.h"

namespace {
const juce::Colour kBackground { 0xff14161b };
const juce::Colour kPanel      { 0xff1c1f26 };
const juce::Colour kAccent     { 0xff4ed8c3 };
const juce::Colour kText       { 0xfff2f4f8 };
const juce::Colour kTextDim    { 0xff9aa3b2 };
const juce::Colour kTextFaint  { 0xff6b7484 };
}

VoxMinusEditor::VoxMinusEditor(VoxMinusProcessor& p)
    : AudioProcessorEditor(&p), proc(p)
{
    styleKnob(amountSlider, "%");
    styleKnob(lowProtectSlider, " Hz");

    addAndMakeVisible(amountSlider);
    addAndMakeVisible(lowProtectSlider);

    tameButton.setColour(juce::ToggleButton::textColourId, kTextDim);
    tameButton.setColour(juce::ToggleButton::tickColourId, kAccent);
    tameButton.setColour(juce::ToggleButton::tickDisabledColourId, kTextDim);
    addAndMakeVisible(tameButton);

    amountAttachment = std::make_unique<SliderAttachment>(proc.apvts, VoxMinusProcessor::kAmountId, amountSlider);
    lowProtectAttachment = std::make_unique<SliderAttachment>(proc.apvts, VoxMinusProcessor::kLowProtectId, lowProtectSlider);
    tameAttachment = std::make_unique<ButtonAttachment>(proc.apvts, VoxMinusProcessor::kAirTameId, tameButton);

    cachedSwitchOn = proc.isSwitchOn();
    cachedSwitchPresent = proc.hasSwitchFile();

    setSize(kWidth, kHeight);
    setResizable(false, false);
    startTimerHz(4);
}

void VoxMinusEditor::styleKnob(juce::Slider& slider, const juce::String& suffix) const
{
    slider.setSliderStyle(juce::Slider::RotaryHorizontalVerticalDrag);
    slider.setTextBoxStyle(juce::Slider::TextBoxBelow, false, 78, 18);
    slider.setTextValueSuffix(suffix);
    slider.setColour(juce::Slider::rotarySliderFillColourId, kAccent);
    slider.setColour(juce::Slider::rotarySliderOutlineColourId, juce::Colour(0xff2b303a));
    slider.setColour(juce::Slider::thumbColourId, kAccent);
    slider.setColour(juce::Slider::textBoxTextColourId, kText);
    slider.setColour(juce::Slider::textBoxOutlineColourId, juce::Colours::transparentBlack);
    slider.setColour(juce::Slider::textBoxBackgroundColourId, juce::Colours::transparentBlack);
}

void VoxMinusEditor::timerCallback()
{
    const bool on = proc.isSwitchOn();
    const bool present = proc.hasSwitchFile();
    if (on != cachedSwitchOn || present != cachedSwitchPresent)
    {
        cachedSwitchOn = on;
        cachedSwitchPresent = present;
        repaint();
    }
}

void VoxMinusEditor::paint(juce::Graphics& g)
{
    g.fillAll(kBackground);

    // 标题区
    g.setColour(kText);
    g.setFont(juce::FontOptions(18.0f, juce::Font::bold));
    g.drawText("Guckey VoxMinus", 20, 16, 260, 22, juce::Justification::centredLeft);

    g.setColour(kTextDim);
    g.setFont(juce::FontOptions(11.0f));
    g.drawText(gvm::zh("中置声道消除 · 零延迟 · 装在伴奏轨道上"),
               20, 38, 340, 16, juce::Justification::centredLeft);

    g.setColour(juce::Colour(0xff262b34));
    g.fillRect(20, 62, getWidth() - 40, 1);

    // 旋钮底衬
    g.setColour(kPanel);
    g.fillRoundedRectangle(20.0f, 72.0f, getWidth() - 40.0f, 120.0f, 10.0f);

    // 标签放在旋钮**上方**：TextBoxBelow 会占据旋钮下方，放下面必然压字
    g.setColour(kTextDim);
    g.setFont(juce::FontOptions(11.0f));
    const int panelWidth = getWidth() - 40;
    const int half = panelWidth / 2;
    g.drawText(gvm::zh("消音强度"), 20, 78, half, 16, juce::Justification::centred);
    g.drawText(gvm::zh("低频保护"), 20 + half, 78, half, 16, juce::Justification::centred);

    // 联动状态：Guckey 悬浮窗那个开关是不是把它点亮了
    const int statusY = 226;
    g.setColour(cachedSwitchOn ? kAccent : kTextFaint);
    g.fillEllipse(21.0f, static_cast<float>(statusY) + 4.0f, 7.0f, 7.0f);

    g.setFont(juce::FontOptions(10.5f));
    juce::String status;
    if (!cachedSwitchPresent)
        status = gvm::zh("Guckey 未在运行或心跳超时 · 当前常开");
    else if (cachedSwitchOn)
        status = gvm::zh("Guckey 联动：已开启");
    else
        status = gvm::zh("Guckey 联动：已关闭（旁路中）");
    g.setColour(cachedSwitchOn ? kTextDim : kTextFaint);
    g.drawText(status, 34, statusY, getWidth() - 54, 16, juce::Justification::centredLeft);

    // 底部提示
    g.setColour(kTextDim.withAlpha(0.7f));
    g.setFont(juce::FontOptions(10.0f));
    g.drawText(gvm::zh("人声必须在正中间；偏声像的老录音、现场版拆不掉。"),
               20, getHeight() - 22, getWidth() - 40, 16, juce::Justification::centredLeft);
}

void VoxMinusEditor::resized()
{
    const int panelLeft = 20;
    const int panelWidth = getWidth() - 40;
    const int half = panelWidth / 2;

    auto knobBounds = [&](int index) {
        return juce::Rectangle<int>(panelLeft + index * half, 96, half, 92);
    };

    amountSlider.setBounds(knobBounds(0));
    lowProtectSlider.setBounds(knobBounds(1));

    tameButton.setBounds(panelLeft, 200, 150, 22);
}
