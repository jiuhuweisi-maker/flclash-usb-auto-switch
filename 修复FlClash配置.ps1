param(
    [switch]$ForceBackup,
    [switch]$Quiet,
    [ValidateSet("Keep", "Base", "Japan", "UsbTun")]
    [string]$TargetProfile = "Keep",
    [int]$UsbPort = 17890,
    [string]$BaseProfileId = "",
    [string]$FallbackProxyName = ""
)

$ErrorActionPreference = "Stop"
$ClashDir = Join-Path $env:APPDATA "com.follow\clash"
$SharedPrefs = Join-Path $ClashDir "shared_preferences.json"
$DatabasePath = Join-Path $ClashDir "database.sqlite"
$ProfilesDir = Join-Path $ClashDir "profiles"
$UsbTunProfileId = "390000000000000001"
$UsbTunProfile = Join-Path $ProfilesDir "$UsbTunProfileId.yaml"
$BackupDir = Join-Path $ClashDir ("backup_" + (Get-Date -Format "yyyyMMdd"))

if (-not (Test-Path -LiteralPath $SharedPrefs)) {
    throw "FlClash shared_preferences.json not found: $SharedPrefs"
}

$flRunning = Get-Process -Name "FlClash" -ErrorAction SilentlyContinue
if ($flRunning -and -not $Quiet) {
    Write-Warning "FlClash.exe is currently running; closing it first is recommended so it does not overwrite shared_preferences.json on exit."
}

if ($ForceBackup -or -not (Test-Path -LiteralPath $BackupDir)) {
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    Copy-Item -LiteralPath $SharedPrefs -Destination (Join-Path $BackupDir "shared_preferences.json.bak") -Force
    if (Test-Path -LiteralPath $DatabasePath) {
        Copy-Item -LiteralPath $DatabasePath -Destination (Join-Path $BackupDir "database.sqlite.bak") -Force
    }
}

$pyCode = @'
import ipaddress, json, sqlite3, time
from pathlib import Path

sp_path = Path(r"__SP__")
db_path = Path(r"__DB__")
profiles_dir = Path(r"__PROFILES__")
usb_path = Path(r"__USB__")
target_profile = "__TARGET__"
usb_port = int("__USBPORT__")
arg_base_id = "__BASEID__".strip()
arg_fallback = "__FALLBACK__".strip()

USB_TUN_ID = 390000000000000001


def parse_profile_text(raw: str):
    try:
        obj = json.loads(raw)
        if isinstance(obj, dict):
            return obj, True
    except Exception:
        pass
    try:
        import yaml
        obj = yaml.safe_load(raw)
        if isinstance(obj, dict):
            return obj, False
    except Exception:
        pass
    return None, False


def detect_base_profile():
    candidates = []
    if db_path.exists():
        conn = sqlite3.connect(str(db_path))
        rows = conn.execute(
            'SELECT id, type, label, current_group_name, selected_map FROM profiles WHERE id != ? ORDER BY "order" ASC',
            (USB_TUN_ID,),
        ).fetchall()
        conn.close()
        for pid, ptype, label, grp_name, sel_map in rows:
            pfile = profiles_dir / f"{pid}.yaml"
            if pfile.exists() and pfile.stat().st_size > 0:
                candidates.append((int(pid), ptype, label, grp_name, sel_map, pfile))

    if arg_base_id:
        for c in candidates:
            if str(c[0]) == arg_base_id:
                return c
        pfile = profiles_dir / f"{arg_base_id}.yaml"
        if pfile.exists() and pfile.stat().st_size > 0:
            return (int(arg_base_id), "unknown", "", "", "{}", pfile)

    # Prefer remote URL profiles with non-empty config, then any valid profile
    for c in candidates:
        if c[1] == "url":
            return c
    return candidates[0] if candidates else None


base_info = detect_base_profile()
base_id = base_info[0] if base_info else None
base_path = base_info[5] if base_info else None

# 1. Patch shared_preferences.json (persists across subscription updates)
sp = json.loads(sp_path.read_text(encoding="utf-8-sig"))
fc = json.loads(sp["flutter.config"])
patch = fc.setdefault("patchClashConfig", {})

if target_profile in ("Base", "Japan") and base_id is not None:
    fc["currentProfileId"] = base_id
elif target_profile == "UsbTun":
    fc["currentProfileId"] = USB_TUN_ID

vpn = fc.setdefault("vpnProps", {})
vpn["enable"] = True
vpn["systemProxy"] = True
vpn["ipv6"] = False

# Fix TUN MTU mismatch (9000 -> 1500 to match RNDIS/WLAN 1500)
tun = patch.setdefault("tun", {})
tun["enable"] = True
tun["mtu"] = 1500
tun_override = patch.setdefault("tun-override", {})
tun_override["mtu"] = 1500
tun_override_keys = patch.setdefault("tun-override-keys", [])
if "mtu" not in tun_override_keys:
    tun_override_keys.append("mtu")

