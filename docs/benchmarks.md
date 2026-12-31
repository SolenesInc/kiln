# kiln, mbx and plain Cargo, measured

![Build times for nushell on a MacBook Air M5 with cargo, mbx and kiln.](benchmark.svg)

One real program, built three ways on the same MacBook Air. This page says what we measured, how, and where kiln loses.

## Results

Medians, in seconds. The [raw numbers](#raw-numbers) are below.

| | cargo | mbx | kiln |
| --- | ---: | ---: | ---: |
| **Already built once**, another worktree with the same code | 180.3 | 74.0 | **1.15** |
| **A teammate built it**, on a Mac that never did | 180.3 | 184.2 | **3.9** |
| **The very first build**, nothing cached anywhere | 180.3 | 184.2 | **142.5** |
| **Changing one line**, an incremental debug build | **3.2** | 3.6 | 8.9 |

- **Already built once** is where kiln pays off. The compiled code comes from the worker, so nothing compiles on the Mac, which only does a quick final link. This is an everyday case: a second worktree, or an agent starting on code that was already built.
- **A teammate built it** takes a little longer, because the Mac first downloads the compiled code. Plain Cargo and a cache that lives on one Mac have nothing to reuse, so their time is their first build.
- **The very first build** was faster because the worker is a faster machine than the Mac. With a slower worker, expect less.
- **Changing one line** is faster on your own machine. A kiln build sends the change, compiles on the worker and links on the Mac, and that round trip costs more than a small compile. We forced kiln to build remotely here (`KILN=remote`) so that the number shows the round trip.

## Why mbx is not closer in the second build

[mbx](https://mr-boxington.jdx.dev) is a very good compile cache, and this project is hard on it. In the second build it restored almost every crate from its cache. It could not restore the last step, linking `nu` itself, because that link has an argument that mbx does not cache. nushell's release build uses thin LTO, so that one step takes most of the time: in one round, `mbx analyze` counted 67 of the 74 seconds for `nu` alone.

On a project with a quick link, or one whose link mbx can cache, mbx comes much closer. mbx can also share a cache between machines (a cache server, S3 or an OCI registry) and send single compilations to a Linux machine over SSH. We did not measure either: this is mbx as it comes, with its cache on the Mac. The two also work together: kiln's own workers use mbx to share compiled crates.

## What we measured

| | |
| --- | --- |
| **Project** | [nushell](https://github.com/nushell/nushell) 0.118.0, commit `9d9b5bd6`, 592 crates compiled |
| **Your computer** | MacBook Air M5, 10 cores, 32 GB, no fan, on mains power |
| **Worker** | One Linux desktop, Intel i9-12900F, 24 threads, 64 GB, on the same home network. The kiln server ran on it too. |
| **Versions** | Rust 1.100.0 everywhere, kiln 0.1.0, mbx 2.5.1 |

| Case | Command | Starting point |
| --- | --- | --- |
| Very first build | `cargo build --release --locked --bin nu` | Empty `target` and empty caches. For kiln, also an empty server and an empty worker. |
| Already built once | The same command | A new copy of the same commit in another folder, after the first build. Plain Cargo shares nothing between folders, so its time is its first build. |
| A teammate built it | The release command | A new copy of the same commit and a new kiln client with nothing stored. We used the same Mac, set up as a new client. |
| Changing one line | `cargo build --locked --bin nu` | A finished debug build, then one changed string in `crates/nu-command/src/filters/first.rs`, five times in a row. |

Crate downloads were done before the clock started on the Mac. The kiln worker started with nothing, so its first build includes downloading the crates. We ran the programs that kiln built, and after each edit we checked, with every tool, that the program contained the change.

The Mac was also in normal use, so other programs could slow a build down. For cargo and mbx, each timed step waited until the Mac was quiet, and we threw away and repeated every run in which other programs used more than 1.5 of its 10 cores. The kiln rounds ran earlier the same evening without that check, which can only have made kiln look slower.

## Raw numbers

Seconds, three rounds. cargo and mbx took turns going first.

| | cargo | mbx | kiln |
| --- | --- | --- | --- |
| Very first build | 180.3, 203.0, 173.9 | 171.9, 206.0, 184.2 | 142.5, 137.7, 160.6 |
| Already built once | same as above | 73.3, 81.5, 74.0 | 1.10, 1.15, 1.22 |
| A teammate built it | same as the first build | same as the first build | 4.5, 3.9, 3.6 |
| One line, round 1 | 3.4, 3.2, 3.1, 3.2, 3.1 | 4.1, 3.9, 3.4, 3.4, 3.7 | 9.6, 10.1, 9.0, 8.7, 8.5 |
| One line, round 2 | 4.1, 3.6, 3.1, 3.0, 3.0 | 7.3, 3.6, 3.6, 3.4, 3.5 | 9.3, 8.7, 8.3, 8.5, 8.4 |
| One line, round 3 | 3.8, 3.9, 3.8, 3.5, 3.1 | 4.2, 3.7, 3.5, 3.4, 3.4 | 10.3, 8.9, 9.2, 8.9, 9.4 |

## Limits

- This is one project, one laptop and one worker. Your numbers will differ, mostly with the speed of your workers and how long your project links.
- The Mac and the worker were on the same network. Over a slow connection, sending sources and fetching compiled code takes longer.
