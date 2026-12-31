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

    /// The longest text of each version. Another text decides which marks, blocks and version numbers are there.
    [Theory]
    [InlineData(14, 21, "5B30F8603F614C137144E89831137D373E2C271B9CB6A50B5E5BEDB4D9384203")]
    [InlineData(26, 25, "987E2F82D5FF924C7E5765C4BEDA8CE58E766627A4B46C906B1B9D4AB529B2C3")]
    [InlineData(42, 29, "099B7EF75FC9692728BAE2A860BD956ED05019F3A6F7861288F6188E0AFE640C")]
    [InlineData(62, 33, "A527FB6E6D7247D6DE8188BDCD888F8B7278F2E7FD6DBF33FED5924611F4E772")]
    [InlineData(84, 37, "68B8ED3DD571FA96E684CFA40A8386630B1B616018BED91304BBC9C67EE203A7")]
    [InlineData(106, 41, "273D6CCE088587E14ED615B831DC57F67B1204B5FDF5622370A1F02A216666EA")]
    [InlineData(122, 45, "792326216C7AD2A9C2B8A559E47868A4D03A5D934FC1D114967DEA3815027ED3")]
    [InlineData(152, 49, "6988A292DB511A04B1D89C27C61F698F48311471D76F0BA18A32B16702474EE2")]
    [InlineData(180, 53, "99E1B90C40DC9D754677970E29CF920D7EECFD3B39A92CA59EAA8920C5BB2A5D")]
    [InlineData(213, 57, "2992BBC8B159594A31511E33DAA5ABB11A9AA2006D9A0ABDC9FC78E564AC2700")]
    [InlineData(251, 61, "90E079441B490159EA93E541E564E478A8D43015AB63076B3767D7CCDF99F922")]
    [InlineData(287, 65, "BABE1C0E3D2411798044C4861C4211C6AAC04B54D23F70C7350000833E815D93")]
    [InlineData(331, 69, "ACDF38343B685FE8AF41527C977392A5A58A90DCB952E0172A38C0A09CCBB1D1")]
    [InlineData(362, 73, "A35354F69CA4DFC5A628AECAF7D38A6A2E6C8939661B7536DCB526B8F5A4FD70")]
    [InlineData(412, 77, "EC16238956A5A2B4A6CBFB3D9E5B5DCC4F21ED48DEFF36117CBA1BA64A821ADB")]
    [InlineData(450, 81, "8397AFB9EAF6E8CA34C093E63BB9D0065484359ED55F4AA0640FF3DCE33BDA02")]
    [InlineData(504, 85, "19FAE74037D149F59A6DF75BCBBBA9B3664BBC131D6EB097D26666D1CBF7576D")]
    [InlineData(560, 89, "61C4850656E9323C5B35AD1DE55FB2951FCE1346ED71596F49DF732DA22870D7")]
    [InlineData(624, 93, "B51B65D2B2D3E37E40234BA6B7E714DA9EA8D645E884B832F187E78569C34906")]
    [InlineData(666, 97, "5303401F690CB7D2D48068200CF14245061DEA19839496954E91BE2AD602EB86")]
    public void Every_version_gives_known_modules(int length, int size, string hash)
    {
        string text = new([.. Enumerable.Range(0, length).Select(i => (char)('a' + (i * i + i / 7) % 26))]);
        Assert.Equal(size, QrCode.Of(text)!.Size);
        Assert.Equal(hash, Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Modules(text)))));
        // One letter more needs the next version, and there is none after the last one.
        Assert.Equal(size == 97 ? null : size + 4, QrCode.Of(text + "a")?.Size);
    }

    /// It has about 200 characters.
    [Fact]
    public void Text_of_a_meeting_fits_into_a_small_code() => Assert.Equal(57, QrCode.Of("SENDCOPY1:" + new string('A', 200))!.Size);
}
