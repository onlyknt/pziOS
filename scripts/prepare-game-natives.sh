#!/bin/bash
# prepare-game-natives.sh "<Project Zomboid.app or its Contents folder>" <output dir>
# Turns the macOS native libraries that ship with YOUR copy of the game into iOS libraries pziOS can load. Nothing from the game is kept in this repository;
# run this on your own machine, then drop the output into HostApp/runtime/natives (or let inject-game-natives.sh add it to a built IPA).
#   - 9 libraries come from Contents/Java (FMOD, the PZ engine libraries, RakNet, imgui, assimp)
#   - 5 more come out of Contents/Java/projectzomboid.jar (LWJGL, jemalloc, sqlite)
# libfmod and libfmodstudio also have their macOS-only imports redirected (Carbon, AudioUnit, CoreAudio) to the iOS shims built by native/build-natives.sh.
set -e
GAME=${1:?path to Project Zomboid.app (or its Contents folder)}; OUT=${2:?output folder}
[ -d "$GAME/Contents" ] && GAME="$GAME/Contents"
JAVA="$GAME/Java"; [ -f "$JAVA/projectzomboid.jar" ] || { echo "projectzomboid.jar not found under $JAVA"; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$OUT"
( cd "$T" && unzip -q -o "$JAVA/projectzomboid.jar" 'macos/arm64/org/lwjgl/*' 'org/sqlite/native/Mac/aarch64/*' )
retag() { "$HERE/retag.sh" "$1" "$OUT/$(basename "$1")"; }
for l in libfmod libfmodstudio libfmodintegration libimgui-java64 libjassimp libLighting libPZBullet libPZClipper libPZPathFind libPZPopMan libRakNet libZNetNoSteam; do
  retag "$JAVA/$l.dylib"
done
retag "$T/macos/arm64/org/lwjgl/liblwjgl.dylib"
retag "$T/macos/arm64/org/lwjgl/opengl/liblwjgl_opengl.dylib"
retag "$T/macos/arm64/org/lwjgl/stb/liblwjgl_stb.dylib"
retag "$T/macos/arm64/org/lwjgl/jemalloc/libjemalloc.dylib"
retag "$T/org/sqlite/native/Mac/aarch64/libsqlitejdbc.dylib"
# macOS-only imports -> the audio shims (libfmodhal*, built from native/fmodhal) or harmless system libraries
M=/System/Library/Frameworks
install_name_tool -change $M/Carbon.framework/Carbon /usr/lib/libresolv.9.dylib \
                  -change $M/AudioUnit.framework/AudioUnit @rpath/libfmodhal.dylib \
                  -change $M/CoreAudio.framework/CoreAudio @rpath/libfmodhal_ca.dylib "$OUT/libfmod.dylib"
install_name_tool -change $M/AudioUnit.framework/AudioUnit $M/AudioToolbox.framework/AudioToolbox \
                  -change $M/Carbon.framework/Carbon /usr/lib/libresolv.9.dylib \
                  -change $M/CoreAudio.framework/CoreAudio /usr/lib/libz.1.dylib "$OUT/libfmodstudio.dylib"
# the FMOD libraries find each other (and the audio shims) next to themselves
for l in libfmod libfmodstudio libfmodintegration; do install_name_tool -add_rpath @loader_path "$OUT/$l.dylib"; done
# manifest: hashes of the ORIGINAL macOS libraries, so the app can tell when the game it imports has newer ones than the ones converted here, and the game
# build they came from ("build", e.g. 42.22.2): pziOS supports exactly that build and asks users with any other build to update or downgrade.
( cd "$T" && unzip -q -o "$JAVA/projectzomboid.jar" zombie/core/Core.class )
python3 - "$JAVA" "$T" "$OUT/native_manifest.json" <<'PY'
import hashlib, json, sys, os, struct
java, tmp, out = sys.argv[1:4]
sha = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()

def game_build(path):
    """major.minor.hotfix from zombie/core/Core.class: `gameVersion = new GameVersion(42, 22, "")` and `static final int buildVersion = 2`."""
    b = open(path, "rb").read()
    n = struct.unpack(">H", b[8:10])[0]; cp = [None] * n; p = 10; i = 1
    while i < n:
        t = b[p]; p += 1
        if t == 1: l = struct.unpack(">H", b[p:p+2])[0]; cp[i] = b[p+2:p+2+l].decode("utf8", "replace"); p += 2 + l
        elif t == 3: cp[i] = struct.unpack(">i", b[p:p+4])[0]; p += 4
        elif t == 4: p += 4
        elif t in (5, 6): p += 8; i += 1
        elif t in (7, 8): cp[i] = ("ref", struct.unpack(">H", b[p:p+2])[0]); p += 2
        elif t in (16, 19, 20): p += 2
        elif t in (9, 10, 11, 12): cp[i] = ("pair",) + struct.unpack(">HH", b[p:p+4]); p += 4
        elif t in (17, 18): p += 4
        elif t == 15: p += 3
        else: return None
        i += 1
    cls = lambda k: cp[cp[k][1]] if isinstance(cp[k], tuple) and cp[k][0] == "ref" else None
    def member(k):
        e = cp[k] if 0 < k < n else None
        if not (isinstance(e, tuple) and e[0] == "pair"): return None
        return cls(e[1]), cp[cp[e[2]][1]]
    hotfix = None
    p += 6; p += 2 + 2 * struct.unpack(">H", b[p:p+2])[0]
    fields = struct.unpack(">H", b[p:p+2])[0]; p += 2
    for _ in range(fields):
        name, ac = struct.unpack(">H", b[p+2:p+4])[0], struct.unpack(">H", b[p+6:p+8])[0]; p += 8
        for _ in range(ac):
            an, al = struct.unpack(">HI", b[p:p+6])
            if cp[name] == "buildVersion" and cp[an] == "ConstantValue": hotfix = cp[struct.unpack(">H", b[p+6:p+8])[0]]
            p += 6 + al
    def push(o):
        op = b[o]
        if 2 <= op <= 8: return op - 3, 1
        if op == 0x10: return struct.unpack(">b", b[o+1:o+2])[0], 2
        if op == 0x11: return struct.unpack(">h", b[o+1:o+3])[0], 3
        if op == 0x12 and isinstance(cp[b[o+1]], int): return cp[b[o+1]], 2
        if op == 0x13: k = struct.unpack(">H", b[o+1:o+3])[0]; return (cp[k], 3) if isinstance(cp[k], int) else None
        return None
    for o in range(len(b) - 12):
        if b[o] != 0xBB or b[o+3] != 0x59 or cls(struct.unpack(">H", b[o+1:o+3])[0]) != "zombie/core/GameVersion": continue
        a = push(o + 4); m = a and push(o + 4 + a[1])
        if not m: continue
        q = o + 4 + a[1] + m[1]; q += {0x12: 2, 0x13: 3}.get(b[q], 99)
        if q + 6 > len(b) or b[q] != 0xB7 or b[q+3] != 0xB3: continue
        if member(struct.unpack(">H", b[q+4:q+6])[0]) != ("zombie/core/Core", "gameVersion"): continue
        return f"{a[0]}.{m[0]}" + (f".{hotfix}" if isinstance(hotfix, int) else "")
    return None

javalibs = "libfmod libfmodstudio libfmodintegration libimgui-java64 libjassimp libLighting libPZBullet libPZClipper libPZPathFind libPZPopMan libRakNet libZNetNoSteam".split()
jarlibs = ["macos/arm64/org/lwjgl/liblwjgl.dylib", "macos/arm64/org/lwjgl/opengl/liblwjgl_opengl.dylib", "macos/arm64/org/lwjgl/stb/liblwjgl_stb.dylib",
           "macos/arm64/org/lwjgl/jemalloc/libjemalloc.dylib", "org/sqlite/native/Mac/aarch64/libsqlitejdbc.dylib"]
manifest = {"java": {l + ".dylib": sha(f"{java}/{l}.dylib") for l in javalibs}, "jar": {j: sha(f"{tmp}/{j}") for j in jarlibs}}
try: build = game_build(f"{tmp}/zombie/core/Core.class")
except Exception: build = None
if build: manifest["build"] = build; print("game build", build)
else: print("warning: couldn't read the game build from projectzomboid.jar; the app will run the full library check for every build")
json.dump(manifest, open(out, "w"), indent=1)
PY
echo "prepared $(ls "$OUT" | wc -l) files in $OUT"
