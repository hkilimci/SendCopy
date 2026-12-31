using SendCopy.Domain;
using Xunit;

public class PairingWordsTests
{
    private static PairingWords Words(params string[] words) => words.Select((word, box) => (word, box)).Aggregate(PairingWords.Empty, (all, w) => all.Typed(w.word, w.box).Words);

    [Fact]
    public void Each_word_gets_its_own_box()
    {
        var (words, next) = PairingWords.Empty.Typed("Riv", 0);
        Assert.Equal(("riv", null), (words.Words[0], next));
        (words, next) = words.Typed("River ", 0);
        Assert.Equal(["river", "", "", ""], words.Words);
        Assert.Equal(1, next);
        (words, next) = words.Typed("stone-c", 1);
        Assert.Equal(["river", "stone", "c", ""], words.Words);
        Assert.Equal((2, false), (next, words.IsComplete));
        (words, next) = words.Typed("", 1);
        Assert.Equal(["river", "", "c", ""], words.Words);
        Assert.Null(next);
    }

    [Fact]
    public void Pasted_code_fills_all_boxes()
    {
        var (words, next) = Words("x").Typed(" Cloud-lamp-river-stone\n", 2);
        Assert.Equal(("cloud-lamp-river-stone", 3, true), (words.Code, next, words.IsComplete));
        Assert.Equal("a-b-c-d", Words("a", "b", "c").Typed("d e f", 3).Words.Code);
        Assert.Equal("a---", Words("a", "b").Typed(" ", 1).Words.Code);
    }
}

public class GroupTextTests
{
    private readonly GroupText _text = new();

    [Fact]
    public void Each_new_text_goes_once()
    {
        Assert.Equal("a", _text.Next("a"));
        Assert.Null(_text.Next("a"));
        Assert.Equal("b", _text.Next("b"));
        Assert.Equal("a", _text.Next("a"));
        Assert.Null(_text.Next(" \n"));
        Assert.Null(_text.Next(null));
    }

    [Fact]
    public void Text_that_did_not_arrive_can_be_copied_again()
    {
        _text.Next("a");
        _text.Failed("a");
        Assert.Equal("a", _text.Next("a"));
        Assert.Equal("b", _text.Next("b"));
        _text.Failed("a");
        Assert.Null(_text.Next("b"));
    }

    [Fact]
    public void Text_of_the_group_does_not_go_back()
    {
        _text.Received("a");
        _text.Received(null);
        Assert.Null(_text.Next("a"));
        Assert.Equal("b", _text.Next("b"));
    }

    [Fact]
    public void Text_that_does_not_fit_into_a_message_stays_here()
    {
        Assert.Null(_text.Next(new('x', 400_001)));
        Assert.Null(_text.Next(new('ğ', 200_001)));
        Assert.Equal(400_000, _text.Next(new('x', 400_000))?.Length);
    }
}

public class PicturePartsTests
{
    [Fact]
    public void Parts_overlap_and_end_at_the_edge()
    {
        Assert.Equal([0], PictureParts.Starts(1));
        Assert.Equal([0], PictureParts.Starts(1280));
        Assert.Equal([0, 10], PictureParts.Starts(1290));
        Assert.Equal([0, 1120, 2240], PictureParts.Starts(3520));
        Assert.Equal([0, 440, 880], PictureParts.Starts(1480, side: 600));
        foreach (var length in new[] { 1281, 2400, 2401, 5120, 40_000 })
        {
            var starts = PictureParts.Starts(length);
            Assert.Equal((0, length - PictureParts.Side), (starts[0], starts[^1]));
            Assert.All(starts.Zip(starts.Skip(1)), pair => Assert.InRange(pair.Second - pair.First, 1, PictureParts.Side - 160));
        }
    }

    [Fact]
    public void Shared_lines_stay_once() =>
        Assert.Equal("a\nb\nc", PictureParts.Join(["a\r\nb", "", "b\n \nc", "a"]));
}

public class KnownDeviceTests
{
    [Fact]
    public void Unknown_rule_lets_nothing_in()
    {
        Assert.Equal(["ask", "allow", "deny"], Enum.GetValues<DeviceRule>().Select(rule => rule.WireName()));
        foreach (var rule in Enum.GetValues<DeviceRule>()) Assert.Equal(rule, DeviceRules.Parse(rule.WireName()));
        Assert.Equal(DeviceRule.Deny, DeviceRules.Parse("anything new"));
    }
}

public class MeetingTests
{
    private static Meeting At(MeetingStage stage, bool isHost = true) => new(stage, MeetingPurpose.Join, isHost);

    [Fact]
    public void Number_was_right_only_after_the_question_for_it()
    {
        var typed = At(MeetingStage.Finishing).After(At(MeetingStage.EnterNumber));
        Assert.True(typed.IsAccepted);
        // The core tells about the last step more than once.
        Assert.True(At(MeetingStage.Finishing).After(typed).IsAccepted);
        Assert.False(At(MeetingStage.Finishing).After(null).IsAccepted);
        Assert.False(At(MeetingStage.Finishing).After(At(MeetingStage.Waiting)).IsAccepted);
        Assert.False(At(MeetingStage.Finishing, isHost: false).After(At(MeetingStage.Confirm, isHost: false)).IsAccepted);
    }

    [Fact]
    public void Numbers_and_codes_have_six_digits()
    {
        Assert.Equal("123456", SixDigits.Normalize(" 123-456 7"));
        Assert.Equal("12", SixDigits.Normalize("12a٣"));
        Assert.Equal(("123 456", "12"), (SixDigits.Spaced("123456"), SixDigits.Spaced("12")));
    }
}
