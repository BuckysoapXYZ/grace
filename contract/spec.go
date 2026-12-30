// Package contract defines the interface available to gohtml.*.xyz templates.
//
// During deploy-time evaluation each ComplexType is passed as the root context ".":
//
//	gohtml.{{ snake .Name }}.xyz  →  xyz.actor.gohtml, xyz.film.gohtml, ...
//
// Template access pattern mirrors domain spec.go files — every return value is a
// named type, not a raw primitive.
//
// Quick reference:
//
//	{{ .Name }}                         EntityName  ("Actor")
//	{{ snake .Name }}                   "actor"
//	{{ range .Type.UiFields }}          visible fields (no IsRay fields)
//	    {{ .Name }}                     FieldName   ("ActorID")
//	    {{ .DisplayName }}              DisplayName ("ID")
//	    {{ .ColumnFormat }}             ColumnFormat ("timestamp_ms" | "phone" | "currency" | "")
//	    {{ .ColumnDisplay }}            ColumnDisplay ("{{.City.City}}" | "City" | "")
//	    {{ .RelationshipTarget }}       RelationshipTarget ("City" | "")
//	    {{ .Private }}                  whether the field is marked @xyz: private
//	    {{ if .Type.IsRay }}            one-to-many — skip in tables
//	    {{ if .Type.IsComplex }}        foreign key reference
//	    {{ .Type.FirstField.Name }}     PK of related entity
//	{{ end }}
//	{{ .File.ComplexTypes }}            all entities in the module
//	{{ .Type.FirstField.Name }}         primary key field name
//	{{ .Storage }}                      Storage ("table" | "service")
//	{{ .Mesh }}                         MeshScope ("local" | "up" | "shared")
//	{{ .Origin }}                       Origin ("facility" | "center")
//	{{ .ProjectionOf }}                 EntityName of the source type, "" unless a projection
//	{{ .ComposedOf }}                   EntityName of the base, "" unless a composed type
//	{{ range .File.Endpoints }}         one per type and projection
//	    {{ .List }} {{ .Item }}         "/api/type/menu_item_card", "/api/type/menu_item_card/{id}"
//	{{ .Moves.View.Navigate }}          a move to the type's own page, e.g. window.navigateTo('/actor/{{ "{{" }} .ActorID {{ "}}" }}')
//
// Layers: a project contract has one root interface per layer, and the build container decides what
// each layer generates.
//
//	Spec      (<project>/contract/spec.go)      entities  → tables, CRUD handlers, default list/view/edit/create pages
//	Workflow  (<project>/contract/workflow.go)  pages     → routes, link helpers, one page template per page type
//
// Entity (below) remains the root context of entity templates. Page (further below) is the root
// context of workflow page templates. Templates link through the workflow instead of writing URLs:
// entity templates via {{ .File.Workflow }}, shared templates (whose context is the file) via
// {{ $.Workflow }}, e.g. onclick="{{ ($.Workflow.Transition "MenuPage" "Recipe").Navigate }}".
//
// Every type also has its own pages: list, view, edit and create (/actor, /actor/{actor_id},
// /actor/edit/{actor_id}, /actor/create). They belong to the page graph without being declared, so a
// template that is generic over types moves to them through {{ .Moves }} instead of writing their URLs,
// with or without a workflow.go.
//
// Types: storage, mesh scope, origin, projections and endpoints. A project spec annotates a type in its doc comment, in
// the same form as @ui:
//
//	// FeatureStat @xyz: storage="service"
//	type FeatureStat interface { ... }
//
//	// CropFamily @xyz: mesh="shared"
//	type CropFamily interface { ... }
//
//	// HarvestWeek @xyz: storage="service", mesh="up", rows="..."
//	type HarvestWeek interface { ... }
//
//	// RegionalWindow @xyz: storage="service", mesh="shared", origin="center", rows="..."
//	type RegionalWindow interface { ... }
//
//	type Member interface {
//		// Email @xyz: private
//		Email() Email
//	}
//
//	// MenuItemCard @xyz: projection="MenuItem"
//	type MenuItemCard interface { ... }
//
//	storage="table"      the default, so unannotated specs are unchanged: a table, migrations, seed
//	                     loading and sync
//	storage="service"    no table, migration, seed or sync; its rows expression (v7) or, for a composed
//	                     type, its base's rows supply the rows
//	mesh="local"         the default; these rows never leave their facility
//	mesh="up"            publish only aggregate service rows or a projection of an aggregate to a center
//	mesh="shared"        publish explicitly shared reference rows or offers to mesh members
//	origin="center"      only a center may create these rows; otherwise the origin is a facility
//	@xyz: private         a field's name, phone, email, password or other identifying value; never publish it
//	projection="Source"  a pruned view of Source, never a table; it reads through its source
//
// The build rejects a spec that breaks any of these rules:
//
//   - storage is "table" or "service"; type keys also include rows (v7, on a service type only), mesh
//     (default "local") and origin (default "facility").
//   - A projection's source is a type returned by a Spec method, not another projection.
//   - A projection is not returned by a Spec method and carries no storage key.
//   - A shared or up type may reference only shared types. An up type must be a service aggregate with rows,
//     or a projection of an aggregate; raw local rows cannot be sent up.
//   - A field marked @xyz: private cannot appear in an up or shared type.
//   - A projection inherits its source's mesh scope and origin and cannot widen either; origin="center"
//     is valid only on a shared type.
//   - Changing mesh scope is a contract-version change and requires `grace check --accept-scope`.
//   - Every projection method is a method of its source with the identical signature (the subset
//     rule). Its first method is the source's primary key, so Item can address it.
//   - Type and projection names are unique, so their endpoint routes cannot collide.
//
// Composition: a type returned by Spec whose first member embeds another type returned by Spec is a
// composed type. It is its base plus derived fields: values computed from the base, never stored or set.
//
//	// ActorProfile @xyz: storage="service"
//	type ActorProfile interface {
//		Actor
//		FullName() FullName
//	}
//
// It inherits the base's primary key, columns and edges; templates see the base's fields first, then its
// own. Its rows are the base's rows, so inherited edges are the base's (batched and cached per request), and
// its derived fields are expressions (below). The build also rejects a composed type that breaks these rules:
//
//   - The base is its first member and the only type it embeds; the base is not composed itself.
//   - It is returned by a Spec method and declared storage="service" (it has no table of its own).
//   - Its own methods are derived fields: no parameters (edges belong on the base), a simple return
//     type, and no name the base already has.
//   - A projection of a composed type may pick inherited and derived methods alike.
//
// Expressions: a derived field is computed by an expression in its doc comment, on its own
// line (string literals inside it use single quotes, since the annotation value is double-quoted):
//
//	// TabSummary @xyz: storage="service"
//	type TabSummary interface {
//		Tab
//		// Total @ui: column_format="currency"
//		// Total @xyz: expr="sum(Items, .Price * .Quantity)"
//		Total() Price
//	}
//
// The build checks every expression against the spec; nothing evaluates a string at runtime. A composed type's rows are the base's rows, and each derived value is
// computed the first time it is read and kept for the request. The build also rejects a spec that breaks
// these rules:
//
//   - expr is the only @xyz key a derived method may carry, and only on a composed type; private is the
//     field-level privacy marker and cannot be placed on a type or workflow value.
//   - A composed type's derived fields are all expressions (v8: there is no hand-written resolver; a
//     composed type without them fails the boot).
//   - The expression parses, uses only the grammar and names below, and its type fits the field's: a
//     number fits a number field (an int never comes from a float without round), a bool a bool field,
//     a string a string field, a time a time.Time field. A field never holds a duration (time.Duration
//     fields are not part of the spec language): compare durations inside the expression instead.
//
// Names an expression sees:
//
//	Field           a simple field of the base, by method name: TabID, GuestCount, OpenedAt
//	Edge            a to-one edge of the base, Ticket(target Ticket) Ticket: a row, read as Edge.Field
//	Ray             a one-to-many edge, Lines(target L, via L) []L: a list to aggregate
//	.Field          inside a predicate, the current element's field, edge or ray: .Price, .Ticket.Price
//	Origin          the hidden facility id on a received up/shared mesh row; not a contract field
//
// A missing to-one edge reads as a row whose fields are all zero values, so a sum over it adds 0.
// The type's own derived fields are not visible. A nullable (pointer) field (v13) is visible but may be
// empty, so it is read only as F == nil, F != nil or F ?? x (the value of F, or x, of F's type, when F is
// empty); any other use of it (arithmetic, a comparison with a value, an argument) is a build error. A
// NULL column is empty; the store reads NULL as the zero value, so a zero value (0, '', false,
// 0001-01-01) is empty too. Values have six types:
// bool, int (every integer field), float (float32/float64 fields), string, time (time.Time) and
// duration (time - time, duration('90m')), plus lists of rows or values.
//
// Grammar (the expression subset the build accepts):
//
//	literals        42  1.5  'text'  true  false
//	arithmetic      + - * on numbers (int op int is int, anything with a float is float); / is always
//	                float; % on ints; ** is float; unary - and +
//	comparison      == != on values of one type (numbers compare across int and float);
//	                < <= > >= on numbers, strings, times and durations
//	logic           and && or || not !
//	strings         + concatenates
//	time            time - time is a duration; time + duration and time - duration are times;
//	                duration + duration and duration - duration are durations
//	conditional     cond ? a : b (both branches of one type)
//	pipes           Lines | filter(.Active) | count(.Quantity > 0) is count(filter(Lines, .Active), ...)
//
// Everything else is a build error: nil and ?? outside a nullable field's tests (v13), ?., let, indexing and
// slicing, array and map literals, in, matches, contains, startsWith, endsWith, method calls, and
// functions outside this table. v7 lifts
// this for let, records, list literals, indexing and in, and adds built-ins (see Values below); slicing
// and the rest stay build errors.
//
// Built-ins (a predicate is an expression over the element, written with .Field):
//
//	len(list) int                       len(string) int
//	count(list, predicate bool) int
//	sum(list of number) number          sum(list, predicate number) number   0 for an empty list
//	min(list of T) T                    min(a T, b T, ...) T                 T: number, time or duration
//	max(list of T) T                    max(a T, b T, ...) T                 an empty list is an error
//	filter(list, predicate bool) list   map(list, predicate T) list of T
//	all(list, predicate bool) bool      any(list, predicate bool) bool       all of an empty list is true
//	round(number) float                 half away from zero
//	abs(int) int                        abs(float) float
//	now() time                          the request's time, the same for every value of a request
//	date(string) time                   RFC 3339 or 2006-01-02
//	duration(string) duration           Go syntax: '90m', '1h30m'
//	exists(edge) bool                   whether a to-one edge has a row (v6)
//	year(time) int  month(time) int  day(time) int   calendar date parts
//	iso_year(time) int  iso_week(time) int          ISO-8601 sowing and harvest week parts (v10)
//	add_days(time, int) time                        calendar days in the time's location
//	days_between(time, time) int                    calendar days from the first date to the second
//	day_of_year(time) int                           1 to 366 in the time's location
//	iso_week_start(year, week int) time             Monday at 00:00 UTC, or zero for an invalid ISO week
//	sin(float) float  cos(float) float              argument in radians
//	atan2(y, x float) float                         result in radians
//	sun_elevation(lat, lon float, at time) float    geometric elevation in degrees above the horizon
//	sun_azimuth(lat, lon float, at time) float      degrees clockwise from north, in [0, 360)
//	day_length(lat float, date time) float          daylight hours; polar night/day are 0/24
//	sunrise(lat, lon float, date time) time         UTC instant; zero when the Sun does not rise
//	sunset(lat, lon float, date time) time           UTC instant; zero when the Sun does not set
//
// Scalars in every expression (v15): noise(seed, a, b int) float is a deterministic sample in [0, 1);
// clamp(x, lo, hi number) float limits x to [lo, hi] and fails when lo > hi. Both are available in fields,
// guards, declared moves and values.
//
// Scalars in every expression (v14): the built-ins that map values to a value, and touch no list, record or
// state, are available to derived fields, guards and declared moves too, not only to values: float, floor,
// ceil, sqrt, exp, log10, the date parts (year, month, day, iso_year, iso_week, weekday, hour), the day
// arithmetic (add_days, days_between, day_of_year, iso_week_start), lower, upper, trim, contains,
// startsWith, endsWith, format_date, format_num, format_signed and the new int(number) int, which truncates
// toward zero (int(202603 / 100) is 2026). A guard can count days: days_between(RentalDate, ReturnDate ??
// now()), or check text: Email contains '@'. The list, record, format and arc built-ins stay with values.
//
// A literal argument of date or duration is checked at build time. At runtime, division or % by zero,
// min or max of an empty list, and a bad date or duration fail the request with 500 and the field's
// name ("TabSummary.Total: division by zero"), never with a stack trace.
//
// Declared moves (v6): a workflow move with an action may declare its write in its doc comment instead of
// a hand-written command, one @xyz line per guard and one for the write. Guards run in declaration order:
//
//	// Close @ui: label="Close tab", action="close", confirm="Close this tab?"
//	// Close @xyz: guard="Active", refuse="409:tab {TabID} is already closed"
//	// Close @xyz: guard="OpenCount == 0", refuse="409:tab {TabID} has {OpenCount} items not yet delivered"
//	// Close @xyz: set="Active = false; LastUpdate = now()"
//	Close(TabID) TabPage
//
//	// Open @ui: label="Open Tab", action="open"
//	// Open @xyz: create="Tab(ServiceTableID = Input.ServiceTableID, GuestCount = Input.GuestCount, Active = true, OpenedAt = now(), LastUpdate = now())"
//	// Open @xyz: guard="exists(ServiceTable)", refuse="404:no table {ServiceTableID}"
//	// Open @xyz: guard="GuestCount >= 1", refuse="400:a tab needs at least one guest"
//	// Open @xyz: guard="!any(ServiceTable.Tabs, .Active)", refuse="409:{ServiceTable.Name} already has an open tab"
//	Open() TabListPage
//
//	set="Field = expr; ..."              updates the row the move is on, read by its key from the payload
//	create="Type(Field = expr, ...)"     creates a row of the type the move writes
//	every="3s"                            schedules a set move on the core; minimum interval 1s
//	guard="expr", refuse="S:message"     refuses the move with status S unless expr holds
//
// The move writes the page's type (a composed type's base, a projection's source), as any action does, and
// its key is "<type snake>.<action>" ("tab.close"). What its expressions see:
//
//	set        guards and assignments read the row as stored before the move, by the names above: its
//	           fields, edges and rays, and on a page of a composed type its derived fields too (OpenCount)
//	create     the assignments read only Input and the built-ins; the guards then read the new row: the
//	           fields create assigns (zero values elsewhere) and its to-one edges, found by the key fields it
//	           assigns (ServiceTable by ServiceTableID); a new row has no rays
//	Input.F    field F of the written type from the move's payload (its bound parameters and the page's
//	           [data-field] inputs), typed as F; a missing or malformed value answers 400
//
// A refusal answers its status with its message, in which each {expr} is replaced by the value of expr,
// read like the guard; nothing is written. Status 200 is a refusal that is not an error: the move writes
// nothing and succeeds. Any other status is 400-499. A set move answers 400 without its key in the payload
// and 404 ("no tab 8") when its row does not exist. The assignments are computed from the row as read
// (set="A = B; B = A" swaps), the write runs in the move's single transaction, and the request cache is
// cleared after it. A runtime failure answers 500 with the move's key ("tab.close: division by zero").
//
// The build also rejects a workflow that breaks these rules:
//
//   - guard, refuse, set, create and every are the only @xyz keys of a move; guard and refuse come together
//     on one line; a move declares exactly one set or one create, and guards only with one of them. every is
//     valid only on a set move and must be at least one second.
//   - Only a move with an action other than create, update, mutation and delete declares them, and only
//     one move per key; other moves with the same action share its write.
//   - The written type is stored (storage="table"); create names it.
//   - An assignment sets a simple field of the written type, at most once, never an integer primary key
//     (the database assigns it); create assigns any other primary key. A nullable field (v13) is
//     assigned a value of its type or emptied (set="ReturnDate = nil"); create may leave it out, and
//     then it stays empty. Input never carries a nullable field.
//   - Each expression checks against the names above: a guard computes a bool, an assignment fits its
//     field as an expression field does, and a {expr} computes a value, not a row or a list.
//
// Values (v7): named expressions computed from the data, declared on the Workflow root or on a page, one
// @xyz line each. A value may take typed parameters; then it is a function, and each distinct argument list
// is computed once:
//
//	// Workflow @xyz: value="Days = calendar(map(table(Price), .TradeDate))"
//	// Workflow @xyz: value="Today = len(Days) - 1"
//	// Workflow @xyz: value="Returns(day int) = group(...)"
//	type Workflow interface { Home() HomePage }
//
//	// TopicPage @xyz: guard="TopicGroup in Topics", refuse="404:unknown topic group {TopicGroup}"
//	// TopicPage @xyz: value="Day = DayOf(Date)"
//	// TopicPage @xyz: value="KPIs = [{Label: 'As of', Value: format_date(Days[Day]), Hint: ''}]"
//	type TopicPage interface { ... }
//
//	value="Name = expr"                  a value; Name is an exported Go identifier
//	value="Name(p T, ...) = expr"        a function of its parameters; T is bool, int, float, string or time
//	guard="expr", refuse="S:message"     on a page: refuses to render it with status S unless expr holds
//
// What a value's expression sees, besides the names of its own parameters:
//
//	table(Type)     every row of a stored type, read once per snapshot generation (a list of rows)
//	Workflow value  any value of the Workflow root, by name; a function is called like a built-in: Returns(d)
//	page value      on a page, the page's earlier values and its state by type name (Date, TopicGroup).
//	                The names of its data methods are reserved: a value reads rows through table(Type)
//
// A value is computed when it is first read and kept for the snapshot generation: until the data changes,
// every request shares it, and concurrent first reads share one computation. A failure is not kept; the
// next read computes again. Page values join the page context by name beside the state and the data
// methods, so their names may not repeat one of those. A page with values or guards has a route of its own
// (not a type's list, view, edit or create page). A page guard reads the page's state, Workflow values
// and the page values declared above it, and its refusal is rendered like a refused move.
//
// Rows (v7): a storage="service" type that is not composed declares its rows. The expression sees
// table(Type) and the Workflow values and computes a list of records whose keys are the type's simple
// fields (edges read through their key fields, as for a stored row):
//
//	// FactorSignal @xyz: storage="service", rows="map(Signals(Today), ({FactorSignalID: #index + 1, ...}))"
//
// The rows are served like stored rows: list pages, the Reader and /api/type/<snake> filter, sort and page
// them. Every field gets a value; the primary key is unique.
//
// Grammar additions (v7), still checked and compiled at build time:
//
//	let             let x = expr; body          names an intermediate result inside one expression
//	records         {Label: 'As of', Value: v}   field names are identifiers; read as .Label; a record type
//	                is the set of its field names and types, and records of one list share it
//	lists           [a, b, c]  list[i]  i in list     an index outside the list fails like division by zero
//	element         # is the current element of a predicate over a list of values; #index its position
//	                (map only). A record computed by a predicate is parenthesised: map(xs, ({A: .X})), since
//	                a bare { right after the list opens the predicate. # is always the innermost element:
//	                to read an outer one inside a nested predicate, pass it to a value with parameters
//	                (rolling(day, 250, Daily(#)) with Daily(d int) = group(filter(..., .Day == d), ...)).
//
// Built-ins added in v7 (list<T> is a list, rec a record; every one is generic over the data):
//
//	first(list) T  last(list) T                    an empty list is an error
//	sort_by(list, key, desc bool) list             stable; key is a predicate (number, string or time)
//	take(list, n int) list                         the first n (all when shorter)
//	range(n int) list<int>  range(from, to, step int) list<int>    from inclusive, to exclusive
//	distinct(list) list                            first occurrence kept, in order
//	concat(list, list, ...) list
//	flatten(list of list) list                     the lists one after the other
//	exp sqrt log10 floor ceil (number) float       sqrt of a negative number is NaN, like the data
//	is_nan(float) bool
//	format(pattern string, args...) string         verbs %d %s %v %% and %.Nf (N = 0-9); %0Nd (v14) pads an
//	                                               int with zeros to N digits (N = 1-9)
//	format_num(float) string                       0, 1 or 2 decimals by magnitude, never "-0"
//	format_date(time) string                       2006-01-02
//	join_text(list of string, sep string) string   the strings with sep between them
//	facility() string                              (v11) the facility id of the tier computing the
//	                                               value, "" outside a mesh
//
// Built-ins added in v13, for values, rows and page guards like the other built-ins above:
//
//	lower(string) string  upper(string) string     case mapping
//	trim(string) string                            without leading and trailing white space
//	trim(string, cutset string) string             without leading and trailing runes of cutset
//	split(string, sep string) list<string>         the parts between each sep; '' is an empty list
//	contains(s, sub string) bool                   also written s contains sub
//	startsWith(s, prefix string) bool              also written s startsWith prefix
//	endsWith(s, suffix string) bool                also written s endsWith suffix
//	drop(list, n int) list                         without the first n (all when n <= 0, empty past the
//	                                               end); page k of size s is take(drop(l, (k-1)*s), s)
//	weekday(time) int                              1 (Monday) to 7 (Sunday), ISO-8601 like iso_week
//	hour(time) int                                 0 to 23 in the time's location
//
// Arc math (v7): the group-by and join arcs, rolling statistics and the layout drawn from them. A moments
// record is {Key, Obs int, Sum float, SumSq float}; keys are strings or ints.
//
//	tokenize(text string, punct string) list<string>    whitespace split; each rune of punct is its own
//	                                                    token; <TAG> stays one token
//	ngrams(tokens list<string>, n int) list<string>     space-joined, repeats kept
//	calendar(list<time>) list<time>                     distinct days (UTC midnight), ascending
//	next_after(cal list<time>, t time) int              the first index after t's day; len(cal) when none
//	group(list, key, value) list<moments>               stable CSR group-by, keys ascending
//	join(left, right, leftKey, rightKey) list<rec>      inner join, {L, R} per match, left order kept
//	rolling(day int, window int, daily) list<moments>   the sum of daily(d) over d in (day-window, day],
//	                                                    daily a predicate over # (the day) giving moments;
//	                                                    incremental: day adds daily(day) and drops
//	                                                    daily(day-window), with Parquet checkpoints
//	weighted(day int, weights list<float>, daily)       per key: {Key, Weight, Sum} of daily over the last
//	                                                    len(weights) days, oldest first, Sum = Σ w·Sum
//	mean(moments) stddev(moments) tstat(moments) float  Sum/Obs, population sd (NaN below 0), mean/(sd/√Obs)
//	rank_avg(list<float>) list<float>                   1-based, ties share the average rank
//	spearman(a, b list<float>) float  pearson(...)      0 when a side is constant
//	quantile(list<float>, q float) float                the value at floor(q·(n-1)) of the sorted list
//	top_minus_bottom(signal, outcome list<float>, fraction float) float
//	cumsum(list<float>) list<float>
//	mean_t(list<float>, overlap float) rec              {Mean, T}: T = mean/(sd/√(n/overlap)), 0 when n < 2
//
// Layout (v7): records already in SVG viewBox coordinates, rounded to 0.1, so a blueprint only draws.
//
//	bar_chart(title string, labels list<string>, values list<float>, width float) rec
//	line_chart(title string, series list<{Name, Points list<{Date string, Value float}>}>, w, h float) rec
//	heatmap_bands(title, note string, rows list<{Label, Band string, Values list<float>}>, columns list<string>,
//	              summary string) rec    rows banded and sorted by the last column; a summary bar per band
//	corr_matrix(title, note string, rows list<{Values list<float>}>, columns list<string>) rec
//	diverging(t float) string                           a fill from red (-1) over near white to green (1)
//
// The chart records are {Title, W, H, Plot {X, Y, W, H, R, B}, Zero, Lines, Bars, XTicks, YTicks, Empty} and
// the heatmaps {Title, Note, W, H, Bands, Cells, Bars, Rule, Swatches, Labels, Empty}.
//
// Readiness (v7): GET /api/warm computes every Workflow value without parameters and the rows of every
// service type with a rows expression, then answers 200 with what it computed; GET /api/ready answers 503
// until a warm-up of the current snapshot generation finished, then 200. Both are plain text.
//
// The build also rejects a workflow that breaks these rules: value, guard and refuse are the only @xyz keys
// of the Workflow root and of a page; names are unique in their scope; a value reads only values declared
// above it (functions may call themselves only through rolling and weighted); a rows expression fits its
// type; every expression checks against the grammar, the names and the built-ins above.
//
// Version history (a change to this file is a contract change; the build service must implement it):
//
//	v15 Deterministic noise(seed, a, b) for repeatable simulation values, clamp(x, lo, hi) for bounding
//	    them, and every on set moves for core-only scheduled writes (minimum 1s, sequential with no catch-up).
//	    Additive: projects that do not use them expand byte-identically to v14.
//	v14 Scalars in every expression: float, floor, ceil, sqrt, exp, log10, the date parts, the day
//	    arithmetic, lower, upper, trim, contains, startsWith, endsWith, format_date, format_num and
//	    format_signed compile in derived fields, guards and declared moves as in values. int(number)
//	    truncates toward zero. format pads ints with zeros (%0Nd). Additive: a project that does not use
//	    them expands byte-identically to v13.
//	v13 Nullable fields: visible to expressions through F == nil, F != nil and F ?? x, assignable (a value
//	    or nil) by declared moves. String built-ins: lower, upper, trim, split, contains, startsWith,
//	    endsWith. drop(list, n) for paging. weekday and hour. The WASM template helpers are the SSR set
//	    (dict, scalar, formatCurrency, ...), with the same keys and behaviour. Additive: a project that
//	    does not use them expands byte-identically to v12.
//	v12 Date arithmetic, ISO-week starts, trigonometry and solar position/daylight built-ins.
//	v11 facility(): the facility id of the hub computing a value. A mesh type that must say where its rows
//	    come from declares an ordinary Origin field and its rows expression sets Origin: facility().
//	v10 Calendar date-part built-ins: year, month, iso_year and iso_week for contract expressions.
//	v9  Mesh scope (mesh), origin, and field privacy (private). Existing types remain local and
//	    facility-origin by default; changing scope requires an explicit checker acceptance.
//	v8  No client Go: projects are the contract, UI blueprints and seed data only. service/api, client
//	    resolvers, client commands, client routes and client page resolvers are gone; every calculation
//	    is an expression (derived fields, declared moves, values, rows). A move with an action and no
//	    declared write runs the archetype's create, update/mutation or delete.
//	v7  Values on the Workflow root and on pages (with parameters), page guards, rows of service types, let,
//	    records, lists, #, the list, number and format built-ins, arc math, layout, /api/warm and
//	    /api/ready. Additive: a project without them expands byte-identically to v6.
//	v6  Declared moves: guard/refuse, set and create on a move with an action, Input, and the built-in
//	    exists. Additive: a workflow without them expands byte-identically to v5.
//	v5  Expressions: @xyz: expr="..." on the derived fields of a composed type, the grammar and the
//	    built-ins above. Additive: a spec without expressions expands byte-identically to v4.
//	v4  Entity.Moves and EntityMoves: the moves to a type's own pages. WorkflowInfo.Page.
//	    Transition.Placement "sidebar". A move with an action on a page showing a composed type writes its
//	    base, and a refused write shows the server's message. Additive: a template that does not use them
//	    expands byte-identically to v3 (a move with an action now also reports a refused write).
//	v3  Entity.ComposedOf and composed types. Additive: a spec without composed types expands
//	    byte-identically to v2.
//	v2  Entity.Storage, Entity.ProjectionOf, FileInfo.Projections, FileInfo.Endpoints and Endpoint.
//	    Additive: a spec without @xyz annotations expands byte-identically to v1.
//	v1  Entity, FileInfo, TypeInfo, FieldInfo, FieldTypeInfo and the workflow layer (Page and below).
package contract

