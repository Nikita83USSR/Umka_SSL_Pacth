#!/bin/bash
# FRWS / Orange Pi PC Plus CA repair helper
# Target: Armbian / Debian 8 Jessie, Zulu JDK 11 aarch32hf, systemd service frws.
# Safe-by-default: diagnostics first, backups before changes, no TLS bypasses.

set -u
umask 077

SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || echo "$0")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd)"
JAVA_HOME="/opt/zulu11.31.16-ca-jdk11.0.3-linux_aarch32hf"
JAVA="$JAVA_HOME/bin/java"
JAVAC="$JAVA_HOME/bin/javac"
KEYTOOL="$JAVA_HOME/bin/keytool"
CACERTS="$JAVA_HOME/lib/security/cacerts"
LOCAL_CA="/usr/local/share/ca-certificates"
SPLIT_DIR="$LOCAL_CA/split"
SYSTEM_BUNDLE="/etc/ssl/certs/ca-certificates.crt"
SERVICE="frws"
TARGET_URL='https://app.ecomkassa.ru/'
EXPECTED_R46='4FA3126D8D3A11D1C4855A4F807CBAD6CF919D3A5A88B03BEA2C6372D93C40C9'
ALIAS='globalsign-root-r46'

MODE='menu'
YES=0
BUNDLE_ARG=''
TMP_WORK=''
TMP_BUNDLE_DIR=''
BACKUP_DIR=''
LOG_FILE=''

usage() {
  cat <<'USAGE'
Использование:
  sudo bash frws-ca-patch.sh                 Интерактивное меню
  sudo bash frws-ca-patch.sh --check         Только диагностика
  sudo bash frws-ca-patch.sh --auto          Автоисправление с одним подтверждением
  sudo bash frws-ca-patch.sh --auto --yes    Полностью автоматический режим
  sudo bash frws-ca-patch.sh --bundle /path/to/cacert.pem --auto

Если cacert.pem не передан и не лежит рядом со скриптом, скрипт сам скачает
Mozilla CA bundle с https://curl.se/ca/cacert.pem. TLS-проверка не отключается.
Для Debian 8 Jessie apt/apt-get не используются.
USAGE
}

say() { printf '%s\n' "$*"; }
fail() { say "ОШИБКА: $*"; return 1; }

cleanup() {
  if [ -n "$TMP_WORK" ] && [ -d "$TMP_WORK" ]; then
    rm -rf "$TMP_WORK"
  fi
  if [ -n "$TMP_BUNDLE_DIR" ] && [ -d "$TMP_BUNDLE_DIR" ]; then
    rm -rf "$TMP_BUNDLE_DIR"
  fi
}
trap cleanup EXIT INT TERM

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    say 'Нужны права root. Перезапускаю скрипт через sudo...'
    exec sudo -E bash "$SCRIPT_PATH" "$@"
  fi
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --check) MODE='check' ;;
      --auto) MODE='auto' ;;
      --yes|-y) YES=1 ;;
      --bundle)
        shift
        [ "$#" -gt 0 ] || { usage; exit 2; }
        BUNDLE_ARG="$1"
        ;;
      --help|-h) usage; exit 0 ;;
      *) say "Неизвестный параметр: $1"; usage; exit 2 ;;
    esac
    shift
  done
}

