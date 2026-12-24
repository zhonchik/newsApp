/// Shared distance policy for article navigation, independent of media controls.
public enum ReaderSwipe {
    public static func direction(horizontal: Double, vertical: Double) -> Int? {
        guard horizontal.isFinite, vertical.isFinite,
              abs(horizontal) > max(70, abs(vertical) * 2) else { return nil }
        return horizontal < 0 ? 1 : -1
    }
}