// Primitive types — every return value is a named type, same pattern as domain spec.go files.
type EntityName string
type ModuleBase string
type PackageName string
type ModulePath string
type FieldName string
type DisplayName string
type TypeName string
type ColumnFormat string
type ColumnDisplay string
type RelationshipTarget string
type Params string
type Ordinal int
type Storage string // "table" | "service"
type MeshScope string // "local" | "up" | "shared"
type Origin string    // "facility" | "center"

// Entity is the root context "." when evaluating gohtml.*.xyz templates.
type Entity interface {
	Name() EntityName
	ModuleBase() ModuleBase
	PackageName() PackageName
	Type() TypeInfo
	File() FileInfo
	Storage() Storage           // from @xyz: storage="...", "table" by default; a projection reports its source's
	Mesh() MeshScope             // from @xyz: mesh="local" | "up" | "shared"; "local" by default
	Origin() Origin              // from @xyz: origin="center"; "facility" by default
	ProjectionOf() EntityName   // from @xyz: projection="..."; "" for a type in Spec
	ComposedOf() EntityName     // the base a composed type embeds; "" for any other type
	Moves() EntityMoves         // the moves to the type's own pages; a projection's are its source's
}

// EntityMoves is accessed via {{ .Moves }}. Each is a Transition (below) without an action. View and Edit
// bind the primary key from the current dot: the row inside a range over rows, the entity on its own view
// or edit page.
type EntityMoves interface {
	List() Transition   // "/actor"
	View() Transition   // "/actor/{{ "{{" }} .ActorID {{ "}}" }}"
	Edit() Transition   // "/actor/edit/{{ "{{" }} .ActorID {{ "}}" }}"
	Create() Transition // "/actor/create"
}