check_platform() {
  local debver osrel
  debver=''
  [ -r /etc/debian_version ] && debver="$(cat /etc/debian_version)"
  osrel=''
  [ -r /etc/os-release ] && osrel="$(cat /etc/os-release)"
  say '--- Платформа ---'
  say "Архитектура: $(uname -m)"
  say "Debian version: ${debver:-не определена}"
  if printf '%s\n' "$osrel" | grep -qi 'jessie'; then
    say 'OS release: Jessie обнаружен.'
  elif printf '%s\n' "$debver" | grep -q '^8'; then
    say 'OS release: Debian 8 обнаружен.'
  else
    say 'ПРЕДУПРЕЖДЕНИЕ: система не распознана как Debian 8 Jessie.'
    return 1
  fi
  if [ ! -x "$JAVA" ] || [ ! -x "$KEYTOOL" ] || [ ! -f "$CACERTS" ]; then
    say "ПРЕДУПРЕЖДЕНИЕ: не найден ожидаемый Zulu JDK/cacerts: $JAVA_HOME"
    return 1
  fi
  if ! "$KEYTOOL" -list -keystore "$CACERTS" -storepass changeit >/dev/null 2>&1; then
    say 'ОШИБКА: Java cacerts не открывается с ожидаемым паролем changeit.'
    say 'Автоматический импорт запрещён; требуется ручная проверка пароля/хранилища.'
    return 1
  fi
  say 'Zulu JDK и Java cacerts найдены; доступ к хранилищу подтверждён.'
  if ! command -v update-ca-certificates >/dev/null 2>&1; then
    say 'ОШИБКА: update-ca-certificates не найден.'
    return 1
  fi
  if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1 || ! command -v sha256sum >/dev/null 2>&1; then
    say 'ОШИБКА: отсутствует curl, openssl или sha256sum.'
    return 1
  fi
  if ! command -v systemctl >/dev/null 2>&1 || ! command -v journalctl >/dev/null 2>&1; then
    say 'ОШИБКА: systemd/systemctl или journalctl не найден.'
    return 1
  fi
  if ! systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE}\.service"; then
    say "ПРЕДУПРЕЖДЕНИЕ: unit ${SERVICE}.service не найден в списке unit-файлов."
    return 1
  fi
  say "Служба ${SERVICE}.service найдена."
  local pid args
  pid="$(systemctl show "$SERVICE" -p MainPID 2>/dev/null | sed 's/^MainPID=//')"
  if [ -n "$pid" ] && [ "$pid" != '0' ]; then
    args="$(ps -ww -p "$pid" -o args= 2>/dev/null)"
    if [ -n "$args" ] && ! printf '%s' "$args" | grep -Fq "$JAVA_HOME/bin/java"; then
      say 'ОШИБКА: запущенный frws использует другой Java executable.'
      say "Ожидался: $JAVA"
      say "Фактически: $(printf '%s' "$args" | cut -c1-180)"
      return 1
    fi
  fi
  return 0
}

resolve_bundle() {
  if [ -n "$BUNDLE_ARG" ]; then
    BUNDLE_ARG="$(readlink -f "$BUNDLE_ARG" 2>/dev/null || echo "$BUNDLE_ARG")"
    [ -s "$BUNDLE_ARG" ] || { fail "указанный bundle не найден: $BUNDLE_ARG"; return 1; }
  elif [ -s "$SCRIPT_DIR/cacert.pem" ]; then
    BUNDLE_ARG="$SCRIPT_DIR/cacert.pem"
  else
    command -v curl >/dev/null 2>&1 || { fail 'curl отсутствует: не могу автоматически скачать Mozilla CA bundle'; return 1; }
    TMP_BUNDLE_DIR="$(mktemp -d /tmp/frws-ca-bundle.XXXXXX 2>/dev/null)" || { fail 'не удалось создать временный каталог для CA bundle'; return 1; }
    BUNDLE_ARG="$TMP_BUNDLE_DIR/cacert.pem"
    say 'Рядом со скриптом cacert.pem не найден; скачиваю свежий Mozilla CA bundle с curl.se...'
    if ! curl -fL --connect-timeout 15 --max-time 120 --retry 2 --retry-delay 2 -sS 'https://curl.se/ca/cacert.pem' -o "$BUNDLE_ARG"; then
      rm -f "$BUNDLE_ARG"
      fail 'не удалось скачать Mozilla CA bundle. TLS-проверка не отключалась; изменений в системе ещё не выполнялось.'
      return 1
    fi
    [ -s "$BUNDLE_ARG" ] || { fail 'скачанный cacert.pem пустой'; return 1; }
  fi
  BUNDLE_ARG="$(readlink -f "$BUNDLE_ARG" 2>/dev/null || echo "$BUNDLE_ARG")"
  return 0
}
count_pem_blocks() {
  local f="$1"
  grep -c 'BEGIN CERTIFICATE' "$f" 2>/dev/null || true
}

