# Source before building: `. scripts/env.sh`.
# libghostty-vt (the app's terminal) needs zig 0.15.2; osewa's own libghostty
# needs 0.17.0 (~/.local/bin/zig), which scripts/build-osewa.sh uses.
tc=$HOME/.local/share/datfit-toolchains
redil_tc=$HOME/.local/share/redil-toolchains
[ -d "$redil_tc" ] || redil_tc=$HOME/.local/share/agent-terminal-toolchains
export AT_ZIG_015=$redil_tc/zig-x86_64-linux-0.15.2
export PATH=$AT_ZIG_015:$tc/jdk17/bin:$tc/android-sdk/platform-tools:$PATH
export JAVA_HOME=$tc/jdk17
export ANDROID_HOME=$tc/android-sdk
export ANDROID_SDK_ROOT=$ANDROID_HOME
export ANDROID_NDK_HOME=$ANDROID_HOME/ndk/27.1.12297006
# cargo-ndk overwrites ANDROID_PLATFORM with a bare API level, which Slint's
# android backend can't resolve; it checks ANDROID_JAR first.
export ANDROID_JAR=$ANDROID_HOME/platforms/android-36/android.jar
export PATH=$redil_tc/flutter/bin:$PATH
