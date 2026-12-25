# lab.py bu dosyayi her provision adiminin basina ekler (ortak yardimci fonksiyonlar).

# csv "a,b,c" -> satir satir, tekrarsiz
csv_lines() {
  local IFS=','
  local -a items
  read -ra items <<< "$*"
  printf '%s\n' "${items[@]}" | awk 'NF && !seen[$0]++'
}

# fw_allow <port>/<proto> <kaynak1,kaynak2,...>  (firewalld rich rule, idempotent; reload cagirana ait)
fw_allow() {
  local port="${1%/*}" proto="${1#*/}" src rule
  while IFS= read -r src; do
    rule="rule family=ipv4 source address=${src} port port=${port} protocol=${proto} accept"
    firewall-cmd --permanent --query-rich-rule="${rule}" >/dev/null 2>&1 \
      || firewall-cmd --permanent --add-rich-rule="${rule}" >/dev/null
  done < <(csv_lines "$2")
}

# write_if_changed <hedef> <mod> <sahip:grup>  (icerik stdin'den). Degistiyse 0, ayniysa 1 dondurur.
write_if_changed() {
  local dst="$1" mode="$2" owner="$3" tmp
  tmp="$(mktemp)"
  cat > "${tmp}"
  if [ -f "${dst}" ] && cmp -s "${tmp}" "${dst}"; then
    rm -f "${tmp}"
    chmod "${mode}" "${dst}"; chown "${owner}" "${dst}"
    return 1
  fi
  install -m "${mode}" -o "${owner%%:*}" -g "${owner##*:}" "${tmp}" "${dst}"
  rm -f "${tmp}"
  return 0
}

# PGDG deposu (EL9)
pgdg_repo() {
  if ! rpm -q pgdg-redhat-repo >/dev/null 2>&1; then
    dnf install -y "https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-$(uname -m)/pgdg-redhat-repo-latest.noarch.rpm"
  fi
  dnf -qy module disable postgresql || true
}
