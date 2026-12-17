package eloqc

import "core:fmt"
import "core:odin/ast"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"

// What names mean while reading one expression.
Scope :: struct {
	parsed:        ^Parsed,
	procedure:     ^Procedure,
	flow_type:     ^Type,
	flow_variable: string,
	touches_state: bool,
	row_table:     ^Type, // the table whose current row columns read from
	row_open:      bool, // the first column read picks row_table (on-demand values)
	access:        ^Access, // where reads go, when someone wants them
	cached:        ^map[string]bool, // values and fields read from a local, `cached_name`
}

note_read :: proc(scope: ^Scope, name: string) {
	if scope.access == nil do return
	scope.access.reads[name] = true
	scope.access.direct_reads[name] = true
}

note_value_read :: proc(scope: ^Scope, name: string, value: Access) {
	if scope.access == nil do return
	scope.access.value_reads[name] = true
	for read in value.reads do scope.access.reads[read] = true
	scope.access.indexes ||= value.indexes
	scope.access.pipes ||= value.pipes
}

merge_access :: proc(into: ^Access, from: Access) {
	if into == nil do return
	for name in from.reads do into.reads[name] = true
	for name in from.writes do into.writes[name] = true
	for name in from.value_reads do into.value_reads[name] = true
	for name in from.direct_reads do into.direct_reads[name] = true
	for name in from.index_writes do into.index_writes[name] = true
	into.indexes ||= from.indexes
	into.pipes ||= from.pipes
}

column_name :: proc(table: ^Type, column: string) -> string {
	return strings.concatenate({table.name, ".", column})
}

// The state name a write lands in: a field, or "table.column". A write by index
// counts as writing the whole column.
target_name :: proc(program: ^Program, expression: ^ast.Expr) -> string {
	if selector, ok := expression.derived.(^ast.Selector_Expr); ok {
		if table := table_named(program, without_index(selector.expr)); table != nil do return column_name(table, selector.field.name)
		return target_name(program, selector.expr)
	}
	return root_name(expression).name
}

note_write :: proc(program: ^Program, access: ^Access, expression: ^ast.Expr) {
	if access == nil do return
	by_index := written_by_index(program, expression)
	if table := table_named(program, without_index(expression)); table != nil {
		for column in table.fields {
			access.writes[column_name(table, column.name)] = true
			if by_index do access.index_writes[column_name(table, column.name)] = true
		}
		return
	}
	access.writes[target_name(program, expression)] = true
	if by_index do access.index_writes[target_name(program, expression)] = true
}

// `enemies[target].health`: a row picked by index, not the current one.
written_by_index :: proc(program: ^Program, expression: ^ast.Expr) -> bool {
	#partial switch node in expression.derived {
	case ^ast.Index_Expr:
		return table_named(program, node.expr) != nil || written_by_index(program, node.expr)
	case ^ast.Selector_Expr:
		return written_by_index(program, node.expr)
	}
	return false
}

// `enemies` in `enemies[target]`.
without_index :: proc(expression: ^ast.Expr) -> ^ast.Expr {
	if indexed, ok := expression.derived.(^ast.Index_Expr); ok do return indexed.expr
	return expression
}

// A column or a per-row value needs a row of its table.
use_row :: proc(scope: ^Scope, table: ^Type, location: Location) {
	switch {
	case scope.row_table == table:
	case scope.row_table == nil && scope.row_open:
		scope.row_table = table
	case:
		fail(location, "%s is per row, use it in a line over %s", table.name, table.name)
	}
}

table_named :: proc(program: ^Program, expression: ^ast.Expr) -> ^Type {
	if expression == nil do return nil
	name, is_name := expression.derived.(^ast.Ident)
	if !is_name do return nil
	field, is_field := program.names[name.name].(^Field)
	return field.type if is_field && field.type.kind == .Table else nil
}

node_location :: proc(scope: ^Scope, node: ^ast.Node) -> Location {
	return {scope.parsed.location.path, scope.parsed.location.line + node.pos.line - WRAPPER_LINES - 1}
}

check_program :: proc(program: ^Program) {
	for &line in program.lines do expand_proc_pipes(program, &line.parts)
	for definition in program.definitions do expand_proc_pipes(program, &definition.pipe)
	for match in program.matches {
		for &arm in match.arms do expand_proc_pipes(program, &arm.parts)
	}
	for type in program.types do complete_type(program, type)
	for field in program.fields do check_field(program, field)
	for definition in program.definitions do check_definition(program, definition)
	for procedure in program.procedures do check_procedure(program, procedure)
	for _, name in program.names {
		if first, ok := name.(^Procedure); ok do check_overloads(first)
	}
	for match in program.matches do check_match(program, match)
	for &block in program.blocks {
		check_leading_gates(program, block.gates[:], nil, &block.access, block.location)
	}
	for &line in program.lines {
		check_line(program, &line)
		if line.block > 0 {
			for name in line.access.writes do program.blocks[line.block - 1].writes[name] = true
		}
	}
}

// Procs defined by a pipe are written in place where they are used.
expand_proc_pipes :: proc(program: ^Program, parts: ^[dynamic]Part) {
	expanded: [dynamic]Part
	for part in parts {
		procedure, is_procedure := program.names[part.name].(^Procedure)
		if part.kind != .Procedure || !is_procedure || len(procedure.pipe) == 0 {
			append(&expanded, part)
			continue
		}
		switch procedure.status {
		case .Checking:
			fail(procedure.parsed.location, "%s is defined in terms of itself", procedure.name)
		case .Unchecked:
			procedure.status = .Checking
			expand_proc_pipes(program, &procedure.pipe)
			procedure.status = .Checked
		case .Checked:
		}
		append(&expanded, ..procedure.pipe[:])
	}
	parts^ = expanded
}

