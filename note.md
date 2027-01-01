This is kiln 0.3.5. Three things differ from 0.3.4:

- kiln talks HTTPS with AWS-LC, the cryptography library that Amazon maintains. It used the TLS that comes with Blood,
  which the Blood project says not to use in production. A command over HTTPS takes one or two milliseconds longer and
  two megabytes more memory.
- kiln is built with Blood 0.0.30.
- `kiln warm list` stops saying that a warm build could not be checked once a later check has succeeded.

Nothing in your settings changes. `kiln update` brings a computer to the new version.

If your computer trusts two private authorities with the same name, kiln may refuse a server that it accepted before,
as curl does. Remove the old authority to fix it.
