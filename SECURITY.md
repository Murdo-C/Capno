# Security Policy

## Supported versions

Security fixes are applied to the latest commit on `main`.

## Reporting a vulnerability

Please do not open a public issue for a security or privacy vulnerability.

Use GitHub's **Report a vulnerability** button on this repository's **Security** tab (private vulnerability reporting). Include clear reproduction steps, affected files, and the impact.

## What counts as a real report

- BLE packet parsing crashes, memory corruption, or denial of service from malformed peripheral data.
- Accidental leakage of local health or breath data outside Apple's sandboxed local store or the user's own iCloud Drive container.
- Data corruption or silent deletion in `CapnoStore` / `ICloudDriveSyncer`.
- Unexpected HealthKit write calls or unintended permission escalation.

## Out of scope

- Medical or physiological advice (Capno is not a medical device).
- Vulnerabilities in Lumen vendor hardware, firmware, or official vendor apps/cloud services.
- Issues that require physical unlocked access to the user's iPhone.
