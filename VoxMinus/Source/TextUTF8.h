#pragma once

#include <juce_core/juce_core.h>

// JUCE 的 `juce::String(const char*)` 走的是 CharPointer_ASCII：
// 源码里的 UTF-8 中文会被按字节拆成 Latin-1，界面上就是一堆「ä,¢%ØãÉ」。
// 所有非 ASCII 字面量都必须显式声明成 UTF-8。
namespace gvm {
inline juce::String zh(const char* s) { return juce::String::fromUTF8(s); }
}
