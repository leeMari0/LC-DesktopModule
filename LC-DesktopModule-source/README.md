# LCDesktopModule（LiveContainer 桌面图标模块）

LiveContainer 宿主模块（tweak dylib）：在 LiveContainer 本体内列出全部已安装
客体 App，多选后一次生成桌面图标（Web Clip 描述文件），点图标直接打开对应
客体 App。另导出 App 清单 JSON 供快捷指令读取。

## 原理

- 模块是全局 tweak dylib。开启开发者设置「注入到 LiveContainer 自身」
  （`LCLoadTweaksToSelf`）或放进新版 nightly 的 `Documents/Tweaks/UIAddOns`
  后，它被加载进 LiveContainer 宿主进程；加载进客体 App 时靠宿主检测守卫
  直接 no-op（见 `LCDesktopIsHostProcess`）。
- 扫描 `Documents/Applications/*.app`（私有）与 App Group
  `LiveContainer/Applications/*.app`（共享/LC2），读每个包的
  `Info.plist` + `LCAppInfo.plist`（含 `LCContainers` 容器列表），
  图标优先用包内缓存的 `LCAppIconLight.png`。
- 启动 URL 与官方一致：
  `livecontainer://livecontainer-launch?bundle-name=<bundle>.app&container-folder-name=<folder>`
- 选中 App 生成一个 `.mobileconfig`，内含多个
  `com.apple.webClip.managed` payload（`FullScreen=true`，自定义 scheme
  不经 Safari 询问）。投递走 LiveContainer 官方 App Clip 同款路线：
  `SFSafariViewController` 打开
  `data:application/x-apple-aspen-config;base64,…`，用户在
  设置 › 已下载描述文件 里安装。
- 每次打开列表都会把清单写到 `Documents/lc-desktop-registry.json`
  （name / bundle_name / container_folder_name / launch_url / icon），
  「导出清单」可分享该文件，快捷指令可用「获取文件」读取。

## 安装（待 CI 产出 dylib 后）

1. 新版 nightly（3.8.17+，Add-on）：dylib 放进
   `Documents/Tweaks/UIAddOns/`（或「模块」页 UIAddOns 文件夹导入），
   点 **Sign** 签名（不签名无法加载），设置 › 插件管理 确认启用。
   旧版（≤3.8.14）：放「模块」页全局根目录并 Sign，设置连点版本号
   5 次进开发者设置，打开「注入到 LiveContainer 自身」；全局目录
   至少要有两个条目，TweakLoader 才会加载全局模块。
3. 完全退出 LiveContainer 再打开，右下角出现「桌面」悬浮按钮。
4. 点按钮 → 勾选 App → 生成桌面图标 → Safari 允许下载 →
   设置 › 已下载描述文件 › 安装。

## 救回（LiveContainer 打不开时）

用「文件」App 删除 `Documents/Tweaks`（含 `UIAddOns`、`global`
子文件夹）里的 `LCDesktopModule.dylib`，并删除 App Group
`LiveContainer/Tweaks` 里的副本，再打开 LiveContainer。

## 构建

需要 macOS + Xcode：`bash scripts/build.sh`，产物
`dist/LCDesktopModule.dylib`（arm64，ad-hoc 签名，导入 LC 后重签）。
或用 `.github/workflows/build.yml` 在 GitHub Actions macos runner 构建。
Linux 上只能验证 `tools/profile_preview.py` 的描述文件生成逻辑。

## 已知限制

- 描述文件未签名，安装时有「未签名」警告；删除描述文件会连带删除
  它生成的全部图标（单独删图标不删描述文件）。
- Web Clip 图标打开时会多一次跳转、可能在 App 切换器留空卡片，
  这是官方 App Clip 路线的固有代价；Launch App 快捷指令版无此问题
  但无法批量生成。
- 隐藏 App 不列出；锁定 App 列出但打开时仍需解锁。