// FileInfo is accessed via {{ .File }}.
type FileInfo interface {
	Module() ModulePath
	ComplexTypes() []Entity     // the types in Spec, stored and service, never projections
	Projections() []Entity      // projection interfaces, in declaration order
	Endpoints() []Endpoint      // one per type, then one per projection, in the orders above
	Workflow() WorkflowInfo
}

// Endpoint is the context "." inside {{ range .File.Endpoints }}. Every type and projection is
// served as JSON by walking its interface; a projection serves only its own methods.
type Endpoint interface {
	Entity() Entity  // the type or projection served
	List() Route     // "/api/type/<snake name>"
	Item() Route     // "/api/type/<snake name>/{id}", where id is the value of Entity.Type.FirstField
}

// TypeInfo is accessed via {{ .Type }}.
type TypeInfo interface {
	UiFields() []FieldInfo  // fields visible in UI (excludes IsRay, respects @ui annotations)
	Fields() []FieldInfo    // all fields including hidden; a projection lists only its own methods
	FirstField() FieldInfo  // primary key
	IsComplex() bool
	IsPrimary() bool
}

// FieldInfo is the context "." inside {{ range .Type.UiFields }}.
type FieldInfo interface {
	Name() FieldName
	DisplayName() DisplayName           // from @ui: column_name="..." or auto-generated
	TypeName() TypeName
	ColumnFormat() ColumnFormat         // "timestamp_ms" | "phone" | "currency" | ""
	ColumnDisplay() ColumnDisplay       // "{{.City.City}}" | "City" | ""
	RelationshipTarget() RelationshipTarget
	Params() Params                     // non-empty on relationship fields (target X, via Y)
	Type() FieldTypeInfo
	Ordinal() Ordinal                   // -1 → show last (metadata fields like LastUpdate)
	IsID() bool
	Private() bool                      // from @xyz: private; field is excluded from up and shared types
}

