require "querious-engine"
require "querious-proto"

module Querious
  # Official Substrait Protobuf v3 Plan Serialization & Deserialization.
  #
  # Wire format conforms to official Substrait `.proto` definitions:
  # - `substrait/plan.proto` (`Plan`, `Version`, `PlanRel`)
  # - `substrait/extensions/extensions.proto` (`SimpleExtensionURI`, `SimpleExtensionDeclaration`)
  # - `substrait/type.proto` (`Type`, `NamedStruct`)
  # - `substrait/algebra.proto` (`RelRoot`, `Rel`, `RelCommon`, `ReadRel`, `FilterRel`,
  #   `ProjectRel`, `AggregateRel`, `JoinRel`, `SortRel`, `FetchRel`, `Expression`,
  #   `AggregateFunction`, `SortField`, `MaskExpression`)
  module Substrait
    SPEC_MAJOR =  0_u32
    SPEC_MINOR = 63_u32
    SPEC_PATCH =  0_u32
    PRODUCER   = "querious-0.1.0"

    URI_COMPARISON     = "https://github.com/substrait-io/substrait/blob/main/extensions/functions_comparison.yaml"
    URI_BOOLEAN        = "https://github.com/substrait-io/substrait/blob/main/extensions/functions_boolean.yaml"
    URI_ARITHMETIC     = "https://github.com/substrait-io/substrait/blob/main/extensions/functions_arithmetic.yaml"
    URI_AGG_ARITHMETIC = "https://github.com/substrait-io/substrait/blob/main/extensions/functions_aggregate_arithmetic.yaml"
    URI_AGG_GENERIC    = "https://github.com/substrait-io/substrait/blob/main/extensions/functions_aggregate_generic.yaml"
    URI_WINDOW_FNS     = "https://github.com/substrait-io/substrait/blob/main/extensions/functions_window.yaml"
    URI_QUERIOUS_TYPES = "urn:querious:types"
    URI_QUERIOUS_UDFS  = "urn:querious:udfs"

    # ------------------------------------------------------------------
    # Protobuf Wire Extensions (reusing `Querious::Flight::Protobuf`)
    # ------------------------------------------------------------------
    class ProtoWriter < Flight::Protobuf::Writer
      def write_uint32_field(field_num : Int32, value : UInt32, emit_default : Bool = false) : Nil
        return if !emit_default && value == 0_u32
        write_tag(field_num, Flight::Protobuf::WIRE_VARINT)
        write_varint(value.to_u64)
      end

      def write_int32_field(field_num : Int32, value : Int32, emit_default : Bool = false) : Nil
        return if !emit_default && value == 0
        write_tag(field_num, Flight::Protobuf::WIRE_VARINT)
        # Proto3 int32 negative values are sign-extended to 64-bit two's complement varints.
        write_varint(value.to_i64.to_u64!)
      end

      def write_int64_field(field_num : Int32, value : Int64, emit_default : Bool = false) : Nil
        return if !emit_default && value == 0_i64
        write_tag(field_num, Flight::Protobuf::WIRE_VARINT)
        write_varint(value.to_u64!)
      end

      def write_bool_field(field_num : Int32, value : Bool, emit_default : Bool = false) : Nil
        return if !emit_default && !value
        write_tag(field_num, Flight::Protobuf::WIRE_VARINT)
        write_varint(value ? 1_u64 : 0_u64)
      end

      def write_float_field(field_num : Int32, value : Float32, emit_default : Bool = false) : Nil
        return if !emit_default && value == 0.0_f32
        write_tag(field_num, Flight::Protobuf::WIRE_FIXED32)
        IO::ByteFormat::LittleEndian.encode(value, @io)
      end

      def write_double_field(field_num : Int32, value : Float64, emit_default : Bool = false) : Nil
        return if !emit_default && value == 0.0_f64
        write_tag(field_num, Flight::Protobuf::WIRE_FIXED64)
        IO::ByteFormat::LittleEndian.encode(value, @io)
      end

      def write_string_field_always(field_num : Int32, str : String) : Nil
        write_bytes_field_always(field_num, str.to_slice)
      end

      def write_bytes_field_always(field_num : Int32, bytes : Bytes) : Nil
        write_tag(field_num, Flight::Protobuf::WIRE_LEN)
        write_varint(bytes.size.to_u64)
        @io.write(bytes) if bytes.size > 0
      end

      def write_packed_int32_field(field_num : Int32, values : Array(Int32)) : Nil
        return if values.empty?
        sub = ProtoWriter.new
        values.each { |v| sub.write_raw_varint(v.to_i64.to_u64!) }
        write_message_field(field_num, sub.to_slice)
      end

      protected def write_raw_varint(value : UInt64) : Nil
        write_varint(value)
      end
    end

    class ProtoReader < Flight::Protobuf::Reader
      def read_uint32 : UInt32
        read_varint.to_u32!
      end

      def read_int32 : Int32
        read_varint.to_i64!.to_i32!
      end

      def read_int64 : Int64
        read_varint.to_i64!
      end

      def read_bool : Bool
        read_varint != 0_u64
      end

      def read_float : Float32
        @io.read_bytes(Float32, IO::ByteFormat::LittleEndian)
      end

      def read_double : Float64
        @io.read_bytes(Float64, IO::ByteFormat::LittleEndian)
      end

      def read_packed_int32(wire_type : UInt8, dest : Array(Int32)) : Nil
        case wire_type
        when Flight::Protobuf::WIRE_VARINT
          dest << read_int32
        when Flight::Protobuf::WIRE_LEN
          slice = read_bytes
          sub = ProtoReader.new(slice)
          while !sub.eof?
            dest << sub.read_int32
          end
        else
          skip(wire_type)
        end
      end

      def eof? : Bool
        @io.pos >= @len
      end
    end

    # ------------------------------------------------------------------
    # Substrait Plan, Version & Extensions Messages
    # ------------------------------------------------------------------
    alias FastWriterRef = Flight::Protobuf::FastWriterRef
    alias SliceReader = Flight::Protobuf::SliceReader

    EMPTY_STRINGS     = [] of String
    EMPTY_TYPES       = [] of SubstraitType
    EMPTY_FUNC_ARGS   = [] of FunctionArgument
    EMPTY_SORT_FIELDS = [] of SortField
    EMPTY_EXPRS       = [] of Expression
    EMPTY_INT32S      = [] of Int32
    EMPTY_GROUPINGS   = [] of AggregateGrouping
    EMPTY_MEASURES    = [] of AggregateMeasure
    EMPTY_URIS        = [] of SimpleExtensionURI
    EMPTY_EXTS        = [] of SimpleExtensionDeclaration
    EMPTY_PLAN_RELS   = [] of PlanRel
    EMPTY_PROTO_ANYS  = [] of ProtoAny

    SINGLE_INT32_ARRAYS = StaticArray(Array(Int32), 16).new { |i| [i] }

    struct Version
      getter major_number : UInt32
      getter minor_number : UInt32
      getter patch_number : UInt32
      getter git_hash : String
      getter producer : String

      def initialize(
        @major_number : UInt32 = SPEC_MAJOR,
        @minor_number : UInt32 = SPEC_MINOR,
        @patch_number : UInt32 = SPEC_PATCH,
        @git_hash : String = "",
        @producer : String = PRODUCER,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_uint32_field(1, @major_number)
        w.write_uint32_field(2, @minor_number)
        w.write_uint32_field(3, @patch_number)
        w.write_string_field(4, @git_hash)
        w.write_string_field(5, @producer)
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : Version
        major = 0_u32
        minor = 0_u32
        patch = 0_u32
        git = ""
        prod = ""
        r.each_field do |fn, wt|
          case fn
          when 1 then major = r.read_uint32
          when 2 then minor = r.read_uint32
          when 3 then patch = r.read_uint32
          when 4 then git = r.read_string
          when 5 then prod = r.read_string
          else        r.skip(wt)
          end
        end
        new(major, minor, patch, git, prod)
      end

      def self.from_proto(bytes : Bytes) : Version
        decode_from(SliceReader.new(bytes))
      end
    end

    struct SimpleExtensionURI
      getter extension_uri_anchor : UInt32
      getter uri : String

      def initialize(@extension_uri_anchor : UInt32, @uri : String)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_uint32_field(1, @extension_uri_anchor)
        w.write_string_field(2, @uri)
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : SimpleExtensionURI
        anchor = 0_u32
        uri = ""
        r.each_field do |fn, wt|
          case fn
          when 1 then anchor = r.read_uint32
          when 2 then uri = r.read_string
          else        r.skip(wt)
          end
        end
        new(anchor, uri)
      end

      def self.from_proto(bytes : Bytes) : SimpleExtensionURI
        decode_from(SliceReader.new(bytes))
      end
    end

    struct ExtensionType
      getter extension_uri_reference : UInt32
      getter type_anchor : UInt32
      getter name : String

      def initialize(@extension_uri_reference : UInt32, @type_anchor : UInt32, @name : String)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_uint32_field(4, @extension_uri_reference)
        w.write_uint32_field(2, @type_anchor)
        w.write_string_field(3, @name)
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : ExtensionType
        uri_ref = 0_u32
        anchor = 0_u32
        name = ""
        r.each_field do |fn, wt|
          case fn
          when 1, 4 then uri_ref = r.read_uint32
          when 2    then anchor = r.read_uint32
          when 3    then name = r.read_string
          else           r.skip(wt)
          end
        end
        new(uri_ref, anchor, name)
      end

      def self.from_proto(bytes : Bytes) : ExtensionType
        decode_from(SliceReader.new(bytes))
      end
    end

    struct ExtensionTypeVariation
      getter extension_uri_reference : UInt32
      getter type_variation_anchor : UInt32
      getter name : String

      def initialize(@extension_uri_reference : UInt32, @type_variation_anchor : UInt32, @name : String)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_uint32_field(4, @extension_uri_reference)
        w.write_uint32_field(2, @type_variation_anchor)
        w.write_string_field(3, @name)
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : ExtensionTypeVariation
        uri_ref = 0_u32
        anchor = 0_u32
        name = ""
        r.each_field do |fn, wt|
          case fn
          when 1, 4 then uri_ref = r.read_uint32
          when 2    then anchor = r.read_uint32
          when 3    then name = r.read_string
          else           r.skip(wt)
          end
        end
        new(uri_ref, anchor, name)
      end

      def self.from_proto(bytes : Bytes) : ExtensionTypeVariation
        decode_from(SliceReader.new(bytes))
      end
    end

    struct ExtensionFunction
      getter extension_uri_reference : UInt32
      getter function_anchor : UInt32
      getter name : String

      def initialize(@extension_uri_reference : UInt32, @function_anchor : UInt32, @name : String)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_uint32_field(4, @extension_uri_reference)
        w.write_uint32_field(2, @function_anchor)
        w.write_string_field(3, @name)
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : ExtensionFunction
        uri_ref = 0_u32
        anchor = 0_u32
        name = ""
        r.each_field do |fn, wt|
          case fn
          when 1, 4 then uri_ref = r.read_uint32
          when 2    then anchor = r.read_uint32
          when 3    then name = r.read_string
          else           r.skip(wt)
          end
        end
        new(uri_ref, anchor, name)
      end

      def self.from_proto(bytes : Bytes) : ExtensionFunction
        decode_from(SliceReader.new(bytes))
      end
    end

    struct SimpleExtensionDeclaration
      getter extension_type : ExtensionType?
      getter extension_type_variation : ExtensionTypeVariation?
      getter extension_function : ExtensionFunction?

      def initialize(
        @extension_type : ExtensionType? = nil,
        @extension_type_variation : ExtensionTypeVariation? = nil,
        @extension_function : ExtensionFunction? = nil,
      )
      end

      def self.for_function(uri_ref : UInt32, anchor : UInt32, name : String) : SimpleExtensionDeclaration
        new(extension_function: ExtensionFunction.new(uri_ref, anchor, name))
      end

      def self.for_type(uri_ref : UInt32, anchor : UInt32, name : String) : SimpleExtensionDeclaration
        new(extension_type: ExtensionType.new(uri_ref, anchor, name))
      end

      def encode_to(w : FastWriterRef) : Nil
        if et = @extension_type
          w.write_message(1) { et.encode_to(w) }
        elsif etv = @extension_type_variation
          w.write_message(2) { etv.encode_to(w) }
        elsif ef = @extension_function
          w.write_message(3) { ef.encode_to(w) }
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : SimpleExtensionDeclaration
        et : ExtensionType? = nil
        etv : ExtensionTypeVariation? = nil
        ef : ExtensionFunction? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then et = ExtensionType.decode_from(r.read_sub_reader)
          when 2 then etv = ExtensionTypeVariation.decode_from(r.read_sub_reader)
          when 3 then ef = ExtensionFunction.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(et, etv, ef)
      end

      def self.from_proto(bytes : Bytes) : SimpleExtensionDeclaration
        decode_from(SliceReader.new(bytes))
      end
    end

    struct ProtoAny
      property type_url : String
      property value : Bytes

      def initialize(@type_url : String = "", @value : Bytes = Bytes.empty)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_string_field(1, @type_url)
        w.write_bytes_field(2, @value)
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : ProtoAny
        type_url = ""
        value = Bytes.empty
        r.each_field do |fn, wt|
          case fn
          when 1 then type_url = r.read_string
          when 2 then value = r.read_bytes
          else        r.skip(wt)
          end
        end
        new(type_url, value)
      end

      def self.from_proto(bytes : Bytes) : ProtoAny
        decode_from(SliceReader.new(bytes))
      end
    end

    struct AdvancedExtension
      property optimizations : Array(ProtoAny)
      property enhancement : ProtoAny?

      def initialize(
        @optimizations : Array(ProtoAny) = [] of ProtoAny,
        @enhancement : ProtoAny? = nil,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        @optimizations.each { |opt| w.write_message(1) { opt.encode_to(w) } }
        if enh = @enhancement
          w.write_message(2) { enh.encode_to(w) }
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : AdvancedExtension
        opts = [] of ProtoAny
        enh : ProtoAny? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then opts << ProtoAny.decode_from(r.read_sub_reader)
          when 2 then enh = ProtoAny.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(opts, enh)
      end

      def self.from_proto(bytes : Bytes) : AdvancedExtension
        decode_from(SliceReader.new(bytes))
      end
    end

    # ------------------------------------------------------------------
    # Substrait Type & NamedStruct (`substrait/type.proto`)
    # ------------------------------------------------------------------
    enum Nullability : Int32
      Unspecified = 0
      Nullable    = 1
      Required    = 2
    end

    enum TypeTag : Int32
      Boolean              =  1
      I8                   =  2
      I16                  =  3
      I32                  =  5
      I64                  =  7
      FP32                 = 10
      FP64                 = 11
      String               = 12
      Binary               = 13
      Timestamp            = 14
      Date                 = 16
      Time                 = 17
      IntervalYear         = 19
      IntervalDay          = 20
      FixedChar            = 21
      VarChar              = 22
      FixedBinary          = 23
      Decimal              = 24
      Struct               = 25
      List                 = 27
      Map                  = 28
      TimestampTZ          = 29
      UserDefined          = 30
      UUID                 = 32
      PrecisionTimestamp   = 33
      PrecisionTimestampTZ = 34
      IntervalCompound     = 35
      PrecisionTime        = 36
    end

    class SubstraitType
      getter tag : TypeTag
      getter nullability : Nullability
      getter type_variation_reference : UInt32
      getter precision : Int32
      getter scale : Int32
      getter length : Int32
      getter type_reference : UInt32
      getter struct_types : Array(SubstraitType)

      def initialize(
        @tag : TypeTag,
        @nullability : Nullability = Nullability::Nullable,
        @type_variation_reference : UInt32 = 0_u32,
        @precision : Int32 = 0,
        @type_reference : UInt32 = 0_u32,
        @struct_types : Array(SubstraitType) = EMPTY_TYPES,
        @scale : Int32 = 0,
        @length : Int32 = 0,
      )
      end

      PRIMITIVE_SINGLETONS = begin
        tbl = StaticArray(SubstraitType?, 111).new(nil)
        simple_tags = {
          TypeTag::Boolean, TypeTag::I8, TypeTag::I16, TypeTag::I32, TypeTag::I64,
          TypeTag::FP32, TypeTag::FP64, TypeTag::String, TypeTag::Binary,
          TypeTag::Timestamp, TypeTag::Date, TypeTag::Time, TypeTag::IntervalYear,
          TypeTag::TimestampTZ, TypeTag::UUID,
        }
        nullabilities = {Nullability::Unspecified, Nullability::Nullable, Nullability::Required}
        simple_tags.each do |t|
          nullabilities.each do |n|
            tbl[t.value * 3 + n.value] = SubstraitType.new(t, n, 0_u32, 0, 0_u32, EMPTY_TYPES, 0, 0)
          end
        end
        tbl
      end

      def nullable? : Bool
        @nullability != Nullability::Required
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(@tag.value) do
          case @tag
          when .boolean?, .i8?, .i16?, .i32?, .i64?, .fp32?, .fp64?, .string?, .binary?, .timestamp?, .date?, .time?, .interval_year?, .timestamp_tz?, .uuid?
            w.write_uint32_field(1, @type_variation_reference)
            w.write_int32_field(2, @nullability.value)
          when .interval_day?
            w.write_uint32_field(1, @type_variation_reference)
            w.write_int32_field(2, @nullability.value)
            w.write_int32_field(3, @precision)
          when .fixed_char?, .var_char?, .fixed_binary?
            w.write_int32_field(1, @length)
            w.write_uint32_field(2, @type_variation_reference)
            w.write_int32_field(3, @nullability.value)
          when .decimal?
            w.write_int32_field(1, @scale)
            w.write_int32_field(2, @precision)
            w.write_uint32_field(3, @type_variation_reference)
            w.write_int32_field(4, @nullability.value)
          when .precision_timestamp?, .precision_timestamp_tz?, .interval_compound?, .precision_time?
            w.write_int32_field(1, @precision)
            w.write_uint32_field(2, @type_variation_reference)
            w.write_int32_field(3, @nullability.value)
          when .struct?
            @struct_types.each { |t| w.write_message(1) { t.encode_to(w) } }
            w.write_uint32_field(2, @type_variation_reference)
            w.write_int32_field(3, @nullability.value)
          when .list?
            if elem = @struct_types.first?
              w.write_message(1) { elem.encode_to(w) }
            end
            w.write_uint32_field(2, @type_variation_reference)
            w.write_int32_field(3, @nullability.value)
          when .map?
            if k = @struct_types[0]?
              w.write_message(1) { k.encode_to(w) }
            end
            if v = @struct_types[1]?
              w.write_message(2) { v.encode_to(w) }
            end
            w.write_uint32_field(3, @type_variation_reference)
            w.write_int32_field(4, @nullability.value)
          when .user_defined?
            w.write_uint32_field(1, @type_reference)
            w.write_uint32_field(2, @type_variation_reference)
            w.write_int32_field(3, @nullability.value)
          end
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : SubstraitType
        r.each_field do |fn, wt|
          if wt == Flight::Protobuf::WIRE_LEN
            tag = case fn
                  when 37 then TypeTag::PrecisionTimestamp
                  when 38 then TypeTag::PrecisionTimestampTZ
                  else         TypeTag.from_value?(fn)
                  end
            return decode_variant(tag, r.read_sub_reader) if tag
          end
          r.skip(wt)
        end
        raise Error.new("Empty or unsupported substrait.Type message")
      end

      def self.from_proto(bytes : Bytes) : SubstraitType
        decode_from(SliceReader.new(bytes))
      end

      private def self.decode_variant(tag : TypeTag, r : SliceReader) : SubstraitType
        var_ref = 0_u32
        nullability = Nullability::Unspecified
        case tag
        when .boolean?, .i8?, .i16?, .i32?, .i64?, .fp32?, .fp64?, .string?, .binary?, .timestamp?, .date?, .time?, .interval_year?, .timestamp_tz?, .uuid?
          r.each_field do |fn, wt|
            case fn
            when 1 then var_ref = r.read_uint32
            when 2 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
          if var_ref == 0_u32
            if cached = PRIMITIVE_SINGLETONS.to_unsafe[tag.value * 3 + nullability.value]
              return cached
            end
          end
          return new(tag, nullability, var_ref, 0, 0_u32, EMPTY_TYPES, 0, 0)
        end

        precision = 0
        scale = 0
        length = 0
        type_ref = 0_u32
        struct_types : Array(SubstraitType)? = nil
        case tag
        when .interval_day?
          r.each_field do |fn, wt|
            case fn
            when 1 then var_ref = r.read_uint32
            when 2 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            when 3 then precision = r.read_int32
            else        r.skip(wt)
            end
          end
        when .fixed_char?, .var_char?, .fixed_binary?
          r.each_field do |fn, wt|
            case fn
            when 1 then length = r.read_int32
            when 2 then var_ref = r.read_uint32
            when 3 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
        when .decimal?
          r.each_field do |fn, wt|
            case fn
            when 1 then scale = r.read_int32
            when 2 then precision = r.read_int32
            when 3 then var_ref = r.read_uint32
            when 4 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
        when .precision_timestamp?, .precision_timestamp_tz?, .interval_compound?, .precision_time?
          r.each_field do |fn, wt|
            case fn
            when 1 then precision = r.read_int32
            when 2 then var_ref = r.read_uint32
            when 3 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
        when .struct?
          r.each_field do |fn, wt|
            case fn
            when 1
              st = struct_types ||= Array(SubstraitType).new(4)
              st << SubstraitType.decode_from(r.read_sub_reader)
            when 2 then var_ref = r.read_uint32
            when 3 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
        when .list?
          r.each_field do |fn, wt|
            case fn
            when 1
              st = struct_types ||= Array(SubstraitType).new(1)
              st << SubstraitType.decode_from(r.read_sub_reader)
            when 2 then var_ref = r.read_uint32
            when 3 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
        when .map?
          key_t : SubstraitType? = nil
          val_t : SubstraitType? = nil
          r.each_field do |fn, wt|
            case fn
            when 1 then key_t = SubstraitType.decode_from(r.read_sub_reader)
            when 2 then val_t = SubstraitType.decode_from(r.read_sub_reader)
            when 3 then var_ref = r.read_uint32
            when 4 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
          if key_t || val_t
            st = Array(SubstraitType).new(2)
            st << key_t if key_t
            st << val_t if val_t
            struct_types = st
          end
        when .user_defined?
          r.each_field do |fn, wt|
            case fn
            when 1 then type_ref = r.read_uint32
            when 2 then var_ref = r.read_uint32
            when 3 then nullability = Nullability.from_value?(r.read_int32) || Nullability::Unspecified
            else        r.skip(wt)
            end
          end
        end
        new(tag, nullability, var_ref, precision, type_ref, struct_types || EMPTY_TYPES, scale, length)
      end
    end

    struct NamedStruct
      getter names : Array(String)
      getter struct_types : Array(SubstraitType)
      getter nullability : Nullability

      def initialize(
        @names : Array(String) = EMPTY_STRINGS,
        @struct_types : Array(SubstraitType) = EMPTY_TYPES,
        @nullability : Nullability = Nullability::Required,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        @names.each { |n| w.write_string_field(1, n, emit_empty: true) }
        w.write_message(2) do
          @struct_types.each { |t| w.write_message(1) { t.encode_to(w) } }
          w.write_int32_field(3, @nullability.value)
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : NamedStruct
        names : Array(String)? = nil
        types : Array(SubstraitType)? = nil
        nullability = Nullability::Unspecified
        r.each_field do |fn, wt|
          case fn
          when 1
            ns = names ||= Array(String).new(8)
            ns << r.read_string
          when 2
            sr = r.read_sub_reader
            est = names.try(&.size) || 4
            ts = types ||= Array(SubstraitType).new(est > 0 ? est : 4)
            sr.each_field do |sfn, swt|
              case sfn
              when 1 then ts << SubstraitType.decode_from(sr.read_sub_reader)
              when 3 then nullability = Nullability.from_value?(sr.read_int32) || Nullability::Unspecified
              else        sr.skip(swt)
              end
            end
          else
            r.skip(wt)
          end
        end
        new(names || EMPTY_STRINGS, types || EMPTY_TYPES, nullability)
      end

      def self.from_proto(bytes : Bytes) : NamedStruct
        decode_from(SliceReader.new(bytes))
      end
    end

    # ------------------------------------------------------------------
    # Substrait Expressions (`substrait/algebra.proto`)
    # ------------------------------------------------------------------
    struct MaskExpression
      getter fields : Array(Int32)

      def initialize(@fields : Array(Int32))
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(1) do
          @fields.each do |idx|
            w.write_message(1) do
              w.write_int32_field(1, idx)
            end
          end
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : MaskExpression
        fields = [] of Int32
        r.each_field do |fn, wt|
          if fn == 1
            sr = r.read_sub_reader
            sr.each_field do |sfn, swt|
              if sfn == 1
                ir = sr.read_sub_reader
                idx = 0
                ir.each_field do |ifn, iwt|
                  ifn == 1 ? (idx = ir.read_int32) : ir.skip(iwt)
                end
                fields << idx
              else
                sr.skip(swt)
              end
            end
          else
            r.skip(wt)
          end
        end
        new(fields)
      end

      def self.from_proto(bytes : Bytes) : MaskExpression
        decode_from(SliceReader.new(bytes))
      end
    end

    enum LiteralKind : Int32
      Boolean              =  1
      I8                   =  2
      I16                  =  3
      I32                  =  5
      I64                  =  7
      FP32                 = 10
      FP64                 = 11
      String               = 12
      Binary               = 13
      Timestamp            = 14
      Date                 = 16
      Time                 = 17
      IntervalYearToMonth  = 19
      IntervalDayToSecond  = 20
      FixedChar            = 21
      VarChar              = 22
      FixedBinary          = 23
      Decimal              = 24
      Struct               = 25
      Map                  = 26
      TimestampTZ          = 27
      UUID                 = 28
      Null                 = 29
      List                 = 30
      EmptyList            = 31
      EmptyMap             = 32
      UserDefined          = 33
      PrecisionTimestamp   = 34
      PrecisionTimestampTZ = 35
      IntervalCompound     = 36
      PrecisionTime        = 37
    end

    enum FailureBehavior : Int32
      Unspecified    = 0
      ReturnNull     = 1
      ThrowException = 2
    end

    enum SortDirection : Int32
      Unspecified    = 0
      AscNullsFirst  = 1
      AscNullsLast   = 2
      DescNullsFirst = 3
      DescNullsLast  = 4
      Clustered      = 5
    end

    enum AggregationPhase : Int32
      Unspecified                = 0
      InitialToIntermediate      = 1
      IntermediateToIntermediate = 2
      InitialToResult            = 3
      IntermediateToResult       = 4
    end

    enum AggregationInvocation : Int32
      Unspecified = 0
      All         = 1
      Distinct    = 2
    end

    abstract class Expression
      abstract def encode_to(w : FastWriterRef) : Nil

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : Expression
        r.each_field do |fn, wt|
          case fn
          when  1 then return LiteralExpression.decode_inner(r.read_sub_reader)
          when  2 then return FieldReferenceExpression.decode_inner(r.read_sub_reader)
          when  3 then return ScalarFunctionExpression.decode_inner(r.read_sub_reader)
          when  5 then return WindowFunctionExpression.decode_inner(r.read_sub_reader)
          when  6 then return IfThenExpression.decode_inner(r.read_sub_reader)
          when  8 then return SingularOrListExpression.decode_inner(r.read_sub_reader)
          when 11 then return CastExpression.decode_inner(r.read_sub_reader)
          else         r.skip(wt)
          end
        end
        raise UnsupportedError.new("Unsupported or empty substrait.Expression variant")
      end

      def self.from_proto(bytes : Bytes) : Expression
        decode_from(SliceReader.new(bytes))
      end
    end

    class LiteralExpression < Expression
      alias Value = Nil | Bool | Int8 | Int16 | Int32 | Int64 | UInt64 | Float32 | Float64 | String | Bytes

      getter kind : LiteralKind
      getter value : Value
      getter null_type : SubstraitType?
      getter precision : Int32
      getter type_reference : UInt32
      getter? nullable : Bool
      getter type_variation_reference : UInt32

      def initialize(
        @kind : LiteralKind,
        @value : Value = nil,
        @null_type : SubstraitType? = nil,
        @precision : Int32 = 0,
        @type_reference : UInt32 = 0_u32,
        @nullable : Bool = false,
        @type_variation_reference : UInt32 = 0_u32,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(1) do
          case @kind
          when .boolean?
            w.write_bool_field(1, @value.as(Bool), emit_default: true)
          when .i8?
            w.write_int32_field(2, @value.as(Int8).to_i32, emit_default: true)
          when .i16?
            w.write_int32_field(3, @value.as(Int16).to_i32, emit_default: true)
          when .i32?
            w.write_int32_field(5, @value.as(Int32), emit_default: true)
          when .i64?
            w.write_int64_field(7, @value.as(Int64), emit_default: true)
          when .fp32?
            w.write_float_field(10, @value.as(Float32), emit_default: true)
          when .fp64?
            w.write_double_field(11, @value.as(Float64), emit_default: true)
          when .string?
            w.write_string_field(12, @value.as(String), emit_empty: true)
          when .binary?
            w.write_bytes_field(13, @value.as(Bytes), emit_empty: true)
          when .timestamp?
            w.write_int64_field(14, @value.as(Int64), emit_default: true)
          when .date?
            w.write_int32_field(16, @value.as(Int32), emit_default: true)
          when .time?
            w.write_int64_field(17, @value.as(Int64), emit_default: true)
          when .fixed_char?
            w.write_string_field(21, @value.as(String), emit_empty: true)
          when .var_char?
            w.write_message(22) do
              w.write_string_field(1, @value.as(String), emit_empty: true)
            end
          when .fixed_binary?
            w.write_bytes_field(23, @value.as(Bytes), emit_empty: true)
          when .timestamp_tz?
            w.write_int64_field(27, @value.as(Int64), emit_default: true)
          when .uuid?
            w.write_bytes_field(28, @value.as(Bytes), emit_empty: true)
          when .null?
            nt = @null_type || raise Error.new("Null LiteralExpression missing null_type")
            w.write_message(29) { nt.encode_to(w) }
          when .user_defined?
            w.write_message(33) do
              w.write_uint32_field(1, @type_reference)
              w.write_message(2) do
                w.write_string_field(1, "urn:querious:uint")
                w.write_message(2) do
                  w.write_varint_field(1, @value.as(UInt64))
                end
              end
            end
          when .precision_timestamp?, .precision_timestamp_tz?, .precision_time?
            w.write_message(@kind.value) do
              w.write_int32_field(1, @precision)
              w.write_int64_field(2, @value.as(Int64))
            end
          end
          w.write_bool_field(50, @nullable)
          w.write_uint32_field(51, @type_variation_reference)
        end
      end

      def self.decode_inner(r : SliceReader) : LiteralExpression
        kind : LiteralKind? = nil
        value : Value = nil
        null_type : SubstraitType? = nil
        precision = 0
        type_ref = 0_u32
        nullable = false
        type_var_ref = 0_u32

        r.each_field do |fn, wt|
          case fn
          when 1
            kind = LiteralKind::Boolean
            value = r.read_bool
          when 2
            kind = LiteralKind::I8
            value = r.read_int32.to_i8!
          when 3
            kind = LiteralKind::I16
            value = r.read_int32.to_i16!
          when 5
            kind = LiteralKind::I32
            value = r.read_int32
          when 7
            kind = LiteralKind::I64
            value = r.read_int64
          when 10
            kind = LiteralKind::FP32
            value = r.read_float
          when 11
            kind = LiteralKind::FP64
            value = r.read_double
          when 12
            kind = LiteralKind::String
            value = r.read_string
          when 13
            kind = LiteralKind::Binary
            value = r.read_bytes
          when 14
            kind = LiteralKind::Timestamp
            value = r.read_int64
          when 16
            kind = LiteralKind::Date
            value = r.read_int32
          when 17
            kind = LiteralKind::Time
            value = r.read_int64
          when 19
            kind = LiteralKind::IntervalYearToMonth
            ir = r.read_sub_reader
            years = 0
            months = 0
            ir.each_field do |ifn, iwt|
              case ifn
              when 1 then years = ir.read_int32
              when 2 then months = ir.read_int32
              else        ir.skip(iwt)
              end
            end
            value = years * 12 + months
          when 20
            kind = LiteralKind::IntervalDayToSecond
            ir = r.read_sub_reader
            days = 0
            secs = 0
            micros = 0
            subsecs = 0_i64
            prec = 0
            has_subsecs = false
            ir.each_field do |ifn, iwt|
              case ifn
              when 1 then days = ir.read_int32
              when 2 then secs = ir.read_int32
              when 3 then micros = ir.read_int32
              when 4
                subsecs = ir.read_int64
                has_subsecs = true
              when 5 then prec = ir.read_int32
              else        ir.skip(iwt)
              end
            end
            sub_ns = if has_subsecs
                       if prec <= 9
                         subsecs * (10_i64 ** (9 - prec))
                       else
                         subsecs // (10_i64 ** (prec - 9))
                       end
                     else
                       micros.to_i64 * 1_000_i64
                     end
            value = days.to_i64 * 86_400_000_000_000_i64 + secs.to_i64 * 1_000_000_000_i64 + sub_ns
          when 21
            kind = LiteralKind::FixedChar
            value = r.read_string
          when 22
            kind = LiteralKind::VarChar
            vr = r.read_sub_reader
            str = ""
            vr.each_field do |vfn, vwt|
              vfn == 1 ? (str = vr.read_string) : vr.skip(vwt)
            end
            value = str
          when 23
            kind = LiteralKind::FixedBinary
            value = r.read_bytes
          when 24
            kind = LiteralKind::Decimal
            dr = r.read_sub_reader
            raw = Bytes.empty
            scale = 0
            dr.each_field do |dfn, dwt|
              case dfn
              when 1 then raw = dr.read_slice
              when 2 then precision = dr.read_int32
              when 3 then scale = dr.read_int32
              else        dr.skip(dwt)
              end
            end
            dec_val = 0.0
            if raw.size == 16
              lo = IO::ByteFormat::LittleEndian.decode(UInt64, raw[0, 8])
              hi = IO::ByteFormat::LittleEndian.decode(UInt64, raw[8, 8])
              u128 = (hi.to_u128 << 64) | lo.to_u128
              dec_val = u128.to_i128!.to_f64 / (10.0 ** scale)
            elsif raw.size == 8
              dec_val = IO::ByteFormat::LittleEndian.decode(Int64, raw).to_f64 / (10.0 ** scale)
            end
            value = dec_val
          when 25
            kind = LiteralKind::Struct
            value = r.read_bytes
          when 26
            kind = LiteralKind::Map
            value = r.read_bytes
          when 27
            if wt == Flight::Protobuf::WIRE_LEN
              kind = LiteralKind::Null
              null_type = SubstraitType.decode_from(r.read_sub_reader)
              nullable = true
            else
              kind = LiteralKind::TimestampTZ
              value = r.read_int64
            end
          when 28
            kind = LiteralKind::UUID
            value = r.read_bytes
          when 29
            if wt == Flight::Protobuf::WIRE_VARINT
              kind = LiteralKind::TimestampTZ
              value = r.read_int64
            else
              kind = LiteralKind::Null
              null_type = SubstraitType.decode_from(r.read_sub_reader)
              nullable = true
            end
          when 30
            kind = LiteralKind::List
            value = r.read_bytes
          when 31
            kind = LiteralKind::EmptyList
            value = r.read_bytes
          when 32
            kind = LiteralKind::EmptyMap
            value = r.read_bytes
          when 33
            kind = LiteralKind::UserDefined
            ur = r.read_sub_reader
            uval = 0_u64
            ur.each_field do |ufn, uwt|
              case ufn
              when 1 then type_ref = ur.read_uint32
              when 2
                ar = ur.read_sub_reader
                ar.each_field do |afn, awt|
                  if afn == 2
                    vr = ar.read_sub_reader
                    vr.each_field do |vfn, vwt|
                      vfn == 1 ? (uval = vr.read_varint) : vr.skip(vwt)
                    end
                  else
                    ar.skip(awt)
                  end
                end
              else
                ur.skip(uwt)
              end
            end
            value = uval
          when 34, 35, 37
            kind = case fn
                   when 34 then LiteralKind::PrecisionTimestamp
                   when 35 then LiteralKind::PrecisionTimestampTZ
                   else         LiteralKind::PrecisionTime
                   end
            pr = r.read_sub_reader
            ts_val = 0_i64
            pr.each_field do |pfn, pwt|
              case pfn
              when 1 then precision = pr.read_int32
              when 2 then ts_val = pr.read_int64
              else        pr.skip(pwt)
              end
            end
            value = ts_val
          when 36
            kind = LiteralKind::IntervalCompound
            value = r.read_bytes
          when 50
            nullable = r.read_bool
          when 51
            type_var_ref = r.read_uint32
          else
            r.skip(wt)
          end
        end

        k = kind || raise Error.new("Empty or unsupported substrait.Expression.Literal")
        new(k, value, null_type, precision, type_ref, nullable, type_var_ref)
      end

      def self.from_proto_inner(bytes : Bytes) : LiteralExpression
        decode_inner(SliceReader.new(bytes))
      end
    end

    class FieldReferenceExpression < Expression
      getter field_index : Int32
      getter? root_reference : Bool
      getter outer_reference_steps : UInt32?

      def initialize(
        @field_index : Int32,
        @root_reference : Bool = true,
        @outer_reference_steps : UInt32? = nil,
      )
      end

      ROOT_FIELD_REFS          = StaticArray(FieldReferenceExpression, 64).new { |i| FieldReferenceExpression.new(i, true, nil) }
      SINGLE_FIELD_EXPR_ARRAYS = StaticArray(Array(Expression), 64).new { |i| [ROOT_FIELD_REFS[i].as(Expression)] }
      SINGLE_FIELD_ARG_ARRAYS  = StaticArray(Array(FunctionArgument), 64).new { |i| [FunctionArgument.new(value: ROOT_FIELD_REFS[i])] }

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(2) do
          w.write_message(1) do
            w.write_message(2) do
              w.write_int32_field(1, @field_index)
            end
          end
          if steps = @outer_reference_steps
            w.write_message(5) do
              w.write_uint32_field(1, steps)
            end
          elsif @root_reference
            w.write_empty_message_field(4)
          end
        end
      end

      def self.decode_inner(r : SliceReader) : FieldReferenceExpression
        field_idx = 0
        is_root = false
        outer_steps : UInt32? = nil
        r.each_field do |fn, wt|
          case fn
          when 1
            sr = r.read_sub_reader
            sr.each_field do |sfn, swt|
              if sfn == 2
                sfr = sr.read_sub_reader
                sfr.each_field do |ffn, fwt|
                  ffn == 1 ? (field_idx = sfr.read_int32) : sfr.skip(fwt)
                end
              else
                sr.skip(swt)
              end
            end
          when 3
            slice = r.read_slice
            is_root = true if slice.empty?
          when 4
            r.skip(wt)
            is_root = true
          when 5
            steps = 0_u32
            outr = r.read_sub_reader
            outr.each_field do |ofn, owt|
              ofn == 1 ? (steps = outr.read_uint32) : outr.skip(owt)
            end
            outer_steps = steps
          else
            r.skip(wt)
          end
        end
        if outer_steps.nil? && field_idx >= 0 && field_idx < 64
          return ROOT_FIELD_REFS.to_unsafe[field_idx]
        end
        new(field_idx, is_root || outer_steps.nil?, outer_steps)
      end

      def self.from_proto_inner(bytes : Bytes) : FieldReferenceExpression
        decode_inner(SliceReader.new(bytes))
      end
    end

    class SingularOrListExpression < Expression
      getter value : Expression
      getter options : Array(Expression)

      def initialize(@value : Expression, @options : Array(Expression))
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(8) do
          w.write_message(1) { @value.encode_to(w) }
          @options.each { |opt| w.write_message(2) { opt.encode_to(w) } }
        end
      end

      def self.decode_inner(r : SliceReader) : SingularOrListExpression
        val : Expression? = nil
        opts : Array(Expression)? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then val = Expression.decode_from(r.read_sub_reader)
          when 2
            o = opts ||= Array(Expression).new(4)
            o << Expression.decode_from(r.read_sub_reader)
          else
            r.skip(wt)
          end
        end
        new(val || raise(Error.new("SingularOrList missing value")), opts || EMPTY_EXPRS)
      end

      def self.from_proto_inner(bytes : Bytes) : SingularOrListExpression
        decode_inner(SliceReader.new(bytes))
      end
    end

    struct FunctionArgument
      getter value : Expression?
      getter type : SubstraitType?
      getter enum_val : String?

      def initialize(@value : Expression? = nil, @type : SubstraitType? = nil, @enum_val : String? = nil)
      end

      def encode_to(w : FastWriterRef) : Nil
        if ev = @enum_val
          w.write_string_field(1, ev, emit_empty: true)
        elsif ty = @type
          w.write_message(2) { ty.encode_to(w) }
        elsif val = @value
          w.write_message(3) { val.encode_to(w) }
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : FunctionArgument
        val : Expression? = nil
        ty : SubstraitType? = nil
        ev : String? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then ev = r.read_string
          when 2 then ty = SubstraitType.decode_from(r.read_sub_reader)
          when 3 then val = Expression.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(val, ty, ev)
      end

      def self.from_proto(bytes : Bytes) : FunctionArgument
        decode_from(SliceReader.new(bytes))
      end
    end

    class ScalarFunctionExpression < Expression
      getter function_reference : UInt32
      getter arguments : Array(FunctionArgument)
      getter output_type : SubstraitType?

      def initialize(
        @function_reference : UInt32,
        @arguments : Array(FunctionArgument),
        @output_type : SubstraitType? = nil,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(3) do
          w.write_uint32_field(1, @function_reference)
          if ot = @output_type
            w.write_message(3) { ot.encode_to(w) }
          end
          @arguments.each { |arg| w.write_message(4) { arg.encode_to(w) } }
        end
      end

      def self.decode_inner(r : SliceReader) : ScalarFunctionExpression
        fn_ref = 0_u32
        args : Array(FunctionArgument)? = nil
        legacy_args : Array(FunctionArgument)? = nil
        out_type : SubstraitType? = nil

        r.each_field do |fn, wt|
          case fn
          when 1 then fn_ref = r.read_uint32
          when 2
            la = legacy_args ||= Array(FunctionArgument).new(2)
            la << FunctionArgument.new(value: Expression.decode_from(r.read_sub_reader))
          when 3 then out_type = SubstraitType.decode_from(r.read_sub_reader)
          when 4
            a = args ||= Array(FunctionArgument).new(2)
            a << FunctionArgument.decode_from(r.read_sub_reader)
          else
            r.skip(wt)
          end
        end
        final_args = args || legacy_args || EMPTY_FUNC_ARGS
        new(fn_ref, final_args, out_type)
      end

      def self.from_proto_inner(bytes : Bytes) : ScalarFunctionExpression
        decode_inner(SliceReader.new(bytes))
      end
    end

    class CastExpression < Expression
      getter target_type : SubstraitType
      getter input : Expression
      getter failure_behavior : FailureBehavior

      def initialize(
        @target_type : SubstraitType,
        @input : Expression,
        @failure_behavior : FailureBehavior = FailureBehavior::ThrowException,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(11) do
          w.write_message(1) { @target_type.encode_to(w) }
          w.write_message(2) { @input.encode_to(w) }
          w.write_int32_field(3, @failure_behavior.value)
        end
      end

      def self.decode_inner(r : SliceReader) : CastExpression
        ty : SubstraitType? = nil
        inp : Expression? = nil
        fb = FailureBehavior::Unspecified
        r.each_field do |fn, wt|
          case fn
          when 1 then ty = SubstraitType.decode_from(r.read_sub_reader)
          when 2 then inp = Expression.decode_from(r.read_sub_reader)
          when 3 then fb = FailureBehavior.from_value?(r.read_int32) || FailureBehavior::Unspecified
          else        r.skip(wt)
          end
        end
        new(
          ty || raise(Error.new("Cast missing target type")),
          inp || raise(Error.new("Cast missing input expression")),
          fb
        )
      end

      def self.from_proto_inner(bytes : Bytes) : CastExpression
        decode_inner(SliceReader.new(bytes))
      end
    end

    struct IfClause
      getter if_expr : Expression
      getter then_expr : Expression

      def initialize(@if_expr : Expression, @then_expr : Expression)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(1) { @if_expr.encode_to(w) }
        w.write_message(2) { @then_expr.encode_to(w) }
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : IfClause
        cond : Expression? = nil
        then_e : Expression? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then cond = Expression.decode_from(r.read_sub_reader)
          when 2 then then_e = Expression.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(
          cond || raise(Error.new("IfClause missing condition")),
          then_e || raise(Error.new("IfClause missing then expression"))
        )
      end

      def self.from_proto(bytes : Bytes) : IfClause
        decode_from(SliceReader.new(bytes))
      end
    end

    class IfThenExpression < Expression
      getter ifs : Array(IfClause)
      getter else_expr : Expression?

      def initialize(@ifs : Array(IfClause), @else_expr : Expression? = nil)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(6) do
          @ifs.each { |ic| w.write_message(1) { ic.encode_to(w) } }
          if el = @else_expr
            w.write_message(2) { el.encode_to(w) }
          end
        end
      end

      def self.decode_inner(r : SliceReader) : IfThenExpression
        ifs = Array(IfClause).new(2)
        else_e : Expression? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then ifs << IfClause.decode_from(r.read_sub_reader)
          when 2 then else_e = Expression.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(ifs, else_e)
      end

      def self.from_proto_inner(bytes : Bytes) : IfThenExpression
        decode_inner(SliceReader.new(bytes))
      end
    end

    struct SortField
      getter expr : Expression
      getter direction : SortDirection

      def initialize(@expr : Expression, @direction : SortDirection = SortDirection::AscNullsLast)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(1) { @expr.encode_to(w) }
        w.write_int32_field(2, @direction.value, emit_default: true)
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : SortField
        ex : Expression? = nil
        dir = SortDirection::AscNullsLast
        r.each_field do |fn, wt|
          case fn
          when 1 then ex = Expression.decode_from(r.read_sub_reader)
          when 2 then dir = SortDirection.from_value?(r.read_int32) || SortDirection::AscNullsLast
          else        r.skip(wt)
          end
        end
        new(ex || raise(Error.new("SortField missing expr")), dir)
      end

      def self.from_proto(bytes : Bytes) : SortField
        decode_from(SliceReader.new(bytes))
      end
    end

    struct AggregateFunction
      getter function_reference : UInt32
      getter arguments : Array(FunctionArgument)
      getter sorts : Array(SortField)
      getter phase : AggregationPhase
      getter output_type : SubstraitType?
      getter invocation : AggregationInvocation

      def initialize(
        @function_reference : UInt32,
        @arguments : Array(FunctionArgument) = EMPTY_FUNC_ARGS,
        @sorts : Array(SortField) = EMPTY_SORT_FIELDS,
        @phase : AggregationPhase = AggregationPhase::InitialToResult,
        @output_type : SubstraitType? = nil,
        @invocation : AggregationInvocation = AggregationInvocation::All,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_uint32_field(1, @function_reference)
        @sorts.each { |s| w.write_message(3) { s.encode_to(w) } }
        w.write_int32_field(4, @phase.value)
        if ot = @output_type
          w.write_message(5) { ot.encode_to(w) }
        end
        w.write_int32_field(6, @invocation.value)
        @arguments.each { |a| w.write_message(7) { a.encode_to(w) } }
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : AggregateFunction
        fn_ref = 0_u32
        first_arg : FunctionArgument? = nil
        args : Array(FunctionArgument)? = nil
        legacy_args : Array(FunctionArgument)? = nil
        sorts : Array(SortField)? = nil
        phase = AggregationPhase::InitialToResult
        out_type : SubstraitType? = nil
        invocation = AggregationInvocation::All

        r.each_field do |fn, wt|
          case fn
          when 1 then fn_ref = r.read_uint32
          when 2
            la = legacy_args ||= Array(FunctionArgument).new(2)
            la << FunctionArgument.new(value: Expression.decode_from(r.read_sub_reader))
          when 3
            s = sorts ||= Array(SortField).new(2)
            s << SortField.decode_from(r.read_sub_reader)
          when 4 then phase = AggregationPhase.from_value?(r.read_int32) || AggregationPhase::Unspecified
          when 5 then out_type = SubstraitType.decode_from(r.read_sub_reader)
          when 6 then invocation = AggregationInvocation.from_value?(r.read_int32) || AggregationInvocation::Unspecified
          when 7
            arg = FunctionArgument.decode_from(r.read_sub_reader)
            if a = args
              a << arg
            elsif fa = first_arg
              a = Array(FunctionArgument).new(2)
              a << fa
              a << arg
              args = a
            else
              first_arg = arg
            end
          else
            r.skip(wt)
          end
        end
        final_args = if a = args
                       a
                     elsif fa = first_arg
                       if fa.type.nil? && fa.enum_val.nil? && (v = fa.value).is_a?(FieldReferenceExpression) &&
                          v.outer_reference_steps.nil? && v.field_index >= 0 && v.field_index < 64
                         FieldReferenceExpression::SINGLE_FIELD_ARG_ARRAYS.to_unsafe[v.field_index]
                       else
                         [fa]
                       end
                     else
                       legacy_args || EMPTY_FUNC_ARGS
                     end
        new(fn_ref, final_args, sorts || EMPTY_SORT_FIELDS, phase, out_type, invocation)
      end

      def self.from_proto(bytes : Bytes) : AggregateFunction
        decode_from(SliceReader.new(bytes))
      end
    end

    # ------------------------------------------------------------------
    # Substrait Relations (`substrait/algebra.proto`)
    # ------------------------------------------------------------------
    struct RelCommon
      getter emit_output_mapping : Array(Int32)?

      def initialize(@emit_output_mapping : Array(Int32)? = nil)
      end

      def self.direct : RelCommon
        new(nil)
      end

      def self.emit(mapping : Array(Int32)) : RelCommon
        new(mapping)
      end

      def encode_to(w : FastWriterRef) : Nil
        if mapping = @emit_output_mapping
          w.write_message(2) do
            w.write_packed_int32_field(1, mapping)
          end
        else
          w.write_empty_message_field(1)
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : RelCommon
        mapping : Array(Int32)? = nil
        r.each_field do |fn, wt|
          case fn
          when 1
            r.skip(wt)
            mapping = nil
          when 2
            arr = [] of Int32
            er = r.read_sub_reader
            er.each_field do |efn, ewt|
              efn == 1 ? er.read_packed_int32(ewt, arr) : er.skip(ewt)
            end
            mapping = arr
          else
            r.skip(wt)
          end
        end
        new(mapping)
      end

      def self.from_proto(bytes : Bytes) : RelCommon
        decode_from(SliceReader.new(bytes))
      end
    end

    enum SubstraitJoinType : Int32
      Unspecified = 0
      Inner       = 1
      Outer       = 2
      Left        = 3
      Right       = 4
      LeftSemi    = 5
      LeftAnti    = 6
    end

    struct AggregateGrouping
      getter grouping_expressions : Array(Expression)
      getter expression_references : Array(Int32)

      def initialize(
        @grouping_expressions : Array(Expression) = EMPTY_EXPRS,
        @expression_references : Array(Int32) = EMPTY_INT32S,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        @grouping_expressions.each { |e| w.write_message(1) { e.encode_to(w) } }
        w.write_packed_int32_field(2, @expression_references) unless @expression_references.empty?
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : AggregateGrouping
        exprs : Array(Expression)? = nil
        refs : Array(Int32)? = nil
        has_single_ref = false
        single_ref = 0
        r.each_field do |fn, wt|
          case fn
          when 1
            es = exprs ||= Array(Expression).new(2)
            es << Expression.decode_from(r.read_sub_reader)
          when 2
            if refs.nil? && !has_single_ref
              if wt == Flight::Protobuf::WIRE_VARINT
                single_ref = r.read_int32
                has_single_ref = true
              elsif wt == Flight::Protobuf::WIRE_LEN
                sub = r.read_sub_reader
                if sub.remaining?
                  v0 = sub.read_int32
                  if !sub.remaining?
                    single_ref = v0
                    has_single_ref = true
                  else
                    rf = Array(Int32).new(4)
                    rf << v0
                    while sub.remaining?
                      rf << sub.read_int32
                    end
                    refs = rf
                  end
                end
              else
                r.skip(wt)
              end
            else
              rf = refs ||= begin
                a = Array(Int32).new(4)
                a << single_ref if has_single_ref
                a
              end
              r.read_packed_int32(wt, rf)
            end
          else
            r.skip(wt)
          end
        end
        final_refs = if rf = refs
                       rf
                     elsif has_single_ref
                       if single_ref >= 0 && single_ref < 16
                         SINGLE_INT32_ARRAYS.to_unsafe[single_ref]
                       else
                         [single_ref]
                       end
                     else
                       EMPTY_INT32S
                     end
        new(exprs || EMPTY_EXPRS, final_refs)
      end

      def self.from_proto(bytes : Bytes) : AggregateGrouping
        decode_from(SliceReader.new(bytes))
      end
    end

    struct AggregateMeasure
      getter measure : AggregateFunction
      getter filter : Expression?

      def initialize(@measure : AggregateFunction, @filter : Expression? = nil)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(1) { @measure.encode_to(w) }
        if f = @filter
          w.write_message(2) { f.encode_to(w) }
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : AggregateMeasure
        meas : AggregateFunction? = nil
        filt : Expression? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then meas = AggregateFunction.decode_from(r.read_sub_reader)
          when 2 then filt = Expression.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(meas || raise(Error.new("AggregateRel.Measure missing measure")), filt)
      end

      def self.from_proto(bytes : Bytes) : AggregateMeasure
        decode_from(SliceReader.new(bytes))
      end
    end

    enum SubstraitSetOp : Int32
      Unspecified             = 0
      MinusPrimary            = 1
      MinusMultiset           = 2
      IntersectionPrimary     = 3
      IntersectionMultiset    = 4
      UnionDistinct           = 5
      UnionAll                = 6
      MinusPrimaryAll         = 7
      IntersectionMultisetAll = 8
      MinusMultisetAll        = 9
    end

    enum WindowBoundsType : Int32
      Unspecified = 0
      Rows        = 1
      Range       = 2
    end

    enum WindowBoundKind : UInt8
      Preceding
      Following
      CurrentRow
      Unbounded
    end

    struct WindowBound
      getter kind : WindowBoundKind
      getter offset : Int64

      def initialize(@kind : WindowBoundKind, @offset : Int64 = 0_i64)
      end

      def encode_to(w : FastWriterRef) : Nil
        case @kind
        when .preceding?
          w.write_message(1) { w.write_int64_field(1, @offset, emit_default: true) }
        when .following?
          w.write_message(2) { w.write_int64_field(1, @offset, emit_default: true) }
        when .current_row?
          w.write_empty_message_field(3)
        when .unbounded?
          w.write_empty_message_field(4)
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : WindowBound
        r.each_field do |fn, wt|
          case fn
          when 1
            off = 0_i64
            sr = r.read_sub_reader
            sr.each_field { |sfn, swt| sfn == 1 ? (off = sr.read_int64) : sr.skip(swt) }
            return new(WindowBoundKind::Preceding, off)
          when 2
            off = 0_i64
            sr = r.read_sub_reader
            sr.each_field { |sfn, swt| sfn == 1 ? (off = sr.read_int64) : sr.skip(swt) }
            return new(WindowBoundKind::Following, off)
          when 3
            r.skip(wt)
            return new(WindowBoundKind::CurrentRow)
          when 4
            r.skip(wt)
            return new(WindowBoundKind::Unbounded)
          else
            r.skip(wt)
          end
        end
        new(WindowBoundKind::Unbounded)
      end

      def self.from_proto(bytes : Bytes) : WindowBound
        decode_from(SliceReader.new(bytes))
      end
    end

    class WindowFunctionExpression < Expression
      getter function_reference : UInt32
      getter arguments : Array(FunctionArgument)
      getter partitions : Array(Expression)
      getter sorts : Array(SortField)
      getter upper_bound : WindowBound?
      getter lower_bound : WindowBound?
      getter phase : AggregationPhase
      getter output_type : SubstraitType?
      getter bounds_type : WindowBoundsType

      def initialize(
        @function_reference : UInt32,
        @arguments : Array(FunctionArgument) = EMPTY_FUNC_ARGS,
        @partitions : Array(Expression) = EMPTY_EXPRS,
        @sorts : Array(SortField) = EMPTY_SORT_FIELDS,
        @upper_bound : WindowBound? = nil,
        @lower_bound : WindowBound? = nil,
        @phase : AggregationPhase = AggregationPhase::InitialToResult,
        @output_type : SubstraitType? = nil,
        @bounds_type : WindowBoundsType = WindowBoundsType::Unspecified,
      )
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(5) do
          w.write_uint32_field(1, @function_reference)
          @partitions.each { |p| w.write_message(3) { p.encode_to(w) } }
          @sorts.each { |s| w.write_message(4) { s.encode_to(w) } }
          if ub = @upper_bound
            w.write_message(5) { ub.encode_to(w) }
          end
          if lb = @lower_bound
            w.write_message(6) { lb.encode_to(w) }
          end
          w.write_int32_field(7, @phase.value)
          if ot = @output_type
            w.write_message(8) { ot.encode_to(w) }
          end
          @arguments.each { |a| w.write_message(9) { a.encode_to(w) } }
          w.write_int32_field(10, @bounds_type.value)
        end
      end

      def self.decode_inner(r : SliceReader) : WindowFunctionExpression
        fn_ref = 0_u32
        args : Array(FunctionArgument)? = nil
        parts : Array(Expression)? = nil
        sorts : Array(SortField)? = nil
        ub : WindowBound? = nil
        lb : WindowBound? = nil
        phase = AggregationPhase::Unspecified
        out_type : SubstraitType? = nil
        btype = WindowBoundsType::Unspecified

        r.each_field do |fn, wt|
          case fn
          when 1 then fn_ref = r.read_uint32
          when 2
            a = args ||= Array(FunctionArgument).new(2)
            a << FunctionArgument.new(value: Expression.decode_from(r.read_sub_reader))
          when 3
            p = parts ||= Array(Expression).new(2)
            p << Expression.decode_from(r.read_sub_reader)
          when 4
            s = sorts ||= Array(SortField).new(2)
            s << SortField.decode_from(r.read_sub_reader)
          when 5 then ub = WindowBound.decode_from(r.read_sub_reader)
          when 6 then lb = WindowBound.decode_from(r.read_sub_reader)
          when 7 then phase = AggregationPhase.from_value?(r.read_int32) || AggregationPhase::Unspecified
          when 8 then out_type = SubstraitType.decode_from(r.read_sub_reader)
          when 9
            a = args ||= Array(FunctionArgument).new(2)
            a << FunctionArgument.decode_from(r.read_sub_reader)
          when 10 then btype = WindowBoundsType.from_value?(r.read_int32) || WindowBoundsType::Unspecified
          else         r.skip(wt)
          end
        end
        new(fn_ref, args || EMPTY_FUNC_ARGS, parts || EMPTY_EXPRS, sorts || EMPTY_SORT_FIELDS, ub, lb, phase, out_type, btype)
      end

      def self.from_proto_inner(bytes : Bytes) : WindowFunctionExpression
        decode_inner(SliceReader.new(bytes))
      end
    end

    abstract class Rel
      getter common : RelCommon

      def initialize(@common : RelCommon = RelCommon.direct)
      end

      abstract def encode_to(w : FastWriterRef) : Nil

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : Rel
        r.each_field do |fn, wt|
          case fn
          when  1 then return ReadRel.decode_inner(r.read_sub_reader)
          when  2 then return FilterRel.decode_inner(r.read_sub_reader)
          when  3 then return FetchRel.decode_inner(r.read_sub_reader)
          when  4 then return AggregateRel.decode_inner(r.read_sub_reader)
          when  5 then return SortRel.decode_inner(r.read_sub_reader)
          when  6 then return JoinRel.decode_inner(r.read_sub_reader)
          when  7 then return ProjectRel.decode_inner(r.read_sub_reader)
          when  8 then return SetRel.decode_inner(r.read_sub_reader)
          when 12 then return CrossRel.decode_inner(r.read_sub_reader)
          else         r.skip(wt)
          end
        end
        raise UnsupportedError.new("Unsupported or empty substrait.Rel variant")
      end

      def self.from_proto(bytes : Bytes) : Rel
        decode_from(SliceReader.new(bytes))
      end
    end

    class SetRel < Rel
      getter inputs : Array(Rel)
      getter op : SubstraitSetOp

      def initialize(@inputs : Array(Rel), @op : SubstraitSetOp, common : RelCommon = RelCommon.direct)
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(8) do
          w.write_message(1) { @common.encode_to(w) }
          @inputs.each { |inp| w.write_message(2) { inp.encode_to(w) } }
          w.write_int32_field(3, @op.value)
        end
      end

      def self.decode_inner(r : SliceReader) : SetRel
        common = RelCommon.direct
        inputs = Array(Rel).new(2)
        op = SubstraitSetOp::Unspecified

        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then inputs << Rel.decode_from(r.read_sub_reader)
          when 3 then op = SubstraitSetOp.from_value?(r.read_int32) || SubstraitSetOp::Unspecified
          else        r.skip(wt)
          end
        end
        new(inputs, op, common)
      end

      def self.from_proto_inner(bytes : Bytes) : SetRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    class CrossRel < Rel
      getter left : Rel
      getter right : Rel

      def initialize(@left : Rel, @right : Rel, common : RelCommon = RelCommon.direct)
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(12) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2) { @left.encode_to(w) }
          w.write_message(3) { @right.encode_to(w) }
        end
      end

      def self.decode_inner(r : SliceReader) : CrossRel
        common = RelCommon.direct
        left : Rel? = nil
        right : Rel? = nil

        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then left = Rel.decode_from(r.read_sub_reader)
          when 3 then right = Rel.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(
          left || raise(Error.new("CrossRel missing left")),
          right || raise(Error.new("CrossRel missing right")),
          common
        )
      end

      def self.from_proto_inner(bytes : Bytes) : CrossRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    class ReadRel < Rel
      getter base_schema : NamedStruct
      getter filter : Expression?
      getter best_effort_filter : Expression?
      getter projection : MaskExpression?
      getter named_table : Array(String)?
      getter? virtual_table : Bool
      getter virtual_row_count : Int32

      def initialize(
        @base_schema : NamedStruct,
        @named_table : Array(String)? = nil,
        @filter : Expression? = nil,
        @projection : MaskExpression? = nil,
        @virtual_table : Bool = false,
        common : RelCommon = RelCommon.direct,
        @best_effort_filter : Expression? = nil,
        @virtual_row_count : Int32 = 0,
      )
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(1) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2) { @base_schema.encode_to(w) }
          if f = @filter
            w.write_message(3) { f.encode_to(w) }
          end
          if p = @projection
            w.write_message(4) { p.encode_to(w) }
          end
          if @virtual_table
            w.write_message(5) do
              @virtual_row_count.times { w.write_empty_message_field(1) }
            end
          elsif nt = @named_table
            w.write_message(7) do
              nt.each { |part| w.write_string_field(1, part, emit_empty: true) }
            end
          end
          if bf = @best_effort_filter
            w.write_message(11) { bf.encode_to(w) }
          end
        end
      end

      def self.decode_inner(r : SliceReader) : ReadRel
        common = RelCommon.direct
        base : NamedStruct? = nil
        filt : Expression? = nil
        best_filt : Expression? = nil
        proj : MaskExpression? = nil
        named : Array(String)? = nil
        virtual = false
        vrows = 0

        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then base = NamedStruct.decode_from(r.read_sub_reader)
          when 3 then filt = Expression.decode_from(r.read_sub_reader)
          when 4 then proj = MaskExpression.decode_from(r.read_sub_reader)
          when 5
            virtual = true
            vr = r.read_sub_reader
            vr.each_field do |vfn, vwt|
              vrows += 1 if vfn == 1 || vfn == 2
              vr.skip(vwt)
            end
          when 7
            parts = Array(String).new(1)
            nr = r.read_sub_reader
            nr.each_field do |nfn, nwt|
              nfn == 1 ? (parts << nr.read_string) : nr.skip(nwt)
            end
            named = parts
          when 11 then best_filt = Expression.decode_from(r.read_sub_reader)
          else
            r.skip(wt)
          end
        end
        new(base || NamedStruct.new, named, filt, proj, virtual, common, best_filt, vrows)
      end

      def self.from_proto_inner(bytes : Bytes) : ReadRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    class FilterRel < Rel
      getter input : Rel
      getter condition : Expression

      def initialize(@input : Rel, @condition : Expression, common : RelCommon = RelCommon.direct)
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(2) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2) { @input.encode_to(w) }
          w.write_message(3) { @condition.encode_to(w) }
        end
      end

      def self.decode_inner(r : SliceReader) : FilterRel
        common = RelCommon.direct
        inp : Rel? = nil
        cond : Expression? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then inp = Rel.decode_from(r.read_sub_reader)
          when 3 then cond = Expression.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(
          inp || raise(Error.new("FilterRel missing input")),
          cond || raise(Error.new("FilterRel missing condition")),
          common
        )
      end

      def self.from_proto_inner(bytes : Bytes) : FilterRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    class FetchRel < Rel
      getter input : Rel
      getter offset : Int64
      getter count : Int64

      def initialize(@input : Rel, @offset : Int64 = 0_i64, @count : Int64 = -1_i64, common : RelCommon = RelCommon.direct)
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(3) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2) { @input.encode_to(w) }
          if @offset != 0_i64
            w.write_message(5) do
              w.write_message(1) { w.write_int64_field(7, @offset, emit_default: true) }
            end
          end
          if @count >= 0_i64
            w.write_message(6) do
              w.write_message(1) { w.write_int64_field(7, @count, emit_default: true) }
            end
          end
        end
      end

      def self.decode_inner(r : SliceReader) : FetchRel
        common = RelCommon.direct
        inp : Rel? = nil
        offset = 0_i64
        count = 0_i64
        has_legacy_count = false
        has_count_expr = false
        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then inp = Rel.decode_from(r.read_sub_reader)
          when 3 then offset = r.read_int64
          when 4
            count = r.read_int64
            has_legacy_count = true
          when 5
            offset = extract_int64_expr(Expression.decode_from(r.read_sub_reader), default_on_null: 0_i64)
          when 6
            has_count_expr = true
            count = extract_int64_expr(Expression.decode_from(r.read_sub_reader), default_on_null: -1_i64)
          else
            r.skip(wt)
          end
        end
        if !has_count_expr && !has_legacy_count
          count = -1_i64
        end
        new(inp || raise(Error.new("FetchRel missing input")), offset, count, common)
      end

      def self.from_proto_inner(bytes : Bytes) : FetchRel
        decode_inner(SliceReader.new(bytes))
      end

      private def self.extract_int64_expr(expr : Expression, default_on_null : Int64) : Int64
        unless expr.is_a?(LiteralExpression)
          raise UnsupportedError.new("FetchRel only supports literal offset/count expressions")
        end
        case expr.kind
        when .null? then default_on_null
        when .i8?   then expr.value.as(Int8).to_i64
        when .i16?  then expr.value.as(Int16).to_i64
        when .i32?  then expr.value.as(Int32).to_i64
        when .i64?  then expr.value.as(Int64)
        else             raise UnsupportedError.new("FetchRel literal must be an integer, got #{expr.kind}")
        end
      end
    end

    class AggregateRel < Rel
      getter input : Rel
      getter groupings : Array(AggregateGrouping)
      getter measures : Array(AggregateMeasure)
      getter grouping_expressions : Array(Expression)

      def initialize(
        @input : Rel,
        @groupings : Array(AggregateGrouping) = EMPTY_GROUPINGS,
        @measures : Array(AggregateMeasure) = EMPTY_MEASURES,
        @grouping_expressions : Array(Expression) = EMPTY_EXPRS,
        common : RelCommon = RelCommon.direct,
      )
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(4, 2) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2, 2) { @input.encode_to(w) }
          @groupings.each { |g| w.write_message(3) { g.encode_to(w) } }
          @measures.each { |m| w.write_message(4) { m.encode_to(w) } }
          @grouping_expressions.each { |ge| w.write_message(5) { ge.encode_to(w) } }
        end
      end

      SINGLE_GROUPING_REF0 = [AggregateGrouping.new(EMPTY_EXPRS, SINGLE_INT32_ARRAYS[0])]

      def self.decode_inner(r : SliceReader) : AggregateRel
        common = RelCommon.direct
        inp : Rel? = nil
        first_g : AggregateGrouping? = nil
        groupings : Array(AggregateGrouping)? = nil
        measures : Array(AggregateMeasure)? = nil
        first_ge : Expression? = nil
        grouping_exprs : Array(Expression)? = nil

        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then inp = Rel.decode_from(r.read_sub_reader)
          when 3
            g_val = AggregateGrouping.decode_from(r.read_sub_reader)
            if gs = groupings
              gs << g_val
            elsif fg = first_g
              gs = Array(AggregateGrouping).new(2)
              gs << fg
              gs << g_val
              groupings = gs
            else
              first_g = g_val
            end
          when 4
            m = measures ||= Array(AggregateMeasure).new(2)
            m << AggregateMeasure.decode_from(r.read_sub_reader)
          when 5
            ge_val = Expression.decode_from(r.read_sub_reader)
            if ges = grouping_exprs
              ges << ge_val
            elsif fge = first_ge
              ges = Array(Expression).new(2)
              ges << fge
              ges << ge_val
              grouping_exprs = ges
            else
              first_ge = ge_val
            end
          else
            r.skip(wt)
          end
        end
        final_groupings = if gs = groupings
                            gs
                          elsif fg = first_g
                            if fg.grouping_expressions.empty? && fg.expression_references.same?(SINGLE_INT32_ARRAYS[0])
                              SINGLE_GROUPING_REF0
                            else
                              [fg]
                            end
                          else
                            EMPTY_GROUPINGS
                          end
        final_ges = if ges = grouping_exprs
                      ges
                    elsif fge = first_ge
                      if fge.is_a?(FieldReferenceExpression) && fge.outer_reference_steps.nil? &&
                         fge.field_index >= 0 && fge.field_index < 64
                        FieldReferenceExpression::SINGLE_FIELD_EXPR_ARRAYS.to_unsafe[fge.field_index]
                      else
                        [fge]
                      end
                    else
                      EMPTY_EXPRS
                    end
        new(
          inp || raise(Error.new("AggregateRel missing input")),
          final_groupings,
          measures || EMPTY_MEASURES,
          final_ges,
          common
        )
      end

      def self.from_proto_inner(bytes : Bytes) : AggregateRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    class SortRel < Rel
      getter input : Rel
      getter sorts : Array(SortField)

      def initialize(@input : Rel, @sorts : Array(SortField), common : RelCommon = RelCommon.direct)
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(5) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2) { @input.encode_to(w) }
          @sorts.each { |s| w.write_message(3) { s.encode_to(w) } }
        end
      end

      def self.decode_inner(r : SliceReader) : SortRel
        common = RelCommon.direct
        inp : Rel? = nil
        sorts = Array(SortField).new(2)
        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then inp = Rel.decode_from(r.read_sub_reader)
          when 3 then sorts << SortField.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(inp || raise(Error.new("SortRel missing input")), sorts, common)
      end

      def self.from_proto_inner(bytes : Bytes) : SortRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    class JoinRel < Rel
      getter left : Rel
      getter right : Rel
      getter expression : Expression?
      getter post_join_filter : Expression?
      getter join_type : SubstraitJoinType

      def initialize(
        @left : Rel,
        @right : Rel,
        @expression : Expression? = nil,
        @post_join_filter : Expression? = nil,
        @join_type : SubstraitJoinType = SubstraitJoinType::Inner,
        common : RelCommon = RelCommon.direct,
      )
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(6) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2) { @left.encode_to(w) }
          w.write_message(3) { @right.encode_to(w) }
          if ex = @expression
            w.write_message(4) { ex.encode_to(w) }
          end
          if pf = @post_join_filter
            w.write_message(5) { pf.encode_to(w) }
          end
          w.write_int32_field(6, @join_type.value)
        end
      end

      def self.decode_inner(r : SliceReader) : JoinRel
        common = RelCommon.direct
        left : Rel? = nil
        right : Rel? = nil
        expr : Expression? = nil
        post : Expression? = nil
        jtype = SubstraitJoinType::Unspecified

        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then left = Rel.decode_from(r.read_sub_reader)
          when 3 then right = Rel.decode_from(r.read_sub_reader)
          when 4 then expr = Expression.decode_from(r.read_sub_reader)
          when 5 then post = Expression.decode_from(r.read_sub_reader)
          when 6 then jtype = SubstraitJoinType.from_value?(r.read_int32) || SubstraitJoinType::Unspecified
          else        r.skip(wt)
          end
        end
        new(
          left || raise(Error.new("JoinRel missing left")),
          right || raise(Error.new("JoinRel missing right")),
          expr,
          post,
          jtype,
          common
        )
      end

      def self.from_proto_inner(bytes : Bytes) : JoinRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    class ProjectRel < Rel
      getter input : Rel
      getter expressions : Array(Expression)

      def initialize(@input : Rel, @expressions : Array(Expression), common : RelCommon = RelCommon.direct)
        super(common)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(7, 2) do
          w.write_message(1) { @common.encode_to(w) }
          w.write_message(2, 2) { @input.encode_to(w) }
          @expressions.each { |e| w.write_message(3) { e.encode_to(w) } }
        end
      end

      def self.decode_inner(r : SliceReader) : ProjectRel
        common = RelCommon.direct
        inp : Rel? = nil
        exprs = Array(Expression).new(4)
        r.each_field do |fn, wt|
          case fn
          when 1 then common = RelCommon.decode_from(r.read_sub_reader)
          when 2 then inp = Rel.decode_from(r.read_sub_reader)
          when 3 then exprs << Expression.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(inp || raise(Error.new("ProjectRel missing input")), exprs, common)
      end

      def self.from_proto_inner(bytes : Bytes) : ProjectRel
        decode_inner(SliceReader.new(bytes))
      end
    end

    struct RelRoot
      getter input : Rel
      getter names : Array(String)

      def initialize(@input : Rel, @names : Array(String) = EMPTY_STRINGS)
      end

      def encode_to(w : FastWriterRef) : Nil
        w.write_message(1, 2) { @input.encode_to(w) }
        @names.each { |n| w.write_string_field(2, n, emit_empty: true) }
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : RelRoot
        inp : Rel? = nil
        names : Array(String)? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then inp = Rel.decode_from(r.read_sub_reader)
          when 2
            ns = names ||= Array(String).new(4)
            ns << r.read_string
          else
            r.skip(wt)
          end
        end
        new(inp || raise(Error.new("RelRoot missing input")), names || EMPTY_STRINGS)
      end

      def self.from_proto(bytes : Bytes) : RelRoot
        decode_from(SliceReader.new(bytes))
      end
    end

    struct PlanRel
      getter rel : Rel?
      getter root : RelRoot?

      def initialize(@rel : Rel? = nil, @root : RelRoot? = nil)
      end

      def encode_to(w : FastWriterRef) : Nil
        if r = @rel
          w.write_message(1, 2) { r.encode_to(w) }
        elsif rt = @root
          w.write_message(2, 2) { rt.encode_to(w) }
        end
      end

      def to_proto : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.decode_from(r : SliceReader) : PlanRel
        rel : Rel? = nil
        root : RelRoot? = nil
        r.each_field do |fn, wt|
          case fn
          when 1 then rel = Rel.decode_from(r.read_sub_reader)
          when 2 then root = RelRoot.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(rel, root)
      end

      def self.from_proto(bytes : Bytes) : PlanRel
        decode_from(SliceReader.new(bytes))
      end
    end

    # Structured inspectable representation of `substrait.Plan`.
    class SubstraitPlan
      getter version : Version
      getter extension_uris : Array(SimpleExtensionURI)
      getter extensions : Array(SimpleExtensionDeclaration)
      getter relations : Array(PlanRel)
      getter expected_type_urls : Array(String)
      property enhancement_type_url : String?
      property enhancement_value : Bytes?
      property optimizations : Array(ProtoAny)

      def initialize(
        @version : Version = Version.new,
        @extension_uris : Array(SimpleExtensionURI) = EMPTY_URIS,
        @extensions : Array(SimpleExtensionDeclaration) = EMPTY_EXTS,
        @relations : Array(PlanRel) = EMPTY_PLAN_RELS,
        @expected_type_urls : Array(String) = EMPTY_STRINGS,
        @enhancement_type_url : String? = nil,
        @enhancement_value : Bytes? = nil,
        @optimizations : Array(ProtoAny) = EMPTY_PROTO_ANYS,
      )
      end

      def advanced_extensions : AdvancedExtension?
        return nil if @enhancement_type_url.nil? && @enhancement_value.nil? && @optimizations.empty?
        enh = if @enhancement_type_url || @enhancement_value
                ProtoAny.new(@enhancement_type_url || "", @enhancement_value || Bytes.empty)
              else
                nil
              end
        AdvancedExtension.new(@optimizations, enh)
      end

      def advanced_extensions=(ext : AdvancedExtension?) : Nil
        if ext
          @optimizations = ext.optimizations
          if enh = ext.enhancement
            @enhancement_type_url = enh.type_url
            @enhancement_value = enh.value
          else
            @enhancement_type_url = nil
            @enhancement_value = nil
          end
        else
          @optimizations = [] of ProtoAny
          @enhancement_type_url = nil
          @enhancement_value = nil
        end
      end

      def function_names : Array(String)
        @extensions.compact_map { |ext| ext.extension_function.try(&.name) }
      end

      def type_names : Array(String)
        @extensions.compact_map { |ext| ext.extension_type.try(&.name) }
      end

      def encode_to(w : FastWriterRef) : Nil
        @extension_uris.each { |u| w.write_message(8) { u.encode_to(w) } }
        @extensions.each { |e| w.write_message(2) { e.encode_to(w) } }
        @relations.each { |rel| w.write_message(3, 2) { rel.encode_to(w) } }
        if !@enhancement_type_url.nil? || !@enhancement_value.nil? || !@optimizations.empty?
          w.write_message(4) do
            @optimizations.each { |opt| w.write_message(1) { opt.encode_to(w) } }
            if @enhancement_type_url || @enhancement_value
              w.write_message(2) do
                if url = @enhancement_type_url
                  w.write_string_field(1, url)
                end
                if val = @enhancement_value
                  w.write_bytes_field(2, val)
                end
              end
            end
          end
        end
        @expected_type_urls.each { |url| w.write_string_field(5, url) }
        w.write_message(6) { @version.encode_to(w) }
      end

      def to_protobuf : Bytes
        Flight::Protobuf.encode_fast { |w| encode_to(w) }
      end

      def self.from_protobuf(bytes : Bytes) : SubstraitPlan
        version = Version.new(0_u32, 0_u32, 0_u32, "", "")
        uris : Array(SimpleExtensionURI)? = nil
        exts : Array(SimpleExtensionDeclaration)? = nil
        rels : Array(PlanRel)? = nil
        urls : Array(String)? = nil
        enh_type_url : String? = nil
        enh_value : Bytes? = nil
        opts : Array(ProtoAny)? = nil

        r = SliceReader.new(bytes)
        r.each_field do |fn, wt|
          case fn
          when 1, 8
            u = uris ||= Array(SimpleExtensionURI).new(4)
            u << SimpleExtensionURI.decode_from(r.read_sub_reader)
          when 2
            e = exts ||= Array(SimpleExtensionDeclaration).new(4)
            e << SimpleExtensionDeclaration.decode_from(r.read_sub_reader)
          when 3
            rl = rels ||= Array(PlanRel).new(1)
            rl << PlanRel.decode_from(r.read_sub_reader)
          when 4
            adv = AdvancedExtension.decode_from(r.read_sub_reader)
            opts = adv.optimizations
            if enh = adv.enhancement
              enh_type_url = enh.type_url
              enh_value = enh.value
            end
          when 5
            ul = urls ||= Array(String).new(2)
            ul << r.read_string
          when 6 then version = Version.decode_from(r.read_sub_reader)
          else        r.skip(wt)
          end
        end
        new(
          version,
          uris || EMPTY_URIS,
          exts || EMPTY_EXTS,
          rels || EMPTY_PLAN_RELS,
          urls || EMPTY_STRINGS,
          enh_type_url,
          enh_value,
          opts || EMPTY_PROTO_ANYS
        )
      end
    end

    # ------------------------------------------------------------------
    # Querious <-> Substrait Plan Codec
    # ------------------------------------------------------------------
    class Codec
      # Encodes a `LogicalPlan` into an inspectable `SubstraitPlan`.
      def self.to_plan_message(plan : LogicalPlan) : SubstraitPlan
        Encoder.new.encode(plan)
      end

      # Encodes a `LogicalPlan` directly into Substrait Protobuf wire bytes.
      def self.encode(plan : LogicalPlan) : Bytes
        to_plan_message(plan).to_protobuf
      end

      # Decodes a `SubstraitPlan` back into a `LogicalPlan` bound to `session`.
      def self.from_plan_message(plan_msg : SubstraitPlan, session : Session) : LogicalPlan
        Decoder.new(plan_msg, session).decode
      end

      # Decodes Substrait Protobuf wire bytes into a `LogicalPlan` bound to `session`.
      def self.decode(bytes : Bytes, session : Session) : LogicalPlan
        from_plan_message(SubstraitPlan.from_protobuf(bytes), session)
      end

      # ----------------------------------------------------------------
      # Encoder: Querious::LogicalPlan -> SubstraitPlan
      # ----------------------------------------------------------------
      private class Encoder
        @uri_anchors = {} of String => UInt32
        @extension_uris = [] of SimpleExtensionURI
        @fn_anchors = {} of {String, String} => UInt32
        @type_anchors = {} of {String, String} => UInt32
        @extensions = [] of SimpleExtensionDeclaration
        @next_anchor = 1_u32

        def encode(plan : LogicalPlan) : SubstraitPlan
          root_rel = encode_rel(plan)
          root = RelRoot.new(root_rel, plan.schema.column_names)
          SubstraitPlan.new(
            version: Version.new,
            extension_uris: @extension_uris,
            extensions: @extensions,
            relations: [PlanRel.new(root: root)]
          )
        end

        private def intern_uri(uri : String) : UInt32
          @uri_anchors[uri]? || begin
            anchor = (@extension_uris.size + 1).to_u32
            @uri_anchors[uri] = anchor
            @extension_uris << SimpleExtensionURI.new(anchor, uri)
            anchor
          end
        end

        private def intern_function(uri : String, name : String) : UInt32
          key = {uri, name}
          @fn_anchors[key]? || begin
            uri_ref = intern_uri(uri)
            anchor = @next_anchor
            @next_anchor += 1_u32
            @fn_anchors[key] = anchor
            @extensions << SimpleExtensionDeclaration.for_function(uri_ref, anchor, name)
            anchor
          end
        end

        private def intern_type(uri : String, name : String) : UInt32
          key = {uri, name}
          @type_anchors[key]? || begin
            uri_ref = intern_uri(uri)
            anchor = @next_anchor
            @next_anchor += 1_u32
            @type_anchors[key] = anchor
            @extensions << SimpleExtensionDeclaration.for_type(uri_ref, anchor, name)
            anchor
          end
        end

        private def encode_rel(plan : LogicalPlan) : Rel
          case plan
          when Plan::TableScan
            encode_table_scan(plan)
          when Plan::EmptyRelation
            base = encode_schema(plan.schema)
            ReadRel.new(base_schema: base, virtual_table: true, virtual_row_count: plan.produce_one_row? ? 1 : 0)
          when Plan::Filter
            inp = encode_rel(plan.input)
            cond = encode_expr(plan.predicate, plan.input.schema)
            FilterRel.new(inp, cond)
          when Plan::Projection
            encode_projection(plan)
          when Plan::Aggregate
            encode_aggregate(plan)
          when Plan::Distinct
            encode_distinct(plan)
          when Plan::Join
            encode_join(plan)
          when Plan::CrossJoin
            CrossRel.new(encode_rel(plan.left), encode_rel(plan.right))
          when Plan::SetOp
            encode_set_op(plan)
          when Plan::Window
            encode_window(plan)
          when Plan::Sort
            encode_sort(plan)
          when Plan::Limit
            inp = encode_rel(plan.input)
            FetchRel.new(inp, offset: plan.skip, count: plan.fetch || -1_i64)
          when Plan::SharedCte
            encode_rel(plan.input)
          else
            raise UnsupportedError.new("Substrait encoder does not support #{plan.class}")
          end
        end

        private def encode_distinct(plan : Plan::Distinct) : Rel
          inp_rel = encode_rel(plan.input)
          in_schema = plan.input.schema
          g_exprs = Array(Expression).new(in_schema.size) do |i|
            FieldReferenceExpression.new(i).as(Expression)
          end
          groupings = g_exprs.empty? ? [] of AggregateGrouping : [AggregateGrouping.new(g_exprs)]
          AggregateRel.new(inp_rel, groupings, [] of AggregateMeasure)
        end

        private def encode_set_op(plan : Plan::SetOp) : Rel
          op = case plan.kind
               when .union?
                 plan.all? ? SubstraitSetOp::UnionAll : SubstraitSetOp::UnionDistinct
               when .intersect?
                 plan.all? ? SubstraitSetOp::IntersectionMultisetAll : SubstraitSetOp::IntersectionPrimary
               when .except?
                 plan.all? ? SubstraitSetOp::MinusPrimaryAll : SubstraitSetOp::MinusPrimary
               else
                 raise UnsupportedError.new("Unsupported SetOpKind #{plan.kind}")
               end
          SetRel.new([encode_rel(plan.left), encode_rel(plan.right)], op)
        end

        private def encode_window(plan : Plan::Window) : Rel
          inp_rel = encode_rel(plan.input)
          in_schema = plan.input.schema
          exprs = plan.window_exprs.map do |we|
            unwrapped = we.is_a?(AliasExpr) ? we.expr.as(WindowExpr) : we.as(WindowExpr)
            encode_window_function(unwrapped, in_schema).as(Expression)
          end
          # ProjectRel with RelCommon.direct appends the window columns after all input columns
          ProjectRel.new(inp_rel, exprs, RelCommon.direct)
        end

        private def encode_window_function(we : WindowExpr, schema : Columnar::Schema) : WindowFunctionExpression
          uri, fn_name = case we.func
                         when .row_number? then {URI_WINDOW_FNS, "row_number"}
                         when .rank?       then {URI_WINDOW_FNS, "rank"}
                         when .dense_rank? then {URI_WINDOW_FNS, "dense_rank"}
                         when .lag?        then {URI_WINDOW_FNS, "lag"}
                         when .lead?       then {URI_WINDOW_FNS, "lead"}
                         when .sum?        then {URI_AGG_ARITHMETIC, "sum"}
                         when .avg?        then {URI_AGG_ARITHMETIC, "avg"}
                         when .min?        then {URI_AGG_ARITHMETIC, "min"}
                         when .max?        then {URI_AGG_ARITHMETIC, "max"}
                         when .count_all?  then {URI_AGG_GENERIC, "count"}
                         when .count?      then {URI_AGG_GENERIC, "count"}
                         else                   raise UnsupportedError.new("Unsupported WindowFunc #{we.func}")
                         end
          fn_ref = intern_function(uri, fn_name)
          args = we.args.map { |a| FunctionArgument.new(value: encode_expr(a, schema)) }
          parts = we.partition_by.map { |p| encode_expr(p, schema) }
          sorts = we.order_by.map do |se|
            dir = if se.asc?
                    se.nulls_first? ? SortDirection::AscNullsFirst : SortDirection::AscNullsLast
                  else
                    se.nulls_first? ? SortDirection::DescNullsFirst : SortDirection::DescNullsLast
                  end
            SortField.new(encode_expr(se.expr, schema), dir)
          end

          ub : WindowBound? = nil
          lb : WindowBound? = nil
          btype = WindowBoundsType::Unspecified
          if f = we.frame
            btype = f.units.rows? ? WindowBoundsType::Rows : WindowBoundsType::Range
            lb = encode_window_bound(f.start_bound)
            ub = encode_window_bound(f.end_bound)
          end

          out_type = encode_type(we.data_type(schema), nullable: we.nullable?(schema))
          WindowFunctionExpression.new(
            function_reference: fn_ref,
            arguments: args,
            partitions: parts,
            sorts: sorts,
            upper_bound: ub,
            lower_bound: lb,
            phase: AggregationPhase::InitialToResult,
            output_type: out_type,
            bounds_type: btype,
          )
        end

        private def encode_window_bound(b : SQL::WindowFrameBound) : WindowBound
          case b.kind
          when .unbounded_preceding?, .unbounded_following?
            WindowBound.new(WindowBoundKind::Unbounded)
          when .preceding?
            WindowBound.new(WindowBoundKind::Preceding, b.offset || 0_i64)
          when .following?
            WindowBound.new(WindowBoundKind::Following, b.offset || 0_i64)
          when .current_row?
            WindowBound.new(WindowBoundKind::CurrentRow)
          else
            WindowBound.new(WindowBoundKind::Unbounded)
          end
        end

        private def encode_table_scan(plan : Plan::TableScan) : Rel
          provider_schema = plan.provider.schema
          base = encode_schema(provider_schema)
          table_parts = plan.table_name.split('.')

          filter_expr = if combined = LogicalExpr.combine_conjuncts(plan.filters)
                          encode_expr(combined, provider_schema)
                        else
                          nil
                        end

          proj_mask = if proj = plan.projection
                        MaskExpression.new(proj)
                      else
                        nil
                      end

          read : Rel = ReadRel.new(
            base_schema: base,
            named_table: table_parts,
            filter: filter_expr,
            projection: proj_mask
          )
          if f = plan.fetch
            FetchRel.new(read, offset: 0_i64, count: f)
          else
            read
          end
        end

        private def encode_projection(plan : Plan::Projection) : Rel
          inp_rel = encode_rel(plan.input)
          in_schema = plan.input.schema
          in_width = in_schema.size

          # Substrait ProjectRel appends `expressions` after input columns;
          # RelCommon.Emit selects exactly the projected expressions `[in_width ... in_width + m]`.
          exprs = plan.exprs.map { |e| encode_expr(e, in_schema) }
          mapping = Array(Int32).new(exprs.size) { |i| in_width + i }
          ProjectRel.new(inp_rel, exprs, RelCommon.emit(mapping))
        end

        private def encode_aggregate(plan : Plan::Aggregate) : Rel
          if plan.window
            raise UnsupportedError.new("Substrait AggregateRel does not support streaming Tumble/Hop windows")
          end
          inp_rel = encode_rel(plan.input)
          in_schema = plan.input.schema

          grouping_exprs = [] of Expression
          groupings = if plan.group_exprs.empty?
                        [] of AggregateGrouping
                      else
                        grouping_exprs = plan.group_exprs.map { |g| encode_expr(g, in_schema) }
                        refs = (0...grouping_exprs.size).to_a
                        [AggregateGrouping.new(expression_references: refs)]
                      end

          measures = plan.aggr_exprs.map do |a|
            unwrapped = a.is_a?(AliasExpr) ? a.expr.as(AggregateExpr) : a.as(AggregateExpr)
            agg_fn = encode_aggregate_function(unwrapped, in_schema)
            AggregateMeasure.new(agg_fn)
          end

          AggregateRel.new(inp_rel, groupings, measures, grouping_exprs)
        end

        private def encode_aggregate_function(expr : AggregateExpr, schema : Columnar::Schema) : AggregateFunction
          invocation = AggregationInvocation::All
          uri, fn_name = case expr.func
                         when .sum?       then {URI_AGG_ARITHMETIC, "sum"}
                         when .avg?       then {URI_AGG_ARITHMETIC, "avg"}
                         when .min?       then {URI_AGG_ARITHMETIC, "min"}
                         when .max?       then {URI_AGG_ARITHMETIC, "max"}
                         when .count_all? then {URI_AGG_GENERIC, "count"}
                         when .count?     then {URI_AGG_GENERIC, "count"}
                         when .count_distinct?
                           invocation = AggregationInvocation::Distinct
                           {URI_AGG_GENERIC, "count"}
                         when .approx_count_distinct? then {URI_AGG_GENERIC, "approx_count_distinct"}
                         when .first?                 then {URI_AGG_GENERIC, "first"}
                         when .last?                  then {URI_AGG_GENERIC, "last"}
                         when .percentile?            then {URI_AGG_ARITHMETIC, "percentile_cont"}
                         when .approx_percentile?     then {URI_AGG_ARITHMETIC, "approx_percentile_cont"}
                         when .stddev_pop?            then {URI_AGG_ARITHMETIC, "std_dev_pop"}
                         when .stddev_samp?           then {URI_AGG_ARITHMETIC, "std_dev_samp"}
                         when .variance_pop?          then {URI_AGG_ARITHMETIC, "variance_pop"}
                         when .variance_samp?         then {URI_AGG_ARITHMETIC, "variance_samp"}
                         when .string_agg?            then {URI_AGG_GENERIC, "string_agg"}
                         when .array_agg?             then {URI_AGG_GENERIC, "array_agg"}
                         else                              raise UnsupportedError.new("Unsupported aggregate function #{expr.func}")
                         end
          fn_ref = intern_function(uri, fn_name)
          args = [] of FunctionArgument
          if operand = expr.expr
            args << FunctionArgument.new(value: encode_expr(operand, schema))
            if expr.func.percentile? || expr.func.approx_percentile?
              args << FunctionArgument.new(value: encode_literal(ScalarValue.from(expr.quantile)))
            elsif expr.func.string_agg?
              args << FunctionArgument.new(value: encode_literal(ScalarValue.from(expr.delimiter)))
            end
          end
          out_dt = expr.data_type(schema)
          out_type = encode_type(out_dt, nullable: expr.nullable?(schema))
          AggregateFunction.new(
            function_reference: fn_ref,
            arguments: args,
            phase: AggregationPhase::InitialToResult,
            output_type: out_type,
            invocation: invocation
          )
        end

        private def encode_join(plan : Plan::Join) : Rel
          left_rel = encode_rel(plan.left)
          right_rel = encode_rel(plan.right)
          left_width = plan.left.schema.size

          eq_ref = intern_function(URI_COMPARISON, "equal")
          bool_type = encode_type(Columnar::DataType.boolean, nullable: true)

          conjuncts = plan.on.map do |lk, rk|
            l_idx = plan.left.schema.index_of(lk)
            r_idx = left_width + plan.right.schema.index_of(rk)
            ScalarFunctionExpression.new(
              eq_ref,
              [
                FunctionArgument.new(value: FieldReferenceExpression.new(l_idx)),
                FunctionArgument.new(value: FieldReferenceExpression.new(r_idx)),
              ],
              bool_type
            ).as(Expression)
          end

          join_expr = conjuncts[0]
          if conjuncts.size > 1
            and_ref = intern_function(URI_BOOLEAN, "and")
            (1...conjuncts.size).each do |i|
              join_expr = ScalarFunctionExpression.new(
                and_ref,
                [
                  FunctionArgument.new(value: join_expr),
                  FunctionArgument.new(value: conjuncts[i]),
                ],
                bool_type
              )
            end
          end

          jtype = case plan.join_type
                  when .inner?     then SubstraitJoinType::Inner
                  when .full?      then SubstraitJoinType::Outer
                  when .left?      then SubstraitJoinType::Left
                  when .right?     then SubstraitJoinType::Right
                  when .left_semi? then SubstraitJoinType::LeftSemi
                  when .left_anti? then SubstraitJoinType::LeftAnti
                  else                  raise UnsupportedError.new("Unsupported JoinType #{plan.join_type}")
                  end

          JoinRel.new(left_rel, right_rel, expression: join_expr, join_type: jtype)
        end

        private def encode_sort(plan : Plan::Sort) : Rel
          inp_rel = encode_rel(plan.input)
          in_schema = plan.input.schema
          sorts = plan.exprs.map do |se|
            dir = if se.asc?
                    se.nulls_first? ? SortDirection::AscNullsFirst : SortDirection::AscNullsLast
                  else
                    se.nulls_first? ? SortDirection::DescNullsFirst : SortDirection::DescNullsLast
                  end
            SortField.new(encode_expr(se.expr, in_schema), dir)
          end
          SortRel.new(inp_rel, sorts)
        end

        private def encode_expr(expr : LogicalExpr, schema : Columnar::Schema) : Expression
          case expr
          when AliasExpr
            encode_expr(expr.expr, schema)
          when ColumnExpr
            idx = schema.index_of(expr.name)
            FieldReferenceExpression.new(idx)
          when LiteralExpr
            encode_literal(expr.value)
          when BinaryExpr
            encode_binary(expr, schema)
          when NotExpr
            fn_ref = intern_function(URI_BOOLEAN, "not")
            out_type = encode_type(Columnar::DataType.boolean, nullable: expr.nullable?(schema))
            ScalarFunctionExpression.new(
              fn_ref,
              [FunctionArgument.new(value: encode_expr(expr.expr, schema))],
              out_type
            )
          when IsNullExpr
            fn_name = expr.negated? ? "is_not_null" : "is_null"
            fn_ref = intern_function(URI_COMPARISON, fn_name)
            out_type = encode_type(Columnar::DataType.boolean, nullable: false)
            ScalarFunctionExpression.new(
              fn_ref,
              [FunctionArgument.new(value: encode_expr(expr.expr, schema))],
              out_type
            )
          when CastExpr
            target = encode_type(expr.target_type, nullable: expr.nullable?(schema))
            fb = expr.strict? ? FailureBehavior::ThrowException : FailureBehavior::ReturnNull
            CastExpression.new(target, encode_expr(expr.expr, schema), fb)
          when CaseExpr
            clauses = expr.branches.map do |cond, val|
              IfClause.new(encode_expr(cond, schema), encode_expr(val, schema))
            end
            else_e = expr.else_expr.try { |e| encode_expr(e, schema) }
            IfThenExpression.new(clauses, else_e)
          when ScalarUdfExpr
            fn_ref = intern_function(URI_QUERIOUS_UDFS, expr.udf.name.downcase)
            args = expr.args.map { |a| FunctionArgument.new(value: encode_expr(a, schema)) }
            out_type = encode_type(expr.data_type(schema), nullable: expr.nullable?(schema))
            ScalarFunctionExpression.new(fn_ref, args, out_type)
          when LikeExpr
            fn_name = if expr.negated?
                        expr.case_insensitive? ? "not_ilike" : "not_like"
                      else
                        expr.case_insensitive? ? "ilike" : "like"
                      end
            fn_ref = intern_function(URI_QUERIOUS_UDFS, fn_name)
            out_type = encode_type(Columnar::DataType.boolean, nullable: expr.nullable?(schema))
            ScalarFunctionExpression.new(
              fn_ref,
              [
                FunctionArgument.new(value: encode_expr(expr.expr, schema)),
                FunctionArgument.new(value: encode_expr(expr.pattern, schema)),
              ],
              out_type
            )
          when InListExpr
            in_expr = SingularOrListExpression.new(
              encode_expr(expr.expr, schema),
              expr.list.map { |it| encode_expr(it, schema) }
            )
            if expr.negated?
              not_ref = intern_function(URI_BOOLEAN, "not")
              out_type = encode_type(Columnar::DataType.boolean, nullable: expr.nullable?(schema))
              ScalarFunctionExpression.new(not_ref, [FunctionArgument.new(value: in_expr)], out_type)
            else
              in_expr
            end
          else
            raise UnsupportedError.new("Substrait encoder does not support expression #{expr.class}")
          end
        end

        private def encode_binary(expr : BinaryExpr, schema : Columnar::Schema) : Expression
          uri, fn_name = case expr.op
                         when .eq?  then {URI_COMPARISON, "equal"}
                         when .neq? then {URI_COMPARISON, "not_equal"}
                         when .lt?  then {URI_COMPARISON, "lt"}
                         when .lte? then {URI_COMPARISON, "lte"}
                         when .gt?  then {URI_COMPARISON, "gt"}
                         when .gte? then {URI_COMPARISON, "gte"}
                         when .and? then {URI_BOOLEAN, "and"}
                         when .or?  then {URI_BOOLEAN, "or"}
                         when .add? then {URI_ARITHMETIC, "add"}
                         when .sub? then {URI_ARITHMETIC, "subtract"}
                         when .mul? then {URI_ARITHMETIC, "multiply"}
                         when .div? then {URI_ARITHMETIC, "divide"}
                         else            raise UnsupportedError.new("Unsupported BinaryOp #{expr.op}")
                         end
          fn_ref = intern_function(uri, fn_name)
          out_dt = expr.data_type(schema)
          out_type = encode_type(out_dt, nullable: expr.nullable?(schema))
          ScalarFunctionExpression.new(
            fn_ref,
            [
              FunctionArgument.new(value: encode_expr(expr.left, schema)),
              FunctionArgument.new(value: encode_expr(expr.right, schema)),
            ],
            out_type
          )
        end

        private def encode_literal(sv : ScalarValue) : LiteralExpression
          val = sv.value
          if val.nil?
            return LiteralExpression.new(
              LiteralKind::Null,
              nil,
              null_type: encode_type(sv.data_type, nullable: true),
              nullable: true
            )
          end

          case sv.data_type.kind
          when .boolean?
            LiteralExpression.new(LiteralKind::Boolean, val.as(Bool))
          when .int8?
            LiteralExpression.new(LiteralKind::I8, val.as(Int8))
          when .int16?
            LiteralExpression.new(LiteralKind::I16, val.as(Int16))
          when .int32?
            LiteralExpression.new(LiteralKind::I32, val.as(Int32))
          when .int64?
            LiteralExpression.new(LiteralKind::I64, val.as(Int64))
          when .uint8?
            tref = intern_type(URI_QUERIOUS_TYPES, "u8")
            LiteralExpression.new(LiteralKind::UserDefined, val.as(UInt8).to_u64, type_reference: tref)
          when .uint16?
            tref = intern_type(URI_QUERIOUS_TYPES, "u16")
            LiteralExpression.new(LiteralKind::UserDefined, val.as(UInt16).to_u64, type_reference: tref)
          when .uint32?
            tref = intern_type(URI_QUERIOUS_TYPES, "u32")
            LiteralExpression.new(LiteralKind::UserDefined, val.as(UInt32).to_u64, type_reference: tref)
          when .uint64?
            tref = intern_type(URI_QUERIOUS_TYPES, "u64")
            LiteralExpression.new(LiteralKind::UserDefined, val.as(UInt64), type_reference: tref)
          when .float32?
            LiteralExpression.new(LiteralKind::FP32, val.as(Float32))
          when .float64?
            LiteralExpression.new(LiteralKind::FP64, val.as(Float64))
          when .utf8_view?
            LiteralExpression.new(LiteralKind::String, val.as(String))
          when .binary_view?
            LiteralExpression.new(LiteralKind::Binary, val.as(String).to_slice)
          when .date32?
            LiteralExpression.new(LiteralKind::Date, val.as(Int32))
          when .timestamp?
            prec = time_unit_to_precision(sv.data_type.time_unit || Columnar::TimeUnit::Nanosecond)
            kind = sv.data_type.timezone ? LiteralKind::PrecisionTimestampTZ : LiteralKind::PrecisionTimestamp
            LiteralExpression.new(kind, val.as(Int64), precision: prec)
          else
            raise UnsupportedError.new("Substrait literal encoding not supported for #{sv.data_type}")
          end
        end

        private def encode_schema(schema : Columnar::Schema) : NamedStruct
          names = schema.fields.map(&.name)
          types = schema.fields.map { |f| encode_type(f.data_type, nullable: f.nullable?) }
          NamedStruct.new(names, types, Nullability::Required)
        end

        private def encode_type(dt : Columnar::DataType, nullable : Bool) : SubstraitType
          nullability = nullable ? Nullability::Nullable : Nullability::Required
          case dt.kind
          when .boolean?     then SubstraitType.new(TypeTag::Boolean, nullability)
          when .int8?        then SubstraitType.new(TypeTag::I8, nullability)
          when .int16?       then SubstraitType.new(TypeTag::I16, nullability)
          when .int32?       then SubstraitType.new(TypeTag::I32, nullability)
          when .int64?       then SubstraitType.new(TypeTag::I64, nullability)
          when .float32?     then SubstraitType.new(TypeTag::FP32, nullability)
          when .float64?     then SubstraitType.new(TypeTag::FP64, nullability)
          when .utf8_view?   then SubstraitType.new(TypeTag::String, nullability)
          when .binary_view? then SubstraitType.new(TypeTag::Binary, nullability)
          when .date32?      then SubstraitType.new(TypeTag::Date, nullability)
          when .timestamp?
            prec = time_unit_to_precision(dt.time_unit || Columnar::TimeUnit::Nanosecond)
            if tz = dt.timezone
              if tz == "UTC"
                SubstraitType.new(TypeTag::PrecisionTimestampTZ, nullability, precision: prec)
              else
                tref = intern_type(URI_QUERIOUS_TYPES, "timestamp_tz:#{prec}:#{tz}")
                SubstraitType.new(TypeTag::UserDefined, nullability, type_reference: tref)
              end
            else
              SubstraitType.new(TypeTag::PrecisionTimestamp, nullability, precision: prec)
            end
          when .uint8?
            tref = intern_type(URI_QUERIOUS_TYPES, "u8")
            SubstraitType.new(TypeTag::UserDefined, nullability, type_reference: tref)
          when .uint16?
            tref = intern_type(URI_QUERIOUS_TYPES, "u16")
            SubstraitType.new(TypeTag::UserDefined, nullability, type_reference: tref)
          when .uint32?
            tref = intern_type(URI_QUERIOUS_TYPES, "u32")
            SubstraitType.new(TypeTag::UserDefined, nullability, type_reference: tref)
          when .uint64?
            tref = intern_type(URI_QUERIOUS_TYPES, "u64")
            SubstraitType.new(TypeTag::UserDefined, nullability, type_reference: tref)
          when .null?
            tref = intern_type(URI_QUERIOUS_TYPES, "null")
            SubstraitType.new(TypeTag::UserDefined, Nullability::Nullable, type_reference: tref)
          when .duration?
            unit = dt.time_unit || Columnar::TimeUnit::Nanosecond
            suffix = case unit
                     when .second?      then "s"
                     when .millisecond? then "ms"
                     when .microsecond? then "us"
                     else                    "ns"
                     end
            tref = intern_type(URI_QUERIOUS_TYPES, "duration_#{suffix}")
            SubstraitType.new(TypeTag::UserDefined, nullability, type_reference: tref)
          else
            raise UnsupportedError.new("Substrait type encoding not supported for #{dt}")
          end
        end

        private def time_unit_to_precision(unit : Columnar::TimeUnit) : Int32
          case unit
          when .second?      then 0
          when .millisecond? then 3
          when .microsecond? then 6
          when .nanosecond?  then 9
          else                    9
          end
        end
      end

      # ----------------------------------------------------------------
      # Built-in Vectorized Scalar UDFs for DataFusion 54 Compatibility
      # ----------------------------------------------------------------
      private module BuiltinUdfs
        def self.get?(name : String) : ScalarUDF?
          case name
          when "like"
            BlockScalarUDF.new("like", Columnar::DataType.boolean) { |args, pool| eval_like(args, pool, case_insensitive: false) }
          when "ilike"
            BlockScalarUDF.new("ilike", Columnar::DataType.boolean) { |args, pool| eval_like(args, pool, case_insensitive: true) }
          when "contains"
            BlockScalarUDF.new("contains", Columnar::DataType.boolean) { |args, pool| eval_str_pred(args, pool) { |s, p| s.includes?(p) } }
          when "starts_with"
            BlockScalarUDF.new("starts_with", Columnar::DataType.boolean) { |args, pool| eval_str_pred(args, pool) { |s, p| s.starts_with?(p) } }
          when "ends_with"
            BlockScalarUDF.new("ends_with", Columnar::DataType.boolean) { |args, pool| eval_str_pred(args, pool) { |s, p| s.ends_with?(p) } }
          when "regexp_like"
            BlockScalarUDF.new("regexp_like", Columnar::DataType.boolean) { |args, pool| eval_regexp_like(args, pool) }
          when "lower"
            BlockScalarUDF.new("lower", Columnar::DataType.utf8_view) { |args, pool| eval_str_map(args, pool, &.downcase) }
          when "upper"
            BlockScalarUDF.new("upper", Columnar::DataType.utf8_view) { |args, pool| eval_str_map(args, pool, &.upcase) }
          when "length", "char_length", "character_length"
            BlockScalarUDF.new(name, Columnar::DataType.int64) { |args, pool| eval_str_len(args, pool, bytes: false) }
          when "octet_length"
            BlockScalarUDF.new("octet_length", Columnar::DataType.int64) { |args, pool| eval_str_len(args, pool, bytes: true) }
          when "abs"
            DynamicNumericUDF.new("abs") { |v| v.abs }
          when "ceil"
            BlockScalarUDF.new("ceil", Columnar::DataType.float64) { |args, pool| eval_float_unary(args, pool, &.ceil) }
          when "floor"
            BlockScalarUDF.new("floor", Columnar::DataType.float64) { |args, pool| eval_float_unary(args, pool, &.floor) }
          when "round"
            BlockScalarUDF.new("round", Columnar::DataType.float64) { |args, pool| eval_round(args, pool) }
          when "exp"
            BlockScalarUDF.new("exp", Columnar::DataType.float64) { |args, pool| eval_float_unary(args, pool) { |v| Math.exp(v) } }
          when "mod", "modulus"
            BlockScalarUDF.new("mod", Columnar::DataType.int64) { |args, pool| eval_mod(args, pool) }
          when "least"
            DynamicNumericUDF.new("least", variadic_min: true) { |v| v }
          when "greatest"
            DynamicNumericUDF.new("greatest", variadic_max: true) { |v| v }
          when "date_bin"
            DateBinUDF.new
          else
            nil
          end
        end

        def self.read_string_at(arr : Columnar::ColumnArray, idx : Int32) : String?
          col, row = arr.is_a?(Columnar::ConstantArray) ? {arr.value, 0} : {arr, idx}
          return nil if col.null?(row)
          col.as(Columnar::Utf8ViewArray)[row]
        end

        def self.read_float_at(arr : Columnar::ColumnArray, idx : Int32) : Float64?
          col, row = arr.is_a?(Columnar::ConstantArray) ? {arr.value, 0} : {arr, idx}
          return nil if col.null?(row)
          case col
          when Columnar::Int8Array    then col[row].not_nil!.to_f64
          when Columnar::Int16Array   then col[row].not_nil!.to_f64
          when Columnar::Int32Array   then col[row].not_nil!.to_f64
          when Columnar::Int64Array   then col[row].not_nil!.to_f64
          when Columnar::UInt8Array   then col[row].not_nil!.to_f64
          when Columnar::UInt16Array  then col[row].not_nil!.to_f64
          when Columnar::UInt32Array  then col[row].not_nil!.to_f64
          when Columnar::UInt64Array  then col[row].not_nil!.to_f64
          when Columnar::Float32Array then col[row].not_nil!.to_f64
          when Columnar::Float64Array then col[row].not_nil!
          else                             raise TypeError.new("Expected numeric array, got #{col.class}")
          end
        end

        def self.read_int64_at(arr : Columnar::ColumnArray, idx : Int32) : Int64?
          col, row = arr.is_a?(Columnar::ConstantArray) ? {arr.value, 0} : {arr, idx}
          return nil if col.null?(row)
          case col
          when Columnar::Int8Array   then col[row].not_nil!.to_i64
          when Columnar::Int16Array  then col[row].not_nil!.to_i64
          when Columnar::Int32Array  then col[row].not_nil!.to_i64
          when Columnar::Int64Array  then col[row].not_nil!
          when Columnar::UInt8Array  then col[row].not_nil!.to_i64
          when Columnar::UInt16Array then col[row].not_nil!.to_i64
          when Columnar::UInt32Array then col[row].not_nil!.to_i64
          when Columnar::UInt64Array then col[row].not_nil!.to_i64!
          else                            raise TypeError.new("Expected integer array, got #{col.class}")
          end
        end

        private def self.compile_like_regex(pattern : String, case_insensitive : Bool, escape : Char? = '\\') : Regex
          sb = String::Builder.new
          sb << "\\A"
          i = 0
          chars = pattern.chars
          while i < chars.size
            ch = chars[i]
            if escape && ch == escape && i + 1 < chars.size
              sb << Regex.escape(chars[i + 1].to_s)
              i += 2
            elsif ch == '%'
              sb << ".*"
              i += 1
            elsif ch == '_'
              sb << '.'
              i += 1
            else
              sb << Regex.escape(ch.to_s)
              i += 1
            end
          end
          sb << "\\z"
          opts = Regex::Options::MATCH_INVALID_UTF | Regex::Options::MULTILINE
          opts |= Regex::Options::IGNORE_CASE if case_insensitive
          Regex.new(sb.to_s, opts)
        end

        private def self.eval_like(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool, case_insensitive : Bool) : Columnar::ColumnArray
          len = args[0].length
          esc : Char? = if args.size >= 3
            read_string_at(args[2], 0).try(&.chars.first?)
          else
            '\\'
          end
          cached_pat : String? = nil
          cached_re : Regex? = nil
          if args[1].is_a?(Columnar::ConstantArray)
            if p = read_string_at(args[1], 0)
              cached_pat = p
              cached_re = compile_like_regex(p, case_insensitive, esc)
            end
          end
          result = Array(Bool?).new(len) do |i|
            s = read_string_at(args[0], i)
            p = cached_pat || read_string_at(args[1], i)
            if s.nil? || p.nil?
              nil
            else
              re = cached_re || compile_like_regex(p, case_insensitive, esc)
              !re.match(s).nil?
            end
          end
          Columnar::BooleanArray.from_nullable(result, pool: pool)
        end

        private def self.eval_str_pred(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool, & : String, String -> Bool) : Columnar::ColumnArray
          len = args[0].length
          result = Array(Bool?).new(len) do |i|
            s = read_string_at(args[0], i)
            p = read_string_at(args[1], i)
            (s.nil? || p.nil?) ? nil : yield(s, p)
          end
          Columnar::BooleanArray.from_nullable(result, pool: pool)
        end

        private def self.eval_regexp_like(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool) : Columnar::ColumnArray
          len = args[0].length
          flags = args.size >= 3 ? (read_string_at(args[2], 0) || "") : ""
          opts = Regex::Options::None
          opts |= Regex::Options::IGNORE_CASE if flags.includes?('i')
          opts |= Regex::Options::MULTILINE if flags.includes?('s')
          cached_re : Regex? = nil
          if args[1].is_a?(Columnar::ConstantArray)
            if p = read_string_at(args[1], 0)
              cached_re = Regex.new(p, opts)
            end
          end
          result = Array(Bool?).new(len) do |i|
            s = read_string_at(args[0], i)
            p = read_string_at(args[1], i)
            if s.nil? || p.nil?
              nil
            else
              re = cached_re || Regex.new(p, opts)
              !re.match(s).nil?
            end
          end
          Columnar::BooleanArray.from_nullable(result, pool: pool)
        end

        private def self.eval_str_map(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool, & : String -> String) : Columnar::ColumnArray
          len = args[0].length
          result = Array(String?).new(len) do |i|
            s = read_string_at(args[0], i)
            s.nil? ? nil : yield(s)
          end
          Columnar::Utf8ViewArray.from_nullable(result, pool: pool)
        end

        private def self.eval_str_len(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool, bytes : Bool) : Columnar::ColumnArray
          len = args[0].length
          result = Array(Int64?).new(len) do |i|
            s = read_string_at(args[0], i)
            s.nil? ? nil : (bytes ? s.bytesize.to_i64 : s.size.to_i64)
          end
          Columnar::Int64Array.from_nullable(result, pool: pool)
        end

        private def self.eval_float_unary(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool, & : Float64 -> Float64) : Columnar::ColumnArray
          len = args[0].length
          result = Array(Float64?).new(len) do |i|
            v = read_float_at(args[0], i)
            v.nil? ? nil : yield(v)
          end
          Columnar::Float64Array.from_nullable(result, pool: pool)
        end

        private def self.eval_round(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool) : Columnar::ColumnArray
          len = args[0].length
          result = Array(Float64?).new(len) do |i|
            v = read_float_at(args[0], i)
            if v.nil?
              nil
            elsif args.size >= 2
              digits = read_int64_at(args[1], i) || 0_i64
              v.round(digits.to_i32)
            else
              v.round
            end
          end
          Columnar::Float64Array.from_nullable(result, pool: pool)
        end

        private def self.eval_mod(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool) : Columnar::ColumnArray
          len = args[0].length
          result = Array(Int64?).new(len) do |i|
            a = read_int64_at(args[0], i)
            b = read_int64_at(args[1], i)
            (a.nil? || b.nil? || b == 0_i64) ? nil : (a % b)
          end
          Columnar::Int64Array.from_nullable(result, pool: pool)
        end

        class DynamicNumericUDF
          include ScalarUDF

          getter name : String

          def initialize(
            @name : String,
            @variadic_min : Bool = false,
            @variadic_max : Bool = false,
            &block : Float64 -> Float64
          )
            @fn = block
          end

          def return_type(arg_types : Array(Columnar::DataType)) : Columnar::DataType
            return Columnar::DataType.float64 if arg_types.empty?
            dt = arg_types[0]
            arg_types[1..].each { |t| dt = TypeCoercion.common_type(dt, t) }
            dt
          end

          def invoke(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool) : Columnar::ColumnArray
            len = args[0].length
            dt = args[0].data_type
            args[1..].each { |a| dt = TypeCoercion.common_type(dt, a.data_type) }
            if dt.kind.int64? || dt.kind.int32? || dt.kind.int16? || dt.kind.int8?
              out_i = Array(Int64?).new(len) do |i|
                if @variadic_min || @variadic_max
                  best : Int64? = nil
                  args.each do |a|
                    if v = BuiltinUdfs.read_int64_at(a, i)
                      best = if b = best
                               @variadic_min ? Math.min(b, v) : Math.max(b, v)
                             else
                               v
                             end
                    end
                  end
                  best
                else
                  v = BuiltinUdfs.read_int64_at(args[0], i)
                  v.nil? ? nil : v.abs
                end
              end
              Columnar::Int64Array.from_nullable(out_i, pool: pool, data_type: dt.kind.int64? ? dt : Columnar::DataType.int64)
            else
              out_f = Array(Float64?).new(len) do |i|
                if @variadic_min || @variadic_max
                  best : Float64? = nil
                  args.each do |a|
                    if v = BuiltinUdfs.read_float_at(a, i)
                      best = if b = best
                               @variadic_min ? Math.min(b, v) : Math.max(b, v)
                             else
                               v
                             end
                    end
                  end
                  best
                else
                  v = BuiltinUdfs.read_float_at(args[0], i)
                  v.nil? ? nil : @fn.call(v)
                end
              end
              Columnar::Float64Array.from_nullable(out_f, pool: pool)
            end
          end
        end

        class DateBinUDF
          include ScalarUDF

          def name : String
            "date_bin"
          end

          def return_type(arg_types : Array(Columnar::DataType)) : Columnar::DataType
            arg_types[1]? || Columnar::DataType.timestamp(Columnar::TimeUnit::Nanosecond)
          end

          def invoke(args : Array(Columnar::ColumnArray), pool : Columnar::MemoryPool) : Columnar::ColumnArray
            len = args[1].length
            out_dt = args[1].data_type
            result = Array(Int64?).new(len) do |i|
              stride = BuiltinUdfs.read_int64_at(args[0], i)
              source = BuiltinUdfs.read_int64_at(args[1], i)
              origin = args.size >= 3 ? (BuiltinUdfs.read_int64_at(args[2], i) || 0_i64) : 0_i64
              if stride.nil? || source.nil? || stride <= 0_i64
                nil
              else
                diff = source - origin
                bucket = (diff >= 0_i64 ? diff // stride : -((-diff + stride - 1_i64) // stride))
                origin + bucket * stride
              end
            end
            Columnar::Int64Array.from_nullable(result, pool: pool, data_type: out_dt)
          end
        end
      end

      # ----------------------------------------------------------------
      # Decoder: SubstraitPlan -> Querious::LogicalPlan
      # ----------------------------------------------------------------
      private class Decoder
        @plan : SubstraitPlan
        @session : Session
        @functions = {} of UInt32 => String
        @types = {} of UInt32 => String
        @type_variations = {} of UInt32 => String

        def initialize(@plan : SubstraitPlan, @session : Session)
          @plan.extensions.each do |decl|
            if ef = decl.extension_function
              @functions[ef.function_anchor] = ef.name
            elsif et = decl.extension_type
              @types[et.type_anchor] = et.name
            elsif etv = decl.extension_type_variation
              @type_variations[etv.type_variation_anchor] = etv.name
            end
          end
        end

        def decode : LogicalPlan
          raise Error.new("Substrait Plan contains no relations") if @plan.relations.empty?
          plan_rel = @plan.relations[0]
          if root = plan_rel.root
            lp = decode_rel(root.input)
            apply_root_names(lp, root.names)
          elsif rel = plan_rel.rel
            decode_rel(rel)
          else
            raise Error.new("Substrait PlanRel contains neither rel nor root")
          end
        end

        private def apply_root_names(plan : LogicalPlan, names : Array(String)) : LogicalPlan
          return plan if names.empty? || names.size != plan.schema.size
          current_names = plan.schema.column_names
          return plan if current_names == names

          if plan.is_a?(Plan::Projection)
            renamed = plan.exprs.map_with_index do |expr, i|
              unwrapped = expr.is_a?(AliasExpr) ? expr.expr : expr
              unwrapped.output_name == names[i] ? unwrapped : AliasExpr.new(unwrapped, names[i]).as(LogicalExpr)
            end
            return Plan::Projection.new(plan.input, renamed)
          end

          proj_exprs = plan.schema.fields.map_with_index do |f, i|
            col = ColumnExpr.new(f.name)
            f.name == names[i] ? col.as(LogicalExpr) : AliasExpr.new(col, names[i]).as(LogicalExpr)
          end
          Plan::Projection.new(plan, proj_exprs)
        end

        private def apply_common_emit(plan : LogicalPlan, common : RelCommon) : LogicalPlan
          mapping = common.emit_output_mapping
          return plan unless mapping
          return plan if mapping.size == plan.schema.size && mapping.each_with_index.all? { |v, i| v == i }

          used = Set(String).new
          exprs = mapping.map_with_index do |col_idx, pos|
            base_name = plan.schema[col_idx].name
            col = ColumnExpr.new(base_name)
            if used.includes?(base_name)
              unique = "#{base_name}_#{pos}"
              used << unique
              AliasExpr.new(col, unique).as(LogicalExpr)
            else
              used << base_name
              col.as(LogicalExpr)
            end
          end
          Plan::Projection.new(plan, exprs)
        end

        private def decode_rel(rel : Rel) : LogicalPlan
          case rel
          when ReadRel
            decode_read(rel)
          when FilterRel
            inp = decode_rel(rel.input)
            cond = decode_expr(rel.condition, inp.schema)
            apply_common_emit(Plan::Filter.new(inp, cond), rel.common)
          when ProjectRel
            decode_project(rel)
          when AggregateRel
            decode_aggregate(rel)
          when JoinRel
            decode_join(rel)
          when CrossRel
            left = decode_rel(rel.left)
            right = decode_rel(rel.right)
            apply_common_emit(Plan::CrossJoin.new(left, right), rel.common)
          when SetRel
            decode_set(rel)
          when SortRel
            inp = decode_rel(rel.input)
            sort_exprs = rel.sorts.map do |sf|
              asc, nulls_first = case sf.direction
                                 when .asc_nulls_first?  then {true, true}
                                 when .asc_nulls_last?   then {true, false}
                                 when .desc_nulls_first? then {false, true}
                                 when .desc_nulls_last?  then {false, false}
                                 else                         {true, false}
                                 end
              SortExpr.new(decode_expr(sf.expr, inp.schema), asc: asc, nulls_first: nulls_first)
            end
            apply_common_emit(Plan::Sort.new(inp, sort_exprs), rel.common)
          when FetchRel
            inp = decode_rel(rel.input)
            fetch : Int64? = rel.count < 0_i64 ? nil : rel.count
            apply_common_emit(Plan::Limit.new(inp, skip: rel.offset, fetch: fetch), rel.common)
          else
            raise UnsupportedError.new("Substrait decoder does not support #{rel.class}")
          end
        end

        private def resolve_named_table(parts : Array(String)) : {TableReference, TableProvider}
          raise UnsupportedError.new("ReadRel NamedTable has empty names list") if parts.empty?

          full_ref = TableReference.parse(parts.join('.'))
          begin
            return {full_ref, @session.resolve_table(full_ref)}
          rescue ex : SchemaError
            # DataFusion often emits 2-part or 3-part names (e.g. ["main", "spans"] or
            # ["sequins", "main", "spans"]). Fall back to schema.table or bare table name
            # on the session's default catalog/schema when the full qualified path misses.
            if parts.size >= 3
              two_part_ref = TableReference.parse("#{parts[-2]}.#{parts[-1]}")
              begin
                return {two_part_ref, @session.resolve_table(two_part_ref)}
              rescue SchemaError
              end
            end
            if parts.size >= 2
              bare_ref = TableReference.parse(parts.last)
              return {bare_ref, @session.resolve_table(bare_ref)}
            end
            raise ex
          end
        end

        private def decode_read(rel : ReadRel) : LogicalPlan
          if rel.virtual_table?
            schema = decode_named_struct(rel.base_schema)
            return apply_common_emit(Plan::EmptyRelation.new(schema, produce_one_row: rel.virtual_row_count > 0), rel.common)
          end

          parts = rel.named_table || raise UnsupportedError.new("ReadRel must specify NamedTable or VirtualTable")
          ref, provider = resolve_named_table(parts)

          proj = rel.projection.try(&.fields)
          filters = [] of Expression
          if f = rel.filter
            filters << f
          end
          if bf = rel.best_effort_filter
            filters << bf
          end

          plan : LogicalPlan = if !filters.empty?
            # Filter is evaluated against the full base table schema before projection.
            full_scan = Plan::TableScan.new(ref.to_s, provider)
            decoded_preds = filters.map { |f| decode_expr(f, full_scan.schema) }
            combined_pred = LogicalExpr.combine_conjuncts(decoded_preds).not_nil!
            filtered = Plan::Filter.new(full_scan, combined_pred)
            if proj
              proj_exprs = proj.map { |i| ColumnExpr.new(filtered.schema[i].name).as(LogicalExpr) }
              Plan::Projection.new(filtered, proj_exprs)
            else
              filtered
            end
          else
            Plan::TableScan.new(ref.to_s, provider, projection: proj)
          end

          apply_common_emit(plan, rel.common)
        end

        private def decode_set(rel : SetRel) : LogicalPlan
          raise Error.new("SetRel requires at least 2 inputs, got #{rel.inputs.size}") if rel.inputs.size < 2
          kind, all = case rel.op
                      when .union_distinct?
                        {SQL::SetOpKind::Union, false}
                      when .union_all?
                        {SQL::SetOpKind::Union, true}
                      when .intersection_primary?, .intersection_multiset?
                        {SQL::SetOpKind::Intersect, false}
                      when .intersection_multiset_all?
                        {SQL::SetOpKind::Intersect, true}
                      when .minus_primary?, .minus_multiset?
                        {SQL::SetOpKind::Except, false}
                      when .minus_primary_all?, .minus_multiset_all?
                        {SQL::SetOpKind::Except, true}
                      else
                        raise UnsupportedError.new("Unsupported Substrait SetOp #{rel.op}")
                      end
          acc = decode_rel(rel.inputs[0])
          (1...rel.inputs.size).each do |i|
            acc = Plan::SetOp.new(acc, decode_rel(rel.inputs[i]), kind, all: all)
          end
          apply_common_emit(acc, rel.common)
        end

        private def decode_project(rel : ProjectRel) : LogicalPlan
          inp = decode_rel(rel.input)
          in_schema = inp.schema

          if rel.expressions.any?(&.is_a?(WindowFunctionExpression))
            return decode_window_project(inp, rel)
          end

          # Substrait ProjectRel raw output is `[input_cols..., expressions...]`.
          all_exprs = Array(LogicalExpr).new(in_schema.size + rel.expressions.size)
          in_schema.fields.each { |f| all_exprs << ColumnExpr.new(f.name) }
          rel.expressions.each { |e| all_exprs << decode_expr(e, in_schema) }

          selected = if mapping = rel.common.emit_output_mapping
                       mapping.map { |idx| all_exprs[idx] }
                     else
                       all_exprs
                     end

          # Ensure unique column names so parent positional FieldReferences resolve unambiguously.
          deduped = deduplicate_expr_names(selected)
          Plan::Projection.new(inp, deduped)
        end

        private def decode_window_project(inp : LogicalPlan, rel : ProjectRel) : LogicalPlan
          in_schema = inp.schema
          win_exprs = [] of LogicalExpr
          win_col_indices = {} of Int32 => String

          rel.expressions.each_with_index do |e, i|
            if e.is_a?(WindowFunctionExpression)
              we = decode_window_function(e, in_schema)
              col_name = "__win_#{win_exprs.size}"
              win_exprs << we.alias(col_name)
              win_col_indices[i] = col_name
            end
          end

          win_plan : LogicalPlan = Plan::Window.new(inp, win_exprs)

          # If all appended expressions were window functions and emit is Direct, return Plan::Window directly!
          if win_col_indices.size == rel.expressions.size && rel.common.emit_output_mapping.nil?
            return win_plan
          end

          # Otherwise build full `[input_cols..., expressions...]` referencing computed window columns
          all_exprs = Array(LogicalExpr).new(in_schema.size + rel.expressions.size)
          in_schema.fields.each { |f| all_exprs << ColumnExpr.new(f.name) }
          rel.expressions.each_with_index do |e, i|
            if wname = win_col_indices[i]?
              all_exprs << ColumnExpr.new(wname)
            else
              all_exprs << decode_expr(e, in_schema)
            end
          end

          selected = if mapping = rel.common.emit_output_mapping
                       mapping.map { |idx| all_exprs[idx] }
                     else
                       all_exprs
                     end
          Plan::Projection.new(win_plan, deduplicate_expr_names(selected))
        end

        private def decode_window_function(wf : WindowFunctionExpression, schema : Columnar::Schema) : WindowExpr
          raw_name = lookup_function_name(wf.function_reference)
          base = base_function_name(raw_name)
          args = wf.arguments.compact_map { |a| a.value.try { |v| decode_expr(v, schema) } }

          wfunc = case base
                  when "row_number"  then WindowFunc::RowNumber
                  when "rank"        then WindowFunc::Rank
                  when "dense_rank"  then WindowFunc::DenseRank
                  when "lag"         then WindowFunc::Lag
                  when "lead"        then WindowFunc::Lead
                  when "sum"         then WindowFunc::Sum
                  when "avg", "mean" then WindowFunc::Avg
                  when "min"         then WindowFunc::Min
                  when "max"         then WindowFunc::Max
                  when "count"       then args.empty? ? WindowFunc::CountAll : WindowFunc::Count
                  else                    raise UnsupportedError.new("Unsupported Substrait window function #{raw_name.inspect}")
                  end

          parts = wf.partitions.map { |p| decode_expr(p, schema) }
          orders = wf.sorts.map do |sf|
            asc, nulls_first = case sf.direction
                               when .asc_nulls_first?  then {true, true}
                               when .asc_nulls_last?   then {true, false}
                               when .desc_nulls_first? then {false, true}
                               when .desc_nulls_last?  then {false, false}
                               else                         {true, false}
                               end
            SortExpr.new(decode_expr(sf.expr, schema), asc: asc, nulls_first: nulls_first)
          end

          frame : SQL::SqlWindowFrame? = if wf.bounds_type != WindowBoundsType::Unspecified || wf.lower_bound || wf.upper_bound
            units = wf.bounds_type.range? ? SQL::WindowFrameUnits::Range : SQL::WindowFrameUnits::Rows
            sb = decode_window_bound(wf.lower_bound, is_start: true)
            eb = decode_window_bound(wf.upper_bound, is_start: false)
            SQL::SqlWindowFrame.new(units, sb, eb)
          else
            nil
          end

          WindowExpr.new(wfunc, args, parts, orders, frame: frame)
        end

        private def decode_window_bound(b : WindowBound?, is_start : Bool) : SQL::WindowFrameBound
          if b.nil?
            return SQL::WindowFrameBound.new(is_start ? SQL::WindowFrameBoundKind::UnboundedPreceding : SQL::WindowFrameBoundKind::UnboundedFollowing)
          end
          case b.kind
          when .preceding?   then SQL::WindowFrameBound.new(SQL::WindowFrameBoundKind::Preceding, b.offset)
          when .following?   then SQL::WindowFrameBound.new(SQL::WindowFrameBoundKind::Following, b.offset)
          when .current_row? then SQL::WindowFrameBound.new(SQL::WindowFrameBoundKind::CurrentRow)
          else
            SQL::WindowFrameBound.new(is_start ? SQL::WindowFrameBoundKind::UnboundedPreceding : SQL::WindowFrameBoundKind::UnboundedFollowing)
          end
        end

        private def decode_aggregate(rel : AggregateRel) : LogicalPlan
          inp = decode_rel(rel.input)
          in_schema = inp.schema

          group_exprs = [] of LogicalExpr
          if grp = rel.groupings.first?
            if !grp.expression_references.empty?
              grp.expression_references.each do |idx|
                group_exprs << decode_expr(rel.grouping_expressions[idx], in_schema)
              end
            elsif !grp.grouping_expressions.empty?
              grp.grouping_expressions.each { |ge| group_exprs << decode_expr(ge, in_schema) }
            end
          elsif !rel.grouping_expressions.empty?
            rel.grouping_expressions.each { |ge| group_exprs << decode_expr(ge, in_schema) }
          end

          used = Set(String).new
          deduped_groups = group_exprs.map_with_index do |ge, i|
            name = ge.output_name
            if used.includes?(name)
              unique = "#{name}_#{i}"
              used << unique
              AliasExpr.new(ge, unique).as(LogicalExpr)
            else
              used << name
              ge
            end
          end

          aggr_exprs = rel.measures.map_with_index do |m, i|
            agg = decode_aggregate_function(m.measure, in_schema, m.filter)
            name = agg.output_name
            if used.includes?(name)
              unique = "#{name}_#{i}"
              used << unique
              AliasExpr.new(agg, unique).as(LogicalExpr)
            else
              used << name
              agg.as(LogicalExpr)
            end
          end

          if aggr_exprs.empty? && !deduped_groups.empty?
            is_all_input_cols = deduped_groups.size == in_schema.size &&
                                deduped_groups.each_with_index.all? do |ge, i|
                                  ge.is_a?(ColumnExpr) && ge.as(ColumnExpr).name == in_schema[i].name
                                end
            dist_plan : LogicalPlan = if is_all_input_cols
              Plan::Distinct.new(inp)
            else
              Plan::Distinct.new(Plan::Projection.new(inp, deduped_groups))
            end
            return apply_common_emit(dist_plan, rel.common)
          end

          agg_plan = Plan::Aggregate.new(inp, deduped_groups, aggr_exprs)
          apply_common_emit(agg_plan, rel.common)
        end

        private def decode_aggregate_function(
          af : AggregateFunction,
          schema : Columnar::Schema,
          filter : Expression? = nil,
        ) : AggregateExpr
          raw_name = lookup_function_name(af.function_reference)
          base_name = base_function_name(raw_name)
          args = af.arguments.compact_map { |a| a.value.try { |v| decode_expr(v, schema) } }
          filt_expr = filter.try { |f| decode_expr(f, schema) }

          apply_filter = ->(operand : LogicalExpr) : LogicalExpr {
            if f = filt_expr
              null_lit = LiteralExpr.new(ScalarValue.null(operand.data_type(schema))).as(LogicalExpr)
              CaseExpr.new([{f, operand}], null_lit).as(LogicalExpr)
            else
              operand
            end
          }

          case base_name
          when "count"
            if af.invocation.distinct? && !args.empty?
              return AggregateExpr.new(AggregateFunc::CountDistinct, apply_filter.call(args[0]))
            end
            is_count_all = args.empty? || (args.size == 1 && args[0].is_a?(LiteralExpr) && !args[0].as(LiteralExpr).value.null?)
            if is_count_all
              if f = filt_expr
                one_lit = LiteralExpr.new(ScalarValue.from(1_i64)).as(LogicalExpr)
                null_lit = LiteralExpr.new(ScalarValue.null(Columnar::DataType.int64)).as(LogicalExpr)
                AggregateExpr.new(AggregateFunc::Count, CaseExpr.new([{f, one_lit}], null_lit))
              else
                AggregateExpr.new(AggregateFunc::CountAll, nil)
              end
            else
              AggregateExpr.new(AggregateFunc::Count, apply_filter.call(args[0]))
            end
          when "approx_count_distinct"
            AggregateExpr.new(AggregateFunc::ApproxCountDistinct, apply_filter.call(args[0]))
          when "sum"
            AggregateExpr.new(AggregateFunc::Sum, apply_filter.call(args[0]))
          when "min"
            AggregateExpr.new(AggregateFunc::Min, apply_filter.call(args[0]))
          when "max"
            AggregateExpr.new(AggregateFunc::Max, apply_filter.call(args[0]))
          when "avg", "mean"
            AggregateExpr.new(AggregateFunc::Avg, apply_filter.call(args[0]))
          when "median"
            AggregateExpr.new(AggregateFunc::Percentile, apply_filter.call(args[0]), quantile: 0.5)
          when "percentile_cont"
            q = extract_substrait_quantile(args)
            AggregateExpr.new(AggregateFunc::Percentile, apply_filter.call(args[0]), quantile: q)
          when "approx_percentile_cont", "approx_percentile"
            q = extract_substrait_quantile(args)
            AggregateExpr.new(AggregateFunc::ApproxPercentile, apply_filter.call(args[0]), quantile: q)
          when "std_dev_pop", "stddev_pop"
            AggregateExpr.new(AggregateFunc::StddevPop, apply_filter.call(args[0]))
          when "std_dev_samp", "stddev_samp", "stddev"
            AggregateExpr.new(AggregateFunc::StddevSamp, apply_filter.call(args[0]))
          when "variance_pop", "var_pop"
            AggregateExpr.new(AggregateFunc::VariancePop, apply_filter.call(args[0]))
          when "variance_samp", "var_samp", "variance"
            AggregateExpr.new(AggregateFunc::VarianceSamp, apply_filter.call(args[0]))
          when "string_agg"
            delim = if args.size >= 2 && args[1].is_a?(LiteralExpr) && args[1].as(LiteralExpr).value.value.is_a?(String)
                      args[1].as(LiteralExpr).value.value.as(String)
                    else
                      ","
                    end
            AggregateExpr.new(AggregateFunc::StringAgg, apply_filter.call(args[0]), delimiter: delim)
          when "array_agg"
            AggregateExpr.new(AggregateFunc::ArrayAgg, apply_filter.call(args[0]))
          when "first", "first_value", "any_value"
            AggregateExpr.new(AggregateFunc::First, apply_filter.call(args[0]))
          when "last", "last_value"
            AggregateExpr.new(AggregateFunc::Last, apply_filter.call(args[0]))
          else
            raise UnsupportedError.new("Unsupported Substrait aggregate function #{raw_name.inspect}")
          end
        end

        private def extract_substrait_quantile(args : Array(LogicalExpr)) : Float64
          q = 0.5
          if args.size >= 2 && args[1].is_a?(LiteralExpr)
            raw_q = args[1].as(LiteralExpr).value.value
            case raw_q
            when Float64 then q = raw_q
            when Float32 then q = raw_q.to_f64
            when Int64   then q = raw_q.to_f64
            when Int32   then q = raw_q.to_f64
            end
          end
          q
        end

        private def decode_join(rel : JoinRel) : LogicalPlan
          left = decode_rel(rel.left)
          right = decode_rel(rel.right)
          left_width = left.schema.size

          jtype = case rel.join_type
                  when .inner?     then JoinType::Inner
                  when .outer?     then JoinType::Full
                  when .left?      then JoinType::Left
                  when .right?     then JoinType::Right
                  when .left_semi? then JoinType::LeftSemi
                  when .left_anti? then JoinType::LeftAnti
                  else                  raise UnsupportedError.new("Unsupported Substrait JoinType #{rel.join_type}")
                  end

          on_pairs = [] of {String, String}
          residual = [] of Expression

          if expr = rel.expression
            extract_equi_join_pairs(expr, left, right, left_width, on_pairs, residual)
          end

          raise UnsupportedError.new("Substrait JoinRel requires at least one equi-join condition") if on_pairs.empty?

          joined : LogicalPlan = Plan::Join.new(left, right, on_pairs, jtype)

          residual.each do |res_expr|
            joined = Plan::Filter.new(joined, decode_expr(res_expr, joined.schema))
          end
          if pf = rel.post_join_filter
            joined = Plan::Filter.new(joined, decode_expr(pf, joined.schema))
          end

          apply_common_emit(joined, rel.common)
        end

        private def extract_equi_join_pairs(
          expr : Expression,
          left : LogicalPlan,
          right : LogicalPlan,
          left_width : Int32,
          on_pairs : Array({String, String}),
          residual : Array(Expression),
        ) : Nil
          if expr.is_a?(ScalarFunctionExpression)
            base = base_function_name(lookup_function_name(expr.function_reference))
            if base == "and" && expr.arguments.size >= 2
              vals = expr.arguments.compact_map(&.value)
              if vals.size == expr.arguments.size
                vals.each { |v| extract_equi_join_pairs(v, left, right, left_width, on_pairs, residual) }
                return
              end
            elsif base == "equal" && expr.arguments.size == 2
              lhs = expr.arguments[0].value
              rhs = expr.arguments[1].value
              if lhs.is_a?(FieldReferenceExpression) && rhs.is_a?(FieldReferenceExpression)
                li = lhs.field_index
                ri = rhs.field_index
                if li < left_width && ri >= left_width
                  on_pairs << {left.schema[li].name, right.schema[ri - left_width].name}
                  return
                elsif ri < left_width && li >= left_width
                  on_pairs << {left.schema[ri].name, right.schema[li - left_width].name}
                  return
                end
              end
            end
          end
          residual << expr
        end

        private def decode_expr(expr : Expression, schema : Columnar::Schema) : LogicalExpr
          case expr
          when FieldReferenceExpression
            ColumnExpr.new(schema[expr.field_index].name)
          when LiteralExpression
            LiteralExpr.new(decode_literal(expr))
          when ScalarFunctionExpression
            decode_scalar_function(expr, schema)
          when CastExpression
            target = decode_type(expr.target_type)
            strict = expr.failure_behavior != FailureBehavior::ReturnNull
            CastExpr.new(decode_expr(expr.input, schema), target, strict)
          when IfThenExpression
            branches = Array({LogicalExpr, LogicalExpr}).new(expr.ifs.size)
            expr.ifs.each do |ic|
              branches << {decode_expr(ic.if_expr, schema), decode_expr(ic.then_expr, schema)}
            end
            else_e = expr.else_expr.try { |e| decode_expr(e, schema) }
            CaseExpr.new(branches, else_e)
          when SingularOrListExpression
            if expr.options.empty?
              LiteralExpr.new(ScalarValue.from(false))
            else
              val = decode_expr(expr.value, schema)
              acc : LogicalExpr = BinaryExpr.new(val, BinaryOp::Eq, decode_expr(expr.options[0], schema))
              (1...expr.options.size).each do |i|
                acc = BinaryExpr.new(acc, BinaryOp::Or, BinaryExpr.new(val, BinaryOp::Eq, decode_expr(expr.options[i], schema)))
              end
              acc
            end
          else
            raise UnsupportedError.new("Substrait decoder does not support expression #{expr.class}")
          end
        end

        private def decode_scalar_function(expr : ScalarFunctionExpression, schema : Columnar::Schema) : LogicalExpr
          raw_name = lookup_function_name(expr.function_reference)
          base = base_function_name(raw_name)
          args = Array(LogicalExpr).new(expr.arguments.size)
          expr.arguments.each do |a|
            if v = a.value
              args << decode_expr(v, schema)
            end
          end

          case base
          when "equal", "eq"      then BinaryExpr.new(args[0], BinaryOp::Eq, args[1])
          when "not_equal", "neq" then BinaryExpr.new(args[0], BinaryOp::Neq, args[1])
          when "lt"               then BinaryExpr.new(args[0], BinaryOp::Lt, args[1])
          when "lte"              then BinaryExpr.new(args[0], BinaryOp::Lte, args[1])
          when "gt"               then BinaryExpr.new(args[0], BinaryOp::Gt, args[1])
          when "gte"              then BinaryExpr.new(args[0], BinaryOp::Gte, args[1])
          when "and"
            return args[0] if args.size == 1
            acc = args[0]
            (1...args.size).each { |i| acc = BinaryExpr.new(acc, BinaryOp::And, args[i]) }
            acc
          when "or"
            return args[0] if args.size == 1
            acc = args[0]
            (1...args.size).each { |i| acc = BinaryExpr.new(acc, BinaryOp::Or, args[i]) }
            acc
          when "xor"
            BinaryExpr.new(
              BinaryExpr.new(args[0], BinaryOp::Or, args[1]),
              BinaryOp::And,
              NotExpr.new(BinaryExpr.new(args[0], BinaryOp::And, args[1]))
            )
          when "add"             then BinaryExpr.new(args[0], BinaryOp::Add, args[1])
          when "subtract", "sub" then BinaryExpr.new(args[0], BinaryOp::Sub, args[1])
          when "multiply", "mul" then BinaryExpr.new(args[0], BinaryOp::Mul, args[1])
          when "divide", "div"   then BinaryExpr.new(args[0], BinaryOp::Div, args[1])
          when "not"             then NotExpr.new(args[0])
          when "negate", "neg"   then BinaryExpr.new(LiteralExpr.new(ScalarValue.from(0_i64)), BinaryOp::Sub, args[0])
          when "is_null"         then IsNullExpr.new(args[0], negated: false)
          when "is_not_null"     then IsNullExpr.new(args[0], negated: true)
          when "coalesce"
            if udf = @session.udf?(base)
              return ScalarUdfExpr.new(udf, args)
            end
            return args[0] if args.size == 1
            branches = Array({LogicalExpr, LogicalExpr}).new(args.size - 1)
            (0...(args.size - 1)).each do |i|
              branches << {IsNullExpr.new(args[i], negated: true).as(LogicalExpr), args[i]}
            end
            CaseExpr.new(branches, args.last)
          when "nullif"
            if udf = @session.udf?(base)
              return ScalarUdfExpr.new(udf, args)
            end
            null_lit = LiteralExpr.new(ScalarValue.null(args[0].data_type(schema))).as(LogicalExpr)
            CaseExpr.new([{BinaryExpr.new(args[0], BinaryOp::Eq, args[1]).as(LogicalExpr), null_lit}], args[0])
          when "not_like"
            if udf = @session.udf?(base)
              ScalarUdfExpr.new(udf, args)
            else
              like_udf = @session.udf?("like") || BuiltinUdfs.get?("like").not_nil!
              NotExpr.new(ScalarUdfExpr.new(like_udf, args))
            end
          when "not_ilike"
            if udf = @session.udf?(base)
              ScalarUdfExpr.new(udf, args)
            else
              ilike_udf = @session.udf?("ilike") || BuiltinUdfs.get?("ilike").not_nil!
              NotExpr.new(ScalarUdfExpr.new(ilike_udf, args))
            end
          else
            if udf = @session.udf?(base) || @session.udf?(raw_name)
              ScalarUdfExpr.new(udf, args)
            elsif builtin = BuiltinUdfs.get?(base)
              ScalarUdfExpr.new(builtin, args)
            else
              raise UnsupportedError.new("Unsupported Substrait scalar function #{raw_name.inspect}")
            end
          end
        end

        private def unsigned_variation?(ref : UInt32) : Bool
          return false if ref == 0_u32
          if name = @type_variations[ref]?
            low = name.downcase
            low.includes?("unsigned") || low == "u8" || low == "u16" || low == "u32" || low == "u64"
          else
            # DataFusion's `UNSIGNED_INTEGER_TYPE_VARIATION_REF = 1`
            ref == 1_u32
          end
        end

        private def decode_literal(lit : LiteralExpression) : ScalarValue
          unsigned = unsigned_variation?(lit.type_variation_reference)
          case lit.kind
          when .boolean?
            ScalarValue.from(lit.value.as(Bool))
          when .i8?
            unsigned ? ScalarValue.from(lit.value.as(Int8).to_u8!) : ScalarValue.from(lit.value.as(Int8))
          when .i16?
            unsigned ? ScalarValue.from(lit.value.as(Int16).to_u16!) : ScalarValue.from(lit.value.as(Int16))
          when .i32?
            unsigned ? ScalarValue.from(lit.value.as(Int32).to_u32!) : ScalarValue.from(lit.value.as(Int32))
          when .i64?
            unsigned ? ScalarValue.from(lit.value.as(Int64).to_u64!) : ScalarValue.from(lit.value.as(Int64))
          when .fp32?
            ScalarValue.from(lit.value.as(Float32))
          when .fp64?, .decimal?
            ScalarValue.from(lit.value.as(Float64))
          when .string?, .fixed_char?, .var_char?
            ScalarValue.from(lit.value.as(String))
          when .binary?, .fixed_binary?, .uuid?
            ScalarValue.new(Columnar::DataType.binary_view, String.new(lit.value.as(Bytes)))
          when .date?
            ScalarValue.new(Columnar::DataType.date32, lit.value.as(Int32))
          when .time?, .precision_time?
            ScalarValue.from(lit.value.as(Int64))
          when .interval_year_to_month?
            ScalarValue.from(lit.value.as(Int32))
          when .interval_day_to_second?
            ScalarValue.new(Columnar::DataType.duration(Columnar::TimeUnit::Nanosecond), lit.value.as(Int64))
          when .timestamp?
            ScalarValue.timestamp(lit.value.as(Int64), Columnar::TimeUnit::Microsecond, nil)
          when .timestamp_tz?
            ScalarValue.timestamp(lit.value.as(Int64), Columnar::TimeUnit::Microsecond, "UTC")
          when .precision_timestamp?
            ScalarValue.timestamp(lit.value.as(Int64), precision_to_time_unit(lit.precision), nil)
          when .precision_timestamp_tz?
            ScalarValue.timestamp(lit.value.as(Int64), precision_to_time_unit(lit.precision), "UTC")
          when .null?
            dt = lit.null_type ? decode_type(lit.null_type.not_nil!) : Columnar::DataType.null
            ScalarValue.null(dt)
          when .empty_list?, .empty_map?
            ScalarValue.null(Columnar::DataType.null)
          when .list?, .map?, .struct?, .interval_compound?
            ScalarValue.new(Columnar::DataType.binary_view, String.new(lit.value.as(Bytes)))
          when .user_defined?
            tname = @types[lit.type_reference]? || raise Error.new("Unknown Substrait UserDefined literal type anchor #{lit.type_reference}")
            uval = lit.value.as(UInt64)
            case tname
            when "u8"  then ScalarValue.from(uval.to_u8!)
            when "u16" then ScalarValue.from(uval.to_u16!)
            when "u32" then ScalarValue.from(uval.to_u32!)
            when "u64" then ScalarValue.from(uval)
            else            raise UnsupportedError.new("Unsupported UserDefined literal type #{tname.inspect}")
            end
          else
            raise UnsupportedError.new("Unsupported Substrait literal kind #{lit.kind}")
          end
        end

        private def decode_named_struct(ns : NamedStruct) : Columnar::Schema
          fields = ns.names.map_with_index do |name, i|
            st = ns.struct_types[i]
            Columnar::Field.new(name, decode_type(st), nullable: st.nullable?)
          end
          Columnar::Schema.new(fields)
        end

        private def decode_type(st : SubstraitType) : Columnar::DataType
          unsigned = unsigned_variation?(st.type_variation_reference)
          case st.tag
          when .boolean?
            Columnar::DataType.boolean
          when .i8?
            unsigned ? Columnar::DataType.uint8 : Columnar::DataType.int8
          when .i16?
            unsigned ? Columnar::DataType.uint16 : Columnar::DataType.int16
          when .i32?
            unsigned ? Columnar::DataType.uint32 : Columnar::DataType.int32
          when .i64?
            unsigned ? Columnar::DataType.uint64 : Columnar::DataType.int64
          when .fp32?
            Columnar::DataType.float32
          when .fp64?, .decimal?
            Columnar::DataType.float64
          when .string?, .fixed_char?, .var_char?
            Columnar::DataType.utf8_view
          when .binary?, .fixed_binary?, .uuid?, .list?, .map?, .struct?
            Columnar::DataType.binary_view
          when .date?
            Columnar::DataType.date32
          when .time?, .precision_time?
            Columnar::DataType.int64
          when .interval_year?
            Columnar::DataType.int32
          when .interval_day?, .interval_compound?
            Columnar::DataType.duration(Columnar::TimeUnit::Nanosecond)
          when .timestamp?
            Columnar::DataType.timestamp(Columnar::TimeUnit::Microsecond, nil)
          when .timestamp_tz?
            Columnar::DataType.timestamp(Columnar::TimeUnit::Microsecond, "UTC")
          when .precision_timestamp?
            Columnar::DataType.timestamp(precision_to_time_unit(st.precision), nil)
          when .precision_timestamp_tz?
            Columnar::DataType.timestamp(precision_to_time_unit(st.precision), "UTC")
          when .user_defined?
            tname = @types[st.type_reference]? || raise Error.new("Unknown Substrait UserDefined type anchor #{st.type_reference}")
            case tname
            when "u8"          then Columnar::DataType.uint8
            when "u16"         then Columnar::DataType.uint16
            when "u32"         then Columnar::DataType.uint32
            when "u64"         then Columnar::DataType.uint64
            when "null"        then Columnar::DataType.null
            when "duration_s"  then Columnar::DataType.duration(Columnar::TimeUnit::Second)
            when "duration_ms" then Columnar::DataType.duration(Columnar::TimeUnit::Millisecond)
            when "duration_us" then Columnar::DataType.duration(Columnar::TimeUnit::Microsecond)
            when "duration_ns" then Columnar::DataType.duration(Columnar::TimeUnit::Nanosecond)
            else
              if tname.starts_with?("timestamp_tz:")
                parts = tname.split(':', 3)
                prec = parts[1].to_i
                tz = parts[2]
                Columnar::DataType.timestamp(precision_to_time_unit(prec), tz)
              else
                raise UnsupportedError.new("Unsupported Substrait UserDefined type #{tname.inspect}")
              end
            end
          else
            raise UnsupportedError.new("Unsupported Substrait Type tag #{st.tag}")
          end
        end

        private def precision_to_time_unit(precision : Int32) : Columnar::TimeUnit
          case precision
          when 0 then Columnar::TimeUnit::Second
          when 3 then Columnar::TimeUnit::Millisecond
          when 6 then Columnar::TimeUnit::Microsecond
          else        Columnar::TimeUnit::Nanosecond
          end
        end

        private def lookup_function_name(anchor : UInt32) : String
          @functions[anchor]? || raise Error.new("Unknown Substrait extension function anchor #{anchor}")
        end

        private def base_function_name(raw : String) : String
          raw.split(':', 2)[0].downcase
        end

        private def deduplicate_expr_names(exprs : Array(LogicalExpr)) : Array(LogicalExpr)
          used = Set(String).new
          exprs.map_with_index do |e, i|
            name = e.output_name
            if used.includes?(name)
              unique = "#{name}_#{i}"
              used << unique
              AliasExpr.new(e, unique).as(LogicalExpr)
            else
              used << name
              e
            end
          end
        end
      end
    end

    # ------------------------------------------------------------------
    # Clean Public Module-Level API
    # ------------------------------------------------------------------

    def self.to_plan_message(plan : LogicalPlan) : SubstraitPlan
      Codec.to_plan_message(plan)
    end

    def self.to_plan_message(builder : LogicalPlanBuilder) : SubstraitPlan
      Codec.to_plan_message(builder.build)
    end

    def self.to_bytes(plan : LogicalPlan) : Bytes
      Codec.encode(plan)
    end

    def self.to_bytes(builder : LogicalPlanBuilder) : Bytes
      Codec.encode(builder.build)
    end

    def self.from_bytes(bytes : Bytes, session : Session) : LogicalPlan
      Codec.decode(bytes, session)
    end
  end
end
