# Guckey

> macOS 上的「三级基调决策 + 虚拟 MIDI 遥控」工具。
> 检测当前播放歌曲的基调，编码成两条 MIDI CC，驱动 Studio One 宏控制器旋钮，再由宏旋钮写进修音插件的 Key / Scale。

独立 App，不加载 VST3 / AU / AAX，不实例化 `AVAudioUnit`，**不参与音频渲染链路**。

> 本仓库包含 Guckey 主程序，以及 `docs/` 下的产品页面（GitHub Pages 发布源）。云端曲库的写入工具与服务端凭据不在其中。

> **当前版本：v1.4.2（build 19）**。在 v1.4.0 基础上合入 v1.4.1 Beta 1 中经过评估的可靠性修复（检测并发、稳定化、MIDI 连发、媒体/云端健壮性、VoxMinus 活性与发布校验），但**不采用** Beta 的「无结果输出门禁」和「Live/Remix/Cover 拆分版本键」两项行为改动。

---

## 1. 核心逻辑：三级基调决策

```
媒体信息（流媒体适配器 / MediaRemote / AppleScript / 窗口标题）
        │  SongIdentityNormalizer → [歌手]_[歌名]
        ▼
┌───────────────────────────────────────────────────────┐
│ ① 手动更正   SQLite(manual_keys) — 最高优先，命中即锁定 │
│ ② 云端曲库   SQLite(cloud_keys)  — 精准 → Levenshtein  │
│ ③ AI 实时    音频 → 稳定化 → 输出（含 AI 自动缓存）    │
└───────────────────────────────────────────────────────┘
        │  KeyResult(source: manual / cloud / ai)
        ▼
MIDI CC（Root #20 / Scale #22 / 强度 #24；多轨时每条轨道一组独立编号）
        ▼
Studio One 外部设备 → 宏旋钮 → 插件 Key / Scale
```

**生效规则**

| 级别 | 命中后 | 是否发 CC |
|---|---|---|
| ① 手动 | 强制锁定，无视云端与 AI | 只发一次锁定的值，不再随 AI 波动 |
| ② 云端 | 锁定（精准优先，失败再模糊） | 同上 |
| ③ AI | 必须通过稳定化模块 | 稳定后才发；切歌后静默 6 秒 |

`KeyDecisionEngine` 一旦 `lockedSource != nil`，`ingestAI()` 会直接丢弃所有 AI 结果——这是「不再向 Studio One 发送波动基调 CC」的实现点。

### AI 稳定化（仅第三级）

| 参数 | 默认 | 作用 |
|---|---|---|
| 置信度下限 | 0.70 | Krumhansl 相关系数低于此值的单帧直接丢弃 |
| 滑动窗口 | 10 s | 窗口内某调占比 > 60% 才允许输出 |
| 首次锁定最少样本 | 6 | 防止 2–3 帧就抢锁（占比虚高） |
| 首次锁定最小证据时长 | 2 s | 同时要求真实音频覆盖时长，避免短 burst 抢锁 |
| 最小调性边际 | 0.10 | 最佳调与次优调的相关性差异低于此值视为歧义 |
| 迟滞保持时长 | 3 s | 新调性连续保持这么久才允许切换 |
| 迟滞置信度优势 | 0.15 | 需高出 `locked + 0.15 × (1 − locked)`（按剩余余量折算，保证可达） |
| 启动静默 | 6 s | 切歌后这段时间不发 CC |
| 分析频段 | 60–500 Hz | 频域带通，聚焦和弦与贝斯 |

### 其他实现细节

- **放弃音频指纹**：所有匹配都基于归一化后的 `[歌手]_[歌名]`，三张表共用一个主键。
- **归一化**：剥掉 `(伴奏)`、`【Live】`、`- Remix`、`（高音质）`、平台后缀（`- QQ音乐`），全角转半角，只保留文字与字母数字；`《…》` 里的内容视为歌名本身。
- **反向键**：窗口标题无法判断「歌名 - 歌手」还是「歌手 - 歌名」时，命中查询会同时试 `歌手_歌名` 与 `歌名_歌手`。
- **模糊匹配**：Levenshtein 编辑距离，容差随长度放宽（≤4 字容 1，≤12 字容 2，更长按 1/6）。

### 媒体接入（v1.3.4 起：perl 托管 adapter）

