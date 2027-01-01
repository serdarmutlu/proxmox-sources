# SQL Server 2025 Always On lab'ı (Proxmox VE)

Tek komutla, katılımsız (unattended) kurulan iki node'lu Always On availability group:

| Rol | VMID | Hostname | IP (cloud) | vCPU / RAM | Disk |
|---|---|---|---|---|---|
| dc: AD, DNS, file share witness | 210 | sqlag-dc | 172.20.20.51 | 2 / 4 GB | 60 GB |
| node1: SQL Server (ilk primary) | 211 | sqlag-n1 | 172.20.20.52 | 4 / 8 GB | 60 + 40 GB |
| node2: SQL Server (okunabilir secondary) | 212 | sqlag-n2 | 172.20.20.53 | 4 / 8 GB | 60 + 40 GB |
| Cluster adı | – | sqlag-cl | 172.20.20.54 | | |
| **Listener** | – | sqlag-lsn | **172.20.20.55,1433** | | |
| Windows template | 219 | – | – | kapalı | 60 GB |

Synchronous commit, automatic failover, automatic seeding, read-only routing. Diskler thin'dir.
Toplam RAM 20 GB; template kurulurken geçici olarak 8 GB kullanılır.

## Kullanım

Uzun sürdüğü için `tmux` içinde çalıştırın:

```bash
chmod +x proxmox-sqlag.sh
export LAB_ENV=cloud               # evdeki host: minipc
vi lab.env.$LAB_ENV                # IP bloğu, VMID'ler, storage, boyutlar
./proxmox-sqlag.sh up              # prep + template + create + provision
```

Adım adım: `prep` → `template` → `create` → `provision`. `vmbr1` olmayan bir host'ta
`prep --apply-network` (ya da `up --apply-network`) NAT'lı bridge'i de oluşturur; var olan
bridge'lere dokunmaz.

| Komut | İş |
|---|---|
| `prep` | ISO'ları indirir (~7 GB), parolaları üretir, ağı/storage'ı/VMID'leri kontrol eder |
| `template` | Windows'u bir kez kurar, sysprep yapar, template'e çevirir |
| `create` | 3 VM'i klonlar (kapalı halde) |
| `provision` | AD → domain join → SQL Server → cluster → witness → AG → listener |
| `status` | VM, cluster, replica ve senkronizasyon durumu |
| `failover` | Planlı failover: secondary primary olur |
| `link down\|up node1\|node2` | Ağ kablosunu çeker / takar |
| `start` / `stop` | Doğru sırayla açar / kapatır (DC önce açılır, en son kapanır) |
| `destroy [--all]` | VM'leri siler; `--all` template'i de siler. ISO'lar ve parolalar kalır |

Loglar `LOG_DIR` altındadır. `provision` hata verirse sorunu giderip **aynı komutu tekrar
çalıştırın**: biten adımlar (guest'te `C:\sqlag\state\*.done`) atlanır. Lab'ı sıfırdan kurmak
için `destroy` + `create` + `provision` yeterlidir; template yeniden kullanılır.

## Parolalar

`prep`, parolaları `SECRETS_FILE` dosyasına (0600) yazar: domain `Administrator`, `svc-sql`,
`sa` ve izleme login'i. Değiştirecekseniz `template`'ten önce değiştirin. `provision` bitince
`C:\sqlag\config.ps1` guest'lerden silinir; yarıda kalırsa orada kalır (yalnızca
Administrators/SYSTEM okuyabilir).

## DBMind'ı bağlama

- Listener: `172.20.20.55,1433` (her zaman primary). Node'lar: `.52` ve `.53`.
- Login: `dbmind`, parolası `SECRETS_FILE` içinde `MONITOR_PASSWORD`. Yetkileri:
  `VIEW SERVER STATE`, `VIEW ANY DEFINITION`, `CONNECT ANY DATABASE`; tablo verisini okuyamaz. Daha fazlası gerekirse
  **iki node'da da** verin; login'ler AG ile taşınmaz (bu login'in SID'i iki node'da aynıdır).
- Sertifika self-signed: `TrustServerCertificate=yes`.
- Read-only routing istemciyi `sqlag-n1.dbmind.lab` gibi adlara yönlendirir. Bunun için DNS
  olarak `172.20.20.51` kullanın ya da adları `hosts` dosyasına ekleyin. Bağlantıda
  `Database=dbmind_test;ApplicationIntent=ReadOnly` olmalı.

## Test senaryoları

| Senaryo | Nasıl |
|---|---|
| Planlı failover | `./proxmox-sqlag.sh failover` |
| Primary çökmesi | `qm stop 211`, geri almak için `qm start 211` |
| Ağ kopması | `./proxmox-sqlag.sh link down node1` |
| Witness kaybı | `qm stop 210` (domain ve DNS de gider) |
| Veri akışını durdurma | secondary'de: `ALTER DATABASE dbmind_test SET HADR SUSPEND;` / `RESUME` |
| Async commit | primary'de önce `FAILOVER_MODE = MANUAL`, sonra `AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT` |

Cluster, aynı AG için kısa sürede art arda otomatik failover'ı sınırlar. Üst üste çökme
testinde ikinci failover olmazsa: `(Get-ClusterGroup dbmind-ag).FailoverThreshold = 20`.

## Nasıl çalışır

- Guest'lerle iletişim yalnızca QEMU guest agent üzerindendir (`qm guest exec`): SSH ve WinRM
  gerekmez. Her adım guest'te bir scheduled task olarak çalışır; host logunu izler, gerekiyorsa
  VM'i yeniden başlatır.
- Template BIOS ile açılır. Böylece Windows ISO'su "press any key" beklemeden başlar.
- VM saati UTC'dir ve Windows buna göre ayarlanır; aksi halde saat farkı Kerberos'u bozar.
- Paylaşımlı disk yoktur; her node verinin kendi kopyasını `D:` üzerinde tutar.
- Script yalnızca `sqlag-lab` etiketli VM'lere dokunur. VMID başka bir VM'e aitse durur.
  `LAB_ENV` yanlış host'ta verilirse (gateway bu host'ta değilse) çalışmaz.

## Sınırlar

- Windows **Evaluation** 180 gün geçerlidir; SQL Server 2025 Enterprise Developer ücretsizdir
  ama yalnızca geliştirme/test içindir. Kendi Windows ISO'nuz için `WIN_ISO`,
  `WIN_IMAGE_INDEX`, `WIN_PRODUCT_KEY`.
- SQL Server RTM kurulur (17.0.1000.7), CU uygulanmaz. Windows Update otomatik değildir.
- Her şey tek fiziksel host üzerindedir: AG davranışını test eder, gerçek HA sağlamaz.
- AG node'larını tek tek Proxmox snapshot'ına döndürmeyin; AD ve cluster tutarsız kalır.
  Gerekirse üç VM'i de kapatıp birlikte snapshot alın ve birlikte geri dönün.
