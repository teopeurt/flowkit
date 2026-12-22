# @teopeurt/flowkit-notify

## 1.3.0

No changes in this release.

## 1.2.0

No changes in this release.

## 1.1.1

### Patch Changes

- cea33bc: FlowKit 1.1.0 was published with `workspace:^` internal dependency ranges and cannot be installed outside the monorepo. This release publishes installable manifests; use this version or later.

## 1.1.0

No changes in this release.

## 1.0.0

### Major Changes

- 603a238: Add the worker-enrolment conformance contract, including organization-scoped IDs and the new
  action and signal contracts. These are breaking public contract changes, so `major` is correct;
  Changesets 3.0.0 applies this bump as `0.2.0` → `1.0.0` for each package.
