require "./spec_helper"

private def collect_rows_as_strings(batches : Array(Arrow::RecordBatch)) : {Array(String), Array(Arrow::DataType), Array(Array(String))}
  return {[] of String, [] of Arrow::DataType, [] of Array(String)} if batches.empty?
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
        col, idx = if raw_col.is_a?(Arrow::ConstantArray)
                     {raw_col.value, 0}
                   else
                     {raw_col, phys_r}
                   end
        if col.null?(idx)
          "NULL"
        else
          case col
          when Arrow::Int8Array     then col[idx].to_s
          when Arrow::Int16Array    then col[idx].to_s
          when Arrow::Int32Array    then col[idx].to_s
          when Arrow::Int64Array    then col[idx].to_s
          when Arrow::UInt8Array    then col[idx].to_s
          when Arrow::UInt16Array   then col[idx].to_s
          when Arrow::UInt32Array   then col[idx].to_s
          when Arrow::UInt64Array   then col[idx].to_s
          when Arrow::Float32Array  then sprintf("%.6f", col[idx].not_nil!)
          when Arrow::Float64Array  then sprintf("%.6f", col[idx].not_nil!)
          when Arrow::BooleanArray  then col[idx].to_s
          when Arrow::Utf8ViewArray then col[idx].to_s
          else                           raise "Unexpected column array class #{col.class}"
          end
        end
      end
      rows << row
    end
  end

  {col_names, col_types, rows}
end

