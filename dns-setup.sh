#!/usr/bin/env bash
#
# Arch Linux + NetworkManager + dnscrypt-proxy ile Cloudflare DNS-over-HTTPS.
#
#   ./dns-setup.sh             kurar ve test eder
#   ./dns-setup.sh --restore   DHCP/otomatik DNS'e döner
#
set -Eeuo pipefail

readonly GREEN=$'\033[0;32m'
readonly RED=$'\033[0;31m'
readonly ORANGE=$'\033[38;5;208m'
readonly WHITE=$'\033[0;97m'
readonly RESET=$'\033[0m'

readonly LOCAL_DNS="127.0.0.1"
readonly SERVICE="dnscrypt-proxy.service"
readonly SOCKET="dnscrypt-proxy.socket"
readonly TEST_DOMAIN="discord.com"

# Yollar yalnızca sınama amacıyla ortam değişkenleriyle değiştirilebilir.
readonly CONFIG="${DNS_SETUP_CONFIG:-/etc/dnscrypt-proxy/dnscrypt-proxy.toml}"
readonly STATE_DIR="${DNS_SETUP_STATE_DIR:-/var/lib/dns-setup}"
readonly RESOLV_CONF="${DNS_SETUP_RESOLV_CONF:-/etc/resolv.conf}"
readonly NSSWITCH="${DNS_SETUP_NSSWITCH:-/etc/nsswitch.conf}"

TMP_DIR=""
ARMED=""                 # "install" veya "restore": yarıda kalırsa geri alınacak işlem
NM_TOUCHED=0
STATE_CREATED=0
SERVICE_WAS_ACTIVE=0
SERVICE_WAS_ENABLED=0
SOCKET_WAS_ACTIVE=0
SOCKET_WAS_ENABLED=0

ACTIVE_UUIDS=()
declare -A DEVICE_OF=()
TARGETS=()

TEST_NAMES=("dnscrypt-proxy servisi" "Yerel DNS yanıtı (dig)" "Sistem DNS çözümlemesi (getent)")
TEST_STATE=("skip" "skip" "skip")
TEST_NOTE=("çalıştırılmadı" "çalıştırılmadı" "çalıştırılmadı")
RESOLVED_IPS=""

# ---------------------------------------------------------------- çıktı

ok()     { printf '%s[BAŞARILI] %s%s\n' "$GREEN" "$*" "$RESET"; }
fail()   { printf '%s[BAŞARISIZ] %s%s\n' "$RED" "$*" "$RESET" >&2; }
info()   { printf '%s[BİLGİ]%s %s%s%s\n' "$ORANGE" "$RESET" "$WHITE" "$*" "$RESET"; }
warn()   { printf '%s[UYARI]%s %s%s%s\n' "$ORANGE" "$RESET" "$WHITE" "$*" "$RESET"; }
header() { printf '\n%s==> %s%s\n' "$GREEN" "$*" "$RESET"; }
bullet() { printf '  %s•%s %s%s%s\n' "$GREEN" "$RESET" "$WHITE" "$*" "$RESET"; }
die()    { fail "$*"; exit 1; }

# ---------------------------------------------------------------- NetworkManager

# Çeviriden ve ':' kaçışlarından etkilenmeyen nmcli okuması.
nm_get() {
    LC_ALL=C nmcli --escape no -g "$1" connection show uuid "$2"
}

nm_dns() {
    local value
    value="$(nm_get "$1" "$2")" || return 1
    value="${value//|/,}"
    printf '%s' "${value// /}"
}

nm_name() {
    nm_get connection.id "$1" 2>/dev/null || printf '%s' "$1"
}

load_active_profiles() {
    local list uuid type device
    list="$(LC_ALL=C nmcli -t -f UUID,TYPE,DEVICE connection show --active)" ||
        die "NetworkManager'dan etkin bağlantılar okunamadı."
    ACTIVE_UUIDS=()
    DEVICE_OF=()
    while IFS=: read -r uuid type device; do
        case "$type" in
            802-3-ethernet | 802-11-wireless)
                ACTIVE_UUIDS+=("$uuid")
                DEVICE_OF["$uuid"]="$device"
                ;;
        esac
    done <<<"$list"
}