preflight_bundle() {
  local begins ends
  if ! resolve_bundle; then
    say 'ОШИБКА: не найден cacert.pem. Положите свежий Mozilla CA bundle рядом со скриптом или укажите --bundle.'
    return 1
  fi
  begins="$(count_pem_blocks "$BUNDLE_ARG")"
  ends="$(grep -c 'END CERTIFICATE' "$BUNDLE_ARG" 2>/dev/null || true)"
  if [ "${begins:-0}" -lt 1 ] || [ "$begins" != "$ends" ]; then
    say "ОШИБКА: некорректный PEM-бандл: BEGIN=$begins, END=$ends"
    return 1
  fi
  say "Исходный бандл: $BUNDLE_ARG"
  say "PEM-блоков: $begins"
  return 0
}

get_alias_fingerprint() {
  local out
  out="$("$KEYTOOL" -list -v -alias "$ALIAS" -keystore "$CACERTS" -storepass changeit 2>/dev/null)" || return 1
  printf '%s\n' "$out" | sed -n 's/.*SHA256:[[:space:]]*//p' | head -n 1 | tr -d ': ' | tr '[:lower:]' '[:upper:]'
}

prepare_bundle() {
  local raw unique begins ends f subj hash fp r46_count
  TMP_WORK="$(mktemp -d /tmp/frws-ca-patch.XXXXXX 2>/dev/null)" || { fail 'не удалось создать временный каталог'; return 1; }
  raw="$TMP_WORK/raw"
  unique="$TMP_WORK/unique"
  mkdir -p "$raw" "$unique" || return 1

  awk -v outdir="$raw" 'BEGIN{n=0;f=0} /BEGIN CERTIFICATE/{n++;f=1;file=sprintf("%s/c%04d.pem",outdir,n)} f{print > file} /END CERTIFICATE/{f=0;close(file)}' "$BUNDLE_ARG" || return 1

  begins="$(count_pem_blocks "$BUNDLE_ARG")"
  ends="$(find "$raw" -type f -name '*.pem' 2>/dev/null | wc -l | tr -d ' ')"
  [ "$begins" = "$ends" ] || { fail "разбиение неполное: в бандле $begins блоков, извлечено $ends"; return 1; }

  r46_count=0
  R46_FILE=''
  for f in "$raw"/*.pem; do
    [ -f "$f" ] || continue
    if ! openssl x509 -in "$f" -noout >/dev/null 2>&1; then
      fail "не удалось разобрать сертификат: $f"
      return 1
    fi
    subj="$(openssl x509 -in "$f" -noout -subject 2>/dev/null)"
    if printf '%s' "$subj" | grep -q 'CN=GlobalSign Root R46'; then
      fp="$(openssl x509 -in "$f" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//;s/://g' | tr '[:lower:]' '[:upper:]')"
      if [ "$fp" = "$EXPECTED_R46" ]; then
        r46_count=$((r46_count + 1))
        R46_FILE="$f"
      fi
    fi
    if ! openssl x509 -in "$f" -outform DER -out "$TMP_WORK/cert.der" 2>/dev/null; then
      fail "ошибка преобразования сертификата: $f"
      return 1
    fi
    hash="$(sha256sum "$TMP_WORK/cert.der" | awk '{print $1}')"
    if [ ! -f "$unique/$hash.crt" ]; then
      cp "$f" "$unique/$hash.crt" || return 1
    fi
  done

  [ "$r46_count" -ge 1 ] || { fail 'в исходном bundle не найден проверенный GlobalSign Root R46'; return 1; }
  R46_STAGE="$TMP_WORK/r46.pem"
  cp "$R46_FILE" "$R46_STAGE" || return 1
  R46_CHECK="$(openssl x509 -in "$R46_STAGE" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//;s/://g' | tr '[:lower:]' '[:upper:]')"
  [ "$R46_CHECK" = "$EXPECTED_R46" ] || { fail 'отпечаток GlobalSign Root R46 не совпадает с ожидаемым'; return 1; }

  UNIQUE_COUNT="$(find "$unique" -type f -name '*.crt' | wc -l | tr -d ' ')"
  say "Извлечено сертификатов: $begins"
  say "Уникальных сертификатов (по DER SHA-256): $UNIQUE_COUNT"
  say "GlobalSign Root R46: проверен, SHA-256 $R46_CHECK"
  UNIQUE_STAGE="$unique"
  return 0
}

make_backup() {
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  BACKUP_DIR="/root/frws-ca-backup-$stamp"
  [ ! -e "$BACKUP_DIR" ] || BACKUP_DIR="${BACKUP_DIR}-$$"
  mkdir -p "$BACKUP_DIR" || return 1
  say "Резервная папка: $BACKUP_DIR"
  if [ -d /etc/ssl/certs ]; then
    cp -a /etc/ssl/certs "$BACKUP_DIR/ssl-certs.before" || return 1
  fi
  if [ -d "$LOCAL_CA" ]; then
    cp -a "$LOCAL_CA" "$BACKUP_DIR/local-ca.before" || return 1
  fi
  if [ -L "$SPLIT_DIR" ]; then
    fail "$SPLIT_DIR является симлинком; автоматическая замена запрещена"
    return 1
  fi
  if [ -f "$CACERTS" ]; then
    cp -a "$CACERTS" "$BACKUP_DIR/cacerts.before" || return 1
  fi
  return 0
}

quarantine_bad_legacy_files() {
  local f n
  mkdir -p "$BACKUP_DIR/quarantine"
  for f in "$LOCAL_CA/mozilla-bundle.crt" "$LOCAL_CA/mozilla-fresh.crt"; do
    [ -e "$f" ] || continue
    n="$(count_pem_blocks "$f")"
    if [ "$n" != '1' ] || ! openssl x509 -in "$f" -noout >/dev/null 2>&1; then
      say "Перемещаю некорректный локальный файл в резервную папку: $(basename "$f")"
      mv "$f" "$BACKUP_DIR/quarantine/" || return 1
    fi
  done
  return 0
}

install_system_bundle() {
  local update_log result merged f n hash
  mkdir -p "$LOCAL_CA" || return 1
  [ ! -L "$SPLIT_DIR" ] || { fail "$SPLIT_DIR — симлинк, прерываю"; return 1; }

  # Merge with existing local certificates instead of deleting certificates
  # that may have been added manually by the device owner.
  merged="$TMP_WORK/merged-local-ca"
  mkdir -p "$merged" || return 1
  if [ -d "$SPLIT_DIR" ]; then
    for f in "$SPLIT_DIR"/*.crt; do
      [ -f "$f" ] || continue
      n="$(count_pem_blocks "$f")"
      if [ "$n" != '1' ] || ! openssl x509 -in "$f" -noout >/dev/null 2>&1; then
        fail "в существующем split найден некорректный файл: $f; требуется ручная проверка"
        return 1
      fi
      if ! openssl x509 -in "$f" -outform DER -out "$TMP_WORK/existing.der" 2>/dev/null; then
        fail "не удалось обработать существующий локальный сертификат: $f"
        return 1
      fi
      hash="$(sha256sum "$TMP_WORK/existing.der" | awk '{print $1}')"
      [ -f "$merged/$hash.crt" ] || cp "$f" "$merged/$hash.crt" || return 1
    done
  fi
  for f in "$UNIQUE_STAGE"/*.crt; do
    [ -f "$f" ] || continue
    hash="$(basename "$f")"
    [ -f "$merged/$hash" ] || cp "$f" "$merged/$hash" || return 1
  done

  if [ -d "$SPLIT_DIR" ]; then
    rm -rf "$SPLIT_DIR" || return 1
  fi
  cp -a "$merged" "$SPLIT_DIR" || return 1

  quarantine_bad_legacy_files || return 1

  # Удаляем только старый ручной симлинк, который ранее указывал на системный bundle.
  if [ -L /etc/ssl/certs/ca-certificates.pem ]; then
    local old_link_target
    old_link_target="$(readlink -f /etc/ssl/certs/ca-certificates.pem 2>/dev/null || true)"
    if [ "$old_link_target" = "$SYSTEM_BUNDLE" ]; then
      say 'Удаляю старый ручной симлинк ca-certificates.pem.'
      rm -f /etc/ssl/certs/ca-certificates.pem || return 1
    else
      fail 'ca-certificates.pem является неожиданным симлинком; автоматическое удаление запрещено'
      return 1
    fi
  elif [ -e /etc/ssl/certs/ca-certificates.pem ]; then
    fail 'ca-certificates.pem существует не как ожидаемый симлинк; автоматическое удаление запрещено'
    return 1
  fi

  update_log="$TMP_WORK/update-ca-certificates.log"
  say 'Запускаю update-ca-certificates --fresh...'
  if ! update-ca-certificates --fresh >"$update_log" 2>&1; then
    say 'ОШИБКА: update-ca-certificates завершился с ненулевым кодом. Последние строки:'
    tail -n 35 "$update_log"
    return 1
  fi
  if grep -Eqi 'does not contain a certificate|does not contain exactly one certificate|Error opening' "$update_log"; then
    say 'ОШИБКА: update-ca-certificates сообщил о некорректных сертификатах:'
    grep -Ei 'does not contain a certificate|does not contain exactly one certificate|Error opening' "$update_log" | tail -n 20
    return 1
  fi
  say 'Пересборка завершена. Предупреждения Skipping duplicate certificate допустимы.'
  grep -E '^[0-9]+ added, [0-9]+ removed; done\.' "$update_log" | tail -n 1 || true

  result="$(env -u CURL_CA_BUNDLE -u SSL_CERT_FILE -u SSL_CERT_DIR curl --connect-timeout 15 --max-time 30 -sS -o /dev/null -w 'HTTP %{http_code}, verify=%{ssl_verify_result}' "$TARGET_URL" 2>&1)"
  say "Системная HTTPS-проверка: $result"
  printf '%s' "$result" | grep -Eq 'HTTP [1-5][0-9][0-9], verify=0' || { fail 'curl не подтвердил TLS и HTTP-ответ. Java-часть не запускаю'; return 1; }
  return 0
}

java_probe() {
  local probe_dir probe_src out rc
  probe_dir="$TMP_WORK/java-probe"
  probe_src="$probe_dir/JavaHttpsProbe.java"
  mkdir -p "$probe_dir" || return 1
  cat > "$probe_src" <<'JAVA'
import java.net.URL;
import javax.net.ssl.HttpsURLConnection;
public class JavaHttpsProbe {
  public static void main(String[] args) throws Exception {
    HttpsURLConnection c = (HttpsURLConnection) new URL(args[0]).openConnection();
    c.setConnectTimeout(15000);
    c.setReadTimeout(20000);
    c.setInstanceFollowRedirects(false);
    c.connect();
    String cipher = c.getCipherSuite();
    int code = c.getResponseCode();
    System.out.println("HTTP " + code + ", TLS=" + cipher);
    c.disconnect();
  }
}
JAVA
  if [ ! -x "$JAVAC" ]; then
    say 'JDK javac не найден; автоматический Java TLS-тест невозможен.'
    return 2
  fi
  if ! "$JAVAC" -d "$probe_dir" "$probe_src" >/dev/null 2>&1; then
    say 'Не удалось скомпилировать временный Java TLS-тест.'
    return 2
  fi
  out="$("$JAVA" -cp "$probe_dir" JavaHttpsProbe "$TARGET_URL" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    say "Java HTTPS-проверка: $out"
    return 0
  fi
  say 'Java HTTPS-проверка не прошла:'
  printf '%s\n' "$out" | tail -n 12
  return 1
}

java_truststore_update() {
  local current_fp backup_name
  current_fp="$(get_alias_fingerprint || true)"
  if [ -n "$current_fp" ]; then
    if [ "$current_fp" = "$EXPECTED_R46" ]; then
      say 'GlobalSign Root R46 уже присутствует в Java cacerts с правильным отпечатком.'
      return 0
    fi
    fail "alias $ALIAS уже существует, но отпечаток отличается. Автоматически не перезаписываю."
    return 1
  fi

  backup_name="$CACERTS.bak-$(date +%Y%m%d-%H%M%S)"
  cp -a "$CACERTS" "$backup_name" || { fail 'не удалось создать резервную копию Java cacerts'; return 1; }
  say "Резервная копия Java cacerts: $backup_name"

  if ! "$KEYTOOL" -importcert -trustcacerts -alias "$ALIAS" -file "$R46_STAGE" -keystore "$CACERTS" -storepass changeit -noprompt; then
    fail 'keytool не смог импортировать GlobalSign Root R46'
    return 1
  fi
  current_fp="$(get_alias_fingerprint || true)"
  [ "$current_fp" = "$EXPECTED_R46" ] || { fail 'проверка отпечатка после импорта не прошла'; return 1; }
  say 'GlobalSign Root R46 импортирован в Java cacerts и проверен.'
  return 0
}

service_custom_truststore() {
  local pid args
  pid="$(systemctl show "$SERVICE" -p MainPID 2>/dev/null | sed 's/^MainPID=//')"
  case "$pid" in ''|0) return 1 ;; esac
  args="$(ps -ww -p "$pid" -o args= 2>/dev/null)"
  if printf '%s' "$args" | grep -q -- '-Djavax.net.ssl.trustStore='; then
    say 'ВНИМАНИЕ: в параметрах процесса найден собственный javax.net.ssl.trustStore.'
    say 'Автоматический Java-тест с системным cacerts не гарантирует совпадение с хранилищем FRWS.'
    return 0
  fi
  return 1
}

restart_and_check_service() {
  local old_pid new_pid started tls_errors state
  old_pid="$(systemctl show "$SERVICE" -p MainPID 2>/dev/null | sed 's/^MainPID=//')"
  started="$(date '+%Y-%m-%d %H:%M:%S')"
  say "Перезапускаю $SERVICE..."
  if ! systemctl restart "$SERVICE"; then
    fail 'systemctl restart завершился ошибкой'
    return 1
  fi
  sleep 3
  new_pid="$(systemctl show "$SERVICE" -p MainPID 2>/dev/null | sed 's/^MainPID=//')"
  state="$(systemctl is-active "$SERVICE" 2>/dev/null || true)"
  say "FRWS: state=$state, PID до=$old_pid, PID после=$new_pid"
  if [ "$state" != 'active' ] || [ -z "$new_pid" ] || [ "$new_pid" = '0' ]; then
    fail 'FRWS не перешёл в active (running)'
    return 1
  fi
  if [ "$new_pid" = "$old_pid" ]; then
    say 'ПРЕДУПРЕЖДЕНИЕ: PID не изменился. Проверьте фактический перезапуск процесса вручную.'
  fi
  say 'Наблюдаю FRWS 65 секунд, чтобы захватить как минимум два цикла опроса...'
  local waited
  waited=0
  while [ "$waited" -lt 65 ]; do
    sleep 5
    waited=$((waited + 5))
    tls_errors="$(journalctl "_PID=$new_pid" --since "$started" --no-pager 2>/dev/null | grep -Ei 'PKIX path building failed|SSLHandshakeException|SunCertPathBuilderException' | sed -r 's/.*(PKIX path building failed|SSLHandshakeException|SunCertPathBuilderException).*/TLS: \1/' | sort -u)"
    if [ -n "$tls_errors" ]; then
      break
    fi
  done
  if [ -n "$tls_errors" ]; then
    say 'После перезапуска обнаружены TLS-ошибки:'
    printf '%s\n' "$tls_errors"
    say 'Потребуется дополнительная диагностика Java truststore/цепочки сертификатов.'
    return 2
  fi
  say 'Новых ошибок PKIX/SSLHandshake в журнале после перезапуска не обнаружено.'
  say 'Проверьте в личном кабинете Ecomkassa время последнего контакта и обновление статуса устройства.'
  return 0
}

