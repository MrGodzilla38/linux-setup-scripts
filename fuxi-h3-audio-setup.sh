#!/usr/bin/env bash
# Fuxi-H3 (040b:0897): sol kanal sessiz duzeltmesi.
# Kullanim: bash fuxi-h3-audio-setup.sh [install|check|rollback]
set -Eeuo pipefail

card="FuxiH3"
sink="alsa_output.usb-XiiSound_Technology_Corporation_Fuxi-H3-00.analog-stereo"
udev_rule="/etc/udev/rules.d/91-fuxi-h3-pcm1.rules"
wp_dir="$HOME/.config/wireplumber/wireplumber.conf.d"
wp_rule="$wp_dir/51-fuxi-h3-fix.conf"
state="$HOME/.local/state/fuxi-h3-audio-setup"
alsa_state="/var/lib/alsa/asound.state"

die() { printf 'HATA: %s\n' "$*" >&2; exit 1; }

pcm1_get() {
    amixer -c "$card" sget 'PCM',1 |
        sed -n 's/.*Playback \([0-9][0-9]*\) \[.*/\1/p' | head -n1
}

# Kurulum basarisiz olursa veya geri almada onceki durumu yukler
restore_previous() {
    if [[ -f $state/wp.orig ]]; then
        cp "$state/wp.orig" "$wp_rule"
    else
        rm -f "$wp_rule"
    fi
    systemctl --user restart wireplumber
    sleep 3
    sudo alsactl -f "$state/card.state" restore "$card"
}

channel_test() {
    local left right
    echo "Sol/sag testi basliyor."
    PIPEWIRE_NODE="$sink" speaker-test -D pipewire -c 2 -t wav -l 1 || return 1
    read -rp "'Front Left' nereden duyuldu? (sol/sag/ikisi/yok): " left || return 1
    read -rp "'Front Right' nereden duyuldu? (sol/sag/ikisi/yok): " right || return 1
    [[ ${left,,} == sol && ( ${right,,} == sag || ${right,,} == sağ ) ]]
}

preflight() {
    [[ $EUID -ne 0 ]] || die "sudo ile degil, normal kullanici olarak calistirin."
    local cmd
    for cmd in amixer alsactl speaker-test pactl sudo udevadm; do
        command -v "$cmd" >/dev/null || die "Eksik komut: $cmd"
    done
    grep -qi '040b:0897' "/proc/asound/$card/usbid" 2>/dev/null ||
        die "Fuxi-H3 (040b:0897) bulunamadi. Kulakligi takin."
    [[ -n $(pcm1_get) ]] || die "PCM,1 kontrolu okunamadi."
}

do_install() {
    # Ilk calistirmadaki durum saklanir, tekrar calistirinca ezilmez
    mkdir -p "$state" "$wp_dir"
    if [[ ! -f $state/backup.done ]]; then
        sudo alsactl -f "$state/card.state" store "$card"
        if [[ -f $wp_rule ]]; then cp "$wp_rule" "$state/wp.orig"; fi
        if [[ -f $udev_rule ]]; then cp "$udev_rule" "$state/udev.orig"; fi
        if [[ -f $alsa_state ]]; then sudo cat "$alsa_state" > "$state/asound.state.orig"; fi
        touch "$state/backup.done"
    fi

    echo "Once masaustu ses seviyesini kisin (yaklasik %30)."
    read -rp "Hazir olunca Enter'a basin..."

    # Test onaylanmazsa veya betik yarida kesilirse eski duruma don
    trap 'restore_previous; echo "Onceki ayarlar geri yuklendi."' EXIT

    cat > "$wp_rule" <<'EOF'
monitor.alsa.rules = [
  {
    matches = [
      { device.name = "alsa_card.usb-XiiSound_Technology_Corporation_Fuxi-H3-00" }
    ]
    actions = {
      update-props = {
        api.alsa.soft-mixer = true
        api.alsa.ignore-dB = true
        api.alsa.split-enable = false
      }
    }
  }
]
EOF
    systemctl --user restart wireplumber
    sleep 3

    amixer -q -c "$card" sset 'PCM',0 100% unmute
    amixer -q -c "$card" sset 'PCM',1 100% unmute

    LC_ALL=C pactl list short sinks | grep -F "$sink" >/dev/null || die "Fuxi ses cikisi bulunamadi."
    channel_test || die "Test onaylanmadi. Kalici kural kurulmadi."

    # Her takilista ve acilista, alsa-restore'dan (90-) sonra calisir
    sudo tee "$udev_rule" >/dev/null <<'EOF'
ACTION=="add", SUBSYSTEM=="sound", KERNEL=="controlC*", ATTRS{idVendor}=="040b", ATTRS{idProduct}=="0897", RUN+="/usr/bin/amixer -q -c %n sset PCM,0 100 unmute", RUN+="/usr/bin/amixer -q -c %n sset PCM,1 100 unmute"
EOF
    sudo chmod 644 "$udev_rule"
    sudo udevadm control --reload-rules
    # Yalnizca bu kartin ALSA durumu kaydedilir
    sudo alsactl store "$card"

    trap - EXIT
    echo "Kurulum tamam. Yeniden baslatip: bash fuxi-h3-audio-setup.sh check"
}

do_check() {
    echo "PCM,1 degeri: $(pcm1_get) (beklenen: 100)"
    [[ -f $udev_rule ]] && echo "udev kurali: var" || echo "udev kurali: YOK"
    [[ $(pcm1_get) == 100 ]] || die "PCM,1 100 degil. Kalicilik BASARISIZ."
    channel_test || die "Kanal testi BASARISIZ."
    echo "DOGRULANDI: sol ve sag kanal calisiyor."
}

do_rollback() {
    [[ -f $state/backup.done ]] || die "Yedek bulunamadi: $state"
    if [[ -f $state/udev.orig ]]; then
        sudo install -m 644 "$state/udev.orig" "$udev_rule"
    else
        sudo rm -f "$udev_rule"
    fi
    sudo udevadm control --reload-rules
    restore_previous
    sudo alsactl store "$card"
    echo "Geri alindi. Yedekler duruyor: $state"
}

preflight
case "${1:-install}" in
    install)  do_install ;;
    check)    do_check ;;
    rollback) do_rollback ;;
    *)        die "Kullanim: bash fuxi-h3-audio-setup.sh [install|check|rollback]" ;;
esac
