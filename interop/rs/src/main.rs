use anyhow::{anyhow, bail, Context, Result};
use prost::Message;
use std::collections::{HashMap, HashSet};
use std::env;
use std::fs;
use std::path::Path;

use substrait::proto::aggregate_rel::{Grouping, Measure};
use substrait::proto::expression::field_reference::{ReferenceType, RootType};
use substrait::proto::expression::literal::LiteralType;
use substrait::proto::expression::reference_segment::{self, StructField};
use substrait::proto::expression::{FieldReference, Literal, ReferenceSegment, RexType, ScalarFunction};
use substrait::proto::extensions::simple_extension_declaration::{ExtensionFunction, MappingType};
use substrait::proto::extensions::{SimpleExtensionDeclaration, SimpleExtensionUrn};
use substrait::proto::function_argument::ArgType;
use substrait::proto::join_rel::JoinType;
use substrait::proto::plan_rel::RelType as PlanRelType;
use substrait::proto::read_rel::{NamedTable, ReadType};
use substrait::proto::rel::RelType;
use substrait::proto::rel_common::{Direct, Emit, EmitKind};
use substrait::proto::set_rel::SetOp;
use substrait::proto::sort_field::{SortDirection, SortKind};
use substrait::proto::r#type::{self, Nullability};
use substrait::proto::{
    AggregateFunction, AggregateRel, AggregationPhase, Expression, FetchRel, FilterRel,
    FunctionArgument, JoinRel, NamedStruct, Plan, PlanRel, ProjectRel, ReadRel, Rel, RelCommon,
    RelRoot, SortField, SortRel, Type, Version,
};

// ---------------------------------------------------------------------------
// Direction 1: Verify Crystal-serialized Substrait protobuf plans
// ---------------------------------------------------------------------------

fn collect_rel_tree(rel: &Rel, kinds: &mut Vec<&'static str>, read_tables: &mut Vec<Vec<String>>) {
    let Some(rt) = &rel.rel_type else {
        kinds.push("Empty");
        return;
    };
    match rt {
        RelType::Read(r) => {
            kinds.push("ReadRel");
            if let Some(ReadType::NamedTable(nt)) = &r.read_type {
                read_tables.push(nt.names.clone());
            }
        }
        RelType::Filter(f) => {
            kinds.push("FilterRel");
            if let Some(inp) = &f.input {
                collect_rel_tree(inp, kinds, read_tables);
            }
        }
        RelType::Project(p) => {
            kinds.push("ProjectRel");
            if let Some(inp) = &p.input {
                collect_rel_tree(inp, kinds, read_tables);
            }
        }
        RelType::Aggregate(a) => {
            kinds.push("AggregateRel");
            if let Some(inp) = &a.input {
                collect_rel_tree(inp, kinds, read_tables);
            }
        }
        RelType::Join(j) => {
            kinds.push("JoinRel");
            if let Some(l) = &j.left {
                collect_rel_tree(l, kinds, read_tables);
            }
            if let Some(r) = &j.right {
                collect_rel_tree(r, kinds, read_tables);
            }
        }
        RelType::Sort(s) => {
            kinds.push("SortRel");
            if let Some(inp) = &s.input {
                collect_rel_tree(inp, kinds, read_tables);
            }
        }
        RelType::Fetch(f) => {
            kinds.push("FetchRel");
            if let Some(inp) = &f.input {
                collect_rel_tree(inp, kinds, read_tables);
            }
        }
        RelType::Set(s) => {
            kinds.push("SetRel");
            for inp in &s.inputs {
                collect_rel_tree(inp, kinds, read_tables);
            }
        }
        _ => kinds.push("OtherRel"),
    }
}

