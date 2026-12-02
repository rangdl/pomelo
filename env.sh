#!/usr/bin/env bash
# 项目环境变量（本机路径已固化，勿提交前修改）
# 用法: source ./env.sh
export FLUTTER_HOME=/opt/flutter
export ANDROID_HOME=/opt/android-sdk
export ANDROID_SDK_ROOT=/opt/android-sdk
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64
export PATH="$FLUTTER_HOME/bin:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$JAVA_HOME/bin:$PATH"

# Pub 与 Flutter 引擎走官方源。
#
# 这里刻意**不设置** PUB_HOSTED_URL / FLUTTER_STORAGE_BASE_URL：一旦设成镜像，
# `flutter pub get` 会把 pubspec.lock 里每个包的 url 改写成镜像地址，换到
# 没设这几个变量的环境（比如 CI）又会被改回来，lock 文件来回漂移。
# 保持不设 = 与 CI 一致 = lock 稳定。
#
# 注意：Android 的 Maven / Gradle 仍走腾讯镜像（见 android/ 下的构建脚本），
# 那条链路与 pub 无关，不要一起改。
