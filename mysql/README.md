# MySQL 8.4 LTS InnoDB Cluster – Proxmox VE lab

Vagrant lab'ının Proxmox sürümü. Nested virtualization yok: her node Proxmox'ta ayrı bir KVM guest.
Rocky Linux 9 (GenericCloud imajı + cloud-init), MySQL 8.4 LTS (resmi yum reposu).
Tek ayar noktası `config.yaml`. Provision script'leri (`provision/`) Vagrant sürümüyle aynı mantıkta çalışır.

| Node     | Rol                                   | IP           | VMID |
|----------|---------------------------------------|--------------|------|
| mysql1   | Group Replication üyesi (ilk primary) | 172.20.20.41 | 9041 |
| mysql2   | Group Replication üyesi               | 172.20.20.42 | 9042 |
| mysql3   | Group Replication üyesi               | 172.20.20.43 | 9043 |
| myrouter | MySQL Router + MySQL Shell            | 172.20.20.40 | 9040 |
| (template) | Rocky 9 cloud-init template         | –            | 9049 |

Kaynak: db node'ları 2 vCPU / 4 GB / 20 GB root + 20 GB veri diski, router 1 vCPU / 1 GB. Toplam 13 GB RAM.

## Nasıl çalışır

`lab.py` Proxmox host'unda root olarak çalışır:

1. `template`: Rocky 9 GenericCloud imajını indirir, SHA256 ile doğrular, cloud-init template'i oluşturur.
2. `up`: Template'ten linked clone'lar çıkarır. IP, hostname ve SSH anahtarını cloud-init verir.
   db node'larına ayrı bir veri diski (`scsi1`) ekler. VM'leri başlatır, SSH açılıp cloud-init bitince
   provision adımlarını çalıştırır: önce 3 db node paralel, sonra router (cluster burada kurulur).
3. Provision adımı: script, ortam değişkenleriyle birlikte guest'te `/root/.mysql-lab/` altına 0600 dosya olarak
   yazılır, root olarak çalıştırılır ve silinir.

| Vagrant | lab.py |
|---|---|
| `vagrant up` | `./lab.py up` |
| `vagrant provision [node] --provision-with X` | `./lab.py provision [node] --only X` |
| `vagrant ssh node -c "..."` | `./lab.py ssh node ...` |
| `vagrant halt node` | `./lab.py shutdown node` (düzgün) / `./lab.py stop node` (fişi çek) |
| `vagrant destroy` | `./lab.py destroy` |
| – | `./lab.py link down/up node` (ağ kablosunu çek / tak) |
| – | `./lab.py status` (VM durumları + `ic status`) |

Provision adımları: db node'larında `common, tools, mysql, monitoring`, router'da `common, tools, router, monitoring`.

## Önkoşullar

- Proxmox VE 7.2 veya üzeri (`import-from` desteği). 8.1 öncesinde `ciupgrade` seçeneği yok; lab.py bunu algılayıp atlar.
- Proxmox host'unda `apt install -y python3-yaml`. python3, curl ve ssh zaten kurulu.
- `vmbr1` (172.20.20.0/24) üzerinden internete çıkış: dnf repoları, repo.mysql.com ve GitHub (exporter'lar) gerekiyor.
- `config.yaml`'da kontrol edin:
  - **IP'ler (.40–.43) ve VMID'ler (9040–9043, 9049)** başka guest'lerle çakışmamalı. lab.py, aynı VMID'de
    başka adlı bir VM görürse durur.
  - `network.gateway` ve `nameservers` ağınıza uymalı.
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

## Kurulum

Projeyi Proxmox host'una kopyalayın (Mac'ten, Tailscale üzerinden):

```
scp -r mysql-innodb-cluster-pve root@<proxmox>:/root/
ssh root@<proxmox>
cd /root/mysql-innodb-cluster-pve
apt install -y python3-yaml
./lab.py template        # bir kez: imaj indirme + template (yaklaşık 620 MB)
./lab.py up              # 4 VM + cluster + router + exporter'lar
./lab.py status
```

**Yarım kalan template:** `./lab.py template` ortada hata verirse yarım kalan VM'i kendisi siler. Önceki sürümden
kalmış, template'e dönüşmemiş bir VM bulursa onu da silip yeniden kurar. Elle `qm destroy` gerekmez.