complete_type :: proc(program: ^Program, type: ^Type) {
	if type.capacity_name != "" {
		type.count = constant_count(program, type.capacity_name, type.location)
		type.capacity_name = ""
	}
	if type.alias != nil {
		scope := Scope{parsed = &type.alias_parsed}
		array, ok := type.alias.derived.(^ast.Array_Type)
		if !ok do fail(type.location, "%s: expected an array type", type.name)
		type.alias = nil
		type.element, type.count = array_shape(program, &scope, array)
	}
	for field in type.fields {
		if field.type == nil {
			scope := Scope{parsed = &field.parsed}
			field.type = resolve_type(program, &scope, field.type_expression)
		}
		if type.kind == .Table && holds_table(field.type) {
			fail(field.location, "%s holds a table and cannot be a column", field.name)
		}
	}
}

holds_table :: proc(type: ^Type) -> bool {
	if type == nil do return false
	#partial switch type.kind {
	case .Table:
		return true
	case .Struct:
		for field in type.fields {
			if holds_table(field.type) do return true
		}
	case .Array:
		return holds_table(type.element)
	}
	return false
}

resolve_type :: proc(program: ^Program, scope: ^Scope, expression: ^ast.Expr) -> ^Type {
	location := node_location(scope, expression)
	#partial switch node in expression.derived {
	case ^ast.Ident:
		if table := table_named(program, expression); table != nil {
			complete_type(program, table)
			return table
		}
		type, ok := program.names[node.name].(^Type)
		if !ok do fail(location, "%s is not a type", node.name)
		complete_type(program, type)
		return type
	case ^ast.Array_Type:
		element, count := array_shape(program, scope, node)
		name := fmt.aprintf("[%d]%s", count, element.name)
		if existing, found := program.names[name].(^Type); found do return existing
		type := new_clone(Type{name = name, kind = .Array, element = element, count = count})
		program.names[name] = type
		append(&program.types, type)
		return type
	}
	fail(location, "not a type")
}

array_shape :: proc(program: ^Program, scope: ^Scope, array: ^ast.Array_Type) -> (element: ^Type, count: int) {
	location := node_location(scope, array)
	if array.len == nil do fail(location, "an array needs a fixed length")
	if name, is_name := array.len.derived.(^ast.Ident); is_name {
		count = constant_count(program, name.name, location)
	} else {
		literal, ok := array.len.derived.(^ast.Basic_Lit)
		if !ok || literal.tok.kind != .Integer do fail(location, "an array needs a fixed integer length")
		count, _ = strconv.parse_int(literal.tok.text)
	}
	element = resolve_type(program, scope, array.elem)
	if holds_table(element) do fail(location, "an array cannot hold a table")
	return element, count
}

// A size given by name: `shell_capacity :: 512`.
constant_count :: proc(program: ^Program, name: string, location: Location) -> int {
	count := 0
	if definition, is_definition := program.names[name].(^Definition); is_definition {
		if literal, is_literal := definition.expression.derived.(^ast.Basic_Lit); is_literal && literal.tok.kind == .Integer {
			count, _ = strconv.parse_int(literal.tok.text)
		}
	}
	if count < 1 do fail(location, "%s must be a positive integer constant", name)
	return count
}

check_field :: proc(program: ^Program, field: ^Field) {
	scope := Scope{parsed = &field.parsed}
	if field.type_expression != nil {
		field.type = resolve_type(program, &scope, field.type_expression)
		if holds_table(field.type) do fail(field.location, "%s holds a table and cannot be stored in state", field.name)
	}
	if field.initial == nil {
		if field.type == nil do fail(field.location, "%s needs a type or a value", field.name)
		return
	}
	initial_type := type_of(program, &scope, field.initial)
	if scope.touches_state do fail(field.location, "the starting value of %s must be constant", field.name)
	if field.type == nil {
		field.type = default_type(initial_type)
	} else if !fits(field.type, initial_type, field.location) {
		fail(field.location, "%s is %s, its starting value is %s", field.name, field.type.name, initial_type.name)
	}
}

check_definition :: proc(program: ^Program, definition: ^Definition) {
	switch definition.status {
	case .Checked:
		return
	case .Checking:
		fail(definition.parsed.location, "%s is defined in terms of itself", definition.name)
	case .Unchecked:
	}
	definition.status = .Checking
	scope := Scope{parsed = &definition.parsed, row_open = true, access = &definition.access}
	type := type_of(program, &scope, definition.expression)
	definition.row_table = scope.row_table
	if len(definition.pipe) > 0 {
		definition.access.pipes = true
		type = check_value_pipe(program, definition, default_type(type))
	}
	definition.constant = !scope.touches_state && len(definition.pipe) == 0
	definition.type = definition.constant ? type : default_type(type)
	definition.status = .Checked
}

// A value has no side effects, so its procs may not write state or call C.
check_value_pipe :: proc(program: ^Program, definition: ^Definition, flow: ^Type) -> ^Type {
	location := definition.parsed.location
	flow := flow
	for part in definition.pipe {
		if math_arity(part.name) > 0 {
			flow = check_math(part.name, flow, location)
			continue
		}
		first, ok := program.names[part.name].(^Procedure)
		if !ok do fail(location, "%s is not a proc", part.name)
		procedure := resolve_procedure(program, first, flow, location)
		if procedure.foreign_name != "" && procedure.inline_c == "" do fail(location, "%s calls linked C, a value cannot", part.name)
		check_procedure(program, procedure)
		if len(procedure.access.writes) > 0 do fail(location, "%s writes state, a value cannot", part.name)
		flow = check_call(program, procedure, flow, nil, definition.row_table, location)
		merge_access(&definition.access, procedure.access)
	}
	return flow
}

