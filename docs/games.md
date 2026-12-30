# Games on Grace

Grace contracts can describe simulation games as well as business applications. The record model stores the
shared world and player actions; typed expressions derive weather, growth, score, or other repeatable values;
page templates render the current state as HTML and SVG. The simulation rules stay in the contract instead of
becoming a second client-side engine.

## Deterministic values

Contract v15 adds two scalar expression helpers:

- `noise(seed, a, b)` returns a stable sample in `[0, 1)` for the same integer inputs. Use an explicit world
  seed and coordinates such as the game day and an event channel; do not use a browser's random source for a
  value every viewer must agree on.
- `clamp(x, lo, hi)` bounds a numeric value and refuses reversed bounds.

The built-ins work in derived fields, guards, declared moves, and page values. They are pure: the same inputs
produce the same result on every reader and rebuild.

## Shared clock

A game that advances while nobody is watching can store its day in a world row and declare a scheduled set
move:

```go
// Tick @ui: label="Tick", action="tick"
// Tick @xyz: every="3s"
// Tick @xyz: guard="Running", refuse="200:the game is paused"
// Tick @xyz: set="Day = Day + 1"
Tick(WorldID) BoardPage
```

The scheduled move runs on the authoritative server, inside the ordinary write transaction and synchronization
path. Ticks are sequential; a slow tick is not overlapped and does not trigger a catch-up burst. The minimum
interval is one second. A paused move can refuse with status 200 and make no write. Edge/browser builds display
the saved day and do not run the scheduler.

Run one scheduler authority for a shared world. If an application is scaled to multiple server instances, its
deployment must ensure only one instance runs scheduled moves until it has a scheduler lease/leader mechanism;
the current scheduler is not a distributed lock.

## Multi-viewer and offline policy

Each player action is a normal saved move. Connected viewers receive committed state through the existing
synchronization path, so their derived values are recomputed from one saved world day and the same actions.
Browsers can use the existing offline outbox behavior; if their local history is too old to reconcile, they
should return to the authoritative server snapshot rather than continue from a divergent game day.

Names and player rows do not authenticate a person or grant permissions. A game that needs identity, private
worlds, turn ownership, or a stronger policy for conflicting offline actions must model those requirements
explicitly; deterministic weather alone does not solve multiplayer conflict resolution.