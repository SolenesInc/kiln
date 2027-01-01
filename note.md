More Mac projects now build through kiln instead of ending in an error that plain Cargo never shows.

kiln compiles Mac programs on x86-64 Linux workers. Build scripts and proc macros run there too, so a project that is fine on a Mac can fail on the worker. kiln already sent such a build to the Mac when a build script missed one of Apple's headers. Two other kinds ended the command with status 101:

- C code that does not compile with the worker's Mac headers. zlib 1.1.12 in `dandavison/delta` is one.
- Assembly written for the wrong machine. The `usdt` proc macro in `cargo-nextest` runs on the worker and writes x86-64 assembly into a Mac program.

```text
$ cargo build --release --bin delta        # before
        Kiln Building on box
error: failed to run custom build command for `libz-sys v1.1.12`

$ cargo build --release --bin delta        # now
        Kiln Building on box
error: failed to run custom build command for `libz-sys v1.1.12`
        Kiln Building locally. Worker box could not run the build: the build script of `libz-sys v1.1.12` failed in the Mac cross-build. Result is not cached.
    Finished `release` profile [optimized] target(s)
```

The worker decides which failures are worth a second try:

```mermaid
flowchart TD
  F[A Mac build fails on the worker] --> A{Did rustc refuse inline assembly?}
  A -- yes --> M[Build on the Mac]
  A -- no --> R{Did rustc report another error?}
  R -- yes --> E[Show it and stop]
  R -- no --> B{Did a build script fail?}
  B -- yes --> M
  B -- no --> E
```

The price is time. A build script that is wrong everywhere now runs twice and prints its error twice. Such a project also tries the worker first on each new build: about 24 s for delta from scratch. An ordinary Rust compile error still stops at once.

Tools that read `--message-format=json` get the worker's errors only when its build is the final one. Otherwise a build that succeeds on the Mac would seem to contain errors.
