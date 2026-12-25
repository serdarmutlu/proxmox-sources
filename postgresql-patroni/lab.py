#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""PostgreSQL + Patroni HA lab (etcd DCS, HAProxy + keepalived VIP) - Proxmox VE orkestratoru.

Proxmox host'unda root olarak calisir:
  template   Rocky 9 GenericCloud imajindan cloud-init template'i (bir kez; primary/standby lab'iyla ortak)
  up         eksik VM'leri template'ten klonlar, baslatir, provision eder
  provision  provision adimlarini tekrar calistirir (idempotent)
  status / psql / ssh / patronictl / etcdctl / start / shutdown / stop / link / destroy / access / scrape

Provision sirasi (adim adim, tum node'lar uzerinde):
  common -> etcd (+ quorum kontrolu) -> patroni (liste sirasiyla) -> cluster (liderde) -> haproxy -> node_exporter
Tum ayarlar config.yaml'da.
"""
import argparse
import ipaddress
import json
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
import urllib.request

ROOT = os.path.dirname(os.path.abspath(__file__))
LABDIR = os.path.join(ROOT, '.lab')
KEY = os.path.join(LABDIR, 'id_ed25519')
GENDIR = os.path.join(ROOT, '.generated')
DATA_DISK_DEV = '/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1'
FILE_STORAGE_TYPES = ('dir', 'nfs', 'cifs', 'glusterfs')
ROLES = ('patroni', 'etcd', 'haproxy')
ALL_STEPS = ['common', 'etcd', 'patroni', 'cluster', 'haproxy', 'node_exporter']
PATRONI_CFG = '/etc/patroni/patroni.yml'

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
    if isinstance(v, bool):
        return 'true' if v else 'false'
    return '' if v is None else str(v)


def size_gb(v):
    m = re.fullmatch(r'\s*(\d+)\s*([gG])?\s*', str(v))
    if not m:
        raise LabError('disk boyutu anlasilamadi: %r (ornek: 20G)' % v)
    return int(m.group(1))


def run(cmd, check=True, capture=True, input_text=None):
    cmd = [str(c) for c in cmd]
    p = subprocess.run(cmd, text=True, input=input_text,
                       stdout=subprocess.PIPE if capture else None,
                       stderr=subprocess.PIPE if capture else None)
    if check and p.returncode != 0:
        raise LabError('%s -> rc=%d\n%s' % (' '.join(shlex.quote(c) for c in cmd), p.returncode,
                                            ((p.stderr or '') + (p.stdout or '')).strip()))
    return p


def stream(cmd, prefix, stdin_text=None):
    p = subprocess.Popen([str(c) for c in cmd], text=True, bufsize=1,
                         stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if stdin_text is not None:
        p.stdin.write(stdin_text)
        p.stdin.close()
    for line in p.stdout:
        out(prefix, line.rstrip('\n'))
    return p.wait()


def http_get(url, timeout=2):
    """(status, body) ya da erisilemezse (None, '')."""
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, r.read().decode('utf-8', 'replace')
    except urllib.error.HTTPError as e:
        return e.code, ''
    except Exception:
        return None, ''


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


class Lab:
    def __init__(self, cfg):
        self.cfg = cfg
        self.px = cfg['proxmox']
        self.tpl = self.px['template']
        self.net = cfg['network']
        self.guest = cfg.get('guest') or {}
        self.tag = cfg.get('tag', 'pg-patroni-lab')
        self.user = self.guest.get('user', 'rocky')
        self.scope = str(cfg.get('cluster_name', 'pgha'))
        self.pg = cfg['postgres']
        self.pt = cfg['patroni']
        self.etcd = cfg.get('etcd') or {}
        self.hap = cfg.get('haproxy') or {}
        mon = cfg.get('monitoring') or {}
        self.mon = mon
        self.nexp = mon.get('node_exporter') or {}
        self.ne_on = self.nexp.get('enabled', False) is True
        self.pg_port = int(self.pg.get('port', 5432))
        self.rest_port = int(self.pt.get('rest_port', 8008))
        self.etcd_cport = int(self.etcd.get('client_port', 2379))
        self.etcd_pport = int(self.etcd.get('peer_port', 2380))
        self.pgbin = '/usr/pgsql-%s/bin' % self.pg['version']

        defaults = cfg['nodes'].get('defaults') or {}
        self.nodes = []
        for n in cfg['nodes']['list']:
            d = dict(defaults)
            d.update(n)
            d['roles'] = [str(r) for r in (d.get('roles') or [])]
            self.nodes.append(d)
        self._validate()

    def by_role(self, role, nodes=None):
        return [n for n in (self.nodes if nodes is None else nodes) if role in n['roles']]

    @property
    def patroni_nodes(self):
        return self.by_role('patroni')

    @property
    def etcd_nodes(self):
        return self.by_role('etcd')

    @property
    def haproxy_nodes(self):
        return self.by_role('haproxy')

    # ------------------------------------------------------------------ dogrulama
    def _validate(self):
        net = ipaddress.ip_network(self.net['cidr'], strict=False)
        self.netobj = net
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
            if not re.fullmatch(r'[a-z0-9][a-z0-9-]*', str(n['name'])):
                raise LabError('node adi sadece kucuk harf, rakam ve - icerebilir: %s' % n['name'])
            if ipaddress.ip_address(n['ip']) not in net:
                raise LabError('%s ip %s, %s icinde degil' % (n['name'], n['ip'], net))
            bad = [r for r in n['roles'] if r not in ROLES]
            if not n['roles'] or bad:
                raise LabError('%s: roles %s olmali (gecersiz: %s)' % (n['name'], '/'.join(ROLES), bad or 'bos'))
        if ('vmid', str(self.tpl['vmid'])) in seen:
            raise LabError('template vmid bir node ile cakisiyor: %s' % self.tpl['vmid'])
        if len(self.patroni_nodes) < 2:
            raise LabError('en az 2 patroni node\'u gerekli')
        ne = len(self.etcd_nodes)
        if ne < 1:
            raise LabError('en az 1 etcd node\'u gerekli')
        if ne % 2 == 0:
            print('UYARI: %d etcd uyesi var. Cift sayi ek dayaniklilik getirmez; 3 ya da 5 onerilir.' % ne,
                  file=sys.stderr)
        vip = self.hap.get('vip')
        if vip:
            if not self.haproxy_nodes:
                raise LabError('haproxy.vip tanimli ama haproxy rolunde node yok')
            if ipaddress.ip_address(vip) not in net:
                raise LabError('haproxy.vip %s, %s icinde degil' % (vip, net))
            if ('ip', str(vip)) in seen:
                raise LabError('haproxy.vip bir node IP\'siyle ayni: %s' % vip)
            if len(str(self.hap.get('vrrp_password', ''))) > 8:
                raise LabError('haproxy.vrrp_password en fazla 8 karakter olabilir (VRRP PASS siniri)')

    def select(self, names):
        if not names:
            return list(self.nodes)
        by = {n['name']: n for n in self.nodes}
        bad = [x for x in names if x not in by]
        if bad:
            raise LabError('bilinmeyen node: %s (tanimli: %s)' % (', '.join(bad), ', '.join(by)))
        return [n for n in self.nodes if n['name'] in names]

    def data_mount(self, n):
        if not n.get('data_disk'):
            return ''
        if 'patroni' in n['roles']:
            return '/var/lib/pgsql/%s' % self.pg['version']
        if 'etcd' in n['roles']:
            return '/var/lib/etcd'
        return ''  # sadece haproxy: veri diski gerekmez

    # ------------------------------------------------------------------ uretilen ayarlar
    def etcd_endpoints(self):
        return ','.join('http://%s:%d' % (n['ip'], self.etcd_cport) for n in self.etcd_nodes)

    def patroni_yml(self, n):
        import yaml
        cidr = self.net['cidr']
        allow = list(self.net.get('allow_from') or [cidr])
        ru, rwu = self.pt['replication_user'], self.pt['rewind_user']
        hba = [
            'local   all             all                                     peer',
            'host    all             all             127.0.0.1/32            scram-sha-256',
            'host    replication     %-15s 127.0.0.1/32            scram-sha-256' % ru,
            'host    replication     %-15s %-23s scram-sha-256' % (ru, cidr),
            'host    postgres        %-15s %-23s scram-sha-256' % (rwu, cidr),
        ]
        # HAProxy TCP modunda calisir: istemci baglantilari haproxy node'larinin IP'sinden gelir
        hba += ['host    all             all             %-23s scram-sha-256' % ('%s/32' % h['ip'])
                for h in self.haproxy_nodes]
        hba += ['host    all             all             %-23s scram-sha-256' % a for a in allow]

        params = {'wal_level': 'replica', 'hot_standby': 'on', 'wal_log_hints': 'on'}
        params.update(self.pt.get('parameters') or {})
        doc = {
            'scope': self.scope,
            'namespace': '/service/',
            'name': n['name'],
            'restapi': {
                'listen': '0.0.0.0:%d' % self.rest_port,
                'connect_address': '%s:%d' % (n['ip'], self.rest_port),
                'authentication': {'username': self.pt['rest_user'], 'password': self.pt['rest_password']},
            },
            'etcd3': {'hosts': ['%s:%d' % (e['ip'], self.etcd_cport) for e in self.etcd_nodes]},
            'bootstrap': {
                'dcs': dict(self.dcs_settings(), postgresql={
                    'use_pg_rewind': True, 'use_slots': True, 'parameters': params}),
                'initdb': [{'encoding': 'UTF8'}, {'locale': 'C.UTF-8'}, 'data-checksums'],
            },
            'postgresql': {
                'listen': '0.0.0.0:%d' % self.pg_port,
                'connect_address': '%s:%d' % (n['ip'], self.pg_port),
                'data_dir': '/var/lib/pgsql/%s/data' % self.pg['version'],
                'bin_dir': self.pgbin,
                'pgpass': '/var/lib/pgsql/.pgpass_patroni',
                'use_unix_socket': True,
                'authentication': {
                    'superuser': {'username': 'postgres', 'password': str(self.pg['password'])},
                    'replication': {'username': ru, 'password': str(self.pt['replication_password'])},
                    'rewind': {'username': rwu, 'password': str(self.pt['rewind_password'])},
                },
                'parameters': {'unix_socket_directories': '/run/postgresql,/tmp'},
                'pg_hba': hba,
                'basebackup': [{'checkpoint': 'fast'}],
            },
            'tags': {'noloadbalance': False, 'clonefrom': False, 'nosync': False},
        }
        return ('# pg-patroni-lab (lab.py) tarafindan config.yaml\'dan uretildi - elle degistirmeyin\n'
                + yaml.safe_dump(doc, sort_keys=False, default_flow_style=False, width=200))

    def dcs_settings(self):
        p = self.pt
        return {
            'ttl': int(p.get('ttl', 30)),
            'loop_wait': int(p.get('loop_wait', 10)),
            'retry_timeout': int(p.get('retry_timeout', 10)),
            'maximum_lag_on_failover': int(p.get('maximum_lag_on_failover', 1048576)),
            'synchronous_mode': p.get('synchronous_mode', False) is True,
            'synchronous_mode_strict': p.get('synchronous_mode_strict', False) is True,
        }

    def node_env(self, n):
        app = self.cfg.get('app') or {}
        exts = self.cfg.get('extensions') or {}
        hap_ips = [h['ip'] for h in self.haproxy_nodes]
        env = {
            'HOSTS': ','.join('%s=%s' % (x['name'], x['ip']) for x in self.nodes)
                     + (',%s-vip=%s' % (self.scope, self.hap['vip']) if self.hap.get('vip') else ''),
            'SUBNET': self.net['cidr'],
            'ALLOW_FROM': ','.join(self.net.get('allow_from') or [self.net['cidr']]),
            'TIMEZONE': self.cfg.get('timezone', ''),
            'NODE_NAME': n['name'],
            'NODE_IP': n['ip'],
            'SCOPE': self.scope,
            'PG_VERSION': self.pg['version'],
            'PG_PORT': self.pg_port,
            'PG_PASSWORD': self.pg['password'],
            'APP_DB': app.get('db', ''),
            'APP_USER': app.get('user', ''),
            'APP_PASSWORD': app.get('password', ''),
            'REST_PORT': self.rest_port,
            'SYSTEM_STATS': exts.get('system_stats', False) is True,
            'DATA_DISK': DATA_DISK_DEV if self.data_mount(n) else '',
            'DATA_MOUNT': self.data_mount(n),
            'NODE_EXPORTER_ENABLED': self.ne_on,
            'NODE_EXPORTER_VERSION': self.nexp.get('version', ''),
            'NODE_EXPORTER_PORT': self.nexp.get('port', 9100),
        }
        if 'etcd' in n['roles']:
            env.update({
                'ETCD_VERSION': self.etcd['version'],
                'ETCD_INITIAL_CLUSTER': ','.join('%s=http://%s:%d' % (e['name'], e['ip'], self.etcd_pport)
                                                 for e in self.etcd_nodes),
                'ETCD_STATE': 'new',
                'ETCD_TOKEN': '%s-etcd' % self.scope,
                'ETCD_CLIENT_PORT': self.etcd_cport,
                'ETCD_PEER_PORT': self.etcd_pport,
                'ETCD_ENDPOINTS': self.etcd_endpoints(),
            })
        if 'patroni' in n['roles']:
            env.update({'LAB_PATRONI_VERSION': self.pt['version'], 'LAB_PATRONI_YML': self.patroni_yml(n)})
        if 'haproxy' in n['roles']:
            idx = self.haproxy_nodes.index(n)
            env.update({
                'PATRONI_HOSTS': ','.join('%s=%s' % (p['name'], p['ip']) for p in self.patroni_nodes),
                'HAPROXY_RW_PORT': self.hap.get('rw_port', 5000),
                'HAPROXY_RO_PORT': self.hap.get('ro_port', 5001),
                'HAPROXY_STATS_PORT': self.hap.get('stats_port', 7000),
                'HAPROXY_IPS': ','.join(hap_ips),
                'VIP': self.hap.get('vip') or '',
                'VIP_PREFIX': self.prefixlen,
                'VRRP_ROUTER_ID': self.hap.get('vrrp_router_id', 51),
                'VRRP_PASSWORD': self.hap.get('vrrp_password', 'vrrp123'),
                'VRRP_PRIORITY': max(1, 110 - 10 * idx),
            })
        return env

    def cluster_env(self, n):
        env = self.node_env(n)
        env['LAB_DCS_SET'] = '\n'.join('%s=%s' % (k, sval(v)) for k, v in self.dcs_settings().items())
        env['LAB_DCS_PG'] = '\n'.join('%s=%s' % (k, sval(v)) for k, v in (self.pt.get('parameters') or {}).items())
        return env

    # ------------------------------------------------------------------ ssh
    def ensure_key(self):
        if not os.path.exists(KEY):
            os.makedirs(LABDIR, mode=0o700, exist_ok=True)
            run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 'pg-patroni-lab', '-f', KEY])
            out('lab', 'ssh anahtari uretildi: ' + KEY)

    def ssh_base(self, n, tty=False):
        cmd = ['ssh', '-i', KEY,
               '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
               '-o', 'LogLevel=ERROR', '-o', 'ConnectTimeout=5', '-o', 'ServerAliveInterval=15']
        cmd += ['-t'] if tty else ['-o', 'BatchMode=yes']
        return cmd + ['%s@%s' % (self.user, n['ip'])]

    def ssh_ok(self, n, command):
        return run(self.ssh_base(n) + [command], check=False).returncode == 0

    def wait_ready(self, n, timeout=900):
        name = n['name']
        start = time.time()
        out(name, 'ssh bekleniyor (%s)' % n['ip'])
        while True:
            if self.ssh_ok(n, 'true'):
                break
            if time.time() - start > timeout:
                raise LabError('%s: %ds icinde ssh ile erisilemedi' % (name, timeout))
            time.sleep(5)
        p = run(self.ssh_base(n) + ['sudo cloud-init status --wait >/dev/null 2>&1; rc=$?; '
                                    '[ $rc -eq 0 ] || [ $rc -eq 2 ] || [ $rc -eq 127 ]'], check=False)
        if p.returncode != 0:
            out(name, 'uyari: cloud-init status hata dondu, devam ediliyor')

    def run_step(self, n, step, env):
        name = n['name']
        body = read_file('provision/%s.sh' % step)
        payload = '#!/usr/bin/env bash\nset -a\n'
        payload += ''.join('%s=%s\n' % (k, shlex.quote(sval(v))) for k, v in env.items())
        payload += 'set +a\n' + read_file('provision/lib.sh') + '\n' + body
        remote = '/root/.pg-lab/%s.sh' % step
        p = subprocess.run(self.ssh_base(n) + ["sudo sh -c 'umask 077; mkdir -p /root/.pg-lab && cat > %s'"
                                               % remote], input=payload, text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if p.returncode != 0:
            raise LabError('%s:%s script yuklenemedi: %s' % (name, step, p.stdout.strip()))
        out(name, '--- %s' % step)
        rc = stream(self.ssh_base(n) + ['sudo bash %s; rc=$?; sudo rm -f %s; exit $rc' % (remote, remote)],
                    '%s:%s' % (name, step))
        if rc != 0:
            raise LabError('%s: "%s" adimi basarisiz (rc=%d)' % (name, step, rc))

    # ------------------------------------------------------------------ etcd
    def etcdctl(self, n, args):
        return '/usr/local/bin/etcdctl --endpoints=%s %s' % (self.etcd_endpoints(), args)

    def etcd_has_data(self, n):
        return self.ssh_ok(n, 'sudo test -d /var/lib/etcd/member')

    def etcd_phase(self, sel):
        targets = self.by_role('etcd', sel)
        if not targets:
            return
        running = [e for e in self.etcd_nodes if self.node_state(e) == 'running']
        has_data = {e['name']: self.etcd_has_data(e) for e in running}
        existing = [e for e in running if has_data.get(e['name'])]
        if not existing and len(targets) != len(self.etcd_nodes):
            raise LabError('etcd cluster\'i ilk kez kuruluyor: tum etcd node\'lari (%s) ayni calistirmada '
                           'provision edilmeli. ./lab.py up (ya da provision) node vermeden calistirin.'
                           % ', '.join(e['name'] for e in self.etcd_nodes))
        for n in targets:
            env = self.node_env(n)
            if existing and not has_data.get(n['name']):
                peers = [e for e in existing if e['name'] != n['name']]
                env['ETCD_STATE'] = self.etcd_join(n, peers)
            self.run_step(n, 'etcd', env)
        self.wait_etcd(targets[0])

    def etcd_join(self, n, peers):
        """Bos data-dir'li node'u calisan cluster'a uye olarak ekler (eski kaydi varsa siler). 'existing' doner."""
        peer = peers[0]
        purl = 'http://%s:%d' % (n['ip'], self.etcd_pport)
        p = run(self.ssh_base(peer) + [self.etcdctl(peer, 'member list -w json')], check=False)
        if p.returncode != 0:
            raise LabError('%s: etcd member list alinamadi (%s). etcd cluster saglikli mi? ./lab.py etcdctl '
                           'endpoint health --cluster' % (n['name'], (p.stderr + p.stdout).strip()))
        members = json.loads(p.stdout).get('members', [])
        mine = [m for m in members if purl in (m.get('peerURLs') or []) or m.get('name') == n['name']]
        for m in mine:
            if not m.get('name') and purl in (m.get('peerURLs') or []):
                out(n['name'], 'etcd: uye kaydi zaten eklenmis (baslamamis), tekrar eklenmiyor')
                return 'existing'
        for m in mine:
            mid = '%x' % int(m['ID'])
            out(n['name'], 'etcd: eski uye kaydi siliniyor (%s)' % mid)
            run(self.ssh_base(peer) + [self.etcdctl(peer, 'member remove %s' % mid)])
        out(n['name'], 'etcd: cluster\'a yeni uye olarak ekleniyor (%s)' % purl)
        run(self.ssh_base(peer) + [self.etcdctl(peer, 'member add %s --peer-urls=%s' % (n['name'], purl))])
        return 'existing'

    def wait_etcd(self, n, timeout=240):
        out('etcd', 'quorum bekleniyor')
        start = time.time()
        while True:
            p = run(self.ssh_base(n) + [self.etcdctl(n, 'endpoint health --cluster -w table')], check=False)
            if p.returncode == 0:
                for line in p.stdout.rstrip().splitlines():
                    out('etcd', line)
                return
            if time.time() - start > timeout:
                raise LabError('etcd %ds icinde saglikli olmadi:\n%s\nKontrol: ./lab.py ssh %s sudo journalctl -u etcd'
                               % (timeout, (p.stdout + p.stderr).strip(), n['name']))
            time.sleep(5)

    # ------------------------------------------------------------------ patroni
    def leader(self):
        for n in self.patroni_nodes:
            code, _ = http_get('http://%s:%d/primary' % (n['ip'], self.rest_port))
            if code == 200:
                return n
        # Proxmox host'u REST portuna dogrudan erisemiyorsa (farkli ag/firewall) node icinden sor
        for n in self.patroni_nodes:
            if self.node_state(n) == 'running' and self.ssh_ok(
                    n, 'curl -fs -o /dev/null http://127.0.0.1:%d/primary' % self.rest_port):
                return n
        return None

    def first_running(self, nodes):
        for n in nodes:
            if self.node_state(n) == 'running' and self.ssh_ok(n, 'true'):
                return n
        return None

    def patronictl_cmd(self, args):
        return 'cd /tmp && sudo -u postgres /usr/local/bin/patronictl -c %s %s' % (
            PATRONI_CFG, ' '.join(shlex.quote(a) for a in args))

    # ------------------------------------------------------------------ provision
    def provision(self, sel, only=None):
        def want(s):
            return not only or s in only
        for n in sel:
            self.wait_ready(n)
            self.ensure_access(n)
        if want('common'):
            for n in sel:
                self.run_step(n, 'common', self.node_env(n))
        if want('etcd'):
            self.etcd_phase(sel)
        pat = self.by_role('patroni', sel)
        if want('patroni'):
            # liste sirasi: ilk node bootstrap eder, digerleri liderden basebackup alir
            for n in pat:
                self.run_step(n, 'patroni', self.node_env(n))
        if want('cluster') and (pat or (only and 'cluster' in only)):
            ld = self.leader()
            if ld is None:
                raise LabError('Patroni lideri bulunamadi. ./lab.py status / ./lab.py patronictl list')
            self.run_step(ld, 'cluster', self.cluster_env(ld))
        if want('haproxy'):
            for n in self.by_role('haproxy', sel):
                self.run_step(n, 'haproxy', self.node_env(n))
        if want('node_exporter'):
            for n in sel:
                self.run_step(n, 'node_exporter', self.node_env(n))
        for n in sel:
            out(n['name'], 'provision tamam')

    # ------------------------------------------------------------------ qm
    def vm_info(self, vmid):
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
        return self.tag in re.split(r'[;, ]+', conf.get('tags', ''))

    def template_ready(self):
        state, conf = self.vm_info(self.tpl['vmid'])
        return state is not None and conf.get('template') == '1' and conf.get('name') == self.tpl['name']

    def sshkeys_file(self):
        keys = [open(KEY + '.pub', encoding='utf-8').read().strip()]
        keys += [k.strip() for k in (self.guest.get('extra_ssh_keys') or []) if k and k.strip()]
        fd, path = tempfile.mkstemp(prefix='pg-patroni-lab-keys-', suffix='.pub')
        with os.fdopen(fd, 'w') as f:
            f.write('\n'.join(keys) + '\n')
        return path

    def storages(self):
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
            p = subprocess.run(self.ssh_base(n) + ['sudo chpasswd'], input='%s:%s\n' % (self.user, pw),
                               text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if p.returncode != 0:
                raise LabError('%s: sifre ayarlanamadi: %s' % (name, p.stdout.strip()))

    def cmd_access(self, names):
        self.ensure_key()
        for n in self.select(names):
            if self.node_state(n) != 'running':
                out(n['name'], 'calismiyor, atlandi')
                continue
            self.wait_ready(n, timeout=120)
            self.ensure_access(n)
            out(n['name'], 'erisim ayarlari uygulandi')

    def create_vm(self, n):
        name, vmid, storage = n['name'], n['vmid'], self.px['storage']
        fmt = self.check_storage()
        pw = self.guest_password()
        out(name, 'template %s -> vm %s klonlaniyor (%s)' % (self.tpl['vmid'], vmid, '+'.join(n['roles'])))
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
                args += ['--cipassword', pw]
            p = run(args + ['--ciupgrade', '0'], check=False)
            if p.returncode != 0:
                if 'ciupgrade' not in (p.stderr + p.stdout):
                    raise LabError('qm set basarisiz: ' + (p.stderr + p.stdout).strip())
                run(args)  # PVE < 8.1
        finally:
            os.unlink(keys)

        if n.get('root_disk'):
            p = run(['qm', 'resize', vmid, 'scsi0', '%dG' % size_gb(n['root_disk'])], check=False)
            if p.returncode != 0:
                out(name, 'uyari: root disk buyutulemedi: ' + (p.stderr + p.stdout).strip())
        mnt = self.data_mount(n)
        if mnt:
            run(['qm', 'set', vmid, '--scsi1',
                 '%s:%d,iothread=1,discard=on,ssd=1%s' % (storage, size_gb(n['data_disk']),
                                                           ',format=' + fmt if fmt else '')])
            out(name, 'veri diski: scsi1 %dG -> %s' % (size_gb(n['data_disk']), mnt))

    # ------------------------------------------------------------------ komutlar
    def cmd_template(self, force=False):
        tid = self.tpl['vmid']
        fmt = self.check_storage()
        state, conf = self.vm_info(tid)
        if state is not None:
            if conf.get('name') != self.tpl['name']:
                raise LabError('vmid %s baska bir VM (%s). config.yaml\'da template.vmid degistirin.'
                               % (tid, conf.get('name')))
            if conf.get('template') != '1':
                out('template', 'vm %s yarim kalmis, silinip yeniden olusturuluyor' % tid)
                self.destroy_vm(tid)
            elif not force:
                out('template', '%s (%s) zaten var. Yeniden olusturmak icin --force' % (tid, self.tpl['name']))
                return
            else:
                out('template', 'eski template siliniyor (linked clone\'lar varsa silinemez)')
                self.destroy_vm(tid)

        img_dir = self.tpl.get('image_dir', '/var/lib/vz/template/pg-lab')
        os.makedirs(img_dir, exist_ok=True)
        url = self.tpl['image_url']
        img = os.path.join(img_dir, os.path.basename(url))
        if force or not os.path.exists(img):
            out('template', 'imaj indiriliyor: ' + url)
            part = img + '.part'
            if subprocess.run(['curl', '-fL', '--retry', '3', '-#', '-o', part, url]).returncode != 0:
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
            m = re.match(r'^SHA256 \((.+)\) = ([0-9a-fA-F]{64})\s*$', line.strip())
            if not m:
                m2 = re.match(r'^([0-9a-fA-F]{64})\s+\*?(\S+)\s*$', line.strip())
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
        # Ilk kurulumda etcd quorum'u icin tum etcd uyeleri birlikte acilmali: VM olusturmadan once dur
        if all(self.node_state(e) is None for e in self.etcd_nodes) and \
                any(e not in sel for e in self.etcd_nodes):
            raise LabError('lab ilk kez kuruluyor: etcd uyeleri (%s) birlikte olusturulmali. '
                           'Node vermeden calistirin: ./lab.py up' % ', '.join(e['name'] for e in self.etcd_nodes))
        created = []
        for n in sel:
            if self.node_state(n) is None:
                self.create_vm(n)
                created.append(n)
        for n in sel:
            if self.node_state(n) != 'running':
                out(n['name'], 'baslatiliyor (vm %s)' % n['vmid'])
                run(['qm', 'start', n['vmid']])
        if not created:
            out('lab', 'yeni VM yok, provision calistirilmadi. Gerekirse: ./lab.py provision')
        else:
            try:
                self.provision(created)
            except LabError as e:
                raise LabError('%s\nVM\'ler olusturuldu ama provision yarim kaldi. Sorunu giderdikten sonra: '
                               './lab.py provision %s' % (e, ' '.join(n['name'] for n in created)))
        self.write_scrape()

    def cmd_provision(self, names, only):
        self.ensure_key()
        sel = self.select(names)
        for n in sel:
            st = self.node_state(n)
            if st != 'running':
                raise LabError('%s calismiyor (%s). Once: ./lab.py up %s' % (n['name'], st or 'yok', n['name']))
        self.provision(sel, only)
        self.write_scrape()

    def psql_cmd(self, sql=None, tuples=False, host=None, port=None, db='postgres'):
        conn = ' -h %s -p %s -U postgres -d %s' % (host, port, db) if host else ' -p %s -d %s' % (self.pg_port, db)
        base = 'cd /tmp && sudo -u postgres %s/psql -X%s' % (self.pgbin, conn)
        if sql is None:
            return base
        return '%s %s -c %s' % (base, '-At' if tuples else '-x', shlex.quote(sql))

    def vip_or_haproxy(self):
        if self.hap.get('vip'):
            return self.hap['vip']
        for h in self.haproxy_nodes:
            if self.node_state(h) == 'running':
                return h['ip']
        return None

    def cmd_psql(self, target, sql, tuples):
        sql = ' '.join(sql) if sql else None
        if target in ('rw', 'ro'):
            host = self.vip_or_haproxy()
            if not host:
                raise LabError('haproxy yok ya da calismiyor')
            port = self.hap.get('rw_port', 5000) if target == 'rw' else self.hap.get('ro_port', 5001)
            via = self.first_running(self.patroni_nodes)
            if via is None:
                raise LabError('psql calistirilacak patroni node\'u yok')
            cmd = self.psql_cmd(sql, tuples, host=host, port=port)
        else:
            if target == 'leader':
                via = self.leader()
                if via is None:
                    raise LabError('lider yok')
            else:
                via = self.select([target])[0]
                if 'patroni' not in via['roles']:
                    raise LabError('%s bir patroni node\'u degil (psql yok). Hedefler: rw, ro, leader ya da %s'
                                   % (target, ', '.join(p['name'] for p in self.patroni_nodes)))
            cmd = self.psql_cmd(sql, tuples)
        if sql:
            os.execvp('ssh', self.ssh_base(via) + [cmd])
        os.execvp('ssh', self.ssh_base(via, tty=True) + [cmd])

    def cmd_ssh(self, name, command):
        n = self.select([name])[0]
        if command:
            os.execvp('ssh', self.ssh_base(n) + [' '.join(command)])
        os.execvp('ssh', self.ssh_base(n, tty=True))

    def cmd_patronictl(self, args):
        n = self.first_running(self.patroni_nodes)
        if n is None:
            raise LabError('calisan patroni node\'u yok')
        os.execvp('ssh', self.ssh_base(n, tty=sys.stdin.isatty()) + [self.patronictl_cmd(args or ['list'])])

    def cmd_etcdctl(self, args):
        n = self.first_running(self.etcd_nodes)
        if n is None:
            raise LabError('calisan etcd node\'u yok')
        os.execvp('ssh', self.ssh_base(n) + [self.etcdctl(n, ' '.join(shlex.quote(a) for a in args)
                                                          or 'member list -w table')])

    def cmd_status(self):
        print('%-11s %-6s %-15s %-16s %s' % ('NODE', 'VMID', 'IP', 'ROLLER', 'DURUM'))
        running = []
        for n in self.nodes:
            st = self.node_state(n) or 'yok'
            print('%-11s %-6s %-15s %-16s %s' % (n['name'], n['vmid'], n['ip'], ','.join(n['roles']), st))
            if st == 'running':
                running.append(n)
        if not os.path.exists(KEY) or not running:
            return
        pn = [n for n in self.patroni_nodes if n in running]
        if pn:
            print()
            p = run(self.ssh_base(pn[0]) + [self.patronictl_cmd(['list'])], check=False)
            print((p.stdout or p.stderr).rstrip() or 'patronictl cevap vermedi')
        en = [n for n in self.etcd_nodes if n in running]
        if en:
            print()
            p = run(self.ssh_base(en[0]) + [self.etcdctl(en[0], 'endpoint status --cluster -w table')], check=False)
            print((p.stdout or p.stderr).rstrip() or 'etcd cevap vermedi')
        hn = [n for n in self.haproxy_nodes if n in running]
        if hn:
            print()
            vip = self.hap.get('vip')
            for h in hn:
                p = run(self.ssh_base(h) + ['systemctl is-active haproxy; ip -o -4 addr show'], check=False)
                lines = p.stdout.splitlines()
                active = lines[0] if lines else '?'
                holder = vip and any((' %s/' % vip) in l for l in lines[1:])
                print('%-11s haproxy=%s%s' % (h['name'], active, ('  VIP %s' % vip) if holder else ''))
            host = self.vip_or_haproxy()
            if host:
                print('baglanti: rw %s:%s  ro %s:%s  stats http://%s:%s/' % (
                    host, self.hap.get('rw_port', 5000), host, self.hap.get('ro_port', 5001),
                    host, self.hap.get('stats_port', 7000)))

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
        if not yes and input('Diskleriyle birlikte silinsin mi? [yes/N] ').strip() != 'yes':
            print('vazgecildi')
            return
        for n in targets:
            self.destroy_vm(n['vmid'])
            out(n['name'], 'silindi')
        if names and len(targets) < len(self.nodes):
            out('lab', 'Yeniden olusturmak icin: ./lab.py up %s  (etcd uyeligi ve Patroni replikasi '
                       'otomatik yenilenir)' % ' '.join(n['name'] for n in targets))

    def write_scrape(self):
        import yaml
        interval = str(self.mon.get('scrape_interval', '15s'))
        jobs = []

        def job(suffix, nodes, port):
            return {'job_name': '%s-%s' % (self.scope, suffix), 'scrape_interval': interval, 'static_configs': [
                {'targets': ['%s:%s' % (n['ip'], port)],
                 'labels': {'node': n['name'], 'roles': ','.join(n['roles']), 'cluster': self.scope}}
                for n in nodes]}
        if self.ne_on:
            jobs.append(job('node', self.nodes, self.nexp.get('port', 9100)))
        jobs.append(job('patroni', self.patroni_nodes, self.rest_port))
        jobs.append(job('etcd', self.etcd_nodes, self.etcd_cport))
        body = ('# lab.py tarafindan uretildi - elle degistirmeyin (kaynak: config.yaml)\n'
                '# prometheus.yml icindeki scrape_configs altina ekleyin.\n'
                '# etcd portu sadece network.cidr\'den acik; Prometheus o agdan (ya da SNAT ile) gelmeli.\n'
                + yaml.safe_dump({'scrape_configs': jobs}, sort_keys=False, default_flow_style=False))
        os.makedirs(GENDIR, exist_ok=True)
        path = os.path.join(GENDIR, 'prometheus-scrape.yml')
        old = open(path, encoding='utf-8').read() if os.path.exists(path) else None
        if old != body:
            with open(path, 'w', encoding='utf-8') as f:
                f.write(body)
        return path


def main():
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    ap = argparse.ArgumentParser(description='PostgreSQL + Patroni HA lab - Proxmox VE')
    sub = ap.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('template', help='Rocky 9 cloud-init template\'i olustur (bir kez)')
    p.add_argument('--force', action='store_true')
    p = sub.add_parser('up', help='eksik VM\'leri olustur + provision; kapali olanlari baslat')
    p.add_argument('nodes', nargs='*')
    p = sub.add_parser('provision', help='provision adimlarini tekrar calistir')
    p.add_argument('nodes', nargs='*')
    p.add_argument('--only', help='virgulle adimlar: ' + ','.join(ALL_STEPS))
    sub.add_parser('status', help='VM durumlari + patronictl list + etcd + haproxy/VIP')
    p = sub.add_parser('psql', help='psql: <patroni node> | leader | rw | ro (HAProxy/VIP uzerinden)')
    p.add_argument('-t', '--tuples', action='store_true', help='sade cikti (-At)')
    p.add_argument('target')
    p.add_argument('sql', nargs=argparse.REMAINDER)
    p = sub.add_parser('ssh', help='node\'a ssh (komut verilirse calistirir)')
    p.add_argument('node')
    p.add_argument('command', nargs=argparse.REMAINDER)
    p = sub.add_parser('patronictl', help='calisan bir patroni node\'unda patronictl (varsayilan: list)')
    p.add_argument('args', nargs=argparse.REMAINDER)
    p = sub.add_parser('etcdctl', help='calisan bir etcd node\'unda etcdctl (varsayilan: member list)')
    p.add_argument('args', nargs=argparse.REMAINDER)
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
        elif a.cmd == 'psql':
            lab.cmd_psql(a.target, a.sql, a.tuples)
        elif a.cmd == 'ssh':
            lab.cmd_ssh(a.node, a.command)
        elif a.cmd == 'patronictl':
            lab.cmd_patronictl(a.args)
        elif a.cmd == 'etcdctl':
            lab.cmd_etcdctl(a.args)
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