macOS 15.4 起 `mediaremoted` 对第三方进程加了签名校验：`MRMediaRemoteGetNowPlayingInfo`
的符号还在、也照样回调，但给的是空字典或 `Operation not permitted`
（`kMRMediaRemoteFrameworkErrorDomain`, Code 3）。私有 entitlement
`com.apple.mediaremote.now-playing-read-access` 会被 AMFI / taskgated 拒绝（status 137），
普通开发者签不进去 —— 所以**别再往那条路上投入**。

现在的主链路租用 Apple 自带进程：

```
Guckey ──spawn──> /usr/bin/perl（Apple 签名，com.apple.perl）
                    └─ dlopen MediaRemoteAdapter.framework
                         └─ MediaRemote（由 perl 的签名身份去读）
                              └─ stdout: 一行一条 JSON
Guckey <── 管道读 JSON 行 ──┘
```

- **启动自检**：先跑一次 `perl … test`（带 `MediaRemoteAdapterTestClient`），exit 0 才开 stream；
  失败直接标记降级，走 AppleScript → 窗口标题。
- **事件驱动**：`stream --no-diff --debounce=300 --no-artwork`，切歌 / 暂停 / 播放进度都会推一条，
  不再 2 秒轮询。`--no-artwork` 是因为封面是几百 KB base64，Guckey 不显示封面。
- **静默兜底**：播放中的曲目 `elapsedTime` 每秒变一次，若 45 s 没有事件，用一次 `perl … get`
  确认「是暂停，还是播放器已经退出」，避免界面挂着幽灵曲目。
- **可用性判定**：`MediaRemoteBridge.isAvailable` 不再只看 `dlsym`。真机上新系统符号恒在，
  旧写法让界面永远显示「MediaRemote（无曲目）」，掩盖降级事实。现在改为连续 3 次拿到空数据
  才判定不可用，并据此显示「降级」。
- **子进程生命周期**：perl 是常驻进程，**不会自己退出**。`applicationWillTerminate → shutdown()`
  会 SIGTERM，0.8 s 内没死就 SIGKILL；万一 App 被 `kill -9` / 崩溃，残留的孤儿（`ppid == 1`）
  会在下次启动时被 `sweepOrphans()` 用 `sysctl` 扫出来清掉。

---

## 2. 项目结构

