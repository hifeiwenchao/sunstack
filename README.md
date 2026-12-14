# 晴叠 Sunstack

Swift / SwiftUI 原生 macOS 安卓应用工作台，开发预览版 0.2.0。

## 当前可用

- 原生 macOS 界面：左侧管理实例，右侧显示安卓桌面，工具栏提供安装 APK、返回、主页和启停操作。
- 运行环境缺失时可在应用内查看 Google 组件许可并下载适用于本机的 Android SDK 和 Android 15 镜像。
- 新建、切换及管理 Android 15 实例。各实例可独立启动、取消启动和停止。已停止的实例，包括默认实例和最后一个实例，都可以归档或删除。
- 同一实例可以安装多个应用。点击「安装 APK…」可多选文件，安装完成后在安卓桌面打开和切换应用。活动日志可以完整查看、复制，也可打开模拟器日志。
- Universal 客户端已编译 arm64 和 x86_64，最低 macOS 13。
- 本机 Apple Silicon 已通过共享运行模块安装并启动雷速体育 11.3.0。

### 常用操作

- 在独立窗口展开「设备工具」，可查看模拟器进程最近一分钟的 CPU 和常驻内存趋势、实际分辨率和渲染器。修改分辨率或图形设置后，点「重启并应用设置」即可重启当前实例。
- 安装 APK 后，可从结果提示选择「在安卓中打开」。批量安装时可选择要打开的应用，没有桌面入口的 APK 会在结果中注明。
- 在主窗口「双开组合」中保存两个实例及其左右顺序。下次选中组合后，会启动已停止的实例并打开并排窗口。
- 停止实例后，可在实例菜单中选择「导出实例备份…」。通过侧栏「导入实例备份…」将备份恢复为一个新实例。备份包含安卓用户数据和实例性能设置，导入时会校验文件完整性，需要同架构 Mac 和对应的 Android 15 运行环境。

## 运行

从源码运行需要 Xcode 或 Swift 工具链。在项目目录中运行：

```sh
swift run Sunstack
```

首次启动时，可在「运行环境」中选择「下载运行环境」，查看许可后点「同意并下载」。应用将组件安装到 `~/Library/Application Support/Sunstack/sdk`，可取消下载并在重试时复用已安装的组件。有现成 SDK 时，可以选择 SDK 根目录，重启后会继续使用所选路径。自动发现还会检查 `ANDROID_HOME`、`ANDROID_SDK_ROOT`、`~/Library/Android/sdk` 和 `~/android-sdk`。

手动安装需要 `platform-tools`、`emulator`、`build-tools` 以及匹配 Mac 架构的镜像。Apple Silicon 使用 `system-images;android-35;google_apis;arm64-v8a`，Intel 使用 `system-images;android-35;google_apis;x86_64`。所有实例共用 SDK。

## 打包

```sh
swift test
./scripts/build-app.sh
open dist/Sunstack.app
```

默认生成临时签名的 Universal app。打包脚本校验 arm64 和 x86_64、Info.plist 与签名。设置 `SUNSTACK_OUTPUT_DIR` 可指定输出目录，`SUNSTACK_VERSION` 和 `SUNSTACK_BUILD_NUMBER` 可设置版本号和构建号，`SUNSTACK_ZIP=1` 可同时生成 ZIP。SDK 和安卓镜像由应用单独下载。

对外分发可使用钥匙串中的 Developer ID Application 证书和已配置的 `notarytool` profile。脚本提交公证，附上公证票据后生成 ZIP，并检查解压出的应用签名和票据。

```sh
SUNSTACK_VERSION=0.2.0 SUNSTACK_BUILD_NUMBER=1 \
  SUNSTACK_SIGN_IDENTITY='Developer ID Application: Example (TEAMID)' \
  SUNSTACK_NOTARY_PROFILE='sunstack-notary' \
  ./scripts/build-app.sh
```

## 验证

2026 年 12 月 9 日，Apple Silicon 上的独立 Android 15 测试实例完成中文和 emoji 粘贴，安卓设置的搜索框中可读回原文。带中文、空格、单引号和美元符号的文件导入后可以列出，导出内容与原文件逐字节一致。另行验证了截图、旋转、双窗口并排、窗口位置恢复，以及归档后在不同端口恢复原有数据。

2026 年 12 月 7 日，Apple Silicon 实测两个实例同时启动，停止第二个时默认实例仍正常运行。可用 `swift test` 运行当前 XCTest。

