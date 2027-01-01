kiln now talks to its server and to the web with AWS-LC, the cryptography library that Amazon maintains and runs its own
services on. You use kiln as before, and no setting changes.

kiln is written in Blood. Until now it used the TLS that comes with Blood, because nothing else existed when kiln
began. The Blood project calls that code unaudited and says not to use it in production. kiln sends its credentials
over these connections, so it should not depend on such code when there is another choice.

```mermaid
flowchart LR
  K[kiln command, worker or server] --> H[Blood HTTP client]
  H -->|before| B[Blood's own TLS]
  H -->|now| A[AWS-LC]
  B -.-> S[HTTPS server]
  A --> S
```

**What AWS-LC does not take over.** kiln's programs sign their messages to each other, and kiln checks the tokens that
GitHub gives to CI jobs. Both still use Blood's own code, because Blood's package for AWS-LC only does TLS. The direct
connection between your computer and a worker never used Blood's TLS and is the same as before, and `kiln update` still
downloads with curl.

**What it costs.** Each command uses a few milliseconds and two megabytes more. A build that kiln already has takes
about as long as before. Measured on one Linux desktop against servers on the same machine:

| | Blood's own TLS | AWS-LC |
| --- | --- | --- |
| `kiln status` over HTTPS, middle of 40 runs | 4.2 ms | 5.6 ms |
| processor time of that command | 2.3 ms | 4.5 ms |
| most memory of that command | 8 MB | 10 MB |
| a build that kiln already has | 25 ms | 27 ms |
| downloading 64 MB | 144 to 150 ms | 150 to 155 ms |
| size of the Linux program | 10.4 MB | 13.0 MB |

**Which servers it accepts.** kiln refuses the same bad certificates as before: expired, not valid yet, for another
host, or from an authority that your computer does not trust. It now also connects to servers that only offer the
P-384 key exchange, which it used to refuse. The end-to-end test now checks good and bad certificates.

One case is stricter. If your computer trusts two private authorities with the same name, such as an old one and its
replacement, and the server's certificate does not say which of their keys signed it, kiln may refuse the connection.
curl does the same. Remove the old authority to fix it.

**Older processors still work.** AWS-LC contains faster code for newer processors and asks the processor before it uses
that code. kiln's release script used to refuse any such instruction in the program. It now reads the linker's list of
what came from where, lets AWS-LC have them, and still refuses them everywhere else.