```
Guckey/
├── .gitignore                        # 排除 .build / dist / CloudConfig.json
├── Package.swift                     # SwiftPM，链接 libsqlite3
├── ThirdParty/
│   └── mediaremote-adapter/          # ungive/mediaremote-adapter 源码副本（BSD-3），见其 NOTICE.md
├── Resources/
│   ├── Info.plist                    # 名称 / 版本 / 权限说明
│   ├── AppIcon.icns                  # 手绘源图（1024 → 840 内容 + 92 留白）
│   ├── CloudConfig.example.json      # 云端连接参数模板（真实凭据不入库）
│   ├── MediaRemoteAdapter/           # 适配器编译产物（不入库，由 build_adapter.sh 生成）
│   └── VoxMinus/                     # 编译好的 VST3（由 VoxMinus/ 构建生成，不入库）
├── Scripts/
│   ├── build_adapter.sh              # 编译 MediaRemoteAdapter.framework（可 --install）
│   └── package_dmg.sh                # 通用二进制 + 签名 + DMG
├── VoxMinus/                         # 伴奏消音插件（C++ / JUCE，独立构建）
│   ├── CMakeLists.txt                # VST3 + Standalone；JUCE 缺失时自动拉取
│   ├── Source/
│   │   ├── VocalCutDSP.h             # M/S 减法重建 + 8 阶 LR 分频（纯 DSP，无 JUCE 依赖）
│   │   ├── PluginProcessor.cpp/.h    # 参数、voxminus.state 轮询
│   │   └── PluginEditor.cpp/.h       # 三个控件的界面
│   ├── tests/dsp_test.cpp            # 10 项数值测试，不需要 JUCE / DAW
│   └── Scripts/build_and_install.sh  # 编译 → 装到 VST3 目录 → 同步到 Resources/VoxMinus
├── Sources/Guckey/
│   ├── App/
│   │   ├── AppDelegate.swift         # 纯 AppKit 生命周期、菜单、状态栏、关于面板
│   │   ├── WindowCoordinator.swift   # 主窗口 + 悬浮窗，共用同一个 AppState
│   │   ├── FloatingPanel.swift       # 无边框常驻 NSPanel
│   │   ├── FloatingPanelController.swift # 顶边锚定的悬停展开、位置持久化
│   │   └── GlobalHotKey.swift        # ⌥⌘K
│   ├── Media/
│   │   ├── MediaMonitor.swift        # 来源优先级编排：适配器 → MediaRemote → AppleScript → 窗口标题
│   │   ├── MediaRemoteAdapterClient.swift # perl 托管 MediaRemoteAdapter.framework（JSON 行流）
│   │   └── SongIdentityNormalizer.swift # [歌手]_[歌名] 归一化 + Levenshtein
│   ├── Storage/
│   │   └── KeyDatabase.swift         # SQLite：manual_keys / cloud_keys / auto_keys / sync_state
│   ├── Cloud/
│   │   └── CloudSyncManager.swift    # 云端数据表全量同步（只读）+ 连接自检
│   ├── Decision/
│   │   ├── KeyDecisionEngine.swift   # 手动 > 云端 > AI 的三级查询与事件流
│   │   └── KeyStabilizer.swift       # 置信度过滤 / 滑动窗口 / 迟滞 / 静默
│   ├── Detection/
│   │   ├── KeyDetectionEngine.swift  # 逐帧调性估计（不做防抖）
│   │   ├── KeyDetectorProtocol.swift # 检测器抽象（真实 / 演示两套实现）
│   │   ├── DSP.swift                 # YIN + FFT 色度（60–500 Hz 带通）+ Krumhansl
│   │   ├── AudioCapture.swift        # 麦克风 / 虚拟声卡
│   │   └── ScreenCaptureKitCapture.swift # 系统音频（macOS 13+）
│   ├── MIDI/
│   │   ├── MIDIController.swift      # 虚拟 MIDI 源（CoreMIDI）
│   │   ├── KeyMIDIMapper.swift       # 基调 → CC 值（含 12 档等分与逐级校准）
│   │   └── OutputStrategies.swift    # MacroCCStrategy / IntensityOutputController
│   ├── Persistence/PersistenceStore.swift # UserDefaults 配置 + schema 迁移
│   ├── Models/
│   │   ├── Models.swift              # SongIdentity / KeyResult / KeySource / 映射模型
│   │   └── AppState.swift            # 单一状态源
│   └── UI/
│       ├── MainWindowView.swift      # 6 个 Tab + 来源色标 + AI 脉冲
│       ├── FloatingView.swift        # 悬浮窗（上方固定、下方展开）
│       ├── KeyPicker.swift           # 24 调网格选择器
│       ├── KnobView.swift            # 滚轮 / 拖动的强度旋钮
│       ├── CloudLibraryView.swift    # 同步状态 + 连接测试 + 本地搜索 + 三张表浏览
│       ├── StabilizerView.swift      # 稳定化参数 + 实时状态
│       ├── MacroControlView.swift    # 宏控制校准（12 音级 ± 微调 / 扫动）
│       ├── MappingEditorView.swift   # CC 编号与连发设置
│       ├── StudioOneGuideView.swift  # 链路图 + 分步配置 + 失败点
│       ├── VoxMinusPanel.swift       # 伴奏消音插件的安装与说明面板
│       ├── SettingsView.swift        # 悬浮窗 / 检测 / 虚拟源
│       └── SupportView.swift         # 支持信息
└── Tests/GuckeyTests/
    ├── CoreLogicTests.swift          # 归一化 / 带通 / 调性剖面 / Levenshtein
    ├── DecisionTests.swift           # 稳定化 / SQLite / 三级优先 / 云端数据表字段解析
    ├── CloudDiagnosticsTests.swift   # 权限错误码 / 配置完整性
    ├── MediaAdapterTests.swift        # adapter JSON 解析 / 可用性判定 / 资源定位
    ├── MultiTrackTests.swift         # 多轨 CC 组：默认值 / 启用数量 / 发送序列 / 冲突 / 兼容解码
    └── MacroControlTests.swift       # CC 等分、12 档位、旧 JSON 兼容、实际发出的 CC 序列
```

---

## 3. 云端曲库

> 云端曲库是**只读**的：Guckey 启动时全量拉一次，之后所有查询都走本地 SQLite，切歌不发任何网络请求。
> 写入（新增 / 修正曲目）由另一个内部工具负责，不在本仓库。

### 表结构

一张数据表，7 个字段。程序按字段名读取，列顺序不影响。

