# ol9_19: Proxmox üzerinde doğrudan kurulum (Vagrant'sız, nested virtualization'sız)

Bu dizin, `ol9_19` lab'ını (2 node RAC + DNS + Data Guard standby) Proxmox VE'de
**doğrudan VM olarak** kurar. `dns/`, `node1/`, `node2/`, `standby/` ve `shared_scripts/`
altındaki script'ler **değiştirilmeden** çalışır. Vagrant box'ın sağladığı ortam VM'lerin
içinde birebir yeniden kurulur:

| Vagrant'ta | Proxmox'ta |
|---|---|
| `oraclebase/oracle-9` box | Oracle Linux 9 KVM cloud imajından template (`TEMPLATE_ID`) |
| `vagrant` kullanıcısı + sudo | cloud-init `ciuser vagrant` + SSH anahtarı |
| `/vagrant_config`, `/vagrant_scripts`, `/vagrant` | `/opt/ol9_19` altına kopyalanır, symlink'lerle bağlanır |
| `/vagrant_software` | Proxmox host'tan read-only NFS (ya da `SOFTWARE_MODE=copy` ile scp) |
| `.vdi --mtype shareable` | Hiç başlatılmayan bir "sahip" VM'deki raw diskler, iki RAC VM'ine `cache=none` ile bağlanır |
| host-only `192.168.56.0/24` | NAT'lı `vmbr1` (cloud: 172.20.20.0/24, minipc: 172.20.21.0/24) |
| `virtualbox__intnet "private"` | Fiziksel portu olmayan `vmbr19`, `bridge-mcsnoop 0`, MTU 9000 |
| `vagrant up` sırası | `provision` aynı sırayla çalışır ve her VM'i sırası geldiğinde başlatır |

## Ortamlar (`LAB_ENV`)

Her Proxmox host'u için ayrı bir ortam dosyası var. Script bu dosyayı `LAB_ENV` ile seçer:

| Dosya | Host | Public ağ | `vmbr1` |
|---|---|---|---|
| `lab.env.minipc` | Evdeki minipc (deneme) | 172.20.21.0/24 | Yoksa `prep --apply-network` oluşturur (NAT → `vmbr0`) |
| `lab.env.cloud` | Cloud sunucu | 172.20.20.0/24 | Zaten var, dokunulmaz |

İki dosya arasında yalnızca subnet ve `vmbr1`'in kimin tarafından oluşturulacağı farklı.
Bloklar Tailscale'de iki subnet router çakışmasın diye ayrı tutuldu: aynı bloğu duyuran
iki router failover çifti sayılır. Script'ler ve repo iki ortamda da aynıdır. Minipc'de
başarılı olan kurulum cloud'a VM taşınarak değil, aynı komutlar `LAB_ENV=cloud` ile
yeniden çalıştırılarak aktarılır. RAC'in public IP'leri OCR ve GPnP profiline yazıldığı için
VM'leri taşıyıp IP değiştirmek gereksiz zahmet olur.

Yanlış host'ta yanlış ortamın çalışmasına karşı koruma var: her komut, ortam
dosyasındaki `PUBLIC_GW` adresinin bu host'un `vmbr1` arayüzünde tanımlı olup olmadığını
kontrol eder. Örneğin cloud sunucuda `LAB_ENV=minipc ... destroy` çalıştırılırsa komut
başlamadan durur.

## Gereksinimler

- Proxmox VE 8.x, root erişimi. Dört VM için yaklaşık **22 GB RAM** ve
  ~300 GB disk gerekir (ortam dosyalarındaki boyutlar `config/vagrant.yml` ile aynıdır).
  32 GB'lık minipc yeterli. Proxmox ZFS ile kurulduysa ARC'yi sınırlayın,
  örneğin `/etc/modprobe.d/zfs.conf` içinde `options zfs zfs_arc_max=4294967296`.
- Oracle zip'leri Proxmox host'ta `SOFTWARE_HOST_DIR` dizininde olmalı (varsayılan:
  `/root/ol9_19-software`). Dosya adları `config/install.env` ile aynıdır.
- Public ağda boş bir IP bloğu. Varsayılan blok `.190–.198`. VIP ve SCAN
  adreslerini Clusterware kendisi ayağa kaldırdığı için bu adresler kullanımda olmamalı.
  Cloud sunucuda mevcut VM'lerle çakışmadığını kontrol edin.

## Kullanım

Repo Proxmox host'ta klonlanmış olmalı. Kurulum uzun sürdüğü için komutları `tmux`
içinde çalıştırın:

