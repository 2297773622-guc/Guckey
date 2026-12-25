cmake_minimum_required(VERSION 3.22)

project(GuckeyVoxMinus VERSION 1.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0" CACHE STRING "" FORCE)
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "" FORCE)

# JUCE：本地放一份 `VoxMinus/JUCE/` 就直接用（离线、配置快）；
# 没有就按官方 tag 拉一份到构建目录。JUCE 采用 GPLv3 / 商业双许可，
# 分发编译产物前请先确认许可方式（见 README「许可」）。
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/JUCE/CMakeLists.txt")
    add_subdirectory(JUCE)
else()
    include(FetchContent)
    FetchContent_Declare(JUCE
        GIT_REPOSITORY https://github.com/juce-framework/JUCE.git
        GIT_TAG        8.0.4
        GIT_SHALLOW    TRUE)
    FetchContent_MakeAvailable(JUCE)
endif()

juce_add_plugin(GuckeyVoxMinus
    COMPANY_NAME              "Guckey"
    BUNDLE_ID                 "com.guckey.voxminus"
    PLUGIN_MANUFACTURER_CODE  Gcky
    PLUGIN_CODE               Vxm1
    PRODUCT_NAME              "Guckey VoxMinus"
    DESCRIPTION               "Center-channel vocal remover, zero latency"
    FORMATS                   VST3 Standalone
    IS_SYNTH                  FALSE
    NEEDS_MIDI_INPUT          FALSE
    NEEDS_MIDI_OUTPUT         FALSE
    IS_MIDI_EFFECT            FALSE
    EDITOR_WANTS_KEYBOARD_FOCUS FALSE
    COPY_PLUGIN_AFTER_BUILD   FALSE
    VST3_CATEGORIES           Fx)

target_sources(GuckeyVoxMinus PRIVATE
    Source/PluginProcessor.cpp
    Source/PluginEditor.cpp)

target_include_directories(GuckeyVoxMinus PRIVATE Source)

target_compile_definitions(GuckeyVoxMinus PUBLIC
    JUCE_WEB_BROWSER=0
    JUCE_USE_CURL=0
    JUCE_VST3_CAN_REPLACE_VST2=0
    JUCE_DISPLAY_SPLASH_SCREEN=0)

target_link_libraries(GuckeyVoxMinus
    PRIVATE
        juce::juce_audio_utils
        juce::juce_dsp
        juce::juce_recommended_config_flags
        juce::juce_recommended_lto_flags
        juce::juce_recommended_warning_flags)
