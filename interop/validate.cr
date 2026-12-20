require "file_utils"
require "../src/querious-substrait"

# Self-contained external validation suite for querious-substrait:
# Bidirectional Substrait Protobuf validation against official Rust `substrait` 0.66 + `prost` 0.14:
#   - Direction 1 (Crystal -> Rust substrait::proto::Plan): serializes 5 diverse
#     Querious logical plans covering ReadRel, FilterRel, ProjectRel, AggregateRel,
#     JoinRel, SortRel, FetchRel, and SetRel -> Rust decodes with official
#     `substrait::proto::Plan::decode` and verifies exact relation trees,
#     schemas, extensions, and node payloads.
#   - Direction 2 (Rust substrait::proto::Plan -> Crystal): Rust builds 4 official
#     Substrait protobuf plans (Filter+Project, Aggregate, Sort+Fetch, Join) ->
#     Crystal deserializes via `Querious::Substrait.from_bytes`, executes via
#     `Querious::Session`, asserts exact query results, and verifies 0 MemoryPool leaks.
#
# Run from shards/querious-substrait:
#   crystal run -Dexecution_context interop/validate.cr

RS_DIR = File.join(__DIR__, "rs")
RS_BIN = File.join(RS_DIR, "target", "release", "substrait_interop_rs")

def run_cmd(cmd : String, args : Array(String), chdir : String? = nil) : {Int32, String, String}
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(cmd, args, output: out_io, error: err_io, chdir: chdir)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

def ensure_rust_helper! : String
  needs_build = !File.exists?(RS_BIN)
  unless needs_build
    bin_mtime = File.info(RS_BIN).modification_time
    [File.join(RS_DIR, "Cargo.toml"), File.join(RS_DIR, "src", "main.rs")].each do |src|
      if File.exists?(src) && File.info(src).modification_time > bin_mtime
        needs_build = true
        break
      end
    end
  end

  if needs_build
    puts "  · Building Rust validator (cargo build --release in #{RS_DIR})..."
    STDOUT.flush
    code, out_s, err_s = run_cmd("cargo", ["build", "--release", "--manifest-path", File.join(RS_DIR, "Cargo.toml")])
    raise "cargo build --release failed (exit=#{code}):\n#{err_s}\n#{out_s}" unless code == 0
  end
  RS_BIN
end

def assert_eq(label : String, actual, expected) : Nil
  unless actual == expected
    raise "Assertion failed for #{label}: got #{actual.inspect}, expected #{expected.inspect}"
  end
end

def collect_rows(batches : Array(Querious::Columnar::RecordBatch)) : {Array(String), Array(Array(String))}
  return {[] of String, [] of Array(String)} if batches.empty?
  names = batches[0].schema.column_names
  rows = [] of Array(String)
  batches.each do |b|
    sel = b.selection
    b.row_count.times do |r|
      phys_r = sel ? sel[r].to_i32 : r
      row = Array(String).new(b.column_count) do |c|
        raw_col = b[c]
        col, idx = if raw_col.is_a?(Querious::Columnar::ConstantArray)
                     {raw_col.value, 0}
                   else
                     {raw_col, phys_r}
                   end
        if col.null?(idx)
          "NULL"
        else
          case col
          when Querious::Columnar::Int64Array    then col[idx].to_s
          when Querious::Columnar::Float64Array  then sprintf("%.2f", col[idx].not_nil!)
          when Querious::Columnar::BooleanArray  then col[idx].to_s
          when Querious::Columnar::Utf8ViewArray then col[idx].to_s
          else                                        raise "Unexpected column array #{col.class}"
          end
        end
      end
      rows << row
    end
  end
  {names, rows}
end

puts "========================================================================"
puts "querious-substrait External Interop Validation vs. Rust substrait 0.66"
puts "========================================================================"

t0 = Time.instant
work_dir = File.tempname("querious_substrait_interop")
Dir.mkdir_p(work_dir)

