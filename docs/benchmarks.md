# Benchmarks

kiln saves time in two ways:

1. **Reuse.** Somebody already built the same thing, so kiln gives you the result.
2. **A faster worker.** Nobody built it yet, so a worker compiles it. You gain when that worker is faster than your computer.

kiln does not make the Rust compiler faster. When there is nothing to reuse and the worker is no faster than your computer, plain Cargo wins.

We compared kiln with plain Cargo and with [mbx](https://github.com/jdx/mr-boxington) and its shared cache, on four open-source Rust programs.

![Results for cargo, mbx and kiln. The tables below have the same numbers.](benchmark.svg)

## Results

All times are medians in seconds. Bold is fastest.

### Reuse: somebody already built this commit

| | Project | Cargo | mbx | kiln |
| --- | --- | ---: | ---: | ---: |
| **On a teammate's machine** | ripgrep | 7.7 | 2.9 | **1.4** |
| | mdBook | 19.5 | 10.2 | **1.7** |
| | jj | 123.5 | 18.7 | **1.9** |
| | nushell | 170.0 | 121.5 | **4.9** |
| **In another worktree** | ripgrep | 7.5 | 0.62 | **0.28** |
| | mdBook | 19.9 | 3.0 | **0.42** |
| | jj | 123.5 | 2.1 | **0.51** |
| | nushell | 170.0 | 96.4 | **1.1** |

Cargo shares nothing between machines or worktrees, so it builds everything again.

### A faster worker: nobody built it yet

| | Project | Cargo | mbx | kiln |
| --- | --- | ---: | ---: | ---: |
| **First build, release** | ripgrep | **7.7** | 9.1 | 10.8 |
| | mdBook | **19.5** | 23.7 | 22.3 |
| | jj | **123.5** | 141.3 | 152.4 |
| | nushell | 170.0 | 236.1 | 169.5 |
| **Change one line, debug** | ripgrep | **0.37** | 0.58 | 0.73 |
| | mdBook | **0.53** | 0.69 | 0.90 |
| | jj | **3.39** | 3.84 | 5.11 |
| | nushell | **3.50** | 4.05 | 4.68 |

The worker here is a 24-thread desktop. It does not beat the M5 laptop at a single build, so kiln gains nothing: it ties with Cargo on nushell and loses the rest. We did not measure a worker that is faster than the laptop.

For one-line edits, `KILN=local` builds on your own computer. It took 0.38, 0.54, 3.40 and 3.51 s, which is within 0.02 s of Cargo.

### Both together: four agents build at once

Four new worktrees each get a different one-line change and start together. The dependencies were built once before, so mbx and kiln reuse them.

| Project | | Cargo | mbx | kiln |
| --- | --- | ---: | ---: | ---: |
| **mdBook, release** | All four done | 86.7 | 24.4 | **11.6** |
| | Laptop cores in use, of 10 | 6.6 | 3.6 | 0.7 |
| **nushell, debug** | All four done | 326.2 | **115.4** | 122.9 |
| | Laptop cores in use, of 10 | 6.2 | 3.4 | 0.8 |

On nushell, kiln's four builds filled the one worker, so kiln and mbx took about the same time.

## Projects that did not build on the worker

We tried six projects. Two of them, [delta](https://github.com/dandavison/delta) (`a132f82`) and [nextest](https://github.com/nextest-rs/nextest) (`1ac34fc`), do not build for a Mac on kiln's Linux worker. Cargo and mbx build both on the Mac. The kiln version that we measured stopped with an error, so there is no kiln time to show and we left them out of the tables. Releases after 0.3.2 build such a project on your Mac after the worker fails. That works, but saves no time.

## Method

**Projects.** We chose the rule before measuring: widely used Rust command-line programs with more than 5,000 GitHub stars and a committed `Cargo.lock`, one of each size, that build unchanged with all three tools.

| Project | Commit | Packages in `Cargo.lock` |
| --- | --- | ---: |
| ripgrep | `496a9db` | 64 |
| mdBook | `fa459cc` | 293 |
| jj | `4aa458e` | 539 |
| nushell 0.118.0 | `9d9b5bd` | 1,044 |

**Machines.** The laptop is a MacBook Air M5 with 10 cores, 32 GiB and macOS 26.5.2. One Linux desktop, a Core i9-12900F with 24 threads and 62 GiB, ran the kiln server, the kiln worker and the mbx shared cache.

**Versions.** A kiln build between 0.2.0 and 0.3.0, mbx 2.7.1, and the same Rust version for all three tools: 1.98.1 for nushell, which pins it, and 1.100.0 for the others.

**A teammate's machine** is the same laptop with an empty local cache, or a newly joined kiln client, and a new checkout. Everything comes from the Linux desktop over the network.

**mbx setup.** We measured mbx with its shared cache in two setups: the default, and with `MBX_SHARE_WORKSPACE_ROOT=1`, which it documents for many checkouts of one repository. The reuse and four-agents rows take the faster setup for each project. So do the first builds. We measured one-line edits only with the default. Its cache folder had the same absolute path on both machines, because mbx needs that to reuse builds.

**First builds.** mbx's time includes the upload to its shared cache. kiln's time includes the download of all crates to the worker, which Cargo and mbx already had.

**Runs.** Each number is the median of two to four runs, and ten for one-line edits. We discarded runs during which other programs kept either computer busy, by the same rule for all three tools. Every counted run produced a program that started on the Mac.

**Limits.** This is one laptop, one worker and one home network. mbx downloads between 121 MiB and 1.9 GiB for a teammate's build, so its times depend on the network. Treat small differences as ties.
