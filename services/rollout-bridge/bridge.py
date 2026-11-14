"""rollout-bridge: the only thing that talks to IoT Jobs.

Kargo's `http` promotion steps call it:

  POST /jobs        create an IoT Job for one commit and a set of thing groups
  GET  /jobs/{id}   collapsed job status: IN_PROGRESS | SUCCEEDED | FAILED | CANCELED
  GET  /healthz

The job document is built from files in Git *at the promoted commit*:
`jobTemplatePath` with {{revision}}, {{configPath}} and "{{config}}" filled in,
where "{{config}}" (quotes included) becomes the JSON object at `configPath`.
"""

import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import boto3
from botocore.exceptions import ClientError

REGION = os.environ["AWS_REGION"]
THING_GROUPS = json.loads(os.environ["THING_GROUPS_JSON"])  # name -> ARN
GITHUB_TOKEN = os.environ.get("GITHUB_TOKEN", "").strip()
PORT = int(os.environ.get("PORT", "8080"))

iot = boto3.client("iot", region_name=REGION)

BAD_EXECUTION_STATES = ["FAILED", "TIMED_OUT", "REJECTED", "REMOVED", "CANCELED"]


def log(msg, **kv):
    print(json.dumps({"ts": round(time.time(), 3), "msg": msg, **kv}), flush=True)


class HttpError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def job_id_for(promotion):
    """Deterministic IoT job ID from the Promotion name (idempotency key).
    IoT allows [a-zA-Z0-9_-]{1,64}."""
    s = re.sub(r"[^a-zA-Z0-9_-]", "-", promotion)
    if len(s) > 64:
        s = s[:55] + "-" + hashlib.sha1(promotion.encode()).hexdigest()[:8]
    return s


def github_file(repo_url, path, ref):
    m = re.match(r"^https://github\.com/([^/]+)/([^/]+?)(?:\.git)?/?$", repo_url)
    if not m:
        raise HttpError(400, f"only https://github.com/<owner>/<repo> URLs are supported: {repo_url}")
    owner, repo = m.groups()
    url = f"https://api.github.com/repos/{owner}/{repo}/contents/{path}?ref={ref}"
    headers = {"Accept": "application/vnd.github.raw+json", "User-Agent": "rollout-bridge"}
    if GITHUB_TOKEN:
        headers["Authorization"] = f"Bearer {GITHUB_TOKEN}"
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=15) as r:
            return r.read().decode()
    except urllib.error.HTTPError as e:
        if e.code == 404:
            raise HttpError(400, f"{path} not found at {ref[:12]} in {owner}/{repo}") from e
        raise HttpError(502, f"GitHub returned {e.code} for {path}") from e


def build_document(req):
    rev = req["revision"]
    config_text = github_file(req["repoURL"], req["configPath"], rev)
    template = github_file(req["repoURL"], req["jobTemplatePath"], rev)
    try:
        config = json.loads(config_text)
    except ValueError as e:
        raise HttpError(400, f"{req['configPath']} is not valid JSON: {e}") from e
    doc = (template.replace('"{{config}}"', json.dumps(config))
                   .replace("{{revision}}", rev)
                   .replace("{{configPath}}", req["configPath"]))
    try:
        json.loads(doc)
    except ValueError as e:
        raise HttpError(400, f"rendered job document is not valid JSON: {e}") from e
    return doc


def create_job(req):
    for k in ("promotion", "revision", "repoURL", "configPath", "jobTemplatePath", "targetGroups"):
        if not req.get(k):
            raise HttpError(400, f"missing field: {k}")
    unknown = [g for g in req["targetGroups"] if g not in THING_GROUPS]
    if unknown:
        raise HttpError(400, f"unknown thing group(s): {unknown}; known: {sorted(THING_GROUPS)}")

    job_id = job_id_for(req["promotion"])
    try:  # idempotent: a retried POST returns the job that already exists
        job = iot.describe_job(jobId=job_id)["job"]
        log("job exists", job_id=job_id)
        return 200, {"jobId": job_id, "jobArn": job["jobArn"], "existing": True}
    except iot.exceptions.ResourceNotFoundException:
        pass

    params = {
        "jobId": job_id,
        "targets": [THING_GROUPS[g] for g in req["targetGroups"]],
        "document": build_document(req),
        "description": f"{req.get('stage', '?')} <- {req['revision'][:7]} (Kargo {req.get('freight', '')[:12]})"[:2028],
        "targetSelection": "SNAPSHOT",
    }
    if req.get("rollout"):
        params["jobExecutionsRolloutConfig"] = req["rollout"]
    if req.get("abort"):
        params["abortConfig"] = req["abort"]
    if req.get("timeout"):
        params["timeoutConfig"] = req["timeout"]

    try:
        out = iot.create_job(**params)
    except iot.exceptions.ResourceAlreadyExistsException:
        job = iot.describe_job(jobId=job_id)["job"]
        return 200, {"jobId": job_id, "jobArn": job["jobArn"], "existing": True}
    except iot.exceptions.InvalidRequestException as e:
        raise HttpError(400, str(e)) from e
    log("job created", job_id=job_id, stage=req.get("stage"), revision=req["revision"],
        groups=req["targetGroups"])
    return 201, {"jobId": job_id, "jobArn": out["jobArn"]}