| 字段 | 类型 | 说明 |
|---|---|---|
| 歌名 | 多行文本（主字段） | |
| 歌手 | 多行文本 | 空串表示未知 |
| 调 | 多行文本 | **唯一真相源**：`G` / `A♯` / `B♭`，改这一列就生效 |
| 调式 | 单选 | `Major` / `Minor` |
| 来源 | 单选 | 手动 / AI / 云端（云端库列表显示的就是它） |
| 命中次数 | 数字 | AI 累计检测到几次 |
| 更新时间 | 日期 | 毫秒时间戳 |

> ⚠️ **不要给「调」再加一个数字列**。早期版本并存过「音级」(0–11) 数字列，程序读数字、
> 用户改文本，结果「改了等于没改」，排查了很久。现在「调」是唯一真相源；
> 老表里若还留着「音级」列，程序只提示、不自动删（怕动到用户数据），可以手动删掉。

### 连接参数（本地文件，不入库）

连接参数不写进源码。仓库里只有占位模板 `Resources/CloudConfig.example.json`；
真实凭据放在本地文件，`BuiltinCloud` 按这个顺序查找：

1. `~/Library/Application Support/Guckey/CloudConfig.json`（推荐）
2. App 包内 `Contents/Resources/CloudConfig.json`（仅限私有测试包；不要装共享 Secret）

```bash
mkdir -p ~/Library/Application\ Support/Guckey
cp Resources/CloudConfig.example.json ~/Library/Application\ Support/Guckey/CloudConfig.json
chmod 600 ~/Library/Application\ Support/Guckey/CloudConfig.json
# 然后填入 appID / appSecret / link / tableID
```

两个文件都找不到时全部留空 —— App 正常启动，只是云端库显示「未配置」，
也可以在「云端库 → 高级设置」里直接填（Secret 存 Keychain，优先于本地文件），改乱了点「恢复内置」。

> 换一张表 / 换一个应用时才需要动这些（有云端库管理权限的人操作）：
>
> 1. 一个能访问这张表的应用（应用 ID + 应用密钥）；
> 2. 该应用已被添加为这张表的协作者 —— 否则接口返回成功但 `items` 是空的；
> 3. 把应用 ID / 密钥 / 表格链接 / 数据表 ID 填进本地 `CloudConfig.json`（或「高级设置」）。
>
> 第 2 步最容易漏。漏了不会报错，看起来像「数据没导进去」，其实是应用根本没被授权访问这张表。

### 同步策略

- **全量拉取**：云端接口不提供 `updated_at > cursor` 这类增量过滤。曲库是几百条量级，
  一次 500 行、通常 1 个请求就够，所以每次同步都整体覆盖本地缓存；
- **完整结果才替换**：只有分页完整、没有非法记录时才原子替换本地缓存；
  空结果或不完整结果会保留旧缓存，避免权限/字段异常把正确调性清空；
- **顺带清理**：完整同步时，不在本次结果里的 `record_id` 会被 `pruneCloud` 删掉 ——
  你在表里删了一首歌，本地缓存不会继续拿旧调性去命中；
- 查询仍然只读本地 SQLite，切歌不发任何网络请求。

**在云端表里改完之后**：Guckey 不会实时监听，需要点一次「云端库 → 全量刷新」，或重启 Guckey（启动时会自动拉一次）。
另外本地「手动记录」（`manual_keys`）优先级仍然高于云端 —— 如果某首歌你曾在 Guckey 里手动确认过基调，
云端改它不会生效，得先在「设置」里清掉那条手动记录。

---

## 4. MIDI CC 输出

| 用途 | 默认 CC | 说明 |
|---|---|---|
| Root / 基调 | `CC#20` | 12 档等分到低/高档之间，档位取区间正中；逐音级可覆盖 |
| Scale / 调式 | `CC#22` | 按插件调式列表等分，Major / Minor 落在各自那一项 |
| 电音强度 | `CC#24` | 0–100% → 0–127，可反转；独立于宏控制 |

### 多轨控制（v1.4.0 起）

Studio One 的外部设备 / Control Link 按 **CC 编号** 学习，同一组 CC 只能绑到一条轨道的宏旋钮上；
多通道广播在真机上不如「单通道 + 不同 CC 编号」稳。所以同一条修音插件挂在多条轨道时，
**每条轨道用一组独立编号的 CC**，Guckey 把相同的数值同时发给所有已启用的组：

