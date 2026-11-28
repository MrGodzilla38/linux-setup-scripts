# Arch Tabanlı Sistemler için Kurulum Betikleri

> **Not:** Bu betikleri kendi kullanımım için oluşturdum. Başka sistemlerde aynı şekilde çalışmayabilir; kullanım sorumluluğu size aittir.

Betikleri `sudo` ile değil, normal kullanıcınızla çalıştırın; gerektiğinde yetki istenir. Sistem ayarlarını değiştirdikleri için önce içeriklerini inceleyin.

---

## 1. DNS kurulumu

`dnscrypt-proxy` ile Cloudflare DNS-over-HTTPS kurar ve test eder.

**Gereksinimler:** Arch tabanlı dağıtım, NetworkManager, etkin Ethernet veya Wi-Fi. Eksik paketleri (`dnscrypt-proxy`, `bind`) betik kurar.

```bash
chmod +x dns-setup.sh
./dns-setup.sh             # kurulum
./dns-setup.sh --restore   # geri alma
```

**Değiştirdikleri:** dnscrypt-proxy yapılandırması ve servisi, etkin bağlantıların DNS ayarları. Ağ kısa süre kesilebilir.

---

## 2. Fuxi-H3 ses düzeltmesi

Kulaklığın sol tarafından ses gelmemesi sorununu (kapalı `PCM,1` kontrolü) giderir.

**Gereksinimler:** USB kimliği `040b:0897` olan Fuxi-H3, PipeWire, WirePlumber.

```bash
sudo pacman -S --needed alsa-utils libpulse pipewire-pulse
chmod +x fuxi-h3-audio-setup.sh
./fuxi-h3-audio-setup.sh            # kurulum
./fuxi-h3-audio-setup.sh check      # yeniden başlattıktan sonra kontrol
./fuxi-h3-audio-setup.sh rollback   # geri alma
```

Kulaklık takılı olmalı. Önce sesi yaklaşık %30'a getirin; testte duyduğunuz tarafı `sol`, `sag`, `ikisi` veya `yok` olarak yazın.

**Değiştirdikleri:** Fuxi mikser ayarları, WirePlumber kuralı ve udev kuralı.

### Başka bir USB kulaklık

Yalnızca sorun kapalı veya `%0` bir mikser kontrolünden kaynaklanıyorsa uyarlanabilir.

1. Bilgileri bulun (`KART`, ikinci komutta gördüğünüz karttır):

   ```bash
   lsusb
   cat /proc/asound/cards
   pactl list short sinks
   pactl list short cards
   amixer -c KART scontents
   ```

2. Betiğin bir kopyasında şunları kendi cihazınıza göre değiştirin:
   - ALSA kart adı (`card=`), çıkış adı (`sink=`), `device.name`
   - USB kimliği (`040b:0897`, `idVendor`, `idProduct`)
   - `PCM` kontrol adları, numaraları ve en yüksek değerleri (`preflight`, `test_pcm`, `test_udev`, `do_install`, udev satırı)
   - `udev_rule`, `wp_rule`, `state` dosya ve klasör adları

3. `bash -n` ile sözdizimini kontrol edin, ardından çalıştırın. Uyarlanan sürüm test edilmemiş sayılır.