check_overloads :: proc(first: ^Procedure) {
	for procedure := first; procedure != nil; procedure = procedure.next_overload {
		for other := procedure.next_overload; other != nil; other = other.next_overload {
			if fed_slot(procedure).type == fed_slot(other).type {
				fail(other.parsed.location, "%s already takes %s", other.name, fed_slot(other).type.name)
			}
		}
	}
}

// The slot the flowing value feeds.
fed_slot :: proc(procedure: ^Procedure) -> ^Slot {
	return procedure.input if procedure.input != nil else procedure.output
}

// The proc of this name that takes `flow`: the exact type first, else the only one.
resolve_procedure :: proc(program: ^Program, first: ^Procedure, flow: ^Type, location: Location) -> ^Procedure {
	if !first.overloaded do return first
	for procedure := first; procedure != nil; procedure = procedure.next_overload {
		check_procedure(program, procedure)
		if fed_slot(procedure).type == flow do return procedure
	}
	fail(location, "no %s takes %s", first.name, flow.name)
}

check_procedure :: proc(program: ^Program, procedure: ^Procedure) {
	switch procedure.status {
	case .Checked:
		return
	case .Checking:
		fail(procedure.parsed.location, "%s is defined in terms of itself", procedure.name)
	case .Unchecked:
	}
	procedure.status = .Checking
	defer procedure.status = .Checked
	location := procedure.parsed.location
	scope := Scope{parsed = &procedure.parsed, procedure = procedure, access = &procedure.access}
	if procedure.foreign_name != "" {
		check_foreign(program, procedure)
		return
	}

	for statement in procedure.parsed.statements {
		assignment, ok := statement.derived.(^ast.Assign_Stmt)
		if !ok do fail(node_location(&scope, statement), "a proc body holds assignments only")
		if len(assignment.lhs) != 1 || len(assignment.rhs) != 1 {
			fail(node_location(&scope, statement), "assign one value at a time")
		}
		target := root_name(assignment.lhs[0])
		// names in the target's indexes are read
		for name in gather_names(assignment.lhs[0]) do mark_slot(procedure, &scope, name, name != target)
		for name in gather_names(assignment.rhs[0]) do mark_slot(procedure, &scope, name, true)
		mark_slot(procedure, &scope, target, assignment.op.text != "=", true)
	}

	for &slot in procedure.slots {
		switch found in program.names[slot.name] {
		case ^Type:
			complete_type(program, found)
			slot.type = found
		case ^Field:
			slot.type = found.type.row if found.type.kind == .Table else found.type
		case nil:
			slot.type = column_type(program, slot.name, location)
		case ^Definition, ^Procedure, ^Match:
			fail(location, "slot %s must be labeled with a type, a state name or a column", slot.name)
		}
		if holds_table(slot.type) do fail(location, "slot %s holds a table and is for foreign procs only", slot.name)
		switch {
		case slot.written:
			if procedure.output != nil do fail(location, "%s writes two slots: %s and %s", procedure.name, procedure.output.name, slot.name)
			procedure.output = &slot
		case slot.read:
			if procedure.input != nil do fail(location, "%s reads two slots: %s and %s", procedure.name, procedure.input.name, slot.name)
			procedure.input = &slot
		}
	}
	if len(procedure.slots) == 0 do fail(location, "%s has no slot, mark one with $", procedure.name)

	for statement in procedure.parsed.statements {
		check_assignment(program, &scope, statement.derived.(^ast.Assign_Stmt))
	}
}

check_foreign :: proc(program: ^Program, procedure: ^Procedure) {
	scope := Scope{parsed = &procedure.parsed}
	defer if procedure.inline_c != "" && procedure.overloaded {
		procedure.foreign_name = fmt.aprintf("c_%s_%s", procedure.name, c_type_name(procedure.input.type))
	}
	if table := table_named(program, procedure.foreign_types[0]); table != nil {
		check_table_foreign(program, procedure, table)
		return
	}
	for expression, index in procedure.foreign_types {
		if expression == nil do continue
		append(&procedure.slots, Slot{name = index == 0 ? "input" : "output", type = resolve_type(program, &scope, expression), read = index == 0, written = index == 1})
	}
	procedure.input = &procedure.slots[0]
	if len(procedure.slots) == 2 do procedure.output = &procedure.slots[1]
	if procedure.output != nil && holds_table(procedure.output.type) {
		fail(procedure.parsed.location, "%s cannot return %s, which holds a table", procedure.name, procedure.output.type.name)
	}
	if holds_table(procedure.input.type) {
		if procedure.output == nil do fail(procedure.parsed.location, "%s takes a struct with a table, give it a return type", procedure.name)
		note_table_foreign_access(&procedure.access, procedure.input.type)
	}
}

note_table_foreign_access :: proc(access: ^Access, type: ^Type) {
	#partial switch type.kind {
	case .Table:
		access.reads[column_name(type, "count")] = true
		for column in type.fields {
			access.reads[column_name(type, column.name)] = true
			access.writes[column_name(type, column.name)] = true
		}
	case .Struct:
		for field in type.fields do note_table_foreign_access(access, field.type)
	}
}

// A foreign proc on a table gets the whole table once, changes it in place, and counts
// as reading and writing all of it.
check_table_foreign :: proc(program: ^Program, procedure: ^Procedure, table: ^Type) {
	if output := procedure.foreign_types[1]; output != nil && table_named(program, output) != table {
		fail(procedure.parsed.location, "%s takes %s, it can only give %s back", procedure.name, table.name, table.name)
	}
	append(&procedure.slots, Slot{name = "input", type = table, read = true})
	procedure.input = &procedure.slots[0]
	procedure.access.reads[column_name(table, "count")] = true
	for column in table.fields {
		procedure.access.reads[column_name(table, column.name)] = true
		procedure.access.writes[column_name(table, column.name)] = true
	}
}

