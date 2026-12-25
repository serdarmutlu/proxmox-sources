# PostgreSQL 17 + Patroni HA – Proxmox VE lab

`../postgresql` (primary + standby) lab'ının Patroni sürümü. Aynı yapı: tek ayar noktası `config.yaml`, Proxmox
host'unda root olarak çalışan `lab.py` (qm + ssh) ve idempotent `provision/*.sh`. Nested virtualization yok,
her node ayrı KVM guest (Rocky Linux 9 GenericCloud + cloud-init).

| Node      | Roller         | IP           | VMID |
|-----------|----------------|--------------|------|
| pg-1      | patroni, etcd  | 172.20.20.21 | 9021 |
| pg-2      | patroni, etcd  | 172.20.20.22 | 9022 |
| pg-3      | patroni, etcd  | 172.20.20.23 | 9023 |
| haproxy-1 | haproxy        | 172.20.20.24 | 9024 |
| haproxy-2 | haproxy        | 172.20.20.25 | 9025 |
| (VIP)     | keepalived     | 172.20.20.20 | –    |
| (template)| Rocky 9 cloud-init, primary/standby lab'ıyla ortak | – | 9019 |

pg node'ları 2 vCPU / 2 GB / 20 GB root + 20 GB veri diski (`/var/lib/pgsql/17`), haproxy node'ları 1 vCPU / 1 GB.
Toplam 8 GB RAM.

## Bileşenler

- **PostgreSQL 17** (PGDG). Paketin kendi `postgresql-17` servisi kapalı, PostgreSQL'i Patroni başlatır.
- **Patroni 4.1.6** (PyPI, `/opt/patroni` venv, Python 3.12). Sürüm `patroni.version` ile sabit.
  5.0.0 16.12.2026'da çıktı, denemek isterseniz sürümü değiştirip `./lab.py provision --only patroni` yeterli.
- **etcd 3.6.18** (GitHub release, sha256 doğrulamalı). Patroni `etcd3` (v3 API) ile bağlanır.
- **HAProxy** (Rocky AppStream): `5000` okuma/yazma (lider), `5001` salt okuma (replikalar, round robin),
  `7000` istatistik sayfası. Sağlık kontrolü Patroni REST API'si: `GET /primary` ve `GET /replica`.
- **keepalived**: `haproxy.vip` iki HAProxy node'u arasında gezer (unicast VRRP). haproxy-1 MASTER önceliği alır.
  HAProxy durursa VIP diğer node'a geçer.
- **node_exporter** her node'da. `.generated/prometheus-scrape.yml` içinde Patroni `/metrics` ve etcd `/metrics` de var.

### primary/standby lab'ıyla aynı kalanlar

- initdb `--data-checksums` (+ `wal_log_hints`), `scram-sha-256`, `appdb`/`appuser`
- Ayrı XFS veri diski, `/etc/hosts` + cloud-init şablonu, `allow_from` ile firewalld kuralları
- `system_stats_17`, qemu-guest-agent, saat dilimi, SSH/konsol erişimi (`guest.*`), `./lab.py access`

### Patroni'nin devraldıkları