fn find_first_rel<'a, F>(rel: &'a Rel, pred: &F) -> Option<&'a RelType>
where
    F: Fn(&RelType) -> bool,
{
    let rt = rel.rel_type.as_ref()?;
    if pred(rt) {
        return Some(rt);
    }
    match rt {
        RelType::Filter(f) => f.input.as_deref().and_then(|i| find_first_rel(i, pred)),
        RelType::Project(p) => p.input.as_deref().and_then(|i| find_first_rel(i, pred)),
        RelType::Aggregate(a) => a.input.as_deref().and_then(|i| find_first_rel(i, pred)),
        RelType::Sort(s) => s.input.as_deref().and_then(|i| find_first_rel(i, pred)),
        RelType::Fetch(f) => f.input.as_deref().and_then(|i| find_first_rel(i, pred)),
        RelType::Join(j) => j
            .left
            .as_deref()
            .and_then(|l| find_first_rel(l, pred))
            .or_else(|| j.right.as_deref().and_then(|r| find_first_rel(r, pred))),
        RelType::Set(s) => s.inputs.iter().find_map(|i| find_first_rel(i, pred)),
        _ => None,
    }
}

fn plan_function_map(plan: &Plan) -> HashMap<u32, String> {
    let mut map = HashMap::new();
    for ext in &plan.extensions {
        if let Some(MappingType::ExtensionFunction(ef)) = &ext.mapping_type {
            map.insert(ef.function_anchor, ef.name.clone());
        }
    }
    map
}

fn extract_i64_literal(expr: &Option<Box<Expression>>) -> Option<i64> {
    let e = expr.as_ref()?;
    if let Some(RexType::Literal(lit)) = &e.rex_type {
        if let Some(LiteralType::I64(v)) = &lit.literal_type {
            return Some(*v);
        }
    }
    None
}

fn decode_plan(path: &Path) -> Result<(Plan, RelRoot)> {
    let bytes = fs::read(path).with_context(|| format!("reading {:?}", path))?;
    let plan = Plan::decode(bytes.as_slice())
        .with_context(|| format!("substrait::proto::Plan::decode failed for {:?}", path))?;
    let ver = plan
        .version
        .as_ref()
        .ok_or_else(|| anyhow!("{:?} missing Version", path))?;
    if ver.producer != "queryflow-0.1.0" {
        bail!("{:?} unexpected producer: {:?}", path, ver.producer);
    }
    if plan.relations.len() != 1 {
        bail!("{:?} expected 1 PlanRel, got {}", path, plan.relations.len());
    }
    let root = match &plan.relations[0].rel_type {
        Some(PlanRelType::Root(r)) => r.clone(),
        other => bail!("{:?} expected PlanRel::Root, got {:?}", path, other),
    };
    Ok((plan, root))
}

