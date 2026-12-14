#!/usr/bin/env bash
# EXAMPLE ONLY: one way to implement the recovery rule, not a supported or recommended tool. Review and adapt it before use.
# Roll back a prefix of a versioned bucket to its EXACT state just before time T.
# Run it with the ADMIN identity, not with the backup user.
#
# The state of a key at T is its newest entry (object version or delete marker) older than T:
#   - it is a version that is not the current one -> copy that version forward as the new current version
#   - it is a delete marker, or the key did not exist at T, and the current entry is a version
#                                                 -> hide the key with a plain delete (adds a delete marker)
# Anything created after T is hidden, whoever wrote it. Nothing is deleted permanently, so the script
# works under Object Lock.
#
# Usage:  DRY=1 ./rollback.sh <bucket> <region> <prefix> <T>    # print the plan only
#         ./rollback.sh <bucket> <region> <prefix> <T>          # apply it
# Example: DRY=1 ./rollback.sh <bucket> <region> <prefix> <T>    # T like 2026-12-07T05:51:52Z
set -uo pipefail
BUCKET="${1:?usage: $0 <bucket> <region> <prefix> <T, e.g. 2026-12-07T05:51:52Z>}"
REGION="${2:?region}"
PREFIX="${3:?prefix}"
T="${4:?T}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

aws s3api list-object-versions --bucket "$BUCKET" --prefix "$PREFIX" --region "$REGION" \
  --query '[Versions[].{Key:Key,VersionId:VersionId,LastModified:LastModified,M:`false`}, DeleteMarkers[].{Key:Key,VersionId:VersionId,LastModified:LastModified,M:`true`}][]' \
  --output json > "$WORK/versions.json"

DRY="${DRY:-0}" python3 -I - "$BUCKET" "$REGION" "$T" "$WORK/versions.json" <<'PY'
import json, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

bucket, region, t, path = sys.argv[1:5]
text = open(path).read()
dec, pos, items = json.JSONDecoder(), 0, []
while True:  # the CLI may print one JSON array per page
    while pos < len(text) and text[pos].isspace():
        pos += 1
    if pos >= len(text):
        break
    v, pos = dec.raw_decode(text, pos)
    if isinstance(v, list):
        items.extend(v)
items = [i for i in items if i]

cut = datetime.fromisoformat(t.replace("Z", "+00:00"))
ts = lambda e: datetime.fromisoformat(e["LastModified"].replace("Z", "+00:00"))
is_marker = lambda e: e["M"] is True or e["M"] == "true"

by_key = {}
for i in items:
    by_key.setdefault(i["Key"], []).append(i)

copy, hide, same, already_hidden = [], [], 0, 0
for key, entries in by_key.items():
    entries.sort(key=ts)
    current = entries[-1]
    older = [e for e in entries if ts(e) < cut]
    state = older[-1] if older else None
    if state is None or is_marker(state):
        if is_marker(current):
            already_hidden += 1
        else:
            hide.append(key)
    elif state["VersionId"] == current["VersionId"]:
        same += 1
    else:
        copy.append((key, state["VersionId"]))

print(f"keys: {len(by_key)}  already as at T: {same}  hidden at T: {already_hidden}  "
      f"to copy back: {len(copy)}  to hide (did not exist at T): {len(hide)}")
if os.environ.get("DRY") == "1":
    for k, v in copy[:8]:
        print("would restore", k, v)
    for k in hide[:12]:
        print("would hide   ", k)
    sys.exit(0)

def restore(a):
    k, vid = a
    r = subprocess.run(["aws", "s3api", "copy-object", "--bucket", bucket, "--key", k,
                        "--copy-source", f"{bucket}/{k}?versionId={vid}", "--region", region],
                       capture_output=True, text=True)
    return r.returncode == 0, k, r.stderr.strip()

def hide_key(k):
    r = subprocess.run(["aws", "s3api", "delete-object", "--bucket", bucket, "--key", k, "--region", region],
                       capture_output=True, text=True)
    return r.returncode == 0, k, r.stderr.strip()

with ThreadPoolExecutor(8) as ex:
    r1 = list(ex.map(restore, copy))
    r2 = list(ex.map(hide_key, hide))
print(f"copied back: {sum(r[0] for r in r1)} failed: {sum(not r[0] for r in r1)}   "
      f"hidden: {sum(r[0] for r in r2)} failed: {sum(not r[0] for r in r2)}")
for r in r1 + r2:
    if not r[0]:
        print("FAILED", r[1], r[2])
PY
