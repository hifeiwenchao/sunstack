# Sunstack 原生客户端第一阶段

用户已要求实际代码，沿既有 Swift/macOS/双架构要求直接实施。

第一阶段：SwiftUI 控制台发现或选择 Android SDK，创建 Sunstack 独立 AVD，启动/停止该实例，选择 APK，检查包名/入口/ABI，安装并启动应用，显示状态与操作日志。安卓画面在 Android Emulator 独立窗口显示。客户端最低 macOS 13，构建 arm64 和 x86_64 通用应用。

方案比较：复用已验证 Android Emulator 可最快得到真实可运行产品；嵌入画面和输入后续实现；自研 Android 虚拟化内核不属于本阶段。决定先使用现有 SDK，不打包第三方系统镜像。

数据放在用户 Application Support/Sunstack；不修改其他 AVD。默认 Android 35 google_apis 镜像，依据主机架构选择 arm64-v8a 或 x86_64。缺镜像或缺 SDK 显示可操作错误。Intel 上遇到 ARM-only APK 明确阻止未经验证的安装路径，不宣称兼容。双架构客户端可编译并不代表 Intel 雷速 APK 已验证。

验收：核心逻辑测试，arm64/x86_64 编译和通用打包，实际 SDK 上经客户端共享运行服务安装启动雷速，原生窗口可显示。