`up` bir sonraki çalıştırmada sadece eksik VM'leri oluşturur ve kapalı olanları başlatır. Mevcut VM'lere
provision çalıştırmaz (Vagrant ile aynı). Bir db node'unu silip `./lab.py up mysql3` derseniz node oluşturulur,
provision edilir ve router'daki `cluster.py` onu clone ile cluster'a ekler.

Provision ortada hata verirse VM'ler kalır. Sorunu giderip `./lab.py provision <node...>` çalıştırın.
Bütün adımlar idempotent.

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

## Bağlantı

Router portları: 6446 RW (primary), 6447 RO (secondary'ler, round-robin), 6450 RW-split, 6448/6449 X protocol.

```
jdbc:mysql://172.20.20.40:6446/appdb      # RW
jdbc:mysql://172.20.20.40:6447/appdb      # RO
```

Mac'ten Tailscale subnet router üzerinden doğrudan erişilir (DBMind dahil).
`clusteradmin` ile node'lara doğrudan: `172.20.20.41-43:3306`. Bu port sadece `network.allow_from` kaynaklarından açık.

```
./lab.py ssh myrouter "mysql -h127.0.0.1 -P6446 -uappuser -pAppPass123! -e 'SELECT @@hostname'"
./lab.py ssh mysql1                     # etkileşimli shell (kullanıcı: rocky, sudo şifresiz)
ssh rocky@172.20.20.41                   # Mac'ten (extra_ssh_keys eklediyseniz)
```

## `ic` yardımcı komutu

Tüm node'larda `/usr/local/bin/ic` var (kendini sudo ile yükseltir):

```
./lab.py ssh myrouter ic status
./lab.py ssh myrouter ic switchover mysql2
./lab.py ssh myrouter ic rejoin mysql3
./lab.py ssh myrouter ic reboot          # tüm node'lar kapandıktan sonra
./lab.py ssh myrouter ic sql "SELECT * FROM performance_schema.replication_group_members"
```

## HA testleri

**1. Primary çökmesi (fişi çekme)**

```
./lab.py status                 # primary hangisi?
./lab.py stop mysql1            # qm stop: anında kapanış
./lab.py status                 # yeni primary seçildi, mysql1 (MISSING)
./lab.py start mysql1           # açılınca gruba kendisi katılır
```

`./lab.py shutdown mysql1` aynı senaryonun düzgün kapanış hali.

**2. Ağ bölünmesi (network partition)**

```
./lab.py link down mysql1       # sanal NIC'in kablosu çekilir, VM çalışmaya devam eder
./lab.py status                 # ~5 sn sonra UNREACHABLE, expel_timeout (10 sn) sonra gruptan atılır
./lab.py link up mysql1         # bağlantı gelince auto-rejoin ile gruba döner
```

mysql1 primary ise kalan çoğunluk yeni primary seçer. Router yeni primary'ye yönlenir.
Yalnız kalan mysql1 çoğunluğu kaybettiği için yazamaz. Ona doğrudan bağlı istemcilerin işlemleri bekler.
Bu bekleme `group_replication_unreachable_majority_timeout` (varsayılan 0, yani süresiz) kadar sürer.
Gerçek hayattaki split-brain korumasını gözlemlemek için en öğretici test bu.

**3. Planlı switchover:** `./lab.py ssh myrouter ic switchover mysql2`

**4. Çoğunluk kaybı:** `./lab.py stop mysql2 mysql3`. Kalan node yazmaya kapanır. Biri açılınca grup düzelir.

**5. Tam kapanış:** `./lab.py shutdown` ve ardından `./lab.py up`. Grup kendiliğinden başlamaz:

```
./lab.py ssh myrouter ic reboot          # alternatif: ./lab.py provision myrouter --only router
```

## Proxmox'a özel ayarlar

- **CPU tipi `host`, ballooning kapalı.** Group Replication duraklamalara hassas. Bellek geri alınması ya da
  CPU emülasyonu kaynaklı takılmalar expel'e yol açabilir.
- **`expel_timeout: 10`.** Kısa takılmalarda üye hemen atılmasın diye `cluster.set_option('expelTimeout')` ile
  tüm üyelere yazılır (MySQL varsayılanı 5).
- **Veri diski.** `scsi1` boşsa XFS ile formatlanır ve `/var/lib/mysql`'e bağlanır (fstab'a UUID ile).
  Diskte dosya sistemi varsa formatlanmaz. `data_disk` boş bırakılırsa veri root diskte kalır.
  Diskler `iothread=1, discard=on, ssd=1` ile, `virtio-scsi-single` üzerinde.
