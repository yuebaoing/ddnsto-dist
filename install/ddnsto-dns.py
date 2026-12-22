#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ddnsto-dns: DDNSTO 自托管网关的域名解析自检与 Cloudflare A/泛解析同步。

仅使用 Python 标准库，便于在最小化 Linux 上直接运行。

子命令：
  plan   打印当前主域名需要手动添加的 DNS 记录
  check  通过公共 DoH 校验域名（及随机泛解析子域）是否已解析
  sync   使用 Cloudflare API 幂等创建/更新 <domain> 与 *.<domain> 的 A 记录

设计约束：
  - 四层 TCP/RDP 映射不经过 HTTP 代理，且 HTTP-01 校验需要直连回源，
    因此自动写入的记录默认 DNS only（proxied=false，灰云）。
  - 已存在且开启 CDN 代理（橙云）的记录默认不强行改回，避免破坏前置 CDN/LB
    场景；显式 --unproxy 才会关闭代理。
  - Token 只从参数/环境变量/root-only 文件/acme.sh 配置读取，不打印、不写日志。
"""

import argparse
import ipaddress
import json
import os
import re
import sys
import urllib.error
import urllib.request

ENV_FILE = "/opt/ddnsto/.env"
ACME_CONF = "/root/.acme.sh/account.conf"
TOKEN_FILE = "/root/.config/ddnsto/cf_token"
USER_AGENT = "ddnsto-dns/1.0"
IPV4_RE = re.compile(r"^\d{1,3}(?:\.\d{1,3}){3}$")


# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------

def env_value(key, path=ENV_FILE):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith(key + "="):
                    return line.split("=", 1)[1].strip().strip('"').strip("'")
    except OSError:
        pass
    return ""


def valid_fqdn(d):
    if not d or len(d) > 253:
        return False
    if IPV4_RE.match(d):
        return False
    labels = d.rstrip(".").split(".")
    if len(labels) < 2:
        return False
    pat = re.compile(r"^(?i:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)$")
    return all(pat.match(x) for x in labels)


def http_request(method, url, headers=None, body=None, timeout=12):
    hdrs = {"User-Agent": USER_AGENT, "Accept": "application/json"}
    if headers:
        hdrs.update(headers)
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=hdrs)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            try:
                return resp.status, json.loads(raw) if raw else {}
            except json.JSONDecodeError:
                return resp.status, {"raw": raw}
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        try:
            return e.code, json.loads(raw)
        except json.JSONDecodeError:
            return e.code, {"raw": raw}
    except Exception as e:  # DNS 失败、超时、TLS 等统一返回 0
        return 0, {"error": str(e)}


def detect_public_ip():
    """探测本机对外 IPv4。云主机网卡常是 VPC 内网地址，必须经外部回显服务获取。"""
    endpoints = [
        "https://api.ipify.org",
        "https://ifconfig.me/ip",
        "https://ip.sb/ip",
        "https://1.1.1.1/cdn-cgi/trace",
    ]
    for url in endpoints:
        try:
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            txt = urllib.request.urlopen(req, timeout=8).read().decode("utf-8", "replace")
            m = re.search(r"(?:^|\n)ip=([0-9a-fA-F\.:]+)", txt)
            if m:
                txt = m.group(1)
            ip = txt.strip().splitlines()[0].strip()
            if IPV4_RE.match(ip):
                addr = ipaddress.IPv4Address(ip)
                if not addr.is_private and not addr.is_loopback and not addr.is_link_local:
                    return ip
        except Exception:
            continue
    return ""


def doh_a_records(name):
    """通过公共 DoH 查询 A 记录，返回 IPv4 列表；绕过本机 hosts/内网 DNS 视图。"""
    endpoints = [
        "https://dns.alidns.com/resolve?name={n}&type=A",
        "https://cloudflare-dns.com/dns-query?name={n}&type=A",
    ]
    for tpl in endpoints:
        url = tpl.format(n=name)
        st, body = http_request("GET", url, headers={"Accept": "application/dns-json"})
        if st != 200 or not isinstance(body, dict):
            continue
        ips = []
        for ans in body.get("Answer") or []:
            data = str(ans.get("data", ""))
            if ans.get("type") == 1 and IPV4_RE.match(data):
                ips.append(data)
        if ips:
            return ips
    return []


def random_probe_name(domain):
    import random
    import string
    suffix = "".join(random.choice(string.ascii_lowercase + string.digits) for _ in range(10))
    return "ddnsto-probe-{0}.{1}".format(suffix, domain)


# ---------------------------------------------------------------------------
# Cloudflare
# ---------------------------------------------------------------------------

def _cf_error(status, body):
    if isinstance(body, dict):
        errs = body.get("errors") or []
        if errs and isinstance(errs[0], dict):
            return "Cloudflare API {0}: {1}".format(status, errs[0].get("message", "unknown error"))
        if body.get("error"):
            return "网络/API 错误: {0}".format(body["error"])
    return "Cloudflare API 请求失败 (HTTP {0})".format(status)


class Cloudflare:
    def __init__(self, token="", key="", email=""):
        self.base = "https://api.cloudflare.com/client/v4"
        self.headers = {"User-Agent": USER_AGENT}
        if token:
            self.headers["Authorization"] = "Bearer " + token.strip()
        elif key and email:
            self.headers["X-Auth-Key"] = key.strip()
            self.headers["X-Auth-Email"] = email.strip()
        else:
            raise ValueError("缺少 Cloudflare 凭据")

    def _call(self, method, path, body=None):
        st, data = http_request(method, self.base + path, self.headers, body)
        if st == 0 or not isinstance(data, dict):
            raise RuntimeError(_cf_error(st, data))
        if not data.get("success", False):
            raise RuntimeError(_cf_error(st, data))
        return data.get("result")

    def find_zone(self, domain):
        labels = domain.rstrip(".").split(".")
        # 从完整域名开始逐级去掉最左标签：nas.example.com -> example.com
        for i in range(0, max(1, len(labels) - 1)):
            candidate = ".".join(labels[i:])
            try:
                result = self._call("GET", "/zones?name={0}&status=active&per_page=50".format(candidate))
            except RuntimeError:
                raise
            if isinstance(result, list) and result:
                z = result[0]
                return z.get("id"), z.get("name")
        return None, None

    def list_a_record(self, zone_id, name):
        from urllib.parse import quote
        path = "/zones/{0}/dns_records?type=A&name={1}&per_page=10".format(
            zone_id, quote(name, safe="."))
        result = self._call("GET", path)
        if isinstance(result, list):
            for rec in result:
                if rec.get("type") == "A" and rec.get("name", "").rstrip(".").lower() == name.lower():
                    return rec
        return None

    def create_a(self, zone_id, name, ip):
        return self._call("POST", "/zones/{0}/dns_records".format(zone_id), {
            "type": "A", "name": name, "content": ip, "ttl": 1, "proxied": False,
        })

    def update_a(self, zone_id, record_id, name, ip, proxied):
        return self._call("PUT", "/zones/{0}/dns_records/{1}".format(zone_id, record_id), {
            "type": "A", "name": name, "content": ip, "ttl": 1, "proxied": bool(proxied),
        })


def load_cf_token(cli_token):
    if cli_token:
        return cli_token.strip()
    for key in ("CF_Token", "CLOUDFLARE_API_TOKEN", "CF_API_TOKEN"):
        v = os.environ.get(key)
        if v:
            return v.strip()
    try:
        if os.path.isfile(TOKEN_FILE):
            with open(TOKEN_FILE, "r", encoding="utf-8") as f:
                v = f.read().strip()
                if v:
                    return v
    except OSError:
        pass
    try:
        if os.path.isfile(ACME_CONF):
            with open(ACME_CONF, "r", encoding="utf-8", errors="replace") as f:
                txt = f.read()
            for key in ("SAVED_CF_Token", "CF_Token"):
                m = re.search(r'(?:^|\n)\s*(?:export\s+)?' + key + r'\s*=\s*["\']?([^"\'\n]+)', txt)
                if m and m.group(1).strip():
                    return m.group(1).strip()
    except OSError:
        pass
    return ""


def load_cf_key_email(cli_key, cli_email):
    key = cli_key or os.environ.get("CF_Key") or os.environ.get("CF_API_KEY") or ""
    email = cli_email or os.environ.get("CF_Email") or os.environ.get("CF_EMAIL") or ""
    if not key:
        try:
            if os.path.isfile(ACME_CONF):
                with open(ACME_CONF, "r", encoding="utf-8", errors="replace") as f:
                    txt = f.read()
                if not key:
                    m = re.search(r'(?:^|\n)\s*SAVED_CF_Key\s*=\s*["\']?([^"\'\n]+)', txt)
                    if m:
                        key = m.group(1).strip()
                if not email:
                    m = re.search(r'(?:^|\n)\s*(?:SAVED_)?CF_Email\s*=\s*["\']?([^"\'\n]+)', txt)
                    if m:
                        email = m.group(1).strip()
        except OSError:
            pass
    return key.strip(), email.strip()


def save_token(token):
    if hasattr(os, "geteuid") and os.geteuid() != 0:
        return
    try:
        d = os.path.dirname(TOKEN_FILE)
        os.makedirs(d, mode=0o700, exist_ok=True)
        with open(TOKEN_FILE, "w", encoding="utf-8") as f:
            f.write(token.strip() + "\n")
        os.chmod(TOKEN_FILE, 0o600)
    except OSError:
        pass


# ---------------------------------------------------------------------------
# 子命令
# ---------------------------------------------------------------------------

def resolve_domain(args):
    domain = (args.domain or env_value("MAIN_DOMAIN") or "").strip().lower().rstrip(".")
    if not valid_fqdn(domain):
        print("[错误] 主域名不合法或仍是 IP：{0!r}；请用 -d example.com 指定。".format(domain),
              file=sys.stderr)
        return ""
    return domain


def cmd_plan(domain, ip):
    if not ip:
        ip = detect_public_ip() or "<服务器公网IPv4>"
    print("需要添加的 DNS 记录（Cloudflare 请选择 DNS only / 灰云）：")
    print("  A    {d:<40} -> {ip}".format(d=domain, ip=ip))
    print("  A    {w:<40} -> {ip}".format(w="*." + domain, ip=ip))
    print("说明：")
    print("  - 泛解析 *.{d} 覆盖各 Web 前缀与 TCP 子域别名；根域 {d} 用于控制台本身。".format(d=domain))
    print("  - RDP/SSH 等 TCP 端口不能走 Cloudflare 代理，橙云记录会导致连接失败，请保持灰云。")
    print("  - 若域名托管在其他 DNS 服务商，按上述两条 A 记录手动添加即可。")


def cmd_check(domain, expected_ip):
    names = [domain, random_probe_name(domain)]
    ok_any = False
    for name in names:
        ips = doh_a_records(name)
        if not ips:
            print("[未解析] {0}".format(name))
            continue
        print("[已解析] {0} -> {1}".format(name, ", ".join(ips)))
        ok_any = True
        if expected_ip and expected_ip not in ips:
            print("         注意：未包含本机探测公网 IP {0}（若位于 LB/CDN 之后属正常）。".format(expected_ip))
    if not ok_any:
        print("公共 DNS 暂未查询到记录；刚修改时可能需要等待几分钟 TTL 生效。")
        return 1
    return 0


def cmd_sync(args, domain, ip):
    token = load_cf_token(args.token)
    key, email = load_cf_key_email(args.cf_key, args.cf_email)
    if not token and not (key and email):
        print("[缺少凭据] 未提供 Cloudflare Token/Key，无法自动创建 DNS。", file=sys.stderr)
        cmd_plan(domain, ip)
        print("\n拿到 Token（需 Zone:DNS Edit 权限）后运行：")
        print("  sudo /opt/ddnsto/bin/ddnsto-dns sync -d {0} --token '<CF_API_Token>'".format(domain))
        return 3

    if not ip:
        ip = detect_public_ip()
        if not ip:
            print("[错误] 未能自动探测公网 IPv4，请用 --ip <公网IP> 显式指定（LB/CDN 场景应指向接入地址）。",
                  file=sys.stderr)
            return 4

    try:
        cf = Cloudflare(token=token, key=key, email=email)
        zone_id, zone_name = cf.find_zone(domain)
        if not zone_id:
            print("[错误] 在当前 Cloudflare 账号下找不到包含 {0} 的活动 Zone；"
                  "请确认域名已接入该账号且 Token 有该 Zone 权限。".format(domain), file=sys.stderr)
            return 5
        print("匹配 Cloudflare Zone：{0} ({1})".format(zone_name, zone_id))

        for name in (domain, "*." + domain):
            rec = cf.list_a_record(zone_id, name)
            if rec is None:
                cf.create_a(zone_id, name, ip)
                print("[创建] A {0} -> {1}（DNS only）".format(name, ip))
                continue

            rid = rec.get("id")
            old_ip = rec.get("content")
            proxied = bool(rec.get("proxied"))
            if proxied and not args.unproxy:
                if old_ip == ip:
                    print("[跳过] {0} 已存在但开启了 CDN 代理（橙云）；TCP/RDP 可能不通。"
                          "确认要改为灰云可加 --unproxy 重跑。".format(name))
                else:
                    print("[跳过] {0} 为橙云代理且目标为 {1}，未覆盖；如确需直连 A 到 {2}，"
                          "请加 --unproxy 重跑。".format(name, old_ip, ip))
                continue

            if old_ip == ip and not proxied:
                print("[不变] A {0} -> {1}（DNS only）".format(name, ip))
                continue

            cf.update_a(zone_id, rid, name, ip, False)
            print("[更新] A {0}: {1} -> {2}（DNS only）".format(name, old_ip, ip))

        if token and not args.no_save:
            save_token(token)
            print("Token 已保存到 {0}（仅 root 可读），换域名后可直接重跑 sync；"
                  "删除该文件即可清除。".format(TOKEN_FILE))

        print("\nDNS 同步完成。公共解析生效可能需要数分钟，可用以下命令复查：")
        print("  /opt/ddnsto/bin/ddnsto-dns check -d {0}".format(domain))
        print("证书：DNS 生效后 nginx 模式会自动 HTTP-01 补签；需要 *.{0} 泛域证书时，"
              "同一 Token 已用于 DNS-01，可重跑安装器 --tls on。".format(domain))
        return 0
    except RuntimeError as e:
        print("[错误] {0}".format(e), file=sys.stderr)
        cmd_plan(domain, ip)
        return 5


def main(argv=None):
    parser = argparse.ArgumentParser(prog="ddnsto-dns", description="DDNSTO DNS 解析自检与 Cloudflare 同步")
    sub = parser.add_subparsers(dest="cmd")

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("-d", "--domain", default="", help="主域名，默认读 /opt/ddnsto/.env 的 MAIN_DOMAIN")
    common.add_argument("--ip", default="", help="期望的公网 IPv4，默认自动探测")

    p_plan = sub.add_parser("plan", parents=[common], help="打印应添加的 DNS 记录")
    p_check = sub.add_parser("check", parents=[common], help="通过公共 DNS 校验解析")
    p_sync = sub.add_parser("sync", parents=[common], help="用 Cloudflare API 同步 A/泛解析")
    p_sync.add_argument("--token", default="", help="Cloudflare API Token（或 CF_Token 环境变量）")
    p_sync.add_argument("--cf-key", default="", help="Cloudflare Global API Key（配合 --cf-email）")
    p_sync.add_argument("--cf-email", default="", help="Cloudflare 账户邮箱")
    p_sync.add_argument("--unproxy", action="store_true", help="把已存在的橙云代理记录改为 DNS only")
    p_sync.add_argument("--no-save", action="store_true", help="不把成功使用的 Token 保存到 root-only 文件")

    args = parser.parse_args(argv)
    if not args.cmd:
        parser.print_help()
        return 2

    domain = resolve_domain(args)
    if not domain:
        return 2
    ip = (args.ip or "").strip()

    if args.cmd == "plan":
        cmd_plan(domain, ip or detect_public_ip())
        return 0
    if args.cmd == "check":
        return cmd_check(domain, ip)
    if args.cmd == "sync":
        return cmd_sync(args, domain, ip)
    return 2


if __name__ == "__main__":
    sys.exit(main())
