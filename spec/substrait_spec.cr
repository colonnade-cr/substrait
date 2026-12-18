require "./spec_helper"

private def collect_rows_as_strings(batches : Array(Querious::Columnar::RecordBatch)) : {Array(String), Array(Querious::Columnar::DataType), Array(Array(String))}
  return {[] of String, [] of Querious::Columnar::DataType, [] of Array(String)} if batches.empty?
  schema = batches[0].schema
  col_names = schema.column_names
  col_types = schema.fields.map(&.data_type)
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
          when Querious::Columnar::Int8Array     then col[idx].to_s
          when Querious::Columnar::Int16Array    then col[idx].to_s
          when Querious::Columnar::Int32Array    then col[idx].to_s
          when Querious::Columnar::Int64Array    then col[idx].to_s
          when Querious::Columnar::UInt8Array    then col[idx].to_s
          when Querious::Columnar::UInt16Array   then col[idx].to_s
          when Querious::Columnar::UInt32Array   then col[idx].to_s
          when Querious::Columnar::UInt64Array   then col[idx].to_s
          when Querious::Columnar::Float32Array  then sprintf("%.6f", col[idx].not_nil!)
          when Querious::Columnar::Float64Array  then sprintf("%.6f", col[idx].not_nil!)
          when Querious::Columnar::BooleanArray  then col[idx].to_s
          when Querious::Columnar::Utf8ViewArray then col[idx].to_s
          else                                        raise "Unexpected column array class #{col.class}"
          end
        end
      end
      rows << row
    end
  end

  {col_names, col_types, rows}
end

private def assert_plans_execute_identically(
  session : Querious::Session,
  original_plan : Querious::LogicalPlan,
  roundtripped_plan : Querious::LogicalPlan,
) : Nil
  orig_batches = session.collect(original_plan)
  rt_batches = session.collect(roundtripped_plan)
  begin
    orig_data = collect_rows_as_strings(orig_batches)
    rt_data = collect_rows_as_strings(rt_batches)
    rt_data[0].should eq(orig_data[0])
    rt_data[1].should eq(orig_data[1])
    rt_data[2].should eq(orig_data[2])
  ensure
    orig_batches.each(&.release)
    rt_batches.each(&.release)
  end
end