fn cmd_verify_crystal(dir: &Path) -> Result<()> {
    // 1. ReadRel + FilterRel + ProjectRel
    {
        let (plan, root) = decode_plan(&dir.join("crystal_filter_project.pb"))?;
        if root.names != vec!["region", "total"] {
            bail!("filter_project root names mismatch: {:?}", root.names);
        }
        let fn_names: HashSet<String> = plan_function_map(&plan).into_values().collect();
        for req in ["gt", "is_not_null", "and", "multiply", "add"] {
            if !fn_names.contains(req) {
                bail!("filter_project missing extension function '{}': {:?}", req, fn_names);
            }
        }
        if plan.extension_urns.is_empty() {
            bail!("filter_project missing extension_urns");
        }
        let top = root.input.as_ref().ok_or_else(|| anyhow!("missing root.input"))?;
        let mut kinds = Vec::new();
        let mut tables = Vec::new();
        collect_rel_tree(top, &mut kinds, &mut tables);
        if kinds != vec!["ProjectRel", "FilterRel", "ReadRel"] {
            bail!("filter_project rel tree mismatch: {:?}", kinds);
        }
        if tables.len() != 1 || tables[0].last().map(|s| s.as_str()) != Some("sales") {
            bail!("filter_project ReadRel table mismatch: {:?}", tables);
        }
        // Inspect ReadRel base_schema & FilterRel condition
        let Some(RelType::Read(read)) = find_first_rel(top, &|rt| matches!(rt, RelType::Read(_))) else {
            bail!("filter_project missing ReadRel");
        };
        let bs = read.base_schema.as_ref().ok_or_else(|| anyhow!("ReadRel missing base_schema"))?;
        if bs.names != vec!["region", "amount", "qty", "active"] {
            bail!("filter_project ReadRel base_schema names mismatch: {:?}", bs.names);
        }
        let Some(RelType::Filter(filt)) = find_first_rel(top, &|rt| matches!(rt, RelType::Filter(_))) else {
            bail!("filter_project missing FilterRel");
        };
        if filt.condition.is_none() {
            bail!("filter_project FilterRel missing condition");
        }
    }

    // 2. ReadRel + AggregateRel + FilterRel(HAVING) + ProjectRel + SortRel
    {
        let (plan, root) = decode_plan(&dir.join("crystal_aggregate.pb"))?;
        if root.names != vec!["region", "sum_amt", "row_cnt", "avg_amt"] {
            bail!("aggregate root names mismatch: {:?}", root.names);
        }
        let fn_names: HashSet<String> = plan_function_map(&plan).into_values().collect();
        for req in ["sum", "count", "avg", "gte"] {
            if !fn_names.contains(req) {
                bail!("aggregate missing extension function '{}': {:?}", req, fn_names);
            }
        }
        let top = root.input.as_ref().ok_or_else(|| anyhow!("missing root.input"))?;
        let mut kinds = Vec::new();
        let mut tables = Vec::new();
        collect_rel_tree(top, &mut kinds, &mut tables);
        for required in ["SortRel", "ProjectRel", "FilterRel", "AggregateRel", "ReadRel"] {
            if !kinds.contains(&required) {
                bail!("aggregate tree {:?} missing {}", kinds, required);
            }
        }
        let Some(RelType::Aggregate(agg)) = find_first_rel(top, &|rt| matches!(rt, RelType::Aggregate(_))) else {
            bail!("aggregate missing AggregateRel");
        };
        if agg.groupings.len() != 1 || agg.groupings[0].expression_references != vec![0] {
            bail!("aggregate groupings mismatch: {:?}", agg.groupings);
        }
        if agg.grouping_expressions.len() != 1 {
            bail!("aggregate grouping_expressions count mismatch: {}", agg.grouping_expressions.len());
        }
        if agg.measures.len() != 3 {
            bail!("aggregate measures count mismatch: expected 3, got {}", agg.measures.len());
        }
    }

    // 3. ReadRel + ProjectRel + SortRel + FetchRel
    {
        let (_plan, root) = decode_plan(&dir.join("crystal_sort_fetch.pb"))?;
        if root.names != vec!["region", "amount", "qty"] {
            bail!("sort_fetch root names mismatch: {:?}", root.names);
        }
        let top = root.input.as_ref().ok_or_else(|| anyhow!("missing root.input"))?;
        let mut kinds = Vec::new();
        let mut tables = Vec::new();
        collect_rel_tree(top, &mut kinds, &mut tables);
        for required in ["FetchRel", "SortRel", "ProjectRel", "ReadRel"] {
            if !kinds.contains(&required) {
                bail!("sort_fetch tree {:?} missing {}", kinds, required);
            }
        }
        let Some(RelType::Fetch(fetch)) = find_first_rel(top, &|rt| matches!(rt, RelType::Fetch(_))) else {
            bail!("sort_fetch missing FetchRel");
        };
        if extract_i64_literal(&fetch.offset_expr) != Some(1) {
            bail!("FetchRel offset_expr mismatch: {:?}", fetch.offset_expr);
        }
        if extract_i64_literal(&fetch.count_expr) != Some(3) {
            bail!("FetchRel count_expr mismatch: {:?}", fetch.count_expr);
        }
        let Some(RelType::Sort(sort)) = find_first_rel(top, &|rt| matches!(rt, RelType::Sort(_))) else {
            bail!("sort_fetch missing SortRel");
        };
        if sort.sorts.len() != 2 {
            bail!("SortRel expected 2 sort fields, got {}", sort.sorts.len());
        }
        let dir0 = sort.sorts[0].sort_kind.as_ref();
        let dir1 = sort.sorts[1].sort_kind.as_ref();
        if !matches!(dir0, Some(SortKind::Direction(d)) if *d == SortDirection::DescNullsFirst as i32 || *d == SortDirection::DescNullsLast as i32) {
            bail!("SortRel[0] expected DESC, got {:?}", dir0);
        }
        if !matches!(dir1, Some(SortKind::Direction(d)) if *d == SortDirection::AscNullsFirst as i32 || *d == SortDirection::AscNullsLast as i32) {
            bail!("SortRel[1] expected ASC, got {:?}", dir1);
        }
    }

    // 4. JoinRel (Inner) + ProjectRel + SortRel
    {
        let (plan, root) = decode_plan(&dir.join("crystal_join.pb"))?;
        if root.names != vec!["order_id", "name", "total"] {
            bail!("join root names mismatch: {:?}", root.names);
        }
        let fn_names: HashSet<String> = plan_function_map(&plan).into_values().collect();
        if !fn_names.contains("equal") {
            bail!("join missing 'equal' extension function: {:?}", fn_names);
        }
        let top = root.input.as_ref().ok_or_else(|| anyhow!("missing root.input"))?;
        let mut kinds = Vec::new();
        let mut tables = Vec::new();
        collect_rel_tree(top, &mut kinds, &mut tables);
        for required in ["SortRel", "ProjectRel", "JoinRel", "ReadRel"] {
            if !kinds.contains(&required) {
                bail!("join tree {:?} missing {}", kinds, required);
            }
        }
        if tables.len() != 2 {
            bail!("join expected 2 ReadRel tables, got {:?}", tables);
        }
        let Some(RelType::Join(join)) = find_first_rel(top, &|rt| matches!(rt, RelType::Join(_))) else {
            bail!("join missing JoinRel");
        };
        if join.r#type != JoinType::Inner as i32 {
            bail!("JoinRel expected Inner ({}), got {}", JoinType::Inner as i32, join.r#type);
        }
        if join.expression.is_none() {
            bail!("JoinRel missing join expression");
        }
    }

    // 5. SetRel (UNION ALL)
    {
        let (_plan, root) = decode_plan(&dir.join("crystal_set_union.pb"))?;
        if root.names != vec!["region", "amount"] {
            bail!("set_union root names mismatch: {:?}", root.names);
        }
        let top = root.input.as_ref().ok_or_else(|| anyhow!("missing root.input"))?;
        let mut kinds = Vec::new();
        let mut tables = Vec::new();
        collect_rel_tree(top, &mut kinds, &mut tables);
        if !kinds.contains(&"SetRel") {
            bail!("set_union tree {:?} missing SetRel", kinds);
        }
        let Some(RelType::Set(set_rel)) = find_first_rel(top, &|rt| matches!(rt, RelType::Set(_))) else {
            bail!("set_union missing SetRel");
        };
        if set_rel.op != SetOp::UnionAll as i32 {
            bail!("SetRel expected UnionAll ({}), got {}", SetOp::UnionAll as i32, set_rel.op);
        }
        if set_rel.inputs.len() != 2 {
            bail!("SetRel expected 2 inputs, got {}", set_rel.inputs.len());
        }
        if tables.len() != 2 {
            bail!("set_union expected 2 ReadRel tables, got {:?}", tables);
        }
    }

    println!("OK verify_crystal (5 plans covering Read/Filter/Project/Aggregate/Join/Sort/Fetch/SetRel decoded & verified by substrait::proto::Plan)");
    Ok(())
}

