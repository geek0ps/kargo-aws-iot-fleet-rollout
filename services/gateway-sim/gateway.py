"""Simulated store gateway.

One process = one IoT thing, connected over MQTT with its own X.509 cert.

  * Jobs:   takes the next queued IoT Job, applies `config` from the job
            document, reports configRevision to its shadow, then marks the
            execution SUCCEEDED.
  * Buffer: a ring buffer of `bufferLimit` transactions; when it overflows the
            OLDEST entry is dropped. That's the behavior the demo exposes.
  * Outage: shadow `desired.offline = true` puts the gateway "offline": it stays
            connected for control traffic but stops delivering transactions and
            buffers them instead.
  * Test:   {"action": "generate", "count": N, "runId": R} on stores/<thing>/cmd
            creates transactions R-0001..R-N.
  * Flush:  when `desired.offline` goes back to false, the buffer is published
            to stores/<thing>/txn, one message per transaction.

All MQTT callbacks just enqueue; a single main thread does the work, so state
needs no locks and we never block a CRT event-loop thread.
"""

import json
import os
import queue
import signal
import sys
import time
import uuid
from collections import deque

from awscrt import mqtt
from awsiot import mqtt_connection_builder

THING = os.environ["THING_NAME"]
ENDPOINT = os.environ["IOT_ENDPOINT"]
CERT_DIR = os.environ.get("CERT_DIR", "/certs")
DEFAULT_CONFIG = {
    "bufferLimit": int(os.environ.get("DEFAULT_BUFFER_LIMIT", "100")),
    "retryIntervalSeconds": 5,
    "recoveryMode": "flush-fifo",
}

SHADOW = f"$aws/things/{THING}/shadow"
JOBS = f"$aws/things/{THING}/jobs"
TXN_TOPIC = f"stores/{THING}/txn"
CMD_TOPIC = f"stores/{THING}/cmd"
QOS1 = mqtt.QoS.AT_LEAST_ONCE


def log(msg, **kv):
    print(json.dumps({"ts": round(time.time(), 3), "thing": THING, "msg": msg, **kv}), flush=True)


