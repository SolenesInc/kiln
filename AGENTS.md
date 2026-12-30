# Working on kiln

- Read `docs/protocol.md` before you change a message, the sandbox or the server's tables. Change it in the
  same commit.
- kiln is written in Blood. `blood check` and `blood test` are quick. `blood build` takes half a minute.
- `tests/end-to-end.sh <kiln> <images folder>` tests everything that people rely on, through the client. It
  needs Linux, `bwrap` and a build image from `image/build.sh`. Add to it when you add a promise. A test for a
  protection must fail when the protection is taken out.
- Deliver with `land`. The gate runs the checks and the end-to-end test. On a machine that cannot run the
  end-to-end test, set `KILN_GATE_HOST` to a Linux machine that can. It keeps its files there in
  `~/kiln-gate`, or in `KILN_GATE_FOLDER`.
- Every limit in the code says what it was measured against. Measure again when you change one.
- No key, token or private address goes into git.

## Landing

This repository lands on `main` with `land`, with no pull request.
Before you land a change, run `land guide` and follow it.
