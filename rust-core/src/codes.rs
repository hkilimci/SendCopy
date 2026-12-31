//! Finds the verification code in the text of a notification. Only the code leaves the phone, so everything else has to
//! stay behind here. A missed code costs the user a look at the phone; a wrong one sends something private. In doubt
//! there is no code.
use regex::Regex;
use std::sync::LazyLock;

/// Longer texts are no messages with a code.
const LONGEST: usize = 2_000;
/// Characters between the code and the word that names it.
const FARTHEST: usize = 80;

/// A word that says what the number is. The text is folded, see [`fold`].
static WORD: LazyLock<Regex> = LazyLock::new(|| Regex::new(
    r"\b(?:kod|sifre|parola|dogrula|onay|code|codigo|codice|passcode|password|otp|pin\b|verif)").expect("a valid pattern"));
/// Codes that nobody enters to sign in. The number next to one is not wanted either.
static OTHER_CODE: LazyLock<Regex> = LazyLock::new(|| Regex::new(
    r"\b(?:posta|alan|ulke|indirim|kampanya|kupon|promosyon|hediye|davet|referans|hata|urun|qr|promo|discount|coupon|voucher|gift|referral|invite|zip|postal|area|country|error|product)[ -](?:kod|code)\w*").expect("a valid pattern"));
/// What stands between such a word and its number.
static OWN_NUMBER: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"^\W{0,3}(?:(?:is|no|nr|number|numarasi|numaraniz|olan)\b\W{0,3})?$"#).expect("a valid pattern"));
/// Three and three digits, or four to eight together.
static NUMBER: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[0-9]{3}[ -][0-9]{3}|[0-9]{4,8}").expect("a valid pattern"));
/// What makes a number after it something else: money, a unit, a card, more digits.
static AFTER: LazyLock<Regex> = LazyLock::new(|| Regex::new(
    r"^(?:[.,:/][0-9]|[ ]?(?:tl|try|usd|eur|gbp|lira|euro|dolar|dollar|puan|adet|kurus|[€$£₺%])|[ ](?:ile (?:biten|sonlanan)|no'?lu|numarali|yili))(?:\W|$)?").expect("a valid pattern"));
static BEFORE: LazyLock<Regex> = LazyLock::new(|| Regex::new(concat!(
    r"(?:[0-9][.,:/ -]|[*#+€$£₺] ?|[./=]|",
    r"\b(?:sonu|ending|ending in|ends with|son 4 hanesi|last 4 digits|last four digits)[ :]*|",
    r"\b(?:ocak|subat|mart|nisan|mayis|haziran|temmuz|agustos|eylul|ekim|kasim|aralik|january|february|march|april|may|june|july|august|september|october|november|december)[ ,]*|",
    r"\b(?:siparis|takip|fatura|musteri|abone|hesap|kart|police|dosya|basvuru|order|invoice|tracking|customer|account|card|ticket|tel|telefon|phone|call|ref|islem|transaction)\w*(?: (?:no|nr|numara\w*|number|id))?[ .:#]*)$")).expect("a valid pattern"));
/// More digits after a space: another part of a phone number, unless they are how long the code is valid.
static MORE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[ -][0-9]").expect("a valid pattern"));
static VALIDITY: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[ -][0-9]{1,3} ?(?:dk|dakika|sn|saniye|saat|min|sec|hour)").expect("a valid pattern"));

/// Small letters without the marks of Turkish, one character for each, so the places stay the same.
fn fold(text: &str) -> Vec<char> {
    text.chars().take(LONGEST).map(|c| match c {
        'İ' | 'I' | 'ı' => 'i', 'Ş' | 'ş' => 's', 'Ğ' | 'ğ' => 'g', 'Ö' | 'ö' | 'ó' => 'o', 'Ü' | 'ü' => 'u', 'Ç' | 'ç' => 'c',
        c if c.is_whitespace() => ' ', '\u{2010}'..='\u{2015}' => '-', '’' => '\'',
        c => c.to_lowercase().next().unwrap_or(c),
    }).collect()
}

