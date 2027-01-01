# Uçtan uca şifreleme ve Auto Send planı

Tarih: 30 Aralık 2026, son güncelleme 31 Aralık 2026. Durum: Adım 1–3 bitti, Adım 4–6 yazılıyor. Tasarım bir kez ayrı bir ajana inceletildi; bulgular bu metne işlendi (bkz. "İncelemenin değiştirdikleri").

## Hedef

1. **Tam şifreleme.** Metinler, resimler, dosyalar ve dosya adları yalnız gönderen ve alan cihazda okunur. Relay onları okuyamaz, değiştiremez ve gruba gizlice cihaz ekleyemez.
2. **Auto Send.** Android telefona gelen doğrulama kodu, kullanıcı bir şey yapmadan Mac'in panosuna gelir.

Protokol, relay veritabanı ve cihaz kimlikleri sıfırdan başlar. Eski sürümler düşünülmez, uyum kodları silinir.

## Kullanıcının göreceği

**Grup aynen kalır.** Gruba giren cihaz bütün üyelerle eşleşmiş olur. Grup içinde metin ve dosya sorusuz gider. Cihaz çıkarma, gruptan ayrılma ve grup adıyla sonradan katılma da kalır. Değişen yalnız katılma anıdır:

| Durum | Bugün | Yeni |
|---|---|---|
| QR ile gruba katılma | Tara, sonra diğer cihazda onayla | Tara, bitti. QR'ı gösteren cihaz "X katıldı" der ve geri alma düğmesi gösterir |
| Dört kelimeyle katılma | Diğer cihazda onayla | Katılan cihaz 6 haneli bir güvenlik sayısı gösterir. Onaylayan cihazda bu sayı yazılır, katılan cihazda "kabul edildi" onaylanır |
| Grupta metin ve dosya | Soru yok | Aynı |
| Tek seferlik kod, QR ile | Yok, QR yalnız grup için | Tara, dosya gelir |
| Tek seferlik kod, 6 hane yazarak | Kodu gir, dosya gelir | Kodu gir; gönderen, karşı ekrandaki güvenlik sayısını yazar; dosya gelir |

## Relay'in yine bileceği şeyler

Kimin kime, ne zaman, hangi yolla ve ne kadar büyük içerik gönderdiği; cihaz adları ve platformlar; IP adresleri ve çevrimiçi saatleri; gruba kimin kimi eklediği; hangi cihazların tanıştığı. Metinler sabit boylara tamamlanır, böylece relay kısa bir kodu uzunluğundan tanıyamaz. "İçerik uçtan uca şifreli" deriz, "relay hiçbir şey bilmez" demeyiz.

## Şifreleme tasarımı

Temel kural: relay'den gelen her bilgi yalnız bir ipucudur. Kimin üye olduğuna, bir teklifin soru gerektirip gerektirmediğine ve gönderenin adına alıcı cihazdaki core karar verir.

### Cihaz kartı

Her cihazın gizli tohumundan bir Ed25519 imza anahtarı türetilir. Kart bu anahtarı, cihaz kimliğini ve adı içerir ve kendi anahtarıyla imzalıdır. Relay'e giriş anahtarı ayrıdır. Eski relay adresleri için olan istisna (`FIRST_RELAYS`, `rust-core/src/identity.rs`) kalkar.

### Oturum anahtarı

Uygulama her açılışta yeni bir X25519 anahtarı üretir, bunu ve bildiği son üye kaydını imzalayıp relay üzerinden duyurur. Gönderen, içeriği alıcının bu anahtarına kapatır. Anahtar yalnız bellekte durur; bağlantı kopunca değişmez, uygulama kapanınca yok olur.

