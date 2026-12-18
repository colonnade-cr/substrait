require "json"
require "../src/querious-substrait"

module BenchHarness
  record Result,
    name : String,
    iterations : Int32,
    min_ms : Float64,
    median_ms : Float64,
    p95_ms : Float64,
    ops_per_sec : Float64,
    items_per_sec : Float64,
    unit : String

  def self.run(
    name : String,
    items_per_iter : Int64,
    unit : String,
    warmup : Int32 = 2,
    iterations : Int32 = 15,
    reps : Int32 = 1,
    &block : -> Int64
  ) : Result
    sink = 0_i64
    warmup.times do
      reps.times { sink &+= yield }
    end

    samples = Array(Float64).new(iterations)
    iterations.times do
      t0 = Time.instant
      reps.times { sink &+= yield }
      elapsed_ms = (Time.instant - t0).total_milliseconds / reps.to_f64
      samples << elapsed_ms
    end

    raise "unreachable" if sink == Int64::MIN

    sorted = samples.sort
    n = sorted.size
    min_ms = sorted.first
    median_ms = n.odd? ? sorted[n // 2] : (sorted[n // 2 - 1] + sorted[n // 2]) / 2.0
    p95_idx = Math.min(n - 1, ((0.95 * n).ceil.to_i - 1).clamp(0, n - 1))
    p95_ms = sorted[p95_idx]
    ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
    items_per_sec = items_per_iter.to_f64 * ops_per_sec

    Result.new(name, iterations, min_ms, median_ms, p95_ms, ops_per_sec, items_per_sec, unit)
  end

  private def self.round_ms(v : Float64) : Float64
    v < 0.1 ? v.round(6) : v.round(4)
  end

  def self.emit(shard : String, results : Array(Result), json_mode : Bool) : Nil
    if json_mode
      JSON.build(STDOUT) do |json|
        json.object do
          json.field "shard", shard
          json.field "benchmarks" do
            json.array do
              results.each do |r|
                json.object do
                  json.field "name", r.name
                  json.field "iterations", r.iterations
                  json.field "min_ms", round_ms(r.min_ms)
                  json.field "median_ms", round_ms(r.median_ms)
                  json.field "p95_ms", round_ms(r.p95_ms)
                  json.field "ops_per_sec", r.ops_per_sec.round(2)
                  json.field "items_per_sec", r.items_per_sec.round(2)
                  json.field "unit", r.unit
                end
              end
            end
          end
        end
      end
      STDOUT.puts
    else
      puts "=== #{shard} ==="
      printf "%-30s %5s %10s %10s %10s %12s %16s\n",
        "Benchmark", "Iters", "Min (ms)", "Med (ms)", "P95 (ms)", "Ops/s", "Throughput"
      puts "-" * 99
      results.each do |r|
        printf "%-30s %5d %10.4f %10.4f %10.4f %12.1f %12.1f %s\n",
          r.name, r.iterations, r.min_ms, r.median_ms, r.p95_ms, r.ops_per_sec, r.items_per_sec, r.unit
      end
    end
  end
end

alias C = Querious::Columnar

json_mode = ARGV.includes?("--json")
results = [] of BenchHarness::Result
pool = C::MemoryPool.new

begin
  session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
  schema = C::Schema.new([
    C::Field.new("ts", C::DataType.timestamp(C::TimeUnit::Nanosecond, "UTC"), nullable: false),
    C::Field.new("service", C::DataType.utf8_view, nullable: true),
    C::Field.new("region", C::DataType.utf8_view, nullable: true),
    C::Field.new("duration_ms", C::DataType.float64, nullable: true),
    C::Field.new("status_code", C::DataType.int64, nullable: false),
    C::Field.new("is_error", C::DataType.boolean, nullable: false),
  ])

  sample_batch = C::RecordBatch.new(schema, [
    C::Int64Array.from_values([1_700_000_000_000_000_000_i64], pool: pool, data_type: schema[0].data_type).as(C::ColumnArray),
    C::Utf8ViewArray.from_nullable(["api-gateway"], pool: pool).as(C::ColumnArray),
    C::Utf8ViewArray.from_nullable(["us-east-1"], pool: pool).as(C::ColumnArray),
    C::Float64Array.from_nullable([42.5], pool: pool).as(C::ColumnArray),
    C::Int64Array.from_values([200_i64], pool: pool).as(C::ColumnArray),
    C::BooleanArray.from_values([false], pool: pool).as(C::ColumnArray),
  ])
  tbl = session.register_batches("spans", schema, [sample_batch])

  begin
    # Multi-operator LogicalPlan: TableScan -> Filter -> Aggregate -> Project -> Sort -> Limit
    sql = <<-SQL
      SELECT
        region,
        service,
        COUNT(*) AS span_cnt,
        AVG(duration_ms) AS avg_dur,
        MAX(duration_ms) AS max_dur,
        SUM(duration_ms) AS total_dur
      FROM spans
      WHERE service IS NOT NULL
        AND region IS NOT NULL
        AND duration_ms > 10.0
        AND (status_code >= 200 OR is_error = true)
      GROUP BY region, service
      HAVING COUNT(*) > 5
      ORDER BY total_dur DESC, service ASC
      LIMIT 100 OFFSET 10
    SQL

    plan = session.sql(sql).build
    serialized = Querious::Substrait.to_bytes(plan)

    results << BenchHarness.run("substrait_serialize_plan", 1_i64, "plans/s", warmup: 2, iterations: 15, reps: 200) do
      bytes = Querious::Substrait.to_bytes(plan)
      bytes.size.to_i64
    end

    results << BenchHarness.run("substrait_deserialize_plan", 1_i64, "plans/s", warmup: 2, iterations: 15, reps: 200) do
      decoded = Querious::Substrait.from_bytes(serialized, session)
      decoded.schema.size.to_i64
    end
  ensure
    tbl.release
  end

  if pool.used_bytes != 0_i64 || pool.live_allocations != 0_i64
    raise "Memory leak detected in querious-substrait benchmark: used_bytes=#{pool.used_bytes}, live_allocations=#{pool.live_allocations}"
  end
ensure
  pool.trim_cache
end

BenchHarness.emit("querious-substrait", results, json_mode)