```bash
cd vagrant-sources/ol9_19/proxmox
export LAB_ENV=minipc                   # cloud sunucuda: export LAB_ENV=cloud
vi lab.env.$LAB_ENV                     # IP bloğu, VMID'ler, storage

./proxmox-rac.sh prep --apply-network   # vmbr1 (minipc), vmbr19, SSH anahtarı, OL9 imajı, NFS export
./proxmox-rac.sh template               # OL9 cloud-init template
./proxmox-rac.sh create                 # ASM diskleri + 4 VM (kapalı halde)
./proxmox-rac.sh provision              # dns -> node2 -> node1 -> standby
./proxmox-rac.sh status
```

Roller tek tek de çalıştırılabilir: `./proxmox-rac.sh provision node2`. Loglar
`/root/ol9_19-logs/<rol>.log` dosyalarına yazılır. Script bağımlılıkları kontrol eder.
Örneğin node2 bitmeden node1 başlamaz.

`--apply-network` yalnızca eksik bridge'ler için stanza ekler: minipc'de `vmbr1`
(NAT) ve `vmbr19`. Ardından sadece bu bridge'lere `ifup` uygular. `vmbr0`'a ve var olan
bridge'lere dokunmaz. Bu adımı elle yapmak isterseniz parametre
olmadan çalıştırın; script eklenecek bloğu ekrana yazar.

## Kopyalama sırasında yapılan değişiklikler

Repo dosyalarına dokunulmaz. Değişiklikler yalnızca VM'lere gönderilen kopyaya uygulanır:

1. **`config/install.env` sonuna eklenen override'lar:** public IP planı (ortam dosyasındaki
   `LAB_*`) ve NIC tespiti. Vagrant'ta `3:` eth1 (public), `4:` eth2 (private) idi; bu
   VM'lerde NAT NIC'i olmadığı için `NET_DEVICE1/2` arayüzün bağlı olduğu subnet'e göre
   bulunur. Böylece `ens18` ya da `eth0` gibi isimlendirme farkları önemsizleşir.
2. **`dns/scripts/dnsmasq_setup.sh`:** sabit `interface=eth1` yerine `${NET_DEVICE1}`.
3. **`overrides/shared_scripts/`** kopyanın üzerine yazılır:
   `prepare_u01_disk.sh` ve `configure_shared_disks.sh` diskleri `/dev/sdb` ve
   `/dev/sdc..sdg` adlarıyla değil, Proxmox'ta verilen seri numaralarıyla bulur
   (`U01`, `ASMCRS1..3`, `ASMDATA1`, `ASMRECO1`; yardımcı fonksiyon `disk_by_serial.sh`).
   Sonuç aynıdır: `/u01` ve `/dev/oracleasm/asm-*` udev symlink'leri.

   Bunun nedeni Proxmox'ta sdX adlarının sabit olmamasıdır. Kernel SCSI diskleri
   asenkron tarar; tek bir controller ve sabit slot kullanılsa bile `/dev/sdc` örneğin
   ASMDATA1 olabilir. Bu sıra node'dan node'a ve açılıştan açılışa değişebilir.
   VirtualBox'ın SATA controller'ı ise sırayı korur.

Private interconnect IP'leri (`192.168.1.101/102`), hostname'ler, şifreler ve ASM düzeni
`install.env`'den olduğu gibi gelir.

## Bootstrap'in her VM'de yaptığı işler (Vagrant script'lerinden önce)

- `sshd`: root ve şifreyle giriş açılır. node1'deki `sshpass`/`ssh-copy-id` adımları
  ve standby buna dayanıyor; Vagrant box'ı da böyle davranıyordu.
- **`/etc/hosts` sıfırlanır ve cloud-init kapatılır.** cloud-init'in RHEL şablonu
  hostname'i `127.0.0.1`'e bağlar, bu da Clusterware'i bozar. `manage_etc_hosts` açık
  kalırsa her açılışta `/etc/hosts` yeniden yazılır ve RAC kayıtları kaybolur. Ağ
  ayarları NetworkManager'da kalır.
- `/vagrant*` symlink'leri ve `/vagrant_software` NFS mount'u oluşturulur.
- Oracle rollerine oraclebase box'ında hazır gelen ama OL9 cloud imajında olmayan iki
  paket kurulur:
  - `libxcrypt-compat`: 19c home'undaki perl `libcrypt.so.1` ister.
  - `perl` (tüm core modülleriyle): OJVM yamasının `javavm_refresh` make hedefi
    `update_javavm_binaries.pl` script'ini `/usr/bin/perl` ile çalıştırır ve `File::Copy`
    modülüne ihtiyaç duyar. Bu modül eksikse `Re-link fails on target "javavm_refresh"`
    hatası alınır.
- Kurulumdan önce disk kontrolü yapılır: beklenen her seri numarası tam olarak bir
  diskte bulunmalı (RAC node'larında `U01` ve beş ASM diski, standby'da `U01`) ve u01
  diski boş olmalı. Bulunan eşleşmeler log'a yazılır.

## Bir rolün "kurulu" sayılması

