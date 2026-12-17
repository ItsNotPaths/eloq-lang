#include <assert.h>
#include <math.h>
#include "program.h"

float sum_scaled(Nodes_Table *restrict nodes, float bonus) {
	float total = bonus;
	for (int row = 0; row < nodes->count; row += 1) total += nodes->value[row];
	return total;
}

int main(void) {
	Foreign_Tables state;
	foreign_tables_init(&state);
	state.nodes.count = 3;
	state.nodes.value[0] = 5.0f;
	state.nodes.value[1] = 1.0f;
	state.nodes.value[2] = 0.0f;
	state.edges.count = 2;
	state.edges.from[0] = 1; state.edges.to[0] = 0;   // nodes[0] += 1 * 2 = 7
	state.edges.from[1] = 0; state.edges.to[1] = 2;   // nodes[2] += 7 * 2 = 14

	assert(foreign_tables(&state) == 0);
	assert(!state.dirty);
	assert(fabsf(state.before - 5.0f) < 1e-5f);
	assert(fabsf(state.after - 7.0f) < 1e-5f);
	assert(fabsf(state.nodes.value[2] - 14.0f) < 1e-5f);
	assert(fabsf(state.total - (7.0f + 1.0f + 14.0f + 1.5f)) < 1e-5f);

	// Second step: dirty is false, propagate skipped
	assert(foreign_tables(&state) == 0);
	assert(fabsf(state.before - 7.0f) < 1e-5f);
	assert(fabsf(state.after - 7.0f) < 1e-5f);
	return 0;
}
