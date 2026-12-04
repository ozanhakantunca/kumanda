<p align="center">
  <img src="Resources/AppIcon/Kumanda.png" width="128" alt="Kumanda simgesi">
</p>

<h1 align="center">Kumanda</h1>

<p align="center">
  Mac'ini Tailscale ağındaki herhangi bir cihazdan, bir link açarak gör ve kontrol et.
  <br>
  <a href="README.md">English</a>
</p>

---

Kumanda, macOS için ücretsiz ve açık kaynaklı bir menü çubuğu uygulamasıdır. Mac'in ekranını
tarayıcıya aktarır, fare, klavye ve dokunma girdisini geri alır. Menü çubuğundan bir link oluştur ya
da bir betiğe veya yapay zekâ ajanına `kumanda link` çalıştırt, sonra linki aynı tailnet'teki bir
telefonda, tablette veya bilgisayarda aç. İzleyen cihaza kurulum yok, VNC istemcisi yok, port
yönlendirme yok, hesap yok.

- **İmleç her zaman görünür**, dokunma beklediğin gibi çalışır: nereye dokunursan oraya tıklar.
- **Düşük gecikme**: tarayıcıda donanım H.264 (WebCodecs), yerel ağda genelde 10–20 ms.
- **Yalnızca tailnet içinden**, süreli ve iptal edilebilir linklerle.