def things_in_state(job_id, status):
    names, kwargs = [], {"jobId": job_id, "status": status, "maxResults": 250}
    while True:
        page = iot.list_job_executions_for_job(**kwargs)
        names += [e["thingArn"].rsplit("/", 1)[-1] for e in page.get("executionSummaries", [])]
        if not page.get("nextToken"):
            return names
        kwargs["nextToken"] = page["nextToken"]


def job_status(job_id):
    try:
        job = iot.describe_job(jobId=job_id)["job"]
    except iot.exceptions.ResourceNotFoundException as e:
        raise HttpError(404, f"job {job_id} not found") from e

    d = job.get("jobProcessDetails", {})
    bad = sum(d.get(k, 0) for k in ("numberOfFailedThings", "numberOfTimedOutThings",
                                    "numberOfRejectedThings", "numberOfRemovedThings",
                                    "numberOfCanceledThings"))
    total = bad + d.get("numberOfSucceededThings", 0) + d.get("numberOfQueuedThings", 0) + \
        d.get("numberOfInProgressThings", 0)
    raw = job["status"]

    # IoT says COMPLETED once every execution is terminal, even if some failed.
    if raw in ("CANCELED", "DELETION_IN_PROGRESS"):
        status = "CANCELED"
    elif raw == "COMPLETED" and total == 0:
        status = "FAILED"  # targeted nobody: nothing was delivered
    elif raw == "COMPLETED":
        status = "FAILED" if bad else "SUCCEEDED"
    else:
        status = "IN_PROGRESS"

    body = {"jobId": job_id, "status": status, "iotStatus": raw, "processDetails": d,
            "reasonCode": job.get("reasonCode"), "comment": job.get("comment")}
    if status in ("FAILED", "CANCELED"):
        body["unsuccessfulThings"] = {s: things_in_state(job_id, s) for s in BAD_EXECUTION_STATES
                                      if d.get(f"numberOf{s.title().replace('_', '')}Things")}
    return 200, body


class Handler(BaseHTTPRequestHandler):
    def _send(self, status, body):
        data = json.dumps(body, default=str).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _dispatch(self, fn):
        try:
            self._send(*fn())
        except HttpError as e:
            log("request error", path=self.path, status=e.status, error=str(e))
            self._send(e.status, {"error": str(e)})
        except ClientError as e:
            code = e.response["Error"]["Code"]
            status = 400 if code in ("InvalidRequestException", "LimitExceededException") else 502
            log("aws error", path=self.path, code=code, error=str(e))
            self._send(status, {"error": f"{code}: {e}"})
        except Exception as e:  # noqa: BLE001
            log("internal error", path=self.path, error=repr(e))
            self._send(500, {"error": repr(e)})

    def do_GET(self):
        if self.path == "/healthz":
            return self._send(200, {"ok": True})
        m = re.fullmatch(r"/jobs/([a-zA-Z0-9_-]{1,64})", self.path)
        if not m:
            return self._send(404, {"error": "not found"})
        self._dispatch(lambda: job_status(m.group(1)))

    def do_POST(self):
        if self.path != "/jobs":
            return self._send(404, {"error": "not found"})

        def handle():
            n = int(self.headers.get("Content-Length", "0"))
            try:
                req = json.loads(self.rfile.read(n) or b"{}")
            except ValueError as e:
                raise HttpError(400, f"invalid JSON body: {e}") from e
            return create_job(req)

        self._dispatch(handle)

    def log_message(self, fmt, *args):
        if "/healthz" not in self.path:
            log("http", line=fmt % args)


if __name__ == "__main__":
    log("listening", port=PORT, groups=sorted(THING_GROUPS), github_token=bool(GITHUB_TOKEN))
    try:
        ThreadingHTTPServer(("", PORT), Handler).serve_forever()
    except KeyboardInterrupt:
        sys.exit(0)