// The table of `enemies |sort| enemies` (optionally after leading gates),
// a line that hands a whole table to a foreign proc.
table_flow :: proc(program: ^Program, parts: []Part) -> ^Type {
	head := leading_gate_count(parts)
	if len(parts) - head < 2 || parts[head].kind != .Data || parts[head + 1].kind != .Procedure do return nil
	procedure, is_procedure := program.names[parts[head + 1].name].(^Procedure)
	if !is_procedure || procedure.foreign_name == "" do return nil
	table := table_named(program, parts[head].expression)
	return table if table != nil && table_named(program, procedure.foreign_types[0]) == table else nil
}

leading_gate_count :: proc(parts: []Part) -> int {
	head := 0
	for head < len(parts) && parts[head].kind == .Gate do head += 1
	return head
}

uses_flow :: proc(expression: ^ast.Expr) -> bool {
	for name in gather_names(expression) {
		if name.name == FLOW_NAME do return true
	}
	return false
}

// A column name as a slot label, when every table agrees on its type.
column_type :: proc(program: ^Program, name: string, location: Location) -> ^Type {
	type: ^Type
	for field in program.fields {
		if field.type.kind != .Table do continue
		for column in field.type.fields {
			if column.name != name do continue
			if type != nil && type != column.type do fail(location, "slot %s: columns named %s differ in type, label it with a type", name, name)
			type = column.type
		}
	}
	if type == nil do fail(location, "slot %s must be labeled with a type, a state name or a column", name)
	return type
}

// Adds a slot for a `$` name, and records how slot names are used.
mark_slot :: proc(procedure: ^Procedure, scope: ^Scope, name: ^ast.Ident, read: bool, written := false) {
	if name == nil do return
	slot := find_slot(procedure, name.name)
	if slot == nil {
		if !scope.parsed.slot_offsets[name.pos.offset] do return
		append(&procedure.slots, Slot{name = name.name})
		slot = &procedure.slots[len(procedure.slots) - 1]
	}
	slot.read ||= read
	slot.written ||= written
}

find_slot :: proc(procedure: ^Procedure, name: string) -> ^Slot {
	if procedure == nil do return nil
	for &slot in procedure.slots {
		if slot.name == name do return &slot
	}
	return nil
}

// Every name read by an expression, not counting field names after a dot.
// Given `program`, a table under an index or `.count`/`.added` is left out: those are not per row.
gather_names :: proc(expression: ^ast.Expr, program: ^Program = nil) -> [dynamic]^ast.Ident {
	names: [dynamic]^ast.Ident
	gather :: proc(expression: ^ast.Expr, names: ^[dynamic]^ast.Ident, program: ^Program) {
		if expression == nil do return
		#partial switch node in expression.derived {
		case ^ast.Ident:
			append(names, node)
		case ^ast.Selector_Expr:
			if program != nil && table_named(program, node.expr) != nil && is_table_count(node.field.name) do return
			gather(node.expr, names, program)
		case ^ast.Index_Expr:
			if program == nil || table_named(program, node.expr) == nil do gather(node.expr, names, program)
			gather(node.index, names, program)
		case ^ast.Paren_Expr:
			gather(node.expr, names, program)
		case ^ast.Unary_Expr:
			gather(node.expr, names, program)
		case ^ast.Binary_Expr:
			gather(node.left, names, program)
			gather(node.right, names, program)
		case ^ast.Comp_Lit:
			struct_type: ^Type
			if program != nil && node.type != nil {
				if ident, ok := node.type.derived.(^ast.Ident); ok {
					if type, is_type := program.names[ident.name].(^Type); is_type && type.kind == .Struct {
						struct_type = type
					}
				}
			}
			for element in node.elems {
				skip := false
				if struct_type != nil {
					if field_value, is_fv := element.derived.(^ast.Field_Value); is_fv {
						if ident, ok := field_value.field.derived.(^ast.Ident); ok {
							for field in struct_type.fields {
								if field.name == ident.name && field.type != nil && field.type.kind == .Table {
									skip = true
									break
								}
							}
						}
					}
				}
				if !skip do gather(element, names, program)
			}
		case ^ast.Field_Value:
			gather(node.value, names, program)
		}
	}
	gather(expression, &names, program)
	return names
}

// C math procs, by the double name. A float flow calls the `f` version.
math_arity :: proc(name: string) -> int {
	switch name {
	case "sqrt", "cbrt", "sin", "cos", "tan", "asin", "acos", "atan", "sinh", "cosh", "tanh",
	     "exp", "exp2", "log", "log2", "log10", "floor", "ceil", "round", "trunc", "fabs":
		return 1
	case "atan2", "pow", "fmod", "fmin", "fmax", "hypot", "copysign":
		return 2
	}
	return 0
}

// One value: float, double, or an array of them, per element. Two values: a struct or
// array of two, in order. Returns what flows out.
check_math :: proc(name: string, flow: ^Type, location: Location) -> ^Type {
	if math_arity(name) == 1 {
		scalar := flow.element if flow.kind == .Array else flow
		if scalar.kind != .Float do fail(location, "%s takes float, double or an array of them, got %s", name, flow.name)
		return flow
	}
	values := math_values(flow)
	if len(values) != 2 || values[0].kind != .Float || values[0] != values[1] {
		fail(location, "%s takes two floats or two doubles, as a struct or array, got %s", name, flow.name)
	}
	return values[0]
}

math_values :: proc(flow: ^Type) -> [dynamic]^Type {
	types: [dynamic]^Type
	#partial switch flow.kind {
	case .Array:
		for _ in 0 ..< flow.count do append(&types, flow.element)
	case .Struct:
		for field in flow.fields do append(&types, field.type)
	}
	return types
}

// `shells.count` is the rows at step start, `shells.added` the adds waiting on step end.
is_table_count :: proc(name: string) -> bool {
	return name == "count" || name == "added"
}

