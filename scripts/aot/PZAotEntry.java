package com.knt.pzios.aot;

import org.graalvm.nativeimage.ImageSingletons;
import org.graalvm.nativeimage.IsolateThread;
import org.graalvm.nativeimage.RuntimeOptions;
import org.graalvm.nativeimage.c.function.CEntryPoint;
import org.graalvm.nativeimage.c.type.CCharPointerPointer;
import org.graalvm.nativeimage.c.type.CTypeConversion;
import org.graalvm.nativeimage.impl.RuntimeSystemPropertiesSupport;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Native Image entry point invoked by HostApp/Sources/main.m in AOT mode.
 * Applies -Xmx/-Xms and -D system properties (including RuntimeSystemPropertiesSupport
 * before StaticProperty initializes), then launches Project Zomboid.
 */
public final class PZAotEntry {
    private static long parseSizeBytes(String spec) {
        if (spec == null || spec.isEmpty()) return -1;
        char last = Character.toLowerCase(spec.charAt(spec.length() - 1));
        long mult = 1L;
        String num = spec;
        if (last == 'k') { mult = 1024L; num = spec.substring(0, spec.length() - 1); }
        else if (last == 'm') { mult = 1024L * 1024L; num = spec.substring(0, spec.length() - 1); }
        else if (last == 'g') { mult = 1024L * 1024L * 1024L; num = spec.substring(0, spec.length() - 1); }
        return Long.parseLong(num) * mult;
    }

    private static void seedInitialProperties(Map<String, String> props) {
        if (ImageSingletons.contains(RuntimeSystemPropertiesSupport.class)) {
            RuntimeSystemPropertiesSupport sps = ImageSingletons.lookup(RuntimeSystemPropertiesSupport.class);
            for (Map.Entry<String, String> e : props.entrySet()) {
                sps.initializeProperty(e.getKey(), e.getValue());
            }
        }
    }

    private static void setRuntimeLong(String name, long bytes) {
        try {
            RuntimeOptions.set(name, bytes);
        } catch (Throwable t) {
            System.err.println("aot: RuntimeOptions.set(" + name + ") failed: " + t);
        }
    }

    private static void setRuntimeBool(String name, boolean value) {
        try {
            RuntimeOptions.set(name, value);
        } catch (Throwable t) {
            System.err.println("aot: RuntimeOptions.set(" + name + ") failed: " + t);
        }
    }

    private static String getRuntimeOption(String name) {
        try {
            return String.valueOf(RuntimeOptions.get(name));
        } catch (Throwable t) {
            return "n/a";
        }
    }

    @CEntryPoint(name = "pz_aot_launch")
    public static int launch(IsolateThread thread, int argc, CCharPointerPointer argv) {
        try {
            Map<String, String> props = new LinkedHashMap<>();
            // LWJGL, LWJGLX, and PZ expect macOS/Darwin semantics on Apple platforms.
            props.put("os.name", "Mac OS X");
            // Bundled iOS dylibs are retagged/codesigned, so their SHA-1 differs from JAR .sha1 entries.
            props.put("org.lwjgl.util.NoHashChecks", "true");

            String memLog = System.getenv("ZOMIOS_MEMLOG");
            if (memLog != null && !memLog.isEmpty() && !"0".equals(memLog)) {
                setRuntimeBool("PrintGC", true);
            }

            List<String> appArgs = new ArrayList<>();
            for (int i = 0; i < argc; i++) {
                String arg = CTypeConversion.toJavaString(argv.read(i));
                if (arg == null) continue;
                if (arg.startsWith("-D")) {
                    int eq = arg.indexOf('=');
                    if (eq > 2) {
                        props.put(arg.substring(2, eq), arg.substring(eq + 1));
                    } else if (arg.length() > 2) {
                        props.put(arg.substring(2), "");
                    }
                } else if (arg.startsWith("-Xmx")) {
                    long bytes = parseSizeBytes(arg.substring(4));
                    if (bytes > 0) setRuntimeLong("MaxHeapSize", bytes);
                } else if (arg.startsWith("-Xms")) {
                    long bytes = parseSizeBytes(arg.substring(4));
                    if (bytes > 0) setRuntimeLong("MinHeapSize", bytes);
                } else if (!arg.startsWith("-Xs")) {
                    appArgs.add(arg);
                }
            }

            // Apply Serial GC profile (CompactingOldGen is baked at image build time).
            // Only query reachable AdaptiveCollectionPolicy Serial GC options (MaxHeapFree, MaxNewSize, PrintGC);
            // ExpectedEdenSize is LibGraalCollectionPolicy-only and throws if passed to RuntimeOptions.get().
            String gcProfile = props.getOrDefault("pzios.aot.gc", "balanced");
            if ("pzgc".equals(gcProfile)) {
                setRuntimeLong("MaxHeapFree", 64L * 1024L * 1024L);
                setRuntimeLong("MaxNewSize", 64L * 1024L * 1024L);
            } else if ("lowmem".equals(gcProfile)) {
                setRuntimeLong("MaxHeapFree", 16L * 1024L * 1024L);
                setRuntimeLong("MaxNewSize", 48L * 1024L * 1024L);
            } else {
                gcProfile = "balanced";
                setRuntimeLong("MaxHeapFree", 64L * 1024L * 1024L);
                setRuntimeLong("MaxNewSize", 160L * 1024L * 1024L);
            }

            // Seed initial properties before StaticProperty / NativeLibraries$LibraryPaths touch them.
            try {
                seedInitialProperties(props);
            } catch (Throwable t) {
                System.err.println("aot: initial property seed skipped: " + t);
            }
            for (Map.Entry<String, String> e : props.entrySet()) {
                System.setProperty(e.getKey(), e.getValue());
            }

            System.out.println("aot: os.name=" + System.getProperty("os.name") + " user.home=" + System.getProperty("user.home") + " java.library.path=" + System.getProperty("java.library.path"));
            System.out.println("aot: gc=" + gcProfile + " maxMemory=" + (Runtime.getRuntime().maxMemory() / (1024L * 1024L)) + "MB MaxHeapFree=" + getRuntimeOption("MaxHeapFree") + " MaxNewSize=" + getRuntimeOption("MaxNewSize") + " PrintGC=" + getRuntimeOption("PrintGC"));

            zombie.gameStates.MainScreenState.main(appArgs.toArray(new String[0]));
            return 0;
        } catch (Throwable t) {
            t.printStackTrace();
            return 1;
        }
    }
}