class Gateway:
    def __init__(self):
        self.inbox = queue.Queue()
        self.config = dict(DEFAULT_CONFIG)
        self.revision = "none"
        self.buffer = deque(maxlen=self.config["bufferLimit"])
        self.offline = False
        self.dropped = 0
        self.conn = mqtt_connection_builder.mtls_from_path(
            endpoint=ENDPOINT,
            cert_filepath=f"{CERT_DIR}/cert.pem",
            pri_key_filepath=f"{CERT_DIR}/key.pem",
            ca_filepath=f"{CERT_DIR}/ca.pem",
            client_id=THING,  # the IoT policy only allows client ID == thing name
            clean_session=False,
            keep_alive_secs=30,
            on_connection_interrupted=lambda connection, error, **_: log("connection interrupted", error=str(error)),
            on_connection_resumed=self._on_resumed,
        )

    # ---------- MQTT plumbing ----------

    def _on_resumed(self, connection, return_code, session_present, **_):
        log("connection resumed", session_present=session_present)
        if not session_present:
            self.inbox.put(("__resubscribe__", None))

    def _enqueue(self, topic, payload, **_):
        try:
            self.inbox.put((topic, json.loads(payload) if payload else {}))
        except ValueError:
            log("bad json", topic=topic)

    def publish(self, topic, body, wait=True):
        fut, _ = self.conn.publish(topic=topic, payload=json.dumps(body), qos=QOS1)
        if wait:
            fut.result(timeout=10)
        return fut

    def subscribe_all(self):
        topics = [
            f"{SHADOW}/get/accepted",
            f"{SHADOW}/get/rejected",
            f"{SHADOW}/update/delta",
            f"{JOBS}/notify-next",
            f"{JOBS}/start-next/accepted",
            f"{JOBS}/start-next/rejected",
            CMD_TOPIC,
        ]
        for t in topics:
            fut, _ = self.conn.subscribe(topic=t, qos=QOS1, callback=self._enqueue)
            fut.result(timeout=10)
        # Pull current state: desired flags from the shadow, any queued job.
        self.publish(f"{SHADOW}/get", {})
        self.publish(f"{JOBS}/start-next", {"clientToken": uuid.uuid4().hex[:16]})

    def report(self, **reported):
        self.publish(f"{SHADOW}/update", {"state": {"reported": reported}})

    def report_all(self):
        self.report(
            configRevision=self.revision,
            config=self.config,
            offline=self.offline,
            buffered=len(self.buffer),
            dropped=self.dropped,
        )

    # ---------- behavior ----------

    def apply_config(self, config, revision):
        merged = {**DEFAULT_CONFIG, **config}
        limit = int(merged["bufferLimit"])
        if limit < 1:
            raise ValueError(f"bufferLimit must be >= 1, got {limit}")
        self.config = merged
        self.revision = revision
        # Keep the newest entries if the buffer shrinks.
        self.buffer = deque(self.buffer, maxlen=limit)
        log("config applied", revision=revision, config=merged)

    def add_txn(self, txn):
        if self.offline:
            if len(self.buffer) == self.buffer.maxlen:
                self.dropped += 1  # deque drops the oldest on append
            self.buffer.append(txn)
        else:
            self.publish(TXN_TOPIC, txn, wait=False)

    def generate(self, count, run_id):
        now = int(time.time())
        before = self.dropped
        for i in range(1, count + 1):
            self.add_txn({
                "txn_id": f"{run_id}-{i:04d}",
                "amount_cents": 100 + i,
                "created_at": now,
                "expires_at": now + 7 * 24 * 3600,
                "config_revision": self.revision,
            })
        log("generated", run_id=run_id, count=count, offline=self.offline,
            buffered=len(self.buffer), dropped_now=self.dropped - before)
        self.report(lastRun={"runId": run_id, "generated": count,
                             "droppedDuringRun": self.dropped - before},
                    buffered=len(self.buffer), dropped=self.dropped)

    def set_offline(self, offline):
        if offline == self.offline:
            self.report(offline=offline)
            return
        if offline:
            self.offline = True
            log("going offline", bufferLimit=self.buffer.maxlen)
            self.report(offline=True)
            return
        # Reconnect: wait the configured retry interval, then flush.
        time.sleep(float(self.config.get("retryIntervalSeconds", 0)))
        self.offline = False
        self.flush()
        self.report(offline=False, buffered=len(self.buffer), dropped=self.dropped)

    def flush(self):
        items = list(self.buffer)
        self.buffer.clear()
        if self.config.get("recoveryMode") == "flush-lifo":
            items.reverse()
        pending = []
        for txn in items:
            pending.append(self.publish(TXN_TOPIC, txn, wait=False))
            if len(pending) >= 20:  # stay well under 100 publishes/s per connection
                for f in pending:
                    f.result(timeout=10)
                pending = []
                time.sleep(0.25)
        for f in pending:
            f.result(timeout=10)
        log("flushed", count=len(items))

    # ---------- message handlers ----------

    def on_shadow_state(self, state):
        desired = state.get("desired") or {}
        if "offline" in desired:
            self.set_offline(bool(desired["offline"]))

    def on_job(self, execution):
        if not execution:
            return
        job_id = execution["jobId"]
        doc = execution.get("jobDocument") or {}
        update_topic = f"{JOBS}/{job_id}/update"
        try:
            self.apply_config(doc["config"], doc["configRevision"])
            # Shadow first, so "job SUCCEEDED" implies the shadow is current.
            self.report_all()
            self.publish(update_topic, {
                "status": "SUCCEEDED",
                "expectedVersion": execution.get("versionNumber"),
                "statusDetails": {"configRevision": self.revision,
                                  "bufferLimit": str(self.config["bufferLimit"])},
            })
            log("job succeeded", job_id=job_id, revision=self.revision)
        except Exception as e:  # noqa: BLE001 - report any bad document as FAILED
            log("job failed", job_id=job_id, error=str(e))
            self.publish(update_topic, {
                "status": "FAILED",
                "expectedVersion": execution.get("versionNumber"),
                "statusDetails": {"reason": str(e)[:200]},
            })
        # There may be another job queued behind this one.
        self.publish(f"{JOBS}/start-next", {"clientToken": uuid.uuid4().hex[:16]})

    def handle(self, topic, body):
        if topic == "__resubscribe__":
            self.subscribe_all()
        elif topic == f"{SHADOW}/get/accepted":
            state = body.get("state", {})
            reported = state.get("reported") or {}
            if reported.get("configRevision") and reported.get("config"):
                # Restart: pick up where we were.
                self.apply_config(reported["config"], reported["configRevision"])
            self.report_all()
            self.on_shadow_state(state)
        elif topic == f"{SHADOW}/get/rejected":
            self.report_all()  # no shadow yet: create it
        elif topic == f"{SHADOW}/update/delta":
            self.on_shadow_state({"desired": body.get("state", {})})
        elif topic == f"{JOBS}/notify-next":
            if body.get("execution"):
                self.publish(f"{JOBS}/start-next", {"clientToken": uuid.uuid4().hex[:16]})
        elif topic == f"{JOBS}/start-next/accepted":
            self.on_job(body.get("execution"))
        elif topic == f"{JOBS}/start-next/rejected":
            log("start-next rejected", body=body)
        elif topic == CMD_TOPIC:
            if body.get("action") == "generate":
                self.generate(int(body.get("count", 80)), str(body["runId"]))

    def run(self):
        log("connecting", endpoint=ENDPOINT)
        self.conn.connect().result(timeout=30)
        self.subscribe_all()
        log("ready")
        while True:
            try:
                topic, body = self.inbox.get(timeout=5)
            except queue.Empty:
                continue
            try:
                self.handle(topic, body)
            except Exception as e:  # noqa: BLE001 - keep the gateway alive
                log("handler error", topic=topic, error=repr(e))


def main():
    gw = Gateway()

    def stop(*_):
        log("shutting down")
        try:
            gw.conn.disconnect().result(timeout=5)
        finally:
            sys.exit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    gw.run()


if __name__ == "__main__":
    main()
