# Security Policy

Thank you for helping keep `rack-mini-profiler` secure. Please read this before submitting a report.

## Supported Versions

We support only the latest major version.

| Version | Supported |
| :------ | :-------: |
| Latest release in 5.x | ✅ |
| All other releases | ❌ |

## Threat Model

This defines what qualifies for a security advisory. We may still make hardening fixes for issues outside this model.

### Who we defend against

- **Unauthorized HTTP clients** when `authorization_mode` is `:allow_authorized`. They must not be able to bypass authorization to access profiler endpoints, view profile data, trigger profiling or debugging actions, or cause outsized harm (such as crashing the app or exhausting memory/CPU) with small effort.
- **Untrusted HTTP requests and links, when you use `rack-mini-profiler`'s documented features**, including optional ones such as snapshots or SQL parameter capture. Data that `rack-mini-profiler` reads from requests itself (paths, query strings, headers, the SQL and bind parameters it records, and parameters to its own pages) must not cause XSS in the profiler UI, including when an authorized user opens a crafted link.

### Who we trust

We do not defend against someone who already controls:

- **Authorized profiler users** (requests where `Rack::MiniProfiler.authorize_request` is called, or any client when `authorization_mode` is `:allow_all`, such as in development). By design, authorized users can inspect SQL queries, backtraces, and timing—and if `enable_advanced_debugging_tools` is enabled, process memory and environment data.
- **Application code, configuration, and direct Ruby API calls**, including `Rack::MiniProfiler.config`, Rack middleware, environment variables, `Gemfile`, and values your app passes directly to `rack-mini-profiler` APIs (such as `Rack::MiniProfiler.step` or custom fields). If your app passes untrusted user input to these APIs (custom fields, step or timing names, custom links), rendering it safely is your app's responsibility.
- **The storage backend** (Redis, Memcached, or local file storage) and the server host.
- **Misconfigured deployments**, such as running `:allow_all` or `enable_advanced_debugging_tools = true` in production against untrusted traffic.

### How we triage

We check whether the report is within our threat model and evaluate its impact (CVSS 4.0):

- **Out of scope** or **no demonstrated harm (CVSS 0.0)**: No advisory. May still be fixed as a regular bug or hardening change.
- **In scope with real impact**: We will fix it and publish a GHSA/CVE.

We do not publish advisories for unreleased code on `master`.

## Reporting a Vulnerability

[Report a vulnerability on GitHub](https://github.com/MiniProfiler/rack-mini-profiler/security).

AI-assisted reports are welcome. Out-of-scope reports may be moved to public issues.

Please include your `rack-mini-profiler`, Rack/Rails, and Ruby versions, relevant configuration, and a runnable reproduction.
