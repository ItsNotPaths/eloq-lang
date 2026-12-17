#include <assert.h>
#include "program.h"

static Large_State state;

int main(void) {
	state.grains.count = 5;
	large_state_init(&state);
	assert(state.grains.count == 0 && state.total == 1.0f);
	state.grains.count = 2;
	state.grains.weight[1] = 3;
	assert(large_state(&state) == 0 && state.total == 4.0f);
	return 0;
}