begin
  rust_bin = ensure_rust_helper!

  pool = Querious::Columnar::MemoryPool.new
  session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))

  sales_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("region", Querious::Columnar::DataType.utf8_view, nullable: true),
    Querious::Columnar::Field.new("amount", Querious::Columnar::DataType.float64, nullable: true),
    Querious::Columnar::Field.new("qty", Querious::Columnar::DataType.int64, nullable: false),
    Querious::Columnar::Field.new("active", Querious::Columnar::DataType.boolean, nullable: false),
  ])
  users_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
    Querious::Columnar::Field.new("name", Querious::Columnar::DataType.utf8_view, nullable: false),
  ])
  orders_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("order_id", Querious::Columnar::DataType.int64, nullable: false),
    Querious::Columnar::Field.new("user_id", Querious::Columnar::DataType.int64, nullable: false),
    Querious::Columnar::Field.new("total", Querious::Columnar::DataType.float64, nullable: false),
  ])

  sales_batch = Querious::Columnar::RecordBatch.new(sales_schema, [
    Querious::Columnar::Utf8ViewArray.from_nullable(["east", "west", "east", "north", nil, "south"], pool: pool),
    Querious::Columnar::Float64Array.from_nullable([15.5, 100.0, 40.0, 25.0, 500.0, 60.0], pool: pool),
    Querious::Columnar::Int64Array.from_values([2_i64, 1_i64, 3_i64, 4_i64, 1_i64, 2_i64], pool: pool),
    Querious::Columnar::BooleanArray.from_values([true, true, true, false, true, true], pool: pool),
  ] of Querious::Columnar::ColumnArray)

  archive_batch = Querious::Columnar::RecordBatch.new(sales_schema, [
    Querious::Columnar::Utf8ViewArray.from_nullable(["east", "west"], pool: pool),
    Querious::Columnar::Float64Array.from_nullable([12.0, 30.0], pool: pool),
    Querious::Columnar::Int64Array.from_values([1_i64, 2_i64], pool: pool),
    Querious::Columnar::BooleanArray.from_values([true, false], pool: pool),
  ] of Querious::Columnar::ColumnArray)

  users_batch = Querious::Columnar::RecordBatch.new(users_schema, [
    Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
    Querious::Columnar::Utf8ViewArray.from_values(["alice", "bob", "carol"], pool: pool),
  ] of Querious::Columnar::ColumnArray)

  orders_batch = Querious::Columnar::RecordBatch.new(orders_schema, [
    Querious::Columnar::Int64Array.from_values([101_i64, 102_i64, 103_i64], pool: pool),
    Querious::Columnar::Int64Array.from_values([1_i64, 1_i64, 2_i64], pool: pool),
    Querious::Columnar::Float64Array.from_values([25.0, 75.0, 50.0], pool: pool),
  ] of Querious::Columnar::ColumnArray)

  sales_tbl = session.register_batches("sales", sales_schema, [sales_batch])
  archive_tbl = session.register_batches("sales_archive", sales_schema, [archive_batch])
  users_tbl = session.register_batches("users", users_schema, [users_batch])
  orders_tbl = session.register_batches("orders", orders_schema, [orders_batch])

  begin
    # ------------------------------------------------------------------
    # Direction 1: Crystal LogicalPlan -> Substrait bytes -> Rust decode
    # ------------------------------------------------------------------
    p_filter_proj = session.sql(<<-SQL).build
      SELECT region, amount * CAST(qty AS FLOAT64) + 5.0 AS total
      FROM sales
      WHERE qty > 1 AND region IS NOT NULL
    SQL
    File.write(File.join(work_dir, "crystal_filter_project.pb"), Querious::Substrait.to_bytes(p_filter_proj))

    p_agg = session.sql(<<-SQL).build
      SELECT
        region,
        SUM(amount) AS sum_amt,
        COUNT(*) AS row_cnt,
        AVG(amount) AS avg_amt
      FROM sales
      WHERE region IS NOT NULL
      GROUP BY region
      HAVING SUM(amount) >= 20.0
      ORDER BY region ASC
    SQL
    File.write(File.join(work_dir, "crystal_aggregate.pb"), Querious::Substrait.to_bytes(p_agg))

    p_sort_fetch = session.sql(<<-SQL).build
      SELECT region, amount, qty
      FROM sales
      ORDER BY amount DESC, qty ASC
      LIMIT 3 OFFSET 1
    SQL
    File.write(File.join(work_dir, "crystal_sort_fetch.pb"), Querious::Substrait.to_bytes(p_sort_fetch))

    p_join = session.sql(<<-SQL).build
      SELECT o.order_id, u.name, o.total
      FROM orders o
      INNER JOIN users u ON o.user_id = u.id
      ORDER BY o.order_id ASC
    SQL
    File.write(File.join(work_dir, "crystal_join.pb"), Querious::Substrait.to_bytes(p_join))

    p_union = session.sql(<<-SQL).build
      SELECT region, amount FROM sales
      UNION ALL
      SELECT region, amount FROM sales_archive
    SQL
    File.write(File.join(work_dir, "crystal_set_union.pb"), Querious::Substrait.to_bytes(p_union))

    code, out_s, err_s = run_cmd(rust_bin, ["verify-crystal", work_dir])
    raise "Rust verify-crystal failed (exit=#{code}):\n#{err_s}\n#{out_s}" unless code == 0
    puts "  · Direction 1 (Crystal -> Rust substrait): #{out_s.strip}"

    # ------------------------------------------------------------------
    # Direction 2: Rust official substrait::proto::Plan -> Crystal exec
    # ------------------------------------------------------------------
    code, out_s, err_s = run_cmd(rust_bin, ["emit-rust", work_dir])
    raise "Rust emit-rust failed (exit=#{code}):\n#{err_s}\n#{out_s}" unless code == 0
    puts "  · Direction 2 (Rust substrait emit): #{out_s.strip}"

    # 2a. Read + Filter + Project + Sort
    fp_bytes = File.read(File.join(work_dir, "rust_read_filter_project.pb")).to_slice
    fp_plan = Querious::Substrait.from_bytes(fp_bytes, session)
    fp_batches = session.collect(fp_plan)
    begin
      names, rows = collect_rows(fp_batches)
      assert_eq("rust_read_filter_project.names", names, ["region", "doubled_amount", "qty"])
      assert_eq("rust_read_filter_project.rows", rows, [
        ["south", "120.00", "2"],
        ["east", "80.00", "3"],
        ["north", "50.00", "4"],
      ])
    ensure
      fp_batches.each(&.release)
    end

    # 2b. Read + Filter + Aggregate + Sort
    agg_bytes = File.read(File.join(work_dir, "rust_read_aggregate.pb")).to_slice
    agg_plan = Querious::Substrait.from_bytes(agg_bytes, session)
    agg_batches = session.collect(agg_plan)
    begin
      names, rows = collect_rows(agg_batches)
      assert_eq("rust_read_aggregate.names", names, ["region", "total_amount", "row_cnt"])
      assert_eq("rust_read_aggregate.rows", rows, [
        ["east", "55.50", "2"],
        ["north", "25.00", "1"],
        ["south", "60.00", "1"],
        ["west", "100.00", "1"],
      ])
    ensure
      agg_batches.each(&.release)
    end

    # 2c. Read + Sort + Fetch (offset=1, count=3)
    sf_bytes = File.read(File.join(work_dir, "rust_read_sort_fetch.pb")).to_slice
    sf_plan = Querious::Substrait.from_bytes(sf_bytes, session)
    sf_batches = session.collect(sf_plan)
    begin
      names, rows = collect_rows(sf_batches)
      assert_eq("rust_read_sort_fetch.names", names, ["region", "amount", "qty"])
      assert_eq("rust_read_sort_fetch.rows", rows, [
        ["west", "100.00", "1"],
        ["south", "60.00", "2"],
        ["east", "40.00", "3"],
      ])
    ensure
      sf_batches.each(&.release)
    end

    # 2d. Join + Project + Sort
    join_bytes = File.read(File.join(work_dir, "rust_join.pb")).to_slice
    join_plan = Querious::Substrait.from_bytes(join_bytes, session)
    join_batches = session.collect(join_plan)
    begin
      names, rows = collect_rows(join_batches)
      assert_eq("rust_join.names", names, ["order_id", "name", "total"])
      assert_eq("rust_join.rows", rows, [
        ["101", "alice", "25.00"],
        ["102", "alice", "75.00"],
        ["103", "bob", "50.00"],
      ])
    ensure
      join_batches.each(&.release)
    end
    puts "  · Direction 2 (Rust substrait -> Crystal exec): all 4 plans executed with exact results"
  ensure
    sales_tbl.release
    archive_tbl.release
    users_tbl.release
    orders_tbl.release
    pool.trim_cache
  end

  assert_eq("MemoryPool.used_bytes (0 leaks)", pool.used_bytes, 0_i64)
  assert_eq("MemoryPool.live_allocations (0 leaks)", pool.live_allocations, 0_i64)
  puts "  · MemoryPool leak check: 0 bytes / 0 live allocations leaked"

  elapsed_ms = (Time.instant - t0).total_milliseconds.round(1)
  puts "=> PASS querious-substrait (5 Crystal->Rust + 4 Rust->Crystal executed plans, 0 leaks, #{elapsed_ms}ms)"
rescue ex
  puts "=> FAIL querious-substrait: #{ex.class}: #{ex.message}"
  exit 1
ensure
  FileUtils.rm_rf(work_dir)
end
