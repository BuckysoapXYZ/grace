# Your contract is the app description

A grace domain begins with a description of the people, things and records the app needs. The build service reads
that description and returns the application. You do not write the application's server code.

Each domain keeps its description in `contract/spec.go`. Think of it as a set of named record types. A `Bed` has a
name and a length; a `Harvest` belongs to a `Bed` and records a date and weight. A relationship says how one record
is connected to another. Seed files in `data/*.tsv` provide starting records in a spreadsheet-like format.

`contract/workflow.go` describes the pages people use and the values shown on them. A page can show a list,
calculate a total, or link to another page. Calculations are checked expressions, not custom code. An expression
the checker does not understand is rejected before anything is built.

The examples below use today's syntax. Read them for the ideas; the syntax may change.

## Values and records

A value is a named type, so a weight is never confused with a price. A record lists its fields by value. To add
computed fields to a record, compose a new type from it instead of changing it: it keeps every field of its base and
adds values computed by an expression, never stored or set.

```go
type PlotID int32
type PlotArea float64
type PlotYieldKg float64

type Plot interface {
    PlotID() PlotID
    Name() Name
    PlotArea() PlotArea
}

// PlotReport @xyz: storage="service"
type PlotReport interface {
    Plot
    // Yield @xyz: expr="PlotArea * 2.5"
    Yield() PlotYieldKg
}
```

A projection is a smaller view of a record for a boundary such as public JSON: it starts with the record's key and
lists only fields the record has.

## Pages, values and guards

A page has a route and a title. When it needs values the page graph cannot express (a chart, a total over a
window), declare them as page values; values several pages share belong to the workflow. A guard says when a page
may be shown and what to answer when it may not:

```go
// Workflow @xyz: value="Yields = group(table(Plot), .FarmID, .PlotArea * 2.5)"
type Workflow interface { Home() HomePage }

// FarmPage @ui: route="/farm_yield/{farm_id}", title="Yield"
// FarmPage @xyz: guard="FarmID in map(Yields, .Key)", refuse="404:farm {FarmID} has no plots"
// FarmPage @xyz: value="Mine = first(filter(Yields, .Key == FarmID))"
type FarmPage interface { Home() HomePage }
```

The page's template then sees one flat set of names: the page's state (`FarmID`), its data and its values
(`Mine`). A value whose name is already taken is an error.

## Moves

A move goes from one page to another. A move with an action writes, then moves: it lists its guards, each with the
status and message of a refusal, and then what it sets or creates.

```go
// Close @ui: label="Close tab", icon="x-circle", action="close", confirm="Close this tab?"
// Close @xyz: guard="Active", refuse="409:tab {TabID} is already closed"
// Close @xyz: set="Active = false; LastUpdate = now()"
Close(TabID) TabPage
```

A refused move writes nothing and answers its status; the browser shows the message instead of moving. Because a
page is entered with the same parameters from everywhere, an action on a row lives on that row's own page. The full
rules and the expression grammar are in [contract/spec.go](../contract/spec.go).

## Keeping records local or sharing totals

Every type stays `local` unless it is deliberately given another scope:

- `local` records stay where they were made, including people, tabs, payments and day-to-day farm records.
- `up` records go to the tier above, such as a weekly harvest total. Raw transactions are not eligible.
- `shared` records are visible to all tiers, such as a crop variety or a seed offer the owner chooses to publish.

Fields labeled `@xyz: private` identify information that must not be included in `up` or `shared` records.
Shared and up types may refer only to other shared types. The checker enforces these rules; a model does not
decide what data is safe to publish. A contract that declares `up` or `shared` needs
`grace check --accept-scope <project>` after you review the declaration. See [mesh.md](mesh.md).

## Making a change

Describe the record or page change in plain language with `grace prompt`. It proposes complete contract or
workflow files, has them checked, and shows you a diff. The proposal is not applied unless you approve it. You can
also edit the contract yourself and run `grace lint <project>` or `grace check <project>`.