// The name an assignment target hangs off: `a` in `a.b.c`.
root_name :: proc(expression: ^ast.Expr) -> ^ast.Ident {
	#partial switch node in expression.derived {
	case ^ast.Ident:
		return node
	case ^ast.Selector_Expr:
		return root_name(node.expr)
	case ^ast.Index_Expr:
		return root_name(node.expr)
	}
	return nil
}

check_assignment :: proc(program: ^Program, scope: ^Scope, assignment: ^ast.Assign_Stmt) {
	target := assignment.lhs[0]
	location := node_location(scope, target)
	root := root_name(target)
	if root == nil do fail(location, "can only assign to a slot or state")
	_, is_field := program.names[root.name].(^Field)
	if find_slot(scope.procedure, root.name) == nil && !is_field {
		fail(location, "can only assign to a slot or state, %s is neither", root.name)
	}

	if is_field && find_slot(scope.procedure, root.name) == nil do note_write(program, scope.access, target)
	target_type := type_of(program, scope, target)
	value_type := type_of(program, scope, assignment.rhs[0])
	if assignment.op.text != "=" {
		value_type = arithmetic_type(target_type, value_type, location)
	}
	if !fits(target_type, value_type, location) {
		fail(location, "cannot assign %s to %s", value_type.name, target_type.name)
	}
}

check_line :: proc(program: ^Program, line: ^Line) {
	parts := line.parts[:]
	head := leading_gate_count(parts)
	if len(parts) - head < 2 || parts[len(parts) - 1].kind != .Data {
		fail(line.location, "a line needs a source and a destination")
	}
	if table := table_flow(program, parts); table != nil {
		check_leading_gates(program, parts[:head], nil, &line.access, line.location)
		check_parts(program, parts[head + 1:], table, nil, nil, &line.access, line.location)
		return
	}
	line.row_table = line_row_table(program, line)
	last := &parts[len(parts) - 1]
	if table := table_named(program, last.expression); table != nil && table != line.row_table {
		last.appends = true
		table.appends = true
	}
	check_leading_gates(program, parts[:head], line.row_table, &line.access, line.location)
	flow: ^Type
	if parts[head].kind == .Procedure {
		destination := destination_of(parts[head + 1:], nil)
		flow = check_producer(program, &parts[head], destination, line.row_table, &line.access, line.location)
	} else {
		scope := Scope{parsed = &parts[head].parsed, row_table = line.row_table, access = &line.access}
		flow = default_type(type_of(program, &scope, parts[head].expression))
	}
	check_parts(program, parts[head + 1:], flow, nil, line.row_table, &line.access, line.location)
}

check_leading_gates :: proc(program: ^Program, gates: []Part, row_table: ^Type, access: ^Access, location: Location) {
	for &gate in gates {
		if uses_flow(gate.expression) do fail(location, "a gate before data cannot compare the flowing value")
		scope := Scope{parsed = &gate.parsed, row_table = row_table, access = access}
		if gate_type := type_of(program, &scope, gate.expression); gate_type.kind != .Boolean {
			fail(location, "a gate needs a bool, got %s", gate_type.name)
		}
	}
}

// A proc at the start of a line produces a value without reading an incoming flow.
check_producer :: proc(program: ^Program, part: ^Part, destination: ^Part, row_table: ^Type, access: ^Access, location: Location) -> ^Type {
	if math_arity(part.name) > 0 || part.name == "remove" do fail(location, "%s needs an input value", part.name)
	found, is_proc := program.names[part.name].(^Procedure)
	if !is_proc do fail(location, "%s cannot start a line", part.name)
	if found.overloaded do fail(location, "%s is overloaded, give it an input value", part.name)
	check_procedure(program, found)
	if found.foreign_name != "" || found.input != nil do fail(location, "%s needs an input value", part.name)
	if found.output == nil do fail(location, "%s gives no value", part.name)
	if found.output.read && (destination == nil || destination.appends) {
		fail(location, "%s reads %s, give it an input value", part.name, found.output.name)
	}
	if destination != nil {
		if !fits(destination_type(program, destination, row_table), found.output.type, location) {
			fail(location, "%s gives %s, which does not fit its destination", part.name, found.output.type.name)
		}
		if !destination.appends {
			destination_scope := Scope{parsed = &destination.parsed, row_table = row_table, access = access}
			type_of(program, &destination_scope, destination.expression)
		}
	}
	merge_access(access, found.access)
	return found.output.type
}

// The table a line runs over, once per row: the one its columns or per-row values
// name. A table at the end of the line is a target, not a reason to loop.
line_row_table :: proc(program: ^Program, line: ^Line) -> ^Type {
	table: ^Type
	last := len(line.parts) - 1
	for &part, index in line.parts {
		if index == last && table_named(program, part.expression) != nil do continue
		note_row_tables(program, &part, &table, line.location)
	}
	return table
}

note_row_tables :: proc(program: ^Program, part: ^Part, table: ^^Type, location: Location) {
	note :: proc(table: ^^Type, found: ^Type, location: Location) {
		if found == nil do return
		if table^ != nil && table^ != found do fail(location, "a line runs over one table, this one names %s and %s", table^.name, found.name)
		table^ = found
	}
	switch part.kind {
	case .Data, .Gate:
		for name in gather_names(part.expression, program) {
			#partial switch found in program.names[name.name] {
			case ^Field:
				if found.type.kind == .Table do note(table, found.type, location)
			case ^Definition:
				note(table, found.row_table, location)
			case ^Match:
				note(table, found.row_table, location)
			}
		}
	case .Procedure:
		match, is_match := program.names[part.name].(^Match)
		if !is_match do return
		note(table, match.row_table, location)
		for &arm in match.arms {
			for &arm_part in arm.parts do note_row_tables(program, &arm_part, table, location)
		}
	}
}