describe "Querious Substrait Protobuf Plan Serialization & Deserialization" do
  sales_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("ts", Querious::Columnar::DataType.timestamp, nullable: false),
    Querious::Columnar::Field.new("region", Querious::Columnar::DataType.utf8_view, nullable: true),
    Querious::Columnar::Field.new("amount", Querious::Columnar::DataType.float64, nullable: true),
    Querious::Columnar::Field.new("qty", Querious::Columnar::DataType.int64, nullable: false),
    Querious::Columnar::Field.new("active", Querious::Columnar::DataType.boolean, nullable: false),
  ])

  it "round-trips Filter + Projection + Sort + Limit SQL plans with identical execution results" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      batch = Querious::Columnar::RecordBatch.new(sales_schema, [
        Querious::Columnar::Int64Array.from_values([10_i64, 20_i64, 30_i64, 40_i64, 50_i64, 60_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["east", "west", "east", "north", nil, "south"], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([15.5, 100.0, 40.0, 25.0, 500.0, 60.0], pool: pool),
        Querious::Columnar::Int64Array.from_values([2_i64, 1_i64, 3_i64, 4_i64, 1_i64, 2_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true, true, true, false, true, true], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        sql = <<-SQL
          SELECT
            region,
            amount * CAST(qty AS FLOAT64) + 5.0 AS adjusted_total,
            qty - 1 AS extra_qty,
            CASE WHEN amount >= 40.0 THEN 'large' ELSE 'small' END AS bucket
          FROM sales
          WHERE region IS NOT NULL
            AND amount IS NOT NULL
            AND qty > 1
            AND (active = true OR amount > 20.0)
            AND NOT (region = 'south' AND qty < 2)
          ORDER BY adjusted_total DESC, region ASC
          LIMIT 3 OFFSET 1
        SQL

        original = session.sql(sql).build
        bytes = Querious::Substrait.to_bytes(original)
        bytes.empty?.should be_false

        decoded = Querious::Substrait.from_bytes(bytes, session)
        assert_plans_execute_identically(session, original, decoded)

        # Also verify round-tripping an optimized plan (with TableScan projection pushdown mask)
        optimized = session.optimize(original)
        opt_bytes = Querious::Substrait.to_bytes(optimized)
        opt_decoded = Querious::Substrait.from_bytes(opt_bytes, session)
        assert_plans_execute_identically(session, original, opt_decoded)

        # Verify output values explicitly
        out = session.collect(decoded)
        begin
          out.size.should eq(1)
          b = out[0]
          b.schema.column_names.should eq(["region", "adjusted_total", "extra_qty", "bucket"])
          # Qualifying rows sorted by adjusted_total DESC:
          #   1. east (40*3+5 = 125.0), south (60*2+5 = 125.0) -> tie-break region ASC: east, south
          #   3. north (25*4+5 = 105.0)
          #   4. east (15.5*2+5 = 36.0)
          # With OFFSET 1 LIMIT 3: south (125.0), north (105.0), east (36.0)
          b["region"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["south", "north", "east"])
          b["adjusted_total"].as(Querious::Columnar::Float64Array).to_a.should eq([125.0, 105.0, 36.0])
          b["extra_qty"].as(Querious::Columnar::Int64Array).to_a.should eq([1_i64, 3_i64, 1_i64])
          b["bucket"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["large", "small", "small"])
        ensure
          out.each(&.release)
        end
      ensure
        tbl.release
      end
    end
  end

  it "round-trips GROUP BY with SUM, COUNT, AVG, MIN, MAX, FIRST, LAST aggregations" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      batch = Querious::Columnar::RecordBatch.new(sales_schema, [
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["east", "west", "east", "north", "east"], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([10.0, 100.0, 40.0, 20.0, nil], pool: pool),
        Querious::Columnar::Int64Array.from_values([2_i64, 1_i64, 3_i64, 1_i64, 5_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true, true, true, true, false], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        sql = <<-SQL
          SELECT
            region,
            SUM(amount) AS total_amount,
            COUNT(*) AS row_cnt,
            COUNT(amount) AS non_null_amt_cnt,
            AVG(amount) AS avg_amount,
            MIN(amount) AS min_amount,
            MAX(amount) AS max_amount,
            FIRST(qty) AS first_qty,
            LAST(qty) AS last_qty
          FROM sales
          GROUP BY region
          HAVING SUM(amount) >= 20.0
          ORDER BY region ASC
        SQL

        original = session.sql(sql).build
        bytes = Querious::Substrait.to_bytes(original)
        decoded = Querious::Substrait.from_bytes(bytes, session)

        assert_plans_execute_identically(session, original, decoded)

        out = session.collect(decoded)
        begin
          b = out[0]
          b["region"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["east", "north", "west"])
          b["total_amount"].as(Querious::Columnar::Float64Array).to_a.should eq([50.0, 20.0, 100.0])
          b["row_cnt"].as(Querious::Columnar::Int64Array).to_a.should eq([3_i64, 1_i64, 1_i64])
          b["non_null_amt_cnt"].as(Querious::Columnar::Int64Array).to_a.should eq([2_i64, 1_i64, 1_i64])
          b["avg_amount"].as(Querious::Columnar::Float64Array).to_a.should eq([25.0, 20.0, 100.0])
          b["min_amount"].as(Querious::Columnar::Float64Array).to_a.should eq([10.0, 20.0, 100.0])
          b["max_amount"].as(Querious::Columnar::Float64Array).to_a.should eq([40.0, 20.0, 100.0])
          b["first_qty"].as(Querious::Columnar::Int64Array).to_a.should eq([2_i64, 1_i64, 1_i64])
          b["last_qty"].as(Querious::Columnar::Int64Array).to_a.should eq([5_i64, 1_i64, 1_i64])
        ensure
          out.each(&.release)
        end
      ensure
        tbl.release
      end
    end
  end

  it "round-trips INNER JOIN, LEFT JOIN, and Semi/Anti/Full/Right joins across schemas" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      session.register_schema("analytics")

      users_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
        Querious::Columnar::Field.new("name", Querious::Columnar::DataType.utf8_view, nullable: false),
      ])
      orders_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("order_id", Querious::Columnar::DataType.int64, nullable: false),
        Querious::Columnar::Field.new("user_id", Querious::Columnar::DataType.int64, nullable: false),
        Querious::Columnar::Field.new("total", Querious::Columnar::DataType.float64, nullable: false),
      ])
      payments_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("order_id", Querious::Columnar::DataType.int64, nullable: false),
        Querious::Columnar::Field.new("paid", Querious::Columnar::DataType.boolean, nullable: false),
      ])

      u_batch = Querious::Columnar::RecordBatch.new(users_schema, [
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
        Querious::Columnar::Utf8ViewArray.from_values(["alice", "bob", "carol"], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      o_batch = Querious::Columnar::RecordBatch.new(orders_schema, [
        Querious::Columnar::Int64Array.from_values([101_i64, 102_i64, 103_i64], pool: pool),
        Querious::Columnar::Int64Array.from_values([1_i64, 1_i64, 2_i64], pool: pool),
        Querious::Columnar::Float64Array.from_values([25.0, 75.0, 50.0], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      p_batch = Querious::Columnar::RecordBatch.new(payments_schema, [
        Querious::Columnar::Int64Array.from_values([101_i64, 103_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true, false], pool: pool),
      ] of Querious::Columnar::ColumnArray)

      u_tbl = session.register_batches("analytics.users", users_schema, [u_batch])
      o_tbl = session.register_batches("analytics.orders", orders_schema, [o_batch])
      p_tbl = session.register_batches("analytics.payments", payments_schema, [p_batch])

      begin
        # Chained INNER JOIN + LEFT JOIN via SQL
        sql = <<-SQL
          SELECT o.order_id, u.name, o.total, p.paid
          FROM analytics.orders o
          INNER JOIN analytics.users u ON o.user_id = u.id
          LEFT JOIN analytics.payments p ON o.order_id = p.order_id
          ORDER BY order_id ASC
        SQL

        original = session.sql(sql).build
        bytes = Querious::Substrait.to_bytes(original)
        decoded = Querious::Substrait.from_bytes(bytes, session)

        assert_plans_execute_identically(session, original, decoded)

        out = session.collect(decoded)
        begin
          b = out[0]
          b["order_id"].as(Querious::Columnar::Int64Array).to_a.should eq([101_i64, 102_i64, 103_i64])
          b["name"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["alice", "alice", "bob"])
          b["total"].as(Querious::Columnar::Float64Array).to_a.should eq([25.0, 75.0, 50.0])
          b["paid"].as(Querious::Columnar::BooleanArray).to_a.should eq([true, nil, false])
        ensure
          out.each(&.release)
        end

        # Verify Right, Full, LeftSemi, LeftAnti joins round-trip cleanly via DataFrame builder
        [Querious::JoinType::Right, Querious::JoinType::Full, Querious::JoinType::LeftSemi, Querious::JoinType::LeftAnti].each do |jt|
          j_plan = Querious::Plan::Sort.new(
            Querious::Plan::Join.new(
              session.table("analytics.users").build,
              session.table("analytics.orders").build,
              [{"id", "user_id"}],
              jt
            ),
            [Querious::SortExpr.new(Querious.col("id"), asc: true, nulls_first: false)]
          )
          j_bytes = Querious::Substrait.to_bytes(j_plan)
          j_decoded = Querious::Substrait.from_bytes(j_bytes, session)
          assert_plans_execute_identically(session, j_plan, j_decoded)
        end
      ensure
        u_tbl.release
        o_tbl.release
        p_tbl.release
      end
    end
  end

  it "emits compliant Substrait metadata (Version, SimpleExtensionDeclaration, NamedTable, RelRoot)" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      batch = Querious::Columnar::RecordBatch.new(sales_schema, [
        Querious::Columnar::Int64Array.from_values([1_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["east"], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([10.0], pool: pool),
        Querious::Columnar::Int64Array.from_values([2_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        sql = <<-SQL
          SELECT region, SUM(amount + 1.0) AS s
          FROM sales
          WHERE qty > 0
          GROUP BY region
        SQL

        plan = session.sql(sql).build
        msg = Querious::Substrait.to_plan_message(plan)
        wire = msg.to_protobuf
        reparsed = Querious::Substrait::SubstraitPlan.from_protobuf(wire)

        # Version metadata
        reparsed.version.major_number.should eq(Querious::Substrait::SPEC_MAJOR)
        reparsed.version.minor_number.should eq(Querious::Substrait::SPEC_MINOR)
        reparsed.version.patch_number.should eq(Querious::Substrait::SPEC_PATCH)
        reparsed.version.producer.should eq(Querious::Substrait::PRODUCER)

        # Standard Substrait extension function declarations
        fns = reparsed.function_names
        fns.should contain("gt")
        fns.should contain("add")
        fns.should contain("sum")

        # Extension URIs reference official Substrait YAML files
        uris = reparsed.extension_uris.map(&.uri)
        uris.should contain(Querious::Substrait::URI_COMPARISON)
        uris.should contain(Querious::Substrait::URI_ARITHMETIC)
        uris.should contain(Querious::Substrait::URI_AGG_ARITHMETIC)

        # Root names and relation structure
        reparsed.relations.size.should eq(1)
        root = reparsed.relations[0].root.not_nil!
        root.names.should eq(["region", "s"])
        root.input.should be_a(Querious::Substrait::ProjectRel)
      ensure
        tbl.release
      end
    end
  end

  it "round-trips all core primitive DataTypes and literal edge values (0, false, empty string, negatives, NULL)" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))

      all_types_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("c_bool", Querious::Columnar::DataType.boolean, nullable: false),
        Querious::Columnar::Field.new("c_i8", Querious::Columnar::DataType.int8, nullable: true),
        Querious::Columnar::Field.new("c_i16", Querious::Columnar::DataType.int16, nullable: true),
        Querious::Columnar::Field.new("c_i32", Querious::Columnar::DataType.int32, nullable: true),
        Querious::Columnar::Field.new("c_i64", Querious::Columnar::DataType.int64, nullable: false),
        Querious::Columnar::Field.new("c_u8", Querious::Columnar::DataType.uint8, nullable: true),
        Querious::Columnar::Field.new("c_u16", Querious::Columnar::DataType.uint16, nullable: true),
        Querious::Columnar::Field.new("c_u32", Querious::Columnar::DataType.uint32, nullable: true),
        Querious::Columnar::Field.new("c_u64", Querious::Columnar::DataType.uint64, nullable: true),
        Querious::Columnar::Field.new("c_f32", Querious::Columnar::DataType.float32, nullable: true),
        Querious::Columnar::Field.new("c_f64", Querious::Columnar::DataType.float64, nullable: true),
        Querious::Columnar::Field.new("c_str", Querious::Columnar::DataType.utf8_view, nullable: true),
        Querious::Columnar::Field.new("c_bin", Querious::Columnar::DataType.binary_view, nullable: true),
        Querious::Columnar::Field.new("c_date", Querious::Columnar::DataType.date32, nullable: true),
        Querious::Columnar::Field.new("c_ts_ns", Querious::Columnar::DataType.timestamp(Querious::Columnar::TimeUnit::Nanosecond), nullable: false),
        Querious::Columnar::Field.new("c_ts_us_utc", Querious::Columnar::DataType.timestamp(Querious::Columnar::TimeUnit::Microsecond, "UTC"), nullable: true),
        Querious::Columnar::Field.new("c_ts_ms_tz", Querious::Columnar::DataType.timestamp(Querious::Columnar::TimeUnit::Millisecond, "America/New_York"), nullable: true),
        Querious::Columnar::Field.new("c_null", Querious::Columnar::DataType.null, nullable: true),
      ])

      empty_plan = Querious::Plan::EmptyRelation.new(all_types_schema)
      empty_bytes = Querious::Substrait.to_bytes(empty_plan)
      decoded_empty = Querious::Substrait.from_bytes(empty_bytes, session)
      decoded_empty.schema.should eq(all_types_schema)

      # Verify proto3 oneof default literal edge values: 0, -42, 0.0, false, "", NULL
      edge_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("i", Querious::Columnar::DataType.int64, nullable: true),
        Querious::Columnar::Field.new("f", Querious::Columnar::DataType.float64, nullable: true),
        Querious::Columnar::Field.new("b", Querious::Columnar::DataType.boolean, nullable: false),
        Querious::Columnar::Field.new("s", Querious::Columnar::DataType.utf8_view, nullable: true),
      ])
      edge_batch = Querious::Columnar::RecordBatch.new(edge_schema, [
        Querious::Columnar::Int64Array.from_nullable([0_i64, -42_i64, 10_i64], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([0.0, -3.5, 2.5], pool: pool),
        Querious::Columnar::BooleanArray.from_values([false, true, false], pool: pool),
        Querious::Columnar::Utf8ViewArray.from_nullable(["", "hello", "world"], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      edge_tbl = session.register_batches("edges", edge_schema, [edge_batch])

      begin
        edge_plan = session.table("edges")
          .filter(
            Querious.col("i").eq(0_i64)
              .and(Querious.col("f").eq(0.0))
              .and(Querious.col("b").eq(false))
              .and(Querious.col("s").eq(""))
              .or(Querious.col("i").eq(-42_i64))
          )
          .project([
            Querious.col("i"),
            Querious.lit(0_i64).alias("zero_i"),
            Querious.lit(0.0).alias("zero_f"),
            Querious.lit(false).alias("false_b"),
            Querious.lit("").alias("empty_s"),
            Querious.lit(Querious::ScalarValue.null(Querious::Columnar::DataType.int64)).alias("null_i"),
          ])
          .build

        edge_bytes = Querious::Substrait.to_bytes(edge_plan)
        edge_decoded = Querious::Substrait.from_bytes(edge_bytes, session)
        assert_plans_execute_identically(session, edge_plan, edge_decoded)

        # Verify FetchRel edge cases: LIMIT 0 and OFFSET without LIMIT (count = -1)
        limit_zero = Querious::Plan::Limit.new(session.table("edges").build, skip: 0_i64, fetch: 0_i64)
        lz_decoded = Querious::Substrait.from_bytes(Querious::Substrait.to_bytes(limit_zero), session)
        assert_plans_execute_identically(session, limit_zero, lz_decoded)

        offset_only = Querious::Plan::Limit.new(session.table("edges").build, skip: 1_i64, fetch: nil)
        oo_decoded = Querious::Substrait.from_bytes(Querious::Substrait.to_bytes(offset_only), session)
        assert_plans_execute_identically(session, offset_only, oo_decoded)

        # Verify ScalarUdfExpr & non-strict CastExpr round-trip
        session.register_udf("double_i64", returns: Querious::Columnar::DataType.int64) do |args, mem_pool|
          Querious::Columnar::Kernels.mul_scalar(args[0].as(Querious::Columnar::Int64Array), 2_i64, mem_pool)
        end
        udf_plan = session.sql("SELECT double_i64(i) AS doubled, CAST(f AS INT64) AS f_int FROM edges ORDER BY doubled ASC").build
        udf_bytes = Querious::Substrait.to_bytes(udf_plan)
        udf_decoded = Querious::Substrait.from_bytes(udf_bytes, session)
        assert_plans_execute_identically(session, udf_plan, udf_decoded)
      ensure
        edge_tbl.release
      end
    end
  end

  it "round-trips and mutates Plan.advanced_extensions enhancement (SeqlExtension) and optimizations" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      batch = Querious::Columnar::RecordBatch.new(sales_schema, [
        Querious::Columnar::Int64Array.from_values([10_i64, 20_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["east", "west"], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([15.0, 25.0], pool: pool),
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true, false], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        plan = session.sql("SELECT region, qty FROM sales WHERE active = true").build
        msg = Querious::Substrait.to_plan_message(plan)
        msg.enhancement_type_url.should be_nil
        msg.enhancement_value.should be_nil

        seql_payload = Bytes[0x0a, 0x05, 0x74, 0x61, 0x62, 0x6c, 0x65, 0x12, 0x05, 0x73, 0x70, 0x61, 0x6e, 0x73]
        opt_payload = Bytes[0x01, 0x02, 0x03]
        msg.enhancement_type_url = "type.googleapis.com/seql_extension.SeqlExtension"
        msg.enhancement_value = seql_payload
        msg.optimizations = [Querious::Substrait::ProtoAny.new("type.googleapis.com/test.Hint", opt_payload)]

        wire = msg.to_protobuf
        reparsed = Querious::Substrait::SubstraitPlan.from_protobuf(wire)
        reparsed.enhancement_type_url.should eq("type.googleapis.com/seql_extension.SeqlExtension")
        reparsed.enhancement_value.should eq(seql_payload)
        reparsed.optimizations.size.should eq(1)
        reparsed.optimizations[0].type_url.should eq("type.googleapis.com/test.Hint")
        reparsed.optimizations[0].value.should eq(opt_payload)

        # Mutate enhancement payload in place and re-encode (mirrors set_plan_scope / set_plan_mode)
        updated_payload = Bytes[0x0a, 0x05, 0x74, 0x61, 0x62, 0x6c, 0x65, 0x48, 0x01]
        reparsed.enhancement_value = updated_payload
        mutated_wire = reparsed.to_protobuf

        final_msg = Querious::Substrait::SubstraitPlan.from_protobuf(mutated_wire)
        final_msg.enhancement_type_url.should eq("type.googleapis.com/seql_extension.SeqlExtension")
        final_msg.enhancement_value.should eq(updated_payload)

        # Plan itself still decodes and executes identically
        decoded = Querious::Substrait.from_bytes(mutated_wire, session)
        assert_plans_execute_identically(session, plan, decoded)
      ensure
        tbl.release
      end
    end
  end

  it "decodes DataFusion 54 compound function names, string/pattern functions, SingularOrList, and session UDFs" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      spans_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("ts", Querious::Columnar::DataType.timestamp, nullable: false),
        Querious::Columnar::Field.new("service", Querious::Columnar::DataType.utf8_view, nullable: true),
        Querious::Columnar::Field.new("op", Querious::Columnar::DataType.utf8_view, nullable: true),
        Querious::Columnar::Field.new("duration_ns", Querious::Columnar::DataType.int64, nullable: false),
        Querious::Columnar::Field.new("fallback_svc", Querious::Columnar::DataType.utf8_view, nullable: false),
      ])
      batch = Querious::Columnar::RecordBatch.new(spans_schema, [
        Querious::Columnar::Int64Array.from_values([100_i64, 200_i64, 300_i64, 400_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["api-gateway", "auth-service", nil, "api-billing"], pool: pool),
        Querious::Columnar::Utf8ViewArray.from_nullable(["GET /users", "POST /login", "GET /health", "GET /invoices"], pool: pool),
        Querious::Columnar::Int64Array.from_values([50_i64, 150_i64, 250_i64, 350_i64], pool: pool),
        Querious::Columnar::Utf8ViewArray.from_values(["unknown", "unknown", "fallback-svc", "unknown"], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("spans", spans_schema, [batch])

      session.register_udf("overflow_get_str", returns: Querious::Columnar::DataType.utf8_view) do |args, mem_pool|
        col = args[0].as(Querious::Columnar::Utf8ViewArray)
        key_raw = args[1]
        key_arr = key_raw.is_a?(Querious::Columnar::ConstantArray) ? key_raw.value.as(Querious::Columnar::Utf8ViewArray) : key_raw.as(Querious::Columnar::Utf8ViewArray)
        key = key_arr[0].not_nil!
        out_vals = Array(String?).new(col.length) { |i| col.null?(i) ? nil : "#{key}=#{col[i]}" }
        Querious::Columnar::Utf8ViewArray.from_nullable(out_vals, pool: mem_pool)
      end

      begin
        # Build a DataFusion 54 style plan with `:type_sig` suffixes on every function name
        exts = [
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 1_u32, "and:bool"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 2_u32, "is_not_null:any"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 3_u32, "gt:i64_i64"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 4_u32, "ilike:str_str"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 5_u32, "starts_with:str_str"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 6_u32, "upper:str"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 7_u32, "overflow_get_str:str_str"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 8_u32, "coalesce:str_str"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 9_u32, "regexp_like:str_str"),
        ]

        base_ns = Querious::Substrait::NamedStruct.new(
          ["ts", "service", "op", "duration_ns", "fallback_svc"],
          [
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::PrecisionTimestamp, precision: 9),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::String),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::String),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::I64),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::String),
          ]
        )

        # 3-part DataFusion table name ["sequins", "main", "spans"] resolves via fallback to "spans"
        read_rel = Querious::Substrait::ReadRel.new(base_schema: base_ns, named_table: ["sequins", "main", "spans"])

        # Variadic 3-arg and:bool(is_not_null(service), gt(duration_ns, 40), ilike(op, "get %"))
        cond = Querious::Substrait::ScalarFunctionExpression.new(1_u32, [
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::ScalarFunctionExpression.new(2_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(1)),
            ])
          ),
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::ScalarFunctionExpression.new(3_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(3)),
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::I64, 40_i64)),
            ])
          ),
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::ScalarFunctionExpression.new(4_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(2)),
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::String, "get %")),
            ])
          ),
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::ScalarFunctionExpression.new(5_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(1)),
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::String, "api-")),
            ])
          ),
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::ScalarFunctionExpression.new(9_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(2)),
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::String, "^GET /(users|invoices)$")),
            ])
          ),
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::SingularOrListExpression.new(
              Querious::Substrait::FieldReferenceExpression.new(3),
              [
                Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::I64, 50_i64).as(Querious::Substrait::Expression),
                Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::I64, 350_i64).as(Querious::Substrait::Expression),
              ]
            )
          ),
        ])
        filter_rel = Querious::Substrait::FilterRel.new(read_rel, cond)

        # DataFusion ProjectRel appends expressions after 5 input cols -> indices 5, 6, 7
        proj_rel = Querious::Substrait::ProjectRel.new(
          filter_rel,
          [
            Querious::Substrait::ScalarFunctionExpression.new(6_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(1)),
            ]).as(Querious::Substrait::Expression),
            Querious::Substrait::ScalarFunctionExpression.new(7_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(1)),
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::String, "env")),
            ]).as(Querious::Substrait::Expression),
            Querious::Substrait::ScalarFunctionExpression.new(8_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(1)),
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(4)),
            ]).as(Querious::Substrait::Expression),
          ],
          Querious::Substrait::RelCommon.emit([5, 6, 7])
        )

        root = Querious::Substrait::RelRoot.new(proj_rel, ["svc_upper", "attr_val", "svc_non_null"])
        plan_msg = Querious::Substrait::SubstraitPlan.new(
          extensions: exts,
          relations: [Querious::Substrait::PlanRel.new(root: root)]
        )

        wire = plan_msg.to_protobuf
        decoded = Querious::Substrait.from_bytes(wire, session)
        out = session.collect(decoded)
        begin
          out.size.should eq(1)
          b = out[0]
          b.schema.column_names.should eq(["svc_upper", "attr_val", "svc_non_null"])
          b["svc_upper"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["API-GATEWAY", "API-BILLING"])
          b["attr_val"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["env=api-gateway", "env=api-billing"])
          b["svc_non_null"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["api-gateway", "api-billing"])
        ensure
          out.each(&.release)
        end
      ensure
        tbl.release
      end
    end
  end

  it "decodes PrecisionTimestamp literals, Type::PrecisionTimestamp (33/34 and 37/38), ReadRel best_effort_filter, and FetchRel exprs" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      events_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("ts", Querious::Columnar::DataType.timestamp(Querious::Columnar::TimeUnit::Nanosecond), nullable: false),
        Querious::Columnar::Field.new("status", Querious::Columnar::DataType.int32, nullable: false),
        Querious::Columnar::Field.new("label", Querious::Columnar::DataType.utf8_view, nullable: false),
      ])
      batch = Querious::Columnar::RecordBatch.new(events_schema, [
        Querious::Columnar::Int64Array.from_values([1_000_000_000_i64, 2_000_000_000_i64, 3_000_000_000_i64, 4_000_000_000_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp(Querious::Columnar::TimeUnit::Nanosecond)),
        Querious::Columnar::Int32Array.from_values([1_i32, 2_i32, 2_i32, 2_i32], pool: pool),
        Querious::Columnar::Utf8ViewArray.from_values(["ok", "err-1", "err-2", "err-3"], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("events", events_schema, [batch])

      begin
        # Verify Type::PrecisionTimestamp decoding for official tags 33/34 AND legacy/alt tags 37/38
        [
          {33, 9, Querious::Columnar::TimeUnit::Nanosecond, nil},
          {34, 6, Querious::Columnar::TimeUnit::Microsecond, "UTC"},
          {37, 9, Querious::Columnar::TimeUnit::Nanosecond, nil},
          {38, 3, Querious::Columnar::TimeUnit::Millisecond, "UTC"},
        ].each do |field_num, prec, expected_unit, expected_tz|
          sub = Querious::Substrait::ProtoWriter.new
          sub.write_int32_field(1, prec)
          sub.write_int32_field(3, Querious::Substrait::Nullability::Required.value)
          tw = Querious::Substrait::ProtoWriter.new
          tw.write_message_field(field_num, sub.to_slice)
          st = Querious::Substrait::SubstraitType.from_proto(tw.to_slice)
          st.precision.should eq(prec)
          expected_tag = (field_num == 33 || field_num == 37) ? Querious::Substrait::TypeTag::PrecisionTimestamp : Querious::Substrait::TypeTag::PrecisionTimestampTZ
          st.tag.should eq(expected_tag)

          # Verify via EmptyRelation decode_type
          ns = Querious::Substrait::NamedStruct.new(["t"], [st])
          er = Querious::Substrait::ReadRel.new(base_schema: ns, virtual_table: true)
          pm = Querious::Substrait::SubstraitPlan.new(relations: [Querious::Substrait::PlanRel.new(rel: er)])
          lp = Querious::Substrait.from_bytes(pm.to_protobuf, session)
          lp.schema[0].data_type.should eq(Querious::Columnar::DataType.timestamp(expected_unit, expected_tz))
        end

        # Verify DataFusion unsigned type variation (=1) & complex base_schema types (Map, List, VarChar, Decimal)
        complex_ns = Querious::Substrait::NamedStruct.new(
          ["u8_col", "vc_col", "dec_col", "list_col", "map_col"],
          [
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::I8, type_variation_reference: 1_u32),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::VarChar, length: 255),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::Decimal, precision: 10, scale: 2),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::List, struct_types: [Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::String)]),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::Map, struct_types: [
              Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::String),
              Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::String),
            ]),
          ]
        )
        complex_read = Querious::Substrait::ReadRel.new(base_schema: complex_ns, virtual_table: true)
        complex_pm = Querious::Substrait::SubstraitPlan.new(relations: [Querious::Substrait::PlanRel.new(rel: complex_read)])
        complex_lp = Querious::Substrait.from_bytes(complex_pm.to_protobuf, session)
        complex_lp.schema[0].data_type.should eq(Querious::Columnar::DataType.uint8)
        complex_lp.schema[1].data_type.should eq(Querious::Columnar::DataType.utf8_view)
        complex_lp.schema[2].data_type.should eq(Querious::Columnar::DataType.float64)
        complex_lp.schema[3].data_type.should eq(Querious::Columnar::DataType.binary_view)
        complex_lp.schema[4].data_type.should eq(Querious::Columnar::DataType.binary_view)

        # Verify PrecisionTimestamp (ns) literal in ReadRel.best_effort_filter + ReadRel.filter
        # + FetchRel using Substrait 0.63 offset_expr (field 5) & count_expr (field 6)
        exts = [
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 1_u32, "gte:pts_pts"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 2_u32, "equal:i32_i32"),
        ]
        base_ns = Querious::Substrait::NamedStruct.new(
          ["ts", "status", "label"],
          [
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::PrecisionTimestamp, precision: 9),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::I32),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::VarChar, length: 255),
          ]
        )
        ts_filter = Querious::Substrait::ScalarFunctionExpression.new(1_u32, [
          Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(0)),
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::LiteralExpression.new(
              Querious::Substrait::LiteralKind::PrecisionTimestamp,
              2_000_000_000_i64,
              precision: 9
            )
          ),
        ])
        status_filter = Querious::Substrait::ScalarFunctionExpression.new(2_u32, [
          Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(1)),
          Querious::Substrait::FunctionArgument.new(
            value: Querious::Substrait::LiteralExpression.new(
              Querious::Substrait::LiteralKind::I32,
              2_i32
            )
          ),
        ])
        read_rel = Querious::Substrait::ReadRel.new(
          base_schema: base_ns,
          named_table: ["main", "events"],
          filter: status_filter,
          best_effort_filter: ts_filter
        )

        # Manually encode Substrait 0.63 FetchRel with offset_expr (field 5 = 1) and count_expr (field 6 = 1)
        fetch_inner = Querious::Substrait::ProtoWriter.new
        fetch_inner.write_message_field(1, Querious::Substrait::RelCommon.direct.to_proto)
        fetch_inner.write_message_field(2, read_rel.to_proto)
        fetch_inner.write_message_field(5, Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::I64, 1_i64).to_proto)
        fetch_inner.write_message_field(6, Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::I64, 1_i64).to_proto)
        fetch_outer = Querious::Substrait::ProtoWriter.new
        fetch_outer.write_message_field(3, fetch_inner.to_slice)
        fetch_rel = Querious::Substrait::Rel.from_proto(fetch_outer.to_slice)

        # DataFusion ProjectRel mixing an input column (index 2 = label) and an appended expression (index 3 = ts)
        proj_rel = Querious::Substrait::ProjectRel.new(
          fetch_rel,
          [Querious::Substrait::FieldReferenceExpression.new(0).as(Querious::Substrait::Expression)],
          Querious::Substrait::RelCommon.emit([2, 3])
        )
        root = Querious::Substrait::RelRoot.new(proj_rel, ["error_label", "event_ts"])
        plan_msg = Querious::Substrait::SubstraitPlan.new(
          extensions: exts,
          relations: [Querious::Substrait::PlanRel.new(root: root)]
        )

        decoded = Querious::Substrait.from_bytes(plan_msg.to_protobuf, session)
        batches = session.collect(decoded)
        begin
          col_names, col_types, rows = collect_rows_as_strings(batches)
          col_names.should eq(["error_label", "event_ts"])
          col_types.should eq([
            Querious::Columnar::DataType.utf8_view,
            Querious::Columnar::DataType.timestamp(Querious::Columnar::TimeUnit::Nanosecond),
          ])
          # Qualifying rows: err-1 (2s), err-2 (3s), err-3 (4s); OFFSET 1 LIMIT 1 -> err-2 (3s)
          rows.should eq([["err-2", "3000000000"]])
        ensure
          batches.each(&.release)
        end
      ensure
        tbl.release
      end
    end
  end

  it "decodes Substrait v0.50+ AggregateRel with grouping_expressions + expression_references, filtered measures, and RelRoot names" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      batch = Querious::Columnar::RecordBatch.new(sales_schema, [
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["east", "west", "east", "west"], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([10.0, 100.0, 30.0, 200.0], pool: pool),
        Querious::Columnar::Int64Array.from_values([2_i64, 1_i64, 4_i64, 3_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true, false, false, true], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        exts = [
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 1_u32, "count:any"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 2_u32, "sum:i64"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 3_u32, "approx_percentile_cont:fp64_fp64"),
          Querious::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 4_u32, "equal:bool_bool"),
        ]

        base_ns = Querious::Substrait::NamedStruct.new(
          ["ts", "region", "amount", "qty", "active"],
          [
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::PrecisionTimestamp, precision: 9),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::String),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::FP64),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::I64),
            Querious::Substrait::SubstraitType.new(Querious::Substrait::TypeTag::Boolean),
          ]
        )
        read_rel = Querious::Substrait::ReadRel.new(base_schema: base_ns, named_table: ["sales"])

        # Substrait v0.50+ style: grouping_expressions on AggregateRel (field 5) referenced by expression_references (field 2)
        grouping = Querious::Substrait::AggregateGrouping.new(
          grouping_expressions: [] of Querious::Substrait::Expression,
          expression_references: [0]
        )
        active_filter = Querious::Substrait::ScalarFunctionExpression.new(4_u32, [
          Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(4)),
          Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::Boolean, true)),
        ])

        measures = [
          # count:any with 0 args -> CountAll
          Querious::Substrait::AggregateMeasure.new(
            Querious::Substrait::AggregateFunction.new(1_u32, [] of Querious::Substrait::FunctionArgument)
          ),
          # sum:i64(qty) FILTER (WHERE active = true)
          Querious::Substrait::AggregateMeasure.new(
            Querious::Substrait::AggregateFunction.new(2_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(3)),
            ]),
            filter: active_filter
          ),
          # approx_percentile_cont:fp64_fp64(amount, 0.95) -> mapped gracefully
          Querious::Substrait::AggregateMeasure.new(
            Querious::Substrait::AggregateFunction.new(3_u32, [
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::FieldReferenceExpression.new(2)),
              Querious::Substrait::FunctionArgument.new(value: Querious::Substrait::LiteralExpression.new(Querious::Substrait::LiteralKind::FP64, 0.95)),
            ])
          ),
        ]

        # Emit reorders columns: [0: region, 2: active_qty, 1: total_rows, 3: p95_amt]
        agg_rel = Querious::Substrait::AggregateRel.new(
          input: read_rel,
          groupings: [grouping],
          measures: measures,
          grouping_expressions: [Querious::Substrait::FieldReferenceExpression.new(1).as(Querious::Substrait::Expression)],
          common: Querious::Substrait::RelCommon.emit([0, 2, 1, 3])
        )
        sort_rel = Querious::Substrait::SortRel.new(
          agg_rel,
          [Querious::Substrait::SortField.new(Querious::Substrait::FieldReferenceExpression.new(0), Querious::Substrait::SortDirection::AscNullsLast)]
        )
        # RelRoot.names applies aliases onto a non-Projection root (SortRel)
        root = Querious::Substrait::RelRoot.new(sort_rel, ["region", "active_qty", "total_rows", "p95_amt"])
        plan_msg = Querious::Substrait::SubstraitPlan.new(
          extensions: exts,
          relations: [Querious::Substrait::PlanRel.new(root: root)]
        )

        decoded = Querious::Substrait.from_bytes(plan_msg.to_protobuf, session)
        out = session.collect(decoded)
        begin
          out.size.should eq(1)
          b = out[0]
          b.schema.column_names.should eq(["region", "active_qty", "total_rows", "p95_amt"])
          b["region"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["east", "west"])
          b["active_qty"].as(Querious::Columnar::Int64Array).to_a.should eq([2_i64, 3_i64])
          b["total_rows"].as(Querious::Columnar::Int64Array).to_a.should eq([2_i64, 2_i64])
          b["p95_amt"].as(Querious::Columnar::Float64Array).to_a.should eq([29.0, 195.0])
        ensure
          out.each(&.release)
        end
      ensure
        tbl.release
      end
    end
  end

  it "decodes DataFusion 54 extended Literal variants (VarChar, FixedChar, Decimal, Interval, Null, EmptyList/Map) and FieldReference roots" do
    # VarChar (field 22)
    vc = Querious::Substrait::ProtoWriter.new
    vc.write_string_field_always(1, "hello")
    vc.write_uint32_field(2, 16_u32)
    w = Querious::Substrait::ProtoWriter.new
    w.write_message_field(22, vc.to_slice)
    lit_vc = Querious::Substrait::LiteralExpression.from_proto_inner(w.to_slice)
    lit_vc.kind.should eq(Querious::Substrait::LiteralKind::VarChar)
    lit_vc.value.should eq("hello")

    # FixedChar (field 21)
    w2 = Querious::Substrait::ProtoWriter.new
    w2.write_string_field_always(21, "abc")
    lit_fc = Querious::Substrait::LiteralExpression.from_proto_inner(w2.to_slice)
    lit_fc.kind.should eq(Querious::Substrait::LiteralKind::FixedChar)
    lit_fc.value.should eq("abc")

    # Decimal (field 24): 12345 with scale 2 -> 123.45
    raw_dec = Bytes.new(16, 0_u8)
    IO::ByteFormat::LittleEndian.encode(12345_i64, raw_dec[0, 8])
    dec = Querious::Substrait::ProtoWriter.new
    dec.write_bytes_field_always(1, raw_dec)
    dec.write_int32_field(2, 10)
    dec.write_int32_field(3, 2)
    w3 = Querious::Substrait::ProtoWriter.new
    w3.write_message_field(24, dec.to_slice)
    lit_dec = Querious::Substrait::LiteralExpression.from_proto_inner(w3.to_slice)
    lit_dec.kind.should eq(Querious::Substrait::LiteralKind::Decimal)
    lit_dec.value.as(Float64).should be_close(123.45, 1e-9)

    # IntervalDayToSecond (field 20): 1 day + 5 seconds + 500 ms (precision 3)
    iv = Querious::Substrait::ProtoWriter.new
    iv.write_int32_field(1, 1)
    iv.write_int32_field(2, 5)
    iv.write_int64_field(4, 500_i64)
    iv.write_int32_field(5, 3)
    w4 = Querious::Substrait::ProtoWriter.new
    w4.write_message_field(20, iv.to_slice)
    lit_iv = Querious::Substrait::LiteralExpression.from_proto_inner(w4.to_slice)
    lit_iv.kind.should eq(Querious::Substrait::LiteralKind::IntervalDayToSecond)
    lit_iv.value.should eq(86_405_500_000_000_i64)

    # EmptyList (field 31) and EmptyMap (field 32)
    w5 = Querious::Substrait::ProtoWriter.new
    w5.write_message_field(31, Bytes.empty)
    Querious::Substrait::LiteralExpression.from_proto_inner(w5.to_slice).kind.should eq(Querious::Substrait::LiteralKind::EmptyList)

    w6 = Querious::Substrait::ProtoWriter.new
    w6.write_message_field(32, Bytes.empty)
    Querious::Substrait::LiteralExpression.from_proto_inner(w6.to_slice).kind.should eq(Querious::Substrait::LiteralKind::EmptyMap)

    # FieldReference with root_reference (field 4), legacy empty field 3, and outer_reference (field 5)
    fr_outer = Querious::Substrait::FieldReferenceExpression.new(3, root_reference: false, outer_reference_steps: 2_u32)
    fr_decoded = Querious::Substrait::Expression.from_proto(fr_outer.to_proto).as(Querious::Substrait::FieldReferenceExpression)
    fr_decoded.field_index.should eq(3)
    fr_decoded.outer_reference_steps.should eq(2_u32)
  end

  it "round-trips SetOp (UNION, UNION ALL, INTERSECT, INTERSECT ALL, EXCEPT, EXCEPT ALL) via SetRel" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      item_schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("k", Querious::Columnar::DataType.utf8_view, nullable: false),
        Querious::Columnar::Field.new("v", Querious::Columnar::DataType.int64, nullable: false),
      ])
      b_left = Querious::Columnar::RecordBatch.new(item_schema, [
        Querious::Columnar::Utf8ViewArray.from_values(["a", "b", "b", "c"], pool: pool),
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 2_i64, 3_i64], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      b_right = Querious::Columnar::RecordBatch.new(item_schema, [
        Querious::Columnar::Utf8ViewArray.from_values(["b", "b", "d"], pool: pool),
        Querious::Columnar::Int64Array.from_values([2_i64, 2_i64, 4_i64], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      t_left = session.register_batches("left_items", item_schema, [b_left])
      t_right = session.register_batches("right_items", item_schema, [b_right])

      begin
        [
          {"SELECT k, v FROM left_items UNION SELECT k, v FROM right_items ORDER BY k ASC, v ASC", Querious::Substrait::SubstraitSetOp::UnionDistinct},
          {"SELECT k, v FROM left_items UNION ALL SELECT k, v FROM right_items ORDER BY k ASC, v ASC", Querious::Substrait::SubstraitSetOp::UnionAll},
          {"SELECT k, v FROM left_items INTERSECT SELECT k, v FROM right_items ORDER BY k ASC, v ASC", Querious::Substrait::SubstraitSetOp::IntersectionPrimary},
          {"SELECT k, v FROM left_items INTERSECT ALL SELECT k, v FROM right_items ORDER BY k ASC, v ASC", Querious::Substrait::SubstraitSetOp::IntersectionMultisetAll},
          {"SELECT k, v FROM left_items EXCEPT SELECT k, v FROM right_items ORDER BY k ASC, v ASC", Querious::Substrait::SubstraitSetOp::MinusPrimary},
          {"SELECT k, v FROM left_items EXCEPT ALL SELECT k, v FROM right_items ORDER BY k ASC, v ASC", Querious::Substrait::SubstraitSetOp::MinusPrimaryAll},
        ].each do |sql, expected_op|
          original = session.sql(sql).build
          msg = Querious::Substrait.to_plan_message(original)
          wire = msg.to_protobuf
          reparsed = Querious::Substrait::SubstraitPlan.from_protobuf(wire)

          # Verify SortRel -> SetRel structure on wire
          sort_rel = reparsed.relations[0].root.not_nil!.input.as(Querious::Substrait::SortRel)
          set_rel = sort_rel.input.as(Querious::Substrait::SetRel)
          set_rel.op.should eq(expected_op)
          set_rel.inputs.size.should eq(2)

          decoded = Querious::Substrait.from_bytes(wire, session)
          assert_plans_execute_identically(session, original, decoded)
        end
      ensure
        t_left.release
        t_right.release
      end
    end
  end

  it "round-trips CROSS JOIN via CrossRel and SELECT DISTINCT via zero-measure AggregateRel" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      s1 = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("a", Querious::Columnar::DataType.utf8_view, nullable: false),
      ])
      s2 = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("b", Querious::Columnar::DataType.int64, nullable: false),
      ])
      b1 = Querious::Columnar::RecordBatch.new(s1, [
        Querious::Columnar::Utf8ViewArray.from_values(["x", "y", "x"], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      b2 = Querious::Columnar::RecordBatch.new(s2, [
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      t1 = session.register_batches("lhs", s1, [b1])
      t2 = session.register_batches("rhs", s2, [b2])

      begin
        # CROSS JOIN
        cross_sql = "SELECT lhs.a, rhs.b FROM lhs CROSS JOIN rhs ORDER BY a ASC, b ASC"
        cross_plan = session.sql(cross_sql).build
        cross_wire = Querious::Substrait.to_bytes(cross_plan)
        cross_msg = Querious::Substrait::SubstraitPlan.from_protobuf(cross_wire)
        # SortRel -> ProjectRel -> CrossRel
        sort_rel = cross_msg.relations[0].root.not_nil!.input.as(Querious::Substrait::SortRel)
        proj_rel = sort_rel.input.as(Querious::Substrait::ProjectRel)
        proj_rel.input.should be_a(Querious::Substrait::CrossRel)

        cross_decoded = Querious::Substrait.from_bytes(cross_wire, session)
        assert_plans_execute_identically(session, cross_plan, cross_decoded)

        # SELECT DISTINCT
        distinct_sql = "SELECT DISTINCT a FROM lhs ORDER BY a ASC"
        distinct_plan = session.sql(distinct_sql).build
        distinct_wire = Querious::Substrait.to_bytes(distinct_plan)
        distinct_decoded = Querious::Substrait.from_bytes(distinct_wire, session)
        distinct_decoded.as(Querious::Plan::Sort).input.should be_a(Querious::Plan::Distinct)
        assert_plans_execute_identically(session, distinct_plan, distinct_decoded)
      ensure
        t1.release
        t2.release
      end
    end
  end

  it "round-trips Window functions (ROW_NUMBER, RANK, SUM/MIN/MAX with ROWS/RANGE frames, LAG/LEAD defaults)" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      batch = Querious::Columnar::RecordBatch.new(sales_schema, [
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["east", "east", "east", "west", "west"], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([10.0, 20.0, 50.0, 5.0, 15.0], pool: pool),
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64, 1_i64, 2_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true, true, true, true, true], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        sql = <<-SQL
          SELECT
            region,
            ts,
            amount,
            ROW_NUMBER() OVER (PARTITION BY region ORDER BY ts ASC) AS rn,
            RANK() OVER (PARTITION BY region ORDER BY amount ASC) AS rnk,
            SUM(amount) OVER (PARTITION BY region ORDER BY ts ASC ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS rolling_sum,
            MIN(amount) OVER (PARTITION BY region ORDER BY ts ASC ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS rolling_min,
            MAX(amount) OVER (PARTITION BY region ORDER BY ts ASC RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_max,
            LAG(amount, 1, -1.0) OVER (PARTITION BY region ORDER BY ts ASC) AS prev_amt,
            LEAD(amount, 1, 999.0) OVER (PARTITION BY region ORDER BY ts ASC) AS next_amt
          FROM sales
          ORDER BY region ASC, ts ASC
        SQL

        original = session.sql(sql).build
        wire = Querious::Substrait.to_bytes(original)
        reparsed = Querious::Substrait::SubstraitPlan.from_protobuf(wire)

        # Verify WindowFunctionExpressions exist in wire protobuf
        found_window_expr = false
        rel : Querious::Substrait::Rel? = reparsed.relations[0].root.not_nil!.input
        while r = rel
          case r
          when Querious::Substrait::ProjectRel
            if r.expressions.any?(&.is_a?(Querious::Substrait::WindowFunctionExpression))
              found_window_expr = true
              break
            end
            rel = r.input
          when Querious::Substrait::SortRel
            rel = r.input
          else
            break
          end
        end
        found_window_expr.should be_true

        decoded = Querious::Substrait.from_bytes(wire, session)
        assert_plans_execute_identically(session, original, decoded)
      ensure
        tbl.release
      end
    end
  end

  it "round-trips SELECT without FROM, LIKE/ILIKE, IN lists, and statistical/sketch aggregates" do
    with_checked_pool do |pool|
      session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
      batch = Querious::Columnar::RecordBatch.new(sales_schema, [
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool, data_type: Querious::Columnar::DataType.timestamp),
        Querious::Columnar::Utf8ViewArray.from_nullable(["us-east", "us-west", "eu-west", "us-east", "ap-south"], pool: pool),
        Querious::Columnar::Float64Array.from_nullable([10.0, 20.0, 30.0, 40.0, 50.0], pool: pool),
        Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 1_i64, 3_i64, 2_i64], pool: pool),
        Querious::Columnar::BooleanArray.from_values([true, true, true, true, true], pool: pool),
      ] of Querious::Columnar::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        # SELECT without FROM
        no_from = session.sql("SELECT 40 + 2 AS answer, 'ok' AS status").build
        no_from_rt = Querious::Substrait.from_bytes(Querious::Substrait.to_bytes(no_from), session)
        assert_plans_execute_identically(session, no_from, no_from_rt)

        # LIKE / ILIKE / IN list + new aggregates
        agg_sql = <<-SQL
          SELECT
            COUNT(DISTINCT region) AS distinct_regions,
            APPROX_COUNT_DISTINCT(region) AS approx_regions,
            APPROX_PERCENTILE(amount, 0.5) AS p50_amt,
            STDDEV_POP(amount) AS sd_pop,
            STDDEV_SAMP(amount) AS sd_samp,
            VARIANCE(amount) AS var_samp,
            STRING_AGG(region, '|') AS regions_joined
          FROM sales
          WHERE region ILIKE '%WEST%' OR region IN ('us-east')
        SQL
        agg_plan = session.sql(agg_sql).build
        agg_rt = Querious::Substrait.from_bytes(Querious::Substrait.to_bytes(agg_plan), session)
        assert_plans_execute_identically(session, agg_plan, agg_rt)
      ensure
        tbl.release
      end
    end
  end

  it "uses official Substrait algebra.proto SetRel.SetOp wire enum values" do
    Querious::Substrait::SubstraitSetOp::Unspecified.value.should eq(0)
    Querious::Substrait::SubstraitSetOp::MinusPrimary.value.should eq(1)
    Querious::Substrait::SubstraitSetOp::MinusMultiset.value.should eq(2)
    Querious::Substrait::SubstraitSetOp::IntersectionPrimary.value.should eq(3)
    Querious::Substrait::SubstraitSetOp::IntersectionMultiset.value.should eq(4)
    Querious::Substrait::SubstraitSetOp::UnionDistinct.value.should eq(5)
    Querious::Substrait::SubstraitSetOp::UnionAll.value.should eq(6)
    Querious::Substrait::SubstraitSetOp::MinusPrimaryAll.value.should eq(7)
    Querious::Substrait::SubstraitSetOp::IntersectionMultisetAll.value.should eq(8)
  end
end
