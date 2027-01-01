Many people or agents can now start builds at the same moment without the kiln server going quiet. Before, a busy day
made the server so slow that a burst of new builds kept it from answering its health check. The proxy in front then
refused requests, and kiln built on the client's own machine without keeping the result.

The server remembers each finished build for a day, with everything its client asked for, about 17 kB each. Each request
first brings the queue up to date, and that step read the whole day again to find rows to delete. The server answers one
request at a time, so every poll from a waiting client made all others wait longer.

```mermaid
flowchart LR
  subgraph Before
    A["any request"] --> B["read all builds of the day, 150 MB"] --> C["answer"]
  end
  subgraph Now
    D["any request"] --> E["look up unfinished builds, those of the last minute and expired asks"] --> F["answer"]
  end
```

The database library kiln uses can jump straight to a row when a delete names it, but reads the whole table when a
delete describes the rows instead. The server now looks the rows up first and then deletes them by name. What it keeps,
and for how long, is the same as before.

Measured on a copy of a live database with 8,854 builds:

| | Before | Now |
| --- | --- | --- |
| A poll from a waiting client | 105 ms | 1.2 ms |
| A new build | 356 ms | 5.4 ms |
| Twelve new projects at once | 9.4 s | 0.74 to 0.79 s |
| Slowest health check meanwhile, limit 1 s | 5.0 s | 9 ms |
| The same twelve, server held to 0.4 of a core | 25.6 s | 0.74 to 0.75 s |

After a restart all remembered asks carry the same time, so a day later they expire together. The server now drops 200
of them per request instead of all at once.