// ---------------------------------------------------------------------------
// Direction 2: Construct official substrait::proto::Plan protobufs for Crystal
// ---------------------------------------------------------------------------

fn direct_common() -> Option<RelCommon> {
    Some(RelCommon {
        emit_kind: Some(EmitKind::Direct(Direct {})),
        ..Default::default()
    })
}

fn emit_common(mapping: Vec<i32>) -> Option<RelCommon> {
    Some(RelCommon {
        emit_kind: Some(EmitKind::Emit(Emit {
            output_mapping: mapping,
        })),
        ..Default::default()
    })
}

fn ty_bool(nullable: bool) -> Type {
    let n = if nullable { Nullability::Nullable } else { Nullability::Required } as i32;
    Type {
        kind: Some(r#type::Kind::Bool(r#type::Boolean {
            type_variation_reference: 0,
            nullability: n,
        })),
    }
}

fn ty_i64(nullable: bool) -> Type {
    let n = if nullable { Nullability::Nullable } else { Nullability::Required } as i32;
    Type {
        kind: Some(r#type::Kind::I64(r#type::I64 {
            type_variation_reference: 0,
            nullability: n,
        })),
    }
}

fn ty_fp64(nullable: bool) -> Type {
    let n = if nullable { Nullability::Nullable } else { Nullability::Required } as i32;
    Type {
        kind: Some(r#type::Kind::Fp64(r#type::Fp64 {
            type_variation_reference: 0,
            nullability: n,
        })),
    }
}

