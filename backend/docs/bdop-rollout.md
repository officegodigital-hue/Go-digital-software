# BDOP canonical integration rollout

The current bearer-token client feed and ten-minute scheduler remain active.
The HMAC v1 canonical consumer (`syncCanonicalClients`) and outbound worker
(`deliverBdopEvents`) are staged and **not** called by the production scheduler.

Before switching:

1. Obtain BDOP's published HMAC v1 request/response fixtures and verify both
   the GET query signature and exact POST body signature against them.
2. Confirm both BDOP HMAC endpoints are deployed in a test environment and
   configure `BDOP_HMAC_BASE_URL`, `BDOP_HMAC_KEY_ID`,
   `BDOP_HMAC_FEED_SECRET`, `BDOP_HMAC_EVENT_KEY_ID`, and
   `BDOP_HMAC_EVENT_SECRET` through server secrets management. Never copy
   values into Flutter or this repository.
3. Provision a test MySQL database and run the additive migration before any
   backfill. Preserve all existing BDOP tables and records.
4. Run initial, multi-page, repeat and incremental snapshots. Verify one
   canonical row per verified business, three allowed source types, and that
   report downloads remain a flag only. Check archive/reactivation and
   `REMOVED` without losing owner/history.
5. Run two concurrent claims against one eligible canonical client. Verify one
   success, one conflict, one claim-history row and one outbox row.
6. Validate outbound 202/200 idempotent acknowledgments and 429/503/timeout
   retries in BDOP's test environment. Inspect payloads for prohibited secrets.
7. Only after sign-off, schedule `syncCanonicalClients` and
   `deliverBdopEvents`, then retire the bearer feed. Keep the old snapshot and
   workflow columns through reconciliation.

The current project environment does not provide BDOP HMAC fixtures, test
credentials, a reachable BDOP test server, or a working MySQL connection.