# Satır biçimi: uuid|ipv4.ignore-auto-dns|ipv4.dns|ipv6.ignore-auto-dns|ipv6.dns
snapshot_line() {
    local uuid="$1" ignore4 dns4 ignore6 dns6
    ignore4="$(nm_get ipv4.ignore-auto-dns "$uuid")" || return 1
    dns4="$(nm_dns ipv4.dns "$uuid")" || return 1
    ignore6="$(nm_get ipv6.ignore-auto-dns "$uuid")" || return 1
    dns6="$(nm_dns ipv6.dns "$uuid")" || return 1
    [[ -n "$ignore4" && -n "$ignore6" ]] || return 1
    printf '%s|%s|%s|%s|%s\n' "$uuid" "$ignore4" "$dns4" "$ignore6" "$dns6"
}

set_profile_dns() {
    sudo nmcli connection modify uuid "$1" \
        ipv4.ignore-auto-dns "$2" ipv4.dns "$3" \
        ipv6.ignore-auto-dns "$4" ipv6.dns "$5"
}

# Yalnızca zaten etkin olan profili yeniden etkinleştirir.
reactivate() {
    local uuid="$1"
    [[ -n "${DEVICE_OF[$uuid]:-}" ]] || return 0
    sudo nmcli --wait 45 connection up uuid "$uuid" ifname "${DEVICE_OF[$uuid]}" >/dev/null
}

apply_snapshot() {
    local file="$1" failed=0 uuid ignore4 dns4 ignore6 dns6
    while IFS='|' read -r -u 3 uuid ignore4 dns4 ignore6 dns6; do
        # Hiç değişmemiş profilde yazma yapılmaz; yalnızca yeniden etkinleştirilir.
        if { [[ "$(snapshot_line "$uuid")" == "$uuid|$ignore4|$dns4|$ignore6|$dns6" ]] ||
            set_profile_dns "$uuid" "$ignore4" "$dns4" "$ignore6" "$dns6"; } && reactivate "$uuid"; then
            ok "$(nm_name "$uuid"): önceki DNS ayarları geri yüklendi."
        else
            fail "$(nm_name "$uuid"): önceki DNS ayarları geri yüklenemedi (UUID: $uuid)."
            failed=1
        fi
    done 3<"$file"
    return "$failed"
}

# ---------------------------------------------------------------- sistem durumu

dig_local() {
    local output
    output="$(dig "@$LOCAL_DNS" -p 53 "$TEST_DOMAIN" A +time=2 +tries=1 +short 2>/dev/null)" || return 1
    grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' <<<"$output"
}

system_lookup() {
    local output
    output="$(getent ahostsv4 "$TEST_DOMAIN" 2>/dev/null)" || return 1
    RESOLVED_IPS="$(awk '{print $1}' <<<"$output" | sort -u)"
    [[ -n "$RESOLVED_IPS" ]]
}

retry() {
    local attempts="$1" i
    shift
    for ((i = 1; i <= attempts; i++)); do
        "$@" && return 0
        ((i == attempts)) || sleep 2
    done
    return 1
}

resolv_servers() {
    awk '$1 == "nameserver" {print $2}' "$RESOLV_CONF" 2>/dev/null
}

uses_resolved() {
    local servers
    servers="$(resolv_servers)"
    grep -Eqx '127\.0\.0\.5[34]' <<<"$servers" && return 0
    systemctl is-active --quiet systemd-resolved.service &&
        grep -Eq '^[[:space:]]*hosts:.*[[:space:]]resolve([[:space:]]|$)' "$NSSWITCH" 2>/dev/null
}

