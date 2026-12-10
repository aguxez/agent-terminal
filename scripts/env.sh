# Source before building: `. scripts/env.sh`.
# Respects already-set JAVA_HOME, ANDROID_HOME, ANDROID_NDK_HOME, ANDROID_JAR,
# and AT_ZIG_015; falls back to standard SDK locations or $AT_TOOLCHAINS.
# libghostty-vt (the app's terminal) needs zig 0.15.2; osewa's own libghostty
# needs 0.17.0, which scripts/build-osewa.sh uses.
redil_tc=${AT_TOOLCHAINS:-$HOME/.local/share/redil-toolchains}
[ -d "$redil_tc" ] || redil_tc=$HOME/.local/share/agent-terminal-toolchains

if [ -z "${AT_ZIG_015:-}" ] && [ -d "$redil_tc/zig-x86_64-linux-0.15.2" ]; then
  export AT_ZIG_015=$redil_tc/zig-x86_64-linux-0.15.2
fi
[ -n "${AT_ZIG_015:-}" ] && export PATH=$AT_ZIG_015:$PATH

if [ -z "${JAVA_HOME:-}" ] && [ -d "$redil_tc/jdk17" ]; then
  export JAVA_HOME=$redil_tc/jdk17
fi
[ -n "${JAVA_HOME:-}" ] && export PATH=$JAVA_HOME/bin:$PATH

if [ -z "${ANDROID_HOME:-}" ]; then
  for _sdk in "$redil_tc/android-sdk" "$HOME/Android/Sdk" "$HOME/Library/Android/sdk"; do
    if [ -d "$_sdk" ]; then
      export ANDROID_HOME=$_sdk
      break
    fi
  done
  unset _sdk
fi
if [ -n "${ANDROID_HOME:-}" ]; then
  export ANDROID_SDK_ROOT=${ANDROID_SDK_ROOT:-$ANDROID_HOME}
  export PATH=$ANDROID_HOME/platform-tools:$PATH
  if [ -z "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_HOME/ndk" ]; then
    _ndk=$(ls -1d "$ANDROID_HOME"/ndk/* 2>/dev/null | sort -V | tail -n1)
    [ -n "$_ndk" ] && export ANDROID_NDK_HOME=$_ndk
    unset _ndk
  fi
  if [ -z "${ANDROID_JAR:-}" ] && [ -d "$ANDROID_HOME/platforms" ]; then
    _jar=$(ls -1 "$ANDROID_HOME"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -n1)
    [ -n "$_jar" ] && export ANDROID_JAR=$_jar
    unset _jar
  fi
fi

if [ -d "$redil_tc/flutter/bin" ]; then
  export PATH=$redil_tc/flutter/bin:$PATH
fi
