#include "PluginProcessor.h"
#include "PluginEditor.h"
#include "TextUTF8.h"

VoxMinusProcessor::VoxMinusProcessor()
    : AudioProcessor(BusesProperties()
                         .withInput("Input", juce::AudioChannelSet::stereo(), true)
                         .withOutput("Output", juce::AudioChannelSet::stereo(), true)),
      apvts(*this, nullptr, "PARAMS", createLayout())
{
}

VoxMinusProcessor::~VoxMinusProcessor() = default;

juce::File VoxMinusProcessor::switchFile()
{
    // 注意：JUCE 在 macOS 上把 userApplicationDataDirectory 解析成 ~/Library，
    // 而 Guckey（用 Foundation 的 .applicationSupportDirectory）写的是
    // ~/Library/Application Support/Guckey —— 两边必须显式对齐，否则读不到。
    return juce::File::getSpecialLocation(juce::File::userHomeDirectory)
        .getChildFile("Library/Application Support/Guckey/voxminus.state");
}

bool VoxMinusProcessor::isSwitchOn() const { return switchWatcher.value(); }
bool VoxMinusProcessor::hasSwitchFile() const { return switchWatcher.present(); }

juce::AudioProcessorValueTreeState::ParameterLayout VoxMinusProcessor::createLayout()
{
    using namespace juce;
    std::vector<std::unique_ptr<RangedAudioParameter>> params;

    // 默认 85%：高频段只消掉 55%，所以这里要比「全频段一刀切」的时代更深一点。
    params.push_back(std::make_unique<AudioParameterFloat>(
        ParameterID{kAmountId, 1}, gvm::zh("消音强度"),
        NormalisableRange<float>(0.0f, 100.0f, 1.0f), 85.0f,
        AudioParameterFloatAttributes().withLabel("%")));

    // 低频保护截止点。这类文件里最有用的一个参数：
    // 鼓的「力量感」在 150–300 Hz，20 Hz 一个值就能把软和硬分开。
    params.push_back(std::make_unique<AudioParameterFloat>(
        ParameterID{kLowProtectId, 1}, gvm::zh("低频保护"),
        NormalisableRange<float>(80.0f, 450.0f, 1.0f), 240.0f,
        AudioParameterFloatAttributes().withLabel(" Hz")));

    // 高频柔化默认开：人声一走，镲片和气声失去遮蔽，不压就是刺。
    params.push_back(std::make_unique<AudioParameterBool>(
        ParameterID{kAirTameId, 1}, gvm::zh("高频柔化"), true));

    return { params.begin(), params.end() };
}

void VoxMinusProcessor::prepareToPlay(double sampleRate, int)
{
    dsp.prepare(sampleRate);
}

bool VoxMinusProcessor::isBusesLayoutSupported(const BusesLayout& layouts) const
{
    // 只接受立体声进出：单声道没有 M/S 可分
    const auto in = layouts.getMainInputChannelSet();
    const auto out = layouts.getMainOutputChannelSet();
    return in == juce::AudioChannelSet::stereo() && out == juce::AudioChannelSet::stereo();
}

void VoxMinusProcessor::processBlock(juce::AudioBuffer<float>& buffer, juce::MidiBuffer&)
{
    juce::ScopedNoDenormals noDenormals;

    const int numSamples = buffer.getNumSamples();
    const int numChannels = buffer.getNumChannels();
    if (numSamples <= 0 || numChannels < 2) return;

    // Guckey 的开关关掉时，逐采样原样放行（真正的旁路，不是把强度拧到 0）。
    if (!switchWatcher.value())
    {
        if (!bypassed)
        {
            dsp.reset();   // 重新打开时不会带着陈旧的滤波器状态「啪」一声
            bypassed = true;
        }
        return;
    }
    bypassed = false;

    const float amount = apvts.getRawParameterValue(kAmountId)->load() * 0.01f;
    const bool airTame = apvts.getRawParameterValue(kAirTameId)->load() > 0.5f;
    dsp.setCrossover(apvts.getRawParameterValue(kLowProtectId)->load());

    dsp.process(buffer.getWritePointer(0), buffer.getWritePointer(1),
                numSamples, amount, airTame);
}

juce::AudioProcessorEditor* VoxMinusProcessor::createEditor()
{
    return new VoxMinusEditor(*this);
}

void VoxMinusProcessor::getStateInformation(juce::MemoryBlock& destData)
{
    if (auto xml = apvts.copyState().createXml())
        copyXmlToBinary(*xml, destData);
}

void VoxMinusProcessor::setStateInformation(const void* data, int sizeInBytes)
{
    if (auto xml = getXmlFromBinary(data, sizeInBytes))
        if (xml->hasTagName(apvts.state.getType()))
            apvts.replaceState(juce::ValueTree::fromXml(*xml));
}

juce::AudioProcessor* JUCE_CALLTYPE createPluginFilter()
{
    return new VoxMinusProcessor();
}