// Checks parts fed with `flow` and returns what flows out. `outer` is where output
// lands when the parts run out, for match arms.
// `access` collects what the parts touch, nil when nobody asks.
check_parts :: proc(program: ^Program, parts: []Part, flow: ^Type, outer: ^Part, row_table: ^Type, access: ^Access, location: Location) -> ^Type {
	flow := flow
	for &part, index in parts {
		scope := Scope{parsed = &part.parsed, flow_type = flow, row_table = row_table, access = access}
		switch part.kind {
		case .Gate:
			if gate_type := type_of(program, &scope, part.expression); gate_type.kind != .Boolean {
				fail(location, "a gate needs a bool, got %s", gate_type.name)
			}
		case .Data:
			if flow.kind == .Table {
				if table_named(program, part.expression) != flow do fail(location, "%s goes back to %s", flow.name, flow.name)
				continue
			}
			note_write(program, access, part.expression)
			if part.appends && access != nil do access.writes[column_name(table_named(program, part.expression), "added")] = true
			if part.appends {
				table := table_named(program, part.expression)
				if flow != table.row do fail(location, "a row of %s is %s, got %s", table.name, table.row.name, flow.name)
				continue
			}
			target_scope := scope
			target_scope.access = nil // a destination is written; it is read only when a proc starts from it
			check_target(program, &target_scope, part.expression, location)
			if target_type := type_of(program, &target_scope, part.expression); !fits(target_type, flow, location) {
				fail(location, "cannot write %s to %s", flow.name, target_type.name)
			}
		case .Procedure:
			destination := destination_of(parts[index + 1:], outer)
			if math_arity(part.name) > 0 {
				flow = check_math(part.name, flow, location)
				continue
			}
			if part.name == "remove" {
				if row_table == nil || flow != row_table.row do fail(location, "remove takes a row of the table the line runs over")
				row_table.removes = true
				if access != nil do access.writes[column_name(row_table, "removed")] = true
				continue
			}
			switch found in program.names[part.name] {
			case ^Procedure:
				procedure := resolve_procedure(program, found, flow, location)
				flow = check_call(program, procedure, flow, destination, row_table, location)
				merge_access(access, procedure.access)
				if procedure.input != nil && procedure.output != nil && destination != nil && !destination.appends {
					destination_scope := Scope{parsed = &destination.parsed, row_table = row_table, access = access}
					type_of(program, &destination_scope, destination.expression)
				}
			case ^Match:
				if !found.has_pipes do fail(location, "%s is a value, not a proc", part.name)
				check_match(program, found)
				merge_access(access, found.access)
				output: ^Type
				for &arm in found.arms {
					arm_output := check_parts(program, arm.parts[:], flow, destination, row_table, access, arm.location)
					if output != nil && arm_output != output {
						fail(arm.location, "arms of %s give %s and %s", part.name, output.name, arm_output.name)
					}
					output = arm_output
				}
				flow = output
			case ^Type, ^Field, ^Definition, nil:
				fail(location, "%s is not a proc", part.name)
			}
		}
	}
	return flow
}

check_call :: proc(program: ^Program, procedure: ^Procedure, flow: ^Type, destination: ^Part, row_table: ^Type, location: Location) -> ^Type {
	fed := fed_slot(procedure)
	if !fits(fed.type, flow, location) do fail(location, "%s takes %s, got %s", procedure.name, fed.type.name, flow.name)
	if procedure.output == nil do return flow
	if destination != nil {
		if !fits(destination_type(program, destination, row_table), procedure.output.type, location) {
			fail(location, "%s gives %s, which does not fit its destination", procedure.name, procedure.output.type.name)
		}
	}
	return procedure.output.type
}

destination_type :: proc(program: ^Program, destination: ^Part, row_table: ^Type) -> ^Type {
	if destination.appends do return table_named(program, destination.expression).row
	scope := Scope{parsed = &destination.parsed, row_table = row_table}
	return type_of(program, &scope, destination.expression)
}

// The data a proc's output lands in: the next data part, past any gates.
destination_of :: proc(rest: []Part, outer: ^Part) -> ^Part {
	for &part in rest {
		switch part.kind {
		case .Gate:
			continue
		case .Data:
			return &part
		case .Procedure:
			return nil
		}
	}
	return outer
}

check_match :: proc(program: ^Program, match: ^Match) {
	switch match.status {
	case .Checked:
		return
	case .Checking:
		fail(match.location, "%s is defined in terms of itself", match.name)
	case .Unchecked:
	}
	match.status = .Checking
	scope := Scope{parsed = &match.parsed, row_open = true, access = &match.access}
	subject := default_type(type_of(program, &scope, match.subject))
	match.subject_type = subject
	cases: []string
	#partial switch subject.kind {
	case .Enum:
		cases = subject.cases[:]
	case .Boolean:
		cases = {"true", "false"}
	case:
		fail(match.location, "a match needs an enum or bool, got %s", subject.name)
	}

	covered: map[string]bool
	for arm, index in match.arms {
		if arm.label == "else" {
			if index != len(match.arms) - 1 do fail(arm.location, "else must be the last arm")
			for name in cases do covered[name] = true
			continue
		}
		if !slice.contains(cases, arm.label) do fail(arm.location, "%s has no case %s", subject.name, arm.label)
		if covered[arm.label] do fail(arm.location, "case %s twice", arm.label)
		covered[arm.label] = true
	}
	for name in cases {
		if !covered[name] do fail(match.location, "%s misses case %s", match.name, name)
	}

	if !match.has_pipes {
		for &arm in match.arms {
			arm_scope := Scope{parsed = &arm.parsed, row_table = scope.row_table, row_open = true, access = &match.access}
			arm_type := type_of(program, &arm_scope, arm.value)
			match.type = arm_type if match.type == nil else unify(match.type, arm_type, arm.location)
			scope.touches_state ||= arm_scope.touches_state
			if arm_scope.row_table != nil do use_row(&scope, arm_scope.row_table, arm.location)
		}
		match.type = default_type(match.type)
	}
	match.touches_state = scope.touches_state
	match.row_table = scope.row_table
	match.status = .Checked
}