diagnostics() {
  say '========================================'
  say 'ДИАГНОСТИКА FRWS / CA'
  say '========================================'
  check_platform || say 'Есть предупреждения по платформе или обязательным компонентам.'
  say ''
  if [ -f "$SYSTEM_BUNDLE" ]; then
    say "Системный CA bundle: найден; сертификатов $(count_pem_blocks "$SYSTEM_BUNDLE")"
  else
    say 'Системный CA bundle: отсутствует.'
  fi
  if [ -d "$SPLIT_DIR" ]; then
    say "Локальная папка split: файлов $(find "$SPLIT_DIR" -type f -name '*.crt' 2>/dev/null | wc -l | tr -d ' ')"
  else
    say 'Локальная папка split: отсутствует.'
  fi
  if [ -f "$CACERTS" ]; then
    local fp
    fp="$(get_alias_fingerprint || true)"
    if [ "$fp" = "$EXPECTED_R46" ]; then
      say 'Java cacerts: GlobalSign Root R46 установлен, отпечаток совпадает.'
    elif [ -n "$fp" ]; then
      say 'Java cacerts: alias GlobalSign Root R46 есть, но отпечаток отличается.'
    else
      say 'Java cacerts: alias GlobalSign Root R46 не найден.'
    fi
  fi
  say ''
  say "Системное время: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  if command -v getent >/dev/null 2>&1; then
    say 'DNS app.ecomkassa.ru:'
    getent hosts app.ecomkassa.ru 2>&1 | head -n 3
  fi
  if command -v openssl >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
    say 'Проверка TLS-цепочки через OpenSSL:'
    timeout 20 openssl s_client -connect app.ecomkassa.ru:443 -servername app.ecomkassa.ru -verify_return_error </dev/null 2>&1 | grep -Ei 'CONNECTED|subject=|issuer=|verify error|verify return code|error:' | tail -n 10
  fi
  if command -v curl >/dev/null 2>&1; then
    local c
    c="$(env -u CURL_CA_BUNDLE -u SSL_CERT_FILE -u SSL_CERT_DIR curl --connect-timeout 10 --max-time 20 -sS -o /dev/null -w 'HTTP %{http_code}, verify=%{ssl_verify_result}' "$TARGET_URL" 2>&1)"
    say "Системный HTTPS: $c"
  fi
  if [ -x "$JAVA" ] && [ -x "$JAVAC" ]; then
    TMP_WORK="$(mktemp -d /tmp/frws-ca-check.XXXXXX 2>/dev/null || true)"
    if [ -n "$TMP_WORK" ]; then java_probe || true; rm -rf "$TMP_WORK"; TMP_WORK=''; fi
  fi
  say ''
  say 'Последние TLS-ошибки FRWS (если есть):'
  journalctl -u "$SERVICE" --since '30 minutes ago' --no-pager 2>/dev/null | grep -Ei 'PKIX path building failed|SSLHandshakeException|SunCertPathBuilderException' | sed -r 's/.*(PKIX path building failed|SSLHandshakeException|SunCertPathBuilderException).*/TLS: \1/' | sort -u
  say ''
  systemctl --no-pager --full status "$SERVICE" 2>&1 | sed -n '1,8p'
  say '========================================'
}