# systemd-resolved'in kullandığı tüm sunucuları satır satır yazar.
resolved_servers() {
    local output
    output="$(LC_ALL=C resolvectl dns 2>/dev/null)" || return 1
    sed -E 's/^(Global|Link [0-9]+ \([^)]*\)):[[:space:]]*//' <<<"$output" |
        tr -s ' ' '\n' | sed '/^$/d'
}

# Başarılıysa sistemin DNS yolu yalnızca yerel proxy'yi gösteriyor demektir.
system_points_local() {
    local servers
    if uses_resolved; then
        servers="$(resolved_servers)" || return 1
    else
        servers="$(resolv_servers)"
    fi
    [[ -n "$servers" ]] && ! grep -Fqvx "$LOCAL_DNS" <<<"$servers"
}

system_uses_local() {
    local servers
    if uses_resolved; then
        servers="$(resolved_servers)" || return 0   # okunamıyorsa güvenli tarafta kal
    else
        servers="$(resolv_servers)"
    fi
    grep -Fqx "$LOCAL_DNS" <<<"$servers"
}

system_independent() { ! system_uses_local && system_lookup; }

port53_conflict() {
    local listeners line
    listeners="$(sudo ss -H -lntup)" || die "53 numaralı port denetlenemedi (ss)."
    while read -r line; do
        [[ -n "$line" ]] || continue
        [[ "$line" == *'"dnscrypt-proxy"'* ]] && continue
        # Paketin kendi socket birimi dinliyorsa kurulum sırasında kapatılacak.
        if [[ "$line" == *'"systemd"'* ]] && ((SOCKET_WAS_ACTIVE)); then
            continue
        fi
        printf '%s\n' "$line"
    done < <(awk '$5 ~ /^(127\.0\.0\.1|0\.0\.0\.0|\*|\[::\]):53$/' <<<"$listeners")
}

# ---------------------------------------------------------------- testler

set_test() {
    TEST_STATE[$1]="$2"
    TEST_NOTE[$1]="$3"
    if [[ "$2" == pass ]]; then
        ok "Test $(($1 + 1))/3: $3"
    else
        fail "Test $(($1 + 1))/3: $3"
    fi
}

test_service() {
    if systemctl is-active --quiet "$SERVICE"; then
        set_test 0 pass "dnscrypt-proxy servisi çalışıyor."
    else
        set_test 0 fail "dnscrypt-proxy servisi çalışmıyor. Günlük: journalctl -u $SERVICE"
        return 1
    fi
}

test_local() {
    if retry "$1" dig_local; then
        set_test 1 pass "$LOCAL_DNS:53, $TEST_DOMAIN sorgusunu yanıtlıyor."
    else
        set_test 1 fail "$LOCAL_DNS:53, $TEST_DOMAIN için IPv4 yanıtı vermedi."
        return 1
    fi
}

test_system() {
    if ! retry 10 system_lookup; then
        set_test 2 fail "Sistem DNS'i $TEST_DOMAIN adresini çözemedi."
        return 1
    fi
    if ! retry 5 system_points_local; then
        set_test 2 fail "$TEST_DOMAIN çözülüyor ancak sistem DNS yolu yalnızca $LOCAL_DNS değil (VPN, systemd-resolved veya elle yönetilen resolv.conf olabilir)."
        return 1
    fi
    set_test 2 pass "Sistem DNS'i $LOCAL_DNS üzerinden $TEST_DOMAIN adresini çözüyor."
}