Vagrant dönemi script'leri bir adım başarısız olsa bile devam eder ve sonunda her
zaman `Setup End` yazar. Bu yüzden bir rol ancak sonucu doğrulanınca `setup-done`
olarak işaretlenir:

| Rol | Kontrol |
|---|---|
| dns | `dnsmasq` çalışıyor |
| node2 | `/u01` mount edilmiş ve `/dev/oracleasm/` altında 5 disk var |
| node1 | `srvctl status database` iki instance'ı da çalışıyor gösteriyor |
| standby | `v$database.database_role = PHYSICAL STANDBY` |

Ayrıca bir rol başlatılmadan önce, ihtiyaç duyduğu zip dosyalarının host'ta olup
olmadığına bakılır.

## HugePages

`provision all` son adımda (`HUGEPAGES=yes` ise) SGA'ları HugePages'e taşır. Aynı
işlem kurulu bir lab'da tek başına da çalıştırılabilir:

```bash
./proxmox-rac.sh hugepages
```

1. Her RAC node'unda ve standby'da `overrides/shared_scripts/configure_hugepages.sh`
   çalışan instance'ların (ASM ve DB) SysV shared memory segmentlerini toplar. Bu,
   MOS 401749.1'deki `hugepages_settings.sh` ile aynı yöntemdir. Sonuç küçük bir
   payla `/etc/sysctl.d/97-oracle-hugepages.conf` dosyasına `vm.nr_hugepages` olarak
   yazılır.
2. Transparent HugePages açıksa `transparent_hugepage=never` kernel parametresi eklenir.
   `oracle` kullanıcısının memlock limitinin havuzu karşıladığı kontrol edilir.
3. RAC veritabanında ve standby'da `use_large_pages=ONLY` spfile'a yazılır. Böylece
   havuz yetmezse instance normal sayfalarla sessizce açılmaz, hata verir.
4. VM'ler sırayla yeniden başlatılır: önce node2, iki instance da yeniden çalışınca
   node1, en son standby. Havuz açılışta ayrıldığı için parçalanma sorunu olmaz. RAC
   veritabanı bu süreçte hep en az bir instance'la açık kalır. Bekleme süresi doluncaya
   kadar instance ayağa kalkmazsa script durur.

Sonunda her node için `HugePages total/free/rsvd`, THP durumu ve `use_large_pages`
değeri yazdırılır. `status` çıktısında da `hugepages` olarak görünür.

SGA boyutu değişirse (`sga_target`, `-totalMemory` ya da bellek eklenmesi) komutu
yeniden çalıştırın. Instance'lar açıkken segmentleri tekrar ölçer ve havuzu günceller.

## Paylaşımlı diskler

- Diskler `SHARED_OWNER_ID` (1900) VM'ine aittir. Bu VM'de `protection=1` vardır ve
  **asla başlatılmamalıdır**. RAC VM'leri bu disklere yalnızca referans verir. Bu yüzden
  rac1 ya da rac2 silindiğinde ASM diskleri silinmez.
- `cache=none,aio=native`, raw format. `dir` tipi storage seçilirse `format=raw`
  otomatik eklenir, çünkü iki yazıcının olduğu bir qcow2 dosyasının metadata'sı bozulur.
- `backup=0`: vzdump bu diskleri yedeklemez. **RAC VM'lerinde Proxmox snapshot'ı
  kullanmayın.** Snapshot iki node'u ve paylaşımlı diskleri tutarlı bir anda donduramaz.
  Yedek almak için RMAN kullanın.

## Kaldırma

```bash
LAB_ENV=minipc ./proxmox-rac.sh destroy          # 4 VM silinir, ASM diskleri kalır
LAB_ENV=minipc ./proxmox-rac.sh destroy --all    # ASM diskleri de silinir
```

Kurulum yarıda kalırsa yeniden çalıştırmak güvenli değildir, çünkü orijinal script'ler
`/etc/hosts` ve `fstab` gibi dosyalara ekleme yapar. Vagrant'taki `destroy` + `up`
mantığıyla ilgili VM'i silin, `create` ve `provision` ile yeniden kurun.

## Mac'ten erişim

- **Cloud:** mevcut Tailscale subnet route'u (172.20.20.0/24) yeterli.
- **Minipc:** host'a Tailscale kurup `tailscale up --advertise-routes=172.20.21.0/24` ile
  subnet router yapın, ardından admin konsolunda route'u onaylayın.

Guest'lere ayrıca Tailscale kurmaya gerek yoktur. SCAN adını çözmek için Mac'te
`/etc/resolver/localdomain` dosyasına `nameserver <LAB_DNS_IP>` yazın. Bu dosya
aynı anda tek bir DNS VM'ini gösterebilir: o an hangi lab'la çalışıyorsanız onun IP'sini
yazın. SCAN listener istemciyi node VIP'lerine yönlendirir; VIP'ler de aynı subnet'te
olduğu için route ayrıca bir şey gerektirmez.