| primary/standby lab'ında elle yapılan | Burada |
|---|---|
| `replicator` rolü, `standby_slot` | Patroni `replication` kullanıcısını oluşturur, her üyeye kendi adıyla slot açar (`use_slots`) |
| `pg_basebackup` + `standby.signal` | Yeni node liderden kendisi basebackup alır |
| `pg_promote()` | Lider kaybında Patroni en uygun replikayı terfi ettirir |
| `pg_rewind` + `20-standby.conf` | Eski lider geri gelince `rewind_user` ile pg_rewind yapıp replika olur |
| `synchronous_standby_names` | `synchronous_mode: true` ile Patroni yönetir |
| `conf.d/*.conf`, `pg_hba.conf` | `patroni.yml` (lab.py `config.yaml`'dan üretir) ve DCS (`patronictl edit-config`) |

## Önkoşullar

Primary/standby lab'ıyla aynı: Proxmox VE 7.2+, host'ta `apt install -y python3-yaml`, `vmbr1` üzerinden
internet (dnf, download.postgresql.org, pypi.org, github.com). `config.yaml`'da kontrol edin:

- IP'ler (.20–.25) ve VMID'ler (9021–9025) mevcut guest'lerle çakışmamalı. Primary/standby (.11/.12, 9011/9012)
  ve MySQL (.40–.43, 904x) lab'larıyla çakışmaz.
- `proxmox.storage`: `pvesm status --content images`. lab.py yanlışsa hiçbir şeye dokunmadan durur.
- Template: varsayılan olarak primary/standby lab'ının template'i (9019). O lab'da `./lab.py template` çalıştıysa
  burada gerekmez.
- `haproxy.vip` ağda boş bir IP olmalı. Aynı L2 ağda başka bir VRRP grubu varsa `vrrp_router_id`'yi değiştirin.

## Kurulum

```
scp -r postgresql-patroni root@<proxmox>:/root/
ssh root@<proxmox>
cd /root/postgresql-patroni
apt install -y python3-yaml
./lab.py template        # template yoksa (bir kez)
./lab.py up              # 5 VM: klon + provision
./lab.py status
```

Provision adımları sırayla tüm node'larda çalışır:

1. `common`: hosts, timezone, veri diski, SELinux permissive, firewalld, guest agent
2. `etcd`: üç üye `--no-block` başlatılır, ardından lab.py `endpoint health --cluster` ile quorum'u bekler
3. `patroni`: liste sırasıyla. pg-1 cluster'ı bootstrap eder (initdb), pg-2/pg-3 liderden basebackup alır.
   Her node `GET /health` 200 dönene kadar beklenir.
4. `cluster` (sadece liderde): DCS dinamik ayarlarını `config.yaml` ile eşitler (`patronictl edit-config`),
   `appuser`/`appdb`'yi oluşturur
5. `haproxy`: HAProxy + keepalived
6. `node_exporter`

```
./lab.py provision                              # hepsi, idempotent
./lab.py provision --only cluster               # config.yaml'daki patroni.* dinamik ayarlarını uygula
./lab.py provision haproxy-1 haproxy-2 --only haproxy
```

**İlk kurulum:** etcd quorum'u için üç etcd üyesi aynı çalıştırmada açılmalı. `./lab.py up pg-1` gibi tek node ile
ilk kurulum yapılırsa lab.py VM oluşturmadan durur.

**Node'u yeniden kurma:** `./lab.py destroy pg-2 --yes && ./lab.py up pg-2`. lab.py eski etcd üye kaydını siler,
yeni üyeyi `member add` ile ekler (`initial-cluster-state: existing`). Patroni de node'u liderden yeniden klonlar.
Hiçbir şeyi elle temizlemek gerekmez.

## Erişim ve bağlantı

```
jdbc:postgresql://172.20.20.20:5000/appdb                 # VIP -> lider (RW)
jdbc:postgresql://172.20.20.20:5001/appdb                 # VIP -> replikalar (RO)
jdbc:postgresql://172.20.20.21:5432,172.20.20.22:5432,172.20.20.23:5432/appdb?targetServerType=primary
http://172.20.20.20:7000/                                 # HAProxy istatistikleri
http://172.20.20.21:8008/cluster                          # Patroni REST (JSON)
```

Mac'ten Tailscale subnet router üzerinden doğrudan erişilir (DBMind dahil). VIP de aynı ağda olduğu için route
gerekmez.

```
./lab.py psql rw                                   # VIP:5000 üzerinden (hangi node'a düştüğünü görmek için)
./lab.py psql -t ro "SELECT inet_server_addr()"
./lab.py psql leader                               # liderde, unix socket
./lab.py psql pg-2 "SELECT pg_is_in_recovery()"
./lab.py patronictl list
./lab.py patronictl topology
./lab.py etcdctl endpoint status --cluster -w table
./lab.py ssh pg-1                                  # rocky (sudo şifresiz). postgres için: sudo -iu postgres
```

Node içinde `sudo -iu postgres` sonrası `patronictl list` doğrudan çalışır (`PATRONICTL_CONFIG_FILE` ayarlı).

## Ayar değiştirme

- **Dinamik ayarlar** (`ttl`, `loop_wait`, `synchronous_mode`, `maximum_lag_on_failover`, `patroni.parameters`):
  `config.yaml`'ı değiştirip `./lab.py provision --only cluster`. Restart gerektiren bir parametre
  (ör. `shared_buffers`, `max_connections`) değiştiyse çıktıda uyarı çıkar:
  `./lab.py patronictl restart pgha --pending --force`
- Elle: `./lab.py patronictl edit-config` (etkileşimli) ya da
  `./lab.py patronictl edit-config --force -p work_mem=16MB`. Bir sonraki `provision --only cluster` sadece
  `config.yaml`'da tanımlı anahtarları yeniden yazar, diğerlerine dokunmaz.
- **Yerel ayarlar** (`pg_hba`, şifreler, REST, etcd adresleri): `patroni.yml`'e gider.
  `./lab.py provision --only patroni` dosyayı yeniden üretir ve Patroni'ye reload gönderir.

## HA testleri

Kesintiyi izlemek için ayrı bir terminalde (Proxmox host'unda):

```
while true; do ./lab.py psql -t rw "SELECT now()::time(0), inet_server_addr(), pg_is_in_recovery()"; sleep 1; done
```

**1. Planlı switchover**

```
./lab.py patronictl switchover --leader pg-1 --candidate pg-2 --force
./lab.py patronictl list      # pg-1 replika olarak yeni timeline'da streaming
```

**2. Liderin çökmesi (fişi çekme)**

```
./lab.py stop pg-1
./lab.py patronictl list      # ~ttl (30 sn) içinde yeni lider; HAProxy RW portu yeni lidere geçer
./lab.py start pg-1           # Patroni pg_rewind yapar, pg-1 replika olarak döner
```

Script'ler hazırlanırken aynı `patroni.yml` ve etcd ayarlarıyla (localhost, PostgreSQL 16) prova edildi: lider
`kill -9` edildiğinde senkron replika 25 sn'de lider oldu. Geri dönen eski lider `rewind_user` ile pg_rewind
yapıp yeni timeline'da streaming'e geçti.

**3. Ağ bölünmesi**

```
./lab.py link down pg-1       # lider hem etcd'den hem replikalardan kopar
```

pg-1 lider kilidini yenileyemez, `ttl` dolunca kendini read-only'ye düşürür (demote). Diğer iki node
quorum'u korur ve yeni lider seçer. `link up` sonrası pg-1 replika olur. Split-brain olmaz çünkü azınlıkta kalan
taraf DCS'e yazamaz.

**4. etcd quorum kaybı**

```
./lab.py ssh pg-2 sudo systemctl stop etcd
./lab.py ssh pg-3 sudo systemctl stop etcd
```

DCS'e erişilemeyince lider de demote olur ve cluster salt okunur kalır (`failsafe_mode` kapalı, varsayılan).
Bu, DCS'in neden ayrı ve tek sayıda üyeyle kurulduğunu gösterir. Geri açmak için iki etcd'yi başlatın.
`failsafe_mode`'u denemek isterseniz: `./lab.py patronictl edit-config --force -s failsafe_mode=true`.

**5. Senkron replikasyon**

`patroni.synchronous_mode: true` → `./lab.py provision --only cluster`. `patronictl list`'te bir replika
`Sync Standby` olur. Lider kaybında sadece senkron replika terfi eder, veri kaybı olmaz. Senkron replika
düşerse Patroni başka bir replikayı senkron yapar. Hiç replika kalmazsa `synchronous_mode_strict: false` iken
yazmalar devam eder, `true` iken bekler.
Not: senkron replika restart edilirken (ör. `restart --pending`) lider çökerse Patroni o an hiçbir replikayı
terfi ettirmez. Senkron olduğu garanti olmayan bir node'u lider yapmamak için bu kasıtlı. Lider geri gelince devam eder.

**6. HAProxy / VIP failover**

```
./lab.py ssh haproxy-1 sudo systemctl stop haproxy    # VIP ~2-4 sn'de haproxy-2'ye geçer
./lab.py status                                       # VIP'in hangi node'da olduğunu gösterir
./lab.py ssh haproxy-1 sudo systemctl start haproxy   # VIP haproxy-1'e geri döner (yüksek öncelik)
```

**7. Node kaybı ve yeniden kurulum**

`./lab.py destroy pg-3 --yes && ./lab.py up pg-3`: etcd üyeliği yenilenir, Patroni replikayı liderden klonlar.

**Lab'ı sıfırlama:** `./lab.py destroy --yes && ./lab.py up`

## Ayrı etcd node'ları

`config.yaml`'ın sonundaki yorumlu `etcd-1..3` satırlarını açın ve pg node'larının `roles`'undan `etcd`'yi
kaldırın. 3 x 1 GB ek VM gerekir. Sadece etcd rolü olan node'larda veri diski `/var/lib/etcd`'ye bağlanır.
Rol düzeni değiştiğinde etcd cluster'ı yeniden kurulmalıdır: `./lab.py destroy --yes && ./lab.py up`.

## Bilinmesi gerekenler

- Lab kısayolları: SELinux permissive, şifreler `config.yaml`'da düz metin, etcd ve Patroni REST'te TLS yok,
  etcd'de kimlik doğrulama yok (2379/2380 sadece `network.cidr`'den açık).
- **Watchdog yok.** Üretimde Patroni'ye `softdog`/`watchdog` verilir. Lider Patroni süreci donarsa PostgreSQL'in
  lider olarak kalmasını bu engeller. Lab'da kasıtlı olarak kapalı.
- Patroni REST'in okuma uçları (`/cluster`, `/primary`, `/metrics`) kimlik doğrulamasız. Değiştiren uçlar
  (switchover, restart, reload) `patroni.rest_user`/`rest_password` ister. `patronictl` bunları `patroni.yml`'den okur.
- `pg_hba`: replikasyon ve `rewind_user` sadece `network.cidr`'den. Uygulama bağlantıları `allow_from` ve
  HAProxy node IP'lerinden (HAProxy TCP modunda, istemci IP'si HAProxy'nin IP'si olarak görünür).
