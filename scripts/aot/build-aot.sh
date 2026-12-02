#!/bin/bash
# Build or trace Project Zomboid for pziOS Native AOT (ARMv8.4-8.6+, drops A12Z).
# Uses GraalVM CE 25.0.2 + utopia-rise ios-graal-jdk25 + Xcode iPhoneOS SDK.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
AOT_DIR="$ROOT/scripts/aot"
CFG_DIR="$AOT_DIR/config"
GEN_CFG_DIR="$AOT_DIR/config-generated"
OUT_DIR="$ROOT/HostApp/runtime/aot"
WORK_DIR="$ROOT/work/aot"

DEFAULT_GRAAL="$ROOT/downloads/aot/graalvm-25.0.2/Contents/Home"
DEFAULT_IOS_GRAAL="$ROOT/downloads/aot/ios-graal-jdk25"

GRAALVM_HOME="${GRAALVM_HOME:-$DEFAULT_GRAAL}"
IOS_GRAAL_DIR="${IOS_GRAAL_DIR:-$DEFAULT_IOS_GRAAL}"
CAP_CACHE_DIR="${CAP_CACHE_DIR:-$IOS_GRAAL_DIR/caps}"

usage() {
  cat <<EOF
Usage:
  $0 trace "/path/to/Project Zomboid.app|projectzomboid.jar"
  $0 build "/path/to/Project Zomboid.app|projectzomboid.jar"

Commands:
  trace   Run Project Zomboid on macOS with the GraalVM tracing agent to populate
          $CFG_DIR (reflect/jni/resource/proxy configs).
  build   Compile PZAotEntry + projectzomboid.jar into libzomboid_aot.dylib for ios-arm64
          using -march=native (ARMv8.4-8.6+, drops A12Z) and stage it in HostApp/runtime/aot/.

Environment overrides:
  GRAALVM_HOME   Default: $DEFAULT_GRAAL
  IOS_GRAAL_DIR  Default: $DEFAULT_IOS_GRAAL
  CAP_CACHE_DIR  Default: $DEFAULT_IOS_GRAAL/caps
  PZ_AOT_OPT     Optimization flag (default: -O2; e.g. -Os or -Ob for quick test)
EOF
  exit 1
}