| 轨道 | Root | Scale | 强度 | 默认状态 |
|---|---|---|---|---|
| 轨道 1 | `CC#20` | `CC#22` | `CC#24` | 始终启用（原有配置） |
| 轨道 2 | `CC#30` | `CC#32` | `CC#34` | 默认关闭 |
| 轨道 3 | `CC#40` | `CC#42` | `CC#44` | 默认关闭 |
| 轨道 4 | `CC#50` | `CC#52` | `CC#54` | 默认关闭 |
| 轨道 5 | `CC#60` | `CC#62` | `CC#64` | 默认关闭 |

- 在「MIDI 映射 → 多轨控制」里选「同时控制的轨道数」（1–5），或逐条开关；每个扩展组的三个 CC 编号都能改。
- 档位数、Major/Minor 落点、逐音级校准 **所有轨道共用一份**（各轨只有 CC 编号不同，数值完全相同），不用重复校准。
- 每条扩展轨道行末有「扫动 MIDI CC」按钮：一次依次扫动该轨道的 Root → Scale → 强度三条 CC（各扫满 0–127 后回到当前值），用于在 Studio One 里逐个旋钮做 MIDI 学习；有未保存的映射改动会先保存再扫。
- 「宏控制」页的扫动按钮不再显示具体 CC 编号，按用途命名为「扫动 Root 旋钮 / 扫动 Scale 旋钮 / 扫动强度旋钮」（悬停可看当前轨道的 CC 编号）；多轨时用「扫动目标」选择要扫哪条轨道。
- 已启用轨道里出现重复 CC 编号时，映射页会给出橙色警告（同一个 CC 无法分别控制两条轨道）。
- 只按配置的通道单通道发送（不做多通道广播）。
- 去重缓存按 CC 编号分桶：运行中新启用一条轨道，下一拍会自动补发它的 CC，不用等换调。

调式列表按「修音插件」自动匹配（计算方式始终是等分取第 N 项，预设只负责填好档位数与落点）：

| 插件 | 调式总数 | Major | Minor |
|---|---|---|---|
| Auto-Tune Pro (9/X) | 29 | 第 1 项 | 第 2 项 |
| Auto-Tune Pro 11 | 15 | 第 2 项 | 第 3 项 |
| Auto-Tune Advanced | 15 | 第 2 项 | 第 3 项 |
| Auto-Tune (2026) | 15 | 第 2 项 | 第 3 项 |
| Waves Tune Realtime | 44 | 第 3 项 | 第 4 项 |
| Topline Vocal Tune | 10 | 第 2 项 | 第 3 项 |

不在列表里的插件选「自定义」（列表最后一项），手动填总数（默认按第 2 / 第 3 段）。Auto-Tune Pro 11 与 Auto-Tune (2026) 的调式列表结构完全相同（15 项，Major 第 2 / Minor 第 3）。

- 始终**单通道**发送（默认通道 1，可在映射里改）；不做多通道广播。
- 每条 CC 默认连发 2 次（间隔 25 ms），对「同值 CC 不响应」的链路更稳；新调性、重申、暂停或扫动都会取消尚未执行的旧补发批次，避免旧值覆盖新值。
- 心跳每 2 秒检查一次，值未变化时默认是空操作；每 15 秒强制重申一次当前值（DAW 重连时自动接回）；「重申当前基调」走强制路径，会取消旧补发并重发当前值。

### Studio One 配置（一次性）

1. Guckey 已创建虚拟源 `Guckey`（设置页可改名）。
2. Studio One → 选项 → 外部设备 → 添加 → 新建键盘：名称 `Guckey`，接收自 `Guckey`，MIDI 通道勾选「MIDI 映射」里实际配置的 Root/Scale 通道（默认 1）；若强度通道不同，再为强度配置对应通道。
3. 宏控制面板里对旋钮做 MIDI 学习，同时点 Guckey「扫动 Root 旋钮」。
4. 新建空旋钮 → 添加目标 = 插件的 Scale 参数 → 点「扫动 Scale 旋钮」学习。
5. 对插件 Key / Scale 确认一次「添加目标」映射。
6. 强度：空旋钮 → 添加目标 = Speed/Retune → 点「扫动强度旋钮」学习。
7. 用「宏控制」页的 ± 微调校正 12 个音级与 Major/Minor。
8. **多轨（可选）**：在「MIDI 映射」页把「同时控制的轨道数」调到实际轨道数；每条轨道复制一套宏旋钮，点该行的「扫动 MIDI CC」（依次扫 Root → Scale → 强度），按顺序逐个旋钮学习。

