# PostgreSQL 17 Primary + Standby – Proxmox VE lab

`pg-labs/pg-ps-node-exporter` Vagrant lab'ının Proxmox sürümü. Nested virtualization yok: iki node ayrı KVM guest.
Rocky Linux 9 (GenericCloud imajı + cloud-init), PostgreSQL 17 (PGDG), streaming replication + physical slot.
Tek ayar noktası `config.yaml`. Yönetim MySQL InnoDB Cluster lab'ıyla aynı `lab.py` komutlarıyla yapılır.

| Node       | Rol     | IP           | VMID |
|------------|---------|--------------|------|
| pg-primary | primary | 172.20.20.11 | 9011 |
| pg-standby | standby | 172.20.20.12 | 9012 |
| (template) | Rocky 9 cloud-init template | – | 9019 |

Her node 2 vCPU / 2 GB / 20 GB root + 20 GB veri diski (`/var/lib/pgsql/17`).

## Vagrant sürümüyle aynı kalanlar

- initdb `--data-checksums`, `wal_log_hints = on` (pg_rewind için hazır)
- `conf.d/10-replication.conf`, `replicator` rolü, `standby_slot`, `appdb`/`appuser`
- Standby: `pg_basebackup -X stream -S standby_slot`. Şifre conninfo'da değil `.pgpass`'ta.
- `replication.synchronous: true` → `synchronous_standby_names = FIRST 1 (standby1)`
- node_exporter (sha256 doğrulamalı) ve `system_stats_17` paketi

## Proxmox'a özel eklenenler

- **Template:** Rocky 9 GenericCloud imajı indirilip SHA256 ile doğrulanır ve cloud-init template'i yapılır.
  Node'lar bundan linked clone olarak çıkar. IP, hostname ve SSH anahtarını cloud-init verir.
- **VM ayarları:** CPU tipi `host`, ballooning kapalı. Diskler `virtio-scsi-single`, `iothread=1`, `discard=on`, `ssd=1`.
- **Veri diski:** `scsi1` boşsa XFS ile formatlanır ve `/var/lib/pgsql/17`'ye bağlanır (fstab'a UUID ile).
  PGDATA bunun altındaki `data/` olur. Diskte dosya sistemi varsa formatlanmaz.
- **/etc/hosts:** Hem dosya hem cloud-init şablonu yazılır. Proxmox cloud-init'i her açılışta `/etc/hosts`'u yeniden
  yazdığı için bu gerekli.
- **Ağ izinleri:** `network.allow_from` listesi PostgreSQL portu, `pg_hba` (`all`) ve node_exporter için geçerli.
  Replikasyon girişi `network.cidr` ile sınırlı.
- **Diğer:** qemu-guest-agent kurulur, saat dilimi `config.yaml`'dan ayarlanır.

## Önkoşullar

- Proxmox VE 7.2 veya üzeri. 8.1 öncesinde `ciupgrade` seçeneği yok; lab.py bunu algılayıp atlar.
- Proxmox host'unda `apt install -y python3-yaml`.
- `vmbr1` üzerinden internete çıkış: dnf, download.postgresql.org ve GitHub (node_exporter).
- `config.yaml`'da kontrol edin:
  - IP'ler (.11/.12) ve VMID'ler (9011/9012/9019) mevcut guest'lerle çakışmamalı.
  - `network.gateway` ağınıza uymalı.
  - **Storage:** `proxmox.storage` VM diski tutabilen bir storage olmalı. Listesi için Proxmox host'unda
    `pvesm status --content images`. lab.py bunu her `template` ve `up` öncesinde kontrol eder: isim yanlışsa,
    storage aktif değilse ya da tipi clone ayarıyla uyuşmuyorsa hiçbir şeye dokunmadan durur ve mevcut
    storage'ları listeler.

    | Tip | Örnek | `full_clone` |
    |---|---|---|
    | lvmthin | `local-lvm` | `false` (linked clone) |
    | zfspool | `local-zfs` | `false` (linked clone) |
    | dir | `local` | `false`: diskler otomatik qcow2 olur ve linked clone çalışır. `true` da olur. |
    | lvm (thin değil) | – | `true` |
  - Mac'ten doğrudan SSH için public key'inizi `guest.extra_ssh_keys` altına ekleyin.
  - **Template paylaşımı:** MySQL lab'ının template'ini kullanmak isterseniz `template` bölümünü
    `vmid: 9049`, `name: rocky9-mysql-lab-tpl`, `image_dir: /var/lib/vz/template/mysql-lab` yapın.
    O zaman `./lab.py template` adımı atlanır.

