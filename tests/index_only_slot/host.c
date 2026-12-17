#include <assert.h>
#include "program.h"

int main(void) {
	Index_Only_Slot state;
	index_only_slot_init(&state);
	state.holes.count = 4;
	for (int row = 0; row < 4; row += 1) state.holes.reach[row] = 9;
	state.links.count = 1;
	state.links.from[0] = 0;
	state.links.to[0] = 1;

	assert(index_only_slot(&state) == 0);
	assert(state.holes.reach[0] == 0.0f && state.holes.reach[1] == 0.0f);
	assert(state.holes.reach[2] == 5.0f && state.holes.reach[3] == 9.0f);
	assert(state.links.from[0] == 0 && state.links.to[0] == 1 && state.target == 2);
	return 0;
}