- Eski mesaj yeniden gönderilirse açılamaz, çünkü anahtarı artık yoktur. Aynı oturum içindeki tekrarları bellekteki mesaj kimlikleri yakalar. Saklanan sıra numarası gerekmez.
- Bir cihaz sonradan çalınırsa, daha önce kaydedilmiş şifreli içerik açılamaz.
- Bu, bugünkü davranışa uyar: metin zaten yalnız bağlı cihazlara gider.

### İki cihazın tanışması

Gruba katılma, tek seferlik kod ve tanınan cihaz aynı yolu kullanır.

**QR ile.** QR, kodun yanında 32 baytlık rastgele bir sır ve gösteren cihazın kartının özetini taşır. İki cihaz kartlarını bu sırla doğrulayarak değiştirir. Doğrulama şunları kapsar: rol, sürüm, kod, iki kart, grup kimliği ve son üye kaydı. Sır QR her açıldığında yenidir, tek katılma için ve en çok iki dakika geçerlidir, pencere kapanınca ölür. Yalnız QR'ı gösteren cihaz yanıt verir.

**Yazarak.** Yazılan kodu relay de bildiği için kod tek başına güven vermez.

1. Katılan cihaz şunun özetini gönderir: rol, sürüm, kod, kartı ve yeni bir rastgele değer.
2. Onaylayan cihazın kullanıcısı isteği açar. Ancak o zaman bu cihaz kartını, kendi rastgele değerini, grup kimliğini ve son üye kaydını gönderir.
3. Katılan cihaz kartını ve rastgele değerini açar. Onaylayan, özetle karşılaştırır.
4. İki cihaz bütün bu mesajlardan aynı 6 haneli sayıyı hesaplar.
5. Katılan cihaz sayıyı gösterir, kullanıcı onu onaylayan cihaza yazar. Katılan cihazın kullanıcısı da diğer cihazın kabul ettiğini onaylar. Bu olmadan katılan cihaz hiçbir şeyi kabul etmez.
6. İki taraf bütün konuşmayı imzalayarak kapatır. Üye kaydı ancak bundan sonra yazılır.

Aynı anda tek tanışma yürür. Yanlış sayı tanışmayı bitirir, kısa sürede en çok üç deneme yapılır. Araya giren birinin her denemede şansı milyonda birdir.

Bugünkü iki kolaylık kalkar: grubun 10 dakika herkese açılması ve boş gruba onaysız girilmesi (`backend/internal/store/membership.go`).

### Üye defteri

Grup üyeliğini imzalı bir kayıt zinciri belirler: "A, C'yi ekledi", "B, C'yi çıkardı", "C ayrıldı".

- Grubun kimliği ilk kaydın özetidir.
- Her kayıt bir öncekinin özetini içerir ve o an üye olan bir cihazca imzalanır.
- Cihaz yalnız bildiği son kaydı devam ettiren bir defteri kabul eder. Uzunluğa bakılmaz.
- Yeni üye yalnız, tanıştığı cihazın imzaladığı kendi eklenme kaydını içeren defteri kabul eder.
- Relay bir kaydı yalnız son kaydın devamıysa ekler. İki üye aynı anda yazarsa ikincisi yeniden okur ve yeniden imzalar.
- Her mesaj gönderenin bildiği son kaydı taşır. Birbirini tutmayan iki defter görülürse gönderim durur ve kullanıcı uyarılır.
- Çıkarılan cihaza artık hiçbir şey şifrelenmez.

Sınırı: relay ile çıkarılmış bir üye birlikte çalışırsa, çıkarma kaydını henüz almamış bir cihazı ayrı bir deftere çekebilir. O cihaz diğer üyelerden ilk mesajı alınca bu ortaya çıkar. Relay ayrıca bir kaydı geciktirebilir.

### Metin

Her alıcı için ayrı ayrı, alıcının oturum anahtarına HPKE (RFC 9180) "base" kipiyle kapatılır ve gönderenin Ed25519 anahtarıyla imzalanır. İmza mesaj türünü, gönderen ve alıcıyı, mesaj kimliğini, son üye kaydını ve şifreli içeriğin tamamını kapsar.