## Kurulum

```
scp -r pg-primary-standby-pve root@<proxmox>:/root/
ssh root@<proxmox>
cd /root/pg-primary-standby-pve
apt install -y python3-yaml
./lab.py template        # bir kez (MySQL template'ini paylaşmıyorsanız)
./lab.py up              # önce primary, sonra standby, ardından node_exporter
./lab.py status          # VM durumları + pg_stat_replication / pg_stat_wal_receiver
```

Provision adımları: `common`, `primary` veya `standby` (node'un rolü), `node_exporter`. Hepsi idempotent.

```
./lab.py provision                           # iki node, sıra: primary → standby
./lab.py provision pg-standby --only node_exporter
```

**Yarım kalan template:** `./lab.py template` ortada hata verirse yarım kalan VM'i kendisi siler. Önceki sürümden
kalmış, template'e dönüşmemiş bir VM bulursa onu da silip yeniden kurar. Elle `qm destroy` gerekmez.

`up` sadece eksik VM'leri oluşturur ve kapalı olanları başlatır. Mevcut VM'lere provision çalıştırmaz.

- Standby'ı silip `./lab.py up pg-standby` derseniz primary'den yeniden klonlanır.
- Primary yeniden oluşturulursa lab.py, eski standby'ın da yeniden klonlanması gerektiği konusunda uyarır.

## Erişim (SSH ve konsol)

- **SSH:** Sadece `rocky` kullanıcısıyla ve anahtarla. `postgres`/`mysql` gibi kullanıcılarla doğrudan SSH yapılmaz;
  girip `sudo -iu <kullanıcı>` kullanın.
  - Proxmox host'undan: `./lab.py ssh <node>` ya da `ssh -i .lab/id_ed25519 rocky@<ip>`.
  - Mac'ten: public key'inizi `guest.extra_ssh_keys` altına ekleyin.
- **Proxmox konsolu:** VM'ler seri konsol kullanır. Proxmox arayüzünde **Console → xterm.js**'i seçin ya da host'ta
  `qm terminal <vmid>` çalıştırın (çıkış `Ctrl+O`). Giriş için `guest.password` ile `rocky`'ye şifre verin.
  Şifre konsol girişi içindir, SSH yine sadece anahtarla çalışır.
- **Yeni VM'ler:** `guest.password` cloud-init ile (`--cipassword`) VM oluşturulurken ayarlanır. Ek anahtarlar da
  aynı şekilde eklenir.
- **Mevcut VM'ler:** `config.yaml`'ı değiştirdikten sonra `./lab.py access` çalıştırın. Şifreyi `chpasswd` ile
  ayarlar, eksik anahtarları `authorized_keys`'e ekler, var olanları tekrar eklemez. Her `provision` da bunu
  otomatik yapar.

## Bağlantı ve doğrulama

```
jdbc:postgresql://172.20.20.11:5432/appdb    # primary (RW)
jdbc:postgresql://172.20.20.12:5432/appdb    # standby (RO)
```

Mac'ten Tailscale subnet router üzerinden doğrudan erişilir (DBMind dahil).

```
./lab.py psql pg-primary                                     # etkileşimli psql (postgres)
./lab.py psql pg-primary "CREATE TABLE t(id int); INSERT INTO t VALUES (1)"
./lab.py psql pg-standby "SELECT * FROM t"
./lab.py ssh pg-standby                                      # shell (kullanıcı rocky, sudo şifresiz)
```

`CREATE EXTENSION system_stats` elle yapılır: primary'de çalıştırın, standby'a WAL ile gelir.

## HA testleri

**1. Standby kopması:** `./lab.py link down pg-standby`

- Primary'de `pg_stat_replication` boşalır. Slot WAL tutmaya başlar (`status` → `retained_wal`).
- `./lab.py link up pg-standby` sonrası standby kaldığı yerden yetişir.
- `synchronous: true` ise bu süre boyunca primary'de COMMIT'ler bekler.

**2. Primary çökmesi ve failover**

```
./lab.py stop pg-primary                                  # fişi çek
./lab.py psql pg-standby "SELECT pg_promote()"
./lab.py status                                           # pg-standby artık PRIMARY
```

**3. Eski primary'yi pg_rewind ile standby yapma**

```
./lab.py psql pg-standby "SELECT pg_create_physical_replication_slot('standby_slot')"
./lab.py start pg-primary
./lab.py ssh pg-primary sudo systemctl stop postgresql-17     # servis açılışta primary olarak kalkar, hemen durdurun
./lab.py ssh pg-primary
sudo -i
```

Ardından eski primary'de root olarak:

```
su - postgres -c "/usr/pgsql-17/bin/pg_rewind -D /var/lib/pgsql/17/data -P \
  --source-server='host=172.20.20.12 port=5432 user=postgres password=postgres123 dbname=postgres'"
echo '172.20.20.12:5432:*:replicator:repl123' > /var/lib/pgsql/.pgpass
cat > /var/lib/pgsql/17/data/conf.d/20-standby.conf <<'EOF'
primary_conninfo = 'host=172.20.20.12 port=5432 user=replicator application_name=standby1 passfile=/var/lib/pgsql/.pgpass'
primary_slot_name = 'standby_slot'
EOF
touch /var/lib/pgsql/17/data/standby.signal
chown postgres:postgres /var/lib/pgsql/.pgpass /var/lib/pgsql/17/data/conf.d/20-standby.conf /var/lib/pgsql/17/data/standby.signal
chmod 600 /var/lib/pgsql/.pgpass
systemctl start postgresql-17
```

Neden bu adımlar gerekli:

- **Slot:** Fiziksel slotlar standby'a replike olmaz, bu yüzden yeni primary'de yeniden oluşturulur.
- **20-standby.conf:** pg_rewind `conf.d`'yi kaynaktan kopyalar. Gelen `20-standby.conf` eski adresi
  (172.20.20.11, yani node'un kendisini) gösterdiği için yeniden yazılır.
- **Senkron mod:** `synchronous: true` ise yeni primary de `synchronous_standby_names` ile çalışır. Eski primary
  standby olarak bağlanana kadar yazmalar bekler.

**4. Planlı switchover:** Önce `./lab.py ssh pg-primary sudo systemctl stop postgresql-17` ile primary'yi düzgün
kapatın. Bu aşamada son WAL standby'a gider. Ardından `pg_promote()` ve 3. adım. pg_rewind bu durumda genelde
"no rewind required" der.

**Lab'ı başlangıç haline döndürme:** Failover'dan sonra gerçek roller `config.yaml`'dakilerle uyuşmaz.
`status` gerçek rolü `pg_is_in_recovery()` ile gösterir. `provision` ise `config.yaml`'daki rolleri varsayar.
Başa dönmek için `./lab.py destroy --yes && ./lab.py up`.

## node_exporter

Port 9100, sadece `allow_from` kaynaklarından erişilebilir. `up`, `provision` ve `scrape` komutları
`.generated/prometheus-scrape.yml` üretir. İçeriğini Prometheus'un `scrape_configs` bölümüne ekleyin.

Kapatmak için: `monitoring.node_exporter.enabled: false` yapıp `./lab.py provision --only node_exporter`
(önceki kurulum kaldırılır).

## Diğer komutlar

```
./lab.py shutdown pg-standby     # düzgün kapat (ACPI)
./lab.py start pg-standby
./lab.py destroy                 # onay ister; sadece adı ve "pg-lab" etiketi tutan VM'leri siler
./lab.py template --force        # imajı yeniden indir, template'i yeniden kur (önce linked clone'ları silin)
```

## Bilinmesi gerekenler

- Lab kısayolları: SELinux permissive, şifreler `config.yaml`'da düz metin.
- `archive_mode` kapalı. Standby geride kalırsa slot ve `wal_keep_size=512MB` korur. Slot uzun süre aktif olmazsa
  primary'nin diski şişebilir (`status` → `retained_wal`).
- Tek fiziksel sunucu: Proxmox host'u düşerse iki node birlikte düşer. Bu lab replikasyon davranışını test etmek içindir.
- lab.py'nin SSH anahtarı `.lab/id_ed25519`. Guest host key'leri kontrol edilmez.

## Dosyalar

```
config.yaml                 tek ayar noktası
lab.py                      Proxmox orkestratörü (qm + ssh), Proxmox host'unda root olarak çalışır
provision/common.sh         /etc/hosts (+ cloud-init şablonu), timezone, veri diski, SELinux, PGDG + paketler,
                            system_stats, guest agent, firewalld
provision/primary.sh        initdb, conf.d, pg_hba, roller, appdb, replication slot
provision/standby.sh        .pgpass, pg_basebackup, standby.signal, primary_conninfo, streaming kontrolü
provision/node_exporter.sh  node_exporter kurulum/kaldırma
```
