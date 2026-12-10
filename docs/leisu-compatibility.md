# 雷速体育兼容性初步验证

验证日期：2026-12-07。

## 输入

- APK：/Users/feiwenchao/Downloads/leisu_v11.3.0_2026-12-07_11_LeiSu-32x64-dev.apk
- 包名：com.leisu.sports
- 版本：11.3.0，versionCode 2026121010
- minSdk：26；targetSdk：33
- 原生库 ABI：arm64-v8a、armeabi-v7a；未包含 x86 / x86_64 库。

## 测试环境

- 主机架构：arm64（Apple Silicon）。
- Android Emulator：37.2.13.0。
- 系统镜像：Android 15 / API 35 / Google APIs / arm64-v8a。
- 实例名称：sunstack_leisu_arm64；ADB 序列号：emulator-5580。
- AVD 根目录：/Users/feiwenchao/Documents/Codex/2026-12-07/ni-zhi/work/sunstack-avd
- 独立测试实例，没有复用或修改现有其他 AVD。

## 观察结果

- adb install 返回 Success。
- 启动 SplashActivity 返回 Status: ok。
- 完成首次引导，进入主界面。
- 资讯文字及图片、比赛列表、比赛详情和统计图表均成功显示。
- 最后检查应用进程仍在运行；本次独立实例的 crash 日志为空。

## 尚未验证

- Intel Mac 上的 ARM 原生库兼容性和性能。
- 登录、视频直播、音频、长时间稳定性。
- Swift 客户端与运行底层的集成。

## 截图

截图保存在当前聊天的 outputs 目录：

- /Users/feiwenchao/Documents/Codex/2026-12-07/ni-zhi/outputs/leisu-news-arm64.png
- /Users/feiwenchao/Documents/Codex/2026-12-07/ni-zhi/outputs/leisu-matches-arm64.png
- /Users/feiwenchao/Documents/Codex/2026-12-07/ni-zhi/outputs/leisu-detail-arm64.png