private def assert_plans_execute_identically(
  session : QueryFlow::Session,
  original_plan : QueryFlow::LogicalPlan,
  roundtripped_plan : QueryFlow::LogicalPlan,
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

describe "QueryFlow Substrait Protobuf Plan Serialization & Deserialization" do
  sales_schema = Arrow::Schema.new([
    Arrow::Field.new("ts", Arrow::DataType.timestamp, nullable: false),
    Arrow::Field.new("region", Arrow::DataType.utf8_view, nullable: true),
    Arrow::Field.new("amount", Arrow::DataType.float64, nullable: true),
    Arrow::Field.new("qty", Arrow::DataType.int64, nullable: false),
    Arrow::Field.new("active", Arrow::DataType.boolean, nullable: false),
  ])

  it "round-trips Filter + Projection + Sort + Limit SQL plans with identical execution results" do
    with_checked_pool do |pool|
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      batch = Arrow::RecordBatch.new(sales_schema, [
        Arrow::Int64Array.from_values([10_i64, 20_i64, 30_i64, 40_i64, 50_i64, 60_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["east", "west", "east", "north", nil, "south"], pool: pool),
        Arrow::Float64Array.from_nullable([15.5, 100.0, 40.0, 25.0, 500.0, 60.0], pool: pool),
        Arrow::Int64Array.from_values([2_i64, 1_i64, 3_i64, 4_i64, 1_i64, 2_i64], pool: pool),
        Arrow::BooleanArray.from_values([true, true, true, false, true, true], pool: pool),
      ] of Arrow::ColumnArray)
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
        bytes = QueryFlow::Substrait.to_bytes(original)
        bytes.empty?.should be_false

        decoded = QueryFlow::Substrait.from_bytes(bytes, session)
        assert_plans_execute_identically(session, original, decoded)

        # Also verify round-tripping an optimized plan (with TableScan projection pushdown mask)
        optimized = session.optimize(original)
        opt_bytes = QueryFlow::Substrait.to_bytes(optimized)
        opt_decoded = QueryFlow::Substrait.from_bytes(opt_bytes, session)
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
          b["region"].as(Arrow::Utf8ViewArray).to_a.should eq(["south", "north", "east"])
          b["adjusted_total"].as(Arrow::Float64Array).to_a.should eq([125.0, 105.0, 36.0])
          b["extra_qty"].as(Arrow::Int64Array).to_a.should eq([1_i64, 3_i64, 1_i64])
          b["bucket"].as(Arrow::Utf8ViewArray).to_a.should eq(["large", "small", "small"])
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
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      batch = Arrow::RecordBatch.new(sales_schema, [
        Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["east", "west", "east", "north", "east"], pool: pool),
        Arrow::Float64Array.from_nullable([10.0, 100.0, 40.0, 20.0, nil], pool: pool),
        Arrow::Int64Array.from_values([2_i64, 1_i64, 3_i64, 1_i64, 5_i64], pool: pool),
        Arrow::BooleanArray.from_values([true, true, true, true, false], pool: pool),
      ] of Arrow::ColumnArray)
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
        bytes = QueryFlow::Substrait.to_bytes(original)
        decoded = QueryFlow::Substrait.from_bytes(bytes, session)

        assert_plans_execute_identically(session, original, decoded)

        out = session.collect(decoded)
        begin
          b = out[0]
          b["region"].as(Arrow::Utf8ViewArray).to_a.should eq(["east", "north", "west"])
          b["total_amount"].as(Arrow::Float64Array).to_a.should eq([50.0, 20.0, 100.0])
          b["row_cnt"].as(Arrow::Int64Array).to_a.should eq([3_i64, 1_i64, 1_i64])
          b["non_null_amt_cnt"].as(Arrow::Int64Array).to_a.should eq([2_i64, 1_i64, 1_i64])
          b["avg_amount"].as(Arrow::Float64Array).to_a.should eq([25.0, 20.0, 100.0])
          b["min_amount"].as(Arrow::Float64Array).to_a.should eq([10.0, 20.0, 100.0])
          b["max_amount"].as(Arrow::Float64Array).to_a.should eq([40.0, 20.0, 100.0])
          b["first_qty"].as(Arrow::Int64Array).to_a.should eq([2_i64, 1_i64, 1_i64])
          b["last_qty"].as(Arrow::Int64Array).to_a.should eq([5_i64, 1_i64, 1_i64])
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
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      session.register_schema("analytics")

      users_schema = Arrow::Schema.new([
        Arrow::Field.new("id", Arrow::DataType.int64, nullable: false),
        Arrow::Field.new("name", Arrow::DataType.utf8_view, nullable: false),
      ])
      orders_schema = Arrow::Schema.new([
        Arrow::Field.new("order_id", Arrow::DataType.int64, nullable: false),
        Arrow::Field.new("user_id", Arrow::DataType.int64, nullable: false),
        Arrow::Field.new("total", Arrow::DataType.float64, nullable: false),
      ])
      payments_schema = Arrow::Schema.new([
        Arrow::Field.new("order_id", Arrow::DataType.int64, nullable: false),
        Arrow::Field.new("paid", Arrow::DataType.boolean, nullable: false),
      ])

      u_batch = Arrow::RecordBatch.new(users_schema, [
        Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
        Arrow::Utf8ViewArray.from_values(["alice", "bob", "carol"], pool: pool),
      ] of Arrow::ColumnArray)
      o_batch = Arrow::RecordBatch.new(orders_schema, [
        Arrow::Int64Array.from_values([101_i64, 102_i64, 103_i64], pool: pool),
        Arrow::Int64Array.from_values([1_i64, 1_i64, 2_i64], pool: pool),
        Arrow::Float64Array.from_values([25.0, 75.0, 50.0], pool: pool),
      ] of Arrow::ColumnArray)
      p_batch = Arrow::RecordBatch.new(payments_schema, [
        Arrow::Int64Array.from_values([101_i64, 103_i64], pool: pool),
        Arrow::BooleanArray.from_values([true, false], pool: pool),
      ] of Arrow::ColumnArray)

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
        bytes = QueryFlow::Substrait.to_bytes(original)
        decoded = QueryFlow::Substrait.from_bytes(bytes, session)

        assert_plans_execute_identically(session, original, decoded)

        out = session.collect(decoded)
        begin
          b = out[0]
          b["order_id"].as(Arrow::Int64Array).to_a.should eq([101_i64, 102_i64, 103_i64])
          b["name"].as(Arrow::Utf8ViewArray).to_a.should eq(["alice", "alice", "bob"])
          b["total"].as(Arrow::Float64Array).to_a.should eq([25.0, 75.0, 50.0])
          b["paid"].as(Arrow::BooleanArray).to_a.should eq([true, nil, false])
        ensure
          out.each(&.release)
        end

        # Verify Right, Full, LeftSemi, LeftAnti joins round-trip cleanly via DataFrame builder
        [QueryFlow::JoinType::Right, QueryFlow::JoinType::Full, QueryFlow::JoinType::LeftSemi, QueryFlow::JoinType::LeftAnti].each do |jt|
          j_plan = QueryFlow::Plan::Sort.new(
            QueryFlow::Plan::Join.new(
              session.table("analytics.users").build,
              session.table("analytics.orders").build,
              [{"id", "user_id"}],
              jt
            ),
            [QueryFlow::SortExpr.new(QueryFlow.col("id"), asc: true, nulls_first: false)]
          )
          j_bytes = QueryFlow::Substrait.to_bytes(j_plan)
          j_decoded = QueryFlow::Substrait.from_bytes(j_bytes, session)
          assert_plans_execute_identically(session, j_plan, j_decoded)
        end

        # Join predicates other than equality must survive too.
        {
          "SELECT u.id, o.total FROM analytics.users u LEFT JOIN analytics.orders o ON u.id = o.user_id AND o.total > u.id * 30 ORDER BY id, total"         => 3,
          "SELECT u.id, o.total FROM analytics.users u FULL JOIN analytics.orders o ON u.id = o.user_id AND o.total > u.id * 30 ORDER BY id, total"         => 5,
          "SELECT u.id FROM analytics.users u LEFT JOIN analytics.orders o ON o.total < u.id ORDER BY id"                                                   => 3,
          "SELECT id FROM analytics.users u WHERE EXISTS (SELECT 1 FROM analytics.orders o WHERE o.user_id = u.id AND o.total > u.id * 30) ORDER BY id"     => 1,
          "SELECT id FROM analytics.users u WHERE NOT EXISTS (SELECT 1 FROM analytics.orders o WHERE o.user_id = u.id AND o.total > u.id * 30) ORDER BY id" => 2,
        }.each do |filter_sql, count|
          filter_plan = session.sql(filter_sql).build
          round_tripped = QueryFlow::Substrait.from_bytes(QueryFlow::Substrait.to_bytes(filter_plan), session)
          assert_plans_execute_identically(session, filter_plan, round_tripped)
          batches = session.collect(round_tripped)
          batches.sum(&.row_count).should eq(count)
          batches.each(&.release)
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
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      batch = Arrow::RecordBatch.new(sales_schema, [
        Arrow::Int64Array.from_values([1_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["east"], pool: pool),
        Arrow::Float64Array.from_nullable([10.0], pool: pool),
        Arrow::Int64Array.from_values([2_i64], pool: pool),
        Arrow::BooleanArray.from_values([true], pool: pool),
      ] of Arrow::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        sql = <<-SQL
          SELECT region, SUM(amount + 1.0) AS s
          FROM sales
          WHERE qty > 0
          GROUP BY region
        SQL

        plan = session.sql(sql).build
        msg = QueryFlow::Substrait.to_plan_message(plan)
        wire = msg.to_protobuf
        reparsed = QueryFlow::Substrait::SubstraitPlan.from_protobuf(wire)

        # Version metadata
        reparsed.version.major_number.should eq(QueryFlow::Substrait::SPEC_MAJOR)
        reparsed.version.minor_number.should eq(QueryFlow::Substrait::SPEC_MINOR)
        reparsed.version.patch_number.should eq(QueryFlow::Substrait::SPEC_PATCH)
        reparsed.version.producer.should eq(QueryFlow::Substrait::PRODUCER)

        # Standard Substrait extension function declarations
        fns = reparsed.function_names
        fns.should contain("gt")
        fns.should contain("add")
        fns.should contain("sum")

        # Extension URIs reference official Substrait YAML files
        uris = reparsed.extension_uris.map(&.uri)
        uris.should contain(QueryFlow::Substrait::URI_COMPARISON)
        uris.should contain(QueryFlow::Substrait::URI_ARITHMETIC)
        uris.should contain(QueryFlow::Substrait::URI_AGG_ARITHMETIC)

        # Root names and relation structure
        reparsed.relations.size.should eq(1)
        root = reparsed.relations[0].root.not_nil!
        root.names.should eq(["region", "s"])
        root.input.should be_a(QueryFlow::Substrait::ProjectRel)
      ensure
        tbl.release
      end
    end
  end

  it "round-trips all core primitive DataTypes and literal edge values (0, false, empty string, negatives, NULL)" do
    with_checked_pool do |pool|
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))

      all_types_schema = Arrow::Schema.new([
        Arrow::Field.new("c_bool", Arrow::DataType.boolean, nullable: false),
        Arrow::Field.new("c_i8", Arrow::DataType.int8, nullable: true),
        Arrow::Field.new("c_i16", Arrow::DataType.int16, nullable: true),
        Arrow::Field.new("c_i32", Arrow::DataType.int32, nullable: true),
        Arrow::Field.new("c_i64", Arrow::DataType.int64, nullable: false),
        Arrow::Field.new("c_u8", Arrow::DataType.uint8, nullable: true),
        Arrow::Field.new("c_u16", Arrow::DataType.uint16, nullable: true),
        Arrow::Field.new("c_u32", Arrow::DataType.uint32, nullable: true),
        Arrow::Field.new("c_u64", Arrow::DataType.uint64, nullable: true),
        Arrow::Field.new("c_f32", Arrow::DataType.float32, nullable: true),
        Arrow::Field.new("c_f64", Arrow::DataType.float64, nullable: true),
        Arrow::Field.new("c_str", Arrow::DataType.utf8_view, nullable: true),
        Arrow::Field.new("c_bin", Arrow::DataType.binary_view, nullable: true),
        Arrow::Field.new("c_date", Arrow::DataType.date32, nullable: true),
        Arrow::Field.new("c_ts_ns", Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond), nullable: false),
        Arrow::Field.new("c_ts_us_utc", Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond, "UTC"), nullable: true),
        Arrow::Field.new("c_ts_ms_tz", Arrow::DataType.timestamp(Arrow::TimeUnit::Millisecond, "America/New_York"), nullable: true),
        Arrow::Field.new("c_null", Arrow::DataType.null, nullable: true),
      ])

      empty_plan = QueryFlow::Plan::EmptyRelation.new(all_types_schema)
      empty_bytes = QueryFlow::Substrait.to_bytes(empty_plan)
      decoded_empty = QueryFlow::Substrait.from_bytes(empty_bytes, session)
      decoded_empty.schema.should eq(all_types_schema)

      # Verify proto3 oneof default literal edge values: 0, -42, 0.0, false, "", NULL
      edge_schema = Arrow::Schema.new([
        Arrow::Field.new("i", Arrow::DataType.int64, nullable: true),
        Arrow::Field.new("f", Arrow::DataType.float64, nullable: true),
        Arrow::Field.new("b", Arrow::DataType.boolean, nullable: false),
        Arrow::Field.new("s", Arrow::DataType.utf8_view, nullable: true),
      ])
      edge_batch = Arrow::RecordBatch.new(edge_schema, [
        Arrow::Int64Array.from_nullable([0_i64, -42_i64, 10_i64], pool: pool),
        Arrow::Float64Array.from_nullable([0.0, -3.5, 2.5], pool: pool),
        Arrow::BooleanArray.from_values([false, true, false], pool: pool),
        Arrow::Utf8ViewArray.from_nullable(["", "hello", "world"], pool: pool),
      ] of Arrow::ColumnArray)
      edge_tbl = session.register_batches("edges", edge_schema, [edge_batch])

      begin
        edge_plan = session.table("edges")
          .filter(
            QueryFlow.col("i").eq(0_i64)
              .and(QueryFlow.col("f").eq(0.0))
              .and(QueryFlow.col("b").eq(false))
              .and(QueryFlow.col("s").eq(""))
              .or(QueryFlow.col("i").eq(-42_i64))
          )
          .project([
            QueryFlow.col("i"),
            QueryFlow.lit(0_i64).alias("zero_i"),
            QueryFlow.lit(0.0).alias("zero_f"),
            QueryFlow.lit(false).alias("false_b"),
            QueryFlow.lit("").alias("empty_s"),
            QueryFlow.lit(QueryFlow::ScalarValue.null(Arrow::DataType.int64)).alias("null_i"),
          ])
          .build

        edge_bytes = QueryFlow::Substrait.to_bytes(edge_plan)
        edge_decoded = QueryFlow::Substrait.from_bytes(edge_bytes, session)
        assert_plans_execute_identically(session, edge_plan, edge_decoded)

        # Verify FetchRel edge cases: LIMIT 0 and OFFSET without LIMIT (count = -1)
        limit_zero = QueryFlow::Plan::Limit.new(session.table("edges").build, skip: 0_i64, fetch: 0_i64)
        lz_decoded = QueryFlow::Substrait.from_bytes(QueryFlow::Substrait.to_bytes(limit_zero), session)
        assert_plans_execute_identically(session, limit_zero, lz_decoded)

        offset_only = QueryFlow::Plan::Limit.new(session.table("edges").build, skip: 1_i64, fetch: nil)
        oo_decoded = QueryFlow::Substrait.from_bytes(QueryFlow::Substrait.to_bytes(offset_only), session)
        assert_plans_execute_identically(session, offset_only, oo_decoded)

        # Verify ScalarUdfExpr & non-strict CastExpr round-trip
        session.register_udf("double_i64", returns: Arrow::DataType.int64) do |args, mem_pool|
          Arrow::Kernels.mul_scalar(args[0].as(Arrow::Int64Array), 2_i64, mem_pool)
        end
        udf_plan = session.sql("SELECT double_i64(i) AS doubled, CAST(f AS INT64) AS f_int FROM edges ORDER BY doubled ASC").build
        udf_bytes = QueryFlow::Substrait.to_bytes(udf_plan)
        udf_decoded = QueryFlow::Substrait.from_bytes(udf_bytes, session)
        assert_plans_execute_identically(session, udf_plan, udf_decoded)
      ensure
        edge_tbl.release
      end
    end
  end

  it "round-trips and mutates Plan.advanced_extensions enhancement (SeqlExtension) and optimizations" do
    with_checked_pool do |pool|
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      batch = Arrow::RecordBatch.new(sales_schema, [
        Arrow::Int64Array.from_values([10_i64, 20_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["east", "west"], pool: pool),
        Arrow::Float64Array.from_nullable([15.0, 25.0], pool: pool),
        Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool),
        Arrow::BooleanArray.from_values([true, false], pool: pool),
      ] of Arrow::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        plan = session.sql("SELECT region, qty FROM sales WHERE active = true").build
        msg = QueryFlow::Substrait.to_plan_message(plan)
        msg.enhancement_type_url.should be_nil
        msg.enhancement_value.should be_nil

        seql_payload = Bytes[0x0a, 0x05, 0x74, 0x61, 0x62, 0x6c, 0x65, 0x12, 0x05, 0x73, 0x70, 0x61, 0x6e, 0x73]
        opt_payload = Bytes[0x01, 0x02, 0x03]
        msg.enhancement_type_url = "type.googleapis.com/seql_extension.SeqlExtension"
        msg.enhancement_value = seql_payload
        msg.optimizations = [QueryFlow::Substrait::ProtoAny.new("type.googleapis.com/test.Hint", opt_payload)]

        wire = msg.to_protobuf
        reparsed = QueryFlow::Substrait::SubstraitPlan.from_protobuf(wire)
        reparsed.enhancement_type_url.should eq("type.googleapis.com/seql_extension.SeqlExtension")
        reparsed.enhancement_value.should eq(seql_payload)
        reparsed.optimizations.size.should eq(1)
        reparsed.optimizations[0].type_url.should eq("type.googleapis.com/test.Hint")
        reparsed.optimizations[0].value.should eq(opt_payload)

        # Mutate enhancement payload in place and re-encode (mirrors set_plan_scope / set_plan_mode)
        updated_payload = Bytes[0x0a, 0x05, 0x74, 0x61, 0x62, 0x6c, 0x65, 0x48, 0x01]
        reparsed.enhancement_value = updated_payload
        mutated_wire = reparsed.to_protobuf

        final_msg = QueryFlow::Substrait::SubstraitPlan.from_protobuf(mutated_wire)
        final_msg.enhancement_type_url.should eq("type.googleapis.com/seql_extension.SeqlExtension")
        final_msg.enhancement_value.should eq(updated_payload)

        # Plan itself still decodes and executes identically
        decoded = QueryFlow::Substrait.from_bytes(mutated_wire, session)
        assert_plans_execute_identically(session, plan, decoded)
      ensure
        tbl.release
      end
    end
  end

  it "decodes DataFusion 54 compound function names, string/pattern functions, SingularOrList, and session UDFs" do
    with_checked_pool do |pool|
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      spans_schema = Arrow::Schema.new([
        Arrow::Field.new("ts", Arrow::DataType.timestamp, nullable: false),
        Arrow::Field.new("service", Arrow::DataType.utf8_view, nullable: true),
        Arrow::Field.new("op", Arrow::DataType.utf8_view, nullable: true),
        Arrow::Field.new("duration_ns", Arrow::DataType.int64, nullable: false),
        Arrow::Field.new("fallback_svc", Arrow::DataType.utf8_view, nullable: false),
      ])
      batch = Arrow::RecordBatch.new(spans_schema, [
        Arrow::Int64Array.from_values([100_i64, 200_i64, 300_i64, 400_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["api-gateway", "auth-service", nil, "api-billing"], pool: pool),
        Arrow::Utf8ViewArray.from_nullable(["GET /users", "POST /login", "GET /health", "GET /invoices"], pool: pool),
        Arrow::Int64Array.from_values([50_i64, 150_i64, 250_i64, 350_i64], pool: pool),
        Arrow::Utf8ViewArray.from_values(["unknown", "unknown", "fallback-svc", "unknown"], pool: pool),
      ] of Arrow::ColumnArray)
      tbl = session.register_batches("spans", spans_schema, [batch])

      session.register_udf("overflow_get_str", returns: Arrow::DataType.utf8_view) do |args, mem_pool|
        col = args[0].as(Arrow::Utf8ViewArray)
        key_raw = args[1]
        key_arr = key_raw.is_a?(Arrow::ConstantArray) ? key_raw.value.as(Arrow::Utf8ViewArray) : key_raw.as(Arrow::Utf8ViewArray)
        key = key_arr[0].not_nil!
        out_vals = Array(String?).new(col.length) { |i| col.null?(i) ? nil : "#{key}=#{col[i]}" }
        Arrow::Utf8ViewArray.from_nullable(out_vals, pool: mem_pool)
      end

      begin
        # Build a DataFusion 54 style plan with `:type_sig` suffixes on every function name
        exts = [
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 1_u32, "and:bool"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 2_u32, "is_not_null:any"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 3_u32, "gt:i64_i64"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 4_u32, "ilike:str_str"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 5_u32, "starts_with:str_str"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 6_u32, "upper:str"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 7_u32, "overflow_get_str:str_str"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 8_u32, "coalesce:str_str"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 9_u32, "regexp_like:str_str"),
        ]

        base_ns = QueryFlow::Substrait::NamedStruct.new(
          ["ts", "service", "op", "duration_ns", "fallback_svc"],
          [
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::PrecisionTimestamp, precision: 9),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::String),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::String),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::I64),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::String),
          ]
        )

        # 3-part DataFusion table name ["sequins", "main", "spans"] resolves via fallback to "spans"
        read_rel = QueryFlow::Substrait::ReadRel.new(base_schema: base_ns, named_table: ["sequins", "main", "spans"])

        # Variadic 3-arg and:bool(is_not_null(service), gt(duration_ns, 40), ilike(op, "get %"))
        cond = QueryFlow::Substrait::ScalarFunctionExpression.new(1_u32, [
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::ScalarFunctionExpression.new(2_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(1)),
            ])
          ),
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::ScalarFunctionExpression.new(3_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(3)),
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::I64, 40_i64)),
            ])
          ),
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::ScalarFunctionExpression.new(4_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(2)),
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::String, "get %")),
            ])
          ),
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::ScalarFunctionExpression.new(5_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(1)),
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::String, "api-")),
            ])
          ),
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::ScalarFunctionExpression.new(9_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(2)),
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::String, "^GET /(users|invoices)$")),
            ])
          ),
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::SingularOrListExpression.new(
              QueryFlow::Substrait::FieldReferenceExpression.new(3),
              [
                QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::I64, 50_i64).as(QueryFlow::Substrait::Expression),
                QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::I64, 350_i64).as(QueryFlow::Substrait::Expression),
              ]
            )
          ),
        ])
        filter_rel = QueryFlow::Substrait::FilterRel.new(read_rel, cond)

        # DataFusion ProjectRel appends expressions after 5 input cols -> indices 5, 6, 7
        proj_rel = QueryFlow::Substrait::ProjectRel.new(
          filter_rel,
          [
            QueryFlow::Substrait::ScalarFunctionExpression.new(6_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(1)),
            ]).as(QueryFlow::Substrait::Expression),
            QueryFlow::Substrait::ScalarFunctionExpression.new(7_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(1)),
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::String, "env")),
            ]).as(QueryFlow::Substrait::Expression),
            QueryFlow::Substrait::ScalarFunctionExpression.new(8_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(1)),
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(4)),
            ]).as(QueryFlow::Substrait::Expression),
          ],
          QueryFlow::Substrait::RelCommon.emit([5, 6, 7])
        )

        root = QueryFlow::Substrait::RelRoot.new(proj_rel, ["svc_upper", "attr_val", "svc_non_null"])
        plan_msg = QueryFlow::Substrait::SubstraitPlan.new(
          extensions: exts,
          relations: [QueryFlow::Substrait::PlanRel.new(root: root)]
        )

        wire = plan_msg.to_protobuf
        decoded = QueryFlow::Substrait.from_bytes(wire, session)
        out = session.collect(decoded)
        begin
          out.size.should eq(1)
          b = out[0]
          b.schema.column_names.should eq(["svc_upper", "attr_val", "svc_non_null"])
          b["svc_upper"].as(Arrow::Utf8ViewArray).to_a.should eq(["API-GATEWAY", "API-BILLING"])
          b["attr_val"].as(Arrow::Utf8ViewArray).to_a.should eq(["env=api-gateway", "env=api-billing"])
          b["svc_non_null"].as(Arrow::Utf8ViewArray).to_a.should eq(["api-gateway", "api-billing"])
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
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      events_schema = Arrow::Schema.new([
        Arrow::Field.new("ts", Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond), nullable: false),
        Arrow::Field.new("status", Arrow::DataType.int32, nullable: false),
        Arrow::Field.new("label", Arrow::DataType.utf8_view, nullable: false),
      ])
      batch = Arrow::RecordBatch.new(events_schema, [
        Arrow::Int64Array.from_values([1_000_000_000_i64, 2_000_000_000_i64, 3_000_000_000_i64, 4_000_000_000_i64], pool: pool, data_type: Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond)),
        Arrow::Int32Array.from_values([1_i32, 2_i32, 2_i32, 2_i32], pool: pool),
        Arrow::Utf8ViewArray.from_values(["ok", "err-1", "err-2", "err-3"], pool: pool),
      ] of Arrow::ColumnArray)
      tbl = session.register_batches("events", events_schema, [batch])

      begin
        # Verify Type::PrecisionTimestamp decoding for official tags 33/34 AND legacy/alt tags 37/38
        [
          {33, 9, Arrow::TimeUnit::Nanosecond, nil},
          {34, 6, Arrow::TimeUnit::Microsecond, "UTC"},
          {37, 9, Arrow::TimeUnit::Nanosecond, nil},
          {38, 3, Arrow::TimeUnit::Millisecond, "UTC"},
        ].each do |field_num, prec, expected_unit, expected_tz|
          sub = QueryFlow::Substrait::ProtoWriter.new
          sub.write_int32_field(1, prec)
          sub.write_int32_field(3, QueryFlow::Substrait::Nullability::Required.value)
          tw = QueryFlow::Substrait::ProtoWriter.new
          tw.write_message_field(field_num, sub.to_slice)
          st = QueryFlow::Substrait::SubstraitType.from_proto(tw.to_slice)
          st.precision.should eq(prec)
          expected_tag = (field_num == 33 || field_num == 37) ? QueryFlow::Substrait::TypeTag::PrecisionTimestamp : QueryFlow::Substrait::TypeTag::PrecisionTimestampTZ
          st.tag.should eq(expected_tag)

          # Verify via EmptyRelation decode_type
          ns = QueryFlow::Substrait::NamedStruct.new(["t"], [st])
          er = QueryFlow::Substrait::ReadRel.new(base_schema: ns, virtual_table: true)
          pm = QueryFlow::Substrait::SubstraitPlan.new(relations: [QueryFlow::Substrait::PlanRel.new(rel: er)])
          lp = QueryFlow::Substrait.from_bytes(pm.to_protobuf, session)
          lp.schema[0].data_type.should eq(Arrow::DataType.timestamp(expected_unit, expected_tz))
        end

        # Verify DataFusion unsigned type variation (=1) & complex base_schema types (Map, List, VarChar, Decimal)
        complex_ns = QueryFlow::Substrait::NamedStruct.new(
          ["u8_col", "vc_col", "dec_col", "list_col", "map_col"],
          [
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::I8, type_variation_reference: 1_u32),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::VarChar, length: 255),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::Decimal, precision: 10, scale: 2),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::List, struct_types: [QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::String)]),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::Map, struct_types: [
              QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::String),
              QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::String),
            ]),
          ]
        )
        complex_read = QueryFlow::Substrait::ReadRel.new(base_schema: complex_ns, virtual_table: true)
        complex_pm = QueryFlow::Substrait::SubstraitPlan.new(relations: [QueryFlow::Substrait::PlanRel.new(rel: complex_read)])
        complex_lp = QueryFlow::Substrait.from_bytes(complex_pm.to_protobuf, session)
        complex_lp.schema[0].data_type.should eq(Arrow::DataType.uint8)
        complex_lp.schema[1].data_type.should eq(Arrow::DataType.utf8_view)
        complex_lp.schema[2].data_type.should eq(Arrow::DataType.float64)
        complex_lp.schema[3].data_type.should eq(Arrow::DataType.binary_view)
        complex_lp.schema[4].data_type.should eq(Arrow::DataType.binary_view)

        # Verify PrecisionTimestamp (ns) literal in ReadRel.best_effort_filter + ReadRel.filter
        # + FetchRel using Substrait 0.63 offset_expr (field 5) & count_expr (field 6)
        exts = [
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 1_u32, "gte:pts_pts"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 2_u32, "equal:i32_i32"),
        ]
        base_ns = QueryFlow::Substrait::NamedStruct.new(
          ["ts", "status", "label"],
          [
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::PrecisionTimestamp, precision: 9),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::I32),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::VarChar, length: 255),
          ]
        )
        ts_filter = QueryFlow::Substrait::ScalarFunctionExpression.new(1_u32, [
          QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(0)),
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::LiteralExpression.new(
              QueryFlow::Substrait::LiteralKind::PrecisionTimestamp,
              2_000_000_000_i64,
              precision: 9
            )
          ),
        ])
        status_filter = QueryFlow::Substrait::ScalarFunctionExpression.new(2_u32, [
          QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(1)),
          QueryFlow::Substrait::FunctionArgument.new(
            value: QueryFlow::Substrait::LiteralExpression.new(
              QueryFlow::Substrait::LiteralKind::I32,
              2_i32
            )
          ),
        ])
        read_rel = QueryFlow::Substrait::ReadRel.new(
          base_schema: base_ns,
          named_table: ["main", "events"],
          filter: status_filter,
          best_effort_filter: ts_filter
        )

        # Manually encode Substrait 0.63 FetchRel with offset_expr (field 5 = 1) and count_expr (field 6 = 1)
        fetch_inner = QueryFlow::Substrait::ProtoWriter.new
        fetch_inner.write_message_field(1, QueryFlow::Substrait::RelCommon.direct.to_proto)
        fetch_inner.write_message_field(2, read_rel.to_proto)
        fetch_inner.write_message_field(5, QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::I64, 1_i64).to_proto)
        fetch_inner.write_message_field(6, QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::I64, 1_i64).to_proto)
        fetch_outer = QueryFlow::Substrait::ProtoWriter.new
        fetch_outer.write_message_field(3, fetch_inner.to_slice)
        fetch_rel = QueryFlow::Substrait::Rel.from_proto(fetch_outer.to_slice)

        # DataFusion ProjectRel mixing an input column (index 2 = label) and an appended expression (index 3 = ts)
        proj_rel = QueryFlow::Substrait::ProjectRel.new(
          fetch_rel,
          [QueryFlow::Substrait::FieldReferenceExpression.new(0).as(QueryFlow::Substrait::Expression)],
          QueryFlow::Substrait::RelCommon.emit([2, 3])
        )
        root = QueryFlow::Substrait::RelRoot.new(proj_rel, ["error_label", "event_ts"])
        plan_msg = QueryFlow::Substrait::SubstraitPlan.new(
          extensions: exts,
          relations: [QueryFlow::Substrait::PlanRel.new(root: root)]
        )

        decoded = QueryFlow::Substrait.from_bytes(plan_msg.to_protobuf, session)
        batches = session.collect(decoded)
        begin
          col_names, col_types, rows = collect_rows_as_strings(batches)
          col_names.should eq(["error_label", "event_ts"])
          col_types.should eq([
            Arrow::DataType.utf8_view,
            Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond),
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
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      batch = Arrow::RecordBatch.new(sales_schema, [
        Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["east", "west", "east", "west"], pool: pool),
        Arrow::Float64Array.from_nullable([10.0, 100.0, 30.0, 200.0], pool: pool),
        Arrow::Int64Array.from_values([2_i64, 1_i64, 4_i64, 3_i64], pool: pool),
        Arrow::BooleanArray.from_values([true, false, false, true], pool: pool),
      ] of Arrow::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        exts = [
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 1_u32, "count:any"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 2_u32, "sum:i64"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 3_u32, "approx_percentile_cont:fp64_fp64"),
          QueryFlow::Substrait::SimpleExtensionDeclaration.for_function(1_u32, 4_u32, "equal:bool_bool"),
        ]

        base_ns = QueryFlow::Substrait::NamedStruct.new(
          ["ts", "region", "amount", "qty", "active"],
          [
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::PrecisionTimestamp, precision: 9),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::String),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::FP64),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::I64),
            QueryFlow::Substrait::SubstraitType.new(QueryFlow::Substrait::TypeTag::Boolean),
          ]
        )
        read_rel = QueryFlow::Substrait::ReadRel.new(base_schema: base_ns, named_table: ["sales"])

        # Substrait v0.50+ style: grouping_expressions on AggregateRel (field 5) referenced by expression_references (field 2)
        grouping = QueryFlow::Substrait::AggregateGrouping.new(
          grouping_expressions: [] of QueryFlow::Substrait::Expression,
          expression_references: [0]
        )
        active_filter = QueryFlow::Substrait::ScalarFunctionExpression.new(4_u32, [
          QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(4)),
          QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::Boolean, true)),
        ])

        measures = [
          # count:any with 0 args -> CountAll
          QueryFlow::Substrait::AggregateMeasure.new(
            QueryFlow::Substrait::AggregateFunction.new(1_u32, [] of QueryFlow::Substrait::FunctionArgument)
          ),
          # sum:i64(qty) FILTER (WHERE active = true)
          QueryFlow::Substrait::AggregateMeasure.new(
            QueryFlow::Substrait::AggregateFunction.new(2_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(3)),
            ]),
            filter: active_filter
          ),
          # approx_percentile_cont:fp64_fp64(amount, 0.95) -> mapped gracefully
          QueryFlow::Substrait::AggregateMeasure.new(
            QueryFlow::Substrait::AggregateFunction.new(3_u32, [
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::FieldReferenceExpression.new(2)),
              QueryFlow::Substrait::FunctionArgument.new(value: QueryFlow::Substrait::LiteralExpression.new(QueryFlow::Substrait::LiteralKind::FP64, 0.95)),
            ])
          ),
        ]

        # Emit reorders columns: [0: region, 2: active_qty, 1: total_rows, 3: p95_amt]
        agg_rel = QueryFlow::Substrait::AggregateRel.new(
          input: read_rel,
          groupings: [grouping],
          measures: measures,
          grouping_expressions: [QueryFlow::Substrait::FieldReferenceExpression.new(1).as(QueryFlow::Substrait::Expression)],
          common: QueryFlow::Substrait::RelCommon.emit([0, 2, 1, 3])
        )
        sort_rel = QueryFlow::Substrait::SortRel.new(
          agg_rel,
          [QueryFlow::Substrait::SortField.new(QueryFlow::Substrait::FieldReferenceExpression.new(0), QueryFlow::Substrait::SortDirection::AscNullsLast)]
        )
        # RelRoot.names applies aliases onto a non-Projection root (SortRel)
        root = QueryFlow::Substrait::RelRoot.new(sort_rel, ["region", "active_qty", "total_rows", "p95_amt"])
        plan_msg = QueryFlow::Substrait::SubstraitPlan.new(
          extensions: exts,
          relations: [QueryFlow::Substrait::PlanRel.new(root: root)]
        )

        decoded = QueryFlow::Substrait.from_bytes(plan_msg.to_protobuf, session)
        out = session.collect(decoded)
        begin
          out.size.should eq(1)
          b = out[0]
          b.schema.column_names.should eq(["region", "active_qty", "total_rows", "p95_amt"])
          b["region"].as(Arrow::Utf8ViewArray).to_a.should eq(["east", "west"])
          b["active_qty"].as(Arrow::Int64Array).to_a.should eq([2_i64, 3_i64])
          b["total_rows"].as(Arrow::Int64Array).to_a.should eq([2_i64, 2_i64])
          b["p95_amt"].as(Arrow::Float64Array).to_a.should eq([29.0, 195.0])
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
    vc = QueryFlow::Substrait::ProtoWriter.new
    vc.write_string_field_always(1, "hello")
    vc.write_uint32_field(2, 16_u32)
    w = QueryFlow::Substrait::ProtoWriter.new
    w.write_message_field(22, vc.to_slice)
    lit_vc = QueryFlow::Substrait::LiteralExpression.from_proto_inner(w.to_slice)
    lit_vc.kind.should eq(QueryFlow::Substrait::LiteralKind::VarChar)
    lit_vc.value.should eq("hello")

    # FixedChar (field 21)
    w2 = QueryFlow::Substrait::ProtoWriter.new
    w2.write_string_field_always(21, "abc")
    lit_fc = QueryFlow::Substrait::LiteralExpression.from_proto_inner(w2.to_slice)
    lit_fc.kind.should eq(QueryFlow::Substrait::LiteralKind::FixedChar)
    lit_fc.value.should eq("abc")

    # Decimal (field 24): 12345 with scale 2 -> 123.45
    raw_dec = Bytes.new(16, 0_u8)
    IO::ByteFormat::LittleEndian.encode(12345_i64, raw_dec[0, 8])
    dec = QueryFlow::Substrait::ProtoWriter.new
    dec.write_bytes_field_always(1, raw_dec)
    dec.write_int32_field(2, 10)
    dec.write_int32_field(3, 2)
    w3 = QueryFlow::Substrait::ProtoWriter.new
    w3.write_message_field(24, dec.to_slice)
    lit_dec = QueryFlow::Substrait::LiteralExpression.from_proto_inner(w3.to_slice)
    lit_dec.kind.should eq(QueryFlow::Substrait::LiteralKind::Decimal)
    lit_dec.value.as(Float64).should be_close(123.45, 1e-9)

    # IntervalDayToSecond (field 20): 1 day + 5 seconds + 500 ms (precision 3)
    iv = QueryFlow::Substrait::ProtoWriter.new
    iv.write_int32_field(1, 1)
    iv.write_int32_field(2, 5)
    iv.write_int64_field(4, 500_i64)
    iv.write_int32_field(5, 3)
    w4 = QueryFlow::Substrait::ProtoWriter.new
    w4.write_message_field(20, iv.to_slice)
    lit_iv = QueryFlow::Substrait::LiteralExpression.from_proto_inner(w4.to_slice)
    lit_iv.kind.should eq(QueryFlow::Substrait::LiteralKind::IntervalDayToSecond)
    lit_iv.value.should eq(86_405_500_000_000_i64)

    # EmptyList (field 31) and EmptyMap (field 32)
    w5 = QueryFlow::Substrait::ProtoWriter.new
    w5.write_message_field(31, Bytes.empty)
    QueryFlow::Substrait::LiteralExpression.from_proto_inner(w5.to_slice).kind.should eq(QueryFlow::Substrait::LiteralKind::EmptyList)

    w6 = QueryFlow::Substrait::ProtoWriter.new
    w6.write_message_field(32, Bytes.empty)
    QueryFlow::Substrait::LiteralExpression.from_proto_inner(w6.to_slice).kind.should eq(QueryFlow::Substrait::LiteralKind::EmptyMap)

    # FieldReference with root_reference (field 4), legacy empty field 3, and outer_reference (field 5)
    fr_outer = QueryFlow::Substrait::FieldReferenceExpression.new(3, root_reference: false, outer_reference_steps: 2_u32)
    fr_decoded = QueryFlow::Substrait::Expression.from_proto(fr_outer.to_proto).as(QueryFlow::Substrait::FieldReferenceExpression)
    fr_decoded.field_index.should eq(3)
    fr_decoded.outer_reference_steps.should eq(2_u32)
  end

  it "round-trips SetOp (UNION, UNION ALL, INTERSECT, INTERSECT ALL, EXCEPT, EXCEPT ALL) via SetRel" do
    with_checked_pool do |pool|
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      item_schema = Arrow::Schema.new([
        Arrow::Field.new("k", Arrow::DataType.utf8_view, nullable: false),
        Arrow::Field.new("v", Arrow::DataType.int64, nullable: false),
      ])
      b_left = Arrow::RecordBatch.new(item_schema, [
        Arrow::Utf8ViewArray.from_values(["a", "b", "b", "c"], pool: pool),
        Arrow::Int64Array.from_values([1_i64, 2_i64, 2_i64, 3_i64], pool: pool),
      ] of Arrow::ColumnArray)
      b_right = Arrow::RecordBatch.new(item_schema, [
        Arrow::Utf8ViewArray.from_values(["b", "b", "d"], pool: pool),
        Arrow::Int64Array.from_values([2_i64, 2_i64, 4_i64], pool: pool),
      ] of Arrow::ColumnArray)
      t_left = session.register_batches("left_items", item_schema, [b_left])
      t_right = session.register_batches("right_items", item_schema, [b_right])

      begin
        [
          {"SELECT k, v FROM left_items UNION SELECT k, v FROM right_items ORDER BY k ASC, v ASC", QueryFlow::Substrait::SubstraitSetOp::UnionDistinct},
          {"SELECT k, v FROM left_items UNION ALL SELECT k, v FROM right_items ORDER BY k ASC, v ASC", QueryFlow::Substrait::SubstraitSetOp::UnionAll},
          {"SELECT k, v FROM left_items INTERSECT SELECT k, v FROM right_items ORDER BY k ASC, v ASC", QueryFlow::Substrait::SubstraitSetOp::IntersectionPrimary},
          {"SELECT k, v FROM left_items INTERSECT ALL SELECT k, v FROM right_items ORDER BY k ASC, v ASC", QueryFlow::Substrait::SubstraitSetOp::IntersectionMultisetAll},
          {"SELECT k, v FROM left_items EXCEPT SELECT k, v FROM right_items ORDER BY k ASC, v ASC", QueryFlow::Substrait::SubstraitSetOp::MinusPrimary},
          {"SELECT k, v FROM left_items EXCEPT ALL SELECT k, v FROM right_items ORDER BY k ASC, v ASC", QueryFlow::Substrait::SubstraitSetOp::MinusPrimaryAll},
        ].each do |sql, expected_op|
          original = session.sql(sql).build
          msg = QueryFlow::Substrait.to_plan_message(original)
          wire = msg.to_protobuf
          reparsed = QueryFlow::Substrait::SubstraitPlan.from_protobuf(wire)

          # Verify SortRel -> SetRel structure on wire
          sort_rel = reparsed.relations[0].root.not_nil!.input.as(QueryFlow::Substrait::SortRel)
          set_rel = sort_rel.input.as(QueryFlow::Substrait::SetRel)
          set_rel.op.should eq(expected_op)
          set_rel.inputs.size.should eq(2)

          decoded = QueryFlow::Substrait.from_bytes(wire, session)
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
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      s1 = Arrow::Schema.new([
        Arrow::Field.new("a", Arrow::DataType.utf8_view, nullable: false),
      ])
      s2 = Arrow::Schema.new([
        Arrow::Field.new("b", Arrow::DataType.int64, nullable: false),
      ])
      b1 = Arrow::RecordBatch.new(s1, [
        Arrow::Utf8ViewArray.from_values(["x", "y", "x"], pool: pool),
      ] of Arrow::ColumnArray)
      b2 = Arrow::RecordBatch.new(s2, [
        Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool),
      ] of Arrow::ColumnArray)
      t1 = session.register_batches("lhs", s1, [b1])
      t2 = session.register_batches("rhs", s2, [b2])

      begin
        # CROSS JOIN
        cross_sql = "SELECT lhs.a, rhs.b FROM lhs CROSS JOIN rhs ORDER BY a ASC, b ASC"
        cross_plan = session.sql(cross_sql).build
        cross_wire = QueryFlow::Substrait.to_bytes(cross_plan)
        cross_msg = QueryFlow::Substrait::SubstraitPlan.from_protobuf(cross_wire)
        # SortRel -> ProjectRel -> CrossRel
        sort_rel = cross_msg.relations[0].root.not_nil!.input.as(QueryFlow::Substrait::SortRel)
        proj_rel = sort_rel.input.as(QueryFlow::Substrait::ProjectRel)
        proj_rel.input.should be_a(QueryFlow::Substrait::CrossRel)

        cross_decoded = QueryFlow::Substrait.from_bytes(cross_wire, session)
        assert_plans_execute_identically(session, cross_plan, cross_decoded)

        # SELECT DISTINCT
        distinct_sql = "SELECT DISTINCT a FROM lhs ORDER BY a ASC"
        distinct_plan = session.sql(distinct_sql).build
        distinct_wire = QueryFlow::Substrait.to_bytes(distinct_plan)
        distinct_decoded = QueryFlow::Substrait.from_bytes(distinct_wire, session)
        distinct_decoded.as(QueryFlow::Plan::Sort).input.should be_a(QueryFlow::Plan::Distinct)
        assert_plans_execute_identically(session, distinct_plan, distinct_decoded)
      ensure
        t1.release
        t2.release
      end
    end
  end

  it "round-trips Window functions (ROW_NUMBER, RANK, SUM/MIN/MAX with ROWS/RANGE frames, LAG/LEAD defaults)" do
    with_checked_pool do |pool|
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      batch = Arrow::RecordBatch.new(sales_schema, [
        Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["east", "east", "east", "west", "west"], pool: pool),
        Arrow::Float64Array.from_nullable([10.0, 20.0, 50.0, 5.0, 15.0], pool: pool),
        Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64, 1_i64, 2_i64], pool: pool),
        Arrow::BooleanArray.from_values([true, true, true, true, true], pool: pool),
      ] of Arrow::ColumnArray)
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
        wire = QueryFlow::Substrait.to_bytes(original)
        reparsed = QueryFlow::Substrait::SubstraitPlan.from_protobuf(wire)

        # Verify WindowFunctionExpressions exist in wire protobuf
        found_window_expr = false
        rel : QueryFlow::Substrait::Rel? = reparsed.relations[0].root.not_nil!.input
        while r = rel
          case r
          when QueryFlow::Substrait::ProjectRel
            if r.expressions.any?(&.is_a?(QueryFlow::Substrait::WindowFunctionExpression))
              found_window_expr = true
              break
            end
            rel = r.input
          when QueryFlow::Substrait::SortRel
            rel = r.input
          else
            break
          end
        end
        found_window_expr.should be_true

        decoded = QueryFlow::Substrait.from_bytes(wire, session)
        assert_plans_execute_identically(session, original, decoded)
      ensure
        tbl.release
      end
    end
  end

  it "round-trips SELECT without FROM, LIKE/ILIKE, IN lists, and statistical/sketch aggregates" do
    with_checked_pool do |pool|
      session = QueryFlow::Session.new(QueryFlow::RuntimeEnv.new(memory_pool: pool))
      batch = Arrow::RecordBatch.new(sales_schema, [
        Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool, data_type: Arrow::DataType.timestamp),
        Arrow::Utf8ViewArray.from_nullable(["us-east", "us-west", "eu-west", "us-east", "ap-south"], pool: pool),
        Arrow::Float64Array.from_nullable([10.0, 20.0, 30.0, 40.0, 50.0], pool: pool),
        Arrow::Int64Array.from_values([1_i64, 2_i64, 1_i64, 3_i64, 2_i64], pool: pool),
        Arrow::BooleanArray.from_values([true, true, true, true, true], pool: pool),
      ] of Arrow::ColumnArray)
      tbl = session.register_batches("sales", sales_schema, [batch])

      begin
        # SELECT without FROM
        no_from = session.sql("SELECT 40 + 2 AS answer, 'ok' AS status").build
        no_from_rt = QueryFlow::Substrait.from_bytes(QueryFlow::Substrait.to_bytes(no_from), session)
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
        agg_rt = QueryFlow::Substrait.from_bytes(QueryFlow::Substrait.to_bytes(agg_plan), session)
        assert_plans_execute_identically(session, agg_plan, agg_rt)
      ensure
        tbl.release
      end
    end
  end

  it "uses official Substrait algebra.proto SetRel.SetOp wire enum values" do
    QueryFlow::Substrait::SubstraitSetOp::Unspecified.value.should eq(0)
    QueryFlow::Substrait::SubstraitSetOp::MinusPrimary.value.should eq(1)
    QueryFlow::Substrait::SubstraitSetOp::MinusMultiset.value.should eq(2)
    QueryFlow::Substrait::SubstraitSetOp::IntersectionPrimary.value.should eq(3)
    QueryFlow::Substrait::SubstraitSetOp::IntersectionMultiset.value.should eq(4)
    QueryFlow::Substrait::SubstraitSetOp::UnionDistinct.value.should eq(5)
    QueryFlow::Substrait::SubstraitSetOp::UnionAll.value.should eq(6)
    QueryFlow::Substrait::SubstraitSetOp::MinusPrimaryAll.value.should eq(7)
    QueryFlow::Substrait::SubstraitSetOp::IntersectionMultisetAll.value.should eq(8)
  end
end
