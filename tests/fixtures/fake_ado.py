#!/usr/bin/env python3
"""fake_ado.py — a tiny STATEFUL fake of the Azure DevOps Work Item Tracking
REST API, implementing exactly the endpoints issues-ado.sh calls, with a
minimal WIQL evaluator so list/any-claimable/blocked genuinely filter.

Covers (project prefix ignored; routing keys off the /_apis/wit/... suffix):
  POST /_apis/wit/wiql                    {query}         -> {workItems:[{id}]}
  POST /_apis/wit/workitemsbatch          {ids,fields} or {ids,$expand} -> {value:[{id,fields,relations?}]}
                                          (more than 200 ids is a 400, as on real ADO)
                                          (both at once is a 400, as on real ADO)
  POST /_apis/wit/workitems/$Type         json-patch      -> {id,fields}   (create)
  GET  /_apis/wit/workitems/{id}                          -> {id,fields} / 404
  GET  /_apis/wit/workitems/{id}?$expand=relations       -> {id,fields,relations}
  PATCH/_apis/wit/workitems/{id}          json-patch      -> {id,fields}
                                          (op add /relations/- appends a relation;
                                          a duplicate is a 400, as on real ADO)
  GET  /_apis/wit/workItems/{id}/comments                 -> {comments:[{id,text,createdDate}],
                                          continuationToken?}; newest first unless
                                          order=asc, COMMENT_PAGE per response (#736)
  POST /_apis/wit/workItems/{id}/comments {text}          -> {id,text}

Auth is accepted but ignored. State lives in memory for the process lifetime.
The chosen port is printed as "LISTENING <port>" on the first stdout line.
"""
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

DONE = {"Closed", "Done", "Resolved", "Removed", "Completed"}
ITEMS = {}   # id -> {"fields": {...}, "comments": [text, ...]}
NEXT = [1]
COMMENT_PAGE = 2   # small, so any thread of three or more comments is paged

def seed(title, tags, state):
    n = NEXT[0]; NEXT[0] += 1
    ITEMS[n] = {"fields": {"System.Title": title, "System.Description": f"seed {title}",
                           "System.Tags": tags, "System.State": state}, "comments": []}
    return n

# id 1 is deliberately UNTAGGED + not-done: it must stay claimable, proving that
# `[System.Tags] NOT CONTAINS ...` does not drop tag-less work items.
seed("Unlabeled ready", "", "Active")            # 1: claimable
seed("Has P1 tag", "P1", "New")                  # 2: claimable
seed("Blocked on design", "needs-design", "Active")  # 3: blocked
seed("Already claimed", "working", "Active")     # 4: working
seed("Finished work", "", "Closed")              # 5: closed

def tags_of(n):
    return [t.strip() for t in (ITEMS[n]["fields"].get("System.Tags") or "").split(";") if t.strip()]

