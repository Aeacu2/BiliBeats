# BiliBeats

基于 Flutter 开发的哔哩哔哩音频播放器，支持逐字同步歌词与离线缓存。

## 下载与安装

- **[最新版本](https://github.com/Aeacu2/BiliBeats/releases/latest)**

发布版本支持 Android、iOS 和 macOS。仓库保留 Windows、Linux 和 Web 的 Flutter 工程骨架，这三个平台没有发布构建，播放和本地资料库功能也未完成适配。

---

### Android 安装

1. 在 Latest Release 页面下载 `bilibeats-x.x.x-arm64-v8a.apk` 安装包。
2. 在 Android 设备上打开下载的 `.apk` 文件（需 Android 7.0 及以上版本）。
3. 如系统提示，请在系统设置中允许"安装未知来源应用"以完成安装。

> 自 6.0.0 之后的版本起，应用包名由 `com.bilibeat.bilibeat` 更改为 `com.bilibeats.app`。
> 系统会将其视为另一款应用：旧版本不会被覆盖升级，资料库亦不会迁移，请卸载旧版本后重新安装。

#### BiliBeta 实验版

BiliBeta（`com.bilibeats.app.beta`）可与正式版同时安装，各自保留资料库。在播放页点麦克风图标可开始跟唱录音，在「设置 → 我的录音」可试听或导出。

```bash
tool/fetch_song_model.sh
flutter pub get --enforce-lockfile
ORG_GRADLE_PROJECT_bilibeatsBeta=true flutter build apk --release --no-pub --flavor beta --target-platform android-arm64
adb install -r build/app/outputs/flutter-apk/app-beta-release.apk
```

#### 小米 MIX Flip 外屏

在「设置 → 外屏 → 应用管理」中添加 BiliBeats（是否列出由 HyperOS 决定）。从外屏打开后，点底部迷你播放器进入播放页。窄窗口会显示紧凑版播放页，可查看封面和同步歌词、拖动进度和切歌。

在测试设备上，可用[小米开发指南](https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2026)提供的 ADB 命令临时开放外屏启动：

```bash
adb shell wm dump -setForceDisplayCompatMode com.bilibeats.app/.MainActivity allowstart
```

执行后，从最近任务移除 BiliBeats，再到外屏应用管理添加。重启手机后临时设置失效，也可将命令末尾的 `allowstart` 改为 `clear` 主动恢复。

---

### iOS 安装

BiliBeats 未上架 Apple App Store，发布构建以未签名归档包（`bilibeats-x.x.x-unsigned.ipa`）形式提供。iOS 安装前需使用个人开发者证书进行签名（需 iOS 15.0 及以上版本）。

#### 方式一：通过 AltStore 安装（推荐）

AltStore 支持本地安装，并可通过 Wi-Fi 自动续签后台证书。

1. **安装 AltServer**：在 macOS 或 Windows 上从 [altstore.io](https://altstore.io) 下载并运行 AltServer。
2. **部署 AltStore 至设备**：
   - 通过 USB 连接 iOS 设备至电脑，并确认设备信任。
   - 点击菜单栏或系统托盘中的 AltServer 图标，选择 `Install AltStore`，再选择已连接的 iOS 设备。
   - 使用 Apple ID 登录以签发免费开发证书。
3. **信任描述文件**：在 iOS 设备上进入 `设置` > `通用` > `VPN 与设备管理`，在"开发者 App"下找到您的 Apple ID 并选择`信任`。
4. **安装 BiliBeats**：
   - 使用 iOS 设备上的 Safari 下载 `bilibeats-x.x.x-unsigned.ipa`。
   - 打开 AltStore，进入"我的 App"页面，点击 `+` 图标并选择已下载的 `.ipa` 文件。
   - *自动续签*：只要主机电脑与设备处于同一 Wi-Fi 网络且保持运行，AltServer 会自动续签 7 天有效期的证书。

#### 方式二：通过 Sideloadly 安装

Sideloadly 是一款基于桌面端的直装工具，可通过 USB 直接安装已签名安装包。

1. **安装 Sideloadly**：在 macOS 或 Windows 上从 [sideloadly.io](https://sideloadly.io) 下载并安装 Sideloadly。
2. **部署安装包**：
   - 通过 USB 连接 iOS 设备至电脑。
   - 启动 Sideloadly，将 `bilibeats-x.x.x-unsigned.ipa` 拖入应用窗口。
   - 在 `Apple Account` 一栏输入您的 Apple ID，点击 `Start` 开始签名安装。
3. **信任描述文件**：安装完成后，在 iOS 设备的 `设置` > `通用` > `VPN 与设备管理` 中信任与您 Apple ID 关联的证书。

## 签名（Android）

发布构建使用 `android/key.properties` 中的密钥进行签名。首次构建前请执行以下命令生成：

```bash
tool/make_keystore.sh
```

请务必妥善备份 `android/bilibeats-release.jks` 与 `android/key.properties` 两个文件，且切勿提交至仓库（两者均已被 gitignore 排除）。密钥一旦丢失将无法找回——更换密钥将无法对既有安装进行升级。

如缺少上述文件，构建将回退使用调试密钥并给出警告。可使用以下命令核验实际发布产物所使用的签名：

```bash
apksigner verify --print-certs build/app/outputs/flutter-apk/app-release.apk
```

## 构建

```bash
tool/build_release.sh          # Android（默认）
```

```bash
tool/build_release.sh ios
```

```bash
tool/build_release.sh all
```

**Android** — 单一混淆构建的 **arm64-v8a** APK。项目已永久放弃 32 位架构；ARM 笔记本（Apple Silicon、Windows on ARM）同样使用 arm64-v8a，因此该构建可覆盖上述全部设备。**需要 JDK 21 及以上版本**——AGP 内置 lint 在 JDK 17 下会因 `NoSuchMethodError` 失败，报错信息与 Java 版本无关，难以排查。

**iOS** — 混淆构建的**未签名 .ipa**。本应用未注册 Apple Developer 账号，因此无法上架 App Store；请通过 AltStore / Sideloadly / 自有描述文件签名安装，即以您自己的身份为其签名。构建需 macOS 及 Xcode，支持 iOS 15 及以上版本。

iOS 工程**不依赖 CocoaPods**。本项目使用的全部插件均自带 `Package.swift`，已通过 Swift Package Manager 完成集成，并有意删除了 `ios/Podfile`——残留的 Podfile 会导致构建在未安装 CocoaPods 时报错。若未来某个插件仅支持 Pods 集成，请使用 `flutter create .` 重新生成 Podfile，并在本文件中说明。

Android 构建使用 Flutter 选定的 JDK。可用 `flutter config --jdk-dir=/path/to/jdk` 指定路径。Android 发布脚本也需要 Python 3。

发布脚本将安装包及配套的 Dart 符号一同归档到 `symbols/<版本号+构建号>/<平台>/`，并拒绝覆盖已有的平台归档。若 `all` 构建中途失败，可单独构建尚未归档的平台。使用 `ALLOW_UNTAGGED=1` 的开发构建将安装包和符号写入 `symbols/dev/<平台>/`。解析发布版崩溃堆栈时，请使用与安装包一同归档的符号：

```bash
flutter symbolize -i trace.txt -d 'symbols/<版本号+构建号>/android/app.android-arm64.symbols'
```

（iOS 崩溃堆栈使用 `ios/app.ios-arm64.symbols`，macOS 使用 `macos/` 下对应架构的符号。）

## 备份资料库

在设置中打开「资料库备份」，选择「保存备份文件」。`.bilibeats` 文件包含歌单、已下载的音频（包括导入的本地歌曲）、自选封面与已保存的歌词。可在另一台设备上选择「从文件恢复」。恢复会先检查备份完整性，再合并到设备上的资料库，保留已有歌曲、歌单名称和已保存歌词。备份文件的大小主要取决于音频数量。

原有的剪贴板导出仍可用于快速迁移在线歌曲和歌单。备份文件不包含 B 站登录信息、播放历史或应用设置。

## 开发

日常开发需要 Flutter 3.47.0 或更新版本。当前锁定的依赖需要 Dart 3.13.0 或更新版本，CI 使用 Flutter 3.47.7。

```bash
flutter analyze   # 静态检查（未使用的成员与死代码在本项目中按错误处理）
flutter test      # 单元测试与 widget 测试
```

调整界面后，可在无设备的情况下将主要页面渲染为图片（输出至 `build/screens/`，需 macOS 自带的中文字体）：

```bash
flutter test test/render_screens.dart --update-goldens
```

代码结构、约定与注意事项见 [CLAUDE.md](CLAUDE.md)。`docs/archive/` 中为历史评审与旧版功能清单，仅供查阅，不再维护。

歌曲识别的回归语料（真实 B 站视频的标题等信息）与模型训练数据仅保存在开发者本机，
不随仓库发布；依赖它们的测试在缺少相应文件时自动跳过。

推送至主分支或提交 PR 时，GitHub Actions 会运行静态检查和离线测试，通过后为三个发布平台构建混淆包。同一分支或 PR 有新提交时，CI 会取消正在运行的旧任务。CI 固定使用 Flutter 3.47.7 和锁定的 Dart 依赖。

## 发布流程

```bash
tool/release.sh patch "修复了某某问题"   # 或 minor / major，可跟多条说明
```

脚本会一次性完成：提升 `pubspec.yaml` 版本号与构建号、在 `CHANGELOG.md` 顶部插入条目、
提交并打 `vX.Y.Z` 标签。它**不执行构建**——随后运行 `tool/build_release.sh all`，
并从各平台归档中取出安装包与对应的符号，一同附加到 GitHub Release。
脚本要求工作区干净，确保发布提交只包含版本变更本身。

## 免责声明

- **仅供学习交流**：本项目为个人非商业性质的开源技术研究与学习项目，旨在探索 Flutter 跨平台媒体播放及本地音频管理技术。
- **版权声明**：音视频内容、原声配乐、视频封面、弹幕及歌词等元数据之知识产权均归属哔哩哔哩（Bilibili）平台及原 UP 主 / 版权所有方。
- **纯客户端无托管**：本项目不设立、不运营任何集中式云端中转服务器或音视频转存托管服务；所有搜索、解析与音频下载均由用户设备本地直连完成。
- **无破解与商业化**：本项目本身不以商业牟利为目的，不内置任何广告、付费会员或赞助内购，亦不包含任何破解大会员付费内容、绕过付费音乐包或违规盗播功能。
- **合规使用**：请在遵守所在地法律法规及平台服务协议的前提下合理使用。因非正常使用或二次分发造成的任何版权纠纷与法律责任，均由使用者自行承担，与本项目开发者无关。

## 许可证

本项目基于 [GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE) 开源。
