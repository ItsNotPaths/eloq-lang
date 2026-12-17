#include <assert.h>
#include "program.h"

int main(void) {
	Index_Vector_Writes state;
	index_vector_writes_init(&state);
	state.crates.count = 4;
	state.slot = 1;
	assert(index_vector_writes(&state) == 0);
	assert(state.crates.position[1].x == 2.0f && state.crates.position[1].y == 9.0f && state.crates.position[1].z == 15.0f);
	assert(state.crates.position[3].x == 9.0f && state.crates.position[3].y == 2.0f && state.crates.position[3].z == 3.0f);
	assert(state.crates.position[0].x == 0.0f && state.crates.position[2].y == 0.0f);
	return 0;
}