check_target :: proc(program: ^Program, scope: ^Scope, expression: ^ast.Expr, location: Location) {
	if selector, is_selector := expression.derived.(^ast.Selector_Expr); is_selector {
		if table := table_named(program, selector.expr); table != nil && (is_table_count(selector.field.name) || selector.field.name == "row") {
			fail(location, "cannot write to %s.%s", table.name, selector.field.name)
		}
	}
	root := root_name(expression)
	if root == nil do fail(location, "cannot write to this")
	if _, is_field := program.names[root.name].(^Field); !is_field {
		fail(location, "can only write to state, %s is not stored data", root.name)
	}
}

default_type :: proc(type: ^Type) -> ^Type {
	if type == untyped_integer do return builtin_type("int")
	if type == untyped_float do return builtin_type("float")
	return type
}


// Whether a value of type `source` can be stored in `target`. Numbers convert both
// ways, by C's rules.
accepts :: proc(target, source: ^Type) -> bool {
	if target == source do return true
	if is_number(target) && is_number(source) do return true
	if source.untyped && target.kind == .Array do return accepts(target.element, source)
	return false
}

is_number :: proc(type: ^Type) -> bool {
	return type.kind == .Integer || type.kind == .Float
}

// C's usual arithmetic conversions, by the common sizes.
wider_number :: proc(left, right: ^Type) -> ^Type {
	if left.kind != right.kind do return left if left.kind == .Float else right
	if left.kind == .Integer && left.size < 4 && right.size < 4 do return builtin_type("int")
	if left.size != right.size do return left if left.size > right.size else right
	return right if is_unsigned(right) && !is_unsigned(left) else left
}

is_unsigned :: proc(type: ^Type) -> bool {
	return strings.has_prefix(type.name, "u") || type.name == "size_t"
}

unify :: proc(left, right: ^Type, location: Location) -> ^Type {
	switch {
	case left == right:
		return left
	case left.untyped && right.untyped:
		return untyped_float
	case left == untyped_float && right.kind == .Integer, right == untyped_float && left.kind == .Integer:
		return untyped_float
	case left.untyped && accepts(right, left):
		return right
	case right.untyped && accepts(left, right):
		return left
	case is_number(left) && is_number(right):
		return wider_number(left, right)
	}
	fail(location, "type mismatch: %s and %s", left.name, right.name)
}

is_numeric :: proc(type: ^Type) -> bool {
	#partial switch type.kind {
	case .Integer, .Float:
		return true
	case .Array:
		return is_numeric(type.element)
	}
	return false
}

// `+ - * /`: element-wise on arrays, and a scalar spreads over an array.
arithmetic_type :: proc(left, right: ^Type, location: Location) -> ^Type {
	result: ^Type
	switch {
	case left.kind == .Array && right.kind != .Array:
		if !accepts(left.element, right) do fail(location, "type mismatch: %s and %s", left.name, right.name)
		result = left
	case right.kind == .Array && left.kind != .Array:
		if !accepts(right.element, left) do fail(location, "type mismatch: %s and %s", left.name, right.name)
		result = right
	case:
		result = unify(left, right, location)
	}
	if !is_numeric(result) do fail(location, "arithmetic needs numbers, got %s", result.name)
	return result
}

ELEMENT_NAMES :: [?]string{"xyzw", "rgba"}

element_index :: proc(type: ^Type, name: string) -> int {
	if len(name) != 1 do return -1
	for names in ELEMENT_NAMES {
		index := strings.index_byte(names, name[0])
		if index >= 0 && index < type.count do return index
	}
	return -1
}

enum_named :: proc(program: ^Program, expression: ^ast.Expr) -> ^Type {
	name, is_name := expression.derived.(^ast.Ident)
	if !is_name do return nil
	type, is_type := program.names[name.name].(^Type)
	return type if is_type && type.kind == .Enum else nil
}