[ $# -ge 2 ] || usage
CMD="$1"
INPUT="$2"

if [ -d "$INPUT" ] && [ -f "$INPUT/Contents/Java/projectzomboid.jar" ]; then
  PZ_JAR="$INPUT/Contents/Java/projectzomboid.jar"
  PZ_JAVA_DIR="$INPUT/Contents/Java"
elif [ -f "$INPUT" ]; then
  PZ_JAR="$INPUT"
  PZ_JAVA_DIR="$(dirname "$INPUT")"
else
  echo "error: could not find projectzomboid.jar at: $INPUT" >&2
  exit 1
fi

if [ ! -x "$GRAALVM_HOME/bin/java" ]; then
  echo "error: GraalVM not found at GRAALVM_HOME=$GRAALVM_HOME" >&2
  exit 1
fi

case "$CMD" in
  trace)
    mkdir -p "$CFG_DIR" "$WORK_DIR/trace-home"
    echo "Running Project Zomboid with GraalVM native-image-agent -> $CFG_DIR"
    echo "Exercise menus, world load, audio, input, and multiplayer, then quit cleanly."
    (
      cd "$PZ_JAVA_DIR"
      "$GRAALVM_HOME/bin/java" \
        -XstartOnFirstThread \
        --enable-native-access=ALL-UNNAMED \
        --add-exports=java.base/jdk.internal.misc=ALL-UNNAMED \
        -agentlib:native-image-agent=config-merge-dir="$CFG_DIR",config-write-period-secs=5 \
        -Djava.library.path="$PZ_JAVA_DIR" \
        -Dorg.lwjgl.librarypath="$PZ_JAVA_DIR" \
        -Duser.home="$WORK_DIR/trace-home" \
        -Dzomboid.steam=0 \
        -cp "$PZ_JAR" \
        zombie.gameStates.MainScreenState
    )
    ;;

  build)
    if [ ! -x "$GRAALVM_HOME/bin/native-image" ]; then
      echo "error: $GRAALVM_HOME/bin/native-image not found." >&2
      exit 1
    fi
    if [ ! -f "$IOS_GRAAL_DIR/libjvm-release.a" ] || [ ! -f "$IOS_GRAAL_DIR/libjava-release.a" ]; then
      echo "error: iOS Graal static libs not found in $IOS_GRAAL_DIR" >&2
      exit 1
    fi
    if [ ! -d "$CAP_CACHE_DIR" ]; then
      echo "error: CAP cache dir not found at $CAP_CACHE_DIR" >&2
      exit 1
    fi

    mkdir -p "$WORK_DIR/classes" "$WORK_DIR/tmp" "$OUT_DIR" "$CFG_DIR" "$GEN_CFG_DIR"
    rm -rf "$WORK_DIR/tmp"/SVM-*

    AOT_JAR="$WORK_DIR/projectzomboid-aot.jar"
    echo "[0/3] Preparing AOT JAR (stripping JDK 25 LWJGL FFM overrides)..."
    cp -f "$PZ_JAR" "$AOT_JAR"
    zip -q -d "$AOT_JAR" "META-INF/versions/25/*" || true
    zip -q -d "$AOT_JAR" "META-INF/PROJECTZ.*" || true
    zip -q -d "$AOT_JAR" "zombie/vehicles/ClipperOffset.class" "zombie/vehicles/ClipperOffset\$EndType.class" "zombie/vehicles/ClipperOffset\$JoinType.class" || true
    if "$GRAALVM_HOME/bin/jar" tf "$AOT_JAR" | grep -q "^META-INF/versions/25/"; then
      echo "error: failed to strip META-INF/versions/25/ from $AOT_JAR" >&2
      exit 1
    fi

    echo "[0.5/3] Generating Lua/JAXB/entity/array reflection config..."
    python3 "$AOT_DIR/gen-reflect-config.py" "$GRAALVM_HOME" "$AOT_JAR" "$CFG_DIR/reflect-config.json" "$GEN_CFG_DIR/reachability-metadata.json"

    echo "[1/3] Compiling PZAotEntry.java & AOT patches..."
    "$GRAALVM_HOME/bin/javac" \
      --add-exports org.graalvm.nativeimage/org.graalvm.nativeimage.impl=ALL-UNNAMED \
      -cp "$AOT_JAR" \
      -d "$WORK_DIR/classes" \
      "$AOT_DIR/PZAotEntry.java" \
      "$AOT_DIR/patches/zombie/vehicles/ClipperOffset.java"

    NI_ARGS=(
      -cp "$WORK_DIR/classes:$AOT_JAR"
      --no-server
      -H:+ExitAfterRelocatableImageWrite
      -H:+SharedLibrary
      -H:TempDirectory="$WORK_DIR/tmp"
      -H:Name=libzomboid_aot
      -H:PageSize=16384
      -H:+AddAllCharsets
      -H:EnableURLProtocols=http,https,jar
      -H:+ReportExceptionStackTraces
      -Dsvm.targetName=iOS
      -Dsvm.targetArch=arm64
      '-Dsvm.platform=org.graalvm.nativeimage.Platform$IOS_AARCH64'
      -H:+UseCAPCache
      -H:CAPCacheDir="$CAP_CACHE_DIR"
      -H:CompilerBackend=lir
      -march=native
      --no-fallback
      --add-exports=org.graalvm.nativeimage/org.graalvm.nativeimage.impl=ALL-UNNAMED
      -J--add-exports=org.graalvm.nativeimage/org.graalvm.nativeimage.impl=ALL-UNNAMED
      --enable-native-access=ALL-UNNAMED
      --initialize-at-run-time=org.lwjgl,org.lwjglx,zombie,fmod,imgui,com.sun.jna,oshi,com.sun.xml.bind,org.xml.sax
      -H:+CompactingOldGen
      -R:MaxHeapFree=64m
      -R:MaxNewSize=160m
      -Djava.awt.headless=true
      "${PZ_AOT_OPT:--O2}"
    )

    if [ -d "$CFG_DIR" ] && [ -n "$(ls -A "$CFG_DIR" 2>/dev/null)" ]; then
      NI_ARGS+=(-H:ConfigurationFileDirectories="$CFG_DIR,$GEN_CFG_DIR")
    fi

    echo "[2/3] Running native-image (ios-arm64, -march=native)..."
    (
      cd "$WORK_DIR"
      "$GRAALVM_HOME/bin/native-image" "${NI_ARGS[@]}"
    )

    OBJ_FILE="$(find "$WORK_DIR/tmp" -maxdepth 2 -name "libzomboid_aot.o" | head -n 1)"
    if [ -z "$OBJ_FILE" ] || [ ! -f "$OBJ_FILE" ]; then
      echo "error: native-image did not produce libzomboid_aot.o in $WORK_DIR/tmp" >&2
      exit 1
    fi

    echo "[3/3] Linking libzomboid_aot.dylib for ios-arm64..."
    SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
    xcrun --sdk iphoneos clang -c -arch arm64 -miphoneos-version-min=17.0 -isysroot "$SDK_PATH" \
      -I"$GRAALVM_HOME/include" -I"$GRAALVM_HOME/include/darwin" \
      "$AOT_DIR/ios_management_shim.c" -o "$WORK_DIR/tmp/ios_management_shim.o"
    xcrun --sdk iphoneos clang -shared -arch arm64 -miphoneos-version-min=17.0 -isysroot "$SDK_PATH" \
      "$OBJ_FILE" \
      "$WORK_DIR/tmp/ios_management_shim.o" \
      "$IOS_GRAAL_DIR/libjvm-release.a" \
      "$IOS_GRAAL_DIR/libjava-release.a" \
      -framework Foundation -framework CoreFoundation -framework CoreServices -framework Security \
      -lz -ldl -lpthread -liconv -lc++ \
      -Wl,-install_name,@rpath/libzomboid_aot.dylib \
      -o "$OUT_DIR/libzomboid_aot.dylib"

    echo "Done! Staged $OUT_DIR/libzomboid_aot.dylib ($(du -h "$OUT_DIR/libzomboid_aot.dylib" | awk '{print $1}'))"
    ;;

  *)
    usage
    ;;
esac