> **Durum: 0.1.1.** Ekransız bir Mac mini'de her gün kullanılıyor. DMG'yi
> [Releases](https://github.com/ozanhakantunca/kumanda/releases/latest) sayfasından indir ya da
> aşağıdaki adımlarla kaynaktan derle.

## Gereksinimler

- macOS 14 Sonoma veya sonrası
- Swift 6.2 veya sonrasını içeren Xcode Command Line Tools (Xcode 26): `xcode-select --install`
- Mac'te ve izleyen cihazda [Tailscale](https://tailscale.com). Tailnet'inde **MagicDNS** ve
  **HTTPS sertifikaları** açık olmalı (Tailscale yönetim paneli → DNS)
- İzleyen cihazda WebCodecs destekli bir tarayıcı: güncel Safari, Chrome, Edge veya Firefox

## Kurulum

### 1. Kur

**DMG ile:** [Releases](https://github.com/ozanhakantunca/kumanda/releases/latest) sayfasından
`Kumanda-<sürüm>.dmg` dosyasını indir, yanındaki `.sha256` dosyasıyla doğrula ve Kumanda'yı
Uygulamalar'a sürükle. Uygulama kendinden imzalı, Apple onaylı (notarized) değil; ilk açılışta sağ tık →
**Aç** de (ya da Sistem Ayarları → Gizlilik ve Güvenlik → **Yine de Aç**). `kumanda` komutu için:

```sh
mkdir -p ~/.local/bin
ln -s /Applications/Kumanda.app/Contents/MacOS/Kumanda ~/.local/bin/kumanda
```

Her sürüm aynı sertifikayla imzalanır; güncellemede izinler korunur.

**Kaynaktan:**

```sh
git clone https://github.com/ozanhakantunca/kumanda.git
cd kumanda
scripts/create-signing-cert.sh --export-p12 ~/kumanda-signing.p12   # bir kez: "Kumanda Self-Signed" kimliğini oluşturur
scripts/install.sh --with-cli       # derler, imzalar, /Applications/Kumanda.app'i ve `kumanda` komutunu kurar
```

`create-signing-cert.sh` giriş anahtar zinciri parolanı bir kez sorar; böylece `codesign` yeni
anahtarı soru sormadan kullanabilir. Parola saklanmaz. `--export-p12` sertifikayı ve anahtarını
yedekler (dışa aktarma parolası bir kez ekrana yazılır). İkisini de güvenli bir yerde tut, asla
commit'leme.

Neden sertifika? macOS, Ekran Kaydı ve Erişilebilirlik izinlerini uygulamanın imzasına bağlar. Her
derlemeyi aynı sertifikayla imzalamak, güncellemede bu izinlerin korunmasını sağlar. Sertifika
olmadan derleme geçici (ad hoc) imzalanır ve macOS her güncellemeden sonra iki izni yeniden ister.

`--with-cli`, `kumanda` komutunu yazılabilirse `/usr/local/bin`'e, değilse `~/.local/bin`'e bağlar.
Kurulum bu klasörün `PATH`'te olmadığını söylerse ekle, örneğin `~/.zshrc` içine:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

### 2. İki izni ver

Kumanda menü çubuğunda görünür ve ilk açılışta bir kurulum penceresi açar (sonradan: menü →
**İzinler…** ya da `kumanda open`).

1. **Ekran Kaydı**, ekranı yakalamak için. Sistem Ayarları → Gizlilik ve Güvenlik → Ekran ve Sistem
   Sesi Kaydı'nda Kumanda'yı aç. macOS **Çık ve Yeniden Aç** önerirse kabul et.
2. **Erişilebilirlik**, fareyi oynatmak ve yazı yazmak için. Sistem Ayarları → Gizlilik ve Güvenlik
   → Erişilebilirlik'te Kumanda'yı aç.

Kumanda bu izinleri hiçbir zaman kendisi vermez veya değiştirmez.

### 3. Tailscale'e bağla

```sh
kumanda setup
```

Bu komut 7443 portu için `tailscale serve` kaydı ekler; yalnızca tailnet içinden erişilir (asla
Funnel değil) ve diğer serve kayıtlarına dokunmaz. Menüdeki **Tailscale'i kur…** aynı işi yapar.

### 4. Girişte başlat (önerilir)

```sh
kumanda login-item on
```

ya da menü → **Girişte aç**. Açık değilse Mac yeniden başladıktan sonra, Kumanda'yı tekrar açana
kadar linkler çalışmaz.

### 5. Kontrol et

```sh
kumanda status        # her şey hazırsa 0 ile çıkar
```

## Kullanım

**Menü çubuğundan:** **Link oluştur** → 30 dakika, 1 saat, 8 saat (varsayılan) ya da Kalıcı seç.
Link panoya kopyalanır ve bir pencere onu QR koduyla gösterir. Sadece izleme linki için bu menüde
**Option** tuşunu basılı tut.

**Komut satırından:**

```sh
kumanda link                       # kontrol linki, varsayılan süre (8 saat)
kumanda link --ttl 1h              # 30m | 1h | 8h | permanent
kumanda link --view-only           # izleyebilir, kontrol edemez
kumanda links                      # aktif linkler ve id'leri
kumanda revoke <id>                # ya da: kumanda revoke --all
```

`kumanda link` yalnızca URL'yi yazar, örneğin `https://example-mac.tail0000.ts.net:7443/l/<token>`.
Uygulama çalışmıyorsa onu başlatır.

**İzleyen cihazda** linki aç:

| Telefon veya tablette | Ne yapar |
|---|---|
| Dokun | Tam o noktaya sol tık (çift tık için iki kez dokun) |
| Basılı tutup sürükle | Tuş basılıyken sürükleme |
| Uzun bas | Sağ tık |
| İki parmakla sürükle | Mac'te kaydırma (yakınlaştırılmışsa görüntüyü kaydırır) |
| İki parmakla sıkıştır | Yalnızca kendi cihazında yakınlaştırma |

Araç çubuğunda klavye düğmesi, Escape, Return, Tab, bir sonraki tuşa uygulanan Command tuşu, uzun
metin ve parolalar için **Metin gönder** alanı ve yakınlaştırmayı sıfırlayan **Sığdır** var. Fare ve
klavyeyle her şey Mac'in başındaymış gibi çalışır.

Biri bağlıyken menü çubuğu simgesi değişir. Bağlantılar, token'lar ve yazılanlar olmadan,
`~/Library/Logs/Kumanda/sessions.log` dosyasına kaydedilir.

### Yapay zekâ ajanları ve betikler için

Ajanına şöyle bir talimat ver: *"Ekran linki istediğimde Mac'te `kumanda link` çalıştır ve yazdığı
URL'yi bana gönder."* Başka bir makineden: `ssh <kullanıcı>@<mac> kumanda link`. Çıkış kodları
hataları ayırt etmeyi kolaylaştırır:

| Kod | Anlamı |
|---|---|
| 0 | Tamam |
| 1 | Başarısız (mesaj stderr'de) |
| 2 | Kumanda başlatılamadı |
| 3 | Bir macOS izni eksik (bir kişinin açması gerekir) |
| 4 | Tailscale yok ya da kurulmamış (`kumanda setup`) |
| 64 | Kullanım hatası |

Sonuçlar stdout'a, mesajlar stderr'e gider. `link`, `links` ve `status` için `--json` var.

## Güvenlik

- Uygulama yalnızca `127.0.0.1:47800`'ü dinler. Tek giriş yolu `tailscale serve`; yani yalnızca
  tailnet'indeki cihazlar, geçerli sertifikalı HTTPS üzerinden ulaşabilir.
- Her link 128 bitlik rastgele bir token taşır. Kumanda yalnızca SHA-256 özetini saklar. Link
  açılınca token, `HttpOnly`, `Secure`, `SameSite=Strict` bir oturum çerezine çevrilir.
- Varsayılan olarak yalnızca senin Tailscale hesabın kabul edilir (`~/.config/kumanda/config.json`
  içindeki `allowedLogins` ile genişletilebilir). Süresi dolan veya iptal edilen linklerin
  bağlantısı hemen kesilir.

Bir sorun bildirmek için [SECURITY.md](SECURITY.md)'ye bak.

## Güncelleme

```sh
cd kumanda
git pull
scripts/install.sh --with-cli
```

Derleme aynı sertifikayla imzalandığı için izinler korunur.

## Kaldırma

```sh
scripts/uninstall.sh                 # Kumanda'yı kapatır; serve kaydını, uygulamayı ve CLI bağlantısını kaldırır
scripts/uninstall.sh --purge-config  # ayarları, linkleri ve kayıtları da siler
```

`--reset-permissions` iki izni de sıfırlar. "Kumanda Self-Signed" sertifikası, sen silene kadar
Anahtar Zinciri Erişimi'nde kalır.

## Sorun giderme

- **`kumanda: command not found`**: `~/.local/bin` `PATH`'te değil (1. adıma bak) ya da doğrudan
  `~/.local/bin/kumanda` çalıştır.
- **Çıkış kodu 3**: `kumanda open` ile pencereyi aç ve eksik izni ver.
- **Çıkış kodu 4**: `kumanda setup` çalıştır. HTTPS kapalı derse Tailscale yönetim panelinde HTTPS
  sertifikalarını aç.
- Başkasının derlediği bir kopya için **"uygulama hasarlı" ya da "açılamıyor"**: uygulama kendinden
  imzalı ve Apple onaylı (notarized) değil. `xattr -dr com.apple.quarantine /Applications/Kumanda.app`
  çalıştır ya da Sistem Ayarları → Gizlilik ve Güvenlik → **Yine de Aç**'ı kullan.
- **Kayıtlar**: `log stream --predicate 'subsystem == "io.github.ozanhakantunca.kumanda"'`.

## Katkı

[CONTRIBUTING.md](CONTRIBUTING.md)'ye bak. Testleri `swift test` ile çalıştır.

## Lisans

GPL-3.0-only. Bkz. [LICENSE](LICENSE).