fn ty_string(nullable: bool) -> Type {
    let n = if nullable { Nullability::Nullable } else { Nullability::Required } as i32;
    Type {
        kind: Some(r#type::Kind::String(r#type::String {
            type_variation_reference: 0,
            nullability: n,
        })),
    }
}

fn field_ref(index: i32) -> Expression {
    Expression {
        rex_type: Some(RexType::Selection(Box::new(FieldReference {
            reference_type: Some(ReferenceType::DirectReference(ReferenceSegment {
                reference_type: Some(reference_segment::ReferenceType::StructField(Box::new(
                    StructField {
                        field: index,
                        child: None,
                    },
                ))),
            })),
            root_type: Some(RootType::RootReference(
                substrait::proto::expression::field_reference::RootReference {},
            )),
        }))),
    }
}

fn lit_i64(val: i64) -> Expression {
    Expression {
        rex_type: Some(RexType::Literal(Literal {
            nullable: false,
            type_variation_reference: 0,
            literal_type: Some(LiteralType::I64(val)),
        })),
    }
}

fn lit_fp64(val: f64) -> Expression {
    Expression {
        rex_type: Some(RexType::Literal(Literal {
            nullable: false,
            type_variation_reference: 0,
            literal_type: Some(LiteralType::Fp64(val)),
        })),
    }
}

fn scalar_fn(anchor: u32, args: Vec<Expression>, output_type: Type) -> Expression {
    Expression {
        rex_type: Some(RexType::ScalarFunction(ScalarFunction {
            function_reference: anchor,
            arguments: args
                .into_iter()
                .map(|v| FunctionArgument {
                    arg_type: Some(ArgType::Value(v)),
                })
                .collect(),
            options: vec![],
            output_type: Some(output_type),
        })),
    }
}

fn read_sales_rel() -> Rel {
    Rel {
        rel_type: Some(RelType::Read(Box::new(ReadRel {
            common: direct_common(),
            base_schema: Some(NamedStruct {
                names: vec![
                    "region".to_string(),
                    "amount".to_string(),
                    "qty".to_string(),
                    "active".to_string(),
                ],
                r#struct: Some(r#type::Struct {
                    types: vec![
                        ty_string(true),
                        ty_fp64(true),
                        ty_i64(false),
                        ty_bool(false),
                    ],
                    type_variation_reference: 0,
                    nullability: Nullability::Required as i32,
                }),
            }),
            read_type: Some(ReadType::NamedTable(NamedTable {
                names: vec!["sales".to_string()],
                advanced_extension: None,
            })),
            ..Default::default()
        }))),
    }
}