run_auto() {
  local custom_ts answer
  say 'Проверяю обязательные условия перед изменениями...'
  check_platform || { fail 'платформа/компоненты не соответствуют ожидаемой конфигурации'; return 1; }
  preflight_bundle || return 1
  prepare_bundle || return 1

  custom_ts=0
  if service_custom_truststore; then
    custom_ts=1
  fi

  say ''
  say 'Будут выполнены действия:'
  say '  1. Создание резервных копий системного CA bundle, локальных CA и Java cacerts.'
  say '  2. Установка уникальных сертификатов из переданного Mozilla bundle.'
  say '  3. Пересборка CApath через update-ca-certificates --fresh.'
  say '  4. Проверка системного curl без CA-переменных.'
  if [ "$custom_ts" -eq 1 ]; then
    say '  5. Java/FRWS не меняются: обнаружено отдельное trustStore, нужна ручная проверка.'
  else
    say '  5. Импорт GlobalSign Root R46 в Zulu Java, только если его нет.'
    say '  6. Проверка Java HTTPS, перезапуск FRWS и наблюдение за новыми TLS-ошибками.'
  fi
  say ''
  if [ "$YES" -ne 1 ]; then
    printf 'Продолжить? [y/N]: '
    read -r answer
    case "$answer" in y|Y|yes|YES|д|Д|да|ДА) ;; *) say 'Отменено, изменений нет.'; return 0 ;; esac
  fi

  make_backup || { fail 'не удалось создать резервные копии'; return 1; }
  install_system_bundle || { fail "системная часть не прошла проверку. Резервные копии: $BACKUP_DIR"; return 1; }
  if [ "$custom_ts" -eq 1 ]; then
    say 'Системный CA исправлен и curl прошёл проверку.'
    say 'Но FRWS запускается с собственным javax.net.ssl.trustStore.'
    say 'Автоматически менять неизвестное Java-хранилище службы небезопасно; требуется ручная диагностика.'
    say "Резервные копии: $BACKUP_DIR"
    return 2
  fi
  java_truststore_update || { fail "Java-часть не завершена. Резервные копии: $BACKUP_DIR"; return 1; }

  if ! java_probe; then
    say 'Системный curl работает, но стандартная Java HTTPS-проверка не прошла.'
    say 'FRWS автоматически не перезапускаю; необходима диагностика цепочки или параметров JVM.'
    return 2
  fi

  restart_and_check_service
  return $?
}

