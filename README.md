# 电源弹窗液态玻璃

电源弹窗液态玻璃：电源主弹窗/确认框液态玻璃 + 动作行按钮胶囊，thin arm64e

## 基本信息

- 包名：`com.sini.vitpopupglass`
- 当前版本：`0.0.25`
- 架构：`iphoneos-arm64e`
- 依赖：`mobilesubstrate (>= 0.9.5000), firmware (>= 15.0)`
- 构建：GitHub Actions，Intel 免 brew（macos-15-intel）

## 详细说明

电源主弹窗 / 确认框的液态玻璃背景（仿 iOS 26 Liquid Glass），并为动作行、按钮附胶囊玻璃；只作用于电源弹窗，不碰手电/相机/电池条。

- 注入进程：`com.apple.springboard`
- 架构：thin arm64e（RootHide / Dopamine2，iOS 16.5）
- 渲染：私有 `CABackdropLayer` + `gaussianBlur`(5.0) + 白色 tint(α 0.12) + 对角高光 + 0.75pt 描边；卡片圆角 24 / 确认框 16 / 动作行 14 / 按钮 20
- 扫描：hook `UIWindow didMoveToWindow` 事件驱动 + 0.35s 进场补扫 + 0.8s 兜底定时器；窗口闸只认 `CSQuickWindowRootVC`，确认框走单例 ivar 直取
- 不链 CydiaSubstrate，纯 ObjC runtime；非 ARC；无日志、不写盘

## 编译

本地（Theos）：

```sh
make FINALPACKAGE=1
```

CI：推送到 `main` 或手动 `workflow_dispatch`，GitHub Actions（macos-15-intel，免 brew）自动编译、codesign ad-hoc 重签、按 RootHide 规范以 xz 打包 `iphoneos-arm64e` 的 deb，并解包复验后上传 artifact。

## 文件

| 文件 | 说明 |
| --- | --- |
| `VitreuxPopupGlass.m` | 主源码 |
| `VitreuxPopupGlass.plist` | MobileSubstrate 过滤器 |
| `Makefile` | Theos 构建参数 |
| `control` | deb 元数据（arm64e 单片 / xz 打包，作者：一个人的冬季） |
| `scripts/pack-deb.sh` | 免 brew 手写 ar 打包 deb |