summary() {
    local status="$1" i passed=0 failed=0 skipped=0 ip

    header "DNS KURULUM ÖZETİ"
    if [[ "$status" == success ]]; then
        ok "Kurulum tamamlandı."
        bullet "Kullanılan DNS: Cloudflare DNS-over-HTTPS (DoH)"
    else
        fail "Kurulum başarısız."
        bullet "Hedeflenen DNS (etkin edilmedi): Cloudflare DNS-over-HTTPS (DoH)"
    fi
    bullet "DNS sağlayıcı: Cloudflare"
    bullet "Yerel DNS adresi: $LOCAL_DNS:53"
    bullet "Servis adı: $SERVICE"

    header "Test sonuçları"
    for i in 0 1 2; do
        case "${TEST_STATE[$i]}" in
            pass) passed=$((passed + 1)); ok "${TEST_NAMES[$i]}" ;;
            fail) failed=$((failed + 1)); fail "${TEST_NAMES[$i]}: ${TEST_NOTE[$i]}" ;;
            *) skipped=$((skipped + 1)); warn "${TEST_NAMES[$i]}: çalıştırılmadı" ;;
        esac
    done
    bullet "Başarılı test sayısı: $passed"
    bullet "Başarısız test sayısı: $failed"
    bullet "Çalıştırılmayan test sayısı: $skipped"

    header "Çözümlenen IPv4 adresleri ($TEST_DOMAIN)"
    if [[ -n "$RESOLVED_IPS" ]]; then
        while read -r ip; do bullet "$ip"; done <<<"$RESOLVED_IPS"
    else
        bullet "Yok"
    fi
}

# ---------------------------------------------------------------- geri alma

rollback_install() {
    local failed=0 tested_ips="$RESOLVED_IPS"

    header "Kurulum öncesi duruma dönülüyor"

    if ! sudo cp -a "$TMP_DIR/config.before" "$CONFIG"; then
        fail "$CONFIG geri yüklenemedi."
        failed=1
    fi

    # Önceden çalışan proxy, ağ ayarlarından önce eski yapılandırmasıyla açılır.
    if ((SERVICE_WAS_ACTIVE)); then
        sudo systemctl restart "$SERVICE" || { fail "$SERVICE yeniden başlatılamadı."; failed=1; }
    fi

    if ((NM_TOUCHED)); then
        apply_snapshot "$TMP_DIR/profiles.before" || failed=1
    fi

    if ((failed)); then
        fail "Geri alma eksik kaldı; $SERVICE bağlantıyı koparmamak için olduğu gibi bırakıldı."
        warn "Önceki ayarların kaydı: $STATE_DIR/profiles"
        warn "Elle denetle: nmcli connection show ; ./dns-setup.sh --restore"
        return 1
    fi

    if ((!SERVICE_WAS_ACTIVE)); then
        sudo systemctl stop "$SERVICE" || failed=1
    fi
    if ((!SERVICE_WAS_ENABLED)); then
        sudo systemctl disable "$SERVICE" >/dev/null 2>&1 || failed=1
    fi
    if ((SOCKET_WAS_ENABLED)); then
        sudo systemctl enable "$SOCKET" >/dev/null 2>&1 || failed=1
    fi
    if ((SOCKET_WAS_ACTIVE)); then
        sudo systemctl start "$SOCKET" || failed=1
    fi

    if ((failed)); then
        fail "Servislerin önceki durumu tam olarak geri yüklenemedi."
        return 1
    fi

    if ((STATE_CREATED)); then
        sudo rm -rf -- "$STATE_DIR"
    fi
    ok "Yapılandırma, bağlantı profilleri ve servis durumu geri yüklendi."

    if retry 5 system_lookup; then
        ok "Geri alma sonrasında $TEST_DOMAIN çözülebiliyor."
    else
        fail "Geri alma sonrasında $TEST_DOMAIN çözülemiyor; ağ bağlantısını denetle."
    fi
    RESOLVED_IPS="$tested_ips"
}

rollback_restore() {
    header "Geri yükleme öncesindeki ayarlara dönülüyor"
    if ((SERVICE_WAS_ENABLED)); then
        sudo systemctl enable "$SERVICE" >/dev/null 2>&1 || fail "$SERVICE etkinleştirilemedi."
    fi
    sudo systemctl start "$SERVICE" || fail "$SERVICE yeniden başlatılamadı."
    if apply_snapshot "$TMP_DIR/profiles.before"; then
        ok "Geri yükleme öncesindeki DNS ayarları korundu."
    else
        fail "Bazı profiller eski hâline döndürülemedi: nmcli connection show"
    fi
}

