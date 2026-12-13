# 第三方组件：MediaRemote Adapter

本目录是 [`ungive/mediaremote-adapter`](https://github.com/ungive/mediaremote-adapter) 的源码副本，
**未做任何修改**，仅用于在 Guckey 打包流程中本地编译出 `MediaRemoteAdapter.framework`。

| 项 | 值 |
|---|---|
| 上游版本 | adapter 0.1.0（`CMakeLists.txt` `ADAPTER_VERSION`） |
| 拉取时间 | 2026-12-13（上游 `master`） |
| 许可证 | BSD 3-Clause，见同目录 `LICENSE`（Copyright © 2025 Jonas van den Berg and contributors） |
| 编译产物 | `Resources/MediaRemoteAdapter/`（不入库），由 `Scripts/build_adapter.sh` 生成 |

## 为什么用它

macOS 15.4 起 `mediaremoted` 只对 Apple 签名的进程返回「正在播放」信息，
第三方 App 直接 `MRMediaRemoteGetNowPlayingInfo` 会拿到空字典或
`Operation not permitted`（Code 3）。`com.apple.mediaremote.now-playing-read-access`
私有 entitlement 会被 AMFI / taskgated 拒绝（status 137），普通开发者签不进去。

该 adapter 的做法是：把自定义 framework 交给系统自带的 `/usr/bin/perl`
（Apple 签名，identifier `com.apple.perl`）去 `dlopen`，由它代为读取，再把结果以
JSON 行打到 stdout。Guckey 只负责拉起子进程并读管道。

## 分发注意

framework 与 perl 脚本随 Guckey 包一起分发，属于「分发第三方二进制 / 源码」，
需保留 `LICENSE`；`Resources/MediaRemoteAdapter/` 内的二进制品不入 Git 仓库，
由构建脚本按本目录源码重新生成。