def wiql_matches(n, q):
    state = ITEMS[n]["fields"].get("System.State") or ""
    tags = set(tags_of(n))
    work = q

    # State membership.
    m = re.search(r"System\.State\]\s+NOT IN \(([^)]*)\)", work)
    if m and state in set(re.findall(r"'([^']+)'", m.group(1))):
        return False
    m = re.search(r"System\.State\]\s+IN \(([^)]*)\)", work)
    if m and state not in set(re.findall(r"'([^']+)'", m.group(1))):
        return False

    # NOT CONTAINS tags: each named tag must be absent.
    for t in re.findall(r"System\.Tags\]\s+NOT CONTAINS '([^']+)'", work):
        if t in tags:
            return False

    # Parenthesised OR-group of CONTAINS (the `blocked` query): at least one.
    org = re.search(r"\(([^)]*CONTAINS[^)]*)\)", work)
    or_tags = []
    if org:
        or_tags = re.findall(r"CONTAINS '([^']+)'", org.group(1))
        work = work[:org.start()] + work[org.end():]  # don't double-count below

    # Remaining mandatory CONTAINS (working-state filter, --label): each present.
    work_wo_not = re.sub(r"System\.Tags\]\s+NOT CONTAINS '[^']+'", "", work)
    for t in re.findall(r"System\.Tags\]\s+CONTAINS '([^']+)'", work_wo_not):
        if t not in tags:
            return False

    if or_tags and not (set(or_tags) & tags):
        return False
    return True

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj=None):
        self.send_response(code)
        if obj is not None:
            body = json.dumps(obj).encode()
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_header("Content-Length", "0")
            self.end_headers()

    def _body(self):
        n = int(self.headers.get("Content-Length", 0) or 0)
        return json.loads(self.rfile.read(n) or b"{}") if n else {}

    def _view(self, n, fields=None, relations=False):
        f = ITEMS[n]["fields"]
        if fields:
            f = {k: f.get(k) for k in fields if k in f or k == "System.Id"}
        view = {"id": n, "fields": {k: v for k, v in ITEMS[n]["fields"].items()}}
        if relations:
            view["relations"] = list(ITEMS[n].get("relations", []))
        return view

    def do_GET(self):
        path = self.path.split("?", 1)[0].lower()
        m = re.search(r"/_apis/wit/workitems/(\d+)/comments$", path)
        if m:
            n = int(m.group(1))
            if n in ITEMS:
                q = parse_qs(urlsplit(self.path).query)
                rows = [{"id": i + 1, "text": t, "createdDate": "2026-01-01T%02d:%02d:%02d.12Z" % (i // 3600, i // 60 % 60, i % 60)}
                        for i, t in enumerate(ITEMS[n]["comments"])]
                if q.get("order", ["desc"])[0].lower() != "asc":
                    rows.reverse()
                # The token has characters that must be escaped in a URL, as base64 tokens do.
                token = q.get("continuationToken", ["at+/=0"])[0]
                if not re.fullmatch(r"at\+/=\d+", token):
                    return self._send(400, {"message": "bad continuationToken"})
                start = int(token[len("at+/="):])
                page = {"totalCount": len(rows), "comments": rows[start:start + COMMENT_PAGE]}
                if start + COMMENT_PAGE < len(rows):
                    page["continuationToken"] = "at+/=%d" % (start + COMMENT_PAGE)
                return self._send(200, page)
            return self._send(200, {"comments": []})
        m = re.search(r"/_apis/wit/workitems/(\d+)$", path)
        if m:
            n = int(m.group(1))
            if n in ITEMS:
                return self._send(200, self._view(n, relations="$expand=relations" in self.path.lower()))
            return self._send(404, {"message": "does not exist"})
        return self._send(404, {"message": "not found"})

    def _apply_patch(self, n, ops):
        for op in ops:
            path = op.get("path", "")
            if path.startswith("/fields/"):
                ITEMS[n]["fields"][path[len("/fields/"):]] = op.get("value")
            elif path == "/relations/-":
                rel = op.get("value") or {}
                target = (rel.get("url") or "").rstrip("/").rsplit("/", 1)[-1]
                if not target.isdigit() or int(target) not in ITEMS:
                    return "work item %s does not exist" % target
                rels = ITEMS[n].setdefault("relations", [])
                if any(r.get("rel") == rel.get("rel") and r.get("url") == rel.get("url") for r in rels):
                    return "Relation already exists"
                rels.append({"rel": rel.get("rel"), "url": rel.get("url"), "attributes": {}})
        return None

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        low = path.lower()
        body = self._body()
        if low.endswith("/_apis/wit/wiql"):
            q = body.get("query", "")
            hits = [n for n in sorted(ITEMS) if wiql_matches(n, q)]
            return self._send(200, {"workItems": [{"id": n} for n in hits]})
        if low.endswith("/_apis/wit/workitemsbatch"):
            ids = body.get("ids", [])
            if len(ids) > 200:   # the real API's cap on one batch (#499)
                return self._send(400, {"message": "The maximum number of work items in a batch request is 200."})
            fields = body.get("fields")
            expand = str(body.get("$expand") or "").lower()
            if fields and expand:
                return self._send(400, {"message": "The expand parameter can not be used with the fields parameter."})
            val = [self._view(n, fields, relations=expand in ("relations", "all")) for n in ids if n in ITEMS]
            return self._send(200, {"value": val})
        m = re.search(r"/_apis/wit/workitems/%24", low)
        if m:  # create
            n = NEXT[0]; NEXT[0] += 1
            ITEMS[n] = {"fields": {"System.State": "New"}, "comments": []}
            self._apply_patch(n, body if isinstance(body, list) else [])
            return self._send(200, self._view(n))
        m = re.search(r"/_apis/wit/workitems/(\d+)/comments$", low)
        if m:
            n = int(m.group(1))
            if n in ITEMS:
                ITEMS[n]["comments"].append(body.get("text", ""))
                return self._send(200, {"id": 1, "text": body.get("text", "")})
            return self._send(404, {"message": "no item"})
        return self._send(404, {"message": "not found"})

    def do_PATCH(self):
        path = self.path.split("?", 1)[0].lower()
        body = self._body()
        m = re.search(r"/_apis/wit/workitems/(\d+)$", path)
        if m:
            n = int(m.group(1))
            if n not in ITEMS:
                return self._send(404, {"message": "no item"})
            err = self._apply_patch(n, body if isinstance(body, list) else [])
            if err:
                return self._send(400, {"message": err})
            return self._send(200, self._view(n))
        return self._send(404, {"message": "not found"})

if __name__ == "__main__":
    requested = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = ThreadingHTTPServer(("127.0.0.1", requested), H)
    print("LISTENING %d" % server.server_address[1], flush=True)
    server.serve_forever()
