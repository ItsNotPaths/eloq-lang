#include <assert.h>
#include "program.h"

int main(void) {
	Leading_Parts state;
	leading_parts_init(&state);
	state.items.count = 2;
	state.items.active[0] = true;
	state.items.value[0] = 10;
	state.items.active[1] = false;
	state.items.value[1] = 50;

	// Step 1: reset=false, double_mode=false; sums active row 0 (10), appends 2 new items (3, 4)
	assert(leading_parts(&state) == 0);
	assert(state.score == 99);
	assert(state.box.a == 5 && state.box.b == 7);
	assert(state.sum == 10);
	assert(state.items.count == 4);
	assert(state.items.value[2] == 3 && state.items.value[3] == 4);

	// Step 2: reset=true, double_mode=true; doubles all 4 items, sums active (20 + 6 + 8 = 34), no more adds (count==4)
	state.reset = true;
	state.double_mode = true;
	state.sum = 0;
	assert(leading_parts(&state) == 0);
	assert(state.score == 0);
	assert(state.box.a == 0 && state.box.b == 7);
	assert(state.sum == 34);
	assert(state.items.count == 4);
	return 0;
}
