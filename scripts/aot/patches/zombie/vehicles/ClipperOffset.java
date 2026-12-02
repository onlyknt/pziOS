package zombie.vehicles;

import java.nio.ByteBuffer;

/**
 * AOT layout-compatibility patch for zombie.vehicles.ClipperOffset.
 * libPZClipper.dylib's Clipper.n_init() passes Clipper.class (not ClipperOffset.class)
 * to ClipperOffsetInit(), so ClipperOffset JNI functions read `address` using
 * Clipper.address's byte offset (0x10). Including a matching ByteBuffer reference field
 * aligns ClipperOffset.address to 0x10 under SubstrateVM.
 */
public final class ClipperOffset {
    private final long address;
    final ByteBuffer bb = null;

    public ClipperOffset() {
        this.address = this.newInstance();
    }

    private native long newInstance();

    public native void clear();

    public native void addPath(int count, ByteBuffer bb, int joinType, int endType);

    public native void execute(double delta);

    public native int getPolygonCount();

    public native int getPolygon(int index, ByteBuffer bb);

    public enum EndType {
        Polygon,
        Joined,
        Butt,
        Square,
        Round
    }

    public enum JoinType {
        Square,
        Bevel,
        Round,
        Miter
    }
}
