# Security policy

## Reporting a vulnerability

Please report security problems privately through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability** (a private security advisory). Do not open a public issue, pull request or
discussion for a vulnerability.

Include what is affected (the Apple TV app, the iPhone/iPad app, `DenKit`, or the `deploy/` kit), the version or
commit, steps to reproduce, and the impact you expect. You will get an answer in the advisory thread; once a fix
is released, the advisory is published with credit unless you ask otherwise.

A problem in a sibling service (den-edge, den-hearth, den-atlas, den-core) belongs in that repository's
advisories; if you are unsure which one, report it here.

## Scope

In scope: anything that lets someone outside a household read or change its library, keys or settings, reach
its server or addons without authorisation, or run code on a device through a crafted addon response, link or
file.

Out of scope: addons themselves (Den plays only what an addon you added returns), and findings that need an
already-compromised device or Apple ID.

## Supported versions

Only the latest commit on the default branch is supported.
