# 数据切换补丁（CCDataRateMerge）

把控制中心里 SIM 切换与 5G/4G 速率切换两个模块合并到一个包。

- 包名：`com.ccdatarate`
- 版本：`1.0`
- 注入进程：`SpringBoard`、`Preferences`（过滤器见 `CCDataRateMerge.plist`）
- 架构：`arm64e`（rootless / roothide）
- 最低系统：iOS 15.0

## 功能

1. **菜单内联**：在 SIM（Data）菜单内复用 5G/4G（Rate）原生菜单项，保留原生 handler 与勾选态；取不到原生项时兜底为单一入口项唤起 Rate。
2. **隐藏 Rate 面板**：设置页与控制中心隐藏 Rate 模块行/视图，保留控制器实例供合并菜单复用。
3. **分组标题居中**：对 `cc_merge_header` 标题项标题居中，隐藏副标题/前后视图/分隔线。
4. **拦截主动退出**：切 SIM 后 Data 回调主动 `dismissAnimated:` 退出整个 CC 面板；仅当调用栈来自 `CCSwitchDataModule` 时拦截（保留面板），手势/正常收起照常放行。

## Hook 落点

- `CCSwitchDataModuleViewController - setMenuItems:`
- `CCUIMenuModuleItemView - layoutSubviews`
- 设置页两版控制器：`CCUISettingsListController`（specifiers / `_specifiersForIdentifiers:` 体系）与 `CCUISettingsModulesController`（identifier 数组体系）共用 `_repopulateModuleData`，在重建后从 `_enabledIdentifiers` / `_disabledIdentifiers` 剔除 Rate；ListController 兜底按 specifier 过滤，cell 按行标识兜底隐藏；运行时枚举含 Settings/ControlCenter 且实现相应方法的控制器兜底补挂。
- `SBControlCenterController - dismissAnimated:`、`dismissAnimated:completion:`

## 文件

- `Tweak.x`：纯 Objective-C runtime + ARC，不链 CydiaSubstrate。
- `CCDataRateMerge.plist`：过滤器。
- `control`：deb 元数据。

## 编译

arm64e 新 ABI 必须在 macOS（Xcode clang）上编译；Linux clang 只能出旧 ABI，iOS 15+ 会被 dyld 拒绝。

```sh
export THEOS=~/theos
make package FINALPACKAGE=1
```

推送到 GitHub 后，`Actions → Build CCDataRateMerge` 自动出包（产物在 `packages/`）。

## 边界

包内 `CCCellularRateModule`、`CCSwitchDataModule` 两个 `.bundle` 模块和 `CCCellularRateTool` 为 Netskao 上游二进制，源码不在本仓库；本仓库只包含自研合并 hook。

## 变更记录
- 修复隐藏失效：设置/可添加模块列表的真实控制器为 `CCUISettingsModulesController`（持有 enabled/disabled 标识数组与 descriptions 字典），旧版钩子误挂到仅实现 `specifiers` 的 `CCUISettingsListController`，多数目标方法在后者上不存在导致落空；改为在数据源层 `_identifiersInSection:` 剔除 Rate 标识，cell 按标识/标题兜底隐藏，并补运行时类枚举兜底。
- 安全优化（行为与功能不变）：Data 类判定按类名缓存纯布尔结果；ivar 解析保持基线逐对象 `class_getInstanceVariable`，不做跨类 Ivar 复用（避免上一轮安全模式回归）。
- 撤除诊断探针：移除设置页类/方法/ivar/仓库元数据临时采集代码；bundle 加载通知回调加进程闸门（SpringBoard 启动期直接短路）与对象判空，仅 Preferences 进程补挂设置钩子。