HPKE'nin "auth" kipi kullanılmaz: alıcının anahtarını ele geçiren biri o kiple herkesin adına mesaj uydurabilir (RFC 9180, 9.1.1) ve standardın yeni taslağı bu kipi kaldırıyor.

Kapalı metin ikili veri olarak gider, çünkü Base64 en uzun metni (400.000 bayt) relay'in 512 KB'lık mesaj sınırının üstüne çıkarır. Core bugün ikili veriyi yalnız yanıtlarda kabul ediyor (`rust-core/src/transport.rs`); olaylar için de eklenir. Alıcı imzalı bir "aldım" döner, böylece relay'in yuttuğu metin fark edilir.

### Dosya

- Her aktarımın kendi rastgele anahtarı vardır. İki tarafın şifreli aktarım listesinde durur ve aktarım bitince silinir.
- 256 KB'lık her parça XChaCha20-Poly1305 ve rastgele nonce ile şifrelenir. Aktarım kimliği ve parça numarası da korunur. Ek yük parça başına 40 bayttır (yaklaşık %0,015).
- Dosya adı, türü, boyutu, parça sayısı ve SHA-256 özeti kapalı ve imzalı teklifin içindedir. Relay yalnız boyutu görür; kota ve sınırlar böyle çalışmayı sürdürür. Alıcı dosyayı yayınlamadan önce bütün özeti yine karşılaştırır.
- Alıcı kabul etmeden yeniden açılırsa teklif yeni oturum anahtarına yeniden kapatılır. Kabulden sonra iki taraf da anahtarı saklar.
- Relay aynı parçanın veya teklifin ilk halini tutar ve tekrarını başarı sayar. Bugün farklı baytları reddediyor (`backend/internal/server/transfer_v2.go`), yeniden şifrelenen parça ise her seferinde farklıdır.
- Alıcının "aldım" yanıtı imzalıdır ve aktarım kimliğini ve özeti içerir.
- Doğrudan (LAN) bağlantı aynı şifreli parçaları taşır. Adres ve bağlantı anahtarı da kapalı gider. `rust-core/src/lan.rs` içindeki ayrı şifreleme kalkar.
- Resimler ve zengin metin bugün de dosya yolunu kullandığı için kapsama girer.

### Tanınan cihazlar

İzin ver, sor, reddet kuralı ve kart alıcı cihazda saklanır. Bugün kuralı relay tutuyor ve `needsApproval` ile uygulamaya söylüyor; bunu core hesaplar. Relay'in karşı tarafa kendiliğinden kayıt açması kalkar. Kart değişirse aktarım durur ve kullanıcı uyarılır.

### Saklama

Kalıcı güven verisi: tohum, üye defteri, tanınan kartlar ve kuralları. Core bunu, uygulamanın gösterdiği klasöre kendisi yazar ve şifreler. Uygulama, bugünkü gibi yalnız sistemin gizli deposunda 32 baytlık bir anahtar tutar. Açık her aktarımın dosya anahtarı da bu klasörde şifreli durur ve aktarım bitince silinir. Gruba ekleme ancak diske yazılınca, çıkarma hemen geçerli olur.

### Kabul edilen sınırlar

- Çalınan ve kilidi açılan bir cihaz, çıkarılana kadar grubun üyesidir.
- **Bağımsız denetim yok.** Yaygın kütüphaneler kullanıyoruz (`hpke`, `chacha20poly1305`, `ed25519-dalek`). `hpke`'nin eski bir sürümünü Cloudflare incelemiş, ücretli bir denetimi yok. Bizim protokolümüzü insan bir uzman denetlemedi; bunu gizlemeyiz.

## Auto Send tasarımı

Android denemesinin sonuçları:

