#!/usr/bin/env python3
"""本地 mock Cloudflare API，仅供 test/run-tests.sh 使用，不连真实账号。

用法: mock_cf.py <port> <state.json> <request.log>
state.json 结构:
  {"records": [...], "next_id": 1, "rulesets": {"zone123": [...]},
   "ssl": {"zone123": "full"}}
Token 权限模拟:
  test-token-dummy  全权限
  token-no-dns      验证/列 zone/读 DNS 可，写 DNS 失败
  token-no-origin   rulesets 接口失败
  token-no-settings settings/ssl 接口失败
  token-no-tunnel   cfd_tunnel 接口失败
  token-other-acct  /accounts 只见 acct999，列 acct123 隧道
                    返回 success 空列表（无账户级权限实机形态），
                    创建报 10000
  token-no-acct-list /accounts 返回空列表，隧道接口正常
                    （只有 Tunnel Edit 缺 Account Settings Read）
  token-acct-list-fail /accounts 失败，隧道接口正常
  token-zone789-no-dns 只对 example.net 写 DNS 失败，其余全权限
  其他              9109 Invalid access token
Zones: example.com (zone123/acct123), example.org (zone456/acct123),
       example.net (zone789/acct456，跨账户场景)
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

PORT = int(sys.argv[1])
STATE_FILE = sys.argv[2]
LOG_FILE = sys.argv[3]
ZONES = [
    {"id": "zone123", "name": "example.com", "status": "active",
     "account": {"id": "acct123", "name": "Test Account"}},
    {"id": "zone456", "name": "example.org", "status": "active",
     "account": {"id": "acct123", "name": "Test Account"}},
    {"id": "zone789", "name": "example.net", "status": "active",
     "account": {"id": "acct456", "name": "Second Account"}},
]
ZONE_IDS = {z["id"] for z in ZONES}
TOKENS = {"test-token-dummy", "token-no-dns", "token-no-origin",
          "token-no-settings", "token-no-tunnel",
          "token-other-acct", "token-no-acct-list",
          "token-acct-list-fail", "token-zone789-no-dns"}


def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except Exception:
        return {"records": [], "next_id": 1, "rulesets": {}, "ssl": {},
                "tunnels": []}


def save_state(state):
    with open(STATE_FILE, "w") as f:
        json.dump(state, f)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def ok(self, result):
        self.reply(200, {"success": True, "errors": [], "result": result})

    def err(self, code, err_code, message):
        self.reply(code, {"success": False,
                          "errors": [{"code": err_code, "message": message}],
                          "result": None})

    def body_json(self):
        length = int(self.headers.get("Content-Length") or 0)
        if not length:
            return {}
        return json.loads(self.rfile.read(length))

    def handle_req(self, method):
        with open(LOG_FILE, "a") as f:
            f.write(f"{method} {self.path}\n")
        auth = self.headers.get("Authorization") or ""
        token = auth.removeprefix("Bearer ")
        if token not in TOKENS:
            self.err(403, 9109, "Invalid access token")
            return
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)
        state = load_state()
        records = state.setdefault("records", [])
        rulesets = state.setdefault("rulesets", {})
        ssl = state.setdefault("ssl", {})
        tunnels = state.setdefault("tunnels", [])

        if method == "GET" and path == "/user/tokens/verify":
            self.ok({"id": "tok1", "status": "active"})
            return

        if method == "GET" and path == "/zones":
            name = qs.get("name", [""])[0]
            result = [z for z in ZONES if not name or z["name"] == name]
            self.ok(result)
            return

        if method == "GET" and path == "/accounts":
            if token == "token-other-acct":
                self.ok([{"id": "acct999", "name": "Other Account"}])
            elif token == "token-no-acct-list":
                self.ok([])
            elif token == "token-acct-list-fail":
                self.err(403, 9109, "Unauthorized to access requested resource")
            else:
                self.ok([{"id": "acct123", "name": "Test Account"},
                         {"id": "acct456", "name": "Second Account"}])
            return

        parts = [p for p in path.split("/") if p]
        # Cloudflare Tunnel (account scoped)
        if len(parts) >= 3 and parts[0] == "accounts" \
                and parts[2] == "cfd_tunnel":
            if token == "token-no-tunnel":
                self.err(403, 10000, "Authentication error: tunnel denied")
                return
            if token == "token-other-acct":
                # 无该账户账户级权限：列隧道 success 空列表，
                # 创建 10000（rabisu sg 实机形态）
                if method == "GET" and len(parts) == 3:
                    self.ok([])
                else:
                    self.err(200, 10000, "Authentication error")
                return
            if parts[1] not in ("acct123", "acct456"):
                self.err(404, 10000, "Account not found")
                return
            account = parts[1]
            rest = parts[3:]
            if not rest:
                if method == "GET":
                    name = qs.get("name", [""])[0]
                    self.ok([t for t in tunnels
                             if t.get("account", "acct123") == account
                             and not t.get("deleted_at")
                             and (not name or t["name"] == name)])
                    return
                if method == "POST":
                    data = self.body_json()
                    tid = f"tunnel{state.get('next_id', 1)}"
                    state["next_id"] = state.get("next_id", 1) + 1
                    tun = {"id": tid, "name": data.get("name", ""),
                           "account": account,
                           "config_src": data.get("config_src", ""),
                           "status": "healthy", "deleted_at": None,
                           "token": f"mock-tunnel-token-{tid}",
                           "config": {"ingress": []}}
                    tunnels.append(tun)
                    save_state(state)
                    self.ok(tun)
                    return
            if rest:
                tid = rest[0]
                tun = next((t for t in tunnels if t["id"] == tid
                            and t.get("account", "acct123") == account
                            and not t.get("deleted_at")), None)
                if tun is None:
                    self.err(404, 10000, "Tunnel not found")
                    return
                if len(rest) == 1 and method == "GET":
                    self.ok(tun)
                    return
                if len(rest) == 1 and method == "DELETE":
                    tun["deleted_at"] = "2026-12-14T00:00:00Z"
                    tun["status"] = "inactive"
                    save_state(state)
                    self.ok({"id": tid})
                    return
                if rest[1:] == ["configurations"] and method == "PUT":
                    data = self.body_json()
                    tun["config"] = data.get("config", {})
                    save_state(state)
                    self.ok({"tunnel_id": tid, "version": 1,
                             "config": tun["config"]})
                    return
                if rest[1:] == ["configurations"] and method == "GET":
                    self.ok({"tunnel_id": tid, "version": 1,
                             "config": tun.get("config", {})})
                    return
                if rest[1:] == ["token"] and method == "GET":
                    self.ok(tun["token"])
                    return
                if rest[1:] == ["connections"] and method == "DELETE":
                    self.ok([])
                    return
            self.err(404, 7003, "No route")
            return

        if len(parts) < 2 or parts[0] != "zones" or parts[1] not in ZONE_IDS:
            self.err(404, 7003, "No route")
            return
        zone_id = parts[1]
        rest = parts[2:]

        # DNS records
        if rest and rest[0] == "dns_records":
            if method == "GET" and len(rest) == 1:
                rtype = qs.get("type", [""])[0]
                name = qs.get("name", [""])[0]
                self.ok([r for r in records
                         if r.get("zone_id", "zone123") == zone_id
                         and (not rtype or r["type"] == rtype)
                         and (not name or r["name"] == name)])
                return
            if (token == "token-no-dns"
                    or (token == "token-zone789-no-dns"
                        and zone_id == "zone789")) \
                    and method in ("POST", "PUT", "DELETE"):
                self.err(403, 10000, "Authentication error: DNS write denied")
                return
            if method == "POST" and len(rest) == 1:
                data = self.body_json()
                rec = dict(data)
                rec["id"] = f"rec{state.get('next_id', 1)}"
                rec["zone_id"] = zone_id
                state["next_id"] = state.get("next_id", 1) + 1
                records.append(rec)
                save_state(state)
                self.ok(rec)
                return
            if len(rest) == 2:
                rid = rest[1]
                if method == "PUT":
                    data = self.body_json()
                    for i, r in enumerate(records):
                        if r["id"] == rid:
                            records[i] = dict(data, id=rid, zone_id=zone_id)
                            save_state(state)
                            self.ok(records[i])
                            return
                    self.err(404, 81044, "Record does not exist")
                    return
                if method == "DELETE":
                    state["records"] = [r for r in records if r["id"] != rid]
                    save_state(state)
                    self.ok({"id": rid})
                    return

        # Zone settings SSL
        if rest == ["settings", "ssl"]:
            if token == "token-no-settings":
                self.err(403, 10000, "Authentication error: settings denied")
                return
            if method == "GET":
                self.ok({"id": "ssl", "value": ssl.get(zone_id, "full")})
                return
            if method == "PATCH":
                data = self.body_json()
                ssl[zone_id] = data.get("value", "full")
                save_state(state)
                self.ok({"id": "ssl", "value": ssl[zone_id]})
                return

        # Rulesets
        if rest and rest[0] == "rulesets":
            if token == "token-no-origin":
                self.err(403, 10000, "Authentication error: rulesets denied")
                return
            zone_rulesets = rulesets.setdefault(zone_id, [])
            if method == "GET" and len(rest) == 1:
                self.ok([{k: v for k, v in rs.items() if k != "rules"}
                         for rs in zone_rulesets])
                return
            if method == "POST" and len(rest) == 1:
                data = self.body_json()
                rs = dict(data)
                rs["id"] = f"rs{state.get('next_id', 1)}"
                state["next_id"] = state.get("next_id", 1) + 1
                zone_rulesets.append(rs)
                save_state(state)
                self.ok(rs)
                return
            if len(rest) == 2:
                rsid = rest[1]
                for rs in zone_rulesets:
                    if rs["id"] == rsid:
                        if method == "GET":
                            self.ok(rs)
                            return
                        if method == "PUT":
                            data = self.body_json()
                            rs["rules"] = data.get("rules", [])
                            save_state(state)
                            self.ok(rs)
                            return
                self.err(404, 10000, "Ruleset not found")
                return

        self.err(404, 7003, "No route")

    def do_GET(self):
        self.handle_req("GET")

    def do_POST(self):
        self.handle_req("POST")

    def do_PUT(self):
        self.handle_req("PUT")

    def do_PATCH(self):
        self.handle_req("PATCH")

    def do_DELETE(self):
        self.handle_req("DELETE")


if __name__ == "__main__":
    save_state(load_state())
    HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