type_of :: proc(program: ^Program, scope: ^Scope, expression: ^ast.Expr) -> ^Type {
	location := node_location(scope, expression)
	#partial switch node in expression.derived {
	case ^ast.Basic_Lit:
		#partial switch node.tok.kind {
		case .Integer:
			return untyped_integer
		case .Float:
			return untyped_float
		}
	case ^ast.Ident:
		return type_of_name(program, scope, node.name, location)
	case ^ast.Paren_Expr:
		return type_of(program, scope, node.expr)
	case ^ast.Selector_Expr:
		if enum_type := enum_named(program, node.expr); enum_type != nil {
			for name in enum_type.cases {
				if name == node.field.name do return enum_type
			}
			fail(location, "%s has no case %s", enum_type.name, node.field.name)
		}
		if table := indexed_table(program, scope, node.expr); table != nil {
			note_read(scope, column_name(table, node.field.name))
			return struct_field(table.row, node.field.name, location).type
		}
		if table := table_named(program, node.expr); table != nil && find_slot(scope.procedure, table.name) == nil {
			scope.touches_state = true
			note_read(scope, column_name(table, node.field.name))
			if is_table_count(node.field.name) do return builtin_type("int")
			use_row(scope, table, location)
			if node.field.name == "row" do return builtin_type("int")
			return struct_field(table.row, node.field.name, location).type
		}
		base := type_of(program, scope, node.expr)
		#partial switch base.kind {
		case .Struct:
			for field in base.fields {
				if field.name == node.field.name do return field.type
			}
		case .Array:
			if element_index(base, node.field.name) >= 0 do return base.element
		}
		fail(location, "%s has no field %s", base.name, node.field.name)
	case ^ast.Unary_Expr:
		operand := type_of(program, scope, node.expr)
		switch node.op.text {
		case "-", "+":
			if !is_numeric(operand) do fail(location, "%s needs a number", node.op.text)
			return operand
		case "!":
			if operand.kind != .Boolean do fail(location, "not needs a bool")
			return operand
		}
	case ^ast.Binary_Expr:
		left := type_of(program, scope, node.left)
		right := type_of(program, scope, node.right)
		switch node.op.text {
		case "&&", "||":
			if left.kind != .Boolean || right.kind != .Boolean do fail(location, "%s needs bools", node.op.text)
			return left
		case "==", "!=":
			if unify(left, right, location).kind == .Struct do fail(location, "structs cannot be compared")
			return builtin_type("bool")
		case "<", ">", "<=", ">=":
			if unified := unify(left, right, location); unified.kind != .Integer && unified.kind != .Float {
				fail(location, "%s needs numbers", node.op.text)
			}
			return builtin_type("bool")
		case "+", "-", "*", "/":
			return arithmetic_type(left, right, location)
		case "%", "&", "|", "~", "<<", ">>":
			if unified := unify(left, right, location); unified.kind == .Integer do return unified
			fail(location, "%s needs integers", node.op.text)
		}
	case ^ast.Call_Expr:
		fail(location, "expressions have no calls: pipe through a proc, like |sqrt|")
	case ^ast.Comp_Lit:
		if node.type == nil do fail(location, "name the type: Vector{1, 2, 3}")
		type := resolve_type(program, scope, node.type)
		#partial switch type.kind {
		case .Array:
			if len(node.elems) != type.count do fail(location, "%s takes %d values", type.name, type.count)
			for element in node.elems {
				if !fits(type.element, type_of(program, scope, element), location) do fail(location, "%s holds %s", type.name, type.element.name)
			}
		case .Struct:
			provided: map[string]bool
			for element in node.elems {
				field_value, ok := element.derived.(^ast.Field_Value)
				if !ok do fail(location, "name each field: %s{health = 1}", type.name)
				field := struct_field(type, field_value.field.derived.(^ast.Ident).name, location)
				provided[field.name] = true
				if field.type.kind == .Table {
					if table_named(program, field_value.value) != field.type {
						fail(location, "%s.%s must be table %s", type.name, field.name, field.type.name)
					}
					scope.touches_state = true
					continue
				}
				if !fits(field.type, type_of(program, scope, field_value.value), location) do fail(location, "%s.%s is %s", type.name, field.name, field.type.name)
			}
			for field in type.fields {
				if field.type.kind == .Table && !provided[field.name] {
					fail(location, "%s.%s must be set to %s", type.name, field.name, field.type.name)
				}
			}
		case:
			fail(location, "%s cannot be built with {}", type.name)
		}
		return type
	case ^ast.Index_Expr:
		if table := indexed_table(program, scope, node); table != nil {
			for column in table.fields do note_read(scope, column_name(table, column.name))
			return table.row
		}
		base := type_of(program, scope, node.expr)
		if base.kind != .Array do fail(location, "only tables and fixed arrays take an index, %s does not", base.name)
		check_index(program, scope, node)
		if literal, is_literal := node.index.derived.(^ast.Basic_Lit); is_literal {
			index, _ := strconv.parse_int(literal.tok.text)
			if index >= base.count do fail(location, "%s holds %d, index %d is out of range", base.name, base.count, index)
		} else if scope.access != nil {
			scope.access.indexes = true
		}
		return base.element
	}
	fail(location, "not allowed in eloq: %v", reflect.union_variant_typeid(expression.derived))
}

// The table of `enemies[target]`, nil for anything else.
indexed_table :: proc(program: ^Program, scope: ^Scope, expression: ^ast.Expr) -> ^Type {
	indexed, ok := expression.derived.(^ast.Index_Expr)
	if !ok do return nil
	table := table_named(program, indexed.expr)
	if table == nil || find_slot(scope.procedure, table.name) != nil do return nil
	check_index(program, scope, indexed)
	scope.touches_state = true
	if scope.access != nil do scope.access.indexes = true
	return table
}

check_index :: proc(program: ^Program, scope: ^Scope, indexed: ^ast.Index_Expr) {
	if default_type(type_of(program, scope, indexed.index)).kind != .Integer {
		fail(node_location(scope, indexed.index), "an index must be an integer")
	}
}

struct_field :: proc(type: ^Type, name: string, location: Location) -> ^Field {
	for field in type.fields {
		if field.name == name do return field
	}
	fail(location, "%s has no field %s", type.name, name)
}

type_of_name :: proc(program: ^Program, scope: ^Scope, name: string, location: Location) -> ^Type {
	if name == FLOW_NAME && scope.flow_type != nil do return scope.flow_type
	if name == "true" || name == "false" do return builtin_type("bool")
	if slot := find_slot(scope.procedure, name); slot != nil do return slot.type
	switch found in program.names[name] {
	case ^Field:
		scope.touches_state = true
		if found.type.kind != .Table {
			note_read(scope, name)
			return found.type
		}
		use_row(scope, found.type, location)
		for column in found.type.fields do note_read(scope, column_name(found.type, column.name))
		return found.type.row
	case ^Definition:
		check_definition(program, found)
		if !found.constant {
			scope.touches_state = true
			note_value_read(scope, name, found.access)
		}
		if found.row_table != nil do use_row(scope, found.row_table, location)
		return found.type
	case ^Match:
		if found.has_pipes do fail(location, "%s is a proc, not a value", name)
		check_match(program, found)
		scope.touches_state = true
		note_value_read(scope, name, found.access)
		if found.row_table != nil do use_row(scope, found.row_table, location)
		return found.type
	case ^Type, ^Procedure:
		fail(location, "%s is not a value", name)
	case nil:
	}
	fail(location, "unknown name %s", name)
}