| Bulgu | Nerede denendi |
|---|---|
| Android 16, bilgisayarla eşleşmemiş uygulamadan İngilizce kodları gizliyor; eşleşince yedi kodun hepsi okunuyor | Emülatör, test SMS'i, iki tur, eşleşme komutla kaydedildi |
| Eşleşmeden sonra dinleyici yeniden bağlanmazsa kod gizli kalıyor; uygulama bunu kendisi yapabiliyor | Emülatör |
| Telefon Mac'i Bluetooth ile 7 saniyede buluyor, ama yalnız Mac'in Bluetooth ayarları açıkken | Pixel 5, Android 14 |
| SMS bildiriminin başlığı gönderen numarasıdır ve kodla karışabilir | Emülatör |

- **Ön koşul:** telefon ve Mac aynı gruptadır. Şifreleme için ayrıca bir kurulum gerekmez.
- **Kurulum:** telefonda "Doğrulama kodlarını gönder" açılır. Ne okunduğunu ve nereye gittiğini anlatan bir açıklama gelir, hedef bilgisayarlar seçilir, Android 15 ve üstünde bilgisayar Bluetooth ile eşleştirilir, bildirim erişimi verilir. "Dene" düğmesi örnek kod gönderir.
- **Dinleyici:** yalnız seçili uygulamalara bakar, başta sadece SMS uygulamasına. Mesajın başlığına değil metnine bakar.
- **Kod tanıma:** Rust core'da, `regex` crate ile. 4–8 hane, `123 456`, `123-456`, `G-123456`; yakınında "kod", "şifre", "onay", "code" gibi bir sözcük olmalı. Tutar, tarih, telefon ve kart sonu kod sayılmaz.
- **Gönderim:** kod, gönderenin adı veya numarası ve uygulama adı gider; mesajın geri kalanı telefonda kalır. `ConnectionNeed` içine `AutoSend` nedeni eklenir: telefon bağlanır, gönderir, ayrılır. Bilgisayara ulaşılamazsa bir dakika dener ve bırakır.
- **Mac:** kodun kimden geldiği gösterilir ("482913, Banka, Pixel 5'ten"), çünkü kullanıcı neyi onayladığını görmelidir. Kod panoya `ClipboardAccess.writePrivate` ile yazılır, geçmişe girmez, Universal Clipboard ile diğer cihazlara geçmez (`currentHostOnly`, bugün ayarlı değil) ve değişmediyse bir dakika sonra silinir.
- **Kabul:** Mac bu türü yalnız kullanıcının açtığı telefonlardan ve yalnız kod biçimindeyse kabul eder. Yoksa bir üye bu yolla panoya iz bırakmadan metin koyabilir.
- **Hedef:** telefon bilgisayarı adıyla değil kartıyla hatırlar.
- **Bluetooth görünürlüğü:** bilgisayarın Bluetooth ayarları açıkken telefon onu bulur; Mac'teki düğme bu ayarları açar. Bu yol Pixel 5 ile denendi. Mac'in kendini duyurması yapılmadı: ek bir izin ister ve denenmedi.

## Adımlar

Dal: `feat/mac-mcp` üzerinden `feat/e2ee`. Her adım test edilir ve ayrı commit olur. Ara sürüm yoktur: hepsi bitince tek sürüm çıkar.

### Adım 1: Protokol belgesi ve ikinci inceleme

Mesajların bayt düzeyinde tarifi, neyin imzalandığı ve özetlendiği. Kod yazılmadan önce yeniden bağımsız incelenir. Belge: `docs/encryption-protocol.md`.

**Bitti sayılır:** incelemede açık kalan kritik veya yüksek bulgu yok.

### Adım 2: Core'da şifreleme temeli

Kart, oturum anahtarı, tanışma, üye defteri, kapatma ve açma, saklama. Ağ yok.