fn read_orders_rel() -> Rel {
    Rel {
        rel_type: Some(RelType::Read(Box::new(ReadRel {
            common: direct_common(),
            base_schema: Some(NamedStruct {
                names: vec![
                    "order_id".to_string(),
                    "user_id".to_string(),
                    "total".to_string(),
                ],
                r#struct: Some(r#type::Struct {
                    types: vec![ty_i64(false), ty_i64(false), ty_fp64(false)],
                    type_variation_reference: 0,
                    nullability: Nullability::Required as i32,
                }),
            }),
            read_type: Some(ReadType::NamedTable(NamedTable {
                names: vec!["orders".to_string()],
                advanced_extension: None,
            })),
            ..Default::default()
        }))),
    }
}

fn read_users_rel() -> Rel {
    Rel {
        rel_type: Some(RelType::Read(Box::new(ReadRel {
            common: direct_common(),
            base_schema: Some(NamedStruct {
                names: vec!["id".to_string(), "name".to_string()],
                r#struct: Some(r#type::Struct {
                    types: vec![ty_i64(false), ty_string(false)],
                    type_variation_reference: 0,
                    nullability: Nullability::Required as i32,
                }),
            }),
            read_type: Some(ReadType::NamedTable(NamedTable {
                names: vec!["users".to_string()],
                advanced_extension: None,
            })),
            ..Default::default()
        }))),
    }
}

fn ext_fn(urn_ref: u32, anchor: u32, name: &str) -> SimpleExtensionDeclaration {
    SimpleExtensionDeclaration {
        mapping_type: Some(MappingType::ExtensionFunction(ExtensionFunction {
            extension_urn_reference: urn_ref,
            function_anchor: anchor,
            name: name.to_string(),
        })),
    }
}