> 为什么绕开插件直连：Studio One 7 的**插入效果器收不到 MIDI**（真机实测）；宏旋钮是宿主参数，能被外部控制器学习，所以链路走 `CC → 外部设备 → 宏旋钮 → 插件参数`。

---

## 5. 构建 / 运行 / 打包

```bash
swift build --disable-sandbox                 # Debug
swift test  --disable-sandbox                 # 单元测试（159 项）
./Scripts/build_adapter.sh                    # 编译 MediaRemote 适配器（首次打包前跑一次）
./Scripts/package_dmg.sh                      # 产出 Guckey-<version>.dmg（开发签名，未公证）
BETA_SUFFIX=beta.1 ./Scripts/package_dmg.sh   # 可选：输出带 -beta.1 后缀的测试包
open "../Guckey-<version>.dmg"
```

- `--disable-sandbox`：SwiftPM 生成 manifest 时偶发 `sandbox_apply` 失败，与本工程代码无关。
- 打包脚本从 `Resources/Info.plist` 读版本号，产出 `Guckey-<version>.dmg`（v1.4.2 即 `Guckey-1.4.2.dmg`）；`BETA_SUFFIX=beta.1` 可加测试后缀。主 App、VoxMinus、MediaRemote adapter 都会做 universal 架构与签名校验。
- 公开发布使用 `RELEASE_MODE=1 HARDENED_RUNTIME=1 SIGN_IDENTITY="Developer ID Application: …"`，并提供 `NOTARYTOOL_PROFILE` 或 Apple ID 应用专用密码；release 模式缺证书/公证条件会直接失败，不会静默降级。
- `build_adapter.sh` 的产物在 `Resources/MediaRemoteAdapter/`（不入库）；`package_dmg.sh` 缺它会**继续打包**并打印警告，
  只是 App 内「媒体来源」会自动降级到 AppleScript / 窗口标题。

### 调试

```bash
.build/debug/Guckey -vta.detector.demo YES   # 演示模式：假曲目 + 假检测，走完整三级链路

# swift build 直接跑时，适配器从 App Support 找；先装一份
./Scripts/build_adapter.sh --install

# 发布前自检：App 在 N 秒后走正常退出流程，用来确认常驻 perl 子进程被回收
GUCKEY_SELFTEST_QUIT_AFTER=15 /Applications/Guckey.app/Contents/MacOS/Guckey
pgrep -lf mediaremote-adapter.pl             # 应当没有任何输出
```

---

## 6. 伴奏消音：Guckey VoxMinus

悬浮窗的「伴奏消音」按钮（`mic.slash` 图标）是一个**开关**：点亮就消音、熄灭就让插件旁路。
安装与说明面板在菜单栏 `Guckey → 伴奏消音插件…`，负责把随 App 打包的 VST3 拷到
`~/Library/Audio/Plug-Ins/VST3/`。

**开关怎么传到宿主里的插件**：宿主的插入效果器收不到 MIDI，走不了 CC。
Guckey 往 `~/Library/Application Support/Guckey/voxminus.state` 写 `1` / `0`，
并定期刷新文件 mtime；插件后台线程每 100 ms 读一次（音频线程只读一个 atomic，不做 IO）。
文件超过 15 秒没有更新即视为 Guckey 已退出/崩溃，插件恢复常开，避免关闭 Guckey 后永久旁路。
不需要 MIDI 学习、不需要宿主配合、也不需要辅助功能权限。

安装面板会先校验 universal 架构与代码签名，再通过临时副本 + 备份 + 原子 swap 安装；失败会回滚旧版。

**插件是独立的效果器**，不参与 Guckey 的音频链路 —— 它插在宿主里放伴奏的那条轨道上，
就地做中置声道消除。所以：

- 延迟 = 0（逐采样 IIR，无前瞻、无分块，只有宿主自己的 buffer）
- 不需要虚拟声卡，不需要改系统输出
- Guckey 本身仍然只发 MIDI，不碰音频渲染

| 参数 | 默认 | 说明 |
|---|---|---|
| 消音强度 | 85% | 0 = 原样，100 = 完全压掉居中成分 |
| 低频保护 | 240 Hz | 这以下完全不动。鼓的「力量感」在 150–300 Hz，太低会把鼓削软 |
| 高频柔化 | 开 | 侧信号 6.5 kHz 以上搁架衰减 4.5 dB，人声走了镲片会刺 |