**Bitti sayılır:** testler şunları reddediyor: katılan cihaza sunulan sahte grup, sayı tutturma denemesi, kendi mesajının geri yansıtılması, yanlış veya süresi geçmiş QR sırrı, çatallanan defter, çıkarmadan önceki defterin yeni üyeye verilmesi, çıkarılmış üyenin kaydı, bir alıcının gönderen adına uydurduğu mesaj, tekrar edilen mesaj. İki kayıt arasında çökme ve yedekten dönme denendi. HPKE, RFC 9180 test değerlerini geçiyor.

### Adım 3: Relay ve bütün aktarımlar

Tanışma mesajları, üye defteri ve oturum anahtarları; kapalı metin; dosyalar, relay ve LAN üzerinden; tek seferlik kodlar; tanınan cihazlar. Boş veritabanı, eski geçiş kodlarının silinmesi.

**Bitti sayılır:** gerçek relay ile üç core gruba katılıyor, metin ve dosya gönderiyor, bir üye çıkarılıyor. Kesinti, uygulamayı kapatıp devam ve yol değiştirme çalışıyor. Bozulan, yer değiştiren veya eksik parça ve aktarım sırasında değişen kaynak dosya reddediliyor. "Kötü relay" testi Adım 2'deki saldırıları ağ üzerinden deniyor ve başaramıyor. Relay'in gördüğü bütün mesajları tarayan test bilinen içeriği bulamıyor. 1 GB'lık dosyada hız bugünkü sürümle karşılaştırıldı.

**Sonuç (2026-12-31):** ölçütlerin hepsi karşılandı; testler `rust-core/tests/go_backend.rs` içinde, kötü relay oradaki `Spy`. 1 GiB'lık dosya aynı Mac'te iki program arasında relay ile 7,3 yerine 9,1 saniye, doğrudan 6,1 yerine 7,0 saniye sürüyor. Relay'in artık bir ayarı daha var: `RELAY_ORIGINS`, cihazların onu tanıdığı adres. Yeni relay açılırken eski veritabanındaki gruplar ve cihazlar silinir, aylık trafik ve istatistik kalır.

İki bağımsız ajan relay'i ve core'un ağ kısmını inceledi: 3 kritik, 6 yüksek, 17 daha düşük bulgu. Hepsi giderildi, önemli olanların testi var. Aynı ajanlar düzeltmeleri de kontrol etti; bu ikinci turda çıkan yan etkiler de giderildi. En ağırları:

- Relay kendi uydurduğu bir olayı ("metin geldi") doğrudan uygulamaya geçirebiliyordu. Artık relay'den gelen hiçbir olay uygulamaya geçmiyor.
- Relay bir aktarımın yolunu başka gösterip "sor" kuralını atlatabiliyordu. Artık yalnız gönderenin imzaladığı yol geçerli.
- Bir yabancı, başkasının cihazını kendi grubuna yazarak veya izin listesine koyarak onu meşgul edebiliyor ve kilitleyebiliyordu. Artık relay bir cihazı yalnız kendisinin sorduğu grupla ilişkilendiriyor.
- Son adımda iptal eden cihaz yine de gruba girebiliyordu. O adımdan sonra iptal yerine geri alma var.

### Adım 4: Mac ve Android

QR ile sorusuz katılma, güvenlik sayısı ekranları, tek seferlik koda QR, saklama.

**Bitti sayılır:** Mac ve Pixel 5 iki yoldan da eşleşiyor, metin ve dosya iki yönde gidiyor. "Sor" kuralındaki cihaz, relay aksini söylese de soruyor.

### Adım 5: Auto Send

Dinleyici, kod tanıma, kurulum ekranı ve Mac'te özel pano.

**Bitti sayılır:** Pixel 5'te ekran kapalıyken gelen gerçek SMS'in kodu Mac panosunda. Android 16 emülatöründe eşleşmeli akış çalışıyor. Telefon uzun süre boştayken de denendi. Tanıma testleri denemedeki yedi mesajı ve karşı örnekleri geçiyor.

