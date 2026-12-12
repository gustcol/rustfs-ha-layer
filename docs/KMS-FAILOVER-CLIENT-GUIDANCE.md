# KMS failover gap: what clients should do

Applies to RustFS 1.0.7 behind the HA layer. This page changes nothing in RustFS. It tells client authors how
to live with a behavior of the server, and the layer adds an alert so an operator knows when it happens.

## What RustFS does

The KMS client inside RustFS has a circuit breaker. It counts failed attempts against the KMS backend. After 5
failures it opens the circuit and rejects every KMS operation for 30 seconds without trying the backend. Then it
lets one probe through. If the probe works the circuit closes. If it fails the circuit opens again for another
30 seconds. The numbers are constants in `crates/kms/src/policy.rs` (`DEFAULT_CIRCUIT_FAILURE_THRESHOLD = 5`,
`DEFAULT_CIRCUIT_OPEN_DURATION = 30 s`). There is no setting for them.

What you see from outside: when the KMS backend (or one of two KMS nodes that a client of the KMS was using)
fails, requests that need a key fail for about 31 seconds even if a healthy KMS node is already available.
Acceptance testing of the official 1.0.7 image measured a gap of about 31 s. This layer's test stack has no KMS
backend, so the 31 s figure was not measured again here.

Which requests are affected: anything that needs a data key. That means PUT, GET, HEAD of objects with
server-side encryption (SSE-S3 or SSE-KMS), multipart uploads of such objects, and key administration. Plain
objects are not affected. The write and read paths of the cluster itself stay healthy, so `/health/ready`
and the write canary both stay green. That is why this needs its own alert.

## What the layer ships

| Piece | What it does |
|-------|--------------|
| `RustFSKmsCircuitOpen` | Fires after the circuit has been open for 15 seconds (`rustfs_kms_backend_circuit_open > 0`). The observability branch already alerts after one minute, which is longer than the whole gap. |
| `RustFSFrontend5xxBurst` | Client view: more than one 5xx per second for 30 seconds while HAProxy still has ready servers. It does not depend on RustFS metrics. |
| Optional SSE canary | `CANARY_SSE=AES256` (or `aws:kms` with `CANARY_SSE_KEY_ID`) makes the canary also PUT and GET one encrypted object per node. The result is the metric `rustfs_canary_sse_ok`. It never changes the answer HAProxy gets, so a KMS problem does not stop plain writes. |

Rules: `deploy/mitigations/alerts/rustfs-ha-mitigations.rules.yml`.

HAProxy deliberately does not retry on 5xx. A PUT that failed with 503 may already have been applied on some
drives, and HAProxy cannot know. The retry belongs to the client, which knows if the request is safe to repeat.

## Retry guidance for clients

The window to survive is 31 seconds, plus one more 30 second round if the recovery probe fails. A retry policy
that gives up after 10 seconds turns every KMS hiccup into an error for the user.

1. Retry these: HTTP 503 (`ServiceUnavailable`, `SlowDown`), HTTP 500 on encrypted requests, connection
   resets and timeouts. Do not retry 4xx other than 408 and 429.
2. Back off exponentially. Start at 2 seconds, double each time, cap each wait at 10 seconds, and spread each
   wait by about 25% either way so that many clients do not retry together: waits of roughly 2, 4, 8, 10, 10,
   10, 10, 10 seconds. That is 9 attempts and about 64 seconds in total (at least 48 seconds after jitter), which
   covers one 31 second gap with room to spare. For batch jobs that can wait, allow 2 more attempts.
3. Apply a total deadline too (for example 90 seconds for an interactive upload). Do not retry forever.
4. Make the request repeatable. A whole-object PUT to the same key is safe to repeat. For multipart, repeat a
   part with the same part number; before repeating `CompleteMultipartUpload`, check with `HeadObject` or
   `ListParts` whether it already went through.
5. Count retries as a metric on the client side. A burst of retries is the earliest sign that the KMS path is
   unhealthy.
6. Fewer failed attempts reach the circuit when the KMS endpoint that RustFS talks to drops a dead node
   quickly (a short health check interval on whatever sits in front of the KMS nodes). Five failed attempts in a
   row open the circuit, and under load that takes a moment, not 30 seconds.

### Examples

AWS SDK for JavaScript v3. The default is 3 attempts with a short delay, which is far too little here:

```ts
import { S3Client } from "@aws-sdk/client-s3";
import { ConfiguredRetryStrategy } from "@aws-sdk/util-retry";

const jitter = () => 0.75 + Math.random() * 0.5;
const s3 = new S3Client({
  retryStrategy: new ConfiguredRetryStrategy(
    9, // attempts, including the first
    (attempt: number) => Math.min(10_000, 2_000 * 2 ** Math.max(0, attempt - 1)) * jitter(),
  ),
});
```

boto3 and botocore. In `standard` mode a 503 with code `ServiceUnavailable` is a transient error and the base
delay is 50 ms, doubling each time with full jitter. Ten attempts add up to about 13 seconds on average, so
`Config(retries=...)` alone does not cover the gap. Wrap the call in your own loop instead (a library such as
tenacity does it in a few lines) with the schedule above, and keep the SDK retries at the default.

rclone: `--retries 5 --retries-sleep 15s` repeats a failed run five times, 15 seconds apart. Keep the default
low-level retries.

## What to do when the alert fires

1. Look at the KMS backend, not at RustFS. `RustFSKmsCircuitOpen` means RustFS stopped trusting it.
2. Do not restart RustFS nodes. The breaker state is rebuilt from the next failures and a restart adds a real
   outage to the KMS one.
3. When the backend is healthy again, expect up to 30 more seconds before encrypted requests work, then one
   probe. If `rustfs_kms_backend_circuit_open` stays above 0 for more than 70 seconds the probe failed twice and
   the backend is still not usable from RustFS.

## What is not possible in this layer

The 30 second hold and the threshold of 5 are compiled into RustFS. The layer cannot shorten the gap, cannot
make RustFS try a second KMS node earlier, and cannot hide the 503 from clients. A real fix needs a change in
RustFS: make the threshold and the open duration configurable, or let the breaker fail over to another KMS
endpoint before it opens.
