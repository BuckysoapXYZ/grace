# Scopes: who may see a record

Apps can run in tiers: a farm or a restaurant at the bottom, a region or a company above it. A scope in the
contract says who may see a record of a type. It says nothing about how records travel; that may change.

- `local`: the record stays on its tier. This is the default for every type.
- `up`: the record goes to the tier above. Use it for aggregates and projections, such as a weekly harvest total,
  never for raw transactions.
- `shared`: the record is visible to all tiers, such as a crop variety or a seed offer.

A tier may aggregate what the tiers below it send, for example a regional total from many farms' weekly totals,
and may share the result. Today this is hub and spoke: one tier above many. Aggregation rules per tier are the
direction, not a promise.

The checker enforces the rules in the contract: fields marked `@xyz: private` may not appear in `up` or `shared`
records, and `up` and `shared` types may refer only to `shared` types. A contract that declares `up` or `shared`
needs `grace check --accept-scope <project>` (or `GRACE_ACCEPT_SCOPE=1`) after you review which records leave the
tier.

Keep sensitive and transactional records `local`. Exchange between tiers is not yet offered as a service, so do not
depend on it for a live farm or restaurant.