// FieldTypeInfo is accessed via {{ .Type }} inside a field range.
type FieldTypeInfo interface {
	IsRay() bool       // slice/array — skip in list/view tables
	IsComplex() bool   // references another entity (foreign key)
	IsPointer() bool   // nullable pointer type
	IsOptional() bool
	FirstField() FieldInfo // primary key of the related entity
}

// --- Workflow layer: page templates ---
//
// Each page interface reachable from a project's Workflow root is passed as the root context ".":
//
//	gohtml.page.xyz                       default, evaluated once per page without an override
//	gohtml.<snake page>.xyz               override, bound by its first line {{/* @page: RecipePage */}}
//
// The expanded page is rendered with the page's runtime context: every data method by name
// ({{ "{{" }} .MenuItem {{ "}}" }}, {{ "{{" }} .Venues {{ "}}" }}, lazily loaded — rays via .Slice) and every parameter by its
// type name ({{ "{{" }} .MenuItemID {{ "}}" }}).
//
// Quick reference:
//
//	{{ .Name }}                         PageName ("RecipePage")
//	{{ .Route }}                        Route    ("/recipe/{menu_item_id}")
//	{{ .IsEntityRoute }}                whether an existing entity handler owns this route
//	{{ range .Params }}                 the page state: parameters it was entered with
//	{{ range .Data }}                   read-only data methods
//	    {{ .Entity.Type.UiFields }}     the entity contract above
//	    {{ range .Transitions }}        row transitions: bound from the current row
//	{{ range .Transitions }}            page transitions
//	    {{ .Label }} {{ .Icon }}        from @ui: label=, icon=
//	    {{ .Navigate }}                 ready-made JS, e.g. window.navigateTo('/menu_item/edit/{{ "{{" }} .MenuItemID {{ "}}" }}')
//	    {{ .To.Name }}                  target page
//
// from= data paths can apply a template function, e.g. from="MenuItem.RecipeType.Name|snake".