/// The code that the user has to enter, without spaces and hyphens. None if there is none or it is not clear.
pub fn find_code(text: &str) -> Option<String> {
    let folded: String = fold(text).into_iter().collect();
    let others: Vec<_> = OTHER_CODE.find_iter(&folded).map(|found| found.range()).collect();
    let words: Vec<(usize, usize)> = WORD.find_iter(&folded).map(|found| (found.start(), found.end())).filter(|(start, _)| !others.iter().any(|other| other.contains(start))).collect();
    let distance = |from: usize, to: usize| folded[from.min(to)..to.max(from)].chars().count();
    NUMBER.find_iter(&folded).filter(|found| {
        let (before, after) = (&folded[..found.start()], &folded[found.end()..]);
        let is_part = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
        // Google writes G-123456, and its page already shows the G.
        let is_google = before.ends_with("g-") && !is_part(before[..before.len() - 2].chars().next_back());
        !is_part(before.chars().next_back()) && !is_part(after.chars().next()) && !AFTER.is_match(after)
            && !others.iter().any(|other| {
                if other.end <= found.start() { OWN_NUMBER.is_match(&folded[other.end..found.start()]) }
                    else { folded.get(found.end()..other.start).is_some_and(|between| between.trim_matches([' ', '(', ')', '"', '\'']).is_empty()) }
            })
            && (is_google || !BEFORE.is_match(before)) && (!MORE.is_match(after) || VALIDITY.is_match(after))
            // A number that every company in Turkey can have for its phone.
            && !(found.len() == 7 && found.as_str().starts_with("444"))
    }).filter_map(|found| {
        let nearest = words.iter().map(|&(start, end)| if end <= found.start() { distance(end, found.start()) } else { distance(found.end(), start) }).min()?;
        (nearest <= FARTHEST).then(|| (nearest, found.as_str().chars().filter(char::is_ascii_digit).collect::<String>()))
    }).min_by_key(|(nearest, _)| *nearest).map(|(_, code)| code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_code() {
        for (text, code) in [
            // The messages of the trial on a phone.
            ("Your verification code is 482913. Do not share it.", "482913"),
            ("482917 is your login code", "482917"),
            ("Doğrulama kodunuz: 571946. Kimseyle paylaşmayın.", "571946"),
            ("3D Secure şifreniz 804271 ile 1.250,00 TL ödemeyi onaylayabilirsiniz.", "804271"),
            ("Onay kodunuz 7359", "7359"),
            ("G-638152 Google doğrulama kodunuz.", "638152"),
            ("WhatsApp kodunuz: 915-384. Bu kodu paylaşmayın.", "915384"),
            // Others.
            ("Your code: 123 456", "123456"),
            ("ONAY KODU: 48291357", "48291357"),
            ("SIFRENIZ 123987. B002", "123987"),
            ("Kodunuz 482913 3 dakika geçerlidir.", "482913"),
            ("1234 ile biten kartınızla 250 TL ödeme için onay kodunuz 987654", "987654"),
            ("31.12.2026 14:05 tarihli işlem şifreniz: 445566'dır.", "445566"),
            ("<#> 5521 is your Uber code.\nqlRnn4A1sbt", "5521"),
            ("Sipariş no 7654321 için doğrulama kodu 112233", "112233"),
            ("Tek kullanımlık şifreniz:\n\n  906051", "906051"),
            ("Your login code: 482913. ZIP code: 94016. Ref: 781234.", "482913"),
            ("Tu código de verificación es 730184", "730184"),
        ] { assert_eq!(find_code(text).as_deref(), Some(code), "{text}"); }
    }

    #[test]
    fn leaves_everything_else_on_the_phone() {
        for text in [
            "", "Yarın görüşelim mi?", "Yarın saat 1030 gibi gelirim", "Tel: 0532 123 45 67", "Kodunuz için 0850 222 0 724 numarasını arayın",
            "Şifrenizi unuttuysanız 444 0 724 veya 4440724", "Hesabınıza 1250 TL yatırıldı, onay gerekmez", "Onaylanan tutar 1.250,00 TL", "Onaylanan tutar 12500,50 TL",
            "Ödemeniz onaylandı: 2500₺", "31 Aralık 2026 tarihinde şifreniz sona erer", "Şifreniz 31/12/2026 tarihinde sona erer", "Son kullanma 2027-01-15, onay bekleniyor",
            "1234 ile biten kartınızın şifresi değişti", "**** 1234 kartınız onaylandı", "Your card ending in 1234 was verified", "Siparişiniz onaylandı, sipariş no: 12345678",
            "Order #12345678 is verified", "İndirim kodu: 2026YAZ ile alışveriş", "Kampanya kodu 20262026", "Posta kodu 34000", "Your zip code 94016", "Error code 5021",
            "Kargonuz 123456789012 takip numarası ile onaylandı", "Barkod 86912345", "Decoder 4500", "Kod: 12", "Kod: 123456789", "Kod AB12345",
            "Your password was changed. ZIP code 94016.", "Your password changed. ZIP code number 94016.", "Şifreniz değişti. Posta kodu: 34000", "Onaylandı, 34000 posta kodu", "Parolanız yenilendi, kampanya kodunuz 445566",
            "Şifre değişikliği için sendcopy.cc/r/123456 adresini açın",
        ] { assert_eq!(find_code(text), None, "{text}"); }
        assert_eq!(find_code(&format!("Kodunuz {} 482913", "uzun ".repeat(30))), None, "too far away");
        assert_eq!(find_code(&format!("{} kodunuz 482913", "x".repeat(LONGEST))), None, "too long");
    }

    #[test]
    fn a_code_fits_into_its_message() {
        for text in ["Onay kodunuz 7359", "Your code: 123 456"] { assert!(crate::e2e::seal::is_code(&find_code(text).unwrap())); }
    }
}
