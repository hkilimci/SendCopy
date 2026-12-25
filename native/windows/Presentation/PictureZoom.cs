namespace SendCopy.Presentation;

/// How large a preview shows a picture. Zoom 1 shows all of it.
public static class PictureZoom
{
    public const float Max = 10;

    /// The size at zoom 1. A small picture is not made larger.
    public static (double Width, double Height) Fit(double width, double height, double roomWidth, double roomHeight)
    {
        var share = Math.Min(1, Math.Min(roomWidth / width, roomHeight / height));
        return share > 0 ? (width * share, height * share) : (0, 0);
    }

    /// A double click switches between all of the picture and its real size, or at least twice the size.
    public static float Toggle(float zoom, double width, double fittedWidth) =>
        zoom > 1 || fittedWidth <= 0 ? 1 : (float)Math.Clamp(width / fittedWidth, 2, Max);
}
