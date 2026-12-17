#include <assert.h>
#include "program.h"

int main(void) {
	Gate_Blocks state;
	gate_blocks_init(&state);
	state.items.count = 2;
	state.items.value[0] = 3;
	state.items.value[1] = 4;

	// Step 1: both blocks skipped; scaled still computed fresh after block
	state.score = 1;
	assert(gate_blocks(&state) == 0);
	assert(state.score == 2);       // doubled(1)
	assert(state.after == 22);      // scaled(20) + score(2)
	assert(state.sum == 0);

	// Step 2: first block runs (sets score=10, active=false, after=20), second block runs (sum=7)
	state.active = true;
	state.run_sum = true;
	state.after = 0;
	assert(gate_blocks(&state) == 0);
	assert(!state.active);
	assert(state.score == 20);
	assert(state.after == 40);      // scaled(20) + score(20)
	assert(state.sum == 7);

	// Step 3: run_sum=true but bonus=0 -> chained gate skips sum block
	state.bonus = 0;
	assert(gate_blocks(&state) == 0);
	assert(state.sum == 7);
	return 0;
}