type PageName string
type Route string
type Title string
type TemplateName string
type MethodName string
type Label string
type Icon string
type Group string
type Placement string
type Target string
type Action string
type Confirm string
type Binding string
type Navigate string

// Page is the root context "." when evaluating page templates.
type Page interface {
	Name() PageName
	Route() Route               // from @ui: route="..." or /<snake name without "Page">/{<snake param>}...
	Title() Title               // from @ui: title="..." or derived from Name
	Template() TemplateName     // the override bound by @page, or "gohtml.page.xyz"
	IsEntityRoute() bool        // true when an existing entity route already serves this page
	Params() []PageParam        // the page state
	Data() []PageData
	Transitions() []Transition  // page-scope transitions (row transitions live on PageData)
	Workflow() WorkflowInfo
	File() FileInfo
}

// WorkflowInfo is accessed via {{ .Workflow }}.
type WorkflowInfo interface {
	Root() Page       // the page the Workflow root method returns (Home)
	Pages() []Page    // every reachable page
	Page(name string) Page // the page named name ("TablePage"), nil if there is none
	Transition(page, name string) Transition
}

// PageParam is the context "." inside {{ range .Params }}.
type PageParam interface {
	Name() FieldName  // "menu_item_id" — the route placeholder
	TypeName() TypeName // "MenuItemID" — the runtime context field
}

// PageData is the context "." inside {{ range .Data }}.
type PageData interface {
	Name() MethodName       // "MenuItem", "Venues"
	Entity() Entity         // the entity contract above
	IsRay() bool            // []Entity — range over .Slice at runtime
	Transitions() []Transition // transitions whose parameters bind from the current row
}

// Transition is the context "." inside {{ range .Transitions }}.
type Transition interface {
	Name() MethodName
	To() Page
	Label() Label           // @ui: label="..." or derived from Name
	Icon() Icon             // @ui: icon="..." (bootstrap icon name)
	Group() Group           // @ui: group="..."
	Placement() Placement   // "header" | "footer" | "inline" | "sidebar" (a move of the root page, shown by the
	                        // layout's sidebar on every page)
	Target() Target         // "content" | "panel" | "modal"
	Bindings() []Binding    // per parameter: a constant, a data path or a context field
	Action() Action         // the write run before moving, a declared move (v6) or the archetype's write; ""
	                        // for plain navigation. It writes the page's type: a projection's source, a
	                        // composed type's base
	Confirm() Confirm
	Href() Route            // the target route with runtime placeholders
	Navigate() Navigate     // the onclick expression, including action and confirm; a refused write shows the
	                        // server's message and does not move
}