- Firewall kuralları sadece eklenir. `allow_from`'dan bir kaynağı çıkarırsanız eski kural kalır
  (`firewall-cmd --permanent --remove-rich-rule ...` ya da node'u yeniden kurun).
- Tek fiziksel sunucu: Proxmox host'u düşerse hepsi düşer. Bu lab Patroni davranışını test etmek içindir.
- lab.py'nin SSH anahtarı `.lab/id_ed25519`. Guest host key'leri kontrol edilmez.

## Dosyalar

```
config.yaml                tek ayar noktası (roller, sürümler, Patroni/HAProxy/VIP ayarları)
lab.py                     Proxmox orkestratörü; patroni.yml'i config.yaml'dan üretir
provision/lib.sh           ortak fonksiyonlar (her adımın başına eklenir): fw_allow, write_if_changed, pgdg_repo
provision/common.sh        hosts (+ cloud-init şablonu), timezone, veri diski, SELinux, firewalld, guest agent
provision/etcd.sh          etcd binary (sha256), etcd.conf.yml, systemd, firewall
provision/patroni.sh       PGDG paketleri, Patroni venv, patroni.yml, systemd, firewall, sağlık bekleme
provision/cluster.sh       liderde: DCS ayarlarını eşitleme, appuser/appdb
provision/haproxy.sh       HAProxy (RW/RO/stats) + keepalived VIP
provision/node_exporter.sh node_exporter kurulum/kaldırma
```
