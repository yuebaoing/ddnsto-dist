#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ddnsto-dns: DDNSTO 自托管网关的域名解析自检与 DNS A/泛解析同步。

仅使用 Python 标准库，便于在最小化 Linux 上直接运行。

子命令：
  plan   打印当前主域名需要手动添加的 DNS 记录
  check  通过公共 DoH 校验域名（及随机泛解析子域）是否已解析
  sync   使用 Cloudflare 或阿里云云解析 DNS API 幂等创建/更新 <domain> 与 *.<domain> 的 A 记录
  verify 校验 DNS 服务商凭据与域名 Zone 权限

设计约束：
  - 四层 TCP/RDP 映射不经过 HTTP 代理，且 HTTP-01 校验需要直连回源，
    因此 Cloudflare 自动写入的记录默认 DNS only（proxied=false，灰云）。
  - Cloudflare 已存在且开启 CDN 代理（橙云）的记录默认不强行改回，避免破坏前置
    CDN/LB 场景；显式 --unproxy 才会关闭代理。
  - 凭据只从参数/环境变量/root-only 文件/acme.sh 配置读取，不打印、不写日志。
"""

import argparse
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

ENV_FILE = "/opt/ddnsto/.env"
ACME_CONF = "/root/.acme.sh/account.conf"
CONFIG_DIR = "/root/.config/ddnsto"
TOKEN_FILE = CONFIG_DIR + "/cf_token"
ALI_KEY_FILE = CONFIG_DIR + "/ali_key_id"
ALI_SECRET_FILE = CONFIG_DIR + "/ali_key_secret"
PROVIDER_FILE = CONFIG_DIR + "/dns_provider"
USER_AGENT = "ddnsto-dns/1.1"
IPV4_RE = re.compile(r"^\d{1,3}(?:\.\d{1,3}){3}$")
ALI_ENDPOINT = "https://alidns.aliyuncs.com/"
ALI_VERSION = "2015-01-09"
ALI_INVALID_CODES = {
    "InvalidAccessKeyId.NotFound",
    "InvalidAccessKeyId",
    "InvalidAccessKeyId.Inactive",
    "InvalidAccessKeyId.Status",
    "MissingAccessKeyId",
    "SignatureDoesNotMatch",
}
ALI_NOT_FOUND_CODES = {
    "DomainNotExist",
    "DomainNotExistInAccount",
    "InvalidDomainName.NoExist",
    "InvalidDomainName.NotFound",
}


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


def saved_provider():
    try:
        with open(PROVIDER_FILE, "r", encoding="utf-8", errors="replace") as f:
            p = f.read().strip().lower()
        return p if p in ("cloudflare", "aliyun") else ""
    except OSError:
        return ""


def save_provider(provider):
    if provider not in ("cloudflare", "aliyun"):
        return
    if hasattr(os, "geteuid") and os.geteuid() != 0:
        return
    try:
        os.makedirs(CONFIG_DIR, mode=0o700, exist_ok=True)
        with open(PROVIDER_FILE, "w", encoding="utf-8") as f:
            f.write(provider + "\n")
        os.chmod(PROVIDER_FILE, 0o600)
    except OSError:
        pass


# ---------------------------------------------------------------------------
# Cloudflare
# ---------------------------------------------------------------------------

def _cf_error_info(body):
    if isinstance(body, dict):
        errs = body.get("errors") or []
        if errs and isinstance(errs[0], dict):
            return errs[0].get("code"), str(errs[0].get("message", "unknown error"))
    return None, ""


def _cf_error(status, body):
    if isinstance(body, dict):
        errors = body.get("errors") or []
        if errors and isinstance(errors[0], dict):
            return "Cloudflare API {0}: {1}".format(status, errors[0].get("message", "unknown error"))
        if body.get("error"):
            return "网络/API 错误: {0}".format(body["error"])
    return "Cloudflare API 请求失败 (HTTP {0})".format(status)


def _cf_is_invalid_credentials(status, body):
    if status == 401:
        return True
    code, msg = _cf_error_info(body)
    if code in (1000, 9109):
        return True
    low = msg.lower()
    return "invalid api token" in low or "invalid access token" in low


def cf_auth_invalid_message(status, body):
    code, msg = _cf_error_info(body)
    detail = "HTTP {0}".format(status)
    if code is not None:
        detail += " code={0}".format(code)
    if msg:
        detail += " {0}".format(msg)
    return ("Cloudflare 凭据无效或已过期（{0}）。请到 Cloudflare 控制台重新创建 API Token"
            "（权限：Zone - Zone:Read、Zone - DNS:Edit；如设置了 Client IP 过滤请放行本机出口 IP），"
            "再重新运行本命令。".format(detail))


def clear_saved_invalid_credentials(token="", key=""):
    """只清理与服务端明确判无效的凭据相同的本机保存项，避免误删新 Token。"""
    removed = []
    token = (token or "").strip()
    key = (key or "").strip()
    try:
        if token and os.path.isfile(TOKEN_FILE):
            with open(TOKEN_FILE, "r", encoding="utf-8", errors="replace") as f:
                cur = f.read().strip()
            if cur == token:
                os.unlink(TOKEN_FILE)
                removed.append(TOKEN_FILE)
    except OSError:
        pass
    try:
        if os.path.isfile(ACME_CONF):
            with open(ACME_CONF, "r", encoding="utf-8", errors="replace") as f:
                lines = f.readlines()
            out = []
            changed = False
            for line in lines:
                mt = re.match(r"""^\s*(?:export\s+)?SAVED_CF_Token\s*=\s*["']?([^"'\n]+)""", line)
                if mt and token and mt.group(1).strip() == token:
                    changed = True
                    continue
                mk = re.match(r"""^\s*(?:export\s+)?SAVED_CF_Key\s*=\s*["']?([^"'\n]+)""", line)
                if mk and key and mk.group(1).strip() == key:
                    changed = True
                    continue
                out.append(line)
            if changed:
                st = os.stat(ACME_CONF)
                tmp = ACME_CONF + ".ddnsto-tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.writelines(out)
                os.chmod(tmp, st.st_mode & 0o777)
                os.replace(tmp, ACME_CONF)
                removed.append(ACME_CONF)
    except OSError:
        pass
    return removed


class CloudflareAuthError(RuntimeError):
    pass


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
            if _cf_is_invalid_credentials(st, data):
                raise CloudflareAuthError(cf_auth_invalid_message(st, data))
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
        path = "/zones/{0}/dns_records?type=A&name={1}&per_page=10".format(
            zone_id, urllib.parse.quote(name, safe="."))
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
        os.makedirs(CONFIG_DIR, mode=0o700, exist_ok=True)
        with open(TOKEN_FILE, "w", encoding="utf-8") as f:
            f.write(token.strip() + "\n")
        os.chmod(TOKEN_FILE, 0o600)
    except OSError:
        pass


# ---------------------------------------------------------------------------
# 阿里云云解析 DNS（RPC API，2015-01-09）
# ---------------------------------------------------------------------------

def _ali_enc(value):
    """阿里云 RPC 签名要求的 RFC3986 编码：空格 %20、* 编码为 %2A、~ 不编码。"""
    return urllib.parse.quote(str(value), safe="-_.~")


class AliyunDNSAuthError(RuntimeError):
    pass


class AliyunDNSApiError(RuntimeError):
    def __init__(self, code, message, status=0):
        self.code = code or ""
        self.message = message or ""
        self.status = status
        detail = "HTTP {0}".format(status) if status else "API"
        super(AliyunDNSApiError, self).__init__(
            "Aliyun DNS API {0}: {1}{2}".format(
                detail, self.message or "请求失败",
                " (code={0})".format(self.code) if self.code else ""))


def ali_auth_invalid_message(detail):
    return ("阿里云 AccessKey 凭据无效或已过期（{0}）。请到阿里云 RAM 控制台确认 AccessKey ID/Secret 正确且已启用，"
            "该 RAM 用户至少具备云解析 DNS 权限（AliyunDNSFullAccess，或解析记录查询/新增/修改权限），"
            "并确认系统时间准确后再重新运行本命令。".format(detail))


def clear_saved_invalid_ali_credentials(key="", secret=""):
    """只清理与服务端明确判无效的阿里云凭据相同的本机保存项。"""
    removed = []
    key = (key or "").strip()
    secret = (secret or "").strip()
    for path, val in ((ALI_KEY_FILE, key), (ALI_SECRET_FILE, secret), (PROVIDER_FILE, "")):
        if not val:
            continue
        try:
            if os.path.isfile(path):
                with open(path, "r", encoding="utf-8", errors="replace") as f:
                    cur = f.read().strip()
                if cur == val:
                    os.unlink(path)
                    removed.append(path)
        except OSError:
            pass
    try:
        if os.path.isfile(ACME_CONF):
            with open(ACME_CONF, "r", encoding="utf-8", errors="replace") as f:
                lines = f.readlines()
            out = []
            changed = False
            for line in lines:
                mk = re.match(r"""^\s*(?:export\s+)?SAVED_Ali_Key\s*=\s*["']?([^"'\n]+)""", line)
                ms = re.match(r"""^\s*(?:export\s+)?SAVED_Ali_Secret\s*=\s*["']?([^"'\n]+)""", line)
                if mk and key and mk.group(1).strip() == key:
                    changed = True
                    continue
                if ms and secret and ms.group(1).strip() == secret:
                    changed = True
                    continue
                out.append(line)
            if changed:
                st = os.stat(ACME_CONF)
                tmp = ACME_CONF + ".ddnsto-tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.writelines(out)
                os.chmod(tmp, st.st_mode & 0o777)
                os.replace(tmp, ACME_CONF)
                removed.append(ACME_CONF)
    except OSError:
        pass
    return removed


class AliyunDNS:
    def __init__(self, key_id="", key_secret=""):
        self.key_id = (key_id or "").strip()
        self.key_secret = (key_secret or "").strip()
        if not self.key_id or not self.key_secret:
            raise ValueError("缺少阿里云 AccessKey ID/Secret")

    def _sign_params(self, action, extra=None):
        params = {
            "Action": action,
            "Format": "JSON",
            "Version": ALI_VERSION,
            "AccessKeyId": self.key_id,
            "SignatureMethod": "HMAC-SHA1",
            "Timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "SignatureVersion": "1.0",
            "SignatureNonce": uuid.uuid4().hex,
        }
        for k, v in (extra or {}).items():
            if v is None:
                continue
            s = str(v)
            if s == "":
                continue
            params[k] = s
        items = sorted(params.items(), key=lambda kv: kv[0])
        canonical = "&".join("{0}={1}".format(_ali_enc(k), _ali_enc(v)) for k, v in items)
        string_to_sign = "GET&{0}&{1}".format(_ali_enc("/"), _ali_enc(canonical))
        digest = hmac.new((self.key_secret + "&").encode("utf-8"),
                          string_to_sign.encode("utf-8"), hashlib.sha1).digest()
        params["Signature"] = base64.b64encode(digest).decode("ascii")
        return params

    def _call(self, action, extra=None):
        params = self._sign_params(action, extra)
        query = "&".join(
            "{0}={1}".format(_ali_enc(k), _ali_enc(v))
            for k, v in sorted(params.items(), key=lambda kv: kv[0]))
        st, data = http_request("GET", ALI_ENDPOINT + "?" + query,
                                headers={"Accept": "application/json"})
        if st == 0 or not isinstance(data, dict):
            err = data.get("error") if isinstance(data, dict) else ""
            raise RuntimeError("网络/API 错误: {0}".format(err or "阿里云 DNS 请求失败"))
        code = str(data.get("Code", "") or "")
        if st != 200 or code:
            msg = str(data.get("Message", "") or code or "请求失败")
            detail = "HTTP {0}".format(st)
            if code:
                detail += " code={0}".format(code)
            if msg:
                detail += " {0}".format(msg)
            if st == 401 or code in ALI_INVALID_CODES:
                raise AliyunDNSAuthError(ali_auth_invalid_message(detail))
            raise AliyunDNSApiError(code, msg, st)
        return data

    def find_zone(self, domain):
        labels = domain.rstrip(".").split(".")
        for i in range(0, max(1, len(labels) - 1)):
            candidate = ".".join(labels[i:])
            try:
                data = self._call("DescribeDomainInfo", {"DomainName": candidate})
            except AliyunDNSApiError as e:
                if e.code in ALI_NOT_FOUND_CODES or "NotExist" in e.code or "InvalidDomainName" in e.code:
                    continue
                raise
            zone = str(data.get("DomainName", "") or candidate).strip().rstrip(".").lower()
            if zone:
                return zone
        return None

    @staticmethod
    def _rr_for(zone, name):
        zone = zone.rstrip(".").lower()
        name = name.rstrip(".").lower()
        if name == zone:
            return "@"
        suffix = "." + zone
        if name.endswith(suffix):
            return name[:-len(suffix)]
        raise RuntimeError("记录名 {0} 不在域名 {1} 下".format(name, zone))

    def _records(self, zone, name):
        records = []
        try:
            data = self._call("DescribeSubDomainRecords", {
                "SubDomain": name, "Type": "A", "PageNumber": 1, "PageSize": 100,
            })
            block = data.get("DomainRecords") or {}
            raw = block.get("Record") if isinstance(block, dict) else []
            if isinstance(raw, list):
                records = raw
        except AliyunDNSApiError:
            # 某些历史域名/通配符场景 DescribeSubDomainRecords 不可用，退回按主域分页过滤。
            rr = self._rr_for(zone, name)
            for page in range(1, 21):
                data = self._call("DescribeDomainRecords", {
                    "DomainName": zone, "TypeKeyWord": "A", "RRKeyWord": rr,
                    "PageNumber": page, "PageSize": 100,
                })
                block = data.get("DomainRecords") or {}
                chunk = block.get("Record") if isinstance(block, dict) else []
                if not isinstance(chunk, list):
                    break
                records.extend(chunk)
                total = int(data.get("TotalCount", 0) or 0)
                if len(records) >= total or len(chunk) < 100:
                    break
        out = []
        for rec in records:
            if not isinstance(rec, dict):
                continue
            if str(rec.get("Type", "")).upper() != "A":
                continue
            rec_domain = str(rec.get("DomainName", zone)).rstrip(".").lower()
            rr = str(rec.get("RR", ""))
            full = rec_domain if rr == "@" else "{0}.{1}".format(rr, rec_domain)
            if full == name.rstrip(".").lower():
                out.append(rec)
        return out

    def list_a_record(self, zone, name):
        recs = self._records(zone, name)
        if not recs:
            return None
        for rec in recs:
            if str(rec.get("Status", "ENABLE")).upper() == "ENABLE":
                return rec
        return recs[0]

    def create_a(self, zone, name, ip):
        rr = self._rr_for(zone, name)
        return self._call("AddDomainRecord", {
            "DomainName": zone, "RR": rr, "Type": "A", "Value": ip, "TTL": 600,
        })

    def update_a(self, zone, record_id, name, ip):
        rr = self._rr_for(zone, name)
        return self._call("UpdateDomainRecord", {
            "RecordId": record_id, "RR": rr, "Type": "A", "Value": ip, "TTL": 600,
        })


def load_ali_credentials(cli_key="", cli_secret=""):
    key = (cli_key or "").strip()
    secret = (cli_secret or "").strip()
    if key or secret:
        return key, secret

    pairs = [
        ("Ali_Key", "Ali_Secret"),
        ("ALIYUN_ACCESS_KEY_ID", "ALIYUN_ACCESS_KEY_SECRET"),
        ("ALIBABA_CLOUD_ACCESS_KEY_ID", "ALIBABA_CLOUD_ACCESS_KEY_SECRET"),
        ("ALI_ACCESS_KEY_ID", "ALI_ACCESS_KEY_SECRET"),
        ("ALICLOUD_ACCESS_KEY", "ALICLOUD_SECRET_KEY"),
    ]
    for ki, si in pairs:
        k = os.environ.get(ki, "").strip()
        s = os.environ.get(si, "").strip()
        if k or s:
            if k and s:
                return k, s
            # 环境变量只给了单边时记录下来，让调用方明确报不完整，避免混用旧密钥。
            return k, s
    try:
        if os.path.isfile(ALI_KEY_FILE) and os.path.isfile(ALI_SECRET_FILE):
            with open(ALI_KEY_FILE, "r", encoding="utf-8", errors="replace") as f:
                k = f.read().strip()
            with open(ALI_SECRET_FILE, "r", encoding="utf-8", errors="replace") as f:
                s = f.read().strip()
            if k and s:
                return k, s
    except OSError:
        pass
    try:
        if os.path.isfile(ACME_CONF):
            with open(ACME_CONF, "r", encoding="utf-8", errors="replace") as f:
                txt = f.read()
            k, s = "", ""
            for name in ("SAVED_Ali_Key", "Ali_Key"):
                m = re.search(r'(?:^|\n)\s*(?:export\s+)?' + name + r'\s*=\s*["\']?([^"\'\n]+)', txt)
                if m and m.group(1).strip():
                    k = m.group(1).strip()
                    break
            for name in ("SAVED_Ali_Secret", "Ali_Secret"):
                m = re.search(r'(?:^|\n)\s*(?:export\s+)?' + name + r'\s*=\s*["\']?([^"\'\n]+)', txt)
                if m and m.group(1).strip():
                    s = m.group(1).strip()
                    break
            if k and s:
                return k, s
    except OSError:
        pass
    return "", ""


def save_ali_credentials(key, secret):
    if hasattr(os, "geteuid") and os.geteuid() != 0:
        return
    key = (key or "").strip()
    secret = (secret or "").strip()
    if not key or not secret:
        return
    try:
        os.makedirs(CONFIG_DIR, mode=0o700, exist_ok=True)
        for path, val in ((ALI_KEY_FILE, key), (ALI_SECRET_FILE, secret)):
            with open(path, "w", encoding="utf-8") as f:
                f.write(val + "\n")
            os.chmod(path, 0o600)
    except OSError:
        pass


def choose_provider(requested, cf_ok, ali_ok):
    req = (requested or "auto").lower()
    if req in ("cloudflare", "aliyun"):
        return req
    saved = saved_provider()
    if saved == "cloudflare" and cf_ok:
        return "cloudflare"
    if saved == "aliyun" and ali_ok:
        return "aliyun"
    if cf_ok:
        return "cloudflare"
    if ali_ok:
        return "aliyun"
    return ""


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
    print("需要添加的 DNS 记录（Cloudflare 请选择 DNS only / 灰云；阿里云云解析直接添加 A 记录）：")
    print("  A    {d:<40} -> {ip}".format(d=domain, ip=ip))
    print("  A    {w:<40} -> {ip}".format(w="*." + domain, ip=ip))
    print("说明：")
    print("  - 泛解析 *.{d} 覆盖各 Web 前缀与 TCP 子域别名；根域 {d} 用于控制台本身。".format(d=domain))
    print("  - RDP/SSH 等 TCP 端口不能走 Cloudflare 代理，橙云记录会导致连接失败，请保持灰云。")
    print("  - 阿里云云解析：主机记录分别填 @ 与 *，记录类型 A，记录值填服务器公网 IPv4。")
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


def _print_missing_credentials(domain):
    print("[缺少凭据] 未提供 DNS 服务商 API 凭据，无法自动创建/更新 DNS。", file=sys.stderr)
    cmd_plan(domain, "")
    print("\nCloudflare：拿到 API Token（需 Zone:Read + DNS:Edit）后运行：")
    print("  sudo /opt/ddnsto/bin/ddnsto-dns sync --provider cloudflare -d {0} --token '<CF_API_Token>'".format(domain))
    print("\n阿里云云解析：准备 AccessKey ID/Secret（建议 RAM 用户授予 AliyunDNSFullAccess）后运行：")
    print("  sudo /opt/ddnsto/bin/ddnsto-dns sync --provider aliyun -d {0} \\\n"
          "    --ali-key-id '<AccessKey ID>' --ali-key-secret '<AccessKey Secret>'".format(domain))


def cmd_sync(args, domain, ip):
    cf_token = load_cf_token(args.token)
    cf_key, cf_email = load_cf_key_email(args.cf_key, args.cf_email)
    cf_ok = bool(cf_token) or bool(cf_key and cf_email)

    ali_key, ali_secret = load_ali_credentials(args.ali_key_id, args.ali_key_secret)
    if bool(ali_key) != bool(ali_secret):
        print("[错误] 阿里云云解析需要同时提供 AccessKey ID 与 AccessKey Secret"
              "（--ali-key-id / --ali-key-secret，或 Ali_Key / Ali_Secret）。", file=sys.stderr)
        return 3
    ali_ok = bool(ali_key and ali_secret)

    provider = choose_provider(args.provider, cf_ok, ali_ok)
    if not provider:
        _print_missing_credentials(domain)
        return 3
    if provider == "cloudflare" and not cf_ok:
        print("[缺少凭据] 已指定 Cloudflare，但未提供有效 Token/Global Key。", file=sys.stderr)
        _print_missing_credentials(domain)
        return 3
    if provider == "aliyun" and not ali_ok:
        print("[缺少凭据] 已指定阿里云云解析，但未提供 AccessKey ID/Secret。", file=sys.stderr)
        _print_missing_credentials(domain)
        return 3

    if not ip:
        ip = detect_public_ip()
        if not ip:
            print("[错误] 未能自动探测公网 IPv4，请用 --ip <公网IP> 显式指定（LB/CDN 场景应指向接入地址）。",
                  file=sys.stderr)
            return 4

    if provider == "cloudflare":
        try:
            cf = Cloudflare(token=cf_token, key=cf_key, email=cf_email)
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

            if cf_token and not args.no_save:
                save_token(cf_token)
                print("Token 已保存到 {0}（仅 root 可读），换域名后可直接重跑 sync；"
                      "删除该文件即可清除。".format(TOKEN_FILE))
            save_provider("cloudflare")

            print("\nDNS 同步完成。公共解析生效可能需要数分钟，可用以下命令复查：")
            print("  /opt/ddnsto/bin/ddnsto-dns check -d {0}".format(domain))
            print("证书：nginx 模式会自动 HTTP-01 补签；需要 *.{0} 泛域证书时，"
                  "同一 Token 已用于 DNS-01，可重跑安装器 --tls on。".format(domain))
            return 0
        except CloudflareAuthError as e:
            removed = clear_saved_invalid_credentials(cf_token, cf_key)
            print("[凭据无效] {0}".format(e), file=sys.stderr)
            if removed:
                print("已清除本机保存的失效凭据：{0}".format(", ".join(removed)), file=sys.stderr)
            cmd_plan(domain, ip)
            return 6
        except RuntimeError as e:
            print("[错误] {0}".format(e), file=sys.stderr)
            cmd_plan(domain, ip)
            return 5

    # 阿里云云解析
    try:
        ali = AliyunDNS(ali_key, ali_secret)
        zone_name = ali.find_zone(domain)
        if not zone_name:
            print("[错误] 在当前阿里云账号下找不到包含 {0} 的云解析域名；"
                  "请确认域名已添加到阿里云云解析 DNS，且 AccessKey 对它有解析记录读写权限。".format(domain),
                  file=sys.stderr)
            return 5
        print("匹配阿里云云解析域名：{0}".format(zone_name))

        for name in (domain, "*." + domain):
            rec = ali.list_a_record(zone_name, name)
            if rec is None:
                ali.create_a(zone_name, name, ip)
                print("[创建] A {0} -> {1}（阿里云云解析）".format(name, ip))
                continue

            rid = rec.get("RecordId") or rec.get("RecordID")
            old_ip = rec.get("Value")
            if str(rec.get("Locked", "")).lower() in ("true", "1"):
                print("[跳过] {0} 解析记录已锁定，请在阿里云控制台解锁后再同步。".format(name))
                continue
            if old_ip == ip:
                print("[不变] A {0} -> {1}（阿里云云解析）".format(name, ip))
                continue
            if not rid:
                print("[错误] {0} 的解析记录缺少 RecordId，无法更新。".format(name), file=sys.stderr)
                return 5
            ali.update_a(zone_name, rid, name, ip)
            print("[更新] A {0}: {1} -> {2}（阿里云云解析）".format(name, old_ip, ip))
            if str(rec.get("Status", "ENABLE")).upper() != "ENABLE":
                print("  注意：该记录原状态为 {0}，如未启用请在阿里云云解析控制台启用。".format(rec.get("Status")))

        if not args.no_save:
            save_ali_credentials(ali_key, ali_secret)
            print("AccessKey 已保存到 {0} 与 {1}（仅 root 可读），换域名后可直接重跑 sync；"
                  "删除这两个文件即可清除。".format(ALI_KEY_FILE, ALI_SECRET_FILE))
        save_provider("aliyun")

        print("\nDNS 同步完成。公共解析生效可能需要数分钟，可用以下命令复查：")
        print("  /opt/ddnsto/bin/ddnsto-dns check -d {0}".format(domain))
        print("证书：nginx 模式会自动 HTTP-01 补签；需要 *.{0} 泛域证书时，"
              "同一 AccessKey 已用于 DNS-01（Ali_Key/Ali_Secret），可重跑安装器 --tls on。".format(domain))
        return 0
    except AliyunDNSAuthError as e:
        removed = clear_saved_invalid_ali_credentials(ali_key, ali_secret)
        print("[凭据无效] {0}".format(e), file=sys.stderr)
        if removed:
            print("已清除本机保存的失效凭据：{0}".format(", ".join(removed)), file=sys.stderr)
        cmd_plan(domain, ip)
        return 6
    except (AliyunDNSApiError, RuntimeError) as e:
        print("[错误] {0}".format(e), file=sys.stderr)
        cmd_plan(domain, ip)
        return 5


def cmd_verify(args, domain):
    cf_token = load_cf_token(args.token)
    cf_key, cf_email = load_cf_key_email(args.cf_key, args.cf_email)
    cf_ok = bool(cf_token) or bool(cf_key and cf_email)

    ali_key, ali_secret = load_ali_credentials(args.ali_key_id, args.ali_key_secret)
    if bool(ali_key) != bool(ali_secret):
        print("[错误] 阿里云云解析需要同时提供 AccessKey ID 与 AccessKey Secret。", file=sys.stderr)
        return 3
    ali_ok = bool(ali_key and ali_secret)

    provider = choose_provider(args.provider, cf_ok, ali_ok)
    if not provider:
        print("[缺少凭据] 未提供 Cloudflare Token/Key 或阿里云 AccessKey ID/Secret，无法校验。",
              file=sys.stderr)
        return 3
    if provider == "cloudflare":
        if not cf_ok:
            print("[缺少凭据] 已指定 Cloudflare，但未提供有效 Token/Global Key。", file=sys.stderr)
            return 3
        try:
            cf = Cloudflare(token=cf_token, key=cf_key, email=cf_email)
            zone_id, zone_name = cf.find_zone(domain)
        except CloudflareAuthError as e:
            removed = clear_saved_invalid_credentials(cf_token, cf_key)
            print("[凭据无效] {0}".format(e), file=sys.stderr)
            if removed:
                print("已清除本机保存的失效凭据：{0}".format(", ".join(removed)), file=sys.stderr)
            return 6
        except RuntimeError as e:
            print("[校验失败] {0}".format(e), file=sys.stderr)
            return 5
        if not zone_id:
            print("[未找到 Zone] Cloudflare 凭据可通过鉴权，但当前账号/权限下找不到包含 {0} 的活动 Zone；"
                  "请确认 Token 具备该 Zone 的 Zone:Read 与 DNS:Edit 权限。".format(domain), file=sys.stderr)
            return 5
        print("[凭据有效] Cloudflare Zone：{0} ({1})".format(zone_name, zone_id))
        return 0

    if not ali_ok:
        print("[缺少凭据] 已指定阿里云云解析，但未提供 AccessKey ID/Secret。", file=sys.stderr)
        return 3
    try:
        ali = AliyunDNS(ali_key, ali_secret)
        zone_name = ali.find_zone(domain)
    except AliyunDNSAuthError as e:
        removed = clear_saved_invalid_ali_credentials(ali_key, ali_secret)
        print("[凭据无效] {0}".format(e), file=sys.stderr)
        if removed:
            print("已清除本机保存的失效凭据：{0}".format(", ".join(removed)), file=sys.stderr)
        return 6
    except (AliyunDNSApiError, RuntimeError) as e:
        print("[校验失败] {0}".format(e), file=sys.stderr)
        return 5
    if not zone_name:
        print("[未找到域名] 阿里云 AccessKey 可通过鉴权，但当前账号/权限下找不到包含 {0} 的云解析域名；"
              "请确认域名已添加到阿里云云解析 DNS，且 RAM 用户具备解析记录读写权限。".format(domain),
              file=sys.stderr)
        return 5
    print("[凭据有效] 阿里云云解析域名：{0}".format(zone_name))
    save_provider("aliyun")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(prog="ddnsto-dns", description="DDNSTO DNS 解析自检与 Cloudflare / 阿里云云解析同步")
    sub = parser.add_subparsers(dest="cmd")

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("-d", "--domain", default="", help="主域名，默认读 /opt/ddnsto/.env 的 MAIN_DOMAIN")
    common.add_argument("--ip", default="", help="期望的公网 IPv4，默认自动探测")
    common.add_argument("--provider", choices=["auto", "cloudflare", "aliyun"], default="auto",
                        help="DNS 服务商：auto(默认，按已保存选择/凭据判断) | cloudflare | aliyun")

    p_plan = sub.add_parser("plan", parents=[common], help="打印应添加的 DNS 记录")
    p_check = sub.add_parser("check", parents=[common], help="通过公共 DNS 校验解析")

    p_sync = sub.add_parser("sync", parents=[common], help="用 Cloudflare / 阿里云云解析 API 同步 A/泛解析")
    p_sync.add_argument("--token", default="", help="Cloudflare API Token（或 CF_Token 环境变量）")
    p_sync.add_argument("--cf-key", default="", help="Cloudflare Global API Key（配合 --cf-email）")
    p_sync.add_argument("--cf-email", default="", help="Cloudflare 账户邮箱")
    p_sync.add_argument("--ali-key-id", default="", help="阿里云 AccessKey ID（或 Ali_Key 环境变量）")
    p_sync.add_argument("--ali-key-secret", default="", help="阿里云 AccessKey Secret（或 Ali_Secret 环境变量）")
    p_sync.add_argument("--unproxy", action="store_true", help="把已存在的 Cloudflare 橙云代理记录改为 DNS only")
    p_sync.add_argument("--no-save", action="store_true", help="不把成功使用的凭据保存到 root-only 文件")

    p_verify = sub.add_parser("verify", parents=[common], help="校验 DNS 服务商凭据与域名权限")
    p_verify.add_argument("--token", default="", help="Cloudflare API Token（或 CF_Token 环境变量）")
    p_verify.add_argument("--cf-key", default="", help="Cloudflare Global API Key（配合 --cf-email）")
    p_verify.add_argument("--cf-email", default="", help="Cloudflare 账户邮箱")
    p_verify.add_argument("--ali-key-id", default="", help="阿里云 AccessKey ID（或 Ali_Key 环境变量）")
    p_verify.add_argument("--ali-key-secret", default="", help="阿里云 AccessKey Secret（或 Ali_Secret 环境变量）")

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
    if args.cmd == "verify":
        return cmd_verify(args, domain)
    return 2


if __name__ == "__main__":
    sys.exit(main())