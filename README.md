# 数据切换补丁（CCDataRateMerge）

把控制中心里 SIM 切换（Data）与 5G/4G 速率切换（Rate）两个模块合并：在 Data 菜单内联复用 Rate 原生菜单项；Rate 独立磁贴保留原样显示。

- 包名：`com.ccdatarate`
- 版本：`1.0`
- 注入进程：`SpringBoard`（过滤器见 `CCDataRateMerge.plist`）
- 架构：`arm64e`（单切片，rootless / roothide）
- 最低系统：iOS 15.0

## 功能

1. **菜单内联**：在 Data（SIM）菜单内复用 Rate（5G/4G）原生菜单项，保留原生 handler 与勾选态；取不到原生项时兜底为单一入口项唤起 Rate 面板。
2. **分组标题居中**：`cc_merge_header` 分组标题项标题居中，隐藏副标题、前后视图与分隔线。
3. **拦截主动退出面板**：切 SIM 后 Data 回调主动 `dismissAnimated:` 退出整个控制中心面板；仅当调用栈来自 `CCSwitchDataModule` 时拦截（保留面板），手势收起/正常收起照常放行。

## Hook 落点

- `CCSwitchDataModuleViewController - setMenuItems:`
- `CCSwitchDataModuleViewController - buttonTapped:forEvent:`（单击补触发菜单，`gInDataTap` 断环防递归）
- `CCUIMenuModuleItemView - layoutSubviews`
- `SBControlCenterController - dismissAnimated:`、`dismissAnimated:completion:`

## 性能与卫生口径

- 定位完成后跳过全树递归遍历，保留 4s 兜底重扫覆盖面板重开；`layoutSubviews` 回调 0.5s 节流。
- 类名命中结果按类缓存；dismiss 取栈帧判定 0.2s 帧级去重。
- 无 `NSLog` / `os_log` / 诊断计数 / 落盘探针；无常驻轮询，后续由界面事件补扫。
- `FINALPACKAGE=1` 剥离本地符号；仅链接 UIKit、Foundation（CoreFoundation 为其传递依赖），不链 CydiaSubstrate。

## 文件

- `Tweak.x`：纯 Objective-C runtime + ARC。
- `CCDataRateMerge.plist`：进程过滤器。
- `Makefile`：构建口径（单切片 arm64e、install_name 绝对路径）。
- `control`：deb 元数据。
- `scripts/pack-deb.sh`：打包脚本。
- `.github/workflows/build.yml`：CI 出包流水线。

## 编译与出包

arm64e 新 ABI（带 PAC）必须在 macOS（Xcode clang）上编译；Linux clang 只能出旧 ABI，iOS 15+ 会被 dyld 拒绝。本机仅做 `-fsyntax-only` 静态语法核对，真机包统一由 CI 出。

CI 运行在 `macos-15-intel` runner，免 brew 环境，`FINALPACKAGE=1` 构建并打包；推送 `main` 后自动触发，产物在 `packages/*.deb`（artifact 名 `cc-datarate-deb`）。

## 边界

`CCCellularRateModule`、`CCSwitchDataModule` 两个 `.bundle` 的实体与 `Info.plist` 及 `CCCellularRateTool` 为上游二进制，源码不在本仓库；本仓库只包含自研合并 hook。

## 排障备注

- 安装后需重启 SpringBoard 生效（打包后安装流程已 `killall SpringBoard`）。
