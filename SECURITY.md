# Security Policy

## Reporting A Vulnerability

Please report suspected vulnerabilities privately before publishing details.

Use GitHub Security Advisories for this repository when available. If advisories
are unavailable, open a minimal GitHub issue that says you have a security
report to share and do not include exploit details in the issue body.

Include:

- affected contract, service, script, or tool;
- impact and affected assets or flows;
- reproduction steps or proof sketch;
- suggested mitigation, if known;
- whether the issue affects local simulator, public testnet, or a production
  deployment candidate.

## Scope

In scope:

- WBTX token and bridge contracts;
- proof verifiers and light-client logic;
- reserve gates and replay registries;
- settlement contract;
- lite bridge and proof-producer services;
- deployment, readiness, monitor, ops, and token-list tooling.

Out of scope:

- testnet funds with no value;
- denial of service against local simulator processes;
- issues caused by user-modified local manifests or disabled readiness checks;
- third-party dependency vulnerabilities already publicly known upstream unless
  they create a concrete exploit in this repo.

## Testnet And Simulator Keys

Development keys in this repository are intentionally public and must only be
used for local or resettable testnet flows. Never use them for mainnet custody,
production administration, reserve reporting, or validator operation.

## Production Readiness

The existence of a passing test suite or readiness script does not by itself
approve a deployment for production. Mainnet deployments require independent
operator review, real key management, canonical manifests, reserve reporting,
and governance controls.
