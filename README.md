# queryflow-substrait

Pure-Crystal Substrait Protobuf `LogicalPlan` serializer and deserializer for QueryFlow—the Crystal counterpart to Rust's `datafusion-substrait` crate. Enables cross-engine and multi-node query plan exchange using the official [Substrait](https://substrait.io) binary Protobuf wire format.

## Features

- **Spec-compliant Substrait Protobuf v3 codec:** Encodes and decodes official `SubstraitPlan` (`substrait.Plan`), `PlanRel`, `RelRoot`, `Version` (`0.63.0`), `SimpleExtensionURI`, and `SimpleExtensionDeclaration` (`ExtensionFunction`, `ExtensionType`, `ExtensionTypeVariation`) via [`Qard/protobuf.cr`](https://github.com/Qard/protobuf.cr).
- **Rich relational operator coverage:** Round-trips `ReadRel` (named tables & schemas), `FilterRel`, `ProjectRel`, `AggregateRel`, `JoinRel`, `SortRel`, `FetchRel` (limit/offset), `SetRel`, and scalar/aggregate/window expressions.
- **Extension function & UDF bridging:** Maps QueryFlow scalar/aggregate/window functions and custom UDFs (including dynamic numeric functions and `date_bin`) to Substrait extension anchors.
- **Clean top-level API:** Convert any `QueryFlow::LogicalPlan` or `QueryFlow::LogicalPlanBuilder` to/from Substrait wire bytes or structured `SubstraitPlan` messages via `QueryFlow::Substrait.to_bytes`, `QueryFlow::Substrait.from_bytes`, and `QueryFlow::Substrait.to_plan_message`.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  queryflow-substrait:
    github: queryflow-cr/substrait
    branch: main
```

No external native libraries beyond `queryflow-engine` prerequisites are required.

## Quick Example

```crystal
require "queryflow-substrait"

session = QueryFlow::Session.new
plan = session.sql("SELECT 1 + 2 AS answer")

wire_bytes = QueryFlow::Substrait.to_bytes(plan)
restored = QueryFlow::Substrait.from_bytes(wire_bytes, session)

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