**重建公式必须是减法** `L' = L - k·M`。早期版本写成 `L' = g·M + (2-g)·S`，
而 `S` 本来就在 `L = M + S` 里，多加一份等于把侧信号放大到 2.4 倍 ——
听感就是「薄、空、高频刺」。这是本插件踩过最大的坑。

三段分频：低频（< 保护点）不动 / 中频（保护点…10 kHz）按强度全消，人声的都在这段 /
高频（> 10 kHz）只消 55%，留一点空气感免得镲片孤立。
低频保护用 8 阶 LR 而不是 4 阶：4 阶在 240 Hz 分频时，180 Hz 的鼓已经被削掉 2.4 dB。

**适用与不适用**：人声站在正中间的流行 / 翻唱有效；偏左偏右的老录音、现场版无效
（中间声道里根本没有歌声）。硬声像乐器会以反相出现在左右两侧，这是 M/S 数学的必然结果。

源码在仓库 `VoxMinus/`（JUCE 8 + 纯 C++ DSP 内核）。`tests/dsp_test.cpp` 不依赖 JUCE / DAW，
可直接验证 DSP：`clang++ -std=c++17 -O2 tests/dsp_test.cpp -o /tmp/vox_test && /tmp/vox_test`（10 项）。

参数 click 手工回归：在 DAW 中循环播放一段持续和弦，录制输出的同时把「低频保护」从 80 Hz 缓慢扫到 450 Hz，再快速来回切换；监听是否出现咔哒/爆音。当前分频系数在音频线程做约 5 ms 插值，正常不应听到明显瞬态。

```bash
./VoxMinus/Scripts/build_and_install.sh            # 编译 + 装到 VST3 目录 + 同步到 Resources/VoxMinus
./VoxMinus/Scripts/build_and_install.sh --no-install   # 只编译
```

构建脚本强制 `arm64 + x86_64`，并在安装前执行 `lipo -verify_arch` 与 `codesign --verify --deep --strict`。

> JUCE 8 采用 **GPLv3 / 商业双许可**。分发编译产物属于「分发」，需要让插件遵守 GPLv3，
> 或取得 JUCE 商业许可。仅自己使用不受影响。

---

## 7. 权限

| 权限 | 何时需要 |
|---|---|
| 屏幕录制 | 模式 B（ScreenCaptureKit 系统音频）首次运行 |
| 麦克风 | 模式 A（麦克风 / 线路输入） |
| 自动化（Apple Events） | 仅在自动降级到 AppleScript 时，从 Music / Spotify 读取曲目 |
| 辅助功能 | 不需要。媒体接入走 perl + 管道；屏幕录制仅用于模式 B 的系统音频捕获 |

音频只进 DSP，不录制、不上传、不进入输出链路。

---

## 8. 已知限制

- **MediaRemote 是私有框架**，通过 `dlopen` 使用。macOS 15.4+ 直连失效（返回空字典 / Code 3），
  v1.3.4 起改由 `perl` 托管 `MediaRemoteAdapter.framework` 代读（见 §1「媒体接入」）。
  这条路径本质是**租用 Apple 签名进程**，Apple 一旦收紧会再次失效 —— 届时会自动回退到
  AppleScript / 窗口标题，功能降级但不崩。
  （踩坑记录：block 必须存成类的存储属性，否则 Debug 构建会崩 `non-escaping closure has escaped`。）
- **窗口标题兜底**无法确定歌手/歌名顺序，靠反向键与模糊匹配兜住，个别歌曲可能匹配不到，用一次手动更正即可永久修正。
- 云端只读：Guckey 启动时全量拉一次，云端表里的改动要点「云端库 → 全量刷新」才生效；
  本地 `manual_keys` 优先级高于云端，被手动确认过的歌要清掉那条记录才会跟随云端。
- Studio One 宏旋钮映射需手动配置一次；本工具只能验证 CC 有没有被驱动（扫动 + 校准面板），无法代劳宿主的映射对话框。
- AI 检测用的是自研 DSP（Accelerate），未引入 Essentia / aubio 二进制；纯音乐、强打击乐、无贝斯的编曲置信度会偏低，此时提高「窗口长度」或降低「置信度下限」。

---

开发者：顾初 · Copyright © 2026 顾初. All rights reserved.
