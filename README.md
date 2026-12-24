# querious-substrait

Pure-Crystal Substrait Protobuf `LogicalPlan` serializer and deserializer for Querious—the Crystal counterpart to Rust's `datafusion-substrait` crate. Enables cross-engine and multi-node query plan exchange using the official [Substrait](https://substrait.io) binary Protobuf wire format.

## Features

- **Spec-compliant Substrait Protobuf v3 codec:** Encodes and decodes official `SubstraitPlan` (`substrait.Plan`), `PlanRel`, `RelRoot`, `Version` (`0.63.0`), `SimpleExtensionURI`, and `SimpleExtensionDeclaration` (`ExtensionFunction`, `ExtensionType`, `ExtensionTypeVariation`) via [`Qard/protobuf.cr`](https://github.com/Qard/protobuf.cr).
- **Rich relational operator coverage:** Round-trips `ReadRel` (named tables & schemas), `FilterRel`, `ProjectRel`, `AggregateRel`, `JoinRel`, `SortRel`, `FetchRel` (limit/offset), `SetRel`, and scalar/aggregate/window expressions.
- **Extension function & UDF bridging:** Maps Querious scalar/aggregate/window functions and custom UDFs (including dynamic numeric functions and `date_bin`) to Substrait extension anchors.
- **Clean top-level API:** Convert any `Querious::LogicalPlan` or `Querious::LogicalPlanBuilder` to/from Substrait wire bytes or structured `SubstraitPlan` messages via `Querious::Substrait.to_bytes`, `Querious::Substrait.from_bytes`, and `Querious::Substrait.to_plan_message`.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  querious-substrait:
    github: querious-cr/substrait
    branch: main
```

No external native libraries beyond `querious-engine` prerequisites are required.

## Quick Example

```crystal
require "querious-substrait"

session = Querious::Session.new
plan = session.sql("SELECT 1 + 2 AS answer")

wire_bytes = Querious::Substrait.to_bytes(plan)
restored = Querious::Substrait.from_bytes(wire_bytes, session)

batches = session.collect(restored)
puts "Restored plan returned #{batches.sum(&.row_count)} row(s)"
batches.each(&.release)
```

## Testing & Benchmarking

```bash
crystal spec
crystal spec -Dexecution_context
crystal run --release -Dexecution_context bench/benchmark.cr
```

## License

MIT — see [LICENSE](LICENSE).