同日在 Apple Silicon 上通过安装模块从 Google 官方仓库下载、校验并解压了全部四类 SDK 组件，安装目标为全新目录。随后用这套 SDK 启动独立实例，安装并打开雷速体育 11.3.0，生成 1080 × 1920 截图并停止实例。双实例实测覆盖了安装状态隔离、重连、获取预览画面、发送点按和主页键，以及停止和删除单独的测试实例。

从项目目录用与界面相同的运行模块做端到端检查。选择未占用的偶数端口及对应的相邻 ADB 端口，示例使用 5682 和 5683。

```sh
swift build
smoke_dir="$(mktemp -d)"
.build/debug/Sunstack --smoke-test /absolute/path/app.apk \
  --sdk /absolute/path/android-sdk \
  --root "$smoke_dir" --port 5682 \
  --screenshot "$smoke_dir/result.png"
```

同时传 `--root` 和 `--port` 会创建独立的测试 AVD，安装和截图完成后自动停止。已启动的测试 AVD 在安装或截图失败后也会尝试停止。截图与日志保存在测试目录内。省略这两个参数时使用默认实例，传入 `--stop-after` 可在检查结束后停止它。省略 `--sdk` 时使用 SDK 自动发现。

首次安装验收可使用没有预装 SDK 的 macOS 用户账户。打开 `.app` 并从「运行环境」下载，在界面显示「已就绪」后启动两个实例，安装适配本机架构的 APK，停止其中一个并确认另一个仍在运行。可另做一次下载中断和重试检查。

## 实例与限制

虚拟设备和日志保存在 `~/Library/Application Support/Sunstack`。原有设备以「默认实例」出现，沿用端口 5582。新实例分配独立的端口和虚拟设备目录。关闭客户端窗口后，运行中的安卓实例会继续运行，可在控制台逐台停止。

各实例由 Android Emulator 运行。默认启动时使用晴叠独立窗口，标题随实例名称更新。已运行的实例可通过工具栏「独立窗口」打开。若需要模拟器原版窗口，可在运行环境中勾选「下次启动使用原版模拟器窗口」。实例就绪后客户端直接显示安卓画面，使用鼠标点按、方向键、回车和 Esc，也可使用窗内的返回与主页控件。

独立窗口右侧常驻返回、主页、最近应用、音量减、音量加、旋转和截图按钮。点击标题栏的「设备工具」可展开文件与性能设置。运行两台实例后，点击主窗口中「独立窗口」旁的并排按钮，可让两个窗口分列左右。有更多实例运行时可选择另一台。

点击目标窗口的安卓输入框后，可以使用 Mac 中文输入法，或按 ⌘V 粘贴最多 64 KB 的文本。升级前已经启动的安卓实例需停止并重新启动一次，才能启用定向粘贴。

将文件拖到安卓画面，APK 会安装到该实例，普通文件会进入安卓的 `Download/Sunstack` 目录。也可以在「设备工具」中导入文件，或将这个目录中的文件导出到 Mac。

在实例停止后，打开该实例的「归档或删除…」，选择「归档并保留数据」。可以从主窗口左侧的「已归档」查看占用空间并恢复，继续使用原有安卓数据。

每台实例的「设备工具」可单独设置内存（3 GiB 或 4 GiB，默认 4 GiB）、高分辨率、低刷新率和兼容图形。低刷新率即时生效，适合双开时降低预览抓帧频率。内存、分辨率和图形设置在该实例下次启动时生效。默认分辨率为 720p，高分辨率为 1080p。工具栏展开时会显示画面像素尺寸、实际抓帧次数和单次抓帧耗时。

Intel 客户端只完成交叉编译，未在 Intel 真机验证。提供的雷速 APK 仅含 ARM 原生库，当前明确阻止在 x86_64 实例安装；ARM 转译未实现，不能声称两种 Mac 均能运行该 APK。登录、音视频和长期稳定性也未完成验证。

## 代码位置

- `Sources/Sunstack`：原生界面、状态管理、应用入口。
- `Sources/SunstackCore`：SDK、APK 解析、实例管理、命令执行。
- `Tests/SunstackCoreTests`：核心测试。
- `scripts/build-app.sh`：Universal app 打包。
- `docs/leisu-compatibility.md`：此前独立模拟器兼容性记录。
