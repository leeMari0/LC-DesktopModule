# 调研结论（2026-12-29）

## 有没有现成项目做这件事

没有找到完全对口的：中英文 + GitHub 关键词（LC 模块批量桌面图标 /
mobileconfig / Web Clip / 选择 App 到桌面）均无「在 LC 内列出全部客体
App、多选、批量生成系统主屏幕图标」的模块。最接近的：

- 官方 LiveContainer：逐个 App 长按「添加到主屏幕」（Launch App
  快捷指令 / Launch URL / App Clip 描述文件三选一），无批量、无多选。
- boshao1996/LC-iOSNative、LCGridLayout：LC 内部桌面/网格 UI，
  不是系统主屏幕图标。
- RainHuih/LCAppUpdater、HHYWYH/LC-SourcesPlus：在 LC 内列已装 App
  查更新/浏览源，不生成桌面图标。
- SideRelay（外部 Docker 服务）：可批量打包 Web Clip 描述文件，
  但靠外部服务器 + Tailscale，不是 LC 模块。

可复用件与许可：LCAppUpdater 为 MIT（可复用需保留声明）；boshao1996
两项目 AGPL-3.0（抄代码则本模块须 AGPL）；HHYWYH/LC-SourcesPlus 无
LICENSE（只可学模式，不可抄）。本脚手架为 clean-room 实现，只用公开
API + LC 文档化数据布局，未复制上述代码。

## 数据布局（LC 源码）

- 私有 App：`Documents/Applications/<X>.app/`，内含 `Info.plist`、
  `LCAppInfo.plist`（键含 `LCContainers`、`LCDataUUID`、`isHidden`、
  `isLocked`、`LCTweakFolder` 等）、图标缓存 `LCAppIconLight.png` /
  `LCAppIconDark.png`。路径定义 `LCPath`（LiveContainerSwiftUI/Utilities/Shared.swift），
  枚举在 LiveContainerSwiftUIApp.swift（扫 bundlePath + lcGroupBundlePath）。
- 数据容器：`Documents/Data/Application/<folderName>/`，folderName
  即启动 URL 的 `container-folder-name`；省略则用 `LCDataUUID` 默认容器。
- 共享 App（LC2 可见）：`<AppGroup>/LiveContainer/Applications/` +
  `.../Data/Application/`。App Group 路径经 `LCSharedUtils appGroupPath`
  / NSUserDefaults category `lcAppGroupPath` 解析，勿硬编码 group ID。
- 启动 URL 构造：`LCAppInfo.m generateWebClipConfigWithContainerId:iconStyle:`
  与 `LCAppBannerViewController.copyLaunchUrl()`。

## 宿主加载机制（版本分水岭 3.8.17 nightly，2026-12-27）

- ≤3.8.14：开发者设置 `LCLoadTweaksToSelf`，全局 `Documents/Tweaks/`
  根目录 dylib 经 TweakLoader 加载进宿主。全局目录只有 1 项时
  TweakLoader 跳过加载（TweakLoader.m 的 count<=1 判断），需 ≥2 项。
- 3.8.17+：Add-on 机制，dylib 放 `Documents/Tweaks/UIAddOns/`，
  设置 › 插件管理启用（`LCAddOnsEnabled` 默认开，单插件键
  `LCAddOnEnabled.<id>`），不再需要开发者注入开关；宿主加载时
  `guestAppInfo={LCTweakFolder:UIAddOns}`。全局目录同时迁往
  `Tweaks/global/`（issue #1826/#1832，UI 与加载路径曾不一致）。
- 无文档化 Add-on API：截至 2026-12-29 只有源码内未公开通道
  （`LCUITweakHelper` 类存在，方法表未公开；issue #1833 提议安装 API
  尚不存在；#1838 第三方插件被挡为用户报告、非官方政策声明）。
  故本模块不依赖 Add-on API：constructor 入口 + 悬浮按钮 overlay，
  两条加载路径都可用；标签页注册留作后续（需逆向 LCUITweakHelper）。

## 宿主守卫

现有模块收敛模式：runtime 探测 `NSUserDefaults(LiveContainer)`
category 访问器。宿主 ⟺ `isLiveProcess` 存在且 false、`isSideStore`
false、`lcGuestAppId` 空、`guestAppInfo` 除 `LCTweakFolder` 外无键、
`lcMainBundle.bundlePath == NSBundle.mainBundle.bundlePath`。
注意 Add-on 模式下 guestAppInfo 非空（见上），旧守卫因此在
3.8.17 失效（LCAppUpdater#39）。

## 描述文件投递

- LC 官方 App Clip 路线（LCAppListView.installMdm）：SFSafariViewController
  打开 `data:application/x-apple-aspen-config;base64,…`，用户在
  设置 › 已下载描述文件 安装。本模块照此，多 payload 一次装多个图标。
- 备选 localhost HTTP + Safari：Content-Type 必须
  `application/x-apple-aspen-config`（octet-stream 只会进文件 App，
  这正是此前 Muse 链接失败原因）；BariStore 同款。data: 路线更简单，
  无需保活服务器；SFSafariViewController 交接在个别 iOS 版本有争议
  报告，真机验证时留意，失败则切 localhost + 真 Safari。
- Web Clip：`FullScreen=true`（自定义 scheme 不经 Safari 询问；
  代价是 App 切换器可能留空卡片）、`IsRemovable=true`、图标 PNG
  ≤400×400、描述文件无需签名（安装有未签名警告）、删描述文件连带
  删全部图标、同 PayloadIdentifier 重装替换图标。
- 已下载未安装的描述文件 8 分钟后自动删除；一次只能挂一个。

## 构建

现有模块共性：GitHub Actions macos-15（或 -intel）runner、不钉 Xcode
版本、单条 clang `-dynamiclib`（ObjC 项目）或 XcodeGen+xcodebuild
（Swift 项目）、部署目标 iOS 15/16、产物 unsigned/ad-hoc、导入 LC 后
Sign。注意点：预留 ad-hoc 签名空间（否则 LC 重签 -67048）、链接
Security（否则 -67045）、勿预置 LC_RPATH（LC 会加，重复导致 dlopen
失败）。

## 来源

- https://github.com/LiveContainer/LiveContainer （本地副本 2026-12-11
  提交 5c4900e + 线上 3.8.17/3.8.18 issue #1826/#1832/#1833/#1838）
- https://livecontainer.github.io/docs/guides/tweaks
- https://livecontainer.github.io/zh-CN/docs/guides/add-to-home-screen
- https://github.com/RainHuih/LCAppUpdater （MIT）
- https://github.com/HHYWYH/LC-SourcesPlus （无 LICENSE）
- https://github.com/boshao1996/LC-iOSNative （AGPL-3.0）
- https://github.com/boshao1996/LC-SanHeYi （AGPL-3.0）
- https://github.com/barismd/BariStore/blob/main/docs/shortcut.md