### Adım 6: Windows ve iOS

Aynı ekranlar. Windows'un QR üreticisi (`native/windows/Domain/QrCode.cs`) yalnız kısa kodlar için yazılmış, uzun içerik için genişletilir.

iOS için [Kestirmeler eylemi](native-apps.md#verification-codes-with-shortcuts) eklendi. Kullanıcı bilgisayarları seçer ve Mesaj otomasyonunu kurar. SendCopy mesajı telefonda işler, yalnızca doğrulama kodunu gönderir. Kilitli gerçek iPhone'da SMS ile deneme bekliyor.

### Adım 7: Son inceleme ve yayın

- Kodun ayrı bir güvenlik incelemesi.
- Gerçek bir Android 15 veya üstü telefonda Auto Send denemesi. Ödünç telefon yeterli.
- `THREAT-MODEL.md`, `docs/transfer-protocol.md`, gizlilik politikası ve mağaza metinleri.
- App Store'un şifreleme soruları yeniden cevaplanır; belge veya yıl sonu bildirimi gerekebilir ([Apple](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations)). Play "Data safety" formu güncellenir.
- Relay ve dört uygulama birlikte çıkar.

### Sonra

Serbest regex kuralları ve kopyalama tetikleyicisi (Mac, Windows).

## Riskler

| Risk | Etki | Önlem |
|---|---|---|
| Protokolde kendi hatamız | Şifreleme var görünür ama korumaz | Koddan önce protokol belgesi ve inceleme, "kötü relay" testleri, son inceleme |
| Kullanıcı güvenlik sayısına bakmadan geçer | Araya girme fark edilmez | Sayı seçilmez, yazılır; QR öne çıkarılır |
| Gerçek Android 15+ telefon emülatörden farklı davranır | Auto Send kod okuyamaz | Yayından önce gerçek telefon denemesi |
| Google Play bildirim erişimini sorgular | Yayın gecikir | Uygulama içi açıklama ve onay ([Play politikası](https://support.google.com/googleplay/android-developer/answer/10144311)) |
| Bütün cihazlar kaybolur veya silinir | Grup geri gelmez | Beklenen davranış: yeni grup kurulur |

## İncelemenin değiştirdikleri

| Bulgu | Önem | Düzeltme |
|---|---|---|
| Sayıyı yalnız onaylayan kontrol ediyordu; relay katılanı sahte gruba alabilirdi | Kritik | İki taraf da onaylar |
| Sabit kartlardan hesaplanan sayı tutturulabilirdi | Kritik | Her tanışmada iki rastgele değer, sıralı açma, deneme sınırı |
| Çıkarılmış üye defteri çatallayabilirdi | Yüksek | Yalnız bilinen son kaydın devamı, mesajlarda son kayıt |
| Sorulup sorulmayacağına relay karar veriyordu | Yüksek | Karar alıcının core'unda |
| Saklanan sıra numaraları çökme ve yedekten dönmede bozuluyordu | Yüksek | Oturum anahtarı |
| Bir alıcı, gönderen adına mesaj uydurabilirdi | Yüksek | Alıcı başına kapatma ve imza |
| Yeniden şifrelenen parçayı relay reddederdi | Orta | Relay ilk hali tutar |
| Kod, kimden geldiği görünmeden panoya düşüyordu | Orta | Gönderen gösterilir, pano temizlenir |
| Ara sürümde şifresiz dosya kalıyordu | Orta | Ara sürüm yok, hepsi birlikte çıkar |

Oturum anahtarı da incelemenin önerisidir ve kendisi henüz incelenmedi. Adım 1'deki ikinci inceleme bunun için var.

## Kararlar

1. QR ile katılırken onay sorusu yok. Yerine "X katıldı" bildirimi ve geri alma gelir.
2. Yazarak katılırken güvenlik sayısı atlanamaz.
3. Ara sürüm yok, eski sürümler düşünülmez.