# Ensure fallback-filter override applies and covers Google / Gemini / Antigravity / Microsoft
dns = patch.setdefault("dns", {})
ff = dns.setdefault("fallback-filter", {})
ff["geoip"] = True
ff["geoip-code"] = "CN"
ff["geosite"] = ["gfw"]
domains = list(ff.get("domain") or [])
for d in [
    "+.google.com",
    "+.googleapis.com",
    "+.gstatic.com",
    "+.googleusercontent.com",
    "+.gemini.google.com",
    "+.aistudio.google.com",
    "+.ai.dev",
    "+.deepmind.com",
    "+.deepmind.google",
    "+.facebook.com",
    "+.youtube.com",
    "+.microsoft.com",
    "+.microsoftonline.com",
    "+.office.com",
    "+.office365.com",
    "+.live.com",
    "+.bing.com",
    "+.msn.com",
]:
    if d not in domains:
        domains.append(d)
ff["domain"] = domains

dns_override_keys = patch.setdefault("dns-override-keys", [])
if "fallback-filter" not in dns_override_keys:
    dns_override_keys.append("fallback-filter")

sp["flutter.config"] = json.dumps(fc, ensure_ascii=False, separators=(",", ":"))
sp_path.write_text(json.dumps(sp, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
print(f"Patched shared_preferences.json: currentProfileId={fc.get('currentProfileId')}, tun.mtu=1500.")

# 2. Patch base profile and dynamically extract fallback proxy + server IPs
quic_rule = "AND,((NETWORK,UDP),(DST-PORT,443)),REJECT"
ms_copilot_domains = [
    "account.microsoft.com",
    "api.accounts.microsoft.com",
    "fd.api.iris.microsoft.com",
    "ris.api.iris.microsoft.com",
    "copilot.cloud.microsoft",
    "m365.cloud.microsoft",
    "sydney.bing.com",
    "api.edge.bing.com",
    "rewards.bing.com",
    "mss.office.com",
    "usgov.mss.office.com",
    "www.office.com",
    "edge-consumer-static.azureedge.net",
    "copilot.microsoft.com",
    "copilot.com",
    "copilot.ai",
    "cloud.microsoft",
    "core.microsoft",
    "bing.com",
    "bing.net",
    "bingapis.com",
    "edgeservices.bing.com",
    "edge.microsoft.com",
    "login.microsoft.com",
    "graph.microsoft.com",
    "substrate.office.com",
    "ecs.office.com",
    "config.edge.skype.com",
    "browser.events.data.microsoft.com",
    "browser.pipe.aria.microsoft.com",
    "msn.com",
    "login.live.com",
    "login.microsoftonline.com",
]
google_ai_domains = [
    "gemini.google.com",
    "generativelanguage.googleapis.com",
    "aistudio.google.com",
    "google.com",
    "googleapis.com",
    "gstatic.com",
    "googleusercontent.com",
    "gvt1.com",
    "gvt2.com",
    "pki.goog",
    "withgoogle.com",
    "deepmind.com",
    "deepmind.google",
    "ai.dev",
    "antigravity.google",
    "x.com",
    "twitter.com",
    "twimg.com",
    "openai.com",
    "chatgpt.com",
    "anthropic.com",
    "claude.ai",
    "github.com",
    "githubusercontent.com",
]

fallback_proxy = None
proxy_ip_rules = []

if base_path and base_path.exists():
    raw = base_path.read_text(encoding="utf-8-sig")
    prof, is_json = parse_profile_text(raw)
    if isinstance(prof, dict):
        proxies_list = [p for p in (prof.get("proxies") or []) if isinstance(p, dict)]
        # Collect proxy server IPv4s dynamically to prevent TUN routing loops without hardcoding personal IPs
        seen_ips = set()
        for p in proxies_list:
            srv = str(p.get("server") or "").strip()
            try:
                ip_obj = ipaddress.ip_address(srv)
                if ip_obj.version == 4 and srv not in seen_ips:
                    seen_ips.add(srv)
                    proxy_ip_rules.append(f"IP-CIDR,{srv}/32,DIRECT,no-resolve")
            except ValueError:
                pass

        # Pick fallback proxy: explicit arg -> selected_map of base profile -> first proxy
        wanted_name = arg_fallback
        if not wanted_name and base_info and base_info[4]:
            try:
                smap = json.loads(base_info[4])
                grp_key = base_info[3] or (prof.get("proxy-groups") or [{}])[0].get("name", "")
                if grp_key and smap.get(grp_key) not in (None, "", "DIRECT", "REJECT"):
                    wanted_name = smap[grp_key]
            except Exception:
                pass
        if wanted_name:
            fallback_proxy = next((p for p in proxies_list if p.get("name") == wanted_name), None)
        if not fallback_proxy and proxies_list:
            fallback_proxy = proxies_list[0]

        # Patch base profile rules when JSON-formatted (FlClash native storage format)
        if is_json:
            pdns = prof.setdefault("dns", {})
            pff = pdns.setdefault("fallback-filter", {})
            pff["geoip"] = True
            pff["geoip-code"] = "CN"
            pff["geosite"] = ["gfw"]
            pff["domain"] = domains

            grp = base_info[3] or (prof.get("proxy-groups") or [{}])[0].get("name") or "\u8282\u70b9\u9009\u62e9"
            rules = list(prof.get("rules") or [])
            ms_copilot_rules = [f"DOMAIN-SUFFIX,{d},{grp}" for d in ms_copilot_domains[:13]]
            extra_rules = [f"DOMAIN-SUFFIX,{d},{grp}" for d in google_ai_domains[:18]]

            if quic_rule not in rules:
                insert_idx = 0
                for idx, r in enumerate(rules):
                    if isinstance(r, str) and (r.startswith("IP-CIDR,") or r.startswith("IP-CIDR6,")):
                        insert_idx = idx + 1
                    else:
                        break
                rules.insert(insert_idx, quic_rule)

            ms_anchor = len(rules)
            for target in ["DOMAIN-SUFFIX,microsoft.com,DIRECT", "GEOIP,CN,DIRECT", f"MATCH,{grp}"]:
                if target in rules:
                    ms_anchor = min(ms_anchor, rules.index(target))
            ms_to_insert = [r for r in ms_copilot_rules if r not in rules]
            if ms_to_insert:
                rules[ms_anchor:ms_anchor] = ms_to_insert

            anchor = len(rules)
            for target in ["GEOIP,CN,DIRECT", f"MATCH,{grp}"]:
                if target in rules:
                    anchor = min(anchor, rules.index(target))
            to_insert = [r for r in extra_rules if r not in rules]
            if to_insert:
                rules[anchor:anchor] = to_insert

            prof["rules"] = rules
            base_path.write_text(json.dumps(prof, ensure_ascii=False, indent=2), encoding="utf-8")
            print(f"Patched base profile {base_id}.yaml: rules={len(rules)}.")

# 3. Create / maintain unified seamless profile (390000000000000001.yaml)
usb_rules = list(proxy_ip_rules) + [
    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
    "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve",
    "IP-CIDR,224.0.0.0/4,DIRECT,no-resolve",
    "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
    quic_rule,
    "DOMAIN,cn.bing.com,DIRECT",
]
for d in ms_copilot_domains + google_ai_domains:
    usb_rules.append(f"DOMAIN-SUFFIX,{d},Phone-USB")
for d in [
    "delivery.mp.microsoft.com",
    "windowsupdate.com",
    "officecdn.microsoft.com",
    "cdn.office.net",
    "sharepoint.cn",
    "partner.outlook.cn",
    "microsoftonline.cn",
    "windowsazure.cn",
    "chinacloudapi.cn",
    "msftconnecttest.com",
    "msftncsi.com",
    "apple.com.cn",
    "icloud.com.cn",
    "steamchina.com",
    "steamcontent.com",
    "qq.com",
    "weixin.com",
    "gtimg.com",
    "qqmail.com",
    "bilibili.com",
    "hdslb.com",
    "taobao.com",
    "tmall.com",
    "alicdn.com",
    "alipay.com",
    "aliyundrive.com",
    "alipan.com",
    "jd.com",
    "360buyimg.com",
    "baidu.com",
    "baidustatic.com",
    "zhihu.com",
    "zhimg.com",
    "douyin.com",
    "xiaohongshu.com",
    "163.com",
    "126.net",
    "netease.com",
    "weibo.com",
    "douban.com",
    "meituan.com",
    "edu.cn",
    "gov.cn",
    "cn",
]:
    usb_rules.append(f"DOMAIN-SUFFIX,{d},DIRECT")
usb_rules.extend(["GEOIP,CN,DIRECT", "MATCH,Phone-USB"])

usb_proxies = [
    {
        "name": "Phone-USB-SOCKS5",
        "type": "socks5",
        "server": "127.0.0.1",
        "port": usb_port,
        "udp": False,
    }
]
usb_groups = [
    {
        "name": "Phone-USB",
        "type": "select",
        "proxies": ["Phone-USB-SOCKS5"],
    }
]

if fallback_proxy:
    fb_name = fallback_proxy.get("name", "Fallback-Node")
    usb_proxies.append(fallback_proxy)
    usb_groups = [
        {
            "name": "Auto-Exit",
            "type": "fallback",
            "proxies": ["Phone-USB-SOCKS5", fb_name],
            "url": "http://www.gstatic.com/generate_204",
            "interval": 3,
            "timeout": 2000,
            "lazy": False,
        },
        {
            "name": "Phone-USB",
            "type": "select",
            "proxies": ["Auto-Exit", "Phone-USB-SOCKS5", fb_name, "DIRECT"],
        },
    ]

usb_profile_obj = {
    "mode": "rule",
    "log-level": "warning",
    "allow-lan": False,
    "ipv6": False,
    "keep-alive-idle": 15,
    "keep-alive-interval": 30,
    "external-controller": "",
    "dns": {
        "enable": True,
        "ipv6": False,
        "prefer-h3": False,
        "respect-rules": True,
        "enhanced-mode": "redir-host",
        "fake-ip-range": "198.18.0.1/16",
        "fake-ip-filter": [
            "*.lan",
            "*.local",
            "+.ts.net",
            "+.msftconnecttest.com",
            "+.msftncsi.com",
            "localhost.ptlogin2.qq.com",
        ],
        "default-nameserver": ["223.5.5.5", "119.29.29.29"],
        "nameserver": ["https://doh.pub/dns-query", "https://dns.alidns.com/dns-query"],
        "fallback": ["tls://8.8.4.4", "tls://1.1.1.1"],
        "fallback-filter": {
            "geoip": True,
            "geoip-code": "CN",
            "geosite": ["gfw"],
            "ipcidr": ["240.0.0.0/4"],
            "domain": domains,
        },
    },
    "sniffer": {
        "enable": True,
        "parse-pure-ip": True,
        "override-destination": False,
        "skip-domain": [
            "+.office.com",
            "+.microsoft.com",
            "+.microsoftonline.com",
            "+.live.com",
            "+.windows.com",
            "Mijia Cloud",
            "+.push.apple.com",
        ],
        "sniff": {
            "TLS": {"ports": [443, 8443]},
            "HTTP": {"ports": [80, "8080-8880"]},
        },
    },
    "proxies": usb_proxies,
    "proxy-groups": usb_groups,
    "rules": usb_rules,
}
usb_path.write_text(json.dumps(usb_profile_obj, ensure_ascii=False, indent=2), encoding="utf-8")

# 4. Register unified profile in FlClash database.sqlite
if db_path.exists():
    conn = sqlite3.connect(str(db_path))
    cur = conn.cursor()
    cur.execute("SELECT id FROM profiles WHERE id = ?", (USB_TUN_ID,))
    exists = cur.fetchone() is not None
    has_auto = len(usb_groups) > 1
    sel_val = "Auto-Exit" if has_auto else "Phone-USB-SOCKS5"
    sel_map = json.dumps({"Phone-USB": sel_val, "GLOBAL": sel_val}, ensure_ascii=False, separators=(",", ":"))
    now_sec = int(time.time())
    usb_label = "\u624b\u673aUSB+\u70ed\u70b9\u65e0\u611f\u5207\u6362" if has_auto else "\u624b\u673aUSB-TUN"
    if exists:
        cur.execute(
            'UPDATE profiles SET type=?, label=?, current_group_name=?, last_update_date=?, auto_update=0, selected_map=? WHERE id=?',
            ("file", usb_label, "Phone-USB", now_sec, sel_map, USB_TUN_ID),
        )
    else:
        cur.execute('SELECT COALESCE(MAX("order"), 0) + 1 FROM profiles')
        next_order = cur.fetchone()[0]
        cur.execute(
            'INSERT INTO profiles (id, type, label, current_group_name, url, age_secret_key, last_update_date, extend_type, script_id, match_target, auto_update_duration_millis, subscription_info, auto_update, selected_map, unfold_set, "order", overrides, exit_targets) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
            (USB_TUN_ID, "file", usb_label, "Phone-USB", "", None, now_sec, "standard", None, None, 86400000, None, 0, sel_map, "[]", next_order, None, "{}"),
        )
    conn.commit()
    conn.close()
    print(f"Registered FlClash profile {USB_TUN_ID} (Auto-Exit={has_auto}, port=127.0.0.1:{usb_port}).")
'@

$pyCode = $pyCode.Replace("__SP__", $SharedPrefs).Replace("__DB__", $DatabasePath).Replace("__PROFILES__", $ProfilesDir).Replace("__USB__", $UsbTunProfile).Replace("__TARGET__", $TargetProfile).Replace("__USBPORT__", [string]$UsbPort).Replace("__BASEID__", $BaseProfileId).Replace("__FALLBACK__", $FallbackProxyName)
$out = $pyCode | python -
if (-not $Quiet) {
    $out | ForEach-Object { Write-Host $_ }
    Write-Host "[FlClash-Fix] Done."
}
