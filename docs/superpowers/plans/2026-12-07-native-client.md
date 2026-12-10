# Sunstack Native Client Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Deliver a runnable native macOS controller that starts an independent Android instance and installs/launches APKs.
**Architecture:** SunstackCore owns SDK/APK inspection and bounded process execution; a runtime actor manages one owned AVD; SwiftUI presents its state. Android display remains in the emulator window.
**Tech Stack:** Swift 5 language mode, SwiftPM, SwiftUI, AppKit, XCTest; no external package dependency.
**Spec:** docs/superpowers/specs/2026-12-07-native-client.md

## Global Constraints
- macOS 13 minimum; Swift native UI; arm64 and x86_64 client binaries.
- No modifications to unrelated emulators. No shell interpolation of selected paths.
- Report Intel ARM-only APK compatibility as unverified and block it for now.

## Review Focus
- SDK paths with spaces: argument arrays and AVD serialization validation.
- Stale/mismatched ADB instance: verify AVD ownership before install/stop.
- Failed commands and hangs: capture output and enforce timeout.
- Missing SDK/image or unsupported APK ABI: actionable error before launch/install.
- Closing UI/reopening while emulator stays running: reconnect to the owned instance.

## Tasks
- [ ] 1. Write failing parser, architecture compatibility, AVD path, process failure/timeout tests; implement SunstackCore until green.
- [ ] 2. Implement runtime actor and native SwiftUI app, environment settings, APK picker, install/open/stop controls, bounded logs.
- [ ] 3. Add universal .app build script, compile/test, run actual emulator smoke workflow using same runtime actor, inspect native UI.
- [ ] 4. Review ownership/error cases, update README and limitations with actual evidence.

## Execution ledger
- Working directly in user-requested new directory; no existing Git repository or changes requiring worktree isolation.
- No automatic commits or delegated agents; local review.

## 执行结果（2026-12-07）

SwiftUI 客户端、运行模块、9 项测试及 Universal 打包脚本已完成。测试全部通过，arm64/x86_64 release 编译成功。共享运行模块在 emulator-5582 安装并启动指定雷速 APK；原生 UI 实测选择 APK、读取信息及打开应用成功。曾发现异步 Process.waitUntilExit 挂起，改为独立 DispatchQueue 和 terminationHandler 信号量，超时清理测试通过。Intel 真机与 ARM 转译待后续实现和验证。