show_menu() {
  while true; do
    say ''
    say '===== FRWS / Orange Pi: помощник CA ====='
    say '1. Полная автоматическая диагностика и исправление'
    say '2. Только диагностика (без изменений)'
    say '3. Проверить системный HTTPS через curl'
    say '4. Проверить HTTPS через Zulu Java'
    say '5. Перезапустить FRWS'
    say '6. Показать последние TLS-ошибки FRWS'
    say '0. Выход'
    printf 'Выберите действие: '
    read -r choice
    case "$choice" in
      1)
        TMP_WORK=''
        run_auto
        ;;
      2)
        diagnostics
        ;;
      3)
        env -u CURL_CA_BUNDLE -u SSL_CERT_FILE -u SSL_CERT_DIR curl --connect-timeout 15 --max-time 30 -sS -o /dev/null -w 'HTTP %{http_code}, verify=%{ssl_verify_result}\n' "$TARGET_URL"
        ;;
      4)
        TMP_WORK="$(mktemp -d /tmp/frws-ca-check.XXXXXX 2>/dev/null || true)"
        if [ -n "$TMP_WORK" ]; then java_probe; rm -rf "$TMP_WORK"; TMP_WORK=''; else say 'Не удалось создать временный каталог.'; fi
        ;;
      5)
        systemctl restart "$SERVICE" && systemctl --no-pager --full status "$SERVICE" | sed -n '1,12p'
        ;;
      6)
        journalctl -u "$SERVICE" --since '30 minutes ago' --no-pager 2>/dev/null | grep -Ei 'PKIX path building failed|SSLHandshakeException|SunCertPathBuilderException' | sed -r 's/.*(PKIX path building failed|SSLHandshakeException|SunCertPathBuilderException).*/TLS: \1/' | sort -u
        ;;
      0) say 'Выход.'; return 0 ;;
      *) say 'Неизвестный пункт.' ;;
    esac
    printf '\nНажмите Enter для продолжения...'
    read -r _pause
  done
}

main() {
  parse_args "$@"
  need_root "$@"

  if [ -w /var/log ]; then
    LOG_FILE="/var/log/frws-ca-patch-$(date +%Y%m%d-%H%M%S).log"
    touch "$LOG_FILE" 2>/dev/null || LOG_FILE=''
  fi
  if [ -n "$LOG_FILE" ]; then
    exec > >(tee -a "$LOG_FILE") 2>&1
    say "Лог выполнения: $LOG_FILE"
  fi

  case "$MODE" in
    check)
      diagnostics
      ;;
    auto)
      run_auto
      ;;
    menu)
      show_menu
      ;;
  esac
}

main "$@"