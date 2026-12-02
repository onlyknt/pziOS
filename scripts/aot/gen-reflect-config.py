#!/usr/bin/env python3
"""Generate GraalVM reflection & array-instantiation metadata for Project Zomboid AOT.

Discovers:
- Lua-exposed classes (LuaManager$Exposer, @UsedFromLua, LuaManager$GlobalObject)
- Game states (zombie.gameStates.*) and JAXB @Xml* classes
- Reflective constructor/field/Class.forName packages (entity components, scripting
  entity, network packets/anticheats/id, core rendering, ai states, worldgen, profiling)
- Superclasses and interfaces of all discovered classes (without running <clinit>)
- Array instantiation types (<cls>[] plus primitives and common 2D arrays) in GraalVM 25
  reachability-metadata.json format for PZArrayUtil / ArrayReflection / PerformanceProfileProbeList.
"""

import json
import os
import subprocess
import sys
import tempfile
import zipfile


FULL_REFLECT_PREFIXES = (
    "zombie.entity.components.",
    "zombie.scripting.entity.",
    "zombie.network.packets.",
    "zombie.network.anticheats.",
    "zombie.network.id.",
    "zombie.core.rendering.",
    "zombie.ai.states.",
    "zombie.iso.worldgen.",
    "zombie.core.profiling.",
    "zombie.Lua.LuaManager",
)

ARRAY_SCAN_PREFIXES = (
    "zombie/",
    "fmod/",
    "org/lwjgl/util/vector/",
    "org/joml/",
)

PRIMITIVE_ARRAYS = [
    "boolean[]",
    "byte[]",
    "short[]",
    "char[]",
    "int[]",
    "long[]",
    "float[]",
    "double[]",
]

COMMON_2D_ARRAYS = [
    "java.lang.Object[][]",
    "java.lang.String[][]",
    "int[][]",
    "float[][]",
    "double[][]",
    "byte[][]",
    "boolean[][]",
]

JAVA_WALKER_SRC = """\
import java.io.*;
import java.util.*;

public final class WalkHierarchy {
    private static void visit(Class<?> c, Set<String> out) {
        if (c == null) return;
        String name = c.getName();
        if ("java.lang.Object".equals(name)) return;
        if (!out.add(name)) return;
        try {
            Class<?> sup = c.getSuperclass();
            if (sup != null) visit(sup, out);
        } catch (Throwable ignored) {}
        try {
            for (Class<?> iface : c.getInterfaces()) {
                visit(iface, out);
            }
        } catch (Throwable ignored) {}
    }

    public static void main(String[] args) throws Exception {
        ClassLoader cl = WalkHierarchy.class.getClassLoader();
        Set<String> out = new TreeSet<>();
        try (BufferedReader br = new BufferedReader(new FileReader(args[0]))) {
            String line;
            while ((line = br.readLine()) != null) {
                line = line.trim();
                if (line.isEmpty()) continue;
                try {
                    Class<?> c = Class.forName(line, false, cl);
                    visit(c, out);
                } catch (Throwable ignored) {}
            }
        }
        try (PrintWriter pw = new PrintWriter(new FileWriter(args[1]))) {
            for (String s : out) pw.println(s);
        }

        Set<String> verifiedArrays = new TreeSet<>(out);
        try (BufferedReader br = new BufferedReader(new FileReader(args[2]))) {
            String line;
            while ((line = br.readLine()) != null) {
                line = line.trim();
                if (line.isEmpty() || verifiedArrays.contains(line)) continue;
                try {
                    Class.forName(line, false, cl);
                    verifiedArrays.add(line);
                } catch (Throwable ignored) {}
            }
        }
        try (PrintWriter pw = new PrintWriter(new FileWriter(args[3]))) {
            for (String s : verifiedArrays) pw.println(s);
        }
    }
}
"""


