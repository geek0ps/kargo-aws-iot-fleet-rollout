"""Kargo verification: did the change actually land, and does it behave?

Runs as the Job in the `verify-delivery` AnalysisTemplate. Exit 0 = pass.

1. Every gateway in THING_GROUPS must report configRevision == EXPECTED_REVISION.
2. For SAMPLE_PER_GROUP gateways per group ("all" = every one), run an outage:
     offline -> generate TXN_COUNT transactions -> wait OFFLINE_SECONDS ->
     back online -> every transaction ID must show up in DynamoDB.
"""

import json
import os
import random
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

import boto3

REGION = os.environ["AWS_REGION"]
EXPECTED = os.environ["EXPECTED_REVISION"]
GROUPS = [g.strip() for g in os.environ["THING_GROUPS"].split(",") if g.strip()]
SAMPLE = os.environ.get("SAMPLE_PER_GROUP", "all")
TXN_COUNT = int(os.environ.get("TXN_COUNT", "80"))
OFFLINE_SECONDS = float(os.environ.get("OFFLINE_SECONDS", "10"))
FLUSH_TIMEOUT = float(os.environ.get("FLUSH_TIMEOUT_SECONDS", "90"))
TABLE = os.environ["TRANSACTIONS_TABLE"]

iot = boto3.client("iot", region_name=REGION)
data = boto3.client("iot-data", region_name=REGION, endpoint_url=f"https://{os.environ['IOT_ENDPOINT']}")
ddb = boto3.client("dynamodb", region_name=REGION)


def say(thing, msg):
    print(f"[{time.strftime('%H:%M:%S')}] {thing:<12} {msg}", flush=True)


def things_in(group):
    names, kwargs = [], {"thingGroupName": group, "maxResults": 250}
    while True:
        page = iot.list_things_in_thing_group(**kwargs)
        names += page.get("things", [])
        if not page.get("nextToken"):
            return sorted(names)
        kwargs["nextToken"] = page["nextToken"]


def reported(thing):
    try:
        payload = json.loads(data.get_thing_shadow(thingName=thing)["payload"].read())
    except data.exceptions.ResourceNotFoundException:
        return {}
    return payload.get("state", {}).get("reported", {}) or {}


def desire(thing, **desired):
    data.update_thing_shadow(thingName=thing, payload=json.dumps({"state": {"desired": desired}}))


def wait_for(thing, what, pred, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        r = reported(thing)
        if pred(r):
            return r
        time.sleep(1)
    raise TimeoutError(f"gave up after {timeout:.0f}s waiting for {what}")


def delivered_ids(thing, run_id):
    ids, kwargs = set(), {
        "TableName": TABLE,
        "KeyConditionExpression": "store_id = :s AND begins_with(txn_id, :r)",
        "ExpressionAttributeValues": {":s": {"S": thing}, ":r": {"S": f"{run_id}-"}},
        "ProjectionExpression": "txn_id",
        "ConsistentRead": True,
    }
    while True:
        page = ddb.query(**kwargs)
        ids |= {i["txn_id"]["S"] for i in page.get("Items", [])}
        if "LastEvaluatedKey" not in page:
            return ids
        kwargs["ExclusiveStartKey"] = page["LastEvaluatedKey"]


def outage_test(thing):
    """Returns None on success, else a failure message."""
    run_id = f"v{time.strftime('%m%d%H%M%S')}{uuid.uuid4().hex[:4]}"
    expected = {f"{run_id}-{i:04d}" for i in range(1, TXN_COUNT + 1)}
    limit = (reported(thing).get("config") or {}).get("bufferLimit", "?")
    try:
        say(thing, f"outage test {run_id}: offline, {TXN_COUNT} txns, bufferLimit={limit}")
        desire(thing, offline=True)
        wait_for(thing, "offline=true", lambda r: r.get("offline") is True, 30)

        data.publish(topic=f"stores/{thing}/cmd", qos=1,
                     payload=json.dumps({"action": "generate", "count": TXN_COUNT, "runId": run_id}))
        r = wait_for(thing, f"run {run_id} generated",
                     lambda r: (r.get("lastRun") or {}).get("runId") == run_id, 30)
        say(thing, f"generated {TXN_COUNT} while offline, gateway dropped "
                   f"{r['lastRun'].get('droppedDuringRun', '?')}")

        time.sleep(OFFLINE_SECONDS)
        desire(thing, offline=False)
        wait_for(thing, "reconnect + flush", lambda r: r.get("offline") is False, 60)
        say(thing, "back online, buffer flushed; checking DynamoDB")

        deadline, got = time.time() + FLUSH_TIMEOUT, set()
        while time.time() < deadline:
            got = delivered_ids(thing, run_id) & expected
            if len(got) == len(expected):
                say(thing, f"PASS {len(got)}/{TXN_COUNT} delivered")
                return None
            time.sleep(3)
        missing = sorted(expected - got)
        say(thing, f"FAIL {len(missing)}/{TXN_COUNT} missing (bufferLimit={limit}); "
                   f"first missing: {', '.join(missing[:5])}")
        return f"{thing}: {len(missing)}/{TXN_COUNT} transactions missing"
    except Exception as e:  # noqa: BLE001
        say(thing, f"ERROR {e}")
        return f"{thing}: {e}"
    finally:
        try:
            desire(thing, offline=False)  # never leave a gateway offline
        except Exception:  # noqa: BLE001
            pass


def main():
    print(f"verify-delivery: revision={EXPECTED[:12]} groups={GROUPS} sample={SAMPLE} txns={TXN_COUNT}", flush=True)
    failures, sampled = [], []

    for group in GROUPS:
        things = things_in(group)
        if not things:
            failures.append(f"group {group} has no things")
            continue
        # 1. Every device must be on the expected revision.
        for t in things:
            rev = reported(t).get("configRevision", "<none>")
            ok = rev == EXPECTED
            say(t, f"configRevision {rev[:12]} {'OK' if ok else 'MISMATCH (expected ' + EXPECTED[:12] + ')'}")
            if not ok:
                failures.append(f"{t}: configRevision {rev[:12]} != {EXPECTED[:12]}")
        n = len(things) if SAMPLE == "all" else min(int(SAMPLE), len(things))
        pick = random.sample(things, n)
        say(group, f"outage-testing {n}/{len(things)}: {', '.join(pick)}")
        sampled += pick

    # 2. Behavior under an outage, in parallel across sampled gateways.
    if sampled:
        with ThreadPoolExecutor(max_workers=len(sampled)) as pool:
            failures += [f for f in pool.map(outage_test, sampled) if f]

    if failures:
        print("\nVERIFICATION FAILED", flush=True)
        for f in failures:
            print(f"  - {f}", flush=True)
        sys.exit(1)
    print("\nVERIFICATION PASSED", flush=True)


if __name__ == "__main__":
    main()
