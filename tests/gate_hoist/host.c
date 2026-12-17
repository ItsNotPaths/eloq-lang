#include <assert.h>
#include <math.h>
#include "program.h"

int main(void) {
	Gate_Hoist state;
	gate_hoist_init(&state);
	state.targets.count = 2;
	state.targets.weight[0] = 10.0f;
	state.targets.weight[1] = 20.0f;

	state.items.count = 4;
	// row 0: inactive, bad target (-1) and zero divisor — gate must skip head evaluation
	state.items.active[0] = false;
	state.items.target[0] = -1;
	state.items.bad_target[0] = 99;
	state.items.divisor[0] = 0.0f;
	state.items.value[0] = 1.0f;
	// row 1: active, valid target 0, divisor 2
	state.items.active[1] = true;
	state.items.target[1] = 0;
	state.items.bad_target[1] = 0;
	state.items.divisor[1] = 2.0f;
	state.items.value[1] = 2.0f;
	// row 2: active, valid target 1, divisor 0 — second gate skips reciprocal
	state.items.active[2] = true;
	state.items.target[2] = 1;
	state.items.bad_target[2] = 1;
	state.items.divisor[2] = 0.0f;
	state.items.value[2] = 3.0f;
	// row 3: inactive, valid
	state.items.active[3] = false;
	state.items.target[3] = 0;
	state.items.bad_target[3] = 0;
	state.items.divisor[3] = 4.0f;
	state.items.value[3] = 4.0f;

	// Step 1: enabled=false skips guarded_weight loop (bad_target=99 not indexed), prune_value=-1 (no removals)
	assert(gate_hoist(&state) == 0);
	// total = (10 + 20) from active targets + 0.5 from row 1 reciprocal + (1 + 2) from budget=2 spend
	assert(fabsf(state.total - 33.5f) < 1e-5f);
	assert(state.budget == 0);
	assert(state.out.count == 2 && state.out.value[0] == 1.0f && state.out.value[1] == 2.0f);
	// count_hits ran once, not items.count (4) times
	assert(state.count_hits == 1);
	assert(state.items.count == 4);

	// Step 2: fix bad_target, enable guarded_weight, remove a late row (row 2)
	state.items.bad_target[0] = 0;
	state.enabled = true;
	state.prune_value = 3.0f;
	state.total = 0.0f;
	assert(gate_hoist(&state) == 0);
	// guarded_weight sums (10 + 10 + 20 + 10 = 50) + active (30) + reciprocal (0.5) = 80.5
	assert(fabsf(state.total - 80.5f) < 1e-5f);
	assert(state.count_hits == 2);
	assert(state.items.count == 3);
	assert(state.items.value[2] == 4.0f);   // swapped in from last

	// Step 3: disable again with bad_target=99, remove row 0
	state.enabled = false;
	state.items.bad_target[0] = 99;
	state.prune_value = 1.0f;
	assert(gate_hoist(&state) == 0);
	assert(state.items.count == 2);
	return 0;
}