fn wrap_plan(
    urns: Vec<(u32, &str)>,
    extensions: Vec<SimpleExtensionDeclaration>,
    root_rel: Rel,
    names: Vec<&str>,
) -> Plan {
    Plan {
        version: Some(Version {
            major_number: 0,
            minor_number: 67,
            patch_number: 0,
            git_hash: String::new(),
            producer: "substrait-rs-0.67".to_string(),
        }),
        extension_urns: urns
            .into_iter()
            .map(|(a, u)| SimpleExtensionUrn {
                extension_urn_anchor: a,
                urn: u.to_string(),
            })
            .collect(),
        extensions,
        relations: vec![PlanRel {
            rel_type: Some(PlanRelType::Root(RelRoot {
                input: Some(root_rel),
                names: names.into_iter().map(String::from).collect(),
            })),
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn cmd_emit_rust(dir: &Path) -> Result<()> {
    // 1. Read + Filter(qty > 1 AND amount >= 20.0) + Project(region, amount * 2.0, qty) + Sort(doubled DESC, region ASC)
    {
        let urns = vec![
            (1, "extension:io.substrait:functions_comparison"),
            (2, "extension:io.substrait:functions_boolean"),
            (3, "extension:io.substrait:functions_arithmetic"),
        ];
        let exts = vec![
            ext_fn(1, 1, "gt:i64_i64"),
            ext_fn(1, 2, "gte:fp64_fp64"),
            ext_fn(2, 3, "and:bool"),
            ext_fn(3, 4, "multiply:fp64_fp64"),
        ];
        let cond = scalar_fn(
            3,
            vec![
                scalar_fn(1, vec![field_ref(2), lit_i64(1)], ty_bool(false)),
                scalar_fn(2, vec![field_ref(1), lit_fp64(20.0)], ty_bool(true)),
            ],
            ty_bool(true),
        );
        let filter_rel = Rel {
            rel_type: Some(RelType::Filter(Box::new(FilterRel {
                common: direct_common(),
                input: Some(Box::new(read_sales_rel())),
                condition: Some(Box::new(cond)),
                advanced_extension: None,
            }))),
        };
        // sales has 4 cols [0=region, 1=amount, 2=qty, 3=active].
        // Project appends col 4 = amount * 2.0, then emits [0, 4, 2] -> [region, doubled_amount, qty].
        let project_rel = Rel {
            rel_type: Some(RelType::Project(Box::new(ProjectRel {
                common: emit_common(vec![0, 4, 2]),
                input: Some(Box::new(filter_rel)),
                expressions: vec![scalar_fn(
                    4,
                    vec![field_ref(1), lit_fp64(2.0)],
                    ty_fp64(true),
                )],
                advanced_extension: None,
            }))),
        };
        let sort_rel = Rel {
            rel_type: Some(RelType::Sort(Box::new(SortRel {
                common: direct_common(),
                input: Some(Box::new(project_rel)),
                sorts: vec![
                    SortField {
                        expr: Some(field_ref(1)),
                        sort_kind: Some(SortKind::Direction(SortDirection::DescNullsLast as i32)),
                    },
                    SortField {
                        expr: Some(field_ref(0)),
                        sort_kind: Some(SortKind::Direction(SortDirection::AscNullsLast as i32)),
                    },
                ],
                advanced_extension: None,
            }))),
        };
        let plan = wrap_plan(urns, exts, sort_rel, vec!["region", "doubled_amount", "qty"]);
        fs::write(dir.join("rust_read_filter_project.pb"), plan.encode_to_vec())?;
    }

    // 2. Read + Filter(region IS NOT NULL) + Aggregate(GROUP BY region: SUM(amount), COUNT(*)) + Sort(region ASC)
    {
        let urns = vec![
            (1, "extension:io.substrait:functions_comparison"),
            (2, "extension:io.substrait:functions_aggregate_arithmetic"),
            (3, "extension:io.substrait:functions_aggregate_generic"),
        ];
        let exts = vec![
            ext_fn(1, 1, "is_not_null:any"),
            ext_fn(2, 2, "sum:fp64"),
            ext_fn(3, 3, "count:"),
        ];
        let filter_rel = Rel {
            rel_type: Some(RelType::Filter(Box::new(FilterRel {
                common: direct_common(),
                input: Some(Box::new(read_sales_rel())),
                condition: Some(Box::new(scalar_fn(1, vec![field_ref(0)], ty_bool(false)))),
                advanced_extension: None,
            }))),
        };
        let agg_rel = Rel {
            rel_type: Some(RelType::Aggregate(Box::new(AggregateRel {
                common: direct_common(),
                input: Some(Box::new(filter_rel)),
                groupings: vec![Grouping {
                    expression_references: vec![0],
                }],
                grouping_expressions: vec![field_ref(0)],
                measures: vec![
                    Measure {
                        measure: Some(AggregateFunction {
                            function_reference: 2,
                            arguments: vec![FunctionArgument {
                                arg_type: Some(ArgType::Value(field_ref(1))),
                            }],
                            options: vec![],
                            output_type: Some(ty_fp64(true)),
                            phase: AggregationPhase::InitialToResult as i32,
                            sorts: vec![],
                            invocation: 1, // ALL
                        }),
                        filter: None,
                    },
                    Measure {
                        measure: Some(AggregateFunction {
                            function_reference: 3,
                            arguments: vec![],
                            options: vec![],
                            output_type: Some(ty_i64(false)),
                            phase: AggregationPhase::InitialToResult as i32,
                            sorts: vec![],
                            invocation: 1, // ALL
                        }),
                        filter: None,
                    },
                ],
                advanced_extension: None,
            }))),
        };
        let sort_rel = Rel {
            rel_type: Some(RelType::Sort(Box::new(SortRel {
                common: direct_common(),
                input: Some(Box::new(agg_rel)),
                sorts: vec![SortField {
                    expr: Some(field_ref(0)),
                    sort_kind: Some(SortKind::Direction(SortDirection::AscNullsLast as i32)),
                }],
                advanced_extension: None,
            }))),
        };
        let plan = wrap_plan(urns, exts, sort_rel, vec!["region", "total_amount", "row_cnt"]);
        fs::write(dir.join("rust_read_aggregate.pb"), plan.encode_to_vec())?;
    }

    // 3. Read + Sort(amount DESC NULLS LAST, qty ASC) + Fetch(offset=1, count=3)
    {
        let sort_rel = Rel {
            rel_type: Some(RelType::Sort(Box::new(SortRel {
                common: direct_common(),
                input: Some(Box::new(read_sales_rel())),
                sorts: vec![
                    SortField {
                        expr: Some(field_ref(1)),
                        sort_kind: Some(SortKind::Direction(SortDirection::DescNullsLast as i32)),
                    },
                    SortField {
                        expr: Some(field_ref(2)),
                        sort_kind: Some(SortKind::Direction(SortDirection::AscNullsLast as i32)),
                    },
                ],
                advanced_extension: None,
            }))),
        };
        let fetch_rel = Rel {
            rel_type: Some(RelType::Fetch(Box::new(FetchRel {
                common: emit_common(vec![0, 1, 2]),
                input: Some(Box::new(sort_rel)),
                offset_expr: Some(Box::new(lit_i64(1))),
                count_expr: Some(Box::new(lit_i64(3))),
                advanced_extension: None,
            }))),
        };
        let plan = wrap_plan(vec![], vec![], fetch_rel, vec!["region", "amount", "qty"]);
        fs::write(dir.join("rust_read_sort_fetch.pb"), plan.encode_to_vec())?;
    }

    // 4. Join(orders INNER JOIN users ON orders.user_id = users.id) + Project(order_id, name, total) + Sort(order_id ASC)
    {
        let urns = vec![(1, "extension:io.substrait:functions_comparison")];
        let exts = vec![ext_fn(1, 1, "equal:i64_i64")];
        // Left (orders) has 3 cols [0=order_id, 1=user_id, 2=total]; Right (users) has 2 cols [3=id, 4=name]
        let join_rel = Rel {
            rel_type: Some(RelType::Join(Box::new(JoinRel {
                common: direct_common(),
                left: Some(Box::new(read_orders_rel())),
                right: Some(Box::new(read_users_rel())),
                expression: Some(Box::new(scalar_fn(
                    1,
                    vec![field_ref(1), field_ref(3)],
                    ty_bool(false),
                ))),
                post_join_filter: None,
                r#type: JoinType::Inner as i32,
                advanced_extension: None,
            }))),
        };
        let proj_rel = Rel {
            rel_type: Some(RelType::Project(Box::new(ProjectRel {
                common: emit_common(vec![0, 4, 2]),
                input: Some(Box::new(join_rel)),
                expressions: vec![],
                advanced_extension: None,
            }))),
        };
        let sort_rel = Rel {
            rel_type: Some(RelType::Sort(Box::new(SortRel {
                common: direct_common(),
                input: Some(Box::new(proj_rel)),
                sorts: vec![SortField {
                    expr: Some(field_ref(0)),
                    sort_kind: Some(SortKind::Direction(SortDirection::AscNullsLast as i32)),
                }],
                advanced_extension: None,
            }))),
        };
        let plan = wrap_plan(urns, exts, sort_rel, vec!["order_id", "name", "total"]);
        fs::write(dir.join("rust_join.pb"), plan.encode_to_vec())?;
    }

    println!("OK emit_rust (4 official substrait::proto::Plan protobufs: Filter+Project, Aggregate, Sort+Fetch, Join)");
    Ok(())
}

fn main() -> Result<()> {
    let args: Vec<String> = env::args().collect();
    if args.len() != 3 {
        return Err(anyhow!(
            "Usage: substrait_interop_rs <verify-crystal|emit-rust> <dir>"
        ));
    }
    match args[1].as_str() {
        "verify-crystal" => cmd_verify_crystal(Path::new(&args[2])),
        "emit-rust" => cmd_emit_rust(Path::new(&args[2])),
        other => bail!("Unknown subcommand: {}", other),
    }
}