on_exit() {
    local status=$?
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    case "$ARMED" in
        install)
            rollback_install
            summary failure
            ((status)) || status=1
            ;;
        restore)
            rollback_restore
            fail "Geri yükleme tamamlanamadı."
            ((status)) || status=1
            ;;
    esac
    [[ -z "$TMP_DIR" ]] || rm -rf -- "$TMP_DIR"
    exit "$status"
}

# ---------------------------------------------------------------- kurulum

record_service_state() {
    systemctl is-active --quiet "$SERVICE" && SERVICE_WAS_ACTIVE=1
    systemctl is-enabled --quiet "$SERVICE" 2>/dev/null && SERVICE_WAS_ENABLED=1
    systemctl is-active --quiet "$SOCKET" && SOCKET_WAS_ACTIVE=1
    systemctl is-enabled --quiet "$SOCKET" 2>/dev/null && SOCKET_WAS_ENABLED=1
    return 0
}

install_packages() {
    local package missing=()
    header "Paketler denetleniyor"
    for package in dnscrypt-proxy bind; do
        pacman -Qq "$package" >/dev/null 2>&1 || missing+=("$package")
    done
    if ((${#missing[@]})); then
        info "Kurulacak paketler: ${missing[*]}"
        sudo pacman -S --needed --noconfirm "${missing[@]}" ||
            die "Paket kurulamadı. DNS ayarları değiştirilmedi. Önce 'sudo pacman -Syu' çalıştırıp yeniden dene."
    fi
    ok "dnscrypt-proxy ve bind kurulu."
}

# Yalnızca ilk [bölüm] satırından önceki (genel) ayarları değiştirir.
render_config() {
    awk '
        BEGIN {
            n = split("server_names listen_addresses ipv4_servers ipv6_servers dnscrypt_servers doh_servers odoh_servers", order, " ")
            value["server_names"] = "[\047cloudflare\047]"
            value["listen_addresses"] = "[\047127.0.0.1:53\047]"
            value["ipv4_servers"] = "true"
            value["ipv6_servers"] = "false"
            value["dnscrypt_servers"] = "false"
            value["doh_servers"] = "true"
            value["odoh_servers"] = "false"
        }
        function add_missing(    i) {
            for (i = 1; i <= n; i++)
                if (!(order[i] in done_key)) {
                    print order[i] " = " value[order[i]]
                    done_key[order[i]] = 1
                }
        }
        skipping { if ($0 ~ /\][[:space:]]*(#.*)?$/) skipping = 0; next }
        !in_section && /^[[:space:]]*\[/ { add_missing(); print ""; in_section = 1 }
        !in_section && /^[[:space:]]*[a-z0-9_]+[[:space:]]*=/ {
            key = $0
            sub(/^[[:space:]]*/, "", key)
            sub(/[[:space:]]*=.*/, "", key)
            if (key in value) {
                print key " = " value[key]
                done_key[key] = 1
                # Çok satırlı dizinin kalan satırlarını atla.
                if ($0 ~ /=[[:space:]]*\[/ && $0 !~ /\]/) skipping = 1
                next
            }
        }
        { print }
        END { if (!in_section) add_missing() }
    ' "$1"
}

save_state() {
    local line uuid
    if ! sudo test -d "$STATE_DIR"; then
        STATE_CREATED=1
        sudo install -d -m 0755 "$STATE_DIR"
    fi
    if ! sudo test -f "$STATE_DIR/config.orig"; then
        sudo cp -a "$TMP_DIR/config.before" "$STATE_DIR/config.orig"
    fi
    : >"$TMP_DIR/profiles.state"
    if [[ -f "$STATE_DIR/profiles" ]]; then
        cat "$STATE_DIR/profiles" >"$TMP_DIR/profiles.state"
    fi
    # İlk kaydedilen değerler korunur; yalnızca yeni profiller eklenir.
    while IFS= read -r line; do
        uuid="${line%%|*}"
        grep -q "^$uuid|" "$TMP_DIR/profiles.state" || printf '%s\n' "$line" >>"$TMP_DIR/profiles.state"
    done <"$TMP_DIR/profiles.before"
    sudo install -m 0644 "$TMP_DIR/profiles.state" "$STATE_DIR/profiles"
}

install_dns() {
    local uuid method conflict

    load_active_profiles
    TARGETS=()
    for uuid in "${ACTIVE_UUIDS[@]}"; do
        method="$(nm_get ipv4.method "$uuid")" || die "Bağlantı profili okunamadı: $uuid"
        case "$method" in
            auto | manual) TARGETS+=("$uuid") ;;
            *) warn "$(nm_name "$uuid"): ipv4.method=$method olduğu için atlandı." ;;
        esac
    done
    ((${#TARGETS[@]})) || die "DNS atanabilecek etkin Ethernet/Wi-Fi bağlantısı bulunamadı."

    info "Yapılandırılacak bağlantılar:"
    for uuid in "${TARGETS[@]}"; do
        bullet "$(nm_name "$uuid") (${DEVICE_OF[$uuid]})"
    done

    sudo -v || die "sudo yetkisi alınamadı."
    install_packages
    [[ -f "$CONFIG" ]] || die "Yapılandırma dosyası bulunamadı: $CONFIG"

    record_service_state
    conflict="$(port53_conflict)"
    if [[ -n "$conflict" ]]; then
        printf '%s\n' "$conflict" >&2
        die "53 numaralı portu başka bir program kullanıyor. DNS ayarları değiştirilmedi."
    fi

    sudo cat "$CONFIG" | tee "$TMP_DIR/config.original-content" >/dev/null
    sudo cp -a "$CONFIG" "$TMP_DIR/config.before"
    render_config "$TMP_DIR/config.original-content" >"$TMP_DIR/config.new"

    : >"$TMP_DIR/profiles.before"
    for uuid in "${TARGETS[@]}"; do
        snapshot_line "$uuid" >>"$TMP_DIR/profiles.before" ||
            die "Mevcut DNS ayarları yedeklenemedi. Hiçbir ağ ayarı değiştirilmedi."
    done

    ARMED="install"
    save_state

    header "Cloudflare DoH yapılandırılıyor"
    sudo cp "$TMP_DIR/config.new" "$CONFIG"
    sudo install -m 0644 "$TMP_DIR/config.new" "$STATE_DIR/config.applied"
    ok "Yapılandırma yazıldı (özgün kopya: $STATE_DIR/config.orig)."

    header "dnscrypt-proxy başlatılıyor"
    if ((SOCKET_WAS_ACTIVE || SOCKET_WAS_ENABLED)); then
        info "Dinleme adresiyle çakışmaması için $SOCKET kapatılıyor."
        sudo systemctl disable --now "$SOCKET"
    fi
    sudo systemctl enable "$SERVICE" || die "$SERVICE etkinleştirilemedi."
    if ! sudo systemctl restart "$SERVICE"; then
        set_test 0 fail "$SERVICE başlatılamadı. Günlük: journalctl -u $SERVICE"
        exit 1
    fi

    header "Ağ ayarları değiştirilmeden önce yerel proxy sınanıyor"
    test_service || exit 1
    test_local 30 || exit 1

    header "NetworkManager bağlantılarına yerel DNS atanıyor"
    NM_TOUCHED=1
    for uuid in "${TARGETS[@]}"; do
        set_profile_dns "$uuid" yes "$LOCAL_DNS" yes "" ||
            die "$(nm_name "$uuid"): DNS atanamadı."
        reactivate "$uuid" || die "$(nm_name "$uuid"): bağlantı yeniden etkinleştirilemedi."
        ok "$(nm_name "$uuid") → $LOCAL_DNS"
    done

    header "Son DNS testleri"
    local failed=0
    test_service || failed=1
    test_local 10 || failed=1
    test_system || failed=1
    ((!failed)) || exit 1

    ARMED=""
    summary success
    info "Geri almak için: ./dns-setup.sh --restore"
    info "Testler DNS çözümlemesini doğrular; DoH trafiğinin şifrelendiğini ayrıca ölçmez."
}

# ---------------------------------------------------------------- --restore

restore_dns() {
    local list uuid type dns4 method saved line ignore4 ignore6 dns6 failed=0 proxy_healthy=0
    local -A wanted=()

    sudo -v || die "sudo yetkisi alınamadı."
    load_active_profiles
    record_service_state

    # Hedefler: kurulumun kaydettiği profiller ve 127.0.0.1 gösteren tüm profiller.
    list="$(LC_ALL=C nmcli -t -f UUID,TYPE connection show)" || die "Bağlantı profilleri okunamadı."
    while IFS=: read -r uuid type; do
        case "$type" in
            802-3-ethernet | 802-11-wireless) ;;
            *) continue ;;
        esac
        dns4="$(nm_dns ipv4.dns "$uuid")" || die "Profil okunamadı: $uuid"
        if [[ ",$dns4," == *",$LOCAL_DNS,"* ]] ||
            grep -qs "^$uuid|" "$STATE_DIR/profiles"; then
            wanted["$uuid"]=1
        fi
    done <<<"$list"

    : >"$TMP_DIR/profiles.before"
    : >"$TMP_DIR/profiles.target"
    for uuid in "${!wanted[@]}"; do
        snapshot_line "$uuid" >>"$TMP_DIR/profiles.before" ||
            die "Mevcut ayarlar yedeklenemedi; hiçbir şey değiştirilmedi."
        method="$(nm_get ipv4.method "$uuid")" || die "Profil okunamadı: $uuid"
        if [[ "$method" == manual ]]; then
            # Elle yapılandırılmış profilde DHCP yoktur: kayıtlı eski DNS gerekir.
            saved="$(grep -s "^$uuid|" "$STATE_DIR/profiles" || true)"
            IFS='|' read -r _ ignore4 dns4 ignore6 dns6 <<<"$saved"
            if [[ -z "$dns4" || ",$dns4," == *",$LOCAL_DNS,"* ]]; then
                die "$(nm_name "$uuid"): sabit IP profili ve kayıtlı eski DNS yok. Otomatiğe almak DNS'siz bırakır; hiçbir şey değiştirilmedi. DNS'i nmcli ile elle ayarla."
            fi
            warn "$(nm_name "$uuid"): sabit IP profili; DHCP yerine kayıtlı eski DNS ($dns4) yüklenecek."
            line="$saved"
        else
            line="$uuid|no||no|"
        fi
        printf '%s\n' "$line" >>"$TMP_DIR/profiles.target"
    done

    if ((${#wanted[@]} == 0)); then
        if system_uses_local; then
            die "Sistem $LOCAL_DNS kullanıyor ama değiştirilecek profil bulunamadı. Servis kapatılmadı; DNS ayarını elle denetle."
        fi
        info "Geri yüklenecek bağlantı profili yok."
    fi

    if retry 2 dig_local; then
        proxy_healthy=1
        ARMED="restore"
    else
        warn "Yerel proxy yanıt vermiyor; hata olsa bile ona geri dönülmeyecek."
    fi

    header "DHCP/otomatik DNS geri yükleniyor"
    while IFS='|' read -r -u 3 uuid ignore4 dns4 ignore6 dns6; do
        if set_profile_dns "$uuid" "$ignore4" "$dns4" "$ignore6" "$dns6" && reactivate "$uuid"; then
            ok "$(nm_name "$uuid"): DNS ayarı geri yüklendi."
        else
            fail "$(nm_name "$uuid"): DNS ayarı geri yüklenemedi."
            failed=1
            ((!proxy_healthy)) || exit 1
        fi
    done 3<"$TMP_DIR/profiles.target"

    if ((failed)); then
        die "Bazı profiller geri yüklenemedi. Servis kapatılmadı ve yedek korundu."
    fi

    if ((${#ACTIVE_UUIDS[@]})); then
        if retry 10 system_independent; then
            ok "Sistem, yerel proxy olmadan $TEST_DOMAIN adresini çözüyor (servis kapatılmadan önce)."
        else
            fail "Otomatik DNS ile $TEST_DOMAIN doğrulanamadı veya sistem hâlâ $LOCAL_DNS kullanıyor."
            ((!proxy_healthy)) || exit 1
            die "Servis kapatılmadı ve yedek korundu."
        fi
    else
        warn "Etkin Ethernet/Wi-Fi yok; DNS çözümlemesi doğrulanamayacak."
    fi

    header "dnscrypt-proxy durduruluyor"
    sudo systemctl disable --now "$SERVICE" || die "$SERVICE durdurulamadı."
    if systemctl is-active --quiet "$SOCKET" || systemctl is-enabled --quiet "$SOCKET" 2>/dev/null; then
        sudo systemctl disable --now "$SOCKET" || die "$SOCKET durdurulamadı."
    fi
    if systemctl is-active --quiet "$SERVICE" || systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; then
        die "$SERVICE hâlâ etkin görünüyor."
    fi
    ok "Servis durduruldu ve otomatik başlatma kapatıldı."

    if ((${#ACTIVE_UUIDS[@]})); then
        retry 5 system_lookup || die "Servis kapatıldıktan sonra $TEST_DOMAIN çözülemedi."
    fi
    ARMED=""

    # Dosya kurulumdan sonra elle değiştirilmediyse özgün hâline döndürülür.
    if sudo test -f "$STATE_DIR/config.orig"; then
        if sudo cmp -s "$CONFIG" "$STATE_DIR/config.applied"; then
            sudo cp -a "$STATE_DIR/config.orig" "$CONFIG"
            ok "Özgün dnscrypt-proxy yapılandırması geri yüklendi."
            sudo rm -rf -- "$STATE_DIR"
        else
            warn "$CONFIG kurulumdan sonra değişmiş; üzerine yazılmadı. Özgün kopya: $STATE_DIR/config.orig"
        fi
    fi

    header "GERİ YÜKLEME ÖZETİ"
    ok "DNS geri yükleme tamamlandı."
    bullet "Geri yüklenen profil sayısı: ${#wanted[@]}"
    bullet "Servis: $SERVICE (kapalı)"
    if ((${#ACTIVE_UUIDS[@]})); then
        bullet "Başarılı test sayısı: 1 (sistem DNS çözümlemesi)"
        bullet "Başarısız test sayısı: 0"
        while read -r line; do bullet "$TEST_DOMAIN → $line"; done <<<"$RESOLVED_IPS"
    else
        warn "DNS çözümlemesi test edilmedi."
    fi
}

# ---------------------------------------------------------------- giriş

main() {
    local mode=install command
    case "$#:${1:-}" in
        0:) ;;
        1:--restore) mode=restore ;;
        *) die "Kullanım: $0 [--restore]" ;;
    esac

    [[ $EUID -ne 0 ]] || die "Normal kullanıcıyla çalıştır; sudo gerektiğinde istenecek."
    command -v pacman >/dev/null || die "Bu betik Arch tabanlı dağıtımlar içindir."
    for command in nmcli systemctl sudo ss getent awk sed; do
        command -v "$command" >/dev/null || die "Gerekli komut bulunamadı: $command"
    done
    [[ "$mode" == install ]] || command -v dig >/dev/null ||
        warn "dig bulunamadı; yerel proxy sınanamayacak."
    systemctl is-active --quiet NetworkManager.service || die "NetworkManager çalışmıyor."

    TMP_DIR="$(mktemp -d)"
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    if [[ "$mode" == restore ]]; then
        restore_dns
    else
        install_dns
    fi
}

main "$@"
