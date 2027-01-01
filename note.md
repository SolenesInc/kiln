kiln now builds with Blood 0.0.30 instead of 0.0.26. Nothing changes for people who use kiln. For people who work on
it, plain `blood check`, `blood test` and `blood build` work again on a machine with the newest Blood, which refuses a
project that pins an older version.

The new Blood makes a program say out loud what its packages used to take for themselves, and that is most of this
change. The clearest case is TLS: the HTTP client used to bring its own, and now `main` names it.

```mermaid
flowchart LR
  subgraph before[Blood 0.0.26]
    m1[main] --> h1[HTTP client] --> t1[pure-Blood TLS, chosen inside the client]
  end
  subgraph after[Blood 0.0.30]
    m2[main] --> h2[HTTP client]
    m2 -->|names it: tls.Unaudited| t2[the same pure-Blood TLS]
    h2 --> t2
  end
```

It is the same TLS code path as before. Its name is new and honest: nobody has audited it. Blood now also ships an
audited one, and moving to it is a separate decision.

An old server folder opens with the new program without a new approval, and the old program opens it again afterwards,
so a machine can go back.

Measured on a 24-core Linux machine that was also doing other work. The first three rows start from an empty cache and
show the range of three runs. The last row shows the median of 15.

| | Blood 0.0.26 | Blood 0.0.30 |
| --- | --- | --- |
| `blood build` | 23.3 to 27.2 s | 23.3 to 25.5 s |
| `blood test`, 154 tests | 7.2 to 7.8 s | 6.9 to 7.6 s |
| `blood check` | 5.6 to 7.8 s | 4.2 to 4.7 s |
| `blood build` after a small edit | 2.1 to 2.4 s | 0.8 to 0.9 s |
| size of `kiln` on Linux | 10.98 MB | 10.35 MB |
| a build that the worker already has | 24 ms | 24 ms |

The gate still names the version it pins. That changes nothing today. It is there for the next Blood that raises its
oldest version, so that such an update does not stop a landing.
