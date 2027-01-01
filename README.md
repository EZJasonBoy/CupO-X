<div align="center">

<img src="docs/assets/logo.svg" width="56" height="56" alt="CupO-X" />

# CupO-X

为 macOS · Windows · iOS · Android · Android TV 打造的全平台极简影院端

</div>

> [!IMPORTANT]
> **首次上手必看（4 条高频避坑）**
> 1. **电视 / 盒子怎么选 APK**：海信 / 小米 / 当贝等**老款 32 位系统 Android TV** 请下载 `CupO-X-v*-android-armeabi_v7a.apk`（选错 `arm64_v8a` 会提示解析失败 / 应用未安装；已开启 V1+V2 双重签名加固小米旧电视兼容性）；新款手机与 64 位 TV 盒子下载 `arm64_v8a.apk`。
> 2. **为什么打开没有片源 & 10 秒扫码导源**：公开版为纯净开源空壳，**0 内置影视/直播源**；首次打开后在**首页 / 搜索 / 直播 / 设置**点击「**手机扫码导源**」，手机连同一 Wi-Fi 扫码即可 10 秒推送 **CatVodOpen 猫源 (`.js`)**、TVBox JSON 订阅、网盘站或 M3U / TXT 直播源（原生兼容 UTF-8 与 GBK 编码）。
> 3. **Android / TV 端源格式说明（不支持 `.jar` 与 Node 后端包）**：CupO-X 移动端与 Android TV 推荐导入 **苹果 CMS（MacCMS JSON）接口、纯 `.js` 猫源（CatVodOpen / DRPY）或网盘站点源**；需要本地 `Node.js` 运行时拉起的 CatPaw 聚合服务包仅限桌面端（macOS / Windows）使用；若确实需要运行传统 Android `.jar`（`.dex`）加密爬虫源或 2GB 小内存老电视专属优化，请移步隔壁原生 Android TV 仓库 **[kbykb/CupO](https://github.com/kbykb/CupO)**。
> 4. **老版本升级提示（固定正式签名）**：`v1.0.19+` 起 Android / TV 端已启用**永久固定正式签名**；若您之前安装过 `v1.0.18` 及更早版本，首次升级需**先卸载旧版安装一次**，后续全版本均支持在「设置 → 检查更新」经国内加速镜像一键覆盖更新。

<p align="center">
  <img src="docs/assets/01_hero_cover.png" alt="CupO-X 全端影院视图" width="100%" />
</p>

## 设计理念与核心特性

CupO-X 是 [CupO](https://github.com/kbykb/CupO) 家族的现代全平台统一版本，基于 **Flutter + `media_kit`（`libmpv`）** 一套代码构建五端原生体验，保留纯正的网飞风大屏影院美学与 4K 硬解实力。

- **五端自适应单壳交互**：桌面端与 Android TV 采用可折叠毛玻璃左栏，支持鼠标悬停、键盘快捷键与遥控器方向键游走；iPhone 与 Android 手机自动切换为底部磨砂导览栏与沉浸竖屏布局。
- **剧照舞台与三向云雾羽化**：右上角 16:9 剧照舞台结合左、下、角三向 100% 丝滑羽化渐变融入 `#0A0B0E` 黑曜石画布，悬停或聚焦海报实时切换高清剧照。
- **原生 `libmpv` 4K 硬解播放器**：全平台原生硬解 MKV / MP4 / M3U8 / H.265 10-bit 4K 原盘，支持自定义 HTTP 请求头透传、多音轨切换、内封与外挂字幕、倍速、精准断点续播。
- **原生支持全平台猫源（CatVodOpen / TVBox `.js` Spider）引擎**：五端零重型 C++ FFI 膨胀（iOS/macOS 直调系统 `JavaScriptCore`、Android/TV 走离屏 `WebView` 桥接、桌面/Windows 自动使用本机 JS 执行器并内置纯 Dart 轻量引擎兜底）；原生兼容 `{"video":{"sites":[...]}}` 与相对路径 `.js` 解析、ESM `import` 递归内联、`req()` 走 DoH 直连、`pdfa`/`pdfh`/`pd`、`CryptoJS`（AES/MD5/SHA）与 `local` 存储；猫源返回夸克/UC/百度网盘或 `push://` 链接时自动联动 4K 多线程直链代理播放。
- **跨平台多源与三盘 4K 极速直链引擎**：内置标准苹果 CMS（JSON / XML）、TVBox JSON 订阅解析、通用 MacCMS 网盘目录站（HTML，全格式抓链与 JS 转义解码）及 M3U / TXT 直播源，支持手机扫码局域网推送与 JSON 导入；支持夸克官方扫码、UC 4K 直链与**零 AppKey 百度网盘双通道引擎**（官码直扫 / 粘贴 Cookie / 局域网推流，自动转存 `/CupO_Temp` 并定期清理；SVIP 走 PC P2SP 协议解锁 `sl=0` 区域高速 CDN + 16 路多镜像条带并发原画，普通/VIP 自动切换官方免限速 `M3U8_AUTO_1080` HLS 代理并自动剥离前置广告）；全站海报卡角标清晰区分 `直连 / 网盘`，详情页线路与芯片自带 `[百度] / [夸克] / [UC]` 一眼辨源标签。
- **免 Key 豆瓣高清剧照与可选 TMDB**：开箱免配置拉取豆瓣横版高清剧照、评分与简介，本地 30 天磁盘缓存；填入个人 TMDB Token 后可进一步解锁 1080P 剧照与透明 ClearLogo。
- **拼音首字母实时联想搜片**：在搜索栏输入 2 位及以上拼音首字母（如 `QYN`、`SHWJ`），结合本地片单匹配与直连在线联想接口实时浮现中文片名胶囊，遥控器方向键点选即刻聚搜并落焦首张海报。
- **0.1 秒本地快照秒开**：基于 Stale-While-Revalidate 本地快照缓存，冷启动瞬间呈现首页海报墙，随后后台静默刷新。

## 界面预览

![片库影院墙](docs/assets/02_browse_theater.png)
<sub>片库影院墙 — 顶部频道胶囊与海报墙联动，悬停或聚焦实时切换右上角剧照舞台。</sub>

![无小窗全屏沉浸详情](docs/assets/03_detail_cinema.png)
<sub>全屏沉浸详情页 — 摒弃预览小窗，以全幅羽化剧照承载评分、简介、多线路与分段选集。</sub>

![单壳多源实时聚合搜片](docs/assets/04_search_hub.png)
<sub>单壳聚合搜片 — 多站源并发检索，4K 网盘源自动置顶，点击直入详情并保留当前结果。</sub>

## 选型说明：CupO-X 还是 CupO？

| 版本 | 适用设备与场景 | 源生态支持 |
| --- | --- | --- |
| **CupO-X（本仓库）** | macOS、Windows、iPhone / iPad、Android 手机与高配 64 位 Android TV / 盒子 | **全平台猫源 CatVodOpen (`.js`)**、4K 网盘目录站（夸克 / UC / 百度）、苹果 CMS JSON/XML、TVBox JSON 订阅、M3U/TXT 直播 |
| **[CupO](https://github.com/kbykb/CupO)** | 老旧 32 位 / 2GB 小内存 Android TV（如早期智能电视） | 完整兼容传统 Android 专属 `.jar`（`.dex`）加密爬虫源及低内存原生 Media3 优化 |

## 下载与安装

前往 [GitHub Releases](https://github.com/kbykb/CupO-X/releases) 下载对应平台安装包：

| 平台 | 安装包 | 说明 |
| --- | --- | --- |
| **macOS (Apple Silicon)** | `CupO-X-v1.0.22-macos-arm64.dmg` | 拖入「应用程序」即可使用（首次运行若提示未公证，右键选择打开或在系统设置中放行） |
| **Windows (x64)** | `CupO-X-v1.0.22-windows-x64.zip` | 便携免安装版，解压后直接运行 `CupO-X.exe` |
| **iPhone / iPad (iOS)** | `CupO-X-v1.0.22-ios-unsigned.ipa` | 纯净无签名 IPA，可使用自签工具（如 LCSign / AltStore / TrollStore）安装 |
| **Android 手机 / 64 位 TV** | `CupO-X-v1.0.22-android-arm64_v8a.apk` | 独立包名 `com.cupo.x`，自带电视桌面横幅，可与 `CupO` 并存 |
| **Android 32 位兼容（老电视必选）** | `CupO-X-v1.0.22-android-armeabi_v7a.apk` | 适用于海信 / 小米 / 当贝等 32 位 Android TV 及旧设备（含 V1+V2 双签名兼容） |

- **空壳说明**：CupO-X 为纯本地播放器与界面壳，不内置、不提供任何影视或直播源；首次使用请在「设置」通过订阅链接、粘贴 JSON 或手机扫码局域网推送导入配置，或扫码绑定个人网盘。

## 从源码构建

### 环境要求

- Flutter `3.24+`（推荐最新 `stable`）与 Dart SDK
- macOS / iOS：Xcode + CocoaPods
- Android：JDK 21 + Android SDK
- Windows：Visual Studio 2022（Desktop development with C++）

### 常用命令

```bash
flutter pub get
flutter analyze
flutter test

# macOS Release
flutter build macos --release

# Windows Release
flutter build windows --release

# iOS Unsigned Release
flutter build ios --release --no-codesign

# Android Split APKs (手机 & Android TV)
flutter build apk --release --split-per-abi
```

## 致谢与协议

感谢 [Flutter](https://flutter.dev)、[media_kit / libmpv](https://github.com/media-kit/media-kit)、[FongMi/TV](https://github.com/FongMi/TV) 及相关开源社区的优秀基础设施，感谢 [LINUX DO](https://linux.do) 社区的交流与支持。

本项目遵循 [MIT License](LICENSE) 开源协议发布。

## Star History

<a href="https://www.star-history.com/#kbykb/CupO-X&Date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=kbykb/CupO-X&type=Date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=kbykb/CupO-X&type=Date" />
   <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=kbykb/CupO-X&type=Date" />
 </picture>
</a>
