#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MySQL 8.4 InnoDB Cluster lab - Proxmox VE orkestratoru.

Proxmox host'unda root olarak calisir. Vagrantfile'in yaptigi isi qm + ssh ile yapar:
  template   Rocky 9 GenericCloud imajindan cloud-init template'i (bir kez)
  up         eksik VM'leri template'ten klonlar, baslatir, provision eder
  provision  provision adimlarini tekrar calistirir (idempotent)
  status / ssh / start / shutdown / stop / link / destroy / scrape

Tum ayarlar config.yaml'da. Provision script'leri provision/ altinda, Vagrant surumuyle ayni.
"""
import argparse
import ipaddress
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.abspath(__file__))
LABDIR = os.path.join(ROOT, '.lab')
KEY = os.path.join(LABDIR, 'id_ed25519')
GENDIR = os.path.join(ROOT, '.generated')
DATA_DISK_DEV = '/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1'
# Dosya tabanli storage'lar: diskler qcow2 olarak olusturulur (linked clone ancak qcow2 ile mumkun)
FILE_STORAGE_TYPES = ('dir', 'nfs', 'cifs', 'glusterfs')
STEPS_DB = ['common', 'tools', 'mysql', 'monitoring']
STEPS_ROUTER = ['common', 'tools', 'router', 'monitoring']
ALL_STEPS = ['common', 'tools', 'mysql', 'router', 'monitoring']

_lock = threading.Lock()


def out(prefix, msg):
    with _lock:
        print('[%s] %s' % (prefix, msg), flush=True)


def die(msg):
    print('HATA: ' + msg, file=sys.stderr, flush=True)
    sys.exit(1)


class LabError(Exception):
    pass


def sval(v):
    """Ortam degiskeni degeri: bool -> true/false (exporters.sh bunu bekliyor)."""
    if isinstance(v, bool):
        return 'true' if v else 'false'
    return '' if v is None else str(v)


def size_gb(v):
    m = re.fullmatch(r'\s*(\d+)\s*([gG])?\s*', str(v))
    if not m:
        raise LabError('disk boyutu anlasilamadi: %r (ornek: 20G)' % v)
    return int(m.group(1))


def run(cmd, check=True, capture=True):
    cmd = [str(c) for c in cmd]
    p = subprocess.run(cmd, text=True, stdout=subprocess.PIPE if capture else None,
                       stderr=subprocess.PIPE if capture else None)
    if check and p.returncode != 0:
        raise LabError('%s -> rc=%d\n%s' % (' '.join(shlex.quote(c) for c in cmd), p.returncode,
                                            ((p.stderr or '') + (p.stdout or '')).strip()))
    return p


def stream(cmd, prefix, stdin_text=None):
    """Komutu calistirir, ciktisini satir satir onekle basar, donus kodunu dondurur."""
    p = subprocess.Popen([str(c) for c in cmd], text=True, bufsize=1,
                         stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if stdin_text is not None:
        p.stdin.write(stdin_text)
        p.stdin.close()
    for line in p.stdout:
        out(prefix, line.rstrip('\n'))
    return p.wait()


def load_cfg():
    try:
        import yaml
    except ImportError:
        die('PyYAML yok. Proxmox host\'unda: apt install -y python3-yaml')
    with open(os.path.join(ROOT, 'config.yaml'), encoding='utf-8') as f:
        return yaml.safe_load(f)


def read_file(rel):
    with open(os.path.join(ROOT, rel), 'rb') as f:
        return f.read().decode('utf-8').replace('\r\n', '\n')


def deploy(rel, dest, mode):
    """Bir dosyayi guest'e quoted heredoc ile yazan shell parcasi (Vagrantfile'daki deploy ile ayni)."""
    tag = 'LAB_' + re.sub(r'[^A-Z0-9]', '_', os.path.basename(rel).upper()) + '_EOF'
    body = read_file(rel)
    if not body.endswith('\n'):
        body += '\n'
    return ('install -d -m 0755 %s\ncat > %s <<\'%s\'\n%s%s\nchmod %s %s\n'
            % (os.path.dirname(dest), dest, tag, body, tag, mode, dest))


class Lab:
    def __init__(self, cfg):
        self.cfg = cfg
        self.px = cfg['proxmox']
        self.tpl = self.px['template']
        self.net = cfg['network']
        self.guest = cfg.get('guest') or {}
        self.tag = cfg.get('tag', 'mysql-lab')
        self.user = self.guest.get('user', 'rocky')
        mon = cfg.get('monitoring') or {}
        self.mon = mon
        self.nexp = mon.get('node_exporter') or {}
        self.mexp = mon.get('mysqld_exporter') or {}
        self.ne_on = self.nexp.get('enabled', False) is True
        self.me_on = self.mexp.get('enabled', False) is True

        dbdef = cfg['nodes'].get('db_defaults') or {}
        self.dbs = []
        for n in cfg['nodes']['db']:
            d = dict(dbdef)
            d.update(n)
            d['role'] = 'db'
            self.dbs.append(d)
        r = {'cores': 1, 'memory': 1024}
        r.update(cfg['nodes']['router'])
        r['role'] = 'router'
        self.router = r
        self.nodes = self.dbs + [self.router]
        self._validate()

    # ------------------------------------------------------------------ dogrulama
    def _validate(self):
        net = ipaddress.ip_network(self.net['cidr'], strict=False)
        self.prefixlen = net.prefixlen
        seen = {}
        for n in self.nodes:
            for k in ('name', 'vmid', 'ip'):
                if k not in n:
                    raise LabError('node tanimi eksik (%s): %s' % (k, n))
                key = (k, str(n[k]))
                if key in seen:
                    raise LabError('%s tekrarlaniyor: %s' % (k, n[k]))
                seen[key] = True
            if ipaddress.ip_address(n['ip']) not in net:
                raise LabError('%s ip %s, %s icinde degil' % (n['name'], n['ip'], net))
        if ('vmid', str(self.tpl['vmid'])) in seen:
            raise LabError('template vmid bir node ile cakisiyor: %s' % self.tpl['vmid'])
        ids = [n['server_id'] for n in self.dbs]
        if len(set(ids)) != len(ids):
            raise LabError('server_id degerleri benzersiz olmali')

    def select(self, names):
        if not names:
            return list(self.nodes)
        by = {n['name']: n for n in self.nodes}
        bad = [x for x in names if x not in by]
        if bad:
            raise LabError('bilinmeyen node: %s (tanimli: %s)' % (', '.join(bad), ', '.join(by)))
        return [n for n in self.nodes if n['name'] in names]

    # ------------------------------------------------------------------ ortam
    def common_env(self):
        my, cl = self.cfg['mysql'], self.cfg['cluster']
        return {
            'LAB_HOSTS': ','.join('%s=%s' % (n['ip'], n['name']) for n in self.nodes),
            'LAB_ALLOW_FROM': ','.join(self.net.get('allow_from') or [self.net['cidr']]),
            'TIMEZONE': self.cfg.get('timezone', 'UTC'),
            'MYSQL_REPO_RPM': my['repo_rpm'],
            'CLUSTER_NAME': cl['name'],
            'CLUSTER_ADMIN_USER': cl['admin_user'],
            'CLUSTER_ADMIN_PASSWORD': cl['admin_password'],
            'DB_NODES': ','.join(n['name'] for n in self.dbs),
        }

    def monitoring_env(self, is_db):
        return {
            'IS_DB_NODE': '1' if is_db else '0',
            'NODE_EXPORTER_ENABLED': self.ne_on,
            'NODE_EXPORTER_VERSION': self.nexp.get('version', ''),
            'NODE_EXPORTER_PORT': self.nexp.get('port', 9100),
            'MYSQLD_EXPORTER_ENABLED': self.me_on,
            'MYSQLD_EXPORTER_VERSION': self.mexp.get('version', ''),
            'MYSQLD_EXPORTER_PORT': self.mexp.get('port', 9104),
            'EXPORTER_USER': self.mexp.get('user', 'exporter'),
            'EXPORTER_PASSWORD': self.mexp.get('password', ''),
        }

    def node_env(self, n):
        env = self.common_env()
        my, cl = self.cfg['mysql'], self.cfg['cluster']
        if n['role'] == 'db':
            env.update({
                'NODE_NAME': n['name'],
                'SERVER_ID': n['server_id'],
                'MYSQL_ROOT_PASSWORD': my['root_password'],
                'INNODB_BUFFER_POOL_SIZE': my.get('innodb_buffer_pool_size', '512M'),
                'DATA_DISK': DATA_DISK_DEV if n.get('data_disk') else '',
            })
        else:
            env.update({
                'APP_DB': cl.get('app_db', ''),
                'APP_USER': cl.get('app_user', ''),
                'APP_PASSWORD': cl.get('app_password', ''),
                'GR_EXPEL_TIMEOUT': cl.get('expel_timeout', ''),
            })
            # cluster.py, mysqld_exporter aciksa exporter kullanicisini primary'de olusturur
            if self.me_on:
                env['EXPORTER_USER'] = self.mexp.get('user', 'exporter')
                env['EXPORTER_PASSWORD'] = self.mexp.get('password', '')
        return env

    def steps(self, n):
        env = self.node_env(n)
        is_db = n['role'] == 'db'
        mon = dict(env)
        mon.update(self.monitoring_env(is_db))
        tools = 'set -euo pipefail\n' + deploy('provision/bin/ic', '/usr/local/bin/ic', '0755')
        if is_db:
            return [('common', read_file('provision/common.sh'), env),
                    ('tools', tools, {}),
                    ('mysql', read_file('provision/mysql.sh'), env),
                    ('monitoring', read_file('provision/exporters.sh'), mon)]
        tools += deploy('provision/cluster.py', '/opt/mysql-lab/cluster.py', '0644')
        return [('common', read_file('provision/common.sh'), env),
                ('tools', tools, {}),
                ('router', read_file('provision/router.sh'), env),
                ('monitoring', read_file('provision/exporters.sh'), mon)]

    # ------------------------------------------------------------------ ssh
    def ensure_key(self):
        if not os.path.exists(KEY):
            os.makedirs(LABDIR, mode=0o700, exist_ok=True)
            run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 'mysql-lab', '-f', KEY])
            out('lab', 'ssh anahtari uretildi: ' + KEY)

    def ssh_base(self, n, tty=False):
        cmd = ['ssh', '-i', KEY,
               '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
               '-o', 'LogLevel=ERROR', '-o', 'ConnectTimeout=5', '-o', 'ServerAliveInterval=15']
        cmd += ['-t'] if tty else ['-o', 'BatchMode=yes']
        return cmd + ['%s@%s' % (self.user, n['ip'])]

    def wait_ready(self, n, timeout=900):
        name = n['name']
        start = time.time()
        out(name, 'ssh bekleniyor (%s)' % n['ip'])
        while True:
            p = run(self.ssh_base(n) + ['true'], check=False)
            if p.returncode == 0:
                break
            if time.time() - start > timeout:
                raise LabError('%s: %ds icinde ssh ile erisilemedi' % (name, timeout))
            time.sleep(5)
        out(name, 'cloud-init bitmesi bekleniyor')
        # 0: tamam, 2: tamamlandi ama uyari/hata var (yine devam edilir)
        p = run(self.ssh_base(n) + ['sudo cloud-init status --wait >/dev/null 2>&1; rc=$?; '
                                    '[ $rc -eq 0 ] || [ $rc -eq 2 ] || [ $rc -eq 127 ]'], check=False)
        if p.returncode != 0:
            out(name, 'uyari: cloud-init status hata dondu, devam ediliyor')

    def run_step(self, n, step, body, env):
        name = n['name']
        payload = '#!/usr/bin/env bash\nset -a\n'
        payload += ''.join('%s=%s\n' % (k, shlex.quote(sval(v))) for k, v in env.items())
        payload += 'set +a\n' + body
        remote = '/root/.mysql-lab/%s.sh' % step
        # Script once dosyaya yazilir, sonra stdin'siz calistirilir (stdin okuyan komutlar script'i yutmasin).
        # Dosyada sifreler var: root'a ait, 0600, calistiktan sonra silinir.
        p = subprocess.run(self.ssh_base(n) + ["sudo sh -c 'umask 077; mkdir -p /root/.mysql-lab && cat > %s'"
                                               % remote], input=payload, text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if p.returncode != 0:
            raise LabError('%s:%s script yuklenemedi: %s' % (name, step, p.stdout.strip()))
        rc = stream(self.ssh_base(n) + ['sudo bash %s; rc=$?; sudo rm -f %s; exit $rc' % (remote, remote)],
                    '%s:%s' % (name, step))
        if rc != 0:
            raise LabError('%s: "%s" adimi basarisiz (rc=%d)' % (name, step, rc))

    def provision_node(self, n, only=None):
        self.wait_ready(n)
        self.ensure_access(n)
        for step, body, env in self.steps(n):
            if only and step not in only:
                continue
            out(n['name'], '--- %s' % step)
            self.run_step(n, step, body, env)
        out(n['name'], 'provision tamam')

    def provision(self, sel, only=None):
        """db node'lari paralel, ardindan router (cluster.py db node'larinin hazir olmasini bekler)."""
        dbs = [n for n in sel if n['role'] == 'db']
        errors = []
        if dbs:
            with ThreadPoolExecutor(max_workers=len(dbs)) as ex:
                futs = {ex.submit(self.provision_node, n, only): n for n in dbs}
                for f, n in futs.items():
                    try:
                        f.result()
                    except Exception as e:  # noqa: BLE001
                        errors.append(str(e))
        if errors:
            raise LabError('\n'.join(errors))
        for n in sel:
            if n['role'] == 'router':
                self.provision_node(n, only)

    # ------------------------------------------------------------------ qm
    def vm_info(self, vmid):
        """(durum, config dict) ya da VM yoksa (None, None)."""
        p = run(['qm', 'config', vmid], check=False)
        if p.returncode != 0:
            return None, None
        conf = {}
        for line in p.stdout.splitlines():
            if ':' in line and not line.startswith(' '):
                k, v = line.split(':', 1)
                conf[k.strip()] = v.strip()
        st = run(['qm', 'status', vmid], check=False).stdout.strip()
        state = st.split(':', 1)[1].strip() if ':' in st else 'unknown'
        return state, conf

    def node_state(self, n):
        state, conf = self.vm_info(n['vmid'])
        if state is None:
            return None
        if conf.get('name') != n['name']:
            raise LabError('vmid %s zaten "%s" adli baska bir VM tarafindan kullaniliyor (beklenen: %s). '
                           'config.yaml\'da vmid degistirin.' % (n['vmid'], conf.get('name'), n['name']))
        return state

    def has_tag(self, conf):
        tags = re.split(r'[;, ]+', conf.get('tags', ''))
        return self.tag in tags

    def template_ready(self):
        state, conf = self.vm_info(self.tpl['vmid'])
        return state is not None and conf.get('template') == '1' and conf.get('name') == self.tpl['name']

    def sshkeys_file(self):
        keys = [open(KEY + '.pub', encoding='utf-8').read().strip()]
        keys += [k.strip() for k in (self.guest.get('extra_ssh_keys') or []) if k and k.strip()]
        fd, path = tempfile.mkstemp(prefix='mysql-lab-keys-', suffix='.pub')
        with os.fdopen(fd, 'w') as f:
            f.write('\n'.join(keys) + '\n')
        return path

    # ------------------------------------------------------------------ storage
    def storages(self):
        """pvesm status --content images -> {ad: (tip, durum)}"""
        p = run(['pvesm', 'status', '--content', 'images'], check=False)
        if p.returncode != 0:
            raise LabError('pvesm status calismadi: ' + (p.stderr + p.stdout).strip())
        res = {}
        for line in p.stdout.splitlines()[1:]:
            f = line.split()
            if len(f) >= 3:
                res[f[0]] = (f[1], f[2])
        return res

    def check_storage(self):
        """config'deki storage var mi, aktif mi, clone ayariyla uyumlu mu. Disk bicimini dondurur (qcow2 / None)."""
        if getattr(self, '_storage_checked', False):
            return self._storage_fmt
        name = str(self.px['storage'])
        st = self.storages()
        listing = '\n'.join('  %-20s %-10s %s' % (k, t, s) for k, (t, s) in sorted(st.items())) or '  (yok)'
        hint = ('\nconfig.yaml -> proxmox.storage degerini bunlardan biri yapin. '
                'Tip lvmthin/zfspool ise full_clone: false, dir ise full_clone: false (qcow2) ya da true, '
                'lvm ise full_clone: true.')
        if name not in st:
            raise LabError('storage "%s" yok ya da VM diski (images) tutamiyor. Kullanilabilir storage\'lar '
                           '(ad, tip, durum):\n%s%s' % (name, listing, hint))
        typ, status = st[name]
        if status != 'active':
            raise LabError('storage "%s" aktif degil (%s). Kullanilabilir storage\'lar:\n%s%s'
                           % (name, status, listing, hint))
        if typ == 'lvm' and self.px.get('full_clone', False) is not True:
            raise LabError('storage "%s" tipi lvm (thin degil) ve linked clone desteklemiyor. '
                           'config.yaml -> proxmox.full_clone: true yapin.' % name)
        self._storage_fmt = 'qcow2' if typ in FILE_STORAGE_TYPES else None
        self._storage_checked = True
        out('lab', 'storage: %s (%s%s)' % (name, typ, ', diskler qcow2' if self._storage_fmt else ''))
        return self._storage_fmt

    def destroy_vm(self, vmid, check=True):
        state, _ = self.vm_info(vmid)
        if state is None:
            return
        if state == 'running':
            run(['qm', 'stop', vmid], check=check)
        run(['qm', 'destroy', vmid, '--purge', '1', '--destroy-unreferenced-disks', '1'], check=check)

    # ------------------------------------------------------------------ erisim
    def guest_password(self):
        pw = sval(self.guest.get('password'))
        if any(c in pw for c in ':\n'):
            raise LabError('guest.password ":" ya da satir sonu iceremez')
        return pw

    def ensure_access(self, n):
        """guest.password ve guest.extra_ssh_keys'i calisan VM'e uygular (idempotent)."""
        name = n['name']
        keys = [k.strip() for k in (self.guest.get('extra_ssh_keys') or []) if k and k.strip()]
        pw = self.guest_password()
        if keys:
            p = subprocess.run(self.ssh_base(n) + [
                'umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; '
                'while IFS= read -r k; do [ -n "$k" ] || continue; '
                'grep -qxF -- "$k" ~/.ssh/authorized_keys || echo "$k" >> ~/.ssh/authorized_keys; done'],
                input='\n'.join(keys) + '\n', text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if p.returncode != 0:
                raise LabError('%s: ssh anahtarlari eklenemedi: %s' % (name, p.stdout.strip()))
        if pw:
            # sifre stdin'den gider, komut satirinda (ps) gorunmez
            p = subprocess.run(self.ssh_base(n) + ['sudo chpasswd'], input='%s:%s\n' % (self.user, pw),
                               text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if p.returncode != 0:
                raise LabError('%s: sifre ayarlanamadi: %s' % (name, p.stdout.strip()))
        if keys or pw:
            out(name, 'erisim: %s%s' % ('%d ek ssh anahtari' % len(keys) if keys else '',
                                         (', ' if keys else '') + ('%s sifresi' % self.user if pw else '')))

    def cmd_access(self, names):
        self.ensure_key()
        for n in self.select(names):
            if self.node_state(n) != 'running':
                out(n['name'], 'calismiyor, atlandi')
                continue
            self.wait_ready(n, timeout=120)
            self.ensure_access(n)

    def create_vm(self, n):
        name, vmid, storage = n['name'], n['vmid'], self.px['storage']
        fmt = self.check_storage()
        pw = self.guest_password()
        out(name, 'template %s -> vm %s klonlaniyor' % (self.tpl['vmid'], vmid))
        clone = ['qm', 'clone', self.tpl['vmid'], vmid, '--name', name]
        if self.px.get('full_clone', False):
            clone += ['--full', '1', '--storage', storage]
            if fmt:
                clone += ['--format', fmt]
        run(clone)
        try:
            self._configure_vm(n, storage, fmt, pw)
        except LabError:
            out(name, 'yapilandirma basarisiz, yarim VM siliniyor')
            self.destroy_vm(vmid, check=False)
            raise

    def _configure_vm(self, n, storage, fmt, pw):
        name, vmid = n['name'], n['vmid']
        keys = self.sshkeys_file()
        try:
            args = ['qm', 'set', vmid,
                    '--cores', n.get('cores', 2), '--memory', n.get('memory', 2048), '--balloon', '0',
                    '--cpu', 'host', '--tags', self.tag, '--onboot', '0',
                    '--ciuser', self.user, '--sshkeys', keys,
                    '--ipconfig0', 'ip=%s/%d,gw=%s' % (n['ip'], self.prefixlen, self.net['gateway']),
                    '--nameserver', ' '.join(self.net.get('nameservers') or [self.net['gateway']])]
            if pw:
                args += ['--cipassword', pw]  # konsol (xterm.js) girisi icin; ssh yine sadece anahtarla
            p = run(args + ['--ciupgrade', '0'], check=False)
            if p.returncode != 0:
                if 'ciupgrade' not in (p.stderr + p.stdout):
                    raise LabError('qm set basarisiz: ' + (p.stderr + p.stdout).strip())
                run(args)  # PVE < 8.1: ciupgrade secenegi yok
        finally:
            os.unlink(keys)

        if n.get('root_disk'):
            p = run(['qm', 'resize', vmid, 'scsi0', '%dG' % size_gb(n['root_disk'])], check=False)
            if p.returncode != 0:
                out(name, 'uyari: root disk buyutulemedi: ' + (p.stderr + p.stdout).strip())
        if n['role'] == 'db' and n.get('data_disk'):
            run(['qm', 'set', vmid, '--scsi1',
                 '%s:%d,iothread=1,discard=on,ssd=1%s' % (storage, size_gb(n['data_disk']),
                                                           ',format=' + fmt if fmt else '')])
            out(name, 'veri diski: scsi1 %dG -> /var/lib/mysql' % size_gb(n['data_disk']))

    # ------------------------------------------------------------------ komutlar
    def cmd_template(self, force=False):
        tid = self.tpl['vmid']
        fmt = self.check_storage()  # once storage: yanlissa hicbir seye dokunmadan dur
        state, conf = self.vm_info(tid)
        if state is not None:
            if conf.get('name') != self.tpl['name']:
                raise LabError('vmid %s baska bir VM (%s). config.yaml\'da template.vmid degistirin.'
                               % (tid, conf.get('name')))
            if conf.get('template') != '1':
                out('template', 'vm %s yarim kalmis (template\'e donusturulmemis), silinip yeniden olusturuluyor'
                    % tid)
                self.destroy_vm(tid)
            elif not force:
                out('template', '%s (%s) zaten var. Yeniden olusturmak icin --force' % (tid, self.tpl['name']))
                return
            else:
                out('template', 'eski template siliniyor (linked clone\'lar varsa silinemez)')
                self.destroy_vm(tid)

        img_dir = self.tpl.get('image_dir', '/var/lib/vz/template/mysql-lab')
        os.makedirs(img_dir, exist_ok=True)
        url = self.tpl['image_url']
        img = os.path.join(img_dir, os.path.basename(url))
        if force or not os.path.exists(img):
            out('template', 'imaj indiriliyor: ' + url)
            part = img + '.part'
            p = subprocess.run(['curl', '-fL', '--retry', '3', '-#', '-o', part, url])
            if p.returncode != 0:
                raise LabError('imaj indirilemedi')
            os.replace(part, img)
        self.verify_image(img)

        storage, bridge = self.px['storage'], self.px.get('bridge', 'vmbr1')
        out('template', 'vm %s olusturuluyor (%s)' % (tid, storage))
        run(['qm', 'create', tid, '--name', self.tpl['name'], '--ostype', 'l26',
             '--cpu', 'host', '--cores', '2', '--memory', '2048', '--balloon', '0',
             '--net0', 'virtio,bridge=%s' % bridge, '--scsihw', 'virtio-scsi-single',
             '--serial0', 'socket', '--vga', 'serial0', '--agent', 'enabled=1', '--tags', self.tag])
        try:
            run(['qm', 'set', tid, '--scsi0', '%s:0,import-from=%s,iothread=1,discard=on,ssd=1%s'
                 % (storage, img, ',format=' + fmt if fmt else '')])
            run(['qm', 'set', tid, '--ide2', '%s:cloudinit' % storage])
            run(['qm', 'set', tid, '--boot', 'order=scsi0'])
            run(['qm', 'template', tid])
        except LabError:
            out('template', 'olusturma basarisiz, yarim VM %s siliniyor' % tid)
            self.destroy_vm(tid, check=False)
            raise
        out('template', 'hazir: %s (%s)' % (tid, self.tpl['name']))

    def verify_image(self, img):
        url = self.tpl.get('checksum_url')
        if not url:
            out('template', 'uyari: checksum_url yok, imaj dogrulanmadi')
            return
        p = run(['curl', '-fsSL', '--retry', '3', url], check=False)
        if p.returncode != 0:
            raise LabError('checksum indirilemedi: ' + url)
        fname = os.path.basename(img)
        sums = {}
        for line in p.stdout.splitlines():
            m = re.match(r'^SHA256 \((.+)\) = ([0-9a-fA-F]{64})\s*$', line.strip())  # BSD bicimi
            if not m:
                m2 = re.match(r'^([0-9a-fA-F]{64})\s+\*?(\S+)\s*$', line.strip())    # GNU bicimi
                if m2:
                    sums[m2.group(2)] = m2.group(1).lower()
                continue
            sums[m.group(1)] = m.group(2).lower()
        want = sums.get(fname) or (list(sums.values())[0] if len(sums) == 1 else None)
        if not want:
            raise LabError('checksum dosyasinda %s icin SHA256 bulunamadi' % fname)
        got = run(['sha256sum', img]).stdout.split()[0].lower()
        if got != want:
            os.unlink(img)
            raise LabError('SHA256 tutmadi (%s), imaj silindi. Tekrar deneyin.' % fname)
        out('template', 'SHA256 dogrulandi')

    def cmd_up(self, names):
        if not self.template_ready():
            raise LabError('template %s yok. Once: ./lab.py template' % self.tpl['vmid'])
        self.ensure_key()
        sel = self.select(names)
        created = []
        for n in sel:
            if self.node_state(n) is None:
                self.create_vm(n)
                created.append(n)
        for n in sel:
            if self.node_state(n) != 'running':
                out(n['name'], 'baslatiliyor (vm %s)' % n['vmid'])
                run(['qm', 'start', n['vmid']])

        new_dbs = [n for n in created if n['role'] == 'db']
        try:
            self._provision_created(created, new_dbs)
        except LabError as e:
            raise LabError('%s\nVM\'ler olusturuldu ama provision yarim kaldi. Sorunu giderdikten sonra: '
                           './lab.py provision %s' % (e, ' '.join(n['name'] for n in created)))
        if not created:
            out('lab', 'yeni VM yok, provision calistirilmadi. Tum node\'lar kapanip acildiysa: '
                       './lab.py ssh %s ic reboot' % self.router['name'])
        self.write_scrape()

    def _provision_created(self, created, new_dbs):
        if self.router in created:
            self.provision(new_dbs + [self.router])
        elif new_dbs:
            self.provision(new_dbs)
            # Mevcut cluster'a yeni db node'u: router'daki cluster.py onu clone ile eklesin
            if self.node_state(self.router) == 'running':
                self.provision([self.router], only=['router'])
            else:
                out('lab', 'router calismiyor; yeni node cluster\'a eklenmedi. Sonra: '
                           './lab.py provision %s --only router' % self.router['name'])

    def cmd_provision(self, names, only):
        self.ensure_key()
        sel = self.select(names)
        for n in sel:
            st = self.node_state(n)
            if st != 'running':
                raise LabError('%s calismiyor (%s). Once: ./lab.py up %s' % (n['name'], st or 'yok', n['name']))
        self.provision(sel, only)
        self.write_scrape()

    def cmd_status(self):
        print('%-10s %-6s %-7s %-15s %s' % ('NODE', 'VMID', 'ROL', 'IP', 'DURUM'))
        rstate = None
        for n in self.nodes:
            st = self.node_state(n) or 'yok'
            if n is self.router:
                rstate = st
            print('%-10s %-6s %-7s %-15s %s' % (n['name'], n['vmid'], n['role'], n['ip'], st))
        if rstate == 'running' and os.path.exists(KEY):
            print()
            stream(self.ssh_base(self.router) + ['ic status'], self.router['name'])

    def cmd_ssh(self, name, command):
        n = self.select([name])[0]
        if command:
            os.execvp('ssh', self.ssh_base(n) + [' '.join(command)])
        os.execvp('ssh', self.ssh_base(n, tty=True))

    def cmd_power(self, action, names):
        for n in self.select(names):
            st = self.node_state(n)
            if st is None:
                out(n['name'], 'VM yok')
                continue
            if action == 'start':
                if st != 'running':
                    run(['qm', 'start', n['vmid']])
                out(n['name'], 'calisiyor')
            elif action == 'shutdown':
                if st == 'running':
                    run(['qm', 'shutdown', n['vmid'], '--timeout', '180'])
                out(n['name'], 'kapatildi (duzgun)')
            elif action == 'stop':
                if st == 'running':
                    run(['qm', 'stop', n['vmid']])
                out(n['name'], 'durduruldu (fisi cekildi)')

    def cmd_link(self, updown, names):
        for n in self.select(names):
            state, conf = self.vm_info(n['vmid'])
            if state is None:
                out(n['name'], 'VM yok')
                continue
            parts = [p for p in conf['net0'].split(',') if p and not p.startswith('link_down=')]
            if updown == 'down':
                parts.append('link_down=1')
            run(['qm', 'set', n['vmid'], '--net0', ','.join(parts)])
            out(n['name'], 'ag baglantisi ' + ('KESILDI' if updown == 'down' else 'geri takildi'))

    def cmd_destroy(self, names, yes):
        targets = []
        for n in self.select(names):
            state, conf = self.vm_info(n['vmid'])
            if state is None:
                continue
            if conf.get('name') != n['name'] or not self.has_tag(conf):
                out(n['name'], 'vm %s lab VM\'i degil (ad/etiket tutmuyor), atlandi' % n['vmid'])
                continue
            targets.append(n)
        if not targets:
            out('lab', 'silinecek VM yok')
            return
        print('Silinecek: ' + ', '.join('%s (vm %s)' % (n['name'], n['vmid']) for n in targets))
        if not yes:
            if input('Diskleriyle birlikte silinsin mi? [yes/N] ').strip() != 'yes':
                print('vazgecildi')
                return
        for n in targets:
            self.destroy_vm(n['vmid'])
            out(n['name'], 'silindi')

    def write_scrape(self):
        import yaml
        jobs = []
        interval = str(self.mon.get('scrape_interval', '15s'))
        cname = str(self.cfg['cluster']['name'])
        if self.ne_on:
            port = self.nexp.get('port', 9100)
            jobs.append({'job_name': 'mysql-lab-node', 'scrape_interval': interval, 'static_configs': [
                {'targets': ['%s:%s' % (n['ip'], port)],
                 'labels': {'node': n['name'], 'role': n['role'], 'cluster': cname}} for n in self.nodes]})
        if self.me_on:
            port = self.mexp.get('port', 9104)
            jobs.append({'job_name': 'mysql-lab-mysqld', 'scrape_interval': interval, 'static_configs': [
                {'targets': ['%s:%s' % (n['ip'], port)],
                 'labels': {'node': n['name'], 'cluster': cname}} for n in self.dbs]})
        body = ('# lab.py tarafindan uretildi - elle degistirmeyin (kaynak: config.yaml)\n'
                '# prometheus.yml icindeki scrape_configs altina ekleyin.\n'
                + yaml.safe_dump({'scrape_configs': jobs}, sort_keys=False, default_flow_style=False))
        os.makedirs(GENDIR, exist_ok=True)
        path = os.path.join(GENDIR, 'prometheus-scrape.yml')
        old = open(path, encoding='utf-8').read() if os.path.exists(path) else None
        if old != body:
            with open(path, 'w', encoding='utf-8') as f:
                f.write(body)
        return path


def main():
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # ./lab.py status | head
    ap = argparse.ArgumentParser(description='MySQL InnoDB Cluster lab - Proxmox VE')
    sub = ap.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('template', help='Rocky 9 cloud-init template\'i olustur (bir kez)')
    p.add_argument('--force', action='store_true', help='imaji yeniden indir, template\'i yeniden olustur')
    p = sub.add_parser('up', help='eksik VM\'leri olustur + provision; kapali olanlari baslat')
    p.add_argument('nodes', nargs='*')
    p = sub.add_parser('provision', help='provision adimlarini tekrar calistir')
    p.add_argument('nodes', nargs='*')
    p.add_argument('--only', help='virgulle adimlar: ' + ','.join(ALL_STEPS))
    sub.add_parser('status', help='VM durumlari + ic status')
    p = sub.add_parser('ssh', help='node\'a ssh (komut verilirse calistirir)')
    p.add_argument('node')
    p.add_argument('command', nargs=argparse.REMAINDER)
    for a, h in (('start', 'VM\'leri baslat'), ('shutdown', 'duzgun kapat (ACPI)'),
                 ('stop', 'aninda kapat - crash testi')):
        p = sub.add_parser(a, help=h)
        p.add_argument('nodes', nargs='*')
    p = sub.add_parser('link', help='ag kartini kopar/geri tak - network partition testi')
    p.add_argument('state', choices=['down', 'up'])
    p.add_argument('nodes', nargs='+')
    p = sub.add_parser('destroy', help='lab VM\'lerini diskleriyle sil')
    p.add_argument('nodes', nargs='*')
    p.add_argument('--yes', action='store_true')
    p = sub.add_parser('access', help='guest.password ve extra_ssh_keys\'i calisan VM\'lere uygula')
    p.add_argument('nodes', nargs='*')
    sub.add_parser('scrape', help='.generated/prometheus-scrape.yml uret')
    a = ap.parse_args()

    try:
        lab = Lab(load_cfg())
        if a.cmd == 'scrape':
            print(lab.write_scrape())
            return
        if a.cmd != 'ssh':
            if shutil.which('qm') is None:
                die('qm bulunamadi. lab.py Proxmox host\'unda calismali.')
            if os.geteuid() != 0:
                die('root olarak calistirin.')
        if a.cmd == 'template':
            lab.cmd_template(a.force)
        elif a.cmd == 'up':
            lab.cmd_up(a.nodes)
        elif a.cmd == 'provision':
            only = None
            if a.only:
                only = [s.strip() for s in a.only.split(',') if s.strip()]
                bad = [s for s in only if s not in ALL_STEPS]
                if bad:
                    die('bilinmeyen adim: %s (gecerli: %s)' % (', '.join(bad), ', '.join(ALL_STEPS)))
            lab.cmd_provision(a.nodes, only)
        elif a.cmd == 'status':
            lab.cmd_status()
        elif a.cmd == 'ssh':
            lab.cmd_ssh(a.node, a.command)
        elif a.cmd in ('start', 'shutdown', 'stop'):
            lab.cmd_power(a.cmd, a.nodes)
        elif a.cmd == 'link':
            lab.cmd_link(a.state, a.nodes)
        elif a.cmd == 'destroy':
            lab.cmd_destroy(a.nodes, a.yes)
        elif a.cmd == 'access':
            lab.cmd_access(a.nodes)
    except LabError as e:
        die(str(e))
    except KeyboardInterrupt:
        die('kesildi')


if __name__ == '__main__':
    main()
