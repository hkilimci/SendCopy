using System.Security.Cryptography;
using System.Text;
using SendCopy.Domain;
using Xunit;

/// The expected modules come from the encoder of macOS (CIQRCodeGenerator, correction level M).
public class QrCodeTests
{
    private static string Modules(string text)
    {
        var code = QrCode.Of(text)!;
        return string.Join('\n', Enumerable.Range(0, code.Size).Select(y => string.Concat(Enumerable.Range(0, code.Size).Select(x => code[x, y] ? '#' : '.'))));
    }

    [Fact]
    public void Pairing_code_becomes_known_modules() => Assert.Equal(
        """
        #######..#####....#######
        #.....#..#.#..##..#.....#
        #.###.#.#.#...###.#.###.#
        #.###.#.#....###..#.###.#
        #.###.#.##.###..#.#.###.#
        #.....#.###...###.#.....#
        #######.#.#.#.#.#.#######
        ........#...#..##........
        #.#####...#..####.#####..
        #.#.#....#......#..#...#.
        .#..#####......###.######
        ##...#.....##.#.#..##..##
        ..#####.##.#.##..##.###..
        #...#..#..#.##..#..#.....
        #..#..##......##.##....##
        #.#....#.#..#.######.....
        #.###.####..###.#####.#.#
        ........#.#...###...##.#.
        #######...###...#.#.#####
        #.....#.#..#....#...##...
        #.###.#.#.##...##########
        #.###.#.###.##..#.###.###
        #.###.#.#....###...#....#
        #.....#...#.##.###.##...#
        #######.###.#.#..##...###
        """.ReplaceLineEndings("\n"), Modules("river-stone-cloud-lamp"));

    /// One text for each of the eight masks.
    [Theory]
    [InlineData("borrowing-squirt-pelt-poach", "72FD43B9DBD03792691C544F5D673AAC1B3A7057852512110A402AA6BCF5AF88")]
    [InlineData("anchor-wreckage-lyricist-glucose", "AADDBF05ECB8DAC1F952D8860D7A6775AB9F2FA440FB20ADB42500F6896C163C")]
    [InlineData("river-stone-cloud-lamp", "B1AEBEE4A80871286AE465C100DC4E1B265B441D4A748034BAF9E57C7E2A077C")]
    [InlineData("jinx-banknote-tightrope-phoniness", "622B39984B788987081D75DFC064E78EE3B5469DB7E431B5E3B81569FE78A156")]
    [InlineData("require-avid-bobcat-thinner", "9B98FFA3052F9C3D9B173129DA73BA4BD8D53695E6B38F0886EE38AD7271845A")]
    [InlineData("poppy-pregnancy-heroics-axis", "D24DB26D4EA3B14994D32EC02727E29B7841DDBD1BAE5D94E2DE7DFFC12AB0CD")]
    [InlineData("daredevil-guide-camcorder-parchment", "33ABD09D5B446CF7511C7B3DE383D27F8E872CB3B1F55D6A07F6087414B479EE")]
    [InlineData("banana-vanity-numbly-deviation", "313E572B7B18320D04859C137A42C6946D092BB2C592CD7F764B29143D4E4755")]
    public void Every_mask_gives_known_modules(string text, string hash) =>
        Assert.Equal(hash, Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Modules(text)))));

    /// The longest words of a pairing code have nine letters, so a code has at most 39 characters.
    [Fact]
    public void Size_follows_the_length()
    {
        Assert.Equal([21, 21, 25, 25, 29, 29], new[] { 1, 14, 15, 26, 27, 42 }.Select(length => QrCode.Of(new('a', length))!.Size));
        Assert.Null(QrCode.Of(new('a', 43)));
    }
}