def main() -> int:
    if len(sys.argv) not in (4, 5):
        print(
            f"Usage: {sys.argv[0]} <graalvm_home> <aot_jar> <reflect_json> [arrays_metadata_json]",
            file=sys.stderr,
        )
        return 1

    graal_home, aot_jar, output_json = sys.argv[1:4]
    if len(sys.argv) == 5:
        arrays_json = sys.argv[4]
    else:
        arrays_json = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(output_json))),
            "config-generated",
            "reachability-metadata.json",
        )

    javap = os.path.join(graal_home, "bin", "javap")
    javac = os.path.join(graal_home, "bin", "javac")
    java = os.path.join(graal_home, "bin", "java")

    # 1. Extract classes referenced by LuaManager$Exposer
    exposer_out = subprocess.check_output(
        [javap, "-c", "-p", "-cp", aot_jar, "zombie.Lua.LuaManager$Exposer"],
        text=True,
    )
    seeds: set[str] = {
        "zombie.Lua.LuaManager",
        "zombie.Lua.LuaManager$GlobalObject",
        "zombie.Lua.LuaManager$Exposer",
    }
    for line in exposer_out.splitlines():
        if "// class " in line:
            c = line.split("// class ", 1)[1].strip()
            if c.startswith('"') or c.startswith("["):
                continue
            seeds.add(c.replace("/", "."))

    # 2. Scan JAR for @UsedFromLua, JAXB @Xml*, reflective packages, and array-candidate classes
    xml_classes: set[str] = set()
    array_candidates: set[str] = set()
    with zipfile.ZipFile(aot_jar) as zf:
        for name in zf.namelist():
            if not name.endswith(".class"):
                continue
            cname = name[:-6].replace("/", ".")
            if name.startswith(ARRAY_SCAN_PREFIXES):
                array_candidates.add(cname)
            if not name.startswith("zombie/"):
                continue
            if name.startswith("zombie/gameStates/") or cname.startswith(FULL_REFLECT_PREFIXES):
                seeds.add(cname)
            data = zf.read(name)
            if b"Lzombie/UsedFromLua;" in data:
                seeds.add(cname)
            if b"Ljavax/xml/bind/annotation/Xml" in data or b"Ljakarta/xml/bind/annotation/Xml" in data:
                seeds.add(cname)
                xml_classes.add(cname)

    # 3. Walk superclass/interface hierarchy and verify loadable classes without running <clinit>
    with tempfile.TemporaryDirectory() as tmp:
        src_path = os.path.join(tmp, "WalkHierarchy.java")
        in_path = os.path.join(tmp, "seeds.txt")
        out_path = os.path.join(tmp, "resolved.txt")
        arr_in_path = os.path.join(tmp, "arr_candidates.txt")
        arr_out_path = os.path.join(tmp, "arr_verified.txt")
        with open(src_path, "w") as f:
            f.write(JAVA_WALKER_SRC)
        with open(in_path, "w") as f:
            for s in sorted(seeds):
                f.write(s + "\n")
        with open(arr_in_path, "w") as f:
            for s in sorted(array_candidates):
                f.write(s + "\n")

        subprocess.check_call([javac, "-d", tmp, src_path])
        subprocess.check_call(
            [java, "-cp", f"{tmp}:{aot_jar}", "WalkHierarchy", in_path, out_path, arr_in_path, arr_out_path]
        )

        with open(out_path) as f:
            all_classes = sorted({line.strip() for line in f if line.strip()})
        with open(arr_out_path) as f:
            verified_for_arrays = sorted({line.strip() for line in f if line.strip()})

    entries = []
    for cname in all_classes:
        if cname in xml_classes or cname.startswith(FULL_REFLECT_PREFIXES):
            entries.append({
                "name": cname,
                "allDeclaredConstructors": True,
                "allPublicConstructors": True,
                "allDeclaredMethods": True,
                "allPublicMethods": True,
                "allDeclaredFields": True,
                "allPublicFields": True,
            })
        else:
            entries.append({
                "name": cname,
                "allDeclaredConstructors": True,
                "allPublicConstructors": True,
                "allPublicMethods": True,
                "allPublicFields": True,
            })

    os.makedirs(os.path.dirname(os.path.abspath(output_json)), exist_ok=True)
    with open(output_json, "w") as f:
        json.dump(entries, f, indent=2)
        f.write("\n")

    array_types = PRIMITIVE_ARRAYS + COMMON_2D_ARRAYS + [f"{c}[]" for c in verified_for_arrays]
    array_entries = [{"type": t} for t in array_types]
    os.makedirs(os.path.dirname(os.path.abspath(arrays_json)), exist_ok=True)
    with open(arrays_json, "w") as f:
        json.dump({"reflection": array_entries}, f, indent=2)
        f.write("\n")

    required_reflect = [
        "zombie.core.Core",
        "zombie.input.JoypadButton",
        "zombie.Lua.LuaManager$GlobalObject",
        "zombie.core.math.PZMath",
        "zombie.entity.components.combat.Durability",
    ]
    present_reflect = {e["name"] for e in entries}
    missing_reflect = [r for r in required_reflect if r not in present_reflect]

    required_arrays = [
        "zombie.iso.IsoCell$s_performance$renderTiles$PerformRenderTilesLayer[]",
    ]
    present_arrays = set(array_types)
    missing_arrays = [r for r in required_arrays if r not in present_arrays]

    print(
        f"Generated {output_json}: {len(entries)} classes (seeds={len(seeds)}, xml={len(xml_classes)}, missing={missing_reflect})"
    )
    print(
        f"Generated {arrays_json}: {len(array_entries)} array types (missing={missing_arrays})"
    )
    if missing_reflect or missing_arrays:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
