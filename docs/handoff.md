# Mac release verification

Use the [maintainer checklist](../CONTRIBUTING.md#maintainers-release-checklist) for each release. The [guide](guide.md) covers daily use. Keep private signing and submission records outside Git.

## Optional system features

- The privileged helper is off by default. To test it on a signed build, approve the background service in System Settings and check a disposable system fixture. A successful package signature check alone cannot verify interactive approval.
- Builds without an approved Endpoint Security profile leave out file event monitoring. The local process check works independently.
- For a performance report, record the Mac model, system version, workload and actual load. Distinguish an open window, a window left out of sight and a menu-bar launch. See [the recorded disk measurements](benchmarks/).

## Public distribution

Publish the signed, notarized packages before promoting the static site or updating the [Homebrew cask](https://github.com/mutx-dev/homebrew-tap). Verify the direct downloads, redirects, checksums, [storage guide](https://github.com/mutx-dev/mutx-dev/wiki) and Bollard link from a fresh session.