- **ZFS kullanıyorsanız.** InnoDB 16K sayfa yazar. Volblocksize'ı 16K olan ayrı bir ZFS storage tanımlayıp
  `proxmox.storage` olarak verirseniz yazma büyütmesi azalır.
- **/etc/hosts.** Proxmox cloud-init'i her açılışta `/etc/hosts`'u yeniden yazar. `common.sh` hem dosyayı hem
  cloud-init şablonunu (`/etc/cloud/templates/hosts.redhat.tmpl`) yazdığı için reboot sonrası da isimler doğru
  IP'lere çözülür.
- **qemu-guest-agent** kurulur. `qm shutdown` düzgün çalışır ve IP'ler Proxmox arayüzünde görünür.
- **Tek fiziksel sunucu.** Bu yapı HA davranışını test etmek içindir. Proxmox host'u düşerse dört node birlikte düşer.

## İzleme (Prometheus exporter'ları)

| Exporter | Node'lar | Port |
|---|---|---|
| node_exporter 1.13.1 | hepsi | 9100 |
| mysqld_exporter 0.21.0 | mysql1-3 | 9104 |

Exporter'lar Vagrant sürümüyle aynı: Group Replication ve InnoDB collector'ları açık, binary'ler sha256 ile
doğrulanıyor, portlar sadece `allow_from` kaynaklarından açık. `up`, `provision` ve `scrape` komutları
`.generated/prometheus-scrape.yml` üretir. İçeriğini Prometheus'un `scrape_configs` bölümüne ekleyin.

Açma/kapama: `config.yaml`'da `enabled` değerini değiştirip `./lab.py provision --only monitoring`.
Kapatılan exporter'ın servisi, binary'si, kullanıcısı ve firewall kuralı kaldırılır.

## Silme

```
./lab.py destroy                # onay ister; sadece adı ve "mysql-lab" etiketi tutan VM'leri siler
./lab.py destroy mysql3 --yes
```

Template silinmez. Yeniden oluşturmak için `./lab.py template --force` (önce linked clone'ları silin).

## Bilinmesi gerekenler

- **Primary key zorunlu:** Group Replication, primary key'i olmayan tablolarda DML'i reddeder.
- Sadece InnoDB kullanılabilir (`disabled_storage_engines`).
- SELinux permissive (lab). Router portları herkese açık, MySQL ve exporter portları sadece `allow_from`'dan.
- Şifreler `config.yaml`'da düz metin (lab). Şifrelerde `$ \` " \ '` kullanmayın.
- lab.py'nin SSH anahtarı `.lab/id_ed25519`. Guest host key'leri kontrol edilmez (VM'ler sık yeniden oluşturulur).
- Router'ı yeniden bootstrap etmek için:
  `./lab.py ssh myrouter sudo rm /etc/mysqlrouter/mysqlrouter.conf` ve `./lab.py provision myrouter --only router`.

## Dosyalar

```
config.yaml              tek ayar noktası
lab.py                   Proxmox orkestratörü (qm + ssh), Proxmox host'unda root olarak çalışır
provision/common.sh      /etc/hosts (+ cloud-init şablonu), timezone, SELinux, firewalld, guest agent, MySQL reposu
provision/mysql.sh       veri diski, MySQL kurulum, my.cnf, initialize, root + clusteradmin (db node'ları)
provision/cluster.py     InnoDB Cluster kurulum/onarım + expelTimeout (mysqlsh --py, myrouter'da çalışır)
provision/router.sh      mysql-shell + router kurulum, cluster.py, Router bootstrap
provision/exporters.sh   node_exporter + mysqld_exporter kurulum/kaldırma
provision/bin/ic         yardımcı komut
.lab/                    (lab.py üretir) SSH anahtarı
.generated/              (lab.py üretir) prometheus-scrape.yml
```
